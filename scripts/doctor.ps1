[CmdletBinding()]
param([switch]$VerifyUpdraftChecksums)
. (Join-Path $PSScriptRoot '_common.ps1')

function Show-Check([string]$Name, [string]$Value, [bool]$Ok = $true) {
    $prefix = if ($Ok) { '[OK]' } else { '[WARN]' }
    $color = if ($Ok) { 'Green' } else { 'Yellow' }
    Write-Host ('{0,-7} {1,-22} {2}' -f $prefix, ($Name + ':'), $Value) -ForegroundColor $color
}

function Get-WpContentMount([string]$Service) {
    $container = Get-ComposeCommandResult ps -q $Service
    if ($container.ExitCode -ne 0 -or $container.StdOut.Count -eq 0) { return $null }
    $containerId = $container.StdOut[0]
    $format = '{{range .Mounts}}{{if eq .Destination "/var/www/html/wp-content"}}{{.Type}}|{{.Source}}|{{.Destination}}{{end}}{{end}}'
    $inspect = Invoke-NativeCommand -FilePath 'docker' -ArgumentList @('inspect', '--format', $format, $containerId) -CaptureOutput -WorkingDirectory $script:ProjectRoot
    if ($inspect.ExitCode -ne 0 -or $inspect.StdOut.Count -eq 0) { return $null }
    $parts = (($inspect.StdOut -join '') -split '\|', 3)
    if ($parts.Count -ne 3) { return $null }
    return [pscustomobject]@{ Type = $parts[0]; Source = $parts[1]; Destination = $parts[2] }
}

Ensure-EnvFile
Write-Host 'WordPress Sandbox Doctor' -ForegroundColor Cyan
Write-Host '========================'

try { Assert-Docker; Show-Check 'Docker' 'reachable' } catch { Show-Check 'Docker' $_.Exception.Message $false; exit 1 }
Show-Check 'Compose project' ([System.IO.Path]::GetFileName($script:ProjectRoot))
Show-Check 'Project root' $script:ProjectRoot
$wpContentHostPath = Join-Path $script:ProjectRoot 'wp-content'
Show-Check 'wp-content host path' $wpContentHostPath (Test-Path -LiteralPath $wpContentHostPath -PathType Container)

$engine = Invoke-NativeCommand -FilePath 'docker' -ArgumentList @('info', '--format', '{{.NCPU}}|{{.MemTotal}}') -CaptureOutput
if ($engine.ExitCode -eq 0 -and $engine.StdOut.Count -gt 0) {
    $engineValues = (($engine.StdOut -join '') -split '\|')
    Show-Check 'Docker CPUs' $engineValues[0]
    Show-Check 'Docker memory' ('{0:N2} GiB' -f ([double]$engineValues[1] / 1GB))
}

Write-Host ''
Write-Host 'Containers:' -ForegroundColor Cyan
$containerStatus = Get-ComposeCommandResult -Arguments @('ps') -ShowStdErr
if ($containerStatus.ExitCode -eq 0) {
    $containerStatus.StdOut | ForEach-Object { Write-Host $_ }
} else {
    Show-Check 'Container status' (Get-NativeFailureText -Result $containerStatus -Description 'docker compose ps') $false
}
$runningServices = Get-ComposeCommandResult ps --status running --services
$wordpressContainerRunning = ($runningServices.ExitCode -eq 0) -and (@($runningServices.StdOut) -contains 'wordpress')
Show-Check 'WordPress container' $(if ($wordpressContainerRunning) { 'running' } else { 'not running' }) $wordpressContainerRunning

$wordpressMount = if ($wordpressContainerRunning) { Get-WpContentMount -Service 'wordpress' } else { $null }
$wpcliMount = if ($wordpressContainerRunning) { Get-WpContentMount -Service 'wpcli' } else { $null }
$mountActive = $wordpressMount -and $wordpressMount.Type -eq 'bind' -and $wordpressMount.Destination -eq '/var/www/html/wp-content'
$sameMount = $mountActive -and $wpcliMount -and $wpcliMount.Type -eq 'bind' -and $wpcliMount.Destination -eq '/var/www/html/wp-content' -and $wpcliMount.Source -eq $wordpressMount.Source
Show-Check 'wp-content mount' $(if ($mountActive) { 'host bind mount active' } else { 'missing or not a bind mount' }) ([bool]$mountActive)
Show-Check 'WP-CLI same mount' $(if ($sameMount) { 'yes' } else { 'no/unavailable' }) ([bool]$sameMount)
$storage = if ($mountActive -and $wordpressMount.Source -match '(?i)(/run/desktop/mnt/host/[a-z]/|/host_mnt/[a-z]/|^[a-z]:\\)') { 'Windows bind mount' } elseif ($mountActive) { 'bind mount (Linux/WSL path)' } else { 'unknown' }
Show-Check 'wp-content storage' $storage ([bool]$mountActive)

