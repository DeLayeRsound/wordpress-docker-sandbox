[CmdletBinding()]
param()

. (Join-Path $PSScriptRoot '_common.ps1')

try {
    Ensure-EnvFile
    $publicUrl = Get-DotEnv 'WP_PUBLIC_URL'
    if (-not $publicUrl -or -not (Test-DevelopmentUrl -Url $publicUrl)) {
        throw "Refusing to modify users because WP_PUBLIC_URL is not an approved local/development address: $publicUrl"
    }

    $userName = Get-DotEnv 'WP_LOCAL_ADMIN_USER'
    $password = Get-DotEnv 'WP_LOCAL_ADMIN_PASSWORD'
    $email = Get-DotEnv 'WP_LOCAL_ADMIN_EMAIL'
    if (-not $userName -or -not $password -or -not $email) {
        throw 'WP_LOCAL_ADMIN_USER, WP_LOCAL_ADMIN_PASSWORD, and WP_LOCAL_ADMIN_EMAIL must be set in .env.'
    }

    Assert-Docker
    if (-not (Test-WpInstalled)) { throw 'WordPress is not installed or WP-CLI cannot reach it.' }
    $environmentType = @(Get-ComposeOutput exec -T wordpress php -r 'define("WP_USE_THEMES",false); require "/var/www/html/wp-load.php"; echo WP_ENVIRONMENT_TYPE;') -join ''
    if ($environmentType -ne 'local') { throw "Refusing to modify users because WP_ENVIRONMENT_TYPE is '$environmentType', not 'local'." }

    $existingUser = Get-WpCommandResult user get $userName --field=ID
    if ($existingUser.ExitCode -eq 0) {
        Invoke-Wp user update $userName --user_pass=$password --user_email=$email
        $action = 'updated'
    } else {
        Invoke-Wp user create $userName $email --user_pass=$password --role=administrator
        $action = 'created'
    }
    Invoke-Wp user set-role $userName administrator
    Write-Status OK "Local administrator '$userName' was $action and has the Administrator role."
} catch {
    Write-Error "Local administrator repair failed: $($_.Exception.Message)"
    exit 1
}
