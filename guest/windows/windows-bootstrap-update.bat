@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: windows-bootstrap-update.bat [action [proxy-url [https-proxy-url]]]
:: Post-install settings for a Windows guest. Without arguments it shows a menu; with an
:: action it runs that action without prompts, which is how scripts/run-workload.sh
:: drives it over SSH. Needs an administrator.
::
:: Actions: proxy, disable-updates, disable-fast-startup, screen-timeout,
::          rdp, openssh, install-updates, autologon, all
:: Example: windows-bootstrap-update.bat proxy http://proxy.example.com:8080
:: AutoLogon without prompts: set AUTOLOGON_PASSWORD, then run
::          windows-bootstrap-update.bat autologon <user> [domain]

setlocal EnableDelayedExpansion

title Windows OS Settings - QEMU/KVM Guest Configuration

set "ACTION=%~1"
set "RC=0"

:: ============================================================
:: Check for Administrator privileges
:: ============================================================
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo ERROR: This script requires Administrator privileges.
    echo Please right-click the script and select "Run as administrator".
    if not defined ACTION pause
    exit /b 1
)

if defined ACTION goto RUN_ACTION

:MENU
cls
echo ============================================================
echo   Windows OS Settings for QEMU/KVM Guest VM
echo ============================================================
echo.
echo  [1] Setup proxy for curl/tools
echo  [2] Disable Windows Update (pause 7 days)
echo  [3] Disable Fast Startup
echo  [4] Set screen timeout to Never (Plugged in)
echo  [5] Enable Remote Desktop
echo  [6] Enable OpenSSH Server
echo  [7] Install Windows 11 25H2 Cumulative Updates
echo  [8] Setup AutoLogon (Sysinternals)
echo  [9] Apply all recommended settings
echo  [10] Exit
echo.
set /p CHOICE=Enter your choice [1-10]: 

if "%CHOICE%"=="1" goto SETUP_PROXY
if "%CHOICE%"=="2" goto DISABLE_UPDATES
if "%CHOICE%"=="3" goto DISABLE_FAST_STARTUP
if "%CHOICE%"=="4" goto POWER_SETTINGS
if "%CHOICE%"=="5" goto ENABLE_RDP
if "%CHOICE%"=="6" goto ENABLE_OPENSSH
if "%CHOICE%"=="7" goto INSTALL_WIN_UPDATES
if "%CHOICE%"=="8" goto SETUP_AUTOLOGON
if "%CHOICE%"=="9" goto APPLY_ALL
if "%CHOICE%"=="10" goto END

echo Invalid choice. Please try again.
timeout /t 2 >nul
goto MENU

:: ============================================================
:: Non-interactive mode: windows-bootstrap-update.bat <action> [args]
:: ============================================================
:RUN_ACTION
if /i "%ACTION%"=="all"                 ( call :FN_APPLY_ALL & exit /b !RC! )
if /i "%ACTION%"=="proxy"               ( call :FN_SETUP_PROXY "%~2" "%~3" & exit /b !RC! )
if /i "%ACTION%"=="disable-updates"     ( call :FN_DISABLE_UPDATES & exit /b !RC! )
if /i "%ACTION%"=="disable-fast-startup" ( call :FN_DISABLE_FAST_STARTUP & exit /b !RC! )
if /i "%ACTION%"=="screen-timeout"      ( call :FN_POWER_SETTINGS & exit /b !RC! )
if /i "%ACTION%"=="rdp"                 ( call :FN_ENABLE_RDP & exit /b !RC! )
if /i "%ACTION%"=="openssh"             ( call :FN_ENABLE_OPENSSH & exit /b !RC! )
if /i "%ACTION%"=="install-updates"     ( call :FN_INSTALL_WIN_UPDATES & exit /b !RC! )
if /i "%ACTION%"=="autologon"           ( call :FN_SETUP_AUTOLOGON "%~2" "%~3" & exit /b !RC! )
echo ERROR: Unknown action '%ACTION%'.
exit /b 2

