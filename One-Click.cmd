@echo off
setlocal
pushd "%~dp0" || exit /b 1
if "%~1"=="" (
    python -B -X utf8 -m dedup one-click --pick
) else (
    python -B -X utf8 -m dedup one-click %*
)
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
