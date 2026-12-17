@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: play-video.bat <video-file>
:: Loops a video fullscreen in PotPlayer, or in the default player when PotPlayer
:: is not installed. Set POTPLAYER_PATH to use a PotPlayer installed elsewhere.

if "%~1"=="" echo Usage: play-video.bat ^<video-file^> & exit /b 1
if not exist "%~1" echo ERROR: video not found: %~1 & exit /b 1

if not defined POTPLAYER_PATH set "POTPLAYER_PATH=C:\Program Files\DAUM\PotPlayer\PotPlayerMini64.exe"

if exist "%POTPLAYER_PATH%" goto :potplayer
start "" "%~1"
exit /b 0

:potplayer
start "" "%POTPLAYER_PATH%" /fullscreen /repeat "%~1"
exit /b 0
