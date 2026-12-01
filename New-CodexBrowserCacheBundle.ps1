param(
    [Parameter(Mandatory)][ValidatePattern('\A[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?\z')][string]$Version,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{40}\z')][string]$SourceRevision,
    [Parameter(Mandatory)][string]$Destination
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Invoke-InstalledCodexBrowserCache.ps1')
$destinationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
$parent = Get-InstallDirectory ([IO.Path]::GetDirectoryName($destinationPath))
if (Get-InstallItem $destinationPath) { throw 'The bundle destination must not exist.' }
$folder = Join-Path $parent ([IO.Path]::GetFileName($destinationPath))
$names = 'Start-CodexBrowserDeployment.js','Invoke-InstalledCodexBrowserCache.ps1','Restore-CodexBrowserCache.ps1','CodexBrowserCache.psm1'
$files = @(foreach ($name in $names) {
    [ordered]@{Name=$name;Sha256=(Get-InstallFileHash (Join-Path $PSScriptRoot $name))}
})
[void](New-Item -ItemType Directory -Path $folder)
foreach ($file in $files) {
    [IO.File]::Copy((Join-Path $PSScriptRoot $file.Name),(Join-Path $folder $file.Name),$false)
}
$null = Assert-InstalledFiles $folder $files
$manifest = Join-Path $folder 'bundle.json'
$data = [ordered]@{Protocol='CodexBrowserCache.Bundle.v1';Version=$Version;Revision=$SourceRevision;Files=$files}
[IO.File]::WriteAllText($manifest,($data | ConvertTo-Json -Depth 4),[Text.UTF8Encoding]::new($false))
[ordered]@{Bundle=$folder; Version=$Version; SourceRevision=$SourceRevision; ManifestSha256=(Get-InstallFileHash $manifest)} | ConvertTo-Json
