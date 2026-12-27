#Requires -Version 7.0
<#
VI Repack - Global Inclusive Entire Game Dir Rollout (BC4/BC5/BC7, Minimal VRAM) - v4
Changes from v3:
- Removed mips=1 filter (now catches ALL large textures regardless of mip count)
- Added 30-second countdown between packs with [P]ause / [R]esume / [X]it+Save
- Added auto-resume from state file on restart
- Restored throttled progress bars (safe in pwsh.exe black console)
- All file checks use .NET (no Test-Path) to prevent NewerThan binding bug
#>
[CmdletBinding()]
param(
    [ValidateSet('Build','Rollback')]
    [string]$Action = 'Build',
    [int]$MaxFiles = 0,
    [int]$MaxTexturesPerFile = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Root = 'C:\VI\Repack'
$GameDir = 'C:\Games\GTA 6\Game'
$OpenRage = Join-Path $Root 'tools\openrage\build-main\openrage-cli-main.exe'
$TexConv = Join-Path $Root 'downloads\directxtex\texconv.exe'
$BackupRoot = Join-Path $Root 'backups\global-rollout'
$LogsRoot = Join-Path $Root 'logs'
$StateFile = Join-Path $LogsRoot 'global-rollout-state.json'

if (-not [System.IO.Directory]::Exists($LogsRoot)) { [System.IO.Directory]::CreateDirectory($LogsRoot) | Out-Null }
if (-not [System.IO.Directory]::Exists($BackupRoot)) { [System.IO.Directory]::CreateDirectory($BackupRoot) | Out-Null }

$LogStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$LogFile = Join-Path $LogsRoot "global-run-$LogStamp.log"
Start-Transcript -Path $LogFile -Append -Force | Out-Null
Write-Host "Logging started: $LogFile" -ForegroundColor DarkGray

function Format-Duration([TimeSpan]$ts) {
    if ($ts.TotalHours -ge 1) { return ('{0:00}:{1:00}:{2:00}' -f [int]$ts.Hours, [int]$ts.Minutes, [int]$ts.Seconds) }
    return ('{0:00}:{1:00}' -f [int]$ts.Minutes, [int]$ts.Seconds)
}

try {
    function Ensure-Directory([string]$Path) {
        if (-not [System.IO.Directory]::Exists($Path)) { [System.IO.Directory]::CreateDirectory($Path) | Out-Null }
    }

    function Invoke-CapturedProcess {
        param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$StdOutPath, [Parameter(Mandatory)][string]$StdErrPath, [string]$WorkingDirectory = '')
        if (-not [System.IO.File]::Exists($Exe)) { throw "Executable not found: $Exe" }
        Ensure-Directory (Split-Path -Parent $StdOutPath); Ensure-Directory (Split-Path -Parent $StdErrPath)
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $Exe; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
        foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add([string]$arg) }
        $proc = [System.Diagnostics.Process]::new(); $proc.StartInfo = $psi
        try {
            if (-not $proc.Start()) { throw "Could not start: $Exe" }
            $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
            $stderrTask = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit(600000)) { $proc.Kill($true); throw "Process timed out after 10 minutes." }
            $stdout = $stdoutTask.GetAwaiter().GetResult()
            $stderr = $stderrTask.GetAwaiter().GetResult()
            [System.IO.File]::WriteAllText($StdOutPath, $stdout, [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::WriteAllText($StdErrPath, $stderr, [System.Text.UTF8Encoding]::new($false))
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $stdout; StdErr = $stderr }
        } finally { $proc.Dispose() }
    }

    function Get-EligibleTextures([string]$InfoText) {
        $eligible = @()
        $targetFormats = @('Bc4Unorm', 'Bc5Unorm', 'Bc7Unorm')
        $pattern = '(?m)^\s*(?<index>\d+)\s+(?<hash>\S+)\s+(?<width>\d+)x(?<height>\d+)\s+(?<format>\S+)\s+\(0x[0-9A-Fa-f]+\)\s+(?<body>\S+)\s+(?<read>yes|no),\s*(?<mips>\d+)\s+mip\(s\)'
        foreach ($m in [regex]::Matches($InfoText, $pattern)) {
            if ($targetFormats -contains $m.Groups['format'].Value -and
                $m.Groups['body'].Value -eq 'zlib' -and
                $m.Groups['read'].Value -eq 'yes') {
                $eligible += [pscustomobject]@{
                    Index  = [int]$m.Groups['index'].Value
                    Hash   = $m.Groups['hash'].Value
                    Width  = [int]$m.Groups['width'].Value
                    Height = [int]$m.Groups['height'].Value
                    Format = $m.Groups['format'].Value
                }
            }
        }
        return $eligible
    }

    if (-not [System.IO.File]::Exists($OpenRage)) { throw "OpenRage CLI not found: $OpenRage" }
    if (-not [System.IO.File]::Exists($TexConv)) { throw "DirectXTex texconv not found: $TexConv" }
    if (-not [System.IO.Directory]::Exists($GameDir)) { throw "Game directory not found: $GameDir" }

    # ==============================================================================
    # ACTION: ROLLBACK
    # ==============================================================================
    if ($Action -eq 'Rollback') {
        if ([System.IO.File]::Exists($StateFile)) { Remove-Item $StateFile -Force }
        Write-Host "Restoring all files from global backup..." -ForegroundColor Cyan
        $backups = @(Get-ChildItem -LiteralPath $BackupRoot -Recurse -File)
        $count = 0
        foreach ($b in $backups) {
            $relative = $b.FullName.Substring($BackupRoot.Length).TrimStart('\')
            $target = Join-Path $GameDir $relative
            Ensure-Directory (Split-Path -Parent $target)
            Copy-Item -LiteralPath $b.FullName -Destination $target -Force
            $count++
            Write-Host "  Restored: $relative" -ForegroundColor DarkGray
        }
        Write-Host "ROLLBACK COMPLETE. $count files restored." -ForegroundColor Green
        exit 0
    }

    # ==============================================================================
    # ACTION: BUILD (Global Rollout with Pause/Resume)
    # ==============================================================================
    Write-Host "[1/3] Scanning game directory for texture packs..." -ForegroundColor Cyan
    $packs = @(Get-ChildItem -LiteralPath $GameDir -Recurse -File -Include '*.ttpf','*.tpf' -ErrorAction SilentlyContinue)
    if ($packs.Count -eq 0) { throw "No .ttpf or .tpf files found in $GameDir" }
    if ($MaxFiles -gt 0 -and $packs.Count -gt $MaxFiles) {
        Write-Host "Limiting scan to first $MaxFiles files." -ForegroundColor Yellow
        $packs = $packs[0..($MaxFiles-1)]
    }

    $ResumeIndex = 0
    if ([System.IO.File]::Exists($StateFile)) {
        $state = Get-Content $StateFile -Raw | ConvertFrom-Json
        $ResumeIndex = [int]$state.LastIndex + 1
        Write-Host "Resuming from saved state. Skipped $ResumeIndex completed packs." -ForegroundColor Yellow
    }

    Write-Host "[2/3] Processing $($packs.Count) texture packs globally..." -ForegroundColor Cyan
    $globalTotal = $packs.Count
    $globalProcessed = 0
    $globalDeployed = 0
    $globalFailedFiles = 0
    $globalFailedTextures = 0
    $globalSkippedTextures = 0
    $globalStart = Get-Date

    for ($i = 0; $i -lt $packs.Count; $i++) {
        $pack = $packs[$i]
        if ($i -lt $ResumeIndex) { continue }
        $globalProcessed++

        $gElapsed = (Get-Date) - $globalStart
        $gRemain = if ($globalProcessed -gt 0) { [TimeSpan]::FromSeconds($gElapsed.TotalSeconds * (($globalTotal - $globalProcessed) / $globalProcessed)) } else { [TimeSpan]::Zero }
        $globalPercent = [int](($globalProcessed / $globalTotal) * 100)
        Write-Progress -Activity "Global Rollout ($globalProcessed/$globalTotal)" -Status "ETA ~$(Format-Duration $gRemain) | Deployed $globalDeployed | Failed $globalFailedFiles" -PercentComplete $globalPercent -CurrentOperation $pack.Name
        Write-Host "[$globalProcessed/$globalTotal] $($pack.Name) | ETA: ~$(Format-Duration $gRemain)" -ForegroundColor Cyan

        $safeName = ($pack.BaseName -replace '[^\w\-]','_')
        $jobDir = Join-Path $Root "working\global-rollout\${safeName}_$LogStamp"
        $exportRoot = Join-Path $jobDir 'export'
        $pngRoot = Join-Path $jobDir 'png'
        $errLog = Join-Path $jobDir 'errors.log'
        Ensure-Directory $exportRoot; Ensure-Directory $pngRoot

        try {
            $infoOut = Join-Path $jobDir 'info.txt'
            $infoErr = Join-Path $jobDir 'info.err.txt'
            $info = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','info',$pack.FullName) -StdOutPath $infoOut -StdErrPath $infoErr -WorkingDirectory $Root
            if ($info.ExitCode -ne 0) { throw "OpenRage info failed (exit $($info.ExitCode))" }

            $eligible = @(Get-EligibleTextures $info.StdOut)
            if ($eligible.Count -eq 0) {
                @{ LastIndex = $i; LastPackName = $pack.Name } | ConvertTo-Json | Set-Content $StateFile -Force
                continue
            }
            if ($MaxTexturesPerFile -gt 0 -and $eligible.Count -gt $MaxTexturesPerFile) {
                $eligible = $eligible[0..($MaxTexturesPerFile-1)]
            }

            $relativePath = $pack.FullName.Substring($GameDir.Length).TrimStart('\')
            $backupPath = Join-Path $BackupRoot $relativePath
            Ensure-Directory (Split-Path -Parent $backupPath)
            if (-not [System.IO.File]::Exists($backupPath)) {
                Copy-Item -LiteralPath $pack.FullName -Destination $backupPath -Force
            }

            $workPack = Join-Path $jobDir 'work.ttpf'
            Copy-Item -LiteralPath $pack.FullName -Destination $workPack -Force

            $localTotal = $eligible.Count
            $localProcessed = 0
            $localFailed = 0
            $localSkipped = 0
            $localSucceeded = 0
            $fileStart = Get-Date

            foreach ($tex in $eligible) {
                $localProcessed++
                if ($tex.Width -le 854 -and $tex.Height -le 480) {
                    $localSkipped++; $globalSkippedTextures++; continue
                }
                $scale = [Math]::Min((854.0 / $tex.Width), (480.0 / $tex.Height))
                $targetW = [int][Math]::Max(1, [Math]::Round($tex.Width * $scale))
                $targetH = [int][Math]::Max(1, [Math]::Round($tex.Height * $scale))

                if (($localProcessed % 10) -eq 0 -or $localProcessed -eq $localTotal) {
                    $localPercent = [int](($localProcessed / $localTotal) * 100)
                    $fElapsed = (Get-Date) - $fileStart
                    $fRemain = if ($localProcessed -gt 0) { [TimeSpan]::FromSeconds($fElapsed.TotalSeconds * (($localTotal - $localProcessed) / $localProcessed)) } else { [TimeSpan]::Zero }
                    Write-Progress -Activity "Processing $($pack.Name) ($localProcessed/$localTotal)" -Status "ETA ~$(Format-Duration $fRemain)" -PercentComplete $localPercent
                }

                try {
                    $texExportDir = Join-Path $exportRoot "tex_$localProcessed"
                    Ensure-Directory $texExportDir
                    $exp = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','export',$workPack,$texExportDir,'--format','dds','--index',[string]$tex.Index) -StdOutPath (Join-Path $jobDir "exp_$localProcessed.out.txt") -StdErrPath (Join-Path $jobDir "exp_$localProcessed.err.txt") -WorkingDirectory $Root
                    if ($exp.ExitCode -ne 0) { throw "export exit=$($exp.ExitCode)" }
                    $ddsFiles = @(Get-ChildItem -LiteralPath $texExportDir -File -Filter '*.dds' -ErrorAction Stop)
                    if ($ddsFiles.Count -eq 0) { throw "no dds in $texExportDir" }
                    $sourceDds = $ddsFiles | Select-Object -First 1

                    $texPngDir = Join-Path $pngRoot "tex_$localProcessed"
                    Ensure-Directory $texPngDir
                    $res = Invoke-CapturedProcess -Exe $TexConv -Arguments @('-w',[string]$targetW,'-h',[string]$targetH,'-ft','png','-y','-o',$texPngDir,$sourceDds.FullName) -StdOutPath (Join-Path $jobDir "res_$localProcessed.out.txt") -StdErrPath (Join-Path $jobDir "res_$localProcessed.err.txt") -WorkingDirectory $Root
                    if ($res.ExitCode -ne 0) { throw "resize exit=$($res.ExitCode)" }
                    $pngFiles = @(Get-ChildItem -LiteralPath $texPngDir -File -Filter '*.png' -ErrorAction Stop)
                    if ($pngFiles.Count -eq 0) { throw "no png in $texPngDir" }
                    $resizedPng = $pngFiles | Select-Object -First 1

                    $nextPack = Join-Path $jobDir "work_next.ttpf"
                    $rep = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','replace',$workPack,$tex.Hash,$resizedPng.FullName,'-o',$nextPack,'--mips','1','--quality','high','--filter','lanczos3','--allow-npot') -StdOutPath (Join-Path $jobDir "rep_$localProcessed.out.txt") -StdErrPath (Join-Path $jobDir "rep_$localProcessed.err.txt") -WorkingDirectory $Root
                    if ($rep.ExitCode -ne 0) { throw "replace exit=$($rep.ExitCode)" }
                    if (-not [System.IO.File]::Exists($nextPack)) { throw "replace produced no output" }
                    Remove-Item -LiteralPath $workPack -Force -ErrorAction SilentlyContinue
                    Move-Item -LiteralPath $nextPack -Destination $workPack -Force
                    $localSucceeded++
                } catch {
                    $localFailed++; $globalFailedTextures++
                    $msg = "[$localProcessed/$localTotal] $($tex.Hash) ($($tex.Format) $($tex.Width)x$($tex.Height)): $($_.Exception.Message)"
                    Add-Content -LiteralPath $errLog -Value $msg -Encoding utf8
                }
            }
            Write-Progress -Activity "Processing $($pack.Name)" -Completed

            if ($localSucceeded -eq 0) {
                if ($localFailed -gt 0) {
                    $globalFailedFiles++
                    Write-Host "  [!] $($pack.Name): $localFailed failed, $localSkipped skipped (left original)" -ForegroundColor Yellow
                }
            } else {
                $verifyOut = Join-Path $jobDir 'verify.txt'
                $verifyErr = Join-Path $jobDir 'verify.err.txt'
                $verify = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','info',$workPack) -StdOutPath $verifyOut -StdErrPath $verifyErr -WorkingDirectory $Root
                if ($verify.ExitCode -eq 0 -and $verify.StdOut -match 'texture\(s\)') {
                    Copy-Item -LiteralPath $workPack -Destination $pack.FullName -Force
                    $globalDeployed++
                    $packElapsed = (Get-Date) - $fileStart
                    Write-Host "  [+] $($pack.Name): $localSucceeded optimized, $localSkipped skipped (took $(Format-Duration $packElapsed))" -ForegroundColor Green
                } else {
                    $globalFailedFiles++
                    Write-Host "  [!] $($pack.Name): verification FAILED, live file untouched" -ForegroundColor Red
                }
            }
        } catch {
            $globalFailedFiles++
            Add-Content -LiteralPath $errLog -Value "PACK-LEVEL: $($_.Exception.Message)" -Encoding utf8
            Write-Host "  [!] $($pack.Name): $($_.Exception.Message)" -ForegroundColor Red
        } finally {
            if ([System.IO.Directory]::Exists($jobDir)) { Remove-Item -LiteralPath $jobDir -Recurse -Force -ErrorAction SilentlyContinue }
        }

        @{ LastIndex = $i; LastPackName = $pack.Name; Timestamp = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content $StateFile -Force

        # --- 30-second countdown with pause ---
        $paused = $false
        for ($s = 30; $s -gt 0; $s--) {
            Write-Host "`r  Next pack in $s seconds... Press [P] to pause.  " -NoNewline -ForegroundColor DarkCyan
            Start-Sleep -Milliseconds 500
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.KeyChar -eq 'P' -or $k.KeyChar -eq 'p') { $paused = $true; break }
                }
            } catch {}
        }
        Write-Host ""

        if ($paused) {
            Write-Host "  PAUSED. [R]esume | [X] Save & Exit" -ForegroundColor Yellow
            while ($true) {
                try {
                    if ([Console]::KeyAvailable) {
                        $pk = [Console]::ReadKey($true)
                        if ($pk.KeyChar -eq 'R' -or $pk.KeyChar -eq 'r') { Write-Host "  Resuming..." -ForegroundColor Green; break }
                        if ($pk.KeyChar -eq 'X' -or $pk.KeyChar -eq 'x') { Write-Host "  State saved. Safe to close terminal." -ForegroundColor Red; exit 0 }
                    }
                } catch { break }
                Start-Sleep -Milliseconds 200
            }
        }
    }

    Write-Progress -Activity "Global Rollout" -Completed
    if ([System.IO.File]::Exists($StateFile)) { Remove-Item $StateFile -Force }

    $totalElapsed = (Get-Date) - $globalStart
    Write-Host ''
    Write-Host "GLOBAL ROLLOUT COMPLETE." -ForegroundColor Green
    Write-Host "Files scanned   : $globalProcessed" -ForegroundColor Cyan
    Write-Host "Files deployed  : $globalDeployed" -ForegroundColor Green
    Write-Host "Files w/ errors : $globalFailedFiles" -ForegroundColor $(if ($globalFailedFiles -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "Textures failed : $globalFailedTextures" -ForegroundColor $(if ($globalFailedTextures -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "Textures skipped: $globalSkippedTextures (already <=854x480)" -ForegroundColor DarkGray
    Write-Host "Total time      : $(Format-Duration $totalElapsed)" -ForegroundColor Cyan
    Write-Host "Backups saved to: $BackupRoot" -ForegroundColor DarkGray
    Write-Host ''
    Write-Host 'To rollback all changes, run:'
    Write-Host 'pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\VI\Repack\RUN-GLOBAL-BATCH.ps1" -Action Rollback'

} finally {
    Stop-Transcript | Out-Null
    Write-Host "Log saved to: $LogFile" -ForegroundColor Cyan
}