# AiGuard —— 本地 AI 资源守护（Windows PowerShell 5.1，不需要管理员，不需要 PowerShell 7）
#
#   AiGuard.ps1 status      看一眼现在的显存 / 内存 / 转录 / 排队
#   AiGuard.ps1 watch       守护进程：盯着转录的开始和结束，只在那两个时刻动手
#   AiGuard.ps1 run         排队执行（由 ai-run.cmd 调用，命令放在环境变量 AIGUARD_CMD 里）
#   AiGuard.ps1 install     注册开机自启动（计划任务 ai-guard，隐藏运行）
#   AiGuard.ps1 uninstall   取消自启动并停止守护进程
#   AiGuard.ps1 stop        只停止守护进程
#
# 它不会结束任何程序。唯一会主动做的事：转录进行中、玩大型游戏时、或有排队任务等显存时，
# 让 LM Studio 卸载「空闲」的大模型（下次用到时 LM Studio 会自己再加载）。
# 游戏模式：检测到大型游戏就写 state\game.json，排队任务和 naiken 看到它就等游戏结束。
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
$GameFile = Join-Path $StateDir 'game.json'    # 游戏运行期间守护进程不断更新它；naiken 等程序靠它知道「现在在玩游戏」
$LogFile = Join-Path $LogDir 'aiguard.log'
$TaskName = 'ai-guard'
$MutexName = 'Local\AiGuardWatch'
foreach ($d in $StateDir, $QueueDir, $LogDir) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ------------------------------------------------------------------ 配置
$script:Defaults = @{
    VramBlockPct                   = 90      # 显存占用到这个百分比：不再放行新的大模型任务
    VramResumePct                  = 80      # 被拦下之后，要降到这个百分比以下才算恢复
    RamBlockGB                     = 3.0     # 可用内存低于这个值：不再放行新的后台任务
    RamResumeGB                    = 4.5     # 被拦下之后，要回到这个值以上才算恢复
    CommitBlockGB                  = 2.0     # 提交余量（物理内存 + 页面文件）低于这个值也拦
    ResumeStableSamples            = 3       # 连续几次采样都正常才放行排队任务（防止抖动）
    IntervalSec                    = 5       # 有事的时候多久看一次
    IdleIntervalSec                = 10      # 平时多久看一次
    DefaultNeedVramGB              = 5.0     # 排队任务没说自己要多少显存时按这个算
    NaikenProgressUrl              = 'http://127.0.0.1:8765/api/progress'
    NaikenAsrStagePattern          = '文字起こし'
    NaikenIdleUnloadSec            = 300     # naiken config.toml 的 idle_unload_s
    TranscribeProcessNames         = @('python', 'pythonw')
    TranscribeProcessPatterns      = @('transcribe_rec\.py', 'Qwen3-ASR\\transcribe\.py')
    LmsPath                        = '%USERPROFILE%\.lmstudio\bin\lms.exe'
    LmStudioUrl                    = 'http://127.0.0.1:1234'
    UnloadIdleLmStudioOnTranscribe = $true
    UnloadIdleLmStudioForQueue     = $true
    LmIdleGraceSec                 = 120     # 模型最后一次被使用后过这么久才算「空闲」
    LmMinUnloadGB                  = 1.0     # 比这个小的模型（embedding 之类）不去动
    GameMode                       = $true   # 检测到大型游戏在运行：转录和排队任务都等游戏结束
    GameDirs                       = @()     # 额外的游戏安装目录（Steam 库、Epic、XboxGames 会自动找到）
    GameProcessNames               = @()     # 不在上面目录里的游戏，写进程名（不带 .exe），出现就算游戏
    GameIgnoreNames                = @('wallpaper32', 'wallpaper64', 'webwallpaper32', 'ui32', 'steamwebhelper', 'VTube Studio', 'DSX')
    GameMinVramGB                  = 1.0     # 游戏目录里的程序占显存到这个数才算「大型游戏」
    GameEndGraceSec                = 30      # 游戏进程消失这么久才算结束（防止重启游戏时来回跳）
    GameIntervalSec                = 15      # 游戏期间多久看一次（看得少一点，不打扰游戏）
    UnloadIdleLmStudioOnGame       = $true   # 游戏期间让 LM Studio 卸载空闲的大模型
}
$script:Cfg = $null
$script:CfgStamp = $null

