@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: tab-player.bat
:: Focuses PotPlayer and sends it a TAB key press (toggles the playback info overlay).
powershell -command "$wshell = New-Object -ComObject wscript.shell; $wshell.AppActivate('PotPlayer'); Start-Sleep -Milliseconds 500; $wshell.SendKeys('{TAB}')"
