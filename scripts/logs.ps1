[CmdletBinding()]
param(
    [switch]$Docker,
    [int]$Tail = 100
)
. (Join-Path $PSScriptRoot '_common.ps1')
Assert-Docker
if ($Docker) {
    $result = Invoke-ComposeStreaming logs --tail ([string]$Tail) -f wordpress db wpcli
} else {
    Write-Host 'Following wp-content/debug.log (Ctrl+C to stop)...' -ForegroundColor Cyan
    $touchResult = Get-ComposeCommandResult exec -T -u 33:33 wordpress touch /var/www/html/wp-content/debug.log
    if ($touchResult.ExitCode -ne 0) {
        Write-NativeResultOutput -Result $touchResult
        exit $touchResult.ExitCode
    }
    $result = Invoke-ComposeStreaming exec -u 33:33 wordpress tail -n ([string]$Tail) -F /var/www/html/wp-content/debug.log
}
exit $result.ExitCode
