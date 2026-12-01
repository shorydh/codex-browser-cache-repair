param(
    [Parameter(Mandatory)][ValidateSet('Install','Upgrade','Uninstall','Recover')][string]$Action,
    [string]$CodexHome = (Join-Path $env:USERPROFILE '.codex'),
    [string]$BundlePath,
    [string]$ManifestSha256
)

if ($MyInvocation.InvocationName -eq '.') { return }
$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path $PSScriptRoot 'CodexBrowserInstall.psm1')
$result = CodexBrowserInstall\Invoke-CodexBrowserCacheLifecycle -Action $Action -CodexHome $CodexHome -BundlePath $BundlePath -ManifestSha256 $ManifestSha256
$result | ConvertTo-Json -Depth 5
exit $result.ExitCode
