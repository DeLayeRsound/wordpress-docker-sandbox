[CmdletBinding()]
param()
. (Join-Path $PSScriptRoot '_common.ps1')

try {
    Ensure-EnvFile
    Assert-Docker
    $oldUrl = (Get-DotEnv 'WP_PUBLIC_URL').TrimEnd('/')
    $localUrl = Get-LocalUrl

    Set-DotEnv -Name 'WP_PUBLIC_URL' -Value $localUrl
    $ngrokStop = Get-ComposeCommandResult --profile ngrok stop ngrok
    if ($ngrokStop.ExitCode -ne 0) { Write-Warning 'The ngrok container could not be stopped before switching URLs.' }
    Invoke-ComposeQuiet up --detach --force-recreate wordpress wpcli | Out-Null
    Wait-ForComposeServiceHealthy -Service wordpress -Seconds 180
    Set-WordPressContentUrl -OldUrl $oldUrl -NewUrl $localUrl

    $probe = Wait-ForHttp -Url $localUrl -RequestTimeoutSeconds 90
    Write-Status OK "WordPress is local again: $localUrl (HTTP $($probe.Status))"
} catch {
    Write-Error "Could not switch to localhost: $($_.Exception.Message)"
    exit 1
}
