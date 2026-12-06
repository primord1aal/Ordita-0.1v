@echo off
chcp 65001 >nul
where py >nul 2>nul
if errorlevel 1 goto python
py -3 "%~dp0serve-local.py" %*
goto end
:python
where python >nul 2>nul
if errorlevel 1 goto missing
python "%~dp0serve-local.py" %*
goto end
:missing
echo Install Python 3 from https://www.python.org/downloads/windows/ and run this file again.
:end
if errorlevel 1 pause
