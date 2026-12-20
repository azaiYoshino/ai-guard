@{
    # AiGuard 的设置。改完保存即可，守护进程会自动重新读，不用重启。
    # 这台机器：RTX 5070 Ti 16 GB 显存，32 GB 内存。

    # ---- 显存
    VramBlockPct        = 90     # 显存占用到 90%：不再放行新的大模型任务
    VramResumePct       = 80     # 被拦下之后要降到 80% 以下才算恢复
    DefaultNeedVramGB   = 5.0    # 排队任务没说自己要多少显存时，按 5 GB 算

    # ---- 内存
    RamBlockGB          = 3.0    # 可用内存低于 3 GB：不再放行新的后台任务
    RamResumeGB         = 4.5    # 被拦下之后要回到 4.5 GB 以上才算恢复
    CommitBlockGB       = 2.0    # 提交余量（内存 + 页面文件）低于 2 GB 也拦

    # ---- 节奏
    ResumeStableSamples = 3      # 连续 3 次采样都正常才放行排队任务
    IntervalSec         = 5      # 转录中 / 有排队时：每 5 秒看一次
    IdleIntervalSec     = 10     # 平时：每 10 秒看一次

    # ---- 怎么知道「正在转录」
    NaikenProgressUrl         = 'http://127.0.0.1:8765/api/progress'   # naiken 自己的进度页
    NaikenAsrStagePattern     = '文字起こし'                            # 进度页里表示本机转录的阶段名
    NaikenIdleUnloadSec       = 300                                    # 和 naiken config.toml 的 idle_unload_s 保持一致
    TranscribeProcessNames    = @('python', 'pythonw')
    TranscribeProcessPatterns = @('transcribe_rec\.py', 'Qwen3-ASR\\transcribe\.py')   # rec24 的转写、Qwen3-ASR 的测试脚本

    # ---- LM Studio
    LmsPath                        = '%USERPROFILE%\.lmstudio\bin\lms.exe'
    LmStudioUrl                    = 'http://127.0.0.1:1234'
    UnloadIdleLmStudioOnTranscribe = $true   # 转录期间：卸载 LM Studio 里空闲的大模型
    UnloadIdleLmStudioForQueue     = $true   # 排队任务只差显存时：同上
    LmIdleGraceSec                 = 120     # 模型最后一次被使用后过 2 分钟才算空闲（正在聊天的不会被卸载）
    LmMinUnloadGB                  = 1.0     # 小于 1 GB 的模型不去动

    # ---- 游戏模式：大型游戏运行时，转录（naiken、rec24）和排队任务都等游戏结束
    GameMode                 = $true
    GameDirs                 = @()           # 额外的游戏目录。Steam 的库、Epic、各盘的 XboxGames 会自动找到，不用写
    GameProcessNames         = @()           # 装在别处的游戏：写进程名（不带 .exe），例如 @('GenshinImpact')
    GameIgnoreNames          = @('wallpaper32', 'wallpaper64', 'webwallpaper32', 'ui32', 'steamwebhelper', 'VTube Studio', 'DSX')   # 在游戏目录里但不算游戏
    GameMinVramGB            = 1.0           # 游戏目录里的程序占显存 1 GB 以上才算大型游戏（小游戏不触发）
    GameEndGraceSec          = 30            # 游戏关掉 30 秒后才算结束
    GameIntervalSec          = 15            # 游戏期间每 15 秒看一次
    UnloadIdleLmStudioOnGame = $true         # 游戏期间：卸载 LM Studio 里空闲的大模型
}
