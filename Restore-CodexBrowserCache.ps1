param(
    [string]$CodexHome = (Join-Path $env:USERPROFILE '.codex')
)

if ($MyInvocation.InvocationName -eq '.') { return }

$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path $PSScriptRoot 'CodexBrowserCache.psm1')
$execution = CodexBrowserCache\Invoke-CodexBrowserCacheRestore -CodexHome $CodexHome
$execution.Json
exit $execution.ExitCode
