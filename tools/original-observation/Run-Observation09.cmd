@echo off
setlocal
set "original=%~dp0MangaMeeya v7.4b.zip"
if not exist "%original%" set "original=C:\MMN-Test\MangaMeeya v7.4b.zip"
if not exist "%original%" (
    echo Place MangaMeeya v7.4b.zip beside this launcher or in C:\MMN-Test.
    pause
    exit /b 1
)
echo Observation 09 - 12 navigation trials.
echo Keep this VM unlocked. Do not use the mouse or keyboard until the run ends.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Measure-OriginalPages.ps1" -ZipPath "%original%" -LayoutRetry
if errorlevel 1 (
    echo Run stopped early. Check the error above.
    pause
    exit /b 1
)
echo Finished. Share the MMN-results ZIP shown above.
pause