:: ============================================================
:APPLY_ALL
:: ============================================================
call :FN_APPLY_ALL
goto AFTER_ACTION

:: ============================================================
:DISABLE_UPDATES
:: ============================================================
call :FN_DISABLE_UPDATES
goto AFTER_ACTION

:: ============================================================
:SETUP_PROXY
:: ============================================================
call :FN_SETUP_PROXY
goto AFTER_ACTION

:: ============================================================
:DISABLE_FAST_STARTUP
:: ============================================================
call :FN_DISABLE_FAST_STARTUP
goto AFTER_ACTION

:: ============================================================
:POWER_SETTINGS
:: ============================================================
call :FN_POWER_SETTINGS
goto AFTER_ACTION

:: ============================================================
:INSTALL_WIN_UPDATES
:: ============================================================
call :FN_INSTALL_WIN_UPDATES
goto AFTER_ACTION

:: ============================================================
:SETUP_AUTOLOGON
:: ============================================================
call :FN_SETUP_AUTOLOGON
goto AFTER_ACTION

:: ============================================================
:ENABLE_RDP
:: ============================================================
call :FN_ENABLE_RDP
goto AFTER_ACTION

:: ============================================================
:ENABLE_OPENSSH
:: ============================================================
call :FN_ENABLE_OPENSSH
goto AFTER_ACTION

:AFTER_ACTION
echo.
pause
goto MENU

:END
endlocal
exit /b 0

:: ============================================================
:: Internal functions (called with CALL :FN_*)
:: ============================================================

:FN_DISABLE_UPDATES
echo [*] Disabling Windows Update (pause for 7 days)...

:: Compute today and today+7 in ISO-8601 format using PowerShell
for /f "usebackq tokens=*" %%A in (`powershell -NoProfile -Command "Get-Date -Format 'yyyy-MM-ddTHH:mm:ssZ'"`) do set "NOW=%%A"
for /f "usebackq tokens=*" %%A in (`powershell -NoProfile -Command "(Get-Date).AddDays(7).ToString('yyyy-MM-ddTHH:mm:ssZ')"`) do set "EXPIRY=%%A"

reg add "HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" /v "PauseQualityUpdatesStartTime"   /t REG_SZ /d "!NOW!"    /f >nul
reg add "HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" /v "PauseQualityUpdatesExpiryTime"  /t REG_SZ /d "!EXPIRY!" /f >nul
reg add "HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" /v "PauseFeatureUpdatesStartTime"   /t REG_SZ /d "!NOW!"    /f >nul
reg add "HKLM\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings" /v "PauseFeatureUpdatesExpiryTime"  /t REG_SZ /d "!EXPIRY!" /f >nul

:: Stop update-related services for the current session
sc stop wuauserv >nul 2>&1
sc stop UsoSvc   >nul 2>&1

echo     Windows Update paused until: !EXPIRY!
echo     To resume, use Settings ^> Windows Update.
goto :EOF

:FN_SETUP_PROXY
echo [*] Configuring proxy environment variables...

set "http_proxy=%~1"
set "https_proxy=%~2"
if not defined http_proxy if not defined ACTION set /p "http_proxy=HTTP proxy URL (for example http://proxy.example.com:8080): "
if not defined http_proxy echo     ERROR: proxy URL required: windows-bootstrap-update.bat proxy ^<http-proxy-url^> [^<https-proxy-url^>] & set "RC=1" & goto :EOF
if not defined https_proxy if not defined ACTION set /p "https_proxy=HTTPS proxy URL [Enter = same as HTTP]: "
if not defined https_proxy set "https_proxy=!http_proxy!"
set "HTTP_PROXY=!http_proxy!"
set "HTTPS_PROXY=!https_proxy!"

:: Persist for future CMD sessions (user scope)
setx http_proxy "!http_proxy!" >nul
setx https_proxy "!https_proxy!" >nul
setx HTTP_PROXY "!HTTP_PROXY!" >nul
setx HTTPS_PROXY "!HTTPS_PROXY!" >nul

