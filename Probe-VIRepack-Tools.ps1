<#
.SYNOPSIS
  Read-only capability/version probe for the existing C:\VI\Repack workspace.
.DESCRIPTION
  Captures CLI help, executable versions/hashes, source checkout identity,
  Windows/hardware basics, and workspace readiness. Does not modify game files,
  tools, source packs, or test inputs. Only writes reports under reports\tool-probe.
  Compatible with Windows PowerShell 5.1.
#>
[CmdletBinding()]
param(
    [string]$Root = 'C:\VI\Repack'
)

$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$probeDir = Join-Path $Root 'reports\tool-probe'
$null = New-Item -ItemType Directory -Path $probeDir -Force
$logPath = Join-Path $probeDir "VIRepack-ToolProbe_$stamp.txt"
$jsonPath = Join-Path $probeDir "VIRepack-ToolProbe_$stamp.json"

$script:CommandResults = New-Object System.Collections.Generic.List[object]
$script:FileResults = New-Object System.Collections.Generic.List[object]
$script:EnvironmentResults = New-Object System.Collections.Generic.List[object]

function Add-Log {
    param([string]$Text)
    $Text | Out-File -FilePath $logPath -Append -Encoding UTF8
}

function Get-ExecutableInfo {
    param([string]$Name, [string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $item = [pscustomobject]@{ Name=$Name; Path=$Path; Exists=$false; Length=$null; FileVersion=$null; ProductVersion=$null; SHA256=$null }
        $script:FileResults.Add($item)
        Add-Log "[MISSING] $Name : $Path"
        return
    }
    $f = Get-Item -LiteralPath $Path
    $v = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    $item = [pscustomobject]@{ Name=$Name; Path=$Path; Exists=$true; Length=$f.Length; FileVersion=$v.FileVersion; ProductVersion=$v.ProductVersion; SHA256=$hash }
    $script:FileResults.Add($item)
    Add-Log ("[FILE] {0}`r`n  Bytes={1}`r`n  FileVersion={2}`r`n  ProductVersion={3}`r`n  SHA256={4}" -f $Name,$f.Length,$v.FileVersion,$v.ProductVersion,$hash)
}

function Invoke-HelpProbe {
    param([string]$Name, [string]$Exe, [string[]]$Arguments)
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) {
        $script:CommandResults.Add([pscustomobject]@{ Name=$Name; Executable=$Exe; Arguments=($Arguments -join ' '); ExitCode=$null; Status='MISSING'; OutputFile=$null })
        Add-Log "[SKIP] $Name - executable missing: $Exe"
        return
    }
    $safe = ($Name -replace '[^A-Za-z0-9_.-]','_')
    $outFile = Join-Path $probeDir ($safe + '.txt')
    Add-Log "`r`n========== $Name =========="
    Add-Log ("EXE: {0}`r`nARGS: {1}" -f $Exe,($Arguments -join ' '))
    try {
        $global:LASTEXITCODE = -999
        $captured = & $Exe @Arguments 2>&1
        $exitCode = $global:LASTEXITCODE
        if ($null -eq $exitCode -or $exitCode -eq -999) { $exitCode = 0 }
        $outputText = ($captured | Out-String -Width 300).TrimEnd()
        if ([string]::IsNullOrWhiteSpace($outputText)) { $outputText = '[No output returned]' }
        $outputText | Out-File -FilePath $outFile -Encoding UTF8
        Add-Log ("EXIT CODE: {0}`r`n{1}" -f $exitCode,$outputText)
        $script:CommandResults.Add([pscustomobject]@{ Name=$Name; Executable=$Exe; Arguments=($Arguments -join ' '); ExitCode=$exitCode; Status='RAN'; OutputFile=$outFile })
    }
    catch {
        $msg = $_.Exception.Message
        $msg | Out-File -FilePath $outFile -Encoding UTF8
        Add-Log "[EXCEPTION] $msg"
        $script:CommandResults.Add([pscustomobject]@{ Name=$Name; Executable=$Exe; Arguments=($Arguments -join ' '); ExitCode=$null; Status='EXCEPTION'; OutputFile=$outFile; Error=$msg })
    }
}

