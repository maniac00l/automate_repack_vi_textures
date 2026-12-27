# Build a fresh, verified OpenRage CLI for VI Repack.
# Windows PowerShell 5.1+ / PowerShell 7+
# Safe by design: does not touch the game, test inputs, existing release binary,
# existing source-main snapshot, or existing candidate/backup folders.

[CmdletBinding()]
param(
    [string]$Workspace = 'C:\VI\Repack',
    [switch]$SkipRustupInstall,
    [switch]$SkipVisualStudioEnvironment
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($script:LogPath) { Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 }
}

function Require-Command([string]$Name) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if (-not $cmd) { throw "Required command '$Name' was not found in PATH." }
    return $cmd.Source
}

function Import-VsEnvironment {
    if ($SkipVisualStudioEnvironment) {
        Write-Log 'Skipping Visual Studio developer-environment import by request.' 'WARN'
        return
    }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) {
        throw "vswhere.exe was not found. Install the Visual Studio C++ Build Tools workload, or run this script from an x64 Native Tools command prompt."
    }

    $vsPath = (& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($vsPath)) {
        throw 'Visual Studio C++ x64 build tools were not found. Install the Desktop development with C++ workload / MSVC x64 tools and Windows SDK.'
    }

    $devCmd = Join-Path $vsPath 'Common7\Tools\VsDevCmd.bat'
    if (-not (Test-Path -LiteralPath $devCmd)) { throw "VsDevCmd.bat missing at $devCmd" }

    Write-Log "Importing x64 MSVC environment from $vsPath"
    # CALL is required: without it, cmd.exe can return from the batch file
    # before the trailing SET command emits the environment.
    $cmdText = 'call "{0}" -no_logo -arch=x64 -host_arch=x64 >nul && set' -f $devCmd
    $envLines = & $env:ComSpec /d /c $cmdText
    if ($LASTEXITCODE -ne 0) { throw 'VsDevCmd.bat failed while preparing the MSVC environment.' }

    foreach ($line in $envLines) {
        if ($line -match '^([^=]+)=(.*)$') {
            $name = $matches[1]
            $value = $matches[2]
            if ($name -notmatch '^(=)' ) { Set-Item -Path ("Env:{0}" -f $name) -Value $value }
        }
    }

    if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) {
        throw 'The MSVC environment was imported, but cl.exe is still unavailable.'
    }
    if (-not (Get-Command link.exe -ErrorAction SilentlyContinue)) {
        throw 'The MSVC environment was imported, but link.exe is still unavailable.'
    }
    Write-Log 'MSVC x64 compiler and linker are available.'
}

