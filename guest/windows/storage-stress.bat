@echo off
:: SPDX-License-Identifier: MIT
:: Copyright (c) 2026 Intel Corporation
:: All rights reserved.
::
:: storage-stress.bat
:: Read/Write stress test for the secondary virtio-blk storage device.
::
:: The host attaches a scratch qcow2 image as a second virtio-blk disk.
:: Inside Windows it appears as Disk 1 (Disk 0 = OS disk).
:: This script initialises it (if needed), then runs sequential and
:: random read/write stress passes, a WinSAT disk benchmark, and a
:: sustained mixed-I/O phase driven by PowerShell.
::
:: Usage: double-click, or run from an elevated CMD prompt.
:: Results are written to %USERPROFILE%\Desktop\storage-stress-results.txt

setlocal EnableDelayedExpansion

:: ---- User-tunable configuration ----
set "SCRATCH_DISK_NUM=1"
set "DRIVE_LETTER=C"
set "VOLUME_LABEL=VirtioScratch"
set "SEQ_FILE_SIZE_MB=1024"
set "SEQ_ITERATIONS=4"
set "RAND_CHUNK_KB=4096"
set "RAND_ITERATIONS=500"
set "SUSTAINED_SEC=300"
set "RESULTS=%USERPROFILE%\Desktop\storage-stress-results.txt"
set "TEST_DIR=%DRIVE_LETTER%:\stress_test"

echo.
echo =====================================================
echo   Virtio Storage Stress Test
echo   Disk  : %SCRATCH_DISK_NUM%   Drive : %DRIVE_LETTER%:
echo   Seq   : %SEQ_FILE_SIZE_MB% MB x %SEQ_ITERATIONS%
echo   Rand  : %RAND_CHUNK_KB% KB x %RAND_ITERATIONS%
echo   Mixed : %SUSTAINED_SEC% s sustained I/O
echo =====================================================
echo.

:: ===================================================
:: Phase 0 - Disk initialisation (first run only)
:: ===================================================
if exist "%DRIVE_LETTER%:\" (
    echo [INIT] Drive %DRIVE_LETTER%: already available - skipping diskpart.
) else (
    echo [INIT] Initialising Disk %SCRATCH_DISK_NUM% via diskpart...
    > "%TEMP%\dp_init.txt" (
        echo select disk %SCRATCH_DISK_NUM%
        echo online disk noerr
        echo attributes disk clear readonly noerr
        echo clean
        echo convert gpt
        echo create partition primary
        echo format fs=ntfs label="%VOLUME_LABEL%" quick
        echo assign letter=%DRIVE_LETTER%
        echo exit
    )
    diskpart /s "%TEMP%\dp_init.txt"
    del /q "%TEMP%\dp_init.txt" 2>nul
    if not exist "%DRIVE_LETTER%:\" (
        echo [ERROR] diskpart failed - drive %DRIVE_LETTER%: not accessible.
        echo         Make sure the VM was launched with a scratch_disk_path set
        echo         and that this script is run as Administrator.
        exit /b 1
    )
    echo [INIT] Drive %DRIVE_LETTER%: initialised and formatted.
)

if not exist "%TEST_DIR%" mkdir "%TEST_DIR%"

:: Write results header
> "%RESULTS%" (
    echo Virtio Storage Stress Test
    echo ===========================
    echo Date       : %DATE% %TIME%
    echo Drive      : %DRIVE_LETTER%:
    echo Seq file   : %SEQ_FILE_SIZE_MB% MB x %SEQ_ITERATIONS%
    echo Rand chunk : %RAND_CHUNK_KB% KB x %RAND_ITERATIONS%
    echo Mixed I/O  : %SUSTAINED_SEC% s
    echo.
)