echo     Proxy configured for current session and persisted for user.
echo     http_proxy=!http_proxy!
echo     https_proxy=!https_proxy!
goto :EOF

:FN_DISABLE_FAST_STARTUP
echo [*] Disabling Fast Startup...

reg add "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power" /v "HiberbootEnabled" /t REG_DWORD /d 0 /f >nul

if %errorLevel% equ 0 (
    echo     Fast Startup disabled successfully.
) else (
    echo     ERROR: Failed to disable Fast Startup.
    set "RC=1"
)
goto :EOF

:FN_POWER_SETTINGS
echo [*] Setting screen timeout to Never when plugged in...

:: AC = plugged in; 0 = never turn off monitor
powercfg /change monitor-timeout-ac 0
if errorlevel 1 echo     ERROR: Failed to update power settings. & set "RC=1"
if not errorlevel 1 echo     Screen timeout (plugged in) set to: Never.
goto :EOF

:FN_ENABLE_RDP
echo [*] Enabling Remote Desktop...

:: Enable the feature via registry
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v "fDenyTSConnections" /t REG_DWORD /d 0 /f >nul

:: Allow RDP through Windows Firewall
netsh advfirewall firewall set rule group="Remote Desktop" new enable=yes >nul 2>&1

:: Ensure the Remote Desktop service starts automatically
sc config TermService start=auto >nul
sc start  TermService           >nul 2>&1

if %errorLevel% equ 0 (
    echo     Remote Desktop enabled successfully.
    echo     Connect via: Settings ^> System ^> Remote Desktop
) else (
    echo     WARNING: Remote Desktop may already be running or a service error occurred.
)
goto :EOF

:FN_ENABLE_OPENSSH
echo [*] Installing and enabling OpenSSH Server...

:: Install the OpenSSH Server optional feature via PowerShell (Windows 10 1809+ / Server 2019+)
powershell -NoProfile -Command ^
    "$cap = Get-WindowsCapability -Online | Where-Object { $_.Name -like 'OpenSSH.Server*' };" ^
    "if ($cap.State -eq 'Installed') {" ^
    "    Write-Host '    OpenSSH Server is already installed.';" ^
    "} else {" ^
    "    Add-WindowsCapability -Online -Name $cap.Name | Out-Null;" ^
    "    Write-Host '    OpenSSH Server installed successfully.';" ^
    "}"

:: Start the service and set it to automatic startup
sc config sshd start=auto >nul
sc start  sshd             >nul 2>&1

:: Allow SSH through Windows Firewall (port 22) on every network profile
netsh advfirewall firewall set rule name="OpenSSH-Server-In-TCP" new enable=yes profile=any >nul 2>&1
netsh advfirewall firewall show rule name="OpenSSH SSH Server (sshd)" >nul 2>&1
if %errorLevel% neq 0 (
    netsh advfirewall firewall add rule name="OpenSSH SSH Server (sshd)" ^
        dir=in action=allow protocol=TCP localport=22 profile=any >nul
) else (
    netsh advfirewall firewall set rule name="OpenSSH SSH Server (sshd)" new enable=yes profile=any >nul
)
if %errorLevel% neq 0 (
    echo     ERROR: Failed to open TCP port 22 in Windows Firewall.
    set "RC=1"
)

echo     OpenSSH Server enabled. Connect with: ssh ^<user^>^@^<vm-ip^>
goto :EOF

:FN_INSTALL_WIN_UPDATES
echo [*] Windows 11 25H2 Cumulative Update Installer
echo     KB5043080 ^> KB5124010
echo.