function Get-ConfigPath {
    if ($env:AIGUARD_CONFIG) { return $env:AIGUARD_CONFIG }
    return (Join-Path $Root 'config.psd1')
}

function Get-Config {
    # 配置文件改了会自动重新读，不用重启守护进程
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
            Write-Log 'WARN' "config.psd1 读取失败，改用默认值：$($_.Exception.Message)"
        }
    }
    $script:Cfg = $cfg
    $script:CfgStamp = $stamp
    return $cfg
}

# ------------------------------------------------------------------ 小工具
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
    # 不用 PowerShell 的重定向（5.1 里会把 stderr 变成错误）；带超时，不弹窗口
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
        Start = [string](Get-Process -Id $PID).StartTime.Ticks   # 字符串：ticks 超过 JSON 数字的精度
        Name  = $Name
        Kind  = $Kind
        Since = (Get-Date).ToString('o')
    }
}

function Test-Owner($o) {
    # 这个文件的主人（进程）还活着吗？进程号会被重复使用，所以连启动时间一起比
    if ($null -eq $o -or $null -eq $o.Pid) { return $false }
    try { $p = Get-Process -Id ([int]$o.Pid) -ErrorAction Stop } catch { return $false }
    try { return ($p.StartTime.Ticks -eq [long]$o.Start) } catch { return $true }
}

# ------------------------------------------------------------------ 采样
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
            # 多块显卡时合计
            $r.UsedMB += [int]$f[0]
            $r.TotalMB += [int]$f[1]
            if ($f[2] -match '^\d+$') { $r.Util = [Math]::Max($r.Util, [int]$f[2]) }
            $r.Ok = $true
        }
    }
    return $r
}

