@echo off
setlocal
set "PYTHONUTF8=1"
title Strata-Looped T=2 - UD-Q4_K_XL P1 Solo
cd /d "D:\git\Strata-opt\repo\terminal"
if not exist "D:\git\Strata-looped\logs" mkdir "D:\git\Strata-looped\logs"
"D:\git\Strata-v2\terminal\.venv\Scripts\python.exe" "D:\git\Strata-opt\repo\terminal\serve\server.py" --engine strata --config "D:\git\Strata-looped\configs\strata-looped-q4-t2-p1.json" --port 8080 %*
if errorlevel 1 pause