if ($wordpressContainerRunning) {
    $containerIdResult = Get-ComposeCommandResult ps -q wordpress
    if ($containerIdResult.ExitCode -eq 0 -and $containerIdResult.StdOut.Count -gt 0) {
        $limits = Invoke-NativeCommand -FilePath 'docker' -ArgumentList @('inspect', '--format', '{{.HostConfig.Memory}}|{{.HostConfig.NanoCpus}}|{{.HostConfig.CpuQuota}}', $containerIdResult.StdOut[0]) -CaptureOutput
        if ($limits.ExitCode -eq 0) {
            $limitValues = (($limits.StdOut -join '') -split '\|')
            Show-Check 'WordPress memory cap' $(if ($limitValues[0] -eq '0') { 'none' } else { "$($limitValues[0]) bytes" })
            Show-Check 'WordPress CPU cap' $(if ($limitValues[1] -eq '0' -and $limitValues[2] -eq '0') { 'none' } else { 'configured' })
        }
    }
}

$wpContentWritable = $false
if ($wordpressContainerRunning -and $mountActive) {
    $writeTestName = '.doctor-write-test-' + [guid]::NewGuid().ToString('N')
    $hostWriteTest = Join-Path $wpContentHostPath $writeTestName
    try {
        $writeTest = Get-ComposeCommandResult exec -T -u 33:33 wordpress php -r '$p="/var/www/html/wp-content/".$argv[1]; exit(file_put_contents($p,$argv[2])===false ? 1 : 0);' $writeTestName $writeTestName
        $wpContentWritable = $writeTest.ExitCode -eq 0 -and (Test-Path -LiteralPath $hostWriteTest -PathType Leaf) -and ((Get-Content -LiteralPath $hostWriteTest -Raw) -eq $writeTestName)
    } finally {
        if (Test-Path -LiteralPath $hostWriteTest -PathType Leaf) { Remove-Item -LiteralPath $hostWriteTest -Force }
    }
}
Show-Check 'wp-content writable' $(if ($wpContentWritable) { 'yes (container write visible on host)' } else { 'no/unavailable' }) $wpContentWritable
foreach ($directory in @('themes', 'plugins', 'uploads')) {
    $available = Test-Path -LiteralPath (Join-Path $wpContentHostPath $directory) -PathType Container
    Show-Check "$directory directory" $(if ($available) { 'available' } else { 'missing' }) $available
}

$publicUrl = Get-DotEnv 'WP_PUBLIC_URL'
Show-Check 'WP_PUBLIC_URL' $publicUrl
if ($wordpressContainerRunning) {
    $probe = Get-HttpProbe -Url $publicUrl
    $httpText = if ($probe.Status) { "HTTP $($probe.Status)" } else { $probe.Error }
    if ($probe.Location) { $httpText += " -> $($probe.Location)" }
    Show-Check 'WordPress HTTP' $httpText ($probe.Status -ge 200 -and $probe.Status -lt 500)
} else {
    Show-Check 'WordPress HTTP' 'container not running; probe skipped' $false
}

$databaseHealth = Get-ComposeCommandResult exec -T db healthcheck.sh --connect --innodb_initialized
Show-Check 'Database health' $(if ($databaseHealth.ExitCode -eq 0) { 'healthy' } else { 'unhealthy/unavailable' }) ($databaseHealth.ExitCode -eq 0)

$packetResult = Get-ComposeCommandResult exec -T db sh -lc 'mariadb -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" "$MARIADB_DATABASE" -Nse "SELECT @@max_allowed_packet"'
if ($packetResult.ExitCode -eq 0) {
    Show-Check 'DB max packet' "$($packetResult.StdOut -join '') bytes"
} else {
    Show-Check 'DB max packet' 'unavailable' $false
}