function Get-Naiken($cfg) {
    # naiken 自己的进度页。连不上（没开）就当它没在工作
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
    # 命令行里带转录脚本名字的 python 进程。命令行只在出现新进程时才去查（WMI 比较慢）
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

# ------------------------------------------------------------------ 游戏
function Get-GpuMemByPid {
    # 每个进程的专用显存（字节）。读不到返回 $null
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
    # 游戏装在哪些目录下。Own = 这个目录本身就是一个游戏；否则它下面的每个子目录是一个游戏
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

$script:GameSeen = @{}                       # "进程号|进程名" → $null（不是游戏）或候选信息
$script:GameVramAt = [datetime]::MinValue
function Get-GameNow($cfg) {
    # 现在有没有大型游戏在运行。只有守护进程调用；路径只在出现新进程时查一次
    if (-not $cfg.GameMode) { return $null }
    $live = @{}
    $unknown = @{}
    foreach ($p in [Diagnostics.Process]::GetProcesses()) {
        try {
            if ($p.SessionId -ne 0) {         # 服务不看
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
        # 装在游戏目录里的不一定是大型游戏（小游戏、工具）：占显存够多才算
        $script:GameVramAt = Get-Date
        $mem = Get-GpuMemByPid
        foreach ($c in $cands) {
            if ($c.Sure) { continue }
            if ($null -eq $mem) { $c.Sure = $true }     # 读不到显存：宁可当它是游戏
            elseif ([double]$mem[[string]$c.Pid] -ge ([double]$cfg.GameMinVramGB * 1GB)) { $c.Sure = $true }
        }
    }
    return ($cands | Where-Object { $_.Sure } | Select-Object -First 1)
}

function Read-GameFlag {
    # 守护进程写的 game.json：新鲜（2 分钟内更新过）并且 on 才算数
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
    # 现在占着「大任务名额」的排队任务；主人已经不在了就清掉
    if (-not (Test-Path -LiteralPath $SlotFile)) { return $null }
    $o = Read-JsonFile $SlotFile
    if ($null -ne $o -and (Test-Owner $o)) { return $o }
    if ($null -eq $o) {
        # 可能正好有人刚创建、还没写完
        try {
            if (((Get-Date) - (Get-Item -LiteralPath $SlotFile).LastWriteTime).TotalSeconds -lt 3) {
                return [pscustomobject]@{ Pid = 0; Name = '（正在启动）'; Kind = 'gpu' }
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
    # 排队中的任务，先来的在前；主人已经不在的顺手清掉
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
        Game = (Read-GameFlag)     # 守护进程会换成自己刚检测到的结果
    }
    if ($gpu.Ok -and $gpu.TotalMB -gt 0) {
        $s.VramPct = 100.0 * $gpu.UsedMB / $gpu.TotalMB
        $s.VramFreeGB = ($gpu.TotalMB - $gpu.UsedMB) / 1024.0
    }
    try {
        $os = Get-CimInstance Win32_OperatingSystem -Property FreePhysicalMemory, FreeVirtualMemory, TotalVisibleMemorySize -ErrorAction Stop
        $s.RamAvailGB = $os.FreePhysicalMemory / 1MB      # 单位是 KB，所以除以 1MB 得到 GB
        $s.RamTotalGB = $os.TotalVisibleMemorySize / 1MB
        $s.CommitFreeGB = $os.FreeVirtualMemory / 1MB
    } catch {
        $s.RamAvailGB = 999.0; $s.CommitFreeGB = 999.0   # 读不到就不拿内存当理由
    }
    $labels = @()
    $nk = Get-Naiken $cfg
    $s.Naiken = $nk
    if ($null -ne $nk -and $nk.Asr) { $labels += $nk.Label }
    $slot = Get-Slot
    $s.Slot = $slot
    if ($null -ne $slot -and $slot.Kind -eq 'transcribe') { $labels += "排队任务「$($slot.Name)」" }
    elseif (@(Get-TranscribeProcs $cfg).Count -gt 0) { $labels += '转录脚本（python）' }
    if ($labels.Count -gt 0) { $s.Transcribing = $true; $s.TransLabel = ($labels -join ' + ') }
    return $s
}

function Get-BlockReasons($s, $cfg, [double]$NeedGB, [bool]$WasBlocked) {
    # 现在不该启动新的大任务的理由。已经被拦过就用更严的「恢复」线，免得在边界上来回跳
    $list = New-Object System.Collections.ArrayList
    $vramLimit = [double]$cfg.VramBlockPct
    $ramLimit = [double]$cfg.RamBlockGB
    if ($WasBlocked) { $vramLimit = [double]$cfg.VramResumePct; $ramLimit = [double]$cfg.RamResumeGB }
    if ($null -ne $s.Game) { [void]$list.Add(@{ Key = 'game'; Text = "游戏运行中：$($s.Game.Name)" }) }
    if ($s.Transcribing) { [void]$list.Add(@{ Key = 'trans'; Text = "本地转录进行中：$($s.TransLabel)" }) }
    if ($null -ne $s.Slot -and $s.Slot.Kind -ne 'transcribe') {
        [void]$list.Add(@{ Key = 'slot'; Text = "另一个排队任务正在运行：$($s.Slot.Name)" })
    }
    if ($NeedGB -gt 0 -and $s.GpuOk) {
        if ($s.VramPct -ge $vramLimit) {
            [void]$list.Add(@{ Key = 'vram'; Text = ('显存已用 {0:N0}%（{1:N1}/{2:N1} GB），要低于 {3:N0}%' -f $s.VramPct, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0), $vramLimit) })
        } elseif ($s.VramFreeGB -lt $NeedGB) {
            [void]$list.Add(@{ Key = 'vram'; Text = ('空闲显存 {0:N1} GB，不够这个任务要的 {1:N1} GB' -f $s.VramFreeGB, $NeedGB) })
        }
    }
    if ($s.RamAvailGB -lt $ramLimit) {
        [void]$list.Add(@{ Key = 'ram'; Text = ('可用内存 {0:N1} GB，要高于 {1:N1} GB' -f $s.RamAvailGB, $ramLimit) })
    }
    if ($s.CommitFreeGB -lt [double]$cfg.CommitBlockGB) {
        [void]$list.Add(@{ Key = 'commit'; Text = ('提交余量只剩 {0:N1} GB' -f $s.CommitFreeGB) })
    }
    return , $list
}

function Get-GpuTop([int]$Top = 3) {
    # 哪些程序占显存最多。Windows 的这个计数器是「预留量」，会比 nvidia-smi 的合计大，只当参考
    $byPid = Get-GpuMemByPid
    if ($null -eq $byPid) { return @() }
    $out = @()
    foreach ($e in @($byPid.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $Top)) {
        if ($e.Value -lt 300MB) { continue }
        $n = '?'
        try { $n = (Get-Process -Id ([int]$e.Key) -ErrorAction Stop).ProcessName } catch { }
        $out += ('{0}（pid {1}）约 {2:N1} GB' -f $n, $e.Key, ($e.Value / 1GB))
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
    # LM Studio 现在加载着的模型。LM Studio 没开就不去碰它（lms 命令会把它叫醒）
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
        # PowerShell 5.1 的 ConvertFrom-Json 把整个数组当成一个对象交出来，要自己拆开
        $arr = $r.Out.Substring($i, $j - $i + 1) | ConvertFrom-Json
        return @($arr | ForEach-Object { $_ })
    } catch { return @() }
}

function Invoke-LmUnloadIdle($cfg, [string]$Why) {
    # 只卸载「空闲、够大、有一阵没用过」的模型；正在生成的不碰。返回卸载了几个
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
            Write-Log 'INFO' ('LM Studio 的空闲模型 {0}（{1:N1} GB）已卸载（{2}）' -f $m.identifier, ([double]$m.sizeBytes / 1GB), $Why)
        } else {
            Write-Log 'WARN' "LM Studio 模型 $($m.identifier) 卸载失败：$($r.Err.Trim())"
        }
    }
    return $n
}

# ------------------------------------------------------------------ watch：守护进程
function Invoke-Watch {
    $created = $false
    $mutex = New-Object Threading.Mutex($true, $MutexName, [ref]$created)
    if (-not $created) { Say '守护进程已经在运行了。'; return 0 }
    try {
        if (Test-Path -LiteralPath $StopFlag) { Remove-Item -LiteralPath $StopFlag -Force }
        $daemon = Get-Me 'watch' 'daemon'
        Write-Log 'INFO' "AiGuard 守护进程启动（pid $PID）"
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

                # --- 游戏开始 / 结束
                $g = Get-GameNow $cfg
                if ($null -ne $g) {
                    $gameLast = $now
                    if ($null -eq $game) {
                        $game = @{ Name = $g.Name; Pid = $g.Pid; Since = $now }
                        $lastLmGame = [datetime]::MinValue
                        Write-Log 'INFO' ('游戏开始：{0}（{1}.exe，显存 {2:N1}/{3:N1} GB）→ 转录和其他大任务等游戏结束' -f $g.Name, $g.Proc, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0))
                    }
                    if ($cfg.UnloadIdleLmStudioOnGame -and ($now - $lastLmGame).TotalSeconds -ge 30) {
                        $lastLmGame = $now
                        [void](Invoke-LmUnloadIdle $cfg '给游戏让出显存')
                    }
                } elseif ($null -ne $game -and ($now - $gameLast).TotalSeconds -ge [double]$cfg.GameEndGraceSec) {
                    Write-Log 'INFO' ('游戏结束：{0}，玩了 {1:N0} 分钟' -f $game.Name, ($now - $game.Since).TotalMinutes)
                    $game = $null
                    Write-GameFlag $null
                }
                if ($null -ne $game) { Write-GameFlag $game }
                $s.Game = $game

                # --- 转录开始 / 结束
                if ($s.Transcribing) {
                    $offCount = 0
                    if (-not $trans) {
                        $trans = $true; $transSince = $now; $unloadWatch = $null
                        Write-Log 'INFO' ('转录开始：{0}（显存 {1:N1}/{2:N1} GB，可用内存 {3:N1} GB）→ 其他大任务暂缓' -f $s.TransLabel, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0), $s.RamAvailGB)
                        $lastLm = [datetime]::MinValue
                    }
                    if ($cfg.UnloadIdleLmStudioOnTranscribe -and ($now - $lastLm).TotalSeconds -ge 30) {
                        $lastLm = $now
                        [void](Invoke-LmUnloadIdle $cfg '给转录让出显存')
                    }
                } elseif ($trans) {
                    $offCount++
                    if ($offCount -ge 2) {
                        $trans = $false
                        Write-Log 'INFO' ('转录结束：用时 {0:N0} 分钟（显存 {1:N1}/{2:N1} GB）' -f ($now - $transSince).TotalMinutes, ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0))
                        if ($s.GpuOk -and $s.VramPct -ge [double]$cfg.VramResumePct) {
                            # 模型还在显存里：等转录程序自己按空闲时间卸载，到点没卸就记一笔
                            $unloadWatch = @{ Start = $now; UsedMB = $s.VramUsedMB; Deadline = $now.AddSeconds([double]$cfg.NaikenIdleUnloadSec + 120) }
                        }
                    }
                }
                if ($null -ne $unloadWatch) {
                    if ($s.VramPct -lt [double]$cfg.VramResumePct -or $s.VramUsedMB -le ($unloadWatch.UsedMB - 3000)) {
                        Write-Log 'INFO' ('转录模型已卸载：显存 {0:N1} → {1:N1} GB（转录结束后 {2:N0} 秒）' -f ($unloadWatch.UsedMB / 1024.0), ($s.VramUsedMB / 1024.0), ($now - $unloadWatch.Start).TotalSeconds)
                        $unloadWatch = $null
                    } elseif ($now -gt $unloadWatch.Deadline) {
                        Write-Log 'WARN' ('转录结束 {0:N0} 分钟后显存仍有 {1:N0}%。占用最多：{2}' -f ($now - $unloadWatch.Start).TotalMinutes, $s.VramPct, ((Get-GpuTop 3) -join '；'))
                        $unloadWatch = $null
                    }
                }

                # --- 闸门（只记录，不动任何程序；排队任务各自按同一套规则判断）
                # 「有排队任务正在跑」不算资源紧张，不记
                $all = Get-BlockReasons $s $cfg ([double]$cfg.DefaultNeedVramGB) $gateBlocked
                $reasons = @($all | Where-Object { $_.Key -ne 'slot' })
                $keyList = @($reasons | ForEach-Object { $_.Key })
                if ($reasons.Count -gt 0) {
                    $okCount = 0
                    $prev = @($gateKeys -split ',' | Where-Object { $_ })
                    $added = @($keyList | Where-Object { $prev -notcontains $_ })
                    if (-not $gateBlocked -or $added.Count -gt 0) {   # 只在关上、或多了一个新理由时记一笔
                        Write-Log 'INFO' ('闸门关闭：' + (@($reasons | ForEach-Object { $_.Text }) -join '；'))
                    }
                    $gateBlocked = $true; $gateKeys = ($keyList -join ',')
                } elseif ($gateBlocked) {
                    $okCount++
                    if ($okCount -ge [int]$cfg.ResumeStableSamples) {
                        $gateBlocked = $false; $gateKeys = ''
                        Write-Log 'INFO' ('闸门打开：资源恢复（显存 {0:N0}%，可用内存 {1:N1} GB）→ 排队任务可以继续' -f $s.VramPct, $s.RamAvailGB)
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
                if ($errCount -le 3 -or ($errCount % 100) -eq 0) { Write-Log 'ERROR' "watch 循环出错（第 $errCount 次）：$($_.Exception.Message)" }
            }
            if (Test-Path -LiteralPath $StopFlag) {
                try { Remove-Item -LiteralPath $StopFlag -Force } catch { }
                Write-Log 'INFO' 'AiGuard 守护进程按要求停止'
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

# ------------------------------------------------------------------ run：排队执行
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
        Say '用法：ai-run.cmd <要执行的命令...>' 'Yellow'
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
                $haveSlot = Enter-Slot $me   # 名额被占着也照跑，只是不登记
                break
            }
            $s = Get-Snapshot $cfg
            $queue = Get-Queue
            $pos = 1
            for ($i = 0; $i -lt $queue.Count; $i++) { if ([int]$queue[$i].Pid -eq $PID) { $pos = $i + 1; break } }
            $reasons = Get-BlockReasons $s $cfg $need $blocked
            if ($pos -gt 1) { $reasons.Insert(0, @{ Key = 'queue'; Text = "前面还有 $($pos - 1) 个排队任务" }) }

            if ($reasons.Count -eq 0) {
                if ($blocked) { $okCount++ }
                if ((-not $blocked) -or $okCount -ge [int]$cfg.ResumeStableSamples) {
                    if (Enter-Slot $me) { $haveSlot = $true; break }
                } elseif ($okCount -eq 1) {
                    Say ('资源恢复了（显存 {0:N0}%，可用内存 {1:N1} GB），再确认几秒就开始…' -f $s.VramPct, $s.RamAvailGB) 'Green'
                }
            } else {
                $now = Get-Date
                if (-not $blocked) {
                    Write-Log 'INFO' ("排队：「$name」等待中 —— " + (@($reasons | ForEach-Object { $_.Text }) -join '；'))
                    if ($script:CanKey) { Say "「$name」先排队。按 S = 不等了现在就开始，按 Q = 取消。" 'Yellow' }
                    else { Say "「$name」先排队，资源恢复后自动开始。" 'Yellow' }
                }
                $blocked = $true; $okCount = 0
                $keys = (@($reasons | ForEach-Object { $_.Key }) -join ',')
                if ($keys -ne $lastKeys -or ($now - $lastPrint).TotalSeconds -ge 60) {
                    $lastKeys = $keys; $lastPrint = $now
                    Say ('等待中：' + (@($reasons | ForEach-Object { $_.Text }) -join '；')) 'Yellow'
                    if ($keys -match 'vram' -and ($now - $lastTop).TotalSeconds -ge 300) {
                        $lastTop = $now
                        $top = @(Get-GpuTop 3)
                        if ($top.Count -gt 0) { Say ('  显存占用最多：' + ($top -join '；')) 'DarkGray' }
                    }
                }
                # 只差显存、而 LM Studio 里躺着空闲的大模型：请它让出来
                if ($cfg.UnloadIdleLmStudioForQueue -and $keys -match 'vram' -and $keys -notmatch 'trans|slot|queue' -and ($now - $lastLm).TotalSeconds -ge 60) {
                    $lastLm = $now
                    $n = Invoke-LmUnloadIdle $cfg "给排队任务「$name」让出显存"
                    if ($n -gt 0) { Say "已让 LM Studio 卸载 $n 个空闲模型。" 'DarkGray' }
                }
                if ($maxWaitMin -gt 0 -and ($now - $waitStart).TotalMinutes -ge $maxWaitMin) {
                    Say ("等了 {0:N0} 分钟资源还没恢复，放弃（没有执行）。" -f $maxWaitMin) 'Red'
                    Write-Log 'WARN' "排队：「$name」等待超时，未执行"
                    return 75
                }
            }
            $key = Wait-OrKey ([Math]::Max(1, [int]$cfg.IntervalSec))
            if ($key -eq 'S') { Say '收到：不等了，现在开始。' 'Yellow'; $force = $true }
            elseif ($key -eq 'Q') { Say '已取消（没有执行）。' 'Yellow'; Write-Log 'INFO' "排队：「$name」被取消"; return 130 }
        }
        try { Remove-Item -LiteralPath $ticket -Force } catch { }
        $waited = ((Get-Date) - $waitStart).TotalSeconds
        if ($blocked) {
            Say ('开始执行「{0}」（排队等了 {1:N0} 秒）。' -f $name, $waited) 'Green'
            Write-Log 'INFO' ('排队：「{0}」开始执行（等了 {1:N0} 秒{2}）' -f $name, $waited, $(if ($force) { '，手动跳过等待' } else { '' }))
        }

        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $env:ComSpec
        $psi.Arguments = '/d /s /c "' + $cmdline + '"'
        $psi.UseShellExecute = $false      # 用同一个窗口，菜单和键盘输入照常
        foreach ($v in 'AIGUARD_CMD', 'AIGUARD_NAME', 'AIGUARD_KIND', 'AIGUARD_NEED_VRAM_GB', 'AIGUARD_FORCE', 'AIGUARD_MAX_WAIT_MIN') {
            if ($psi.EnvironmentVariables.ContainsKey($v)) { $psi.EnvironmentVariables.Remove($v) }
        }
        $p = [Diagnostics.Process]::Start($psi)
        $p.WaitForExit()
        $code = $p.ExitCode
        $p.Dispose()
        if ($blocked) { Write-Log 'INFO' "排队：「$name」结束（退出码 $code）" }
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
    Write-Host ('AiGuard 状态   {0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date)) -ForegroundColor Cyan
    if ($daemonOn) { Write-Host ("  守护进程   运行中（pid $($st.Daemon.Pid)）") }
    else { Write-Host '  守护进程   没有运行（排队照常可用；转录时自动让 LM Studio 让显存这一项不会生效）' -ForegroundColor Yellow }
    if ($s.GpuOk) {
        Write-Host ('  显存       {0:N1} / {1:N1} GB（{2:N0}%），GPU 使用率 {3}%' -f ($s.VramUsedMB / 1024.0), ($s.VramTotalMB / 1024.0), $s.VramPct, $s.GpuUtil)
    } else { Write-Host '  显存       读不到（没找到 nvidia-smi）' -ForegroundColor Yellow }
    Write-Host ('  内存       可用 {0:N1} / {1:N1} GB，提交余量 {2:N1} GB' -f $s.RamAvailGB, $s.RamTotalGB, $s.CommitFreeGB)
    if ($null -ne $s.Game) { Write-Host ('  游戏       运行中：{0}（已 {1:N0} 分钟）→ 转录和排队任务等游戏结束' -f $s.Game.Name, ((Get-Date) - $s.Game.Since).TotalMinutes) -ForegroundColor Yellow }
    elseif (-not $cfg.GameMode) { Write-Host '  游戏       游戏模式已关闭（config.psd1 的 GameMode）' }
    elseif ($daemonOn) { Write-Host '  游戏       没有在玩' }
    else { Write-Host '  游戏       不知道（守护进程没开，没人检测）' -ForegroundColor Yellow }
    if ($s.Transcribing) { Write-Host "  转录       进行中：$($s.TransLabel)" -ForegroundColor Yellow }
    elseif ($null -ne $s.Naiken -and $s.Naiken.Busy) { Write-Host "  转录       没有在转录（naiken 在做别的：$($s.Naiken.Label)）" }
    elseif ($null -eq $s.Naiken) { Write-Host '  转录       没有（naiken 的进度页连不上，可能没开）' }
    else { Write-Host '  转录       没有' }
    $lm = @(Get-LmLoaded $cfg)
    if ($lm.Count -eq 0) { Write-Host '  LM Studio  没有加载模型' }
    else {
        foreach ($m in $lm) { Write-Host ('  LM Studio  {0}（{1:N1} GB，{2}）' -f $m.identifier, ([double]$m.sizeBytes / 1GB), $m.status) }
    }
    $reasons = Get-BlockReasons $s $cfg ([double]$cfg.DefaultNeedVramGB) $false
    if ($reasons.Count -eq 0) { Write-Host '  闸门       打开 —— 新的大任务现在可以直接开始' -ForegroundColor Green }
    else { Write-Host ('  闸门       关闭 —— ' + (@($reasons | ForEach-Object { $_.Text }) -join '；')) -ForegroundColor Yellow }
    if ($null -ne $s.Slot) { Write-Host "  正在运行   排队任务「$($s.Slot.Name)」（pid $($s.Slot.Pid)）" }
    $queue = Get-Queue
    if ($queue.Count -eq 0) { Write-Host '  排队       没有' }
    else {
        $i = 0
        foreach ($q in $queue) {
            $i++
            $mins = 0
            try { $mins = ((Get-Date) - [datetime]::Parse($q.Since)).TotalMinutes } catch { }
            Write-Host ('  排队 {0}     「{1}」已等 {2:N0} 分钟' -f $i, $q.Name, $mins)
        }
    }
    $top = @(Get-GpuTop 4)
    if ($top.Count -gt 0) {
        Write-Host ''
        Write-Host '  显存占用最多（Windows 的预留量，会比上面的合计大，只当参考）：'
        foreach ($t in $top) { Write-Host "    $t" }
    }
    Write-Host ''
    Write-Host '  内存占用最多（按程序名合计的私有内存）：'
    $tot = @{}
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { $tot[$p.ProcessName] = [long]$tot[$p.ProcessName] + $p.PrivateMemorySize64 }
    foreach ($e in @($tot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5)) {
        Write-Host ('    {0,-22} {1,6:N1} GB' -f $e.Key, ($e.Value / 1GB))
    }
    if (Test-Path -LiteralPath $LogFile) {
        Write-Host ''
        Write-Host '  最近的记录：'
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
    if (-not $running) { Say '守护进程本来就没有在运行。'; return 0 }
    Set-Content -LiteralPath $StopFlag -Value '1' -Encoding ASCII
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        try { $m = [Threading.Mutex]::OpenExisting($MutexName); $m.Dispose() } catch { Say '守护进程已停止。'; return 0 }
    }
    Say '守护进程 20 秒内没有停下来。' 'Yellow'
    return 1
}

function Invoke-Install {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $self = Join-Path $Root 'AiGuard.ps1'
    try {
        # conhost --headless：完全不出现窗口
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$ps`" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$self`" watch" -WorkingDirectory $Root
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
            -Description 'AiGuard: 本地 AI 转录时让其他大模型任务排队，资源恢复后继续' -Force | Out-Null
        [void](Invoke-Stop)
        Start-ScheduledTask -TaskName $TaskName
        Say "已注册计划任务「$TaskName」并启动。以后每次登录自动运行（隐藏）。" 'Green'
        Say "记录在：$LogFile"
        return 0
    } catch {
        Say "注册失败：$($_.Exception.Message)" 'Red'
        return 1
    }
}

function Invoke-Uninstall {
    [void](Invoke-Stop)
    try {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            Say "计划任务「$TaskName」已删除。" 'Green'
        } else { Say "没有找到计划任务「$TaskName」。" }
        return 0
    } catch {
        Say "删除失败：$($_.Exception.Message)" 'Red'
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
    Write-Log 'ERROR' "$Mode 失败：$($_.Exception.Message)"
    Write-Host "[AiGuard] 出错：$($_.Exception.Message)" -ForegroundColor Red
    $code = 1
}
exit ([int]$code)
