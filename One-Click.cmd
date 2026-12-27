@echo off
setlocal
pushd "%~dp0" || exit /b 1
set "entry=-m dedup"
if not exist "dedup\__main__.py" if exist "dedup.pyz" set "entry=-I dedup.pyz"
if "%~1"=="" (
    python -B -X utf8 %entry% one-click --debug --choose --summary
) else (
    python -B -X utf8 %entry% one-click --debug %*
)
set "result=%errorlevel%"
popd
if not "%result%"=="0" pause
exit /b %result%
