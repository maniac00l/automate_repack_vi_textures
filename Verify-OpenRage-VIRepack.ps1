# Verify an already-compiled OpenRage CLI without rebuilding it.
# Windows PowerShell 5.1+ / PowerShell 7+
# Captures native stdout/stderr via .NET Process to avoid PowerShell's
# $ErrorActionPreference='Stop' turning expected CLI usage text into a failure.

[CmdletBinding()]
param(
    [string]$Workspace = 'C:\VI\Repack',
    [int]$CommandTimeoutSeconds = 120
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($script:LogPath) { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 }
}

function Invoke-NativeCaptured {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [int]$TimeoutSeconds = 120
    )

    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "Executable not found: $FilePath"
    }

    # All arguments used here are simple tokens without spaces or quotes.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = ($Arguments -join ' ')
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi

    try {
        if (-not $process.Start()) { throw "Could not start: $FilePath $($Arguments -join ' ')" }
        # Drain both pipes asynchronously to avoid deadlocks on large output.
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch {}
            throw "Timed out after $TimeoutSeconds seconds: $FilePath $($Arguments -join ' ')"
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut   = $stdoutTask.Result
            StdErr   = $stderrTask.Result
        }
    }
    finally {
        $process.Dispose()
    }
}

try {
    if (-not (Test-Path -LiteralPath $Workspace -PathType Container)) {
        throw "Workspace not found: $Workspace"
    }

    $openrageRoot = Join-Path $Workspace 'tools\openrage'
    $source = Join-Path $openrageRoot 'source-verified'
    $buildDir = Join-Path $openrageRoot 'build-main'
    $reports = Join-Path $Workspace 'reports\source-build'
    New-Item -ItemType Directory -Force -Path $buildDir, $reports | Out-Null

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:LogPath = Join-Path $reports "OpenRage-verify-$stamp.log"
    $helpPath = Join-Path $reports "OpenRage-TTPF-usage-$stamp.txt"
    $manifestPath = Join-Path $buildDir 'openrage-cli-main-manifest.txt'

    Write-Log "Verifying existing build. Workspace: $Workspace"

    $sourceExe = Join-Path $source 'target\release\openrage-cli.exe'
    $publishedExe = Join-Path $buildDir 'openrage-cli-main.exe'

    if (-not (Test-Path -LiteralPath $publishedExe -PathType Leaf)) {
        if (-not (Test-Path -LiteralPath $sourceExe -PathType Leaf)) {
            throw "Neither published nor Cargo-built CLI exists. Checked: $publishedExe and $sourceExe"
        }
        Copy-Item -LiteralPath $sourceExe -Destination $publishedExe
        Write-Log "Published existing Cargo artifact to: $publishedExe"
    }
    else {
        Write-Log "Found previously published CLI: $publishedExe"
    }

    if (-not (Test-Path -LiteralPath (Join-Path $source '.git') -PathType Container)) {
        throw "Verified source checkout missing: $source"
    }

    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { throw 'Git is not available in PATH.' }
    $commit = (& $git.Source -C $source rev-parse HEAD 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $commit) { throw 'Could not read the verified source commit.' }
    Write-Log "Source commit: $commit"

    $tablePath = Join-Path $source 'crates\io\or-io\data\bcpack-tables.bin'
    if (-not (Test-Path -LiteralPath $tablePath -PathType Leaf)) {
        throw "Bundled BCPack tables are missing: $tablePath"
    }
    $tableItem = Get-Item -LiteralPath $tablePath
    $tableHash = (Get-FileHash -LiteralPath $tablePath -Algorithm SHA256).Hash
    Write-Log "BCPack table file: $($tableItem.Length) bytes; SHA256 $tableHash"

    $exeItem = Get-Item -LiteralPath $publishedExe
    $exeHash = (Get-FileHash -LiteralPath $publishedExe -Algorithm SHA256).Hash
    Write-Log "CLI size: $($exeItem.Length) bytes; SHA256 $exeHash"

    $versionResult = Invoke-NativeCaptured -FilePath $publishedExe -Arguments @('--version') -WorkingDirectory $source -TimeoutSeconds $CommandTimeoutSeconds
    $versionText = (($versionResult.StdOut + "`n" + $versionResult.StdErr).Trim())
    if ($versionResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($versionText)) {
        throw "CLI version smoke test failed (exit $($versionResult.ExitCode)). Output: $versionText"
    }
    Write-Log "CLI version: $versionText"

    # Calling the parent `ttpf` verb with no subcommand intentionally prints its
    # usage and may return code 2. Native stderr is captured as ordinary text.
    $usageResult = Invoke-NativeCaptured -FilePath $publishedExe -Arguments @('ttpf') -WorkingDirectory $source -TimeoutSeconds $CommandTimeoutSeconds
    $usageText = ($usageResult.StdOut + "`r`n" + $usageResult.StdErr).Trim()
    Set-Content -LiteralPath $helpPath -Value $usageText -Encoding UTF8
    Write-Log "TTPF usage probe exit code: $($usageResult.ExitCode) (0 or 2 is expected for this no-subcommand probe)."
    Write-Log "TTPF usage captured: $helpPath"

    if ($usageResult.ExitCode -notin @(0, 2)) {
        Write-Log "Unexpected TTPF usage exit code $($usageResult.ExitCode); full output preserved for review." 'WARN'
    }
    if ([string]::IsNullOrWhiteSpace($usageText)) {
        throw 'The TTPF usage probe returned no stdout or stderr. Full CLI verification cannot proceed.'
    }

    $requiredWords = @('replace', 'info', 'export', 'plan', 'tables')
    $presentWords = @()
    $missingWords = @()
    foreach ($word in $requiredWords) {
        if ($usageText -match "(?i)\b$([regex]::Escape($word))\b") { $presentWords += $word }
        else { $missingWords += $word }
    }
    Write-Log "TTPF command words found in usage: $($presentWords -join ', ')"
    if ($missingWords.Count -gt 0) {
        Write-Log "TTPF command words not found by the broad text check: $($missingWords -join ', '). Review the saved usage output; this is not by itself a compile failure." 'WARN'
    }

    # Re-run the exact dependency-graph proof used by the build, without compiling.
    $cargo = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
    if (-not (Test-Path -LiteralPath $cargo -PathType Leaf)) {
        $cargoCmd = Get-Command cargo -ErrorAction SilentlyContinue
        if ($cargoCmd) { $cargo = $cargoCmd.Source }
        else { throw 'Cargo was not found; cannot independently verify the BC7 dependency graph.' }
    }

    $env:PATH = (Join-Path $env:USERPROFILE '.cargo\bin') + ';' + $env:PATH
    $treeResult = Invoke-NativeCaptured -FilePath $cargo -Arguments @('tree','--locked','-p','openrage','--features','or-io/bc7-encode','-i','intel_tex_2') -WorkingDirectory $source -TimeoutSeconds $CommandTimeoutSeconds
    $treeText = $treeResult.StdOut + "`n" + $treeResult.StdErr
    $bc7GraphConfirmed = ($treeResult.ExitCode -eq 0 -and $treeText -match '(?im)intel_tex_2 v\S+' -and $treeText -match 'or-io v')
    if (-not $bc7GraphConfirmed) {
        Write-Log "BC7 dependency graph did not pass re-check (exit $($treeResult.ExitCode))." 'WARN'
    }
    else {
        Write-Log 'BC7 dependency graph confirmed: intel_tex_2 is present under or-io.'
    }

    $toolchainText = Get-Content -LiteralPath (Join-Path $source 'rust-toolchain.toml') -Raw
    $toolchainMatch = [regex]::Match($toolchainText, '(?m)^channel\s*=\s*"([^"]+)"')
    $toolchain = if ($toolchainMatch.Success) { $toolchainMatch.Groups[1].Value } else { 'unknown' }

    $buildReady = $true
    $manifest = @(
        'VI REPACK OPENRAGE SOURCE BUILD VERIFICATION',
        "Verified: $(Get-Date -Format o)",
        'Repository: https://github.com/ragetools/openrage.git',
        "Commit: $commit",
        "Pinned toolchain: $toolchain",
        "Version output: $versionText",
        "CLI path: $publishedExe",
        "CLI bytes: $($exeItem.Length)",
        "CLI SHA256: $exeHash",
        "BCPack tables bytes: $($tableItem.Length)",
        "BCPack tables SHA256: $tableHash",
        "TTPF usage exit code: $($usageResult.ExitCode)",
        "TTPF usage report: $helpPath",
        "TTPF words found: $($presentWords -join ', ')",
        "TTPF words not found by broad text check: $($missingWords -join ', ')",
        "BC7 feature dependency graph confirmed: $bc7GraphConfirmed",
        'Cargo build: prior transcript reports Finished release profile; no rebuild performed by this verifier.',
        'Status: CLI exists and starts; BC7 dependency graph independently checked; game compatibility NOT tested.'
    )
    Set-Content -LiteralPath $manifestPath -Value $manifest -Encoding UTF8

    Write-Log "Manifest: $manifestPath"
    Write-Log 'Verification completed. No source textures, TTPF files, backups, candidates or game files were modified.'
    Write-Host ''
    Write-Host 'VERIFICATION COMPLETE. Do not place a production pack in the game yet.' -ForegroundColor Green
    Write-Host "Manifest: $manifestPath"
    Write-Host "TTPF usage: $helpPath"
}
catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Host ''
    Write-Host 'VERIFICATION DID NOT COMPLETE. No game or texture files were modified.' -ForegroundColor Red
    exit 1
}
