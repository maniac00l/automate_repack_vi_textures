#Requires -Version 7.0
<#
VI Repack - Full Batch 480p TTPF Pilot (BC4)
Processes ALL eligible BC4 textures, resizes them to 480p, and rebuilds the pack.
Includes automatic timestamped logging for debugging.
#>
[CmdletBinding()]
param(
    [ValidateSet('Build','Deploy','Rollback')]
    [string]$Action = 'Build',
    [switch]$ConfirmDeploy,
    [int]$MaxTextures = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Root = 'C:\VI\Repack'
$AuditRoot = Join-Path $Root 'reports\candidate-audit'
$OpenRage = Join-Path $Root 'tools\openrage\build-main\openrage-cli-main.exe'
$TexConv = Join-Path $Root 'downloads\directxtex\texconv.exe'
$CandidateRoot = Join-Path $Root 'candidates\unvalidated'
$RollbackRoot = Join-Path $Root 'deploy\rollback'
$LogsRoot = Join-Path $Root 'logs'

if (-not (Test-Path -LiteralPath $LogsRoot -PathType Container)) {
    New-Item -ItemType Directory -Path $LogsRoot -Force | Out-Null
}

$LogStamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$LogFile = Join-Path $LogsRoot "batch-run-$LogStamp.log"
Start-Transcript -Path $LogFile -Append -Force | Out-Null
Write-Host "Logging started: $LogFile" -ForegroundColor DarkGray

try {

    function Ensure-Directory([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) { 
            New-Item -ItemType Directory -Path $Path -Force | Out-Null 
        }
    }

    function Invoke-CapturedProcess {
        param(
            [Parameter(Mandatory)][string]$Exe, 
            [Parameter(Mandatory)][string[]]$Arguments, 
            [Parameter(Mandatory)][string]$StdOutPath, 
            [Parameter(Mandatory)][string]$StdErrPath, 
            [string]$WorkingDirectory = ''
        )
        if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Executable not found: $Exe" }
        Ensure-Directory (Split-Path -Parent $StdOutPath)
        Ensure-Directory (Split-Path -Parent $StdErrPath)
        
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $Exe
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
        foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add([string]$arg) }
        
        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        try {
            if (-not $proc.Start()) { throw "Could not start: $Exe" }
            $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
            $stderrTask = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $stdout = $stdoutTask.GetAwaiter().GetResult()
            $stderr = $stderrTask.GetAwaiter().GetResult()
            [System.IO.File]::WriteAllText($StdOutPath, $stdout, [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::WriteAllText($StdErrPath, $stderr, [System.Text.UTF8Encoding]::new($false))
            return [pscustomobject]@{ 
                ExitCode = $proc.ExitCode
                StdOut = $stdout
                StdErr = $stderr
                StdOutPath = $StdOutPath
                StdErrPath = $StdErrPath 
            }
        } finally { 
            $proc.Dispose() 
        }
    }

    function Get-TtpfInfoRows([string]$Text) {
        $rows = @{}
        foreach ($line in ($Text -split '\r?\n')) {
            if ($line -match '^\s*(?<index>\d+)\s+\S+\s+\d+x\d+\s+') { 
                $rows[[int]$Matches['index']] = ($line.Trim() -replace '\s+',' ') 
            }
        }
        return $rows
    }

    function Get-LatestCandidateManifest {
        $manifests = @(Get-ChildItem -LiteralPath $CandidateRoot -Filter 'candidate-manifest.json' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        if ($manifests.Count -eq 0) { throw "No candidate manifest found under $CandidateRoot." }
        return $manifests[0].FullName
    }

    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw "Workspace not found: $Root" }

    # ==============================================================================
    # ACTION: ROLLBACK
    # ==============================================================================
    if ($Action -eq 'Rollback') {
        $latestDeployment = Join-Path $RollbackRoot 'latest-deployment.json'
        if (-not (Test-Path -LiteralPath $latestDeployment -PathType Leaf)) { throw "No deployment record found: $latestDeployment" }
        $deployment = Get-Content -LiteralPath $latestDeployment -Raw | ConvertFrom-Json
        $liveHash = (Get-FileHash -LiteralPath $deployment.game_store -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($liveHash -ne ([string]$deployment.deployed_sha256).ToUpperInvariant()) { throw 'Live game store no longer matches the deployed candidate.' }
        $backupHash = (Get-FileHash -LiteralPath $deployment.backup_path -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($backupHash -ne ([string]$deployment.original_sha256).ToUpperInvariant()) { throw 'Rollback backup hash mismatch.' }
        $tempRestore = "$($deployment.game_store).virepack-rollback.tmp"
        Copy-Item -LiteralPath $deployment.backup_path -Destination $tempRestore -Force
        if ((Get-FileHash -LiteralPath $tempRestore -Algorithm SHA256).Hash.ToUpperInvariant() -ne $backupHash) { 
            Remove-Item -LiteralPath $tempRestore -Force
            throw 'Temporary rollback copy failed hash verification.' 
        }
        Move-Item -LiteralPath $tempRestore -Destination $deployment.game_store -Force
        Write-Host "ROLLBACK COMPLETE. Original game store restored." -ForegroundColor Green
        exit 0
    }

    # ==============================================================================
    # ACTION: DEPLOY
    # ==============================================================================
    if ($Action -eq 'Deploy') {
        if (-not $ConfirmDeploy) { throw 'Deployment is disabled unless -ConfirmDeploy is supplied explicitly.' }
        $manifestPath = Get-LatestCandidateManifest
        $candidate = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if (-not (Test-Path -LiteralPath $candidate.candidate_path -PathType Leaf)) { throw "Candidate file missing: $($candidate.candidate_path)" }
        $candidateHash = (Get-FileHash -LiteralPath $candidate.candidate_path -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($candidateHash -ne ([string]$candidate.candidate_sha256).ToUpperInvariant()) { throw 'Candidate SHA256 mismatch.' }
        $gameHash = (Get-FileHash -LiteralPath $candidate.game_store -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($gameHash -ne ([string]$candidate.source_sha256).ToUpperInvariant()) { throw 'The live game store changed since the candidate was built.' }

        $jobId = [string]$candidate.job_id
        $backupDir = Join-Path $Root "backups\game-files\$jobId"
        Ensure-Directory $backupDir
        $backupPath = Join-Path $backupDir 'ttdb_graphics.ttpf'
        if (Test-Path -LiteralPath $backupPath -PathType Leaf) { throw "Backup already exists; refusing to overwrite: $backupPath" }
        Copy-Item -LiteralPath $candidate.game_store -Destination $backupPath
        $backupHash = (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($backupHash -ne ([string]$candidate.source_sha256).ToUpperInvariant()) { throw 'Pre-deployment backup hash mismatch.' }

        $tempDeploy = "$($candidate.game_store).virepack-deploy.tmp"
        if (Test-Path -LiteralPath $tempDeploy -PathType Leaf) { throw "Temporary deploy file already exists: $tempDeploy" }
        Copy-Item -LiteralPath $candidate.candidate_path -Destination $tempDeploy
        if ((Get-FileHash -LiteralPath $tempDeploy -Algorithm SHA256).Hash.ToUpperInvariant() -ne $candidateHash) { 
            Remove-Item -LiteralPath $tempDeploy -Force
            throw 'Temporary deployment copy failed hash verification.' 
        }
        Move-Item -LiteralPath $tempDeploy -Destination $candidate.game_store -Force
        $deployedHash = (Get-FileHash -LiteralPath $candidate.game_store -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($deployedHash -ne $candidateHash) { throw 'Deployment finished but live game-store SHA256 does not match the candidate.' }

        Ensure-Directory $RollbackRoot
        $deployment = [ordered]@{
            format = 'vi-repack-deployment-v1'
            deployed_local = (Get-Date).ToString('o')
            job_id = $jobId
            game_store = [string]$candidate.game_store
            backup_path = $backupPath
            candidate_path = [string]$candidate.candidate_path
            original_sha256 = ([string]$candidate.source_sha256).ToUpperInvariant()
            deployed_sha256 = $candidateHash
        }
        $deploymentDir = Join-Path $RollbackRoot $jobId
        Ensure-Directory $deploymentDir
        $deployment | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $deploymentDir 'deployment-manifest.json') -Encoding utf8
        $deployment | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $RollbackRoot 'latest-deployment.json') -Encoding utf8

        Write-Host 'DEPLOYMENT COMPLETE. Launch Vodka and test the game.' -ForegroundColor Green
        Write-Host "Installed candidate: $($candidate.candidate_path)"
        Write-Host 'Rollback command: pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\VI\Repack\RUN-AUTO-BATCH-TEST.ps1" -Action Rollback'
        exit 0
    }

    # ==============================================================================
    # ACTION: BUILD (Full Batch)
    # ==============================================================================
    if (-not (Test-Path -LiteralPath $OpenRage -PathType Leaf)) { throw "OpenRage CLI not found: $OpenRage" }
    if (-not (Test-Path -LiteralPath $TexConv -PathType Leaf)) { throw "DirectXTex texconv not found: $TexConv" }
    if (-not (Test-Path -LiteralPath $AuditRoot -PathType Container)) { throw "Candidate audit folder not found: $AuditRoot" }

    $latestAudit = Get-ChildItem -LiteralPath $AuditRoot -Directory -Filter 'ttdb_graphics_candidate_audit_*' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latestAudit) { throw "No candidate audit folders found under $AuditRoot" }

    $auditPath = Join-Path $latestAudit.FullName 'graphics-candidate-audit.json'
    $sixngExportPath = Join-Path $latestAudit.FullName 'sixng-candidate-dds.stdout.json'
    if (-not (Test-Path -LiteralPath $auditPath -PathType Leaf)) { throw "Missing audit JSON: $auditPath" }
    if (-not (Test-Path -LiteralPath $sixngExportPath -PathType Leaf)) { throw "Missing SixNG DDS validation log: $sixngExportPath" }

    $audit = Get-Content -LiteralPath $auditPath -Raw | ConvertFrom-Json
    if (-not $audit.all_candidate_dds_exports_validated) { throw 'Audit did not validate all candidate DDS exports.' }
    $ddsRows = @(Get-Content -LiteralPath $sixngExportPath -Raw | ConvertFrom-Json)

    $eligible = foreach ($row in $audit.candidates) {
        if ($row.format -ne 'Bc4Unorm' -or $row.openrage_body -ne 'zlib' -or [int]$row.sixng_mips -ne 1 -or [bool]$row.has_bcpack_coder -or [bool]$row.sixng_partial -or [long]$row.sixng_undecoded_bytes -ne 0) { continue }
        $hashKey = ([string]$row.hash).ToLowerInvariant() -replace '^hash_',''
        $exportRow = $ddsRows | Where-Object { ([string]$_.hash).ToLowerInvariant() -eq $hashKey } | Select-Object -First 1
        if (-not $exportRow) { continue }
        if ([bool]$exportRow.partial -or [long]$exportRow.undecoded_bytes -ne 0 -or [int]$exportRow.slices -ne 1 -or [int]$exportRow.mips -ne 1) { continue }
        if ([int]$exportRow.w -ne [int]$row.width -or [int]$exportRow.h -ne [int]$row.height) { continue }
        [pscustomobject]@{ Candidate = $row; Export = $exportRow; PixelCount = ([long]$row.width * [long]$row.height) }
    }
    $eligible = @($eligible | Sort-Object -Property @{Expression='PixelCount';Descending=$true}, @{Expression={$_.Candidate.index};Descending=$false})

    if ($MaxTextures -gt 0 -and $eligible.Count -gt $MaxTextures) {
        Write-Host "Limiting batch to top $MaxTextures textures." -ForegroundColor Yellow
        $eligible = $eligible[0..($MaxTextures-1)]
    }

    if ($eligible.Count -eq 0) { throw 'No validated single-slice, single-mip, zlib BC4 candidate is eligible.' }

    $gameRoot = [string]$audit.game_root
    $storeId = [string]$audit.sixng_store_id
    $sourceHash = ([string]$audit.input_sha256).ToUpperInvariant()
    $gameStore = Join-Path $gameRoot ($storeId.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $gameStore -PathType Leaf)) { throw "Game texture store not found: $gameStore" }
    if ((Get-FileHash -LiteralPath $gameStore -Algorithm SHA256).Hash.ToUpperInvariant() -ne $sourceHash) { throw 'Live game store SHA256 no longer matches the completed census.' }

    $jobId = 'ttdb_graphics_batch_{0}' -f (Get-Date -Format 'yyyyMMdd_HHmmss')
    $jobDir = Join-Path $Root "working\batch-test\$jobId"
    $candidateDir = Join-Path $CandidateRoot $jobId
    $exportDir = Join-Path $jobDir 'openrage-export'
    $pngDir = Join-Path $jobDir 'resized-png'
    Ensure-Directory $jobDir
    Ensure-Directory $candidateDir
    Ensure-Directory $exportDir
    Ensure-Directory $pngDir

    $sourceCopy = Join-Path $jobDir 'source.ttpf'
    Copy-Item -LiteralPath $gameStore -Destination $sourceCopy
    if ((Get-FileHash -LiteralPath $sourceCopy -Algorithm SHA256).Hash.ToUpperInvariant() -ne $sourceHash) { throw 'Isolated source copy SHA256 mismatch.' }

    Write-Host "[1/3] Capturing source pack inventory..." -ForegroundColor Cyan
    $sourceInfo = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','info',$sourceCopy) -StdOutPath (Join-Path $jobDir 'openrage-source-info.txt') -StdErrPath (Join-Path $jobDir 'openrage-source-info.stderr.txt') -WorkingDirectory $Root
    if ($sourceInfo.ExitCode -ne 0) { throw "OpenRage could not inspect the source copy. Review $($sourceInfo.StdErrPath)" }
    $sourceRows = Get-TtpfInfoRows $sourceInfo.StdOut
    if ($sourceRows.Count -ne [int]$audit.inventory_rows) { throw "Source copy inventory count mismatch: expected $($audit.inventory_rows), parsed $($sourceRows.Count)." }

    Write-Host "[2/3] Selected $($eligible.Count) textures for 480p batch processing." -ForegroundColor Cyan
    Write-Host "      Processing textures... (This may take 30-60 minutes)" -ForegroundColor Cyan

    $currentPack = $sourceCopy
    $processedCount = 0
    $failedCount = 0

    foreach ($item in $eligible) {
        $texture = $item.Candidate
        $sourceWidth = [int]$texture.width
        $sourceHeight = [int]$texture.height
        $scale = [Math]::Min((854.0 / $sourceWidth), (480.0 / $sourceHeight))
        $targetWidth = [int][Math]::Max(1, [Math]::Round($sourceWidth * $scale))
        $targetHeight = [int][Math]::Max(1, [Math]::Round($sourceHeight * $scale))
        
        $processedCount++
        Write-Host "  [$processedCount / $($eligible.Count)] Processing $($texture.hash) ($sourceWidth x $sourceHeight -> $targetWidth x $targetHeight)" -ForegroundColor DarkGray

        try {
            # Export
            $exportOut = Join-Path $exportDir "tex_$processedCount"
            Ensure-Directory $exportOut
            $export = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','export',$currentPack,$exportOut,'--format','dds','--index',[string]$texture.index) -StdOutPath (Join-Path $jobDir "export_$processedCount.out.txt") -StdErrPath (Join-Path $jobDir "export_$processedCount.err.txt") -WorkingDirectory $Root
            if ($export.ExitCode -ne 0) { throw "OpenRage export failed for $($texture.hash)" }
            
            # FIX: Wrap in @() to force array, preventing the .Count property error on single files
            $ddsFiles = @(Get-ChildItem -LiteralPath $exportOut -File -Filter '*.dds' -ErrorAction Stop)
            if ($ddsFiles.Count -eq 0) { throw "No DDS file found in $exportOut" }
            $sourceDds = $ddsFiles | Select-Object -First 1

            # Resize
            $pngOut = Join-Path $pngDir "tex_$processedCount"
            Ensure-Directory $pngOut
            $resize = Invoke-CapturedProcess -Exe $TexConv -Arguments @('-w',[string]$targetWidth,'-h',[string]$targetHeight,'-ft','png','-y','-o',$pngOut,$sourceDds.FullName) -StdOutPath (Join-Path $jobDir "resize_$processedCount.out.txt") -StdErrPath (Join-Path $jobDir "resize_$processedCount.err.txt") -WorkingDirectory $Root
            if ($resize.ExitCode -ne 0) { throw "DirectXTex resize failed for $($texture.hash)" }
            
            # FIX: Wrap in @() to force array
            $pngFiles = @(Get-ChildItem -LiteralPath $pngOut -File -Filter '*.png' -ErrorAction Stop)
            if ($pngFiles.Count -eq 0) { throw "No PNG file found in $pngOut" }
            $resizedPng = $pngFiles | Select-Object -First 1

            # Replace
            $nextPack = "$currentPack.tmp"
            $replace = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','replace',$currentPack,[string]$texture.hash,$resizedPng.FullName,'-o',$nextPack,'--mips','1','--quality','high','--filter','lanczos3','--allow-npot') -StdOutPath (Join-Path $jobDir "replace_$processedCount.out.txt") -StdErrPath (Join-Path $jobDir "replace_$processedCount.err.txt") -WorkingDirectory $Root
            if ($replace.ExitCode -ne 0) { throw "OpenRage replace failed for $($texture.hash)" }
            
            # Chain the output to the next input
            $currentPackItem = Get-Item -LiteralPath $currentPack -ErrorAction SilentlyContinue
            if ($currentPackItem -and $currentPack -ne $sourceCopy) { 
                Remove-Item -LiteralPath $currentPack -Force 
            }
            Move-Item -LiteralPath $nextPack -Destination $currentPack -Force
            
        } catch {
            Write-Host "  [!] FAILED: $($_.Exception.Message)" -ForegroundColor Red
            $failedCount++
        }
    }

    if ($failedCount -gt 0) {
        Write-Host "[!] $failedCount textures failed to process. Review logs in $jobDir" -ForegroundColor Yellow
    }

    $candidatePath = Join-Path $candidateDir 'ttdb_graphics.ttpf'
    Move-Item -LiteralPath $currentPack -Destination $candidatePath -Force
    if (-not (Test-Path -LiteralPath $candidatePath -PathType Leaf)) { throw 'Final candidate TTPF is missing.' }

    Write-Host "[3/3] Verifying rebuilt pack structure..." -ForegroundColor Cyan
    $verify = Invoke-CapturedProcess -Exe $OpenRage -Arguments @('ttpf','info',$candidatePath) -StdOutPath (Join-Path $jobDir 'openrage-verify-info.txt') -StdErrPath (Join-Path $jobDir 'openrage-verify-info.stderr.txt') -WorkingDirectory $Root
    if ($verify.ExitCode -ne 0) { throw "OpenRage could not reopen the candidate." }

    $candidateRows = Get-TtpfInfoRows $verify.StdOut
    if ($candidateRows.Count -ne $sourceRows.Count) { throw "Rebuilt pack inventory row count changed: source $($sourceRows.Count), candidate $($candidateRows.Count)." }
    $countMatch = [regex]::Match($verify.StdOut,'(?m):\s*(?<count>\d+)\s+texture\(s\)\s+for\s+')
    if (-not $countMatch.Success -or [int]$countMatch.Groups['count'].Value -ne [int]$audit.inventory_rows) { throw 'Rebuilt pack texture count does not match the source audit.' }

    $candidateHash = (Get-FileHash -LiteralPath $candidatePath -Algorithm SHA256).Hash.ToUpperInvariant()

    $manifest = [ordered]@{
        format = 'vi-repack-batch-candidate-v1'
        created_local = (Get-Date).ToString('o')
        job_id = $jobId
        game_store = $gameStore
        source_sha256 = $sourceHash
        candidate_path = $candidatePath
        candidate_sha256 = $candidateHash
        textures_processed = $processedCount
        textures_failed = $failedCount
        note = "Batch 480p rollout. $processedCount textures resized. $failedCount failed."
    }
    $manifestPath = Join-Path $candidateDir 'candidate-manifest.json'
    $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding utf8

    Write-Host ''
    Write-Host "BATCH BUILD COMPLETE. $processedCount textures processed. $failedCount failed." -ForegroundColor Green
    Write-Host "Candidate: $candidatePath"
    Write-Host "Manifest:  $manifestPath"
    Write-Host ''
    Write-Host 'Next: close GTA VI and Vodka, then run:'
    Write-Host 'pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\VI\Repack\RUN-AUTO-BATCH-TEST.ps1" -Action Deploy -ConfirmDeploy'

} finally {
    Stop-Transcript | Out-Null
    Write-Host "Full console log saved to: $LogFile" -ForegroundColor Cyan
}