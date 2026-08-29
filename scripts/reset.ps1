[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$CleanWpContent,
    [switch]$ForDistribution
)
. (Join-Path $PSScriptRoot '_common.ps1')

if ($CleanWpContent -and $ForDistribution) {
    throw 'Choose either -CleanWpContent or -ForDistribution, not both.'
}

Assert-Docker

Write-Status WARN 'This removes only this project containers and its wp_data/db_data volumes.'
Write-Status INFO 'Host wp-content, backups/updraft, .env, and reusable project files will remain.'
if (-not $Force) {
    $answer = Read-Host 'Type RESET to permanently delete the local WordPress installation and database'
    if ($answer -cne 'RESET') {
        Write-Host 'Reset cancelled.'
        exit 0
    }
}

Invoke-Compose --profile ngrok down --volumes --remove-orphans
Write-Status OK 'Local WordPress core and database volumes were deleted.'
Write-Status INFO 'Host wp-content was preserved.'
Write-Status INFO 'Backup files were preserved.'

$projectPrefix = $script:ProjectRoot.TrimEnd('\') + '\'
function Assert-ProjectChildPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($projectPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove anything outside the project: $fullPath"
    }
    return $fullPath
}

function Clear-HostDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)
    $fullPath = Assert-ProjectChildPath -Path $Path
    New-Item -ItemType Directory -Force -Path $fullPath | Out-Null
    $removed = 0
    Get-ChildItem -LiteralPath $fullPath -Force | Where-Object { $_.Name -ne '.gitkeep' } | ForEach-Object {
        $itemPath = Assert-ProjectChildPath -Path $_.FullName
        Remove-Item -LiteralPath $itemPath -Recurse -Force
        $removed++
    }
    $gitkeepPath = Join-Path $fullPath '.gitkeep'
    if (-not (Test-Path -LiteralPath $gitkeepPath -PathType Leaf)) {
        [System.IO.File]::WriteAllText($gitkeepPath, '', [System.Text.UTF8Encoding]::new($false))
    }
    return $removed
}

$wpContentPath = Join-Path $script:ProjectRoot 'wp-content'
$updraftPath = Join-Path $script:ProjectRoot 'backups\updraft'

if ($CleanWpContent) {
    Write-Status WARN 'This permanently deletes local wp-content themes, plugins, uploads, languages, caches, and other files.'
    Write-Status INFO 'backups/updraft will remain.'
    $cleanAnswer = Read-Host 'Type CLEAN-WP-CONTENT to continue'
    if ($cleanAnswer -cne 'CLEAN-WP-CONTENT') {
        Write-Status WARN 'wp-content cleanup cancelled. Runtime reset is complete; host wp-content was preserved.'
        exit 0
    }
    $removedWpContent = Clear-HostDirectory -Path $wpContentPath
    Write-Status OK "Host wp-content was cleaned ($removedWpContent top-level item(s) removed); .gitkeep and backups were preserved."
    exit 0
}

if (-not $ForDistribution) { exit 0 }

Write-Status WARN 'Distribution cleanup removes host wp-content, backup archives, dumps, logs, and temporary artifacts.'
Write-Status INFO '.env remains on this machine and stays ignored by Git.'
$distributionAnswer = Read-Host 'Type DISTRIBUTE to clean distribution artifacts'
if ($distributionAnswer -cne 'DISTRIBUTE') {
    Write-Status WARN 'Distribution cleanup cancelled. Runtime reset is complete; backup files were preserved.'
    exit 0
}

function Remove-DistributionFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($projectPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove a file outside the project: $fullPath"
    }
    if ([System.IO.Path]::GetFileName($fullPath) -eq '.gitkeep') { return 0 }
    Remove-Item -LiteralPath $fullPath -Force
    return 1
}

$removedWpContent = Clear-HostDirectory -Path $wpContentPath
$removedBackups = Clear-HostDirectory -Path $updraftPath
$removedFiles = 0

$gitPath = Join-Path $script:ProjectRoot '.git'
Get-ChildItem -LiteralPath $script:ProjectRoot -Recurse -Force -File |
    Where-Object {
        $_.FullName -notlike "$updraftPath*" -and
        $_.FullName -notlike "$wpContentPath*" -and
        $_.FullName -notlike "$gitPath*" -and
        ($_.Name -match '(?i)(\.sql($|\.)|\.dump$|\.log$|^\.sandbox-|\.tmp$|\.bak$)')
    } |
    ForEach-Object { $removedFiles += Remove-DistributionFile -Path $_.FullName }

foreach ($directoryName in @('logs', 'tmp', '.tmp')) {
    $directoryPath = Join-Path $script:ProjectRoot $directoryName
    if (Test-Path -LiteralPath $directoryPath -PathType Container) {
        $resolvedDirectory = [System.IO.Path]::GetFullPath($directoryPath)
        if (-not $resolvedDirectory.StartsWith($projectPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove a directory outside the project: $resolvedDirectory"
        }
        Remove-Item -LiteralPath $resolvedDirectory -Recurse -Force
    }
}

Write-Status OK "Distribution cleanup completed. Removed $removedWpContent wp-content item(s), $removedBackups backup item(s), and $removedFiles other generated file(s); reusable source and .env were preserved."