set "UPDDIR=%SystemDrive%\win-updates-tmp"
set "KB1_FILE=windows11.0-kb5043080-x64_953449672073f8fb99badb4cc6d5d7849b9c83e8.msu"
set "KB2_FILE=windows11.0-kb5124010-x64_95a6272121df38221bfafc90b50baa8ec3e5294e.msu"
set "URL1=https://catalog.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/d8b7f92b-bd35-4b4c-96e5-46ce984b31e0/public/windows11.0-kb5043080-x64_953449672073f8fb99badb4cc6d5d7849b9c83e8.msu"
set "URL2=https://catalog.sf.dl.delivery.mp.microsoft.com/filestreamingservice/files/518df5fb-59fb-43d7-a44f-990e150b948a/public/windows11.0-kb5124010-x64_95a6272121df38221bfafc90b50baa8ec3e5294e.msu"
set "STEP_FLAG=!UPDDIR!\step.txt"

if not exist "%UPDDIR%" mkdir "%UPDDIR%"

:: Determine current step (persisted across reboots via flag file)
set "STEP=1"
if exist "!STEP_FLAG!" <"!STEP_FLAG!" set /p STEP=

if "!STEP!"=="2"    goto _UPD_INSTALL_KB2
if not "!STEP!"=="done" goto _UPD_STEP1
echo     Both updates are already installed.
echo     Run 'winver' to confirm the installed version.
goto :EOF

:_UPD_STEP1

:: ---- Step 1: Download both MSU files ----
echo [*] Downloading KB5043080...
curl -L --progress-bar -o "%UPDDIR%\%KB1_FILE%" "%URL1%"
if %errorLevel% neq 0 (
    echo ERROR: Failed to download KB5043080. Check your internet connection.
    set "RC=1"
    goto :EOF
)

echo [*] Downloading KB5124010...
curl -L --progress-bar -o "%UPDDIR%\%KB2_FILE%" "%URL2%"
if %errorLevel% neq 0 (
    echo ERROR: Failed to download KB5124010. Check your internet connection.
    set "RC=1"
    goto :EOF
)

echo.
echo [*] Installing KB5043080...
wusa "%UPDDIR%\%KB1_FILE%" /passive /norestart
set "WUSA_RC=%errorLevel%"
:: wusa exit 0 = success, 3010 = success + reboot required, 2359302 = already installed
if !WUSA_RC! equ 2359302 (
    echo     KB5043080 is already installed. Skipping.
    >"!STEP_FLAG!" echo 2
    goto _UPD_INSTALL_KB2
)
if !WUSA_RC! neq 0 if !WUSA_RC! neq 3010 (
    echo ERROR: KB5043080 installation failed ^(exit code: !WUSA_RC!^).
    set "RC=1"
    goto :EOF
)
echo     KB5043080 installed successfully.

>"!STEP_FLAG!" echo 2

echo.
echo ============================================================
echo  Reboot required before installing KB5124010.
echo  After reboot, run this script again with the same action
echo  (menu option [7]); it continues with KB5124010.
echo ============================================================
echo.
if defined ACTION goto :EOF
set /p _RB=Reboot now? [Y/N]: 
if /i "!_RB!"=="Y" shutdown /r /t 10 /c "Rebooting after KB5043080"
goto :EOF

:_UPD_INSTALL_KB2
echo [*] Installing KB5124010...
if not exist "%UPDDIR%\%KB2_FILE%" (
    echo     KB5124010 not found in %UPDDIR%. Resetting to step 1 for re-download.
    >"!STEP_FLAG!" echo 1
    goto :EOF
)
wusa "%UPDDIR%\%KB2_FILE%" /passive /norestart
set "WUSA_RC=%errorLevel%"
if !WUSA_RC! equ 2359302 (
    echo     KB5124010 is already installed.
    goto _UPD_DONE
)
if !WUSA_RC! neq 0 if !WUSA_RC! neq 3010 (
    echo ERROR: KB5124010 installation failed ^(exit code: !WUSA_RC!^).
    set "RC=1"
    goto :EOF
)
echo     KB5124010 installed successfully.

