@echo off
rem One-click demo of the REAL Convexa contracts (real Uniswap v4 pool, hook and vault).
rem Works even if "forge" is not on PATH: it falls back to the Foundry install folder.
setlocal
cd /d "%~dp0"
set "FORGE=forge"
where forge >nul 2>nul || set "FORGE=%USERPROFILE%\.foundry\bin\forge.exe"
if not exist "%FORGE%" if /I not "%FORGE%"=="forge" (
  echo Foundry was not found. Install it from https://book.getfoundry.sh/ and run this again.
  pause & exit /b 1
)
echo.
echo Running the flash-crash demo on the real contracts...
echo.
"%FORGE%" test --match-contract Demo -vv --color never 2>&1
echo.
pause
