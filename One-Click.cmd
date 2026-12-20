@echo off
setlocal
pushd "%~dp0" || exit /b 1
if "%~1"=="" (
    python -B -X utf8 -m dedup one-click --debug --choose --summary
) else (
    python -B -X utf8 -m dedup one-click --debug %*
)
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
