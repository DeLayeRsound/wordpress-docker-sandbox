[CmdletBinding()]
param([switch]$OpenBrowser)

. (Join-Path $PSScriptRoot '_common.ps1')

$apiUrl = $null
$inspectorUrl = $null
$publicUrl = $null
$agentRunning = $false
$tunnelDiscovered = $false
$wordpressHealthy = $false

function Write-NgrokFailureDiagnostics {
    Write-Host ''
    if ($agentRunning) { Write-Status OK 'ngrok agent running' }
    if ($tunnelDiscovered) { Write-Status OK 'HTTPS tunnel discovered' }
    if ($wordpressHealthy) { Write-Status OK 'WordPress container healthy' }
    if ($publicUrl) { Write-Status INFO "Public URL: $publicUrl" }
    if ($inspectorUrl) { Write-Status INFO "Inspector: $inspectorUrl" }

    $logs = Get-ComposeCommandResult --profile ngrok logs --tail 20 ngrok
    if (@($logs.StdOut).Count -gt 0 -or @($logs.StdErr).Count -gt 0) {
        Write-Host ''
        Write-Host 'Recent ngrok container logs:' -ForegroundColor Yellow
        @($logs.StdOut + $logs.StdErr) | Select-Object -Last 20 | ForEach-Object { Write-Host "  $_" }
    }
    if ($tunnelDiscovered) {
        Write-Host ''
        Write-Status INFO 'The tunnel was left running for inspection.'
        Write-Status INFO 'Run .\scripts\local.ps1 to restore localhost, or stop.bat to stop the complete sandbox.'
    }
}

