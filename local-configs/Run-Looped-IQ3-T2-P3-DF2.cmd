@echo off
setlocal
set "PYTHONUTF8=1"
title Strata-Looped T=2 Opt - IQ3_S P3 Batch-DF2 (Recommended)
cd /d "D:\git\Strata-opt\repo\terminal"
if not exist "D:\git\Strata-looped\logs" mkdir "D:\git\Strata-looped\logs"
"D:\git\Strata-v2\terminal\.venv\Scripts\python.exe" "D:\git\Strata-opt\repo\terminal\serve\server.py" --engine strata --config "D:\git\Strata-looped\configs\strata-looped-iq3-t2-p3-df2.json" --port 8080 %*
if errorlevel 1 pause
