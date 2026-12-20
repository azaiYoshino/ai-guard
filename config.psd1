@{
    # AiGuard の設定。保存すれば常駐プロセスが自動で読み直すので、再起動は不要。
    # このマシン：RTX 5070 Ti（VRAM 16 GB）、メモリ 32 GB。

    # ---- VRAM
    VramBlockPct        = 90     # VRAM 使用率が 90% に達したら、新しい大きなモデルのタスクは通さない
    VramResumePct       = 80     # 止めたあとは 80% 未満まで下がってはじめて回復とみなす
    DefaultNeedVramGB   = 5.0    # 待ち行列のタスクが必要な VRAM を指定していないときは 5 GB とみなす

    # ---- メモリ
    RamBlockGB          = 3.0    # 空きメモリが 3 GB 未満：新しいバックグラウンドタスクは通さない
    RamResumeGB         = 4.5    # 止めたあとは 4.5 GB 以上に戻ってはじめて回復とみなす
    CommitBlockGB       = 2.0    # コミットの余裕（メモリ＋ページファイル）が 2 GB 未満でも止める

    # ---- 間隔
    ResumeStableSamples = 3      # 3 回連続で正常なときだけ待ち行列のタスクを通す
    IntervalSec         = 5      # 文字起こし中・待ちがあるとき：5 秒ごとに確認
    IdleIntervalSec     = 10     # 普段：10 秒ごとに確認

    # ---- 「文字起こし中」をどう判定するか
    NaikenProgressUrl         = 'http://127.0.0.1:8765/api/progress'   # naiken の進捗ページ
    NaikenAsrStagePattern     = '文字起こし'                            # 進捗ページでローカル文字起こしを表す段階名
    NaikenIdleUnloadSec       = 300                                    # naiken の config.toml の idle_unload_s と同じ値にする
    TranscribeProcessNames    = @('python', 'pythonw')
    TranscribeProcessPatterns = @('transcribe_rec\.py', 'Qwen3-ASR\\transcribe\.py')   # rec24 の文字起こし、Qwen3-ASR のテストスクリプト

    # ---- LM Studio
    LmsPath                        = '%USERPROFILE%\.lmstudio\bin\lms.exe'
    LmStudioUrl                    = 'http://127.0.0.1:1234'
    UnloadIdleLmStudioOnTranscribe = $true   # 文字起こし中：LM Studio のアイドルな大きいモデルをアンロード
    UnloadIdleLmStudioForQueue     = $true   # 待ち行列のタスクが VRAM だけ足りないとき：同上
    LmIdleGraceSec                 = 120     # 最後に使われてから 2 分たったモデルだけをアイドルとみなす（会話中のモデルはアンロードしない）
    LmMinUnloadGB                  = 1.0     # 1 GB 未満のモデルには触らない

    # ---- ゲームモード：大きなゲームの実行中は、文字起こし（naiken、rec24）と待ち行列のタスクがゲーム終了を待つ
    GameMode                 = $true
    GameDirs                 = @()           # 追加のゲームフォルダ。Steam ライブラリ、Epic、各ドライブの XboxGames は自動で見つかるので書かなくてよい
    GameProcessNames         = @()           # ほかの場所にあるゲーム：プロセス名を書く（.exe なし）。例：@('GenshinImpact')
    GameIgnoreNames          = @('wallpaper32', 'wallpaper64', 'webwallpaper32', 'ui32', 'steamwebhelper', 'VTube Studio', 'DSX')   # ゲームフォルダ内にあるがゲームとして扱わないもの
    GameMinVramGB            = 1.0           # ゲームフォルダ内のプログラムが VRAM を 1 GB 以上使ったときだけ大きなゲームとみなす（小さいゲームでは反応しない）
    GameEndGraceSec          = 30            # ゲームを閉じて 30 秒たったら終了とみなす
    GameIntervalSec          = 15            # ゲーム中は 15 秒ごとに確認
    UnloadIdleLmStudioOnGame = $true         # ゲーム中：LM Studio のアイドルな大きいモデルをアンロード
}
