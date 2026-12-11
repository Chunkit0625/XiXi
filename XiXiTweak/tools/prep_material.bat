@echo off
chcp 65001 >nul
setlocal enabledelayedexpansion

rem ============================================================
rem  素材瘦身（保留完整时长，只压分辨率/码率）
rem  用法：把视频文件直接拖到这个 bat 图标上
rem  产物：原目录下  <原名>_720p.mp4
rem
rem  为什么要压：iOS 解码内存按"帧"算，不按时长算。
rem    4K  一帧 ≈ 30MB  → iPhone X 必崩
rem    1080p 一帧 ≈ 8MB  → 很勉强
rem    720p  一帧 ≈ 3MB  → 稳
rem  时长 5 分钟、10 分钟都没关系，文件大一点而已。
rem ============================================================

if "%~1"=="" (
    echo.
    echo   用法：把视频文件拖到这个 bat 上
    echo.
    pause
    exit /b 2
)

set "IN=%~1"
set "DIR=%~dp1"
set "BASE=%~n1"
set "OUT=%DIR%%BASE%_720p.mp4"

echo.
echo   输入: %IN%
echo   输出: %OUT%
echo   正在压缩（完整保留时长，只降分辨率）...
echo.

ffmpeg -y -hide_banner -loglevel warning -stats ^
  -i "%IN%" ^
  -vf "scale='min(1280,iw)':'min(1280,ih)':force_original_aspect_ratio=decrease,fps=30" ^
  -c:v libx264 -preset veryfast -crf 24 -profile:v high -level 4.0 -pix_fmt yuv420p ^
  -c:a aac -b:a 128k -ac 2 ^
  -movflags +faststart ^
  "%OUT%"

if errorlevel 1 (
    echo.
    echo   [失败] 转换出错，检查源文件是否损坏
    pause
    exit /b 1
)

echo.
echo   [完成] %OUT%
for %%A in ("%OUT%") do echo   体积: %%~zA 字节
echo.
echo   下一步：数据线连手机，用爱思助手「文件管理」把 mp4 拖进
echo           手机「文件」App（不要导入相册），再在面板用「文件选择」选它。
echo.
pause
