@echo off
chcp 65001 >nul
setlocal

rem 把 .ipa 文件拖到这个 bat 上即可检测是否已砸壳
if "%~1"=="" (
    echo.
    echo  用法：把 .ipa 文件直接拖到 check.bat 图标上
    echo.
    pause
    exit /b 2
)

set "PYEXE=py"
where py >nul 2>nul
if errorlevel 1 set "PYEXE=python"
where python >nul 2>nul
if errorlevel 1 (
    echo 找不到 Python，请先安装 Python 3 并勾选 Add to PATH
    pause
    exit /b 2
)

echo.
"%PYEXE%" "%~dp0check_decrypted.py" "%~1"
echo.
echo ---- 检测完成，按任意键关闭 ----
pause >nul