:_UPD_DONE
>"!STEP_FLAG!" echo done
:: Clean up downloaded MSU files
del /q "%UPDDIR%\%KB1_FILE%" >nul 2>&1
del /q "%UPDDIR%\%KB2_FILE%" >nul 2>&1

echo.
echo ============================================================
echo  Both updates installed successfully!
echo  After reboot open Command Prompt and run: winver
echo ============================================================
echo.
if defined ACTION goto :EOF
set /p _RB=Reboot now? [Y/N]: 
if /i "!_RB!"=="Y" shutdown /r /t 10 /c "Rebooting after KB5124010"
goto :EOF

:FN_SETUP_AUTOLOGON
echo [*] Setting up Sysinternals AutoLogon...

set "AL_USER=%~1"
set "AL_DOMAIN=%~2"
if not defined AL_USER if not defined ACTION set /p "AL_USER=User name [%USERNAME%]: "
if not defined AL_USER if not defined ACTION set "AL_USER=%USERNAME%"
if not defined AL_USER echo     ERROR: user name required: windows-bootstrap-update.bat autologon ^<user^> [^<domain^>] & set "RC=1" & goto :EOF
if not defined AL_DOMAIN if not defined ACTION set /p "AL_DOMAIN=Domain [Enter = %USERDOMAIN%, the computer name for a local account]: "
if not defined AL_DOMAIN set "AL_DOMAIN=%USERDOMAIN%"
if defined ACTION if not defined AUTOLOGON_PASSWORD echo     ERROR: set AUTOLOGON_PASSWORD for non-interactive use & set "RC=1" & goto :EOF

set "AL_DIR=%SystemDrive%\win-tools\AutoLogon"
set "AL_ZIP=%AL_DIR%\AutoLogon.zip"
set "AL_EXE=Autologon64.exe"
if /i "%PROCESSOR_ARCHITECTURE%"=="ARM64" set "AL_EXE=Autologon64a.exe"
if not exist "%AL_DIR%" mkdir "%AL_DIR%"
if exist "%AL_DIR%\%AL_EXE%" goto _AL_RUN

echo     Downloading AutoLogon...
curl -L --progress-bar -o "%AL_ZIP%" "https://download.sysinternals.com/files/AutoLogon.zip"
if %errorLevel% neq 0 (
    echo ERROR: Failed to download AutoLogon. Check your internet connection or proxy.
    set "RC=1"
    goto :EOF
)
powershell -NoProfile -Command "Expand-Archive -LiteralPath '%AL_ZIP%' -DestinationPath '%AL_DIR%' -Force"
del /q "%AL_ZIP%" >nul 2>&1
if not exist "%AL_DIR%\%AL_EXE%" (
    echo ERROR: %AL_EXE% not found after extracting AutoLogon.
    set "RC=1"
    goto :EOF
)

:_AL_RUN
:: The password is read inside PowerShell so cmd never parses it; Autologon stores it as an LSA secret
powershell -NoProfile -Command "if ($env:AUTOLOGON_PASSWORD) { $pw = $env:AUTOLOGON_PASSWORD } else { $s = Read-Host 'Password for %AL_USER%' -AsSecureString; $pw = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }; & '%AL_DIR%\%AL_EXE%' -accepteula '%AL_USER%' '%AL_DOMAIN%' $pw; exit $LASTEXITCODE"
if %errorLevel% equ 0 (
    echo     AutoLogon configured for %AL_DOMAIN%\%AL_USER%. Reboot to apply.
) else (
    echo     ERROR: AutoLogon failed ^(exit code: %errorLevel%^).
    set "RC=1"
)
goto :EOF

:FN_APPLY_ALL
echo.
echo Applying all recommended settings...
echo.
call :FN_DISABLE_UPDATES
call :FN_DISABLE_FAST_STARTUP
call :FN_POWER_SETTINGS
call :FN_ENABLE_RDP
call :FN_ENABLE_OPENSSH
echo.
echo ============================================================
echo  All settings applied.
echo  Please reboot the VM for all changes to take effect.
echo ============================================================
goto :EOF
