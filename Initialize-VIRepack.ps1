[CmdletBinding()]
param(
    [string]$Root = 'C:\VI\Repack'
)

$ErrorActionPreference = 'Stop'
$Root = [System.IO.Path]::GetFullPath($Root)

$folders = @(
    '00_README',
    'downloads\openrage',
    'downloads\forge9',
    'downloads\directxtex',
    'downloads\optional',
    'tools\openrage\release-current',
    'tools\openrage\source-main',
    'tools\openrage\build-main',
    'tools\forge9',
    'tools\directxtex',
    'tools\optional\ttpf-studio',
    'config\profiles',
    'config\target-map',
    'config\tool-manifests',
    'test',
    'working\active',
    'working\jobs',
    'working\temp',
    'exports\raw',
    'exports\png',
    'exports\dds',
    'exports\metadata',
    'candidates\unvalidated',
    'validated',
    'backups\source-packs',
    'backups\game-files',
    'backups\manifests',
    'deploy\staging',
    'deploy\rollback',
    'reports\inventory',
    'reports\texture-census',
    'reports\size-estimates',
    'reports\validation',
    'reports\benchmarks',
    'logs',
    'quarantine',
    'references\game-inventory',
    'state\locks',
    'state\sessions'
)

New-Item -ItemType Directory -Path $Root -Force | Out-Null
foreach ($relative in $folders) {
    $full = Join-Path $Root $relative
    New-Item -ItemType Directory -Path $full -Force | Out-Null
}

$readmePath = Join-Path $Root '00_README\START-HERE.txt'
if (-not (Test-Path -LiteralPath $readmePath)) {
    $readme = @'
VI REPACK WORKSPACE — START HERE

ROOT
  C:\VI\Repack

FIRST SETUP
  1. Keep the original game installation untouched.
  2. Put downloaded ZIP files in .\downloads\<tool>\.
  3. Extract each tool into its own folder under .\tools\; do not mix versions.
  4. Put exactly ONE copied .ttpf file in .\test\ for a test run.
  5. Never move the only copy of a game file into this workspace. COPY it.

TOOL LOCATIONS
  OpenRage release ZIP     .\tools\openrage\release-current\
  OpenRage source checkout .\tools\openrage\source-main\
  OpenRage source build    .\tools\openrage\build-main\
  Forge9                   .\tools\forge9\
  DirectXTex / texconv     .\tools\directxtex\
  TTPF Studio (optional)   .\tools\optional\ttpf-studio\

WORKFLOW AREAS
  .\test\                   One copied input pack; one at a time.
  .\working\active\         Current job's isolated workspace.
  .\working\jobs\           Completed/interrupted job workspaces.
  .\working\temp\           Disposable scratch data.
  .\exports\                Exported source textures and metadata.
  .\candidates\unvalidated\ Rebuilt packs not yet approved.
  .\validated\              Packs that passed offline structural checks.
  .\backups\source-packs\   Immutable source pack copies.
  .\backups\game-files\     Original game files before deployment.
  .\backups\manifests\     SHA-256 manifests and path records.
  .\deploy\staging\         Files staged for a separately approved install.
  .\deploy\rollback\        Restore-ready copies and rollback records.
  .\reports\                Inventories, estimated bytes, validation and tests.
  .\logs\                   Full command output and run logs.
  .\quarantine\             Unsupported, ambiguous or failed inputs.
  .\config\                 Profiles, path mapping and tool versions.

SAFETY RULES
  - Conversion scripts must write to a candidate path, never over the input.
  - No pack is deployed automatically after conversion.
  - No file inside an RPF archive is modified by the standalone TTPF workflow.
  - A successful file reopen/round-trip is not proof that the game accepts it.
  - Keep the source pack and its SHA-256 recorded until in-game testing passes.
  - Unsupported texture types/formats are skipped and reported, never guessed.

Do not run a batch converter yet. First verify the OpenRage binary's actual
TTPF command capabilities and compare them with the current source documentation.
The release and main-branch builds must remain in separate directories.
'@
    Set-Content -LiteralPath $readmePath -Value $readme -Encoding UTF8
}

$treePath = Join-Path $Root '00_README\FOLDER-TREE.txt'
$lines = @('VI REPACK WORKSPACE', ('Root: ' + $Root), '')
foreach ($relative in $folders) {
    $lines += ('  ' + $relative)
}
Set-Content -LiteralPath $treePath -Value $lines -Encoding UTF8

Write-Host ''
Write-Host 'VI Repack workspace created.' -ForegroundColor Green
Write-Host ("Root: {0}" -f $Root)
Write-Host ("Directories created/confirmed: {0}" -f $folders.Count)
Write-Host ("Read this first: {0}" -f $readmePath)
Write-Host ''
Write-Host 'Next: place tool downloads in downloads\ and extract them into their matching tools\ folders.'
Write-Host 'Do not put original game files in test\; place one COPIED .ttpf there for the pilot.'