:: ===================================================
:: Phase 1 - Sequential write
:: ===================================================
echo [SEQ-WRITE] Writing %SEQ_ITERATIONS% x %SEQ_FILE_SIZE_MB% MB files...
>> "%RESULTS%" echo --- Phase 1: Sequential Write ---
set /a "SEQ_BYTES=%SEQ_FILE_SIZE_MB% * 1048576"
set "T0=%TIME%"
for /L %%i in (1,1,%SEQ_ITERATIONS%) do (
    set "F=%TEST_DIR%\seq_%%i.dat"
    powershell -NonInteractive -NoProfile -Command ^
        "$sz=%SEQ_FILE_SIZE_MB%*1MB; $chunk=4MB; $buf=New-Object byte[] $chunk; (New-Object System.Random).NextBytes($buf); " ^
        "$fs=New-Object System.IO.FileStream('!F!',[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,65536,[IO.FileOptions]::WriteThrough); " ^
        "$written=0; while($written -lt $sz){$n=[math]::Min($chunk,$sz-$written);$fs.Write($buf,0,$n);$written+=$n}; $fs.Close();" >nul
    echo   [%%i/%SEQ_ITERATIONS%] !F!
    >> "%RESULTS%" echo [%%i/%SEQ_ITERATIONS%] !F!
)
echo   Start: %T0%  End: %TIME%
>> "%RESULTS%" echo Start: %T0%  End: %TIME%
>> "%RESULTS%" echo.

:: ===================================================
:: Phase 2 - Sequential read (re-read the same files)
:: ===================================================
echo.
echo [SEQ-READ] Reading back %SEQ_ITERATIONS% x %SEQ_FILE_SIZE_MB% MB files...
>> "%RESULTS%" echo --- Phase 2: Sequential Read ---
set "T0=%TIME%"
for /L %%i in (1,1,%SEQ_ITERATIONS%) do (
    set "F=%TEST_DIR%\seq_%%i.dat"
    if exist "!F!" (
        type "!F!" >nul
        echo   [%%i/%SEQ_ITERATIONS%] !F!
        >> "%RESULTS%" echo [%%i/%SEQ_ITERATIONS%] !F!
    )
)
echo   Start: %T0%  End: %TIME%
>> "%RESULTS%" echo Start: %T0%  End: %TIME%
>> "%RESULTS%" echo.

:: ===================================================
:: Phase 3 - Random-offset read/write via PowerShell
:: ===================================================
echo.
echo [RAND-IO] Pre-allocating pool, then %RAND_ITERATIONS% ops/worker x 4 workers (%RAND_CHUNK_KB% KB, random seek, WriteThrough/RandomAccess)...
>> "%RESULTS%" echo --- Phase 3: Random Seek I/O (%RAND_CHUNK_KB% KB chunks, %RAND_ITERATIONS% ops/worker, 4 workers) ---

:: Pre-allocate 4 pool files (each = RAND_CHUNK_KB * 64 slots); WriteThrough so they land on disk
powershell -NonInteractive -NoProfile -Command ^
    "$dir='%TEST_DIR%\rand'; New-Item -ItemType Directory -Force -Path $dir | Out-Null; " ^
    "$csz=%RAND_CHUNK_KB%*1KB; $slots=64; $fsz=[int64]$csz*$slots; $buf=New-Object byte[] $csz; " ^
    "1..4 | ForEach-Object { " ^
    "  $pf=[IO.Path]::Combine($dir,'pool_'+$_+'.bin'); " ^
    "  $fs=New-Object System.IO.FileStream($pf,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,$csz,[IO.FileOptions]::WriteThrough); " ^
    "  $written=0; while($written -lt $fsz){$n=[math]::Min($csz,$fsz-$written);$fs.Write($buf,0,$n);$written+=$n}; " ^
    "  $fs.Close(); Write-Host ('  pool_'+$_+'.bin  '+[math]::Round($fsz/1MB)+' MB') " ^
    "};"