$phpResult = Get-ComposeCommandResult exec -T wordpress php -r 'echo PHP_VERSION,"|",ini_get("upload_max_filesize"),"|",ini_get("post_max_size"),"|",ini_get("memory_limit"),"|",ini_get("display_errors"),"|",(extension_loaded("xdebug")?"loaded":"not loaded"),"|",ini_get("opcache.enable"),"|",ini_get("opcache.memory_consumption"),"|",ini_get("opcache.max_accelerated_files"),"|",ini_get("opcache.validate_timestamps"),"|",ini_get("default_socket_timeout");'
if ($phpResult.ExitCode -eq 0) {
    $php = (($phpResult.StdOut -join "`n") -split '\|')
    Show-Check 'PHP version' $php[0]
    Show-Check 'upload_max_filesize' $php[1]
    Show-Check 'post_max_size' $php[2]
    Show-Check 'memory_limit' $php[3]
    Show-Check 'display_errors' $(if ($php[4]) { $php[4] } else { 'Off' }) ($php[4] -eq '')
    Show-Check 'Xdebug' $php[5] ($php[5] -eq 'not loaded')
    Show-Check 'OPcache' $(if ($php[6] -eq '1') { "enabled; $($php[7])M; $($php[8]) files; timestamps=$($php[9])" } else { 'disabled' }) ($php[6] -eq '1' -and $php[9] -eq '1')
    Show-Check 'socket timeout' "$($php[10]) seconds" ($php[10] -eq '60')
} else {
    Show-Check 'PHP diagnostics' 'unavailable' $false
}

$updraftResult = Get-ComposeCommandResult exec -T -u 33:33 wordpress php -r 'echo is_writable("/var/www/html/wp-content/updraft") ? "writable" : "not writable";'
Show-Check 'Updraft directory' $(if ($updraftResult.ExitCode -eq 0) { $updraftResult.StdOut -join '' } else { 'unavailable' }) (($updraftResult.ExitCode -eq 0) -and (($updraftResult.StdOut -join '') -eq 'writable'))

$debugLogPath = Join-Path $wpContentHostPath 'debug.log'
$debugLogSize = if (Test-Path -LiteralPath $debugLogPath -PathType Leaf) { (Get-Item -LiteralPath $debugLogPath).Length } else { 0 }
Show-Check 'debug.log size' "$debugLogSize bytes"
foreach ($dropIn in @('object-cache.php', 'advanced-cache.php', 'db.php', 'sunrise.php')) {
    $present = Test-Path -LiteralPath (Join-Path $wpContentHostPath $dropIn) -PathType Leaf
    Show-Check $dropIn $(if ($present) { 'detected; verify its local backend' } else { 'absent' }) (-not $present)
}

