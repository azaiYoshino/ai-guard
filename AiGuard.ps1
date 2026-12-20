# AiGuard —— ローカル AI のリソース番人（Windows PowerShell 5.1。管理者権限も PowerShell 7 も不要）
#
#   AiGuard.ps1 status      いまの VRAM / メモリ / 文字起こし / 待ち行列を表示
#   AiGuard.ps1 watch       常駐プロセス：文字起こしの開始と終了を見張り、その 2 つのタイミングだけ動く
#   AiGuard.ps1 run         待ち行列経由で実行（ai-run.cmd から呼ばれる。コマンドは環境変数 AIGUARD_CMD に入れる）
#   AiGuard.ps1 install     ログオン時の自動起動を登録（タスク スケジューラのタスク ai-guard、非表示で実行）
#   AiGuard.ps1 uninstall   自動起動を解除して常駐プロセスを止める
#   AiGuard.ps1 stop        常駐プロセスだけを止める
#
# どのプログラムも終了させない。自分から行うのは 1 つだけ：文字起こし中、大きなゲームのプレイ中、または待ち行列のタスクが VRAM を待っているとき、
# LM Studio の「アイドル」な大きいモデルをアンロードさせる（次に使うときは LM Studio が自分で読み込み直す）。
# ゲームモード：大きなゲームを検出すると state\game.json を書き、待ち行列のタスクと naiken はそれを見てゲーム終了を待つ。
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('status', 'watch', 'run', 'install', 'uninstall', 'stop')]
    [string]$Mode = 'status'
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$StateDir = Join-Path $Root 'state'
$QueueDir = Join-Path $StateDir 'queue'
$LogDir = Join-Path $Root 'logs'
$SlotFile = Join-Path $StateDir 'slot.lock'
$StateFile = Join-Path $StateDir 'state.json'
$StopFlag = Join-Path $StateDir 'stop.flag'
$GameFile = Join-Path $StateDir 'game.json'    # ゲーム中は常駐プロセスがこれを更新し続ける。naiken などはこれで「いまゲーム中」と知る
$LogFile = Join-Path $LogDir 'aiguard.log'
$TaskName = 'ai-guard'
$MutexName = 'Local\AiGuardWatch'
foreach ($d in $StateDir, $QueueDir, $LogDir) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ------------------------------------------------------------------ 設定
$script:Defaults = @{
    VramBlockPct                   = 90      # VRAM 使用率がこの % に達したら、新しい大きなモデルのタスクは通さない
    VramResumePct                  = 80      # 止めたあとは、この % 未満まで下がってはじめて回復とみなす
    RamBlockGB                     = 3.0     # 空きメモリがこの値未満：新しいバックグラウンドタスクは通さない
    RamResumeGB                    = 4.5     # 止めたあとは、この値以上に戻ってはじめて回復とみなす
    CommitBlockGB                  = 2.0     # コミットの余裕（物理メモリ＋ページファイル）がこの値未満でも止める
    ResumeStableSamples            = 3       # 何回連続で正常なら待ち行列のタスクを通すか（ばたつき防止）
    IntervalSec                    = 5       # 何か起きているときの確認間隔
    IdleIntervalSec                = 10      # 普段の確認間隔
    DefaultNeedVramGB              = 5.0     # 待ち行列のタスクが必要な VRAM を指定していないときの値
    NaikenProgressUrl              = 'http://127.0.0.1:8765/api/progress'
    NaikenAsrStagePattern          = '文字起こし'
    NaikenIdleUnloadSec            = 300     # naiken の config.toml の idle_unload_s
    TranscribeProcessNames         = @('python', 'pythonw')
    TranscribeProcessPatterns      = @('transcribe_rec\.py', 'Qwen3-ASR\\transcribe\.py')
    LmsPath                        = '%USERPROFILE%\.lmstudio\bin\lms.exe'
    LmStudioUrl                    = 'http://127.0.0.1:1234'
    UnloadIdleLmStudioOnTranscribe = $true
    UnloadIdleLmStudioForQueue     = $true
    LmIdleGraceSec                 = 120     # 最後に使われてからこの時間たったモデルを「アイドル」とみなす
    LmMinUnloadGB                  = 1.0     # これより小さいモデル（embedding など）には触らない
    GameMode                       = $true   # 大きなゲームの実行を検出したら、文字起こしと待ち行列のタスクはゲーム終了を待つ
    GameDirs                       = @()     # 追加のゲームのインストール先（Steam ライブラリ、Epic、XboxGames は自動で見つかる）
    GameProcessNames               = @()     # 上のフォルダにないゲームはプロセス名を書く（.exe なし）。現れたらゲームとみなす
    GameIgnoreNames                = @('wallpaper32', 'wallpaper64', 'webwallpaper32', 'ui32', 'steamwebhelper', 'VTube Studio', 'DSX')
    GameMinVramGB                  = 1.0     # ゲームフォルダ内のプログラムが VRAM をこの量以上使ったら「大きなゲーム」とみなす
    GameEndGraceSec                = 30      # ゲームのプロセスが消えてからこの時間たったら終了とみなす（ゲーム再起動時のばたつき防止）
    GameIntervalSec                = 15      # ゲーム中の確認間隔（ゲームの邪魔をしないよう少なめに）
    UnloadIdleLmStudioOnGame       = $true   # ゲーム中は LM Studio のアイドルな大きいモデルをアンロード
}
$script:Cfg = $null
$script:CfgStamp = $null

function Get-ConfigPath {
    if ($env:AIGUARD_CONFIG) { return $env:AIGUARD_CONFIG }
    return (Join-Path $Root 'config.psd1')
}

function Get-Config {
    # 設定ファイルを変えると自動で読み直すので、常駐プロセスの再起動は不要
    $path = Get-ConfigPath
    $stamp = $null
    if (Test-Path -LiteralPath $path) { $stamp = (Get-Item -LiteralPath $path).LastWriteTimeUtc.Ticks }
    if ($null -ne $script:Cfg -and $stamp -eq $script:CfgStamp) { return $script:Cfg }
    $cfg = @{}
    foreach ($k in $script:Defaults.Keys) { $cfg[$k] = $script:Defaults[$k] }
    if ($null -ne $stamp) {
        try {
            $user = Import-PowerShellDataFile -LiteralPath $path
            foreach ($k in $user.Keys) { $cfg[$k] = $user[$k] }
        } catch {
            Write-Log 'WARN' "config.psd1 を読めなかったので既定値を使います：$($_.Exception.Message)"
        }
    }
    $script:Cfg = $cfg
    $script:CfgStamp = $stamp
    return $cfg
}

# ------------------------------------------------------------------ 小道具
function Write-Log([string]$Level, [string]$Msg) {
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1,-5} {2}' -f (Get-Date), $Level, $Msg
    try {
        if ((Test-Path -LiteralPath $LogFile) -and (Get-Item -LiteralPath $LogFile).Length -gt 1MB) {
            Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.1') -Force
        }
        [IO.File]::AppendAllText($LogFile, $line + "`r`n", [Text.Encoding]::UTF8)
    } catch { }
}

