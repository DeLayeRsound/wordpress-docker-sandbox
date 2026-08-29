[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^https?://')]
    [string]$SourceUrl,
    [switch]$DryRun
)
. (Join-Path $PSScriptRoot '_common.ps1')

try {
    Ensure-EnvFile
    Assert-Docker
    $targetUrl = (Get-DotEnv 'WP_PUBLIC_URL').TrimEnd('/')
    $source = $SourceUrl.TrimEnd('/')
    if (-not $targetUrl) { throw 'WP_PUBLIC_URL is missing from .env.' }
    if (-not (Test-WpInstalled)) { throw 'WordPress is not installed or WP-CLI cannot reach it.' }
    if ($source -eq $targetUrl) { throw 'SourceUrl and WP_PUBLIC_URL are the same; nothing to replace.' }

    $arguments = @('search-replace', $source, $targetUrl, '--all-tables-with-prefix', '--skip-columns=guid', '--precise', '--recurse-objects', '--report-changed-only')
    if ($DryRun) { $arguments += '--dry-run' }

    Write-Host "Serialized-data-aware replacement: $source -> $targetUrl" -ForegroundColor Cyan
    if ($DryRun) { Write-Host 'DRY RUN: the database will not be changed.' -ForegroundColor Yellow }
    Invoke-Wp @arguments

    if (-not $DryRun) {
        Invoke-Wp rewrite flush --hard
        Invoke-Wp cache flush
        $transientCleanup = Get-WpCommandResult transient delete --all
        if ($transientCleanup.ExitCode -ne 0) { Write-Warning 'Transient cleanup was not supported; cache flush completed.' }
    }

    $dbHome = @(Get-WpOutput option get home) -join "`n"
    $dbSiteUrl = @(Get-WpOutput option get siteurl) -join "`n"
    $runtime = @(Get-ComposeOutput exec -T wordpress php -r 'define("WP_USE_THEMES",false); require "/var/www/html/wp-load.php"; echo "WP_HOME=".WP_HOME.PHP_EOL."WP_SITEURL=".WP_SITEURL.PHP_EOL;')
    Write-Host ''
    Write-Host 'Final URL state:' -ForegroundColor Cyan
    Write-Host "  Database home:    $dbHome"
    Write-Host "  Database siteurl: $dbSiteUrl"
    $runtime | ForEach-Object { Write-Host "  Runtime $_" }
    Write-Status OK $(if ($DryRun) { 'Dry run completed successfully.' } else { 'Post-restore repair completed successfully.' })
} catch {
    Write-Error "Post-restore repair failed: $($_.Exception.Message)"
    exit 1
}
