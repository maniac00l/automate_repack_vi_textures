#Requires -Version 7.0
<#
VI Repack - Global Inclusive Entire Game Dir Rollout (BC4/BC5/BC7, Minimal VRAM) - v8 FINAL
Architectural fixes:
- Deterministic resume via sorted FullName + HashSet of completed relative paths.
- Non-blocking pause check (no artificial 15s stall).
- Centralized error logging (survives jobDir cleanup).
- In-memory process capture (eliminates thousands of tiny stdout/stderr files).
- Throttled Write-Progress (every 5 textures).
- Startup cleanup of orphaned working directories.
- Safe console input handling.
- Output file size verification before deploy.
#>
[CmdletBinding()]
param(
    [ValidateSet('Build', 'Rollback')]
    [string]$Action = 'Build',
    [int]$MaxFiles = 0,
    [int]$MaxTexturesPerFile = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Root       = 'C:\VI\Repack'
$GameDir    = 'C:\Games\GTA 6\Game'
$OpenRage   = Join-Path $Root 'tools\openrage\build-main\openrage-cli-main.exe'
$TexConv    = Join-Path $Root 'downloads\directxtex\texconv.exe'
$BackupRoot = Join-Path $Root 'backups\global-rollout'
$WorkRoot   = Join-Path $Root 'working\global-rollout'
$LogsRoot   = Join-Path $Root 'logs'
$StateFile  = Join-Path $LogsRoot 'global-rollout-state.json'

function Ensure-Directory([string]$Path) {
    if (-not [System.IO.Directory]::Exists($Path)) {
        [System.IO.Directory]::CreateDirectory($Path) | Out-Null
    }
}

Ensure-Directory $LogsRoot
Ensure-Directory $BackupRoot
Ensure-Directory $WorkRoot

$LogStamp     = Get-Date -Format 'yyyyMMdd_HHmmss'
$LogFile      = Join-Path $LogsRoot "global-run-$LogStamp.log"
$GlobalErrLog = Join-Path $LogsRoot "global-errors-$LogStamp.log"

Start-Transcript -Path $LogFile -Append -Force | Out-Null
Write-Host "Logging started: $LogFile" -ForegroundColor DarkGray

function Format-Duration([TimeSpan]$ts) {
    if ($ts.TotalHours -ge 1) {
        return ('{0:00}:{1:00}:{2:00}' -f [int]$ts.Hours, [int]$ts.Minutes, [int]$ts.Seconds)
    }
    return ('{0:00}:{1:00}' -f [int]$ts.Minutes, [int]$ts.Seconds)
}

function Test-PauseKey {
    try {
        if ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.KeyChar -eq 'P' -or $k.KeyChar -eq 'p') {
                Write-Host "`n  PAUSED. Press [R] to Resume or [X] to Save & Exit..." -ForegroundColor Yellow
                while ($true) {
                    if ([Console]::KeyAvailable) {
                        $pk = [Console]::ReadKey($true)
                        if ($pk.KeyChar -eq 'R' -or $pk.KeyChar -eq 'r') {
                            Write-Host "  Resuming..." -ForegroundColor Green
                            return $false
                        }
                        if ($pk.KeyChar -eq 'X' -or $pk.KeyChar -eq 'x') {
                            Write-Host "  State saved. Exiting safely." -ForegroundColor Red
                            return $true
                        }
                    }
                    Start-Sleep -Milliseconds 150
                }
            }
        }
    } catch {}
    return $false
}

function Invoke-FastProcess {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$WorkingDirectory = ''
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName               = $Exe
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add([string]$arg) }
    
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    try {
        if (-not $proc.Start()) { throw "Could not start process: $Exe" }
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(600000)) {
            $proc.Kill($true)
            throw "Process timed out after 10 minutes: $Exe"
        }
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdoutTask.GetAwaiter().GetResult()
            StdErr   = $stderrTask.GetAwaiter().GetResult()
        }
    } finally {
        $proc.Dispose()
    }
}