function Say([string]$Msg, [string]$Color = 'Gray') {
    Write-Host ('[AiGuard {0:HH:mm:ss}] {1}' -f (Get-Date), $Msg) -ForegroundColor $Color
}

function Invoke-Native([string]$File, [string]$Arguments, [int]$TimeoutMs = 10000) {
    # PowerShell のリダイレクトは使わない（5.1 では stderr がエラー扱いになる）。タイムアウト付き、ウィンドウは出さない
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = New-Object Diagnostics.Process
    $p.StartInfo = $psi
    try {
        [void]$p.Start()
        $o = $p.StandardOutput.ReadToEndAsync()
        $e = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch { }
            return @{ Code = -1; Out = ''; Err = 'timeout' }
        }
        $p.WaitForExit()
        return @{ Code = $p.ExitCode; Out = [string]$o.Result; Err = [string]$e.Result }
    } catch {
        return @{ Code = -2; Out = ''; Err = "$($_.Exception.Message)" }
    } finally {
        $p.Dispose()
    }
}

function Get-Http([string]$Url, [int]$TimeoutMs = 1500) {
    try {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Proxy = $null
        $req.KeepAlive = $false
        $resp = $req.GetResponse()
        try {
            $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
            return $sr.ReadToEnd()
        } finally { $resp.Close() }
    } catch { return $null }
}