Add-Log "VI REPACK TOOL PROBE"
Add-Log "Timestamp: $(Get-Date -Format o)"
Add-Log "Workspace: $Root"
Add-Log "PowerShell: $($PSVersionTable.PSVersion)"
Add-Log "Computer: $env:COMPUTERNAME"
Add-Log "User: $env:USERNAME"
Add-Log ""

if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    throw "Workspace not found: $Root"
}

$cli      = Join-Path $Root 'tools\openrage\release-current\openrage-cli.exe'
$forge    = Join-Path $Root 'tools\forge9\forge9-x86_64-pc-windows-msvc.exe'
$texconv  = Join-Path $Root 'tools\directxtex\texconv.exe'
$texdiag  = Join-Path $Root 'tools\directxtex\texdiag.exe'
$texasm   = Join-Path $Root 'tools\directxtex\texassemble.exe'
$source   = Join-Path $Root 'tools\openrage\source-main'

Get-ExecutableInfo 'OpenRage CLI' $cli
Get-ExecutableInfo 'Forge9' $forge
Get-ExecutableInfo 'DirectXTex texconv' $texconv
Get-ExecutableInfo 'DirectXTex texdiag' $texdiag
Get-ExecutableInfo 'DirectXTex texassemble' $texasm

# These are help/version probes only; no input pack is opened or changed.
Invoke-HelpProbe 'OpenRage root help' $cli @('help')
Invoke-HelpProbe 'OpenRage TTPF usage' $cli @('ttpf')
Invoke-HelpProbe 'OpenRage TTPF info help' $cli @('ttpf','info','--help')
Invoke-HelpProbe 'OpenRage TTPF export help' $cli @('ttpf','export','--help')
Invoke-HelpProbe 'OpenRage TTPF replace help' $cli @('ttpf','replace','--help')
Invoke-HelpProbe 'OpenRage TTPF plan help' $cli @('ttpf','plan','--help')
Invoke-HelpProbe 'OpenRage TTPF calibrate help' $cli @('ttpf','calibrate','--help')
Invoke-HelpProbe 'OpenRage TTPF tables help' $cli @('ttpf','tables','--help')
Invoke-HelpProbe 'Forge9 root help' $forge @('--help')
Invoke-HelpProbe 'Forge9 texture help' $forge @('texture','--help')
Invoke-HelpProbe 'texconv help' $texconv @('-?')
Invoke-HelpProbe 'texdiag help' $texdiag @('-?')
Invoke-HelpProbe 'texassemble help' $texasm @('-?')

# Determine whether source-main is a real Git checkout or just an extracted source snapshot.
Add-Log "`r`n========== SOURCE CHECKOUT =========="
if (Test-Path -LiteralPath $source -PathType Container) {
    $git = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($git -and (Test-Path -LiteralPath (Join-Path $source '.git'))) {
        $branch = (& git -C $source branch --show-current 2>&1 | Out-String).Trim()
        $head = (& git -C $source rev-parse HEAD 2>&1 | Out-String).Trim()
        $status = (& git -C $source status --short --branch 2>&1 | Out-String).Trim()
        Add-Log "Git branch: $branch`r`nGit HEAD: $head`r`nGit status:`r`n$status"
        $script:EnvironmentResults.Add([pscustomobject]@{ Name='OpenRage source checkout'; Status='GIT'; Branch=$branch; Head=$head; GitStatus=$status })
    } else {
        Add-Log 'source-main exists, but no .git directory or git.exe was found. Treating it as a source snapshot until proven otherwise.'
        $toml = Join-Path $source 'Cargo.toml'
        if (Test-Path -LiteralPath $toml) {
            $lines = Get-Content -LiteralPath $toml -TotalCount 35
            Add-Log ('Cargo.toml first 35 lines:' + "`r`n" + ($lines -join "`r`n"))
        }
        $script:EnvironmentResults.Add([pscustomobject]@{ Name='OpenRage source checkout'; Status='SOURCE_SNAPSHOT'; Branch=$null; Head=$null })
    }
} else {
    Add-Log 'source-main directory not found.'
}

