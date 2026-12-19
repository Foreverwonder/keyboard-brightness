@echo off
chcp 936 >nul
rem 卸载「锁屏分身」：删开机任务 + 结束锁屏分身/启动器（不动主程序）
cd /d "%~dp0"

set "TASK=键盘亮度-锁屏分身"
schtasks /Delete /F /TN "%TASK%" >nul 2>&1

powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='键盘亮度.exe'\" | Where-Object { $_.CommandLine -match '--lock|--boot' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"

echo.
echo 已卸载：锁屏时的亮度键不再生效，平时照旧。
echo.
pause
exit /b 0