function Get-EligibleTextures([string]$InfoText) {
    $eligible = [System.Collections.Generic.List[object]]::new()
    $targetFormats = @('Bc4Unorm', 'Bc5Unorm', 'Bc7Unorm')
    $pattern = '(?m)^\s*(?<index>\d+)\s+(?<hash>\S+)\s+(?<width>\d+)x(?<height>\d+)\s+(?<format>\S+)\s+\(0x[0-9A-Fa-f]+\)\s+(?<body>\S+)\s+(?<read>yes|no),\s*(?<mips>\d+)\s+mip\(s\)'
    foreach ($m in [regex]::Matches($InfoText, $pattern)) {
        if ($targetFormats -contains $m.Groups['format'].Value -and
            $m.Groups['body'].Value -eq 'zlib' -and
            $m.Groups['read'].Value -eq 'yes') {
            $eligible.Add([pscustomobject]@{
                Index  = [int]$m.Groups['index'].Value
                Hash   = $m.Groups['hash'].Value
                Width  = [int]$m.Groups['width'].Value
                Height = [int]$m.Groups['height'].Value
                Format = $m.Groups['format'].Value
            })
        }
    }
    return $eligible
}

function Save-RolloutState([System.Collections.Generic.HashSet[string]]$CompletedSet) {
    $payload = [pscustomobject]@{
        UpdatedAt      = (Get-Date).ToString('o')
        CompletedCount = $CompletedSet.Count
        CompletedPaths = @($CompletedSet)
    }
    $payload | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $StateFile -Force -Encoding utf8
}