:: 4 parallel workers: random file + random seek offset + WriteThrough writes + RandomAccess reads
powershell -NonInteractive -NoProfile -Command ^
    "$dir='%TEST_DIR%\rand'; " ^
    "$csz=%RAND_CHUNK_KB%*1KB; $slots=64; $iters=%RAND_ITERATIONS%; " ^
    "$jobs=1..4 | ForEach-Object { " ^
    "  $id=$_; " ^
    "  Start-Job -ScriptBlock { " ^
    "    param($d,$csz,$slots,$iters,$id) " ^
    "    $rng=New-Object System.Random; $buf=New-Object byte[] $csz; $rng.NextBytes($buf); " ^
    "    $w=0; $r=0; $sw=[System.Diagnostics.Stopwatch]::StartNew(); " ^
    "    for ($i=0; $i -lt $iters; $i++) { " ^
    "      $pf=[IO.Path]::Combine($d,'pool_'+$rng.Next(1,5)+'.bin'); " ^
    "      $offset=[int64]$rng.Next(0,$slots)*$csz; " ^
    "      if ($rng.Next(0,2) -eq 0) { " ^
    "        $rng.NextBytes($buf); " ^
    "        $fs=New-Object System.IO.FileStream($pf,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite,$csz,[IO.FileOptions]::WriteThrough); " ^
    "        $fs.Seek($offset,[IO.SeekOrigin]::Begin)|Out-Null; $fs.Write($buf,0,$csz); $fs.Close(); $w++ " ^
    "      } else { " ^
    "        $fs=New-Object System.IO.FileStream($pf,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite,$csz,[IO.FileOptions]::RandomAccess); " ^
    "        $fs.Seek($offset,[IO.SeekOrigin]::Begin)|Out-Null; $null=$fs.Read($buf,0,$csz); $fs.Close(); $r++ " ^
    "      } " ^
    "    }; " ^
    "    [pscustomobject]@{w=$w;r=$r;secs=$sw.Elapsed.TotalSeconds} " ^
    "  } -ArgumentList $dir,$csz,$slots,$iters,$id " ^
    "}; " ^
    "$res=$jobs|Wait-Job|Receive-Job; $jobs|Remove-Job; " ^
    "$tw=($res|Measure-Object w -Sum).Sum; $tr=($res|Measure-Object r -Sum).Sum; " ^
    "$secs=($res|Sort-Object secs -Descending|Select-Object -First 1).secs; " ^
    "$ops=$tw+$tr; $iops=[math]::Round($ops/$secs); " ^
    "$mbps=[math]::Round($ops*($csz/1MB)/$secs,1); " ^
    "Write-Host ('  Writes: '+$tw+'  Reads: '+$tr+'  IOPS: '+$iops+'  Throughput: '+$mbps+' MB/s'); " ^
    "Add-Content '%RESULTS%' ('Writes: '+$tw+'  Reads: '+$tr+'  IOPS: '+$iops+'  Throughput: '+$mbps+' MB/s'); " ^
    "Add-Content '%RESULTS%' '';"
>> "%RESULTS%" echo.

:: ===================================================
:: Phase 4 - WinSAT disk benchmark
:: ===================================================
echo.
echo [WINSAT] Running WinSAT disk benchmark on %DRIVE_LETTER%:...
>> "%RESULTS%" echo --- Phase 4: WinSAT Disk Benchmark ---
winsat disk -seq -read  -drive %DRIVE_LETTER% >> "%RESULTS%" 2>&1
winsat disk -seq -write -drive %DRIVE_LETTER% >> "%RESULTS%" 2>&1
winsat disk -ran -ransize 4096 -drive %DRIVE_LETTER% >> "%RESULTS%" 2>&1
>> "%RESULTS%" echo.

:: ===================================================
:: Phase 5 - Sustained mixed I/O (PowerShell, timed)
:: ===================================================
echo.
echo [SUSTAINED] Mixed read/write for %SUSTAINED_SEC% seconds (4 workers, random seek, WriteThrough/RandomAccess)...
>> "%RESULTS%" echo --- Phase 5: Sustained Mixed I/O (%SUSTAINED_SEC% s, 4 workers, random seek) ---

