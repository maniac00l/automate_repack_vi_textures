[CmdletBinding()]
param(
    [string]$Root = 'C:\VI\Repack'
)

$ErrorActionPreference = 'Stop'
$Root = [System.IO.Path]::GetFullPath($Root)
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    throw "Workspace not found: $Root. Run Initialize-VIRepack.ps1 first."
}

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$outDir = Join-Path $Root 'reports\inventory'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

$scanRoots = @(
    (Join-Path $Root 'downloads'),
    (Join-Path $Root 'tools'),
    (Join-Path $Root 'test'),
    (Join-Path $Root 'references\game-inventory')
)

$files = @()
foreach ($scanRoot in $scanRoots) {
    if (Test-Path -LiteralPath $scanRoot -PathType Container) {
        Get-ChildItem -LiteralPath $scanRoot -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $item = $_
            $relative = $item.FullName.Substring($Root.Length).TrimStart('\')
            $version = $null
            $product = $null
            if ($item.Extension -in @('.exe', '.dll')) {
                try {
                    $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($item.FullName)
                    $version = $vi.FileVersion
                    $product = $vi.ProductVersion
                } catch { }
            }
            $files += [pscustomobject]@{
                RelativePath = $relative
                Name = $item.Name
                Extension = $item.Extension
                SizeBytes = [int64]$item.Length
                SizeMiB = [math]::Round(($item.Length / 1MB), 3)
                LastWriteTime = $item.LastWriteTime.ToString('s')
                FileVersion = $version
                ProductVersion = $product
            }
        }
    }
}

$os = $null
$computer = $null
$gpus = @()
try { $os = Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber, OSArchitecture } catch { }
try { $computer = Get-CimInstance Win32_ComputerSystem | Select-Object Manufacturer, Model, TotalPhysicalMemory } catch { }
try {
    $gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object {
        [pscustomobject]@{
            Name = $_.Name
            DriverVersion = $_.DriverVersion
            VideoProcessor = $_.VideoProcessor
            AdapterRAMBytes = $_.AdapterRAM
        }
    })
} catch { }

$drives = @()
Get-PSDrive -PSProvider FileSystem | ForEach-Object {
    $free = if ($null -ne $_.Free) { [int64]$_.Free } else { $null }
    $used = if ($null -ne $_.Used) { [int64]$_.Used } else { $null }
    $drives += [pscustomobject]@{
        Name = $_.Name
        Root = $_.Root
        FreeBytes = $free
        FreeGiB = if ($null -ne $free) { [math]::Round(($free / 1GB), 2) } else { $null }
        UsedBytes = $used
    }
}

$exeCandidates = @($files | Where-Object { $_.Extension -eq '.exe' } | Select-Object RelativePath, SizeMiB, FileVersion, ProductVersion)
$payload = [pscustomobject]@{
    Generated = (Get-Date).ToString('o')
    WorkspaceRoot = $Root
    PowerShellVersion = $PSVersionTable.PSVersion.ToString()
    OS = $os
    Computer = $computer
    GPUs = $gpus
    Drives = $drives
    Executables = $exeCandidates
    FileCount = $files.Count
    Files = $files
}

$jsonPath = Join-Path $outDir ("VIRepack-Inventory_{0}.json" -f $stamp)
$csvPath = Join-Path $outDir ("VIRepack-Inventory_{0}.csv" -f $stamp)
$payload | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
$files | Sort-Object RelativePath | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8

Write-Host ''
Write-Host 'Workspace inventory complete.' -ForegroundColor Green
Write-Host ("Files indexed: {0}" -f $files.Count)
Write-Host ("JSON report: {0}" -f $jsonPath)
Write-Host ("CSV report:  {0}" -f $csvPath)
Write-Host ''
Write-Host 'The script only reads file metadata and system information. It does not execute tools or modify game files.'
