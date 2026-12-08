@echo off
setlocal
set "PYTHONUTF8=1"
title Strata-q4lite v0.2.29 - Qwen4-35B-A3B GSQ-RCO IQ3_S P1 DFlash2 + Cvec Default OFF
cd /d "%~dp0repo\terminal"
if not exist "%~dp0logs" mkdir "%~dp0logs"
"D:\git\Strata-v2\terminal\.venv\Scripts\python.exe" "%~dp0repo\terminal\serve\server.py" --engine strata --config "%~dp0configs\strata-qwen4-35b-gsq-iq3s-p1-df2-cvec-off.json" --port 8080 %*
if errorlevel 1 pause