try {
    if (-not (Test-Path -LiteralPath $Workspace -PathType Container)) {
        throw "Workspace not found: $Workspace. Run Initialize-VIRepack.ps1 first."
    }

    $downloads = Join-Path $Workspace 'downloads\rust'
    $tools = Join-Path $Workspace 'tools\openrage'
    $source = Join-Path $tools 'source-verified'
    $buildDir = Join-Path $tools 'build-main'
    $reports = Join-Path $Workspace 'reports\source-build'
    foreach ($dir in @($downloads, $tools, $buildDir, $reports)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:LogPath = Join-Path $reports "OpenRage-build-$stamp.log"
    Write-Log "Starting verified OpenRage source build. Workspace: $Workspace"

    $git = Require-Command 'git'
    Write-Log "Git executable: $git"

    # Do not overwrite or silently refresh any pre-existing source directory.
    if (Test-Path -LiteralPath $source) {
        if (-not (Test-Path -LiteralPath (Join-Path $source '.git'))) {
            throw "Destination already exists and is not a Git checkout: $source. Move/rename it manually; this script will not overwrite it."
        }
        $status = & $git -C $source status --porcelain
        if ($LASTEXITCODE -ne 0) { throw 'Unable to inspect existing verified-source checkout.' }
        if ($status) { throw "The existing checkout has local changes. Preserve it and choose a fresh source-verified folder before building: $source" }
        Write-Log 'Updating clean source-verified checkout from official origin/main.'
        & $git -C $source fetch --depth 1 origin main
        if ($LASTEXITCODE -ne 0) { throw 'Git fetch failed.' }
        & $git -C $source checkout -B main origin/main
        if ($LASTEXITCODE -ne 0) { throw 'Git checkout of origin/main failed.' }
    }
    else {
        Write-Log 'Cloning official ragetools/openrage main branch (shallow clone).'
        & $git clone --depth 1 --branch main https://github.com/ragetools/openrage.git $source
        if ($LASTEXITCODE -ne 0) { throw 'Git clone failed.' }
    }

    $commit = (& $git -C $source rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($commit)) { throw 'Could not determine source commit.' }
    Write-Log "Verified-source commit: $commit"

    $requiredFiles = @(
        'Cargo.toml',
        'Cargo.lock',
        'rust-toolchain.toml',
        'crates\tools\or-cli\Cargo.toml',
        'crates\io\or-io\data\bcpack-tables.bin'
    )
    foreach ($rel in $requiredFiles) {
        $path = Join-Path $source $rel
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required source file missing: $path" }
    }
    $tablePath = Join-Path $source 'crates\io\or-io\data\bcpack-tables.bin'
    $tableHash = (Get-FileHash -LiteralPath $tablePath -Algorithm SHA256).Hash
    $tableBytes = (Get-Item -LiteralPath $tablePath).Length
    Write-Log "Bundled BCPack tables present: $tableBytes bytes; SHA256 $tableHash"

    # The repository pins its own dated nightly; read it rather than hard-coding a moving channel.
    $toolchainText = Get-Content -LiteralPath (Join-Path $source 'rust-toolchain.toml') -Raw
    $toolchainMatch = [regex]::Match($toolchainText, '(?m)^channel\s*=\s*"([^"]+)"')
    if (-not $toolchainMatch.Success) { throw 'Could not read the pinned Rust toolchain from rust-toolchain.toml.' }
    $toolchain = $toolchainMatch.Groups[1].Value
    Write-Log "Repository-pinned Rust toolchain: $toolchain"

    $cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
    $rustupExe = Join-Path $cargoBin 'rustup.exe'
    $cargoExe = Join-Path $cargoBin 'cargo.exe'
    if (-not (Test-Path -LiteralPath $rustupExe)) {
        if ($SkipRustupInstall) { throw "rustup is missing at $rustupExe and -SkipRustupInstall was supplied." }
        $rustupInstaller = Join-Path $downloads 'rustup-init.exe'
        Write-Log 'Downloading rustup-init from the official Rust distribution endpoint.'
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri 'https://win.rustup.rs/x86_64' -OutFile $rustupInstaller -UseBasicParsing
        if (-not (Test-Path -LiteralPath $rustupInstaller) -or (Get-Item $rustupInstaller).Length -lt 1000000) {
            throw 'rustup-init download is missing or implausibly small.'
        }
        $rustupHash = (Get-FileHash -LiteralPath $rustupInstaller -Algorithm SHA256).Hash
        Write-Log "Downloaded rustup-init SHA256: $rustupHash"
        Write-Log 'Installing rustup for the current user only (no system PATH modification).'
        $proc = Start-Process -FilePath $rustupInstaller -ArgumentList @('-y','--no-modify-path','--profile','minimal','--default-host','x86_64-pc-windows-msvc','--default-toolchain','none') -Wait -PassThru -NoNewWindow
        if ($proc.ExitCode -ne 0) { throw "rustup-init exited with code $($proc.ExitCode)." }
    }
    if (-not (Test-Path -LiteralPath $cargoExe)) { throw "cargo.exe was not found at $cargoExe after rustup setup." }
    $env:PATH = "$cargoBin;$env:PATH"

    Import-VsEnvironment

    Write-Log "Installing/checking pinned Rust toolchain $toolchain (user-local)."
    & $rustupExe toolchain install $toolchain --profile minimal --component rustfmt --component clippy --component rustc-codegen-cranelift-preview --target wasm32-unknown-unknown
    if ($LASTEXITCODE -ne 0) { throw "rustup failed to install $toolchain." }

    Push-Location $source
    try {
        # OpenRage's own build notes cap jobs at four; this machine has 8 logical
        # processors and 16 GiB RAM. Keep the build modest and deterministic.
        $env:CARGO_BUILD_JOBS = '4'
        Write-Log 'Building only the openrage-cli binary, with optional BC7 encoder enabled (4 jobs).'
        Write-Log 'Cargo command: cargo build --locked --release -j 4 -p openrage --bin openrage-cli --features or-io/bc7-encode'
        & $cargoExe "+$toolchain" build --locked --release --jobs 4 -p openrage --bin openrage-cli --features 'or-io/bc7-encode'
        if ($LASTEXITCODE -ne 0) { throw "Cargo build failed with exit code $LASTEXITCODE. See Cargo output and this log." }

        # Prove that Cargo sees the optional BC7 encoder dependency in this target graph.
        Write-Log 'Checking that intel_tex_2 (OpenRage optional BC7 encoder dependency) is in the selected feature graph.'
        & $cargoExe "+$toolchain" tree --locked -p openrage --features 'or-io/bc7-encode' -i intel_tex_2
        if ($LASTEXITCODE -ne 0) { throw 'BC7 encoder dependency check failed; refusing to publish this build as BC7-enabled.' }
    }
    finally { Pop-Location }

    $builtExe = Join-Path $source 'target\release\openrage-cli.exe'
    if (-not (Test-Path -LiteralPath $builtExe -PathType Leaf)) { throw "Build succeeded but expected CLI binary is missing: $builtExe" }
    $publishedExe = Join-Path $buildDir 'openrage-cli-main.exe'
    Copy-Item -LiteralPath $builtExe -Destination $publishedExe -Force

    $version = (& $publishedExe --version 2>&1 | Out-String).Trim()
    # This CLI prints TTPF usage when called without a subcommand and normally
    # exits with usage code 2. `ttpf help` and subcommand `--help` are not valid.
    $ttpfHelp = (& $publishedExe ttpf 2>&1 | Out-String)
    $ttpfExit = $LASTEXITCODE
    if ($ttpfExit -notin @(0, 2)) { throw "New CLI failed its TTPF usage smoke test (exit $ttpfExit)." }
    if ($ttpfHelp -notmatch '(?m)^\s*replace\s+<file\.ttpf>') {
        throw 'The CLI does not advertise the TTPF replace command; refusing to publish this build.'
    }
    if ($ttpfHelp -notmatch 'BC7 with bc7-encode') {
        throw 'The CLI does not advertise the BC7 encoder feature; refusing to publish this build.'
    }
    if ($ttpfHelp -notmatch 'tables --check') {
        throw 'The CLI does not advertise TTPF table checking; refusing to publish this build.'
    }

    $exeHash = (Get-FileHash -LiteralPath $publishedExe -Algorithm SHA256).Hash

     $manifest = @(
     'VI REPACK OPENRAGE SOURCE BUILD',
     "Built: $(Get-Date -Format o)",
     "Repository: https://github.com/ragetools/openrage.git",
     "Branch: main",
     "Commit: $commit",
     "Pinned toolchain: $toolchain",
     "Version output: $version",
     "BCPack tables bytes: $tableBytes",
     "BCPack tables SHA256: $tableHash",
     'Feature: or-io/bc7-encode (verified by cargo tree -i intel_tex_2)',
     "BCPack tables: embedded from source tree; table values are not assumed correct until checked against the user's pack corpus",
     "CLI path: $publishedExe",
     "CLI SHA256: $exeHash",
     'Status: BUILD AND CLI SMOKE TEST PASSED; NOT YET GAME-COMPATIBILITY TESTED'
 )
    $manifestPath = Join-Path $buildDir 'openrage-cli-main-manifest.txt'
    Set-Content -LiteralPath $manifestPath -Value $manifest -Encoding UTF8
    $helpPath = Join-Path $reports "OpenRage-TTPF-help-$stamp.txt"
    Set-Content -LiteralPath $helpPath -Value $ttpfHelp -Encoding UTF8

    Write-Log "SUCCESS: $publishedExe"
    Write-Log "CLI SHA256: $exeHash"
    Write-Log "Manifest: $manifestPath"
    Write-Log 'No game files, test inputs, backups, candidates, or the existing release-current binary were modified.'
    Write-Host ''
    Write-Host 'BUILD COMPLETE. Keep release-current unchanged; the new build is in build-main.' -ForegroundColor Green
    Write-Host "Next report to share: $manifestPath"
}
catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Host ''
    Write-Host 'BUILD DID NOT COMPLETE. Existing OpenRage release and game files were left untouched.' -ForegroundColor Red
    exit 1
}
