[CmdletBinding()]
param([switch]$OpenBrowser)

. (Join-Path $PSScriptRoot '_common.ps1')

try {
    Ensure-EnvFile
    Assert-Docker

    $hostPort = [int](Get-DotEnv 'HOST_PORT')
    if (-not $hostPort) { $hostPort = 8080 }
    $previousUrl = Get-DotEnv 'WP_PUBLIC_URL'
    $publicUrl = Get-LocalUrl
    Set-DotEnv -Name 'WP_PUBLIC_URL' -Value $publicUrl
    $publicUri = [System.Uri]$publicUrl
    if ($publicUri.DnsSafeHost -in @('localhost', '127.0.0.1') -and $publicUri.Port -ne $hostPort) {
        throw "HOST_PORT is $hostPort but WP_PUBLIC_URL uses port $($publicUri.Port). Update both values together in .env."
    }

    $listener = $null
    try {
        $listener = [System.Net.Sockets.TcpClient]::new()
        $connect = $listener.BeginConnect('127.0.0.1', $hostPort, $null, $null)
        $portInUse = $connect.AsyncWaitHandle.WaitOne(500) -and $listener.Connected
    } finally {
        if ($listener) { $listener.Dispose() }
    }
    if ($portInUse) {
        $projectPort = Get-ComposeCommandResult port wordpress 80
        $projectOwnsPort = ($projectPort.ExitCode -eq 0) -and (@($projectPort.StdOut) -match (':'+[regex]::Escape([string]$hostPort)+'$'))
        if (-not $projectOwnsPort) {
            $owner = Get-PortOwnerDescription -Port $hostPort
            $ownerText = if ($owner) { " by $owner" } else { '' }
            throw "Port $hostPort is already in use$ownerText. Stop or reconfigure that process, or change HOST_PORT and WP_PUBLIC_URL together in .env. This script will not stop it automatically."
        }
    }

    $wpContentPath = Join-Path $script:ProjectRoot 'wp-content'
    New-Item -ItemType Directory -Force -Path $wpContentPath | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $script:ProjectRoot 'backups\updraft') | Out-Null
    Invoke-Compose config --quiet

    Write-Status INFO 'Starting MariaDB...'
    Invoke-Compose up --detach db
    Wait-ForDatabase

    Write-Status INFO 'Starting WordPress and WP-CLI...'
    Invoke-Compose up --detach wordpress wpcli
    $probe = Wait-ForHttp -Url $publicUrl -RequestTimeoutSeconds 120

    Invoke-Compose exec -T wordpress sh -lc 'install -d -o www-data -g www-data -m 0775 /var/www/html/wp-content/plugins /var/www/html/wp-content/themes /var/www/html/wp-content/uploads /var/www/html/wp-content/languages /var/www/html/wp-content/updraft'
    Invoke-Compose exec -T -u 33:33 wordpress php -r '$dirs=["plugins","themes","uploads","languages","updraft"]; foreach($dirs as $d){$p="/var/www/html/wp-content/$d/.write-test"; if(file_put_contents($p,"ok")===false){fwrite(STDERR,"not writable: $d\n");exit(1);} unlink($p);}'

    Invoke-Wp db check

    if ($previousUrl -and $previousUrl.TrimEnd('/') -ne $publicUrl) {
        Set-WordPressContentUrl -OldUrl $previousUrl.TrimEnd('/') -NewUrl $publicUrl
    }

    $autoInstall = (Get-DotEnv 'WP_AUTO_INSTALL') -eq 'true'
    if ($autoInstall -and -not (Test-WpInstalled)) {
        $adminPassword = Get-DotEnv 'WP_ADMIN_PASSWORD'
        if (-not $adminPassword) {
            throw 'WP_AUTO_INSTALL=true requires WP_ADMIN_PASSWORD in .env.'
        }
        $siteTitle = Get-DotEnv 'WP_SITE_TITLE'
        $adminUser = Get-DotEnv 'WP_ADMIN_USER'
        $adminEmail = Get-DotEnv 'WP_ADMIN_EMAIL'
        Write-Status INFO 'Installing WordPress...'
        Invoke-Wp core install --url=$publicUrl --title=$siteTitle --admin_user=$adminUser --admin_password=$adminPassword --admin_email=$adminEmail --skip-email
    }

    if ((Test-WpInstalled) -and (Get-DotEnv 'WP_INSTALL_UPDRAFTPLUS') -eq 'true') {
        $updraftInstalled = Get-WpCommandResult plugin is-installed updraftplus
        if ($updraftInstalled.ExitCode -ne 0) {
            Write-Status INFO 'Installing the public UpdraftPlus plugin from WordPress.org...'
            Invoke-Wp plugin install updraftplus --activate
        } else {
            $updraftActive = Get-WpCommandResult plugin is-active updraftplus
            if ($updraftActive.ExitCode -ne 0) {
                Write-Status INFO 'Activating the existing UpdraftPlus plugin...'
                Invoke-Wp plugin activate updraftplus
            }
        }
    }

    $limits = @(Get-ComposeOutput exec -T wordpress php -r '$c=parse_ini_file("/usr/local/etc/php/conf.d/zz-wordpress-local.ini"); foreach(["upload_max_filesize","post_max_size","memory_limit","max_input_vars","max_file_uploads","display_errors","default_socket_timeout"] as $k){echo $k."=".ini_get($k).PHP_EOL;} echo "max_execution_time(web config)=".$c["max_execution_time"].PHP_EOL; echo "max_input_time(web config)=".$c["max_input_time"].PHP_EOL;')
    $limitText = $limits -join "`n"
    foreach ($expected in @('upload_max_filesize=2G', 'post_max_size=2G', 'memory_limit=1024M', 'max_input_vars=10000', 'max_file_uploads=100', 'default_socket_timeout=60', 'max_execution_time(web config)=900', 'max_input_time(web config)=900')) {
        if ($limitText -notmatch [regex]::Escape($expected)) { throw "PHP limit verification failed: expected $expected" }
    }

    Write-Host ''
    Write-Status OK 'WordPress sandbox is ready.'
    Write-Status INFO "URL: $publicUrl (HTTP $($probe.Status))"
    Write-Host 'Verified PHP settings:'
    $limits | ForEach-Object { Write-Host "  $_" }
    if (Test-WpInstalled) {
        Write-Status OK 'WordPress is installed.'
    } else {
        Write-Status WARN "WordPress is not installed. Open $publicUrl to complete the installer."
        Write-Host 'Then install/activate UpdraftPlus, or rerun setup after enabling automatic installation.'
    }
    Write-Host "Backup drop folder: $(Join-Path $script:ProjectRoot 'backups\updraft')"
    Write-Host "Editable wp-content: $wpContentPath"
    Write-Host "Diagnostics: $(Join-Path $PSScriptRoot 'doctor.ps1')"
    if ($OpenBrowser -and $env:SANDBOX_NO_BROWSER -ne '1') { Start-Process $publicUrl }
} catch {
    Write-Error $_
    exit 1
}
