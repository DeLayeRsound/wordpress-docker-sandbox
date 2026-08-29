Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ProjectRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:ComposeFile = Join-Path $script:ProjectRoot 'compose.yml'
$script:EnvPath = Join-Path $script:ProjectRoot '.env'
$script:EnvExamplePath = Join-Path $script:ProjectRoot '.env.example'

function Write-Status {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('OK', 'INFO', 'WARN', 'ERROR')][string]$Level,
        [Parameter(Mandatory = $true)][string]$Message
    )
    $color = switch ($Level) {
        'OK' { 'Green' }
        'INFO' { 'Cyan' }
        'WARN' { 'Yellow' }
        default { 'Red' }
    }
    Write-Host "[$Level] $Message" -ForegroundColor $color
}

function Ensure-EnvFile {
    if (-not (Test-Path -LiteralPath $script:EnvPath)) {
        Copy-Item -LiteralPath $script:EnvExamplePath -Destination $script:EnvPath
        Write-Host "Created .env from .env.example" -ForegroundColor Green
    }
}

function Get-DotEnv {
    param([Parameter(Mandatory = $true)][string]$Name)

    if (-not (Test-Path -LiteralPath $script:EnvPath)) { return $null }
    foreach ($line in [System.IO.File]::ReadAllLines($script:EnvPath)) {
        if ($line -match '^\s*#' -or $line -notmatch '=') { continue }
        $parts = $line.Split('=', 2)
        if ($parts[0].Trim() -eq $Name) {
            return $parts[1].Trim().Trim('"').Trim("'")
        }
    }
    return $null
}

function Set-DotEnv {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value
    )

    if ($Value -match "[`r`n]") { throw "Environment values cannot contain newlines." }
    Ensure-EnvFile
    $lines = [System.Collections.Generic.List[string]]::new()
    $found = $false
    foreach ($line in [System.IO.File]::ReadAllLines($script:EnvPath)) {
        if ($line -match ('^\s*' + [regex]::Escape($Name) + '\s*=')) {
            $lines.Add("$Name=$Value")
            $found = $true
        } else {
            $lines.Add($line)
        }
    }
    if (-not $found) { $lines.Add("$Name=$Value") }
    [System.IO.File]::WriteAllLines($script:EnvPath, $lines, [System.Text.UTF8Encoding]::new($false))
}

function Test-DevelopmentUrl {
    param([Parameter(Mandatory = $true)][string]$Url)
    try { $uri = [System.Uri]$Url } catch { return $false }
    if ($uri.Scheme -notin @('http', 'https')) { return $false }
    $hostName = $uri.DnsSafeHost.ToLowerInvariant()
    if ($hostName -in @('localhost', '127.0.0.1', '::1')) { return $true }
    if ($hostName.EndsWith('.localhost') -or $hostName.EndsWith('.test') -or $hostName.EndsWith('.local')) { return $true }
    return ($hostName -eq 'ngrok-free.app' -or $hostName.EndsWith('.ngrok-free.app') -or
        $hostName -eq 'ngrok-free.dev' -or $hostName.EndsWith('.ngrok-free.dev'))
}

function Get-LocalUrl {
    $hostPort = Get-DotEnv 'HOST_PORT'
    if (-not $hostPort) { $hostPort = '8080' }
    return "http://localhost:$hostPort"
}

function Get-PortOwnerDescription {
    param([Parameter(Mandatory = $true)][int]$Port)
    try {
        $connection = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop | Select-Object -First 1
        if (-not $connection) { return $null }
        $process = Get-Process -Id $connection.OwningProcess -ErrorAction Stop
        return "PID $($connection.OwningProcess) ($($process.ProcessName))"
    } catch {
        return $null
    }
}

function Assert-ComposeProject {
    if (-not (Test-Path -LiteralPath $script:ComposeFile -PathType Leaf)) {
        throw "Compose configuration was not found. Expected: $script:ComposeFile"
    }
}

function New-ComposeArgumentList {
    param([string[]]$Arguments = @())
    Assert-ComposeProject
    $composeArguments = @('compose', '--project-directory', $script:ProjectRoot, '-f', $script:ComposeFile)
    if (Test-Path -LiteralPath $script:EnvPath -PathType Leaf) {
        $composeArguments += @('--env-file', $script:EnvPath)
    }
    return @($composeArguments + $Arguments)
}

