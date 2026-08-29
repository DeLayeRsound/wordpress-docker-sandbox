[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot '_common.ps1')

try {
    Ensure-EnvFile
    Assert-Docker

    $oldUrl = (Get-DotEnv 'WP_PUBLIC_URL').TrimEnd('/')
    $localUrl = Get-LocalUrl

    # Repair the persistent runtime configuration first, even if WordPress is unavailable.
    Set-DotEnv -Name 'WP_PUBLIC_URL' -Value $localUrl
    if ($oldUrl -and $oldUrl -ne $localUrl) {
        $running = Get-ComposeCommandResult ps --status running --services
        if ($running.ExitCode -eq 0 -and @($running.StdOut) -contains 'wpcli') {
            try {
                Set-WordPressContentUrl -OldUrl $oldUrl -NewUrl $localUrl
            } catch {
                Write-Status WARN "WP_PUBLIC_URL was restored, but stored-content URL cleanup could not run: $($_.Exception.Message)"
            }
        } else {
            Write-Status WARN 'WP_PUBLIC_URL was restored; WP-CLI was unavailable, so stored-content URL cleanup was skipped.'
        }
    }

    # `down` includes the ngrok profile, removes every project container/network,
    # and intentionally leaves named volumes and host-mounted data intact.
    Invoke-ComposeQuiet --profile ngrok down --remove-orphans | Out-Null
    $remaining = Get-ComposeCommandResult --profile ngrok ps --status running -q
    if ($remaining.ExitCode -ne 0) {
        throw (Get-NativeFailureText -Result $remaining -Description 'Final project container check')
    }
    if (@($remaining.StdOut).Count -gt 0) { throw 'One or more project containers are still running.' }

    Write-Status OK 'Complete sandbox stopped, including ngrok.'
    Write-Status OK "Local URL restored: $localUrl"
    Write-Status INFO 'Named volumes, host wp-content, backups, and .env were preserved.'
} catch {
    Write-Status ERROR "Could not stop the complete sandbox: $($_.Exception.Message)"
    exit 1
}
