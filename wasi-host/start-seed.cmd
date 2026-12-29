@echo off
REM ============================================================
REM  wasi-host SEED auto-start (Windows Task Scheduler target)
REM ============================================================
REM  Runs at logon AND every 5 minutes if process is missing.
REM  All output goes to seed-autostart.log.

setlocal
set EXE=D:\claudework\wasi-host\zig-out\bin\wasi-host.exe
set CFG=D:\claudework\wasi-host\config-lan-seed.json
set WD=D:\claudework\wasi-host
set LOG=D:\claudework\wasi-host\seed-autostart.log
REM wasi-host.exe 依赖 third_party 下的 wasmtime.dll，启动前必须把它所在目录加到 PATH
set WASMTIME_LIB=D:\claudework\wasi-host\third_party\wasmtime\lib\x86_64-windows-msvc
set PATH=%WASMTIME_LIB%;%PATH%

cd /d %WD%

echo [%date% %time%] seed-autostart: checking... >> %LOG%

REM -- Already running? Skip.
tasklist /fi "imagename eq wasi-host.exe" 2>nul | find /i "wasi-host.exe" >nul
if %ERRORLEVEL%==0 (
    echo [%date% %time%] seed-autostart: ALREADY RUNNING, skip. >> %LOG%
    exit /b 0
)

REM -- Make sure port 20808 is free
netstat -ano | find ":20808" | find "LISTENING" >nul
if %ERRORLEVEL%==0 (
    echo [%date% %time%] seed-autostart: port 20808 BUSY, abort. >> %LOG%
    exit /b 1
)

REM -- Start detached (process keeps running after script exits)
start "" /min "%EXE%" "%CFG%" 2>> %LOG%

timeout /t 2 /nobreak >nul

tasklist /fi "imagename eq wasi-host.exe" 2>nul | find /i "wasi-host.exe" >nul
if %ERRORLEVEL%==0 (
    echo [%date% %time%] seed-autostart: STARTED OK. >> %LOG%
    exit /b 0
) else (
    echo [%date% %time%] seed-autostart: FAILED TO START. >> %LOG%
    exit /b 1
)