function ConvertTo-NativeCommandLineArgument {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Argument)

    if ($Argument.Length -eq 0) { return '""' }
    if ($Argument -notmatch '[\s"]') { return $Argument }

    # Windows PowerShell 5.1 lacks ProcessStartInfo.ArgumentList. Build one
    # correctly quoted Windows command-line argument for captured commands.
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            if ($backslashes -gt 0) { [void]$builder.Append(('\' * ($backslashes * 2))) }
            [void]$builder.Append('\"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) {
            [void]$builder.Append(('\' * $backslashes))
            $backslashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($backslashes -gt 0) { [void]$builder.Append(('\' * ($backslashes * 2))) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Split-NativeOutput {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return @() }
    return @($Text.TrimEnd("`r", "`n") -split "`r?`n")
}

function Invoke-NativeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [switch]$CaptureOutput,
        [switch]$ShowStdErr,
        [string]$WorkingDirectory
    )

    if ($CaptureOutput) {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $FilePath
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        if ($WorkingDirectory) { $startInfo.WorkingDirectory = $WorkingDirectory }
        $quotedArguments = @($ArgumentList | ForEach-Object { ConvertTo-NativeCommandLineArgument -Argument ([string]$_) })
        $startInfo.Arguments = $quotedArguments -join ' '

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        try {
            [void]$process.Start()
            $stdoutTask = $process.StandardOutput.ReadToEndAsync()
            $stderrTask = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            $exitCode = $process.ExitCode
            $stdout = $stdoutTask.GetAwaiter().GetResult()
            $stderr = $stderrTask.GetAwaiter().GetResult()
        } catch {
            $exitCode = -1
            $stdout = ''
            $stderr = $_.Exception.Message
        } finally {
            $process.Dispose()
        }

        $stdoutLines = @(Split-NativeOutput -Text $stdout)
        $stderrLines = @(Split-NativeOutput -Text $stderr)
        if ($ShowStdErr) {
            foreach ($line in $stderrLines) {
                if ($line -match '^WARNING:\s*(.*)$') { Write-Warning $matches[1] } else { Write-Warning $line }
            }
        }
        return [pscustomobject]@{
            ExitCode = $exitCode
            StdOut = $stdoutLines
            StdErr = $stderrLines
        }
    }

    # Native stderr is not a PowerShell failure signal. This local preference
    # prevents stderr records from becoming terminating errors in Windows
    # PowerShell 5.1. PowerShell 7's native-error preference is locally disabled
    # as well. The native exit code is saved immediately after the command.
    $previousErrorAction = $ErrorActionPreference
    $hasNativeErrorPreference = Test-Path Variable:PSNativeCommandUseErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($hasNativeErrorPreference) {
            Set-Variable -Name PSNativeCommandUseErrorActionPreference -Value $false -Scope Local
        }
        & $FilePath @ArgumentList | Out-Host
        $exitCode = $LASTEXITCODE
        $launchError = $null
    } catch {
        $exitCode = -1
        $launchError = $_.Exception.Message
    } finally {
        $ErrorActionPreference = $previousErrorAction
        if ($hasNativeErrorPreference) {
            Remove-Variable -Name PSNativeCommandUseErrorActionPreference -Scope Local -Force
        }
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        StdOut = @()
        StdErr = $(if ($launchError) { @($launchError) } else { @() })
    }
}

function Get-NativeFailureText {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)][string]$Description
    )
    $details = @($Result.StdErr)
    if ($details.Count -eq 0) { $details = @($Result.StdOut) }
    if ($details.Count -gt 0) {
        return "$Description failed with exit code $($Result.ExitCode): $($details -join [Environment]::NewLine)"
    }
    return "$Description failed with exit code $($Result.ExitCode)."
}

function Write-NativeResultOutput {
    param([Parameter(Mandatory = $true)]$Result)
    foreach ($line in @($Result.StdOut)) { Write-Host $line }
    foreach ($line in @($Result.StdErr)) {
        if ($line -match '^WARNING:\s*(.*)$') { Write-Warning $matches[1] } else { Write-Host $line -ForegroundColor DarkYellow }
    }
}

function Get-ComposeCommandResult {
    param(
        [Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments,
        [switch]$ShowStdErr
    )
    $composeArguments = New-ComposeArgumentList -Arguments $Arguments
    return Invoke-NativeCommand -FilePath 'docker' -ArgumentList $composeArguments -CaptureOutput -ShowStdErr:$ShowStdErr -WorkingDirectory $script:ProjectRoot
}

function Get-WpCommandResult {
    param(
        [Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments,
        [switch]$ShowStdErr
    )
    $composeArguments = New-ComposeArgumentList -Arguments (@('exec', '-T', 'wpcli', 'wp') + $Arguments)
    return Invoke-NativeCommand -FilePath 'docker' -ArgumentList $composeArguments -CaptureOutput -ShowStdErr:$ShowStdErr -WorkingDirectory $script:ProjectRoot
}

function Assert-Docker {
    $info = Invoke-NativeCommand -FilePath 'docker' -ArgumentList @('info') -CaptureOutput -ShowStdErr
    if ($info.ExitCode -ne 0) {
        throw (Get-NativeFailureText -Result $info -Description 'Docker connectivity check')
    }
    $composeVersion = Invoke-NativeCommand -FilePath 'docker' -ArgumentList @('compose', 'version') -CaptureOutput -ShowStdErr
    if ($composeVersion.ExitCode -ne 0) {
        throw (Get-NativeFailureText -Result $composeVersion -Description 'Docker Compose v2 check')
    }
}

function Invoke-Compose {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $composeArguments = New-ComposeArgumentList -Arguments $Arguments
    $result = Invoke-NativeCommand -FilePath 'docker' -ArgumentList $composeArguments -CaptureOutput -WorkingDirectory $script:ProjectRoot
    Write-NativeResultOutput -Result $result
    if ($result.ExitCode -ne 0) { throw (Get-NativeFailureText -Result $result -Description "docker compose $($Arguments -join ' ')") }
}

function Invoke-ComposeQuiet {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $result = Get-ComposeCommandResult @Arguments
    if ($result.ExitCode -ne 0) {
        Write-NativeResultOutput -Result $result
        throw (Get-NativeFailureText -Result $result -Description "docker compose $($Arguments -join ' ')")
    }
    return $result
}

function Invoke-Wp {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $composeArguments = New-ComposeArgumentList -Arguments (@('exec', '-T', 'wpcli', 'wp') + $Arguments)
    $result = Invoke-NativeCommand -FilePath 'docker' -ArgumentList $composeArguments -CaptureOutput -WorkingDirectory $script:ProjectRoot
    Write-NativeResultOutput -Result $result
    if ($result.ExitCode -ne 0) { throw (Get-NativeFailureText -Result $result -Description "WP-CLI wp $($Arguments -join ' ')") }
}

function Invoke-ComposeStreaming {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $composeArguments = New-ComposeArgumentList -Arguments $Arguments
    return Invoke-NativeCommand -FilePath 'docker' -ArgumentList $composeArguments
}

function Get-ComposeOutput {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $result = Get-ComposeCommandResult @Arguments
    if ($result.ExitCode -ne 0) { throw (Get-NativeFailureText -Result $result -Description "docker compose $($Arguments -join ' ')") }
    return @($result.StdOut)
}

function Get-WpOutput {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $result = Get-WpCommandResult @Arguments
    if ($result.ExitCode -ne 0) { throw (Get-NativeFailureText -Result $result -Description "WP-CLI wp $($Arguments -join ' ')") }
    return @($result.StdOut)
}

function Test-WpInstalled {
    $result = Get-WpCommandResult core is-installed
    return ($result.ExitCode -eq 0)
}

function Test-TcpEndpoint {
    param(
        [Parameter(Mandatory = $true)][string]$HostName,
        [Parameter(Mandatory = $true)][int]$Port,
        [int]$TimeoutMilliseconds = 5000
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connect = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $connect.AsyncWaitHandle.WaitOne($TimeoutMilliseconds)) { return $false }
        $client.EndConnect($connect)
        return $client.Connected
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-HttpProbe {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [hashtable]$Headers = @{},
        [int]$ConnectTimeoutSeconds = 5,
        [int]$RequestTimeoutSeconds = 30,
        [int]$MaxRedirects = 8
    )

    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($RequestTimeoutSeconds)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('wordpress-sandbox-doctor/2.0')
    foreach ($key in $Headers.Keys) {
        [void]$client.DefaultRequestHeaders.TryAddWithoutValidation([string]$key, [string]$Headers[$key])
    }

    $currentUrl = $Url
    $visited = @{}
    $redirects = 0
    try {
        while ($true) {
            $uri = [System.Uri]$currentUrl
            $port = if ($uri.IsDefaultPort) { if ($uri.Scheme -eq 'https') { 443 } else { 80 } } else { $uri.Port }
            if (-not (Test-TcpEndpoint -HostName $uri.DnsSafeHost -Port $port -TimeoutMilliseconds ($ConnectTimeoutSeconds * 1000))) {
                return [pscustomobject]@{ Status = 0; Location = $null; FinalUrl = $currentUrl; Redirects = $redirects; ErrorKind = 'connect_timeout'; Error = "TCP connection to $($uri.DnsSafeHost):$port did not complete within $ConnectTimeoutSeconds second(s)." }
            }
            if ($visited.ContainsKey($currentUrl)) {
                return [pscustomobject]@{ Status = 0; Location = $currentUrl; FinalUrl = $currentUrl; Redirects = $redirects; ErrorKind = 'redirect_loop'; Error = "Redirect loop detected at $currentUrl." }
            }
            $visited[$currentUrl] = $true

            $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $currentUrl)
            $response = $null
            try {
                $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                $status = [int]$response.StatusCode
                $location = if ($response.Headers.Location) { $response.Headers.Location.ToString() } else { $null }
                if ($status -notin @(301, 302, 303, 307, 308) -or -not $location) {
                    $httpErrorKind = if ($status -ge 500) { 'http_5xx' } elseif ($status -ge 400) { 'http_4xx' } else { $null }
                    $httpError = if ($httpErrorKind) { "HTTP $status" } else { $null }
                    return [pscustomobject]@{ Status = $status; Location = $location; FinalUrl = $currentUrl; Redirects = $redirects; ErrorKind = $httpErrorKind; Error = $httpError }
                }
                if ($redirects -ge $MaxRedirects) {
                    return [pscustomobject]@{ Status = $status; Location = $location; FinalUrl = $currentUrl; Redirects = $redirects; ErrorKind = 'too_many_redirects'; Error = "More than $MaxRedirects redirects were returned." }
                }
                $nextUri = New-Object System.Uri($uri, $location)
                $currentUrl = $nextUri.AbsoluteUri
                $redirects++
            } finally {
                if ($response) { $response.Dispose() }
                $request.Dispose()
            }
        }
    } catch [System.Threading.Tasks.TaskCanceledException] {
        return [pscustomobject]@{ Status = 0; Location = $null; FinalUrl = $currentUrl; Redirects = $redirects; ErrorKind = 'request_timeout'; Error = "HTTP response headers were not received within $RequestTimeoutSeconds second(s)." }
    } catch {
        return [pscustomobject]@{ Status = 0; Location = $null; FinalUrl = $currentUrl; Redirects = $redirects; ErrorKind = 'request_error'; Error = $_.Exception.GetBaseException().Message }
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }
}

function Wait-ForHttp {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$Seconds = 180,
        [hashtable]$Headers = @{},
        [int]$RequestTimeoutSeconds = 30,
        [int]$MaxRedirects = 8
    )

    $deadline = (Get-Date).AddSeconds($Seconds)
    $probe = $null
    do {
        $remaining = [Math]::Max(1, [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds))
        $attemptTimeout = [Math]::Min($RequestTimeoutSeconds, $remaining)
        $probe = Get-HttpProbe -Url $Url -Headers $Headers -RequestTimeoutSeconds $attemptTimeout -MaxRedirects $MaxRedirects
        if ($probe.Status -ge 200 -and $probe.Status -lt 400) { return $probe }
        if ($probe.ErrorKind -in @('redirect_loop', 'too_many_redirects', 'http_4xx')) { break }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)

    $detail = if ($probe.Error) { $probe.Error } else { "HTTP $($probe.Status)" }
    throw "HTTP verification failed for $Url. Last result: $detail"
}

function Wait-ForComposeServiceHealthy {
    param(
        [Parameter(Mandatory = $true)][string]$Service,
        [int]$Seconds = 180
    )
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $container = Get-ComposeCommandResult ps -q $Service
        if ($container.ExitCode -eq 0 -and @($container.StdOut).Count -gt 0) {
            $inspect = Invoke-NativeCommand -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}', $container.StdOut[0]) -CaptureOutput
            if ($inspect.ExitCode -eq 0 -and @($inspect.StdOut)[0] -in @('healthy', 'running')) { return }
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    throw "Timed out waiting for the $Service container to become healthy."
}

function Wait-ForDatabase {
    param([int]$Seconds = 180)
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $result = Get-ComposeCommandResult exec -T db healthcheck.sh --connect --innodb_initialized
        if ($result.ExitCode -eq 0) { return }
        Start-Sleep -Seconds 3
    } while ((Get-Date) -lt $deadline)
    throw 'Timed out waiting for MariaDB to become healthy.'
}

function Set-WordPressContentUrl {
    param(
        [Parameter(Mandatory = $true)][string]$OldUrl,
        [Parameter(Mandatory = $true)][string]$NewUrl
    )

    if (-not $OldUrl -or $OldUrl -eq $NewUrl -or -not (Test-WpInstalled)) { return }
    Write-Host "Updating stored content URLs: $OldUrl -> $NewUrl" -ForegroundColor Cyan
    Invoke-Wp search-replace $OldUrl $NewUrl --all-tables-with-prefix --skip-columns=guid --precise --recurse-objects --report-changed-only
    Invoke-Wp rewrite flush --hard
    Invoke-Wp cache flush
}
