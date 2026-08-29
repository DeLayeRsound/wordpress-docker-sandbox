[CmdletBinding()]
param()
. (Join-Path $PSScriptRoot '_common.ps1')
Ensure-EnvFile
Assert-Docker
Invoke-Compose up --detach db wordpress wpcli
Write-Status OK 'Core services are running.'
Write-Status INFO "URL: $(Get-DotEnv 'WP_PUBLIC_URL')"