try {
    Write-Host 'WordPress Docker Sandbox - ngrok'
    Write-Host '================================'
    Write-Host ''

    Ensure-EnvFile
    Assert-Docker
    if (-not (Get-DotEnv 'NGROK_AUTHTOKEN')) { throw 'NGROK_AUTHTOKEN is empty in .env.' }

    Invoke-ComposeQuiet up --detach db wordpress wpcli | Out-Null
    Wait-ForComposeServiceHealthy -Service wordpress -Seconds 180
    $wordpressHealthy = $true
    Write-Status OK 'WordPress healthy'

    $hostPort = Get-DotEnv 'HOST_PORT'
    if (-not $hostPort) { $hostPort = '8080' }
    $localStaticUrl = "http://127.0.0.1:$hostPort/wp-includes/css/dashicons.min.css"
    $localStaticProbe = Get-HttpProbe -Url $localStaticUrl -RequestTimeoutSeconds 15 -MaxRedirects 0
    if ($localStaticProbe.Status -ne 200) {
        $detail = if ($localStaticProbe.Error) { $localStaticProbe.Error } else { "HTTP $($localStaticProbe.Status)" }
        throw "WordPress HTTP upstream is unavailable on localhost. $detail"
    }

    $oldUrl = (Get-DotEnv 'WP_PUBLIC_URL').TrimEnd('/')
    $inspectPort = Get-DotEnv 'NGROK_INSPECT_PORT'
    if (-not $inspectPort) { $inspectPort = '4040' }
    $inspectorUrl = "http://localhost:$inspectPort"
    $apiUrl = "http://127.0.0.1:$inspectPort/api/tunnels"

    Invoke-ComposeQuiet --profile ngrok up --detach ngrok | Out-Null
    $runningServices = Get-ComposeCommandResult --profile ngrok ps --status running --services
    $agentRunning = $runningServices.ExitCode -eq 0 -and @($runningServices.StdOut) -contains 'ngrok'
    if (-not $agentRunning) { throw 'ngrok agent failed to start.' }

    $deadline = (Get-Date).AddSeconds(60)
    $lastApiError = $null
    do {
        try {
            $data = Invoke-RestMethod -Uri $apiUrl -TimeoutSec 5
            $publicUrl = $data.tunnels |
                Where-Object { $_.proto -eq 'https' -and $_.public_url } |
                Select-Object -First 1 -ExpandProperty public_url
            if ($publicUrl) { break }
        } catch {
            $lastApiError = $_.Exception.Message
        }
        $runningServices = Get-ComposeCommandResult --profile ngrok ps --status running --services
        if ($runningServices.ExitCode -ne 0 -or @($runningServices.StdOut) -notcontains 'ngrok') {
            $agentRunning = $false
            throw 'ngrok agent stopped before its local API published a tunnel.'
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)

    if (-not $publicUrl) {
        if ($lastApiError) { throw "ngrok local API remained unavailable: $lastApiError" }
        throw 'ngrok local API is available, but no HTTPS tunnel was published within 60 seconds.'
    }

    $publicUrl = $publicUrl.TrimEnd('/')
    $tunnelDiscovered = $true
    Write-Status OK 'ngrok tunnel created'
    Write-Status INFO "Public URL: $publicUrl"
    Write-Status INFO "Inspector: $inspectorUrl"

    Set-DotEnv -Name 'WP_PUBLIC_URL' -Value $publicUrl
    $containerUrl = Get-ComposeCommandResult exec -T wordpress printenv WP_PUBLIC_URL
    $wpcliUrl = Get-ComposeCommandResult exec -T wpcli printenv WP_PUBLIC_URL
    $mustRecreateWordPress = $containerUrl.ExitCode -ne 0 -or (@($containerUrl.StdOut) -join '').TrimEnd('/') -ne $publicUrl
    $mustRecreateWpCli = $wpcliUrl.ExitCode -ne 0 -or (@($wpcliUrl.StdOut) -join '').TrimEnd('/') -ne $publicUrl
    if ($mustRecreateWordPress -or $mustRecreateWpCli) {
        Invoke-ComposeQuiet up --detach --force-recreate wordpress wpcli | Out-Null
        Wait-ForComposeServiceHealthy -Service wordpress -Seconds 180
    }

    $probeHeaders = @{ 'ngrok-skip-browser-warning' = '1' }
    $publicStaticUrl = "$publicUrl/wp-includes/css/dashicons.min.css"
    $staticProbe = Get-HttpProbe -Url $publicStaticUrl -Headers $probeHeaders -RequestTimeoutSeconds 20 -MaxRedirects 2
    if ($staticProbe.Status -ne 200) {
        $detail = if ($staticProbe.Error) { $staticProbe.Error } else { "HTTP $($staticProbe.Status)" }
        throw "ngrok tunnel is published, but its WordPress static upstream failed: $detail"
    }

    Set-WordPressContentUrl -OldUrl $oldUrl -NewUrl $publicUrl
    try {
        $applicationProbe = Wait-ForHttp -Url "$publicUrl/" -Seconds 180 -Headers $probeHeaders -RequestTimeoutSeconds 90 -MaxRedirects 8
    } catch {
        throw "Public HTTP verification failed. $($_.Exception.Message)"
    }
    $expectedHost = ([System.Uri]$publicUrl).DnsSafeHost
    $finalUri = [System.Uri]$applicationProbe.FinalUrl
    if ($finalUri.DnsSafeHost -ne $expectedHost) {
        throw "Public WordPress redirected outside the tunnel to $($applicationProbe.FinalUrl)."
    }
    if ($applicationProbe.FinalUrl -match '(?i)https?://(localhost|127\.0\.0\.1)(:|/)') {
        throw "Public WordPress redirected back to localhost: $($applicationProbe.FinalUrl)."
    }

    Write-Host ''
    Write-Status OK 'ngrok tunnel ready'
    Write-Host ''
    Write-Host 'Public URL:'
    Write-Host $publicUrl -ForegroundColor Cyan
    Write-Host ''
    Write-Host 'Inspector:'
    Write-Host $inspectorUrl -ForegroundColor Cyan

    if ($OpenBrowser -and $env:SANDBOX_NO_BROWSER -ne '1') { Start-Process $publicUrl }
} catch {
    Write-Host ''
    Write-Status ERROR $_.Exception.Message
    Write-NgrokFailureDiagnostics
    exit 1
}
