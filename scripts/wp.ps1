[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$WpArguments
)
. (Join-Path $PSScriptRoot '_common.ps1')
Assert-Docker
if (-not $WpArguments -or $WpArguments.Count -eq 0) { $WpArguments = @('--info') }
$result = Get-WpCommandResult -Arguments $WpArguments
Write-NativeResultOutput -Result $result
exit $result.ExitCode