if (Test-WpInstalled) {
    $wpVersion = Get-WpCommandResult core version
    Show-Check 'WordPress version' $(if ($wpVersion.ExitCode -eq 0) { $wpVersion.StdOut -join "`n" } else { 'unavailable' }) ($wpVersion.ExitCode -eq 0)
    $runtimeResult = Get-ComposeCommandResult exec -T wordpress php -r 'define("WP_USE_THEMES",false); require "/var/www/html/wp-load.php"; echo WP_HOME,"|",WP_SITEURL,"|",(WP_DEBUG?"true":"false"),"|",(WP_DEBUG_LOG?"true":"false"),"|",(WP_DEBUG_DISPLAY?"true":"false"),"|",WP_ENVIRONMENT_TYPE;'
    if ($runtimeResult.ExitCode -eq 0) {
        $runtime = (($runtimeResult.StdOut -join "`n") -split '\|')
        Show-Check 'Runtime WP_HOME' $runtime[0]
        Show-Check 'Runtime WP_SITEURL' $runtime[1]
        Show-Check 'WP_DEBUG' $runtime[2] ($runtime[2] -eq 'true')
        Show-Check 'WP_DEBUG_LOG' $runtime[3] ($runtime[3] -eq 'true')
        Show-Check 'WP_DEBUG_DISPLAY' $runtime[4] ($runtime[4] -eq 'false')
        Show-Check 'Environment type' $runtime[5] ($runtime[5] -eq 'local')
    } else {
        Show-Check 'Runtime config' 'could not bootstrap WordPress' $false
    }
    $dbHome = Get-WpCommandResult option get home
    $dbSiteUrl = Get-WpCommandResult option get siteurl
    $theme = Get-WpCommandResult theme list --status=active --field=name
    $plugins = Get-WpCommandResult plugin list --status=active --field=name
    Show-Check 'Database home' $(if ($dbHome.ExitCode -eq 0) { $dbHome.StdOut -join "`n" } else { 'unavailable' }) ($dbHome.ExitCode -eq 0)
    Show-Check 'Database siteurl' $(if ($dbSiteUrl.ExitCode -eq 0) { $dbSiteUrl.StdOut -join "`n" } else { 'unavailable' }) ($dbSiteUrl.ExitCode -eq 0)
    Show-Check 'Active theme' $(if ($theme.ExitCode -eq 0) { $theme.StdOut -join ', ' } else { 'unavailable' }) ($theme.ExitCode -eq 0)
    Show-Check 'Active plugins' $(if ($plugins.ExitCode -ne 0) { 'unavailable' } elseif ($plugins.StdOut.Count -gt 0) { $plugins.StdOut -join ', ' } else { '(none)' }) ($plugins.ExitCode -eq 0)

    $cron = Get-WpCommandResult config get DISABLE_WP_CRON --type=constant
    $cronText = if ($cron.ExitCode -eq 0 -and (($cron.StdOut -join '').Trim() -eq 'true')) { 'request-triggered cron disabled' } else { 'request-triggered cron enabled' }
    Show-Check 'WP-Cron' $cronText

    $updraft = Get-WpCommandResult plugin get updraftplus --field=version --skip-plugins --skip-themes
    if ($updraft.ExitCode -eq 0) {
        if ($VerifyUpdraftChecksums) {
            $checksums = Get-WpCommandResult plugin verify-checksums updraftplus --skip-plugins --skip-themes
            if ($checksums.ExitCode -eq 0) {
                Show-Check 'UpdraftPlus' "public WordPress.org build $($updraft.StdOut -join ''); checksums verified"
            } else {
                $checksumText = (@($checksums.StdOut + $checksums.StdErr) -join ' ')
                $networkFailure = $checksumText -match '(?i)(curl error|timed out|resolve|connect|HTTP request failed|could not retrieve|couldn.t fetch|network)'
                Show-Check 'UpdraftPlus' $(if ($networkFailure) { 'installed; checksum service unavailable' } else { 'checksum mismatch or verification error' }) $false
            }
        } else {
            Show-Check 'UpdraftPlus' "installed version $($updraft.StdOut -join ''); checksum check not requested"
        }
    } else {
        Show-Check 'UpdraftPlus' 'not installed' $false
    }
} else {
    Show-Check 'WordPress install' 'not completed' $false
}

Write-Host ''
Write-Host 'Disk space:' -ForegroundColor Cyan
$wordpressDisk = Get-ComposeCommandResult exec -T wordpress df -h /var/www/html
$databaseDisk = Get-ComposeCommandResult exec -T db df -h /var/lib/mysql
if ($wordpressDisk.ExitCode -eq 0) { $wordpressDisk.StdOut | ForEach-Object { Write-Host $_ } } else { Show-Check 'WordPress disk' 'unavailable' $false }
if ($databaseDisk.ExitCode -eq 0) { $databaseDisk.StdOut | ForEach-Object { Write-Host $_ } } else { Show-Check 'Database disk' 'unavailable' $false }

$fatalResult = Get-ComposeCommandResult exec -T wordpress php -r '$f="/var/www/html/wp-content/debug.log"; if(!is_file($f)){echo "No debug.log yet"; exit;} $l=file($f); $l=array_slice($l,-250); $m=preg_grep("/(PHP Fatal error|Uncaught Error|TypeError|WordPress database error)/i",$l); echo $m ? implode("",array_slice($m,-10)) : "No recent fatal/database errors";'
$fatalCheck = if ($fatalResult.ExitCode -eq 0) { $fatalResult.StdOut } else { @('Debug log scan unavailable') }
Write-Host ''
Write-Host 'Recent critical log scan:' -ForegroundColor Cyan
$fatalCheck | ForEach-Object { Write-Host $_ -ForegroundColor $(if ($_ -match 'No recent|No debug') { 'Green' } else { 'Yellow' }) }