:: Pre-allocate 8 pool files (each = RAND_CHUNK_KB * 32 slots) for the sustained phase
powershell -NonInteractive -NoProfile -Command ^
    "$dir='%TEST_DIR%\ps'; New-Item -ItemType Directory -Force -Path $dir | Out-Null; " ^
    "$csz=%RAND_CHUNK_KB%*1KB; $slots=32; $fsz=[int64]$csz*$slots; $buf=New-Object byte[] $csz; " ^
    "1..8 | ForEach-Object { " ^
    "  $pf=[IO.Path]::Combine($dir,'pool_'+$_+'.bin'); " ^
    "  $fs=New-Object System.IO.FileStream($pf,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None,$csz,[IO.FileOptions]::WriteThrough); " ^
    "  $written=0; while($written -lt $fsz){$n=[math]::Min($csz,$fsz-$written);$fs.Write($buf,0,$n);$written+=$n}; " ^
    "  $fs.Close(); Write-Host ('  pool_'+$_+'.bin  '+[math]::Round($fsz/1MB)+' MB') " ^
    "};"

:: 4 parallel workers: random file pick + random seek + 50/50 read-or-write for SUSTAINED_SEC seconds
powershell -NonInteractive -NoProfile -Command ^
    "$dir='%TEST_DIR%\ps'; $sec=%SUSTAINED_SEC%; $csz=%RAND_CHUNK_KB%*1KB; $slots=32; " ^
    "$jobs=1..4 | ForEach-Object { " ^
    "  $id=$_; " ^
    "  Start-Job -ScriptBlock { " ^
    "    param($d,$s,$csz,$slots,$id) " ^
    "    $rng=New-Object System.Random; $buf=New-Object byte[] $csz; $rng.NextBytes($buf); " ^
    "    $w=0; $r=0; $sw=[System.Diagnostics.Stopwatch]::StartNew(); " ^
    "    while ($sw.Elapsed.TotalSeconds -lt $s) { " ^
    "      $pf=[IO.Path]::Combine($d,'pool_'+$rng.Next(1,9)+'.bin'); " ^
    "      $offset=[int64]$rng.Next(0,$slots)*$csz; " ^
    "      if ($rng.Next(0,2) -eq 0) { " ^
    "        $rng.NextBytes($buf); " ^
    "        $fs=New-Object System.IO.FileStream($pf,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite,$csz,[IO.FileOptions]::WriteThrough); " ^
    "        $fs.Seek($offset,[IO.SeekOrigin]::Begin)|Out-Null; $fs.Write($buf,0,$csz); $fs.Close(); $w++ " ^
    "      } else { " ^
    "        $fs=New-Object System.IO.FileStream($pf,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite,$csz,[IO.FileOptions]::RandomAccess); " ^
    "        $fs.Seek($offset,[IO.SeekOrigin]::Begin)|Out-Null; $null=$fs.Read($buf,0,$csz); $fs.Close(); $r++ " ^
    "      } " ^
    "    }; " ^
    "    [pscustomobject]@{w=$w;r=$r;secs=$sw.Elapsed.TotalSeconds} " ^
    "  } -ArgumentList $dir,$sec,$csz,$slots,$id " ^
    "}; " ^
    "$res=$jobs|Wait-Job|Receive-Job; $jobs|Remove-Job; " ^
    "$tw=($res|Measure-Object w -Sum).Sum; $tr=($res|Measure-Object r -Sum).Sum; " ^
    "$secs=($res|Sort-Object secs -Descending|Select-Object -First 1).secs; " ^
    "$ops=$tw+$tr; $iops=[math]::Round($ops/$secs); " ^
    "$mbps=[math]::Round($ops*($csz/1MB)/$secs,1); " ^
    "Write-Host ('  Write: '+$tw+' ops  Read: '+$tr+' ops  IOPS: '+$iops+'  Throughput: '+$mbps+' MB/s'); " ^
    "Add-Content '%RESULTS%' ('Write: '+$tw+' ops  Read: '+$tr+' ops  IOPS: '+$iops+'  Throughput: '+$mbps+' MB/s'); " ^
    "Add-Content '%RESULTS%' '';"

:: ===================================================
:: Cleanup
:: ===================================================
echo.
echo [CLEAN] Removing test files from %TEST_DIR%...
rmdir /s /q "%TEST_DIR%" 2>nul
echo [CLEAN] Done.

echo.
echo =====================================================
echo   All phases complete.
echo   Results saved to:
echo   %RESULTS%
echo =====================================================
endlocal
