@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: set-resolution.bat [width] [height]
:: Sets the display to width x height at 32-bit colour (default 1920 1080) with NirCmd.
:: nircmd.exe is not shipped with the toolkit: see guest/README.md. Set NIRCMD to use
:: a copy outside this folder.

set "W=%~1"
if not defined W set "W=1920"
set "H=%~2"
if not defined H set "H=1080"

if not defined NIRCMD set "NIRCMD=%~dp0nircmd.exe"
if not exist "%NIRCMD%" echo ERROR: nircmd.exe not found: %NIRCMD% & exit /b 1

"%NIRCMD%" setdisplay %W% %H% 32