try {
    if (-not [System.IO.File]::Exists($OpenRage)) { throw "OpenRage CLI not found: $OpenRage" }
    if (-not [System.IO.File]::Exists($TexConv))  { throw "DirectXTex texconv not found: $TexConv" }
    if (-not [System.IO.Directory]::Exists($GameDir)) { throw "Game directory not found: $GameDir" }

    # FIX 7: Clean up orphaned temp directories from any previous interrupted runs
    Get-ChildItem -LiteralPath $WorkRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }

    # ==============================================================================
    # ACTION: ROLLBACK
    # ==============================================================================
    if ($Action -eq 'Rollback') {
        if ([System.IO.File]::Exists($StateFile)) { Remove-Item -LiteralPath $StateFile -Force }
        Write-Host "Restoring all files from global backup..." -ForegroundColor Cyan
        $backups = @(Get-ChildItem -LiteralPath $BackupRoot -Recurse -File | Sort-Object FullName)
        $count = 0
        foreach ($b in $backups) {
            $relative = $b.FullName.Substring($BackupRoot.Length).TrimStart('\')
            $target   = Join-Path $GameDir $relative
            Ensure-Directory (Split-Path -Parent $target)
            Copy-Item -LiteralPath $b.FullName -Destination $target -Force
            $count++
            if ($count % 10 -eq 0 -or $count -eq $backups.Count) {
                Write-Progress -Activity "Restoring Backups" -Status "$count/$($backups.Count) | $relative" -PercentComplete (($count / [math]::Max(1, $backups.Count)) * 100)
            }
        }
        Write-Progress -Activity "Restoring Backups" -Completed
        Write-Host "ROLLBACK COMPLETE. $count files restored." -ForegroundColor Green
        exit 0
    }

    # ==============================================================================
    # ACTION: BUILD (Global Rollout)
    # ==============================================================================
    Write-Host "[1/3] Scanning game directory for texture packs..." -ForegroundColor Cyan
    
    # FIX 2: Sort deterministically by FullName
    $packs = @(
        Get-ChildItem -LiteralPath $GameDir -Recurse -File -Include '*.ttpf', '*.tpf' -ErrorAction SilentlyContinue |
        Sort-Object FullName
    )
    
    if ($packs.Count -eq 0) { throw "No .ttpf or .tpf files found in $GameDir" }
    if ($MaxFiles -gt 0 -and $packs.Count -gt $MaxFiles) {
        Write-Host "Limiting scan to first $MaxFiles files." -ForegroundColor Yellow
        $packs = $packs[0..($MaxFiles - 1)]
    }

    # FIX 2: Load deterministic path-based resume state
    $completedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ([System.IO.File]::Exists($StateFile)) {
        try {
            $state = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            if ($null -ne $state.CompletedPaths) {
                foreach ($p in $state.CompletedPaths) { [void]$completedPaths.Add([string]$p) }
            }
            Write-Host "Resuming from saved state ($($completedPaths.Count) packs already completed)." -ForegroundColor Yellow
        } catch {
            Write-Host "Warning: Could not parse state file, starting fresh." -ForegroundColor Yellow
        }
    }

    Write-Host "[2/3] Processing $($packs.Count) texture packs globally (Press [P] anytime to pause)..." -ForegroundColor Cyan
    
    $globalTotal           = $packs.Count
    $globalDeployed        = 0
    $globalFailedFiles     = 0
    $globalFailedTextures  = 0
    $globalSkippedTextures = 0
    $globalOptimized       = 0
    $globalStart           = Get-Date
    $packDurations         = [System.Collections.Generic.List[TimeSpan]]::new()

    for ($i = 0; $i -lt $packs.Count; $i++) {
        # FIX 1: Non-blocking pause check (no artificial stall)
        if (Test-PauseKey) { exit 0 }
        
        $pack         = $packs[$i]
        $relativePath = $pack.FullName.Substring($GameDir.Length).TrimStart('\')
        
        if ($completedPaths.Contains($relativePath)) { continue }

        $packStart = Get-Date
        $etaStr    = 'calculating...'
        if ($packDurations.Count -ge 1) {
            $recent         = $packDurations | Select-Object -Last ([Math]::Min(5, $packDurations.Count))
            $avgSeconds     = ($recent | Measure-Object -Property TotalSeconds -Average).Average
            $remainingPacks = $globalTotal - ($i + 1)
            $etaStr         = Format-Duration ([TimeSpan]::FromSeconds($avgSeconds * $remainingPacks))
        }

        $globalPercent = [int]((($i + 1) / $globalTotal) * 100)
        Write-Progress -Id 1 -Activity "Global Rollout" -Status "Pack $($i+1)/$globalTotal | ETA ~$etaStr | Deployed $globalDeployed" -PercentComplete $globalPercent -CurrentOperation $relativePath

        $safeName   = ($pack.BaseName -replace '[^\w\-]', '_')
        $jobDir     = Join-Path $WorkRoot "${safeName}_$i"
        $exportRoot = Join-Path $jobDir 'export'
        $pngRoot    = Join-Path $jobDir 'png'
        Ensure-Directory $exportRoot
        Ensure-Directory $pngRoot

        try {
            # FIX 4: In-memory process capture
            $info = Invoke-FastProcess -Exe $OpenRage -Arguments @('ttpf', 'info', $pack.FullName) -WorkingDirectory $Root
            if ($info.ExitCode -ne 0) {
                throw "OpenRage info failed (exit $($info.ExitCode)): $($info.StdErr.Trim())"
            }

            $eligible = Get-EligibleTextures $info.StdOut
            if ($eligible.Count -eq 0) {
                [void]$completedPaths.Add($relativePath)
                Save-RolloutState $completedPaths
                continue
            }
            if ($MaxTexturesPerFile -gt 0 -and $eligible.Count -gt $MaxTexturesPerFile) {
                $eligible = @($eligible[0..($MaxTexturesPerFile - 1)])
            }

            # Backup original once
            $backupPath = Join-Path $BackupRoot $relativePath
            Ensure-Directory (Split-Path -Parent $backupPath)
            if (-not [System.IO.File]::Exists($backupPath)) {
                Copy-Item -LiteralPath $pack.FullName -Destination $backupPath -Force
            }

            $workPack = Join-Path $jobDir 'work.ttpf'
            $nextPack = Join-Path $jobDir 'work_next.ttpf'
            Copy-Item -LiteralPath $pack.FullName -Destination $workPack -Force

            $localTotal     = $eligible.Count
            $localProcessed = 0
            $localFailed    = 0
            $localSkipped   = 0
            $localSucceeded = 0

            foreach ($tex in $eligible) {
                $localProcessed++
                if ($tex.Width -le 854 -and $tex.Height -le 480) {
                    $localSkipped++
                    $globalSkippedTextures++
                    continue
                }

                $scale   = [Math]::Min((854.0 / $tex.Width), (480.0 / $tex.Height))
                $targetW = [int][Math]::Max(1, [Math]::Round($tex.Width * $scale))
                $targetH = [int][Math]::Max(1, [Math]::Round($tex.Height * $scale))

                # FIX 5: Throttle inner progress bar updates to every 5 textures
                if ($localProcessed % 5 -eq 1 -or $localProcessed -eq $localTotal) {
                    $localPercent = [int](($localProcessed / $localTotal) * 100)
                    Write-Progress -Id 2 -ParentId 1 -Activity "Processing $($pack.Name)" -Status "Texture $localProcessed/$localTotal ($localPercent%)" -PercentComplete $localPercent -CurrentOperation "$($tex.Hash) ($($tex.Format) $($tex.Width)x$($tex.Height)) -> ${targetW}x${targetH}"
                }

                try {
                    # 1. Export DDS
                    $texExportDir = Join-Path $exportRoot "t_$localProcessed"
                    Ensure-Directory $texExportDir
                    $exp = Invoke-FastProcess -Exe $OpenRage -Arguments @('ttpf', 'export', $workPack, $texExportDir, '--format', 'dds', '--index', [string]$tex.Index) -WorkingDirectory $Root
                    if ($exp.ExitCode -ne 0) { throw "export exit=$($exp.ExitCode) $($exp.StdErr.Trim())" }
                    
                    $sourceDds = Get-ChildItem -LiteralPath $texExportDir -File -Filter '*.dds' | Select-Object -First 1
                    if ($null -eq $sourceDds) { throw "no dds exported in $texExportDir" }

                    # 2. Resize to PNG via texconv
                    $texPngDir = Join-Path $pngRoot "t_$localProcessed"
                    Ensure-Directory $texPngDir
                    $res = Invoke-FastProcess -Exe $TexConv -Arguments @('-w', [string]$targetW, '-h', [string]$targetH, '-ft', 'png', '-y', '-o', $texPngDir, $sourceDds.FullName) -WorkingDirectory $Root
                    if ($res.ExitCode -ne 0) { throw "resize exit=$($res.ExitCode) $($res.StdErr.Trim())" }
                    
                    $resizedPng = Get-ChildItem -LiteralPath $texPngDir -File -Filter '*.png' | Select-Object -First 1
                    if ($null -eq $resizedPng) { throw "no png generated in $texPngDir" }

                    # 3. Replace in pack
                    # NOTE: OpenRage 'replace' automatically re-encodes the PNG back into the original format 
                    # of the texture slot (BC4 stays BC4, BC5 stays BC5). No explicit format flag is needed.
                    $rep = Invoke-FastProcess -Exe $OpenRage -Arguments @('ttpf', 'replace', $workPack, $tex.Hash, $resizedPng.FullName, '-o', $nextPack, '--mips', '1', '--quality', 'high', '--filter', 'lanczos3', '--allow-npot') -WorkingDirectory $Root
                    if ($rep.ExitCode -ne 0) { throw "replace exit=$($rep.ExitCode) $($rep.StdErr.Trim())" }
                    
                    # FIX 6: Verify output file size > 0 before deploying
                    if (-not [System.IO.File]::Exists($nextPack) -or (Get-Item -LiteralPath $nextPack).Length -eq 0) {
                        throw "replace produced missing or 0-byte output"
                    }
                    
                    Move-Item -LiteralPath $nextPack -Destination $workPack -Force
                    $localSucceeded++
                } catch {
                    $localFailed++
                    $globalFailedTextures++
                    # FIX 3: Write errors to centralized persistent log
                    $errMsg = "[$relativePath] [$localProcessed/$localTotal] $($tex.Hash) ($($tex.Format) $($tex.Width)x$($tex.Height)): $($_.Exception.Message)"
                    Add-Content -LiteralPath $GlobalErrLog -Value $errMsg -Encoding utf8
                }
            }
            
            Write-Progress -Id 2 -ParentId 1 -Activity "Processing $($pack.Name)" -Completed
            $globalOptimized += $localSucceeded

            if ($localSucceeded -eq 0) {
                if ($localFailed -gt 0) {
                    $globalFailedFiles++
                    Write-Host "  [!] $relativePath : $localFailed failed, $localSkipped skipped (left original)" -ForegroundColor Yellow
                }
            } else {
                $verify = Invoke-FastProcess -Exe $OpenRage -Arguments @('ttpf', 'info', $workPack) -WorkingDirectory $Root
                if ($verify.ExitCode -eq 0 -and $verify.StdOut -match 'texture\(s\)' -and (Get-Item -LiteralPath $workPack).Length -gt 0) {
                    Copy-Item -LiteralPath $workPack -Destination $pack.FullName -Force
                    $globalDeployed++
                    $packElapsed = (Get-Date) - $packStart
                    $packDurations.Add($packElapsed)
                    Write-Host "  [+] $relativePath : $localSucceeded optimized, $localSkipped skipped ($(Format-Duration $packElapsed))" -ForegroundColor Green
                } else {
                    $globalFailedFiles++
                    Add-Content -LiteralPath $GlobalErrLog -Value "[$relativePath] VERIFICATION FAILED: $($verify.StdErr.Trim())" -Encoding utf8
                    Write-Host "  [!] $relativePath : verification FAILED, live file untouched" -ForegroundColor Red
                }
            }

            [void]$completedPaths.Add($relativePath)
            Save-RolloutState $completedPaths
        } catch {
            $globalFailedFiles++
            Add-Content -LiteralPath $GlobalErrLog -Value "[$relativePath] PACK-LEVEL ERROR: $($_.Exception.Message)" -Encoding utf8
            Write-Host "  [!] $relativePath : $($_.Exception.Message)" -ForegroundColor Red
        } finally {
            if ([System.IO.Directory]::Exists($jobDir)) {
                Remove-Item -LiteralPath $jobDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Progress -Id 1 -Activity "Global Rollout" -Completed
    if ([System.IO.File]::Exists($StateFile)) { Remove-Item -LiteralPath $StateFile -Force }
    
    $totalElapsed = (Get-Date) - $globalStart
    Write-Host ''
    Write-Host "GLOBAL ROLLOUT COMPLETE." -ForegroundColor Green
    Write-Host "Files scanned      : $globalTotal" -ForegroundColor Cyan
    Write-Host "Files deployed     : $globalDeployed" -ForegroundColor Green
    Write-Host "Textures optimized : $globalOptimized" -ForegroundColor Green
    Write-Host "Textures skipped   : $globalSkippedTextures (already <=854x480)" -ForegroundColor DarkGray
    Write-Host "Textures failed    : $globalFailedTextures" -ForegroundColor $(if ($globalFailedTextures -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "Files w/ errors    : $globalFailedFiles" -ForegroundColor $(if ($globalFailedFiles -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "Total time         : $(Format-Duration $totalElapsed)" -ForegroundColor Cyan
    Write-Host "Backups saved to   : $BackupRoot" -ForegroundColor DarkGray
    
    if ([System.IO.File]::Exists($GlobalErrLog)) {
        Write-Host "Error log saved to : $GlobalErrLog" -ForegroundColor Yellow
    }
    
    Write-Host ''
    Write-Host 'To rollback all changes, run:'
    Write-Host 'pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\VI\Repack\RUN-GLOBAL-BATCH.ps1" -Action Rollback'
} finally {
    Stop-Transcript | Out-Null
    Write-Host "Transcript saved to: $LogFile" -ForegroundColor Cyan
}