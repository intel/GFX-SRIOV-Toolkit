@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: screenshot.bat [output.png]
:: Saves a screenshot of the desktop with NirCmd (default: screenshot.png next to this
:: script). nircmd.exe is not shipped with the toolkit: see guest/README.md. Set NIRCMD
:: to use a copy outside this folder.

set "OUT=%~1"
if not defined OUT set "OUT=%~dp0screenshot.png"

if not defined NIRCMD set "NIRCMD=%~dp0nircmd.exe"
if not exist "%NIRCMD%" echo ERROR: nircmd.exe not found: %NIRCMD% & exit /b 1

"%NIRCMD%" savescreenshot "%OUT%"