function Read-JsonFile([string]$Path) {
    try { return ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Write-TextAtomic([string]$Path, [string]$Text) {
    $tmp = $Path + '.tmp'
    [IO.File]::WriteAllText($tmp, $Text, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-Me([string]$Name, [string]$Kind) {
    return @{
        Pid   = $PID
        Start = [string](Get-Process -Id $PID).StartTime.Ticks   # 文字列にする：ticks は JSON の数値の精度を超える
        Name  = $Name
        Kind  = $Kind
        Since = (Get-Date).ToString('o')
    }
}

function Test-Owner($o) {
    # このファイルの持ち主（プロセス）はまだ生きているか。プロセス ID は再利用されるので起動時刻も一緒に比べる
    if ($null -eq $o -or $null -eq $o.Pid) { return $false }
    try { $p = Get-Process -Id ([int]$o.Pid) -ErrorAction Stop } catch { return $false }
    try { return ($p.StartTime.Ticks -eq [long]$o.Start) } catch { return $true }
}

# ------------------------------------------------------------------ 計測
$script:NvidiaSmi = $null
function Get-Gpu {
    if ($null -eq $script:NvidiaSmi) {
        $c = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
        if ($c) { $script:NvidiaSmi = $c.Source }
        elseif (Test-Path "$env:SystemRoot\System32\nvidia-smi.exe") { $script:NvidiaSmi = "$env:SystemRoot\System32\nvidia-smi.exe" }
        else { $script:NvidiaSmi = '' }
    }
    $r = @{ Ok = $false; UsedMB = 0; TotalMB = 0; Util = 0 }
    if (-not $script:NvidiaSmi) { return $r }
    $x = Invoke-Native $script:NvidiaSmi '--query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits' 8000
    if ($x.Code -ne 0) { return $r }
    foreach ($line in ($x.Out -split "`n")) {
        $f = $line.Trim() -split '\s*,\s*'
        if ($f.Count -ge 3 -and $f[0] -match '^\d+$' -and $f[1] -match '^\d+$') {
            # GPU が複数あるときは合計
            $r.UsedMB += [int]$f[0]
            $r.TotalMB += [int]$f[1]
            if ($f[2] -match '^\d+$') { $r.Util = [Math]::Max($r.Util, [int]$f[2]) }
            $r.Ok = $true
        }
    }
    return $r
}

function Get-Naiken($cfg) {
    # naiken の進捗ページ。つながらない（起動していない）ときは動いていないとみなす
    if (-not $cfg.NaikenProgressUrl) { return $null }
    $txt = Get-Http ([string]$cfg.NaikenProgressUrl) 1500
    if (-not $txt) { return $null }
    try { $j = $txt | ConvertFrom-Json } catch { return $null }
    $cur = $j.current
    if ($null -eq $cur) { return @{ Busy = $false; Asr = $false } }
    $stage = [string]$cur.stage
    $part = ''
    if ($null -ne $cur.k -and $null -ne $cur.n) { $part = " $($cur.k)/$($cur.n)" }
    return @{
        Busy  = $true
        Asr   = ($stage -match [string]$cfg.NaikenAsrStagePattern)
        Label = "naiken「$($cur.name)」$stage$part"
    }
}

$script:ProcCache = @{}
function Get-TranscribeProcs($cfg) {
    # コマンドラインに文字起こしスクリプト名を含む python プロセス。コマンドラインは新しいプロセスが出たときだけ調べる（WMI は遅い）
    $pats = @($cfg.TranscribeProcessPatterns)
    if ($pats.Count -eq 0) { return @() }
    $live = @{}
    $unknown = @()
    foreach ($p in @(Get-Process -Name @($cfg.TranscribeProcessNames) -ErrorAction SilentlyContinue)) {
        $key = [string]$p.Id
        $live[$key] = $true
        if (-not $script:ProcCache.ContainsKey($key)) { $unknown += $p.Id }
    }
    foreach ($k in @($script:ProcCache.Keys)) { if (-not $live.ContainsKey($k)) { $script:ProcCache.Remove($k) } }
    if ($unknown.Count -gt 0) {
        foreach ($id in $unknown) { $script:ProcCache[[string]$id] = $false }
        $filter = ($unknown | ForEach-Object { "ProcessId=$_" }) -join ' OR '
        try {
            foreach ($row in @(Get-CimInstance Win32_Process -Filter $filter -Property ProcessId, CommandLine -ErrorAction Stop)) {
                foreach ($pat in $pats) {
                    if ([string]$row.CommandLine -match $pat) { $script:ProcCache[[string]$row.ProcessId] = $true; break }
                }
            }
        } catch { }
    }
    return @($script:ProcCache.Keys | Where-Object { $script:ProcCache[$_] } | ForEach-Object { [int]$_ })
}

# ------------------------------------------------------------------ ゲーム
function Get-GpuMemByPid {
    # プロセスごとの専用 VRAM（バイト）。読めなければ $null
    try {
        $samples = (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples
    } catch { return $null }
    $byPid = @{}
    foreach ($x in $samples) {
        if ($x.InstanceName -match 'pid_(\d+)_') { $byPid[$Matches[1]] = [double]$byPid[$Matches[1]] + $x.CookedValue }
    }
    return $byPid
}

function ConvertTo-DirPrefix([string]$Path) {
    try {
        $f = [IO.Path]::GetFullPath($Path)
        if (-not $f.EndsWith('\')) { $f += '\' }
        return $f
    } catch { return $null }
}

$script:GameDirList = $null
$script:GameDirsAt = [datetime]::MinValue
$script:GameDirsStamp = $null
function Get-GameDirs($cfg) {
    # ゲームがどのフォルダにあるか。Own = そのフォルダ自体が 1 つのゲーム。それ以外はその下のサブフォルダがそれぞれ 1 つのゲーム
    if ($null -ne $script:GameDirList -and $script:GameDirsStamp -eq $script:CfgStamp -and ((Get-Date) - $script:GameDirsAt).TotalMinutes -lt 10) {
        return $script:GameDirList
    }
    $list = New-Object System.Collections.ArrayList
    $roots = @()
    try {
        $steam = [string](Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath
        if ($steam) {
            $roots += (Join-Path $steam 'steamapps\common')
            $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
            if (Test-Path -LiteralPath $vdf) {
                foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"')) {
                    $roots += (Join-Path ($m.Groups[1].Value.Replace('\\', '\')) 'steamapps\common')
                }
            }
        }
    } catch { }
    try {
        foreach ($d in [IO.DriveInfo]::GetDrives()) {
            if ($d.DriveType -eq [IO.DriveType]::Fixed) { $roots += (Join-Path $d.Name 'XboxGames') }
        }
    } catch { }
    foreach ($d in @($cfg.GameDirs)) { if ($d) { $roots += [Environment]::ExpandEnvironmentVariables([string]$d) } }
    $seen = @{}
    foreach ($r in $roots) {
        $p = ConvertTo-DirPrefix $r
        if ($p -and -not $seen.ContainsKey($p.ToLowerInvariant()) -and (Test-Path -LiteralPath $p)) {
            $seen[$p.ToLowerInvariant()] = $true
            [void]$list.Add(@{ Prefix = $p; Own = $false })
        }
    }
    try {
        $man = Join-Path $env:ProgramData 'Epic\EpicGamesLauncher\Data\Manifests'
        foreach ($f in @(Get-ChildItem -LiteralPath $man -Filter '*.item' -File -ErrorAction SilentlyContinue)) {
            $o = Read-JsonFile $f.FullName
            if ($null -ne $o -and $o.InstallLocation) {
                $p = ConvertTo-DirPrefix ([string]$o.InstallLocation)
                if ($p -and -not $seen.ContainsKey($p.ToLowerInvariant())) {
                    $seen[$p.ToLowerInvariant()] = $true
                    [void]$list.Add(@{ Prefix = $p; Own = $true })
                }
            }
        }
    } catch { }
    $script:GameDirList = $list
    $script:GameDirsAt = Get-Date
    $script:GameDirsStamp = $script:CfgStamp
    return $list
}

$script:GameSeen = @{}                       # "プロセス ID|プロセス名" → $null（ゲームではない）または候補の情報
$script:GameVramAt = [datetime]::MinValue
function Get-GameNow($cfg) {
    # いま大きなゲームが動いているか。常駐プロセスだけが呼ぶ。パスは新しいプロセスが出たときに 1 回だけ調べる
    if (-not $cfg.GameMode) { return $null }
    $live = @{}
    $unknown = @{}
    foreach ($p in [Diagnostics.Process]::GetProcesses()) {
        try {
            if ($p.SessionId -ne 0) {         # サービスは見ない
                $key = "$($p.Id)|$($p.ProcessName)"
                $live[$key] = $true
                if (-not $script:GameSeen.ContainsKey($key)) { $unknown[[string]$p.Id] = $p.ProcessName }
            }
        } catch { } finally { $p.Dispose() }
    }
    foreach ($k in @($script:GameSeen.Keys)) { if (-not $live.ContainsKey($k)) { $script:GameSeen.Remove($k) } }
    if ($unknown.Count -gt 0) {
        $ignore = @($cfg.GameIgnoreNames)
        $named = @($cfg.GameProcessNames)
        $ask = @()
        foreach ($id in @($unknown.Keys)) {
            $n = [string]$unknown[$id]
            $script:GameSeen["$id|$n"] = $null
            if ($ignore -contains $n) { continue }
            if ($named -contains $n) { $script:GameSeen["$id|$n"] = @{ Pid = [int]$id; Proc = $n; Name = $n; Sure = $true }; continue }
            $ask += $id
        }
        $dirs = Get-GameDirs $cfg
        if ($ask.Count -gt 0 -and $dirs.Count -gt 0) {
            try {
                if ($ask.Count -le 30) {
                    $rows = @(Get-CimInstance Win32_Process -Filter (($ask | ForEach-Object { "ProcessId=$_" }) -join ' OR ') -Property ProcessId, ExecutablePath -ErrorAction Stop)
                } else {
                    $rows = @(Get-CimInstance Win32_Process -Property ProcessId, ExecutablePath -ErrorAction Stop)
                }
                foreach ($row in $rows) {
                    $id = [string]$row.ProcessId
                    $path = [string]$row.ExecutablePath
                    if (-not $path -or -not $unknown.ContainsKey($id) -or ($ask -notcontains $id)) { continue }
                    foreach ($d in $dirs) {
                        if (-not $path.StartsWith($d.Prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
                        if ($d.Own) { $label = Split-Path ($d.Prefix.TrimEnd('\')) -Leaf }
                        else { $label = ($path.Substring($d.Prefix.Length) -split '\\')[0] }
                        $n = [string]$unknown[$id]
                        $script:GameSeen["$id|$n"] = @{ Pid = [int]$id; Proc = $n; Name = $label; Sure = $false }
                        break
                    }
                }
            } catch { }
        }
    }
    $cands = @($script:GameSeen.Values | Where-Object { $null -ne $_ })
    if ($cands.Count -eq 0) { return $null }
    if (@($cands | Where-Object { -not $_.Sure }).Count -gt 0 -and ((Get-Date) - $script:GameVramAt).TotalSeconds -ge 30) {
        # ゲームフォルダにあっても大きなゲームとは限らない（小さいゲーム、ツール）。VRAM を十分使っているものだけ数える
        $script:GameVramAt = Get-Date
        $mem = Get-GpuMemByPid
        foreach ($c in $cands) {
            if ($c.Sure) { continue }
            if ($null -eq $mem) { $c.Sure = $true }     # VRAM が読めない：ゲームとみなしておく
            elseif ([double]$mem[[string]$c.Pid] -ge ([double]$cfg.GameMinVramGB * 1GB)) { $c.Sure = $true }
        }
    }
    return ($cands | Where-Object { $_.Sure } | Select-Object -First 1)
}

function Read-GameFlag {
    # 常駐プロセスが書く game.json：新しく（2 分以内に更新）、かつ on のときだけ有効
    try {
        if (-not (Test-Path -LiteralPath $GameFile)) { return $null }
        if (((Get-Date) - (Get-Item -LiteralPath $GameFile).LastWriteTime).TotalSeconds -gt 120) { return $null }
        $o = Read-JsonFile $GameFile
        if ($null -ne $o -and $o.on -eq $true) { return @{ Name = [string]$o.name; Pid = $o.pid; Since = [datetime]::Parse([string]$o.since) } }
    } catch { }
    return $null
}

function Write-GameFlag($game) {
    $o = @{ on = ($null -ne $game); updated = (Get-Date).ToString('o') }
    if ($null -ne $game) { $o.name = [string]$game.Name; $o.pid = $game.Pid; $o.since = $game.Since.ToString('o') }
    Write-TextAtomic $GameFile ($o | ConvertTo-Json -Compress)
}

function Get-Slot {
    # いま「重いタスクの枠」を使っている待ち行列のタスク。持ち主がもういなければ消す
    if (-not (Test-Path -LiteralPath $SlotFile)) { return $null }
    $o = Read-JsonFile $SlotFile
    if ($null -ne $o -and (Test-Owner $o)) { return $o }
    if ($null -eq $o) {
        # 誰かが作った直後で、まだ書き終わっていないかもしれない
        try {
            if (((Get-Date) - (Get-Item -LiteralPath $SlotFile).LastWriteTime).TotalSeconds -lt 3) {
                return [pscustomobject]@{ Pid = 0; Name = '（起動中）'; Kind = 'gpu' }
            }
        } catch { return $null }
    }
    try { Remove-Item -LiteralPath $SlotFile -Force } catch { }
    return $null
}

function Enter-Slot($me) {
    try {
        $fs = [IO.File]::Open($SlotFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $b = (New-Object Text.UTF8Encoding($false)).GetBytes(($me | ConvertTo-Json -Compress))
            $fs.Write($b, 0, $b.Length)
        } finally { $fs.Close() }
        return $true
    } catch { return $false }
}

function Exit-Slot {
    $o = Read-JsonFile $SlotFile
    if ($null -ne $o -and [int]$o.Pid -eq $PID) { try { Remove-Item -LiteralPath $SlotFile -Force } catch { } }
}

function Get-Queue {
    # 待ち行列のタスク（先着順）。持ち主がもういないものはついでに消す
    $out = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $QueueDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $o = Read-JsonFile $f.FullName
        if ($null -ne $o -and (Test-Owner $o)) {
            $o | Add-Member -NotePropertyName File -NotePropertyValue $f.FullName -Force
            $out += $o
        } elseif (((Get-Date) - $f.LastWriteTime).TotalSeconds -gt 3) {
            try { Remove-Item -LiteralPath $f.FullName -Force } catch { }
        }
    }
    return , $out
}

function Get-Snapshot($cfg) {
    $gpu = Get-Gpu
    $s = @{
        Time = Get-Date; GpuOk = $gpu.Ok; VramUsedMB = $gpu.UsedMB; VramTotalMB = $gpu.TotalMB; GpuUtil = $gpu.Util
        VramPct = 0.0; VramFreeGB = 0.0; RamAvailGB = 0.0; RamTotalGB = 0.0; CommitFreeGB = 0.0
        Transcribing = $false; TransLabel = ''; Naiken = $null; Slot = $null
        Game = (Read-GameFlag)     # 常駐プロセスは自分で検出したばかりの結果に置き換える
    }
    if ($gpu.Ok -and $gpu.TotalMB -gt 0) {
        $s.VramPct = 100.0 * $gpu.UsedMB / $gpu.TotalMB
        $s.VramFreeGB = ($gpu.TotalMB - $gpu.UsedMB) / 1024.0
    }
    try {
        $os = Get-CimInstance Win32_OperatingSystem -Property FreePhysicalMemory, FreeVirtualMemory, TotalVisibleMemorySize -ErrorAction Stop
        $s.RamAvailGB = $os.FreePhysicalMemory / 1MB      # 単位は KB なので 1MB で割ると GB になる
        $s.RamTotalGB = $os.TotalVisibleMemorySize / 1MB
        $s.CommitFreeGB = $os.FreeVirtualMemory / 1MB
    } catch {
        $s.RamAvailGB = 999.0; $s.CommitFreeGB = 999.0   # 読めなければメモリは理由にしない
    }
    $labels = @()
    $nk = Get-Naiken $cfg
    $s.Naiken = $nk
    if ($null -ne $nk -and $nk.Asr) { $labels += $nk.Label }
    $slot = Get-Slot
    $s.Slot = $slot
    if ($null -ne $slot -and $slot.Kind -eq 'transcribe') { $labels += "待ち行列のタスク「$($slot.Name)」" }
    elseif (@(Get-TranscribeProcs $cfg).Count -gt 0) { $labels += '文字起こしスクリプト（python）' }
    if ($labels.Count -gt 0) { $s.Transcribing = $true; $s.TransLabel = ($labels -join ' + ') }
    return $s
}

function Get-BlockReasons($s, $cfg, [double]$NeedGB, [bool]$WasBlocked) {
    # いま新しい重いタスクを始めるべきでない理由。すでに止めている場合はより厳しい「回復」ラインを使い、境界でのばたつきを防ぐ
    $list = New-Object System.Collections.ArrayList
    $vramLimit = [double]$cfg.VramBlockPct
    $ramLimit = [double]$cfg.RamBlockGB
    if ($WasBlocked) { $vramLimit = [double]$cfg.VramResumePct; $ramLimit = [double]$cfg.RamResumeGB }
    if ($null -ne $s.Game) { [void]$list.Add(@{ Key = 'game'; Text = "ゲーム実行中：$($s.Game.Name)" }) }
    if ($s.Transcribing) { [void]$list.Add(@{ Key = 'trans'; Text = "ローカルの文字起こし中：$($s.TransLabel)" }) }
    if ($null -ne $s.Slot -and $s.Slot.Kind -ne 'transcribe') {
        [void]$list.Add(@{ Key = 'slot'; Text = "ほかの待ち行列のタスクが実行中：$($s.Slot.Name)" })
    }
    if ($NeedGB -gt 0 -and $s.GpuOk) {
        if ($s.VramPct -ge $vramLimit) {
            [void]$list.Add(@{ Key = 'vram'; Text = ('VRAM 使用率 {0:N0}%（{1:N1}/{2:N1} GB）。{3:N0}% 未満が必要' -f $s.VramPct, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0), $vramLimit) })
        } elseif ($s.VramFreeGB -lt $NeedGB) {
            [void]$list.Add(@{ Key = 'vram'; Text = ('空き VRAM {0:N1} GB。このタスクに必要な {1:N1} GB に足りない' -f $s.VramFreeGB, $NeedGB) })
        }
    }
    if ($s.RamAvailGB -lt $ramLimit) {
        [void]$list.Add(@{ Key = 'ram'; Text = ('空きメモリ {0:N1} GB。{1:N1} GB 超が必要' -f $s.RamAvailGB, $ramLimit) })
    }
    if ($s.CommitFreeGB -lt [double]$cfg.CommitBlockGB) {
        [void]$list.Add(@{ Key = 'commit'; Text = ('コミットの余裕が残り {0:N1} GB' -f $s.CommitFreeGB) })
    }
    return , $list
}

function Get-GpuTop([int]$Top = 3) {
    # VRAM を多く使っているプログラム。Windows のこのカウンターは「予約量」なので nvidia-smi の合計より大きい。参考値
    $byPid = Get-GpuMemByPid
    if ($null -eq $byPid) { return @() }
    $out = @()
    foreach ($e in @($byPid.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $Top)) {
        if ($e.Value -lt 300MB) { continue }
        $n = '?'
        try { $n = (Get-Process -Id ([int]$e.Key) -ErrorAction Stop).ProcessName } catch { }
        $out += ('{0}（pid {1}）約 {2:N1} GB' -f $n, $e.Key, ($e.Value / 1GB))
    }
    return $out
}

# ------------------------------------------------------------------ LM Studio
$script:Lms = $null
function Get-LmsPath($cfg) {
    if ($null -eq $script:Lms) {
        $p = [Environment]::ExpandEnvironmentVariables([string]$cfg.LmsPath)
        if ($p -and (Test-Path -LiteralPath $p)) { $script:Lms = $p } else { $script:Lms = '' }
    }
    return $script:Lms
}

function Get-LmLoaded($cfg) {
    # LM Studio にいま読み込まれているモデル。LM Studio が起動していなければ触らない（lms コマンドが起こしてしまう）
    $lms = Get-LmsPath $cfg
    if (-not $lms) { return @() }
    if (@(Get-Process -Name 'LM Studio' -ErrorAction SilentlyContinue).Count -eq 0) { return @() }
    if ($cfg.LmStudioUrl) {
        $txt = Get-Http (([string]$cfg.LmStudioUrl).TrimEnd('/') + '/api/v0/models') 1500
        if ($txt) {
            try {
                if (@(($txt | ConvertFrom-Json).data | Where-Object { $_.state -eq 'loaded' }).Count -eq 0) { return @() }
            } catch { }
        }
    }
    $r = Invoke-Native $lms 'ps --json' 15000
    if ($r.Code -ne 0) { return @() }
    $i = $r.Out.IndexOf('['); $j = $r.Out.LastIndexOf(']')
    if ($i -lt 0 -or $j -lt $i) { return @() }
    try {
        # PowerShell 5.1 の ConvertFrom-Json は配列全体を 1 つのオブジェクトとして返すので、自分でばらす
        $arr = $r.Out.Substring($i, $j - $i + 1) | ConvertFrom-Json
        return @($arr | ForEach-Object { $_ })
    } catch { return @() }
}

function Invoke-LmUnloadIdle($cfg, [string]$Why) {
    # 「アイドルで、十分大きく、しばらく使われていない」モデルだけアンロード。生成中のものは触らない。アンロードした数を返す
    $n = 0
    $nowMs = [double]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    foreach ($m in @(Get-LmLoaded $cfg)) {
        if ($null -eq $m -or -not $m.identifier) { continue }
        if ([string]$m.status -ne 'idle' -or [int]$m.queued -gt 0) { continue }
        if ([double]$m.sizeBytes -lt ([double]$cfg.LmMinUnloadGB * 1GB)) { continue }
        if ($null -ne $m.lastUsedTime -and ($nowMs - [double]$m.lastUsedTime) -lt ([double]$cfg.LmIdleGraceSec * 1000)) { continue }
        $r = Invoke-Native (Get-LmsPath $cfg) ('unload "{0}"' -f $m.identifier) 60000
        if ($r.Code -eq 0) {
            $n++
            Write-Log 'INFO' ('LM Studio のアイドルなモデル {0}（{1:N1} GB）をアンロードしました（{2}）' -f $m.identifier, ([double]$m.sizeBytes / 1GB), $Why)
        } else {
            Write-Log 'WARN' "LM Studio のモデル $($m.identifier) のアンロードに失敗：$($r.Err.Trim())"
        }
    }
    return $n
}

# ------------------------------------------------------------------ watch：常駐プロセス
function Invoke-Watch {
    $created = $false
    $mutex = New-Object Threading.Mutex($true, $MutexName, [ref]$created)
    if (-not $created) { Say '常駐プロセスはすでに動いています。'; return 0 }
    try {
        if (Test-Path -LiteralPath $StopFlag) { Remove-Item -LiteralPath $StopFlag -Force }
        $daemon = Get-Me 'watch' 'daemon'
        Write-Log 'INFO' "AiGuard 常駐プロセス起動（pid $PID）"
        $trans = $false; $transSince = $null; $offCount = 0
        $gateBlocked = $false; $gateKeys = ''; $okCount = 0
        $unloadWatch = $null
        $lastLm = [datetime]::MinValue; $lastBeat = [datetime]::MinValue; $errCount = 0
        $game = $null; $gameLast = [datetime]::MinValue; $lastLmGame = [datetime]::MinValue
        while ($true) {
            $calm = $true; $gameOnly = $false
            try {
                $cfg = Get-Config
                $s = Get-Snapshot $cfg
                $now = Get-Date

                # --- ゲーム開始 / 終了
                $g = Get-GameNow $cfg
                if ($null -ne $g) {
                    $gameLast = $now
                    if ($null -eq $game) {
                        $game = @{ Name = $g.Name; Pid = $g.Pid; Since = $now }
                        $lastLmGame = [datetime]::MinValue
                        Write-Log 'INFO' ('ゲーム開始：{0}（{1}.exe、VRAM {2:N1}/{3:N1} GB）→ 文字起こしとほかの重いタスクはゲーム終了を待つ' -f $g.Name, $g.Proc, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0))
                    }
                    if ($cfg.UnloadIdleLmStudioOnGame -and ($now - $lastLmGame).TotalSeconds -ge 30) {
                        $lastLmGame = $now
                        [void](Invoke-LmUnloadIdle $cfg 'ゲームに VRAM を譲る')
                    }
                } elseif ($null -ne $game -and ($now - $gameLast).TotalSeconds -ge [double]$cfg.GameEndGraceSec) {
                    Write-Log 'INFO' ('ゲーム終了：{0}、プレイ時間 {1:N0} 分' -f $game.Name, ($now - $game.Since).TotalMinutes)
                    $game = $null
                    Write-GameFlag $null
                }
                if ($null -ne $game) { Write-GameFlag $game }
                $s.Game = $game

                # --- 文字起こし開始 / 終了
                if ($s.Transcribing) {
                    $offCount = 0
                    if (-not $trans) {
                        $trans = $true; $transSince = $now; $unloadWatch = $null
                        Write-Log 'INFO' ('文字起こし開始：{0}（VRAM {1:N1}/{2:N1} GB、空きメモリ {3:N1} GB）→ ほかの重いタスクは保留' -f $s.TransLabel, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0), $s.RamAvailGB)
                        $lastLm = [datetime]::MinValue
                    }
                    if ($cfg.UnloadIdleLmStudioOnTranscribe -and ($now - $lastLm).TotalSeconds -ge 30) {
                        $lastLm = $now
                        [void](Invoke-LmUnloadIdle $cfg '文字起こしに VRAM を譲る')
                    }
                } elseif ($trans) {
                    $offCount++
                    if ($offCount -ge 2) {
                        $trans = $false
                        Write-Log 'INFO' ('文字起こし終了：所要 {0:N0} 分（VRAM {1:N1}/{2:N1} GB）' -f ($now - $transSince).TotalMinutes, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0))
                        if ($s.GpuOk -and $s.VramPct -ge [double]$cfg.VramResumePct) {
                            # モデルがまだ VRAM にある：文字起こし側がアイドル時間で自分でアンロードするのを待ち、時間になっても残っていればログに残す
                            $unloadWatch = @{ Start = $now; UsedMB = $s.VramUsedMB; Deadline = $now.AddSeconds([double]$cfg.NaikenIdleUnloadSec + 120) }
                        }
                    }
                }
                if ($null -ne $unloadWatch) {
                    if ($s.VramPct -lt [double]$cfg.VramResumePct -or $s.VramUsedMB -le ($unloadWatch.UsedMB - 3000)) {
                        Write-Log 'INFO' ('文字起こしモデルがアンロードされました：VRAM {0:N1} → {1:N1} GB（文字起こし終了から {2:N0} 秒）' -f ($unloadWatch.UsedMB / 1024.0), ($s.VramUsedMB / 1024.0), ($now - $unloadWatch.Start).TotalSeconds)
                        $unloadWatch = $null
                    } elseif ($now -gt $unloadWatch.Deadline) {
                        Write-Log 'WARN' ('文字起こし終了から {0:N0} 分たっても VRAM が {1:N0}%。使用量の多い順：{2}' -f ($now - $unloadWatch.Start).TotalMinutes, $s.VramPct, ((Get-GpuTop 3) -join '／'))
                        $unloadWatch = $null
                    }
                }

                # --- ゲート（記録するだけで、どのプログラムにも触らない。待ち行列のタスクはそれぞれ同じルールで判断する）
                # 「待ち行列のタスクが実行中」はリソース不足ではないので記録しない
                $all = Get-BlockReasons $s $cfg ([double]$cfg.DefaultNeedVramGB) $gateBlocked
                $reasons = @($all | Where-Object { $_.Key -ne 'slot' })
                $keyList = @($reasons | ForEach-Object { $_.Key })
                if ($reasons.Count -gt 0) {
                    $okCount = 0
                    $prev = @($gateKeys -split ',' | Where-Object { $_ })
                    $added = @($keyList | Where-Object { $prev -notcontains $_ })
                    if (-not $gateBlocked -or $added.Count -gt 0) {   # 閉じたとき、または新しい理由が増えたときだけ記録
                        Write-Log 'INFO' ('ゲートを閉じました：' + (@($reasons | ForEach-Object { $_.Text }) -join '／'))
                    }
                    $gateBlocked = $true; $gateKeys = ($keyList -join ',')
                } elseif ($gateBlocked) {
                    $okCount++
                    if ($okCount -ge [int]$cfg.ResumeStableSamples) {
                        $gateBlocked = $false; $gateKeys = ''
                        Write-Log 'INFO' ('ゲートを開きました：リソース回復（VRAM {0:N0}%、空きメモリ {1:N1} GB）→ 待ち行列のタスクを再開できます' -f $s.VramPct, $s.RamAvailGB)
                    }
                }

                $queue = Get-Queue
                $calm = (-not $trans) -and (-not $gateBlocked) -and ($null -eq $unloadWatch) -and ($queue.Count -eq 0)
                $gameOnly = ($null -ne $game) -and (-not $trans) -and ($null -eq $unloadWatch) -and ($queue.Count -eq 0)
                if ((-not $calm) -or ($now - $lastBeat).TotalSeconds -ge 60) {
                    $lastBeat = $now
                    $state = @{
                        Daemon = $daemon; Updated = $now.ToString('o')
                        Game = $(if ($null -ne $game) { $game.Name } else { '' })
                        Gate = $(if ($gateBlocked) { 'closed' } else { 'open' })
                        Reasons = @($reasons | ForEach-Object { $_.Text })
                        Transcribing = $trans; TransLabel = $s.TransLabel
                    }
                    Write-TextAtomic $StateFile ($state | ConvertTo-Json -Depth 4)
                }
                $errCount = 0
            } catch {
                $errCount++
                if ($errCount -le 3 -or ($errCount % 100) -eq 0) { Write-Log 'ERROR' "watch ループでエラー（$errCount 回目）：$($_.Exception.Message)" }
            }
            if (Test-Path -LiteralPath $StopFlag) {
                try { Remove-Item -LiteralPath $StopFlag -Force } catch { }
                Write-Log 'INFO' 'AiGuard 常駐プロセスを要求どおり停止しました'
                break
            }
            $sleep = [int]$script:Defaults.IntervalSec
            try { $sleep = [int]$(if ($gameOnly) { $cfg.GameIntervalSec } elseif ($calm) { $cfg.IdleIntervalSec } else { $cfg.IntervalSec }) } catch { }
            Start-Sleep -Seconds ([Math]::Max(1, $sleep))
        }
    } finally {
        try { if (Test-Path -LiteralPath $StateFile) { Remove-Item -LiteralPath $StateFile -Force } } catch { }
        try { if (Test-Path -LiteralPath $GameFile) { Remove-Item -LiteralPath $GameFile -Force } } catch { }
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
    return 0
}

# ------------------------------------------------------------------ run：待ち行列経由で実行
$script:CanKey = $false
function Wait-OrKey([int]$Seconds) {
    $end = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $end) {
        if ($script:CanKey) {
            try {
                while ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq 'S') { return 'S' }
                    if ($k.Key -eq 'Q' -or $k.Key -eq 'Escape') { return 'Q' }
                }
            } catch { $script:CanKey = $false }
        }
        Start-Sleep -Milliseconds 200
    }
    return $null
}

function Invoke-Run {
    $cmdline = $env:AIGUARD_CMD
    if ([string]::IsNullOrWhiteSpace($cmdline)) {
        Say '使い方：ai-run.cmd <実行するコマンド...>' 'Yellow'
        return 2
    }
    $cfg = Get-Config
    $name = $env:AIGUARD_NAME
    if (-not $name) { $name = $cmdline; if ($name.Length -gt 48) { $name = $name.Substring(0, 48) + '…' } }
    $kind = 'gpu'
    if ($env:AIGUARD_KIND -in 'gpu', 'transcribe', 'cpu') { $kind = $env:AIGUARD_KIND }
    $need = [double]$cfg.DefaultNeedVramGB
    $tmp = 0.0
    if ($env:AIGUARD_NEED_VRAM_GB -and [double]::TryParse($env:AIGUARD_NEED_VRAM_GB, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$tmp)) { $need = $tmp }
    if ($kind -eq 'cpu') { $need = 0.0 }
    $force = ($env:AIGUARD_FORCE -eq '1')
    $maxWaitMin = 0.0
    if ($env:AIGUARD_MAX_WAIT_MIN) { [void][double]::TryParse($env:AIGUARD_MAX_WAIT_MIN, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$maxWaitMin) }
    try { $script:CanKey = [Environment]::UserInteractive -and (-not [Console]::IsInputRedirected) } catch { $script:CanKey = $false }

    $me = Get-Me $name $kind
    $ticket = Join-Path $QueueDir ('{0:D20}-{1}.json' -f (Get-Date).Ticks, $PID)
    Write-TextAtomic $ticket ($me | ConvertTo-Json -Compress)
    $haveSlot = $false
    try {
        $blocked = $false; $okCount = 0; $lastKeys = $null; $lastPrint = [datetime]::MinValue
        $waitStart = Get-Date; $lastLm = [datetime]::MinValue; $lastTop = [datetime]::MinValue
        while ($true) {
            $cfg = Get-Config
            if ($force) {
                $haveSlot = Enter-Slot $me   # 枠が埋まっていても実行はする。登録しないだけ
                break
            }
            $s = Get-Snapshot $cfg
            $queue = Get-Queue
            $pos = 1
            for ($i = 0; $i -lt $queue.Count; $i++) { if ([int]$queue[$i].Pid -eq $PID) { $pos = $i + 1; break } }
            $reasons = Get-BlockReasons $s $cfg $need $blocked
            if ($pos -gt 1) { $reasons.Insert(0, @{ Key = 'queue'; Text = "前にまだ $($pos - 1) 件のタスクが待っています" }) }

            if ($reasons.Count -eq 0) {
                if ($blocked) { $okCount++ }
                if ((-not $blocked) -or $okCount -ge [int]$cfg.ResumeStableSamples) {
                    if (Enter-Slot $me) { $haveSlot = $true; break }
                } elseif ($okCount -eq 1) {
                    Say ('リソースが回復しました（VRAM {0:N0}%、空きメモリ {1:N1} GB）。数秒確認してから開始します…' -f $s.VramPct, $s.RamAvailGB) 'Green'
                }
            } else {
                $now = Get-Date
                if (-not $blocked) {
                    Write-Log 'INFO' ("待ち行列：「$name」待機中 —— " + (@($reasons | ForEach-Object { $_.Text }) -join '／'))
                    if ($script:CanKey) { Say "「$name」はいったん待ち行列に入ります。S = 待たずにいますぐ開始、Q = キャンセル。" 'Yellow' }
                    else { Say "「$name」はいったん待ち行列に入り、リソースが戻ったら自動で開始します。" 'Yellow' }
                }
                $blocked = $true; $okCount = 0
                $keys = (@($reasons | ForEach-Object { $_.Key }) -join ',')
                if ($keys -ne $lastKeys -or ($now - $lastPrint).TotalSeconds -ge 60) {
                    $lastKeys = $keys; $lastPrint = $now
                    Say ('待機中：' + (@($reasons | ForEach-Object { $_.Text }) -join '／')) 'Yellow'
                    if ($keys -match 'vram' -and ($now - $lastTop).TotalSeconds -ge 300) {
                        $lastTop = $now
                        $top = @(Get-GpuTop 3)
                        if ($top.Count -gt 0) { Say ('  VRAM 使用量の多い順：' + ($top -join '／')) 'DarkGray' }
                    }
                }
                # VRAM だけが足りず、LM Studio にアイドルな大きいモデルが残っている：譲ってもらう
                if ($cfg.UnloadIdleLmStudioForQueue -and $keys -match 'vram' -and $keys -notmatch 'trans|slot|queue' -and ($now - $lastLm).TotalSeconds -ge 60) {
                    $lastLm = $now
                    $n = Invoke-LmUnloadIdle $cfg "待ち行列のタスク「$name」に VRAM を譲る"
                    if ($n -gt 0) { Say "LM Studio のアイドルなモデルを $n 個アンロードしました。" 'DarkGray' }
                }
                if ($maxWaitMin -gt 0 -and ($now - $waitStart).TotalMinutes -ge $maxWaitMin) {
                    Say ("{0:N0} 分待ってもリソースが戻らないので中止します（実行していません）。" -f $maxWaitMin) 'Red'
                    Write-Log 'WARN' "待ち行列：「$name」待ち時間切れ、未実行"
                    return 75
                }
            }
            $key = Wait-OrKey ([Math]::Max(1, [int]$cfg.IntervalSec))
            if ($key -eq 'S') { Say '了解：待たずにいま開始します。' 'Yellow'; $force = $true }
            elseif ($key -eq 'Q') { Say 'キャンセルしました（実行していません）。' 'Yellow'; Write-Log 'INFO' "待ち行列：「$name」キャンセル"; return 130 }
        }
        try { Remove-Item -LiteralPath $ticket -Force } catch { }
        $waited = ((Get-Date) - $waitStart).TotalSeconds
        if ($blocked) {
            Say ('「{0}」を開始します（待ち時間 {1:N0} 秒）。' -f $name, $waited) 'Green'
            Write-Log 'INFO' ('待ち行列：「{0}」開始（待ち時間 {1:N0} 秒{2}）' -f $name, $waited, $(if ($force) { '、手動で待機をスキップ' } else { '' }))
        }

        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $env:ComSpec
        $psi.Arguments = '/d /s /c "' + $cmdline + '"'
        $psi.UseShellExecute = $false      # 同じウィンドウを使う。メニューもキー入力もそのまま使える
        foreach ($v in 'AIGUARD_CMD', 'AIGUARD_NAME', 'AIGUARD_KIND', 'AIGUARD_NEED_VRAM_GB', 'AIGUARD_FORCE', 'AIGUARD_MAX_WAIT_MIN') {
            if ($psi.EnvironmentVariables.ContainsKey($v)) { $psi.EnvironmentVariables.Remove($v) }
        }
        $p = [Diagnostics.Process]::Start($psi)
        $p.WaitForExit()
        $code = $p.ExitCode
        $p.Dispose()
        if ($blocked) { Write-Log 'INFO' "待ち行列：「$name」終了（終了コード $code）" }
        return $code
    } finally {
        try { if (Test-Path -LiteralPath $ticket) { Remove-Item -LiteralPath $ticket -Force } } catch { }
        if ($haveSlot) { Exit-Slot }
    }
}

# ------------------------------------------------------------------ status
function Invoke-Status {
    $cfg = Get-Config
    $s = Get-Snapshot $cfg
    $st = Read-JsonFile $StateFile
    $daemonOn = ($null -ne $st -and (Test-Owner $st.Daemon))
    Write-Host ''
    Write-Host ('AiGuard 状態   {0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date)) -ForegroundColor Cyan
    if ($daemonOn) { Write-Host ("  常駐プロセス   実行中（pid $($st.Daemon.Pid)）") }
    else { Write-Host '  常駐プロセス   停止中（待ち行列は使える。文字起こし中に LM Studio に VRAM を譲らせる機能だけが働かない）' -ForegroundColor Yellow }
    if ($s.GpuOk) {
        Write-Host ('  VRAM           {0:N1} / {1:N1} GB（{2:N0}%）、GPU 使用率 {3}%' -f ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0), $s.VramPct, $s.GpuUtil)
    } else { Write-Host '  VRAM           読めません（nvidia-smi が見つからない）' -ForegroundColor Yellow }
    Write-Host ('  メモリ         空き {0:N1} / {1:N1} GB、コミットの余裕 {2:N1} GB' -f $s.RamAvailGB, $s.RamTotalGB, $s.CommitFreeGB)
    if ($null -ne $s.Game) { Write-Host ('  ゲーム         実行中：{0}（{1:N0} 分経過）→ 文字起こしと待ち行列のタスクはゲーム終了を待つ' -f $s.Game.Name, ((Get-Date) - $s.Game.Since).TotalMinutes) -ForegroundColor Yellow }
    elseif (-not $cfg.GameMode) { Write-Host '  ゲーム         ゲームモードはオフ（config.psd1 の GameMode）' }
    elseif ($daemonOn) { Write-Host '  ゲーム         プレイしていない' }
    else { Write-Host '  ゲーム         不明（常駐プロセスが止まっていて検出していない）' -ForegroundColor Yellow }
    if ($s.Transcribing) { Write-Host "  文字起こし     実行中：$($s.TransLabel)" -ForegroundColor Yellow }
    elseif ($null -ne $s.Naiken -and $s.Naiken.Busy) { Write-Host "  文字起こし     していない（naiken は別の処理中：$($s.Naiken.Label)）" }
    elseif ($null -eq $s.Naiken) { Write-Host '  文字起こし     なし（naiken の進捗ページにつながらない。起動していないかもしれない）' }
    else { Write-Host '  文字起こし     なし' }
    $lm = @(Get-LmLoaded $cfg)
    if ($lm.Count -eq 0) { Write-Host '  LM Studio      モデルは読み込まれていない' }
    else {
        foreach ($m in $lm) { Write-Host ('  LM Studio  {0}（{1:N1} GB，{2}）' -f $m.identifier, ([double]$m.sizeBytes / 1GB), $m.status) }
    }
    $reasons = Get-BlockReasons $s $cfg ([double]$cfg.DefaultNeedVramGB) $false
    if ($reasons.Count -eq 0) { Write-Host '  ゲート         開 —— 新しい重いタスクはいますぐ開始できる' -ForegroundColor Green }
    else { Write-Host ('  ゲート         閉 —— ' + (@($reasons | ForEach-Object { $_.Text }) -join '／')) -ForegroundColor Yellow }
    if ($null -ne $s.Slot) { Write-Host "  実行中         待ち行列のタスク「$($s.Slot.Name)」（pid $($s.Slot.Pid)）" }
    $queue = Get-Queue
    if ($queue.Count -eq 0) { Write-Host '  待ち行列       なし' }
    else {
        $i = 0
        foreach ($q in $queue) {
            $i++
            $mins = 0
            try { $mins = ((Get-Date) - [datetime]::Parse($q.Since)).TotalMinutes } catch { }
            Write-Host ('  待ち {0}         「{1}」{2:N0} 分待機中' -f $i, $q.Name, $mins)
        }
    }
    $top = @(Get-GpuTop 4)
    if ($top.Count -gt 0) {
        Write-Host ''
        Write-Host '  VRAM 使用量の多い順（Windows の予約量なので上の合計より大きい。参考値）：'
        foreach ($t in $top) { Write-Host "    $t" }
    }
    Write-Host ''
    Write-Host '  メモリ使用量の多い順（プログラム名ごとのプライベートメモリ合計）：'
    $tot = @{}
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { $tot[$p.ProcessName] = [long]$tot[$p.ProcessName] + $p.PrivateMemorySize64 }
    foreach ($e in @($tot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5)) {
        Write-Host ('    {0,-22} {1,6:N1} GB' -f $e.Key, ($e.Value / 1GB))
    }
    if (Test-Path -LiteralPath $LogFile) {
        Write-Host ''
        Write-Host '  最近のログ：'
        foreach ($l in @(Get-Content -LiteralPath $LogFile -Tail 8 -Encoding UTF8)) { Write-Host "    $l" -ForegroundColor DarkGray }
    }
    Write-Host ''
    return 0
}

# ------------------------------------------------------------------ install / uninstall / stop
function Invoke-Stop {
    $st = Read-JsonFile $StateFile
    $running = $false
    try { $m = [Threading.Mutex]::OpenExisting($MutexName); $m.Dispose(); $running = $true } catch { }
    if (-not $running) { Say '常駐プロセスはもともと動いていません。'; return 0 }
    Set-Content -LiteralPath $StopFlag -Value '1' -Encoding ASCII
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        try { $m = [Threading.Mutex]::OpenExisting($MutexName); $m.Dispose() } catch { Say '常駐プロセスを止めました。'; return 0 }
    }
    Say '常駐プロセスが 20 秒以内に止まりませんでした。' 'Yellow'
    return 1
}

function Invoke-Install {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $self = Join-Path $Root 'AiGuard.ps1'
    try {
        # conhost --headless：ウィンドウをまったく出さない
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$ps`" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$self`" watch" -WorkingDirectory $Root
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
            -Description 'AiGuard: ローカル AI の文字起こし中はほかの大きなモデルのタスクを待たせ、リソースが戻ったら再開' -Force | Out-Null
        [void](Invoke-Stop)
        Start-ScheduledTask -TaskName $TaskName
        Say "タスク スケジューラにタスク「$TaskName」を登録して起動しました。今後はログオンのたびに自動で実行されます（非表示）。" 'Green'
        Say "ログ：$LogFile"
        return 0
    } catch {
        Say "登録に失敗しました：$($_.Exception.Message)" 'Red'
        return 1
    }
}

function Invoke-Uninstall {
    [void](Invoke-Stop)
    try {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            Say "タスク「$TaskName」を削除しました。" 'Green'
        } else { Say "タスク「$TaskName」が見つかりません。" }
        return 0
    } catch {
        Say "削除に失敗しました：$($_.Exception.Message)" 'Red'
        return 1
    }
}

# ------------------------------------------------------------------ 入口
$code = 1
try {
    switch ($Mode) {
        'status' { $code = Invoke-Status }
        'watch' { $code = Invoke-Watch }
        'run' { $code = Invoke-Run }
        'install' { $code = Invoke-Install }
        'uninstall' { $code = Invoke-Uninstall }
        'stop' { $code = Invoke-Stop }
    }
} catch {
    Write-Log 'ERROR' "$Mode に失敗：$($_.Exception.Message)"
    Write-Host "[AiGuard] エラー：$($_.Exception.Message)" -ForegroundColor Red
    $code = 1
}
exit ([int]$code)
