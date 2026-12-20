@echo off
rem AiGuard: run a heavy AI command through the queue.
rem   ai-run.cmd <command ...>
rem It starts at once when resources are fine; otherwise it waits (local transcription running,
rem VRAM over 90%, free RAM under 3 GB) and starts by itself when they recover.
rem Optional, set before calling:
rem   AIGUARD_NAME=rec24            name shown in the queue
rem   AIGUARD_KIND=gpu|transcribe|cpu   (transcribe: others wait for it; cpu: VRAM is not checked)
rem   AIGUARD_NEED_VRAM_GB=6        free VRAM this job needs
rem   AIGUARD_MAX_WAIT_MIN=120      give up after this long (default: wait forever)
rem   AIGUARD_FORCE=1               do not wait
setlocal
set "AIGUARD_CMD=%*"
if not defined AIGUARD_CMD (
  echo usage: ai-run.cmd ^<command ...^>
  exit /b 2
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0AiGuard.ps1" run
exit /b %errorlevel%
