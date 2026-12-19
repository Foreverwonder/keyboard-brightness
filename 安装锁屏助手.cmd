@echo off
chcp 936 >nul
rem 键盘亮度调节 v3.5 —— 装「锁屏分身」开机任务（右键管理员运行一次）
cd /d "%~dp0"

set "TASK=键盘亮度-锁屏分身"
schtasks /Create /F /TN "%TASK%" /SC ONSTART /RU SYSTEM /RL HIGHEST /TR "\"%~dp0键盘亮度.exe\" \"%~dp0键盘亮度.ahk\" --boot" >nul 2>&1
if errorlevel 1 goto fail
schtasks /Run /TN "%TASK%" >nul 2>&1
if errorlevel 1 goto failrun
echo.
echo 装好了：开机自动起锁屏分身，锁屏时那两个亮度键就能用了。
echo 已经立刻生效，不用重启电脑。
echo.
pause
exit /b 0

:fail
echo.
echo 安装失败。请在这个文件上点右键，选「以管理员身份运行」。
echo.
pause
exit /b 1

:failrun
echo.
echo 任务已建好，但这次没能立刻启动；重启一次电脑也会生效。
echo.
pause
exit /b 0