# Rust build tools: report presence only; this script does not build anything.
foreach ($tool in @('rustc','cargo','just','git')) {
    $cmd = Get-Command ($tool + '.exe') -ErrorAction SilentlyContinue
    if (-not $cmd) { $cmd = Get-Command $tool -ErrorAction SilentlyContinue }
    if ($cmd) {
        $ver = (& $cmd.Source --version 2>&1 | Out-String).Trim()
        Add-Log "[BUILD TOOL] $tool : $($cmd.Source) : $ver"
        $script:EnvironmentResults.Add([pscustomobject]@{ Name=$tool; Status='FOUND'; Path=$cmd.Source; Version=$ver })
    } else {
        Add-Log "[BUILD TOOL] $tool : NOT FOUND"
        $script:EnvironmentResults.Add([pscustomobject]@{ Name=$tool; Status='NOT_FOUND' })
    }
}

# Read-only Windows and storage context.
try {
    $os = Get-CimInstance Win32_OperatingSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $computer = Get-CimInstance Win32_ComputerSystem
    $sys = [pscustomobject]@{
        OS = $os.Caption
        OSVersion = $os.Version
        OSBuild = $os.BuildNumber
        OSArchitecture = $os.OSArchitecture
        CPU = $cpu.Name
        LogicalProcessors = $cpu.NumberOfLogicalProcessors
        RAM_GiB = [math]::Round($computer.TotalPhysicalMemory / 1GB,2)
        PowerShell = $PSVersionTable.PSVersion.ToString()
    }
    $script:EnvironmentResults.Add([pscustomobject]@{ Name='System'; Status='READ'; Details=$sys })
    Add-Log "`r`nSYSTEM:`r`n$(($sys | Format-List | Out-String).Trim())"
} catch { Add-Log "System CIM query warning: $($_.Exception.Message)" }

try {
    $volumes = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
        [pscustomobject]@{ DeviceID=$_.DeviceID; FileSystem=$_.FileSystem; Size_GiB=[math]::Round($_.Size/1GB,2); Free_GiB=[math]::Round($_.FreeSpace/1GB,2) }
    }
    Add-Log "`r`nLOCAL VOLUMES:`r`n$(($volumes | Format-Table -AutoSize | Out-String).Trim())"
    $script:EnvironmentResults.Add([pscustomobject]@{ Name='Local volumes'; Status='READ'; Details=$volumes })
} catch { Add-Log "Volume query warning: $($_.Exception.Message)" }

$testDir = Join-Path $Root 'test'
$testFiles = @()
if (Test-Path -LiteralPath $testDir) {
    $testFiles = @(Get-ChildItem -LiteralPath $testDir -File -Filter '*.ttpf' -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{ Name=$_.Name; Length=$_.Length; Size_GiB=[math]::Round($_.Length/1GB,3); FullName=$_.FullName }
    })
}
$script:EnvironmentResults.Add([pscustomobject]@{ Name='Test folder'; Status='READ'; Path=$testDir; TtpfCount=$testFiles.Count; Files=$testFiles })
Add-Log "`r`nTEST FOLDER: $testDir`r`nTTPF files found: $($testFiles.Count)"
foreach ($f in $testFiles) { Add-Log ("  {0} | {1} bytes | {2} GiB" -f $f.Name,$f.Length,$f.Size_GiB) }

$report = [pscustomobject]@{
    Generated = (Get-Date).ToString('o')
    Workspace = $Root
    LogFile = $logPath
    Files = @($script:FileResults)
    Commands = @($script:CommandResults)
    Environment = @($script:EnvironmentResults)
}
$report | ConvertTo-Json -Depth 8 | Out-File -FilePath $jsonPath -Encoding UTF8

Add-Log "`r`n========== SUMMARY =========="
Add-Log "File report: $jsonPath"
Add-Log "Text log: $logPath"
Add-Log 'Probe complete. No TTPF input was processed and no game/tool/source files were modified.'

Write-Host ''
Write-Host 'VI Repack tool probe complete.' -ForegroundColor Green
Write-Host "Text report: $logPath"
Write-Host "JSON report: $jsonPath"
Write-Host 'No game files or TTPF packs were modified.'
