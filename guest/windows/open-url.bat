@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: open-url.bat <url> [browser-flag]
:: Opens a URL in Chrome, else Edge, else the default browser. Quote the URL and any
:: flag containing = or , (for example "--window-size=1920,1080"). The flag is ignored
:: when falling back to the default browser.

if "%~1"=="" echo Usage: open-url.bat "<url>" ["<browser-flag>"] & exit /b 1

set "URL=%~1"
set "FLAG=%~2"
set "CHROME=C:\Program Files\Google\Chrome\Application\chrome.exe"
set "EDGE=C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"

if exist "%CHROME%" goto :chrome
if exist "%EDGE%" goto :edge
start "" "%URL%"
exit /b 0

:chrome
start "" "%CHROME%" %FLAG% "%URL%"
exit /b 0

:edge
start "" "%EDGE%" %FLAG% "%URL%"
exit /b 0
