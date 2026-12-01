param(
    [Parameter(Mandatory)][ValidatePattern('\A[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?\z')][string]$Version,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{40}\z')][string]$SourceRevision,
    [Parameter(Mandatory)][string]$Destination
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Invoke-InstalledCodexBrowserCache.ps1')

$destinationPath = Get-InstallDirectory $Destination
$git = Get-Command git.exe -CommandType Application | Select-Object -First 1 -ExpandProperty Source
$head = & $git -C $PSScriptRoot rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $head -cne $SourceRevision) {
    throw 'Build from a checkout of the supplied source commit.'
}
$dirty = @(& $git -C $PSScriptRoot status --porcelain)
if ($LASTEXITCODE -ne 0 -or $dirty.Count) { throw 'The source checkout must be clean.' }
$tree = & $git -C $PSScriptRoot rev-parse 'HEAD^{tree}'
if ($LASTEXITCODE -ne 0 -or $tree -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Cannot bind the source tree.' }

$name = 'codex-browser-cache-repair-' + $Version
$work = Join-Path $destinationPath ($name + '.work')
$archivePath = Join-Path $destinationPath ($name + '.zip')
$checksumPath = $archivePath + '.sha256'
$receiptPath = Join-Path $destinationPath ($name + '.receipt.json')
foreach ($path in $work, $archivePath, $checksumPath, $receiptPath) {
    if (Get-InstallItem $path) { throw 'The candidate destination already exists.' }
}
$null = [IO.Directory]::CreateDirectory($work)
$exportZip = Join-Path $work 'source.zip'
$export = Join-Path $work 'source'
& $git -c core.autocrlf=false -c core.eol=lf -C $PSScriptRoot archive --format=zip "--output=$exportZip" $SourceRevision
if ($LASTEXITCODE -ne 0) { throw 'Cannot export the source commit.' }

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::ExtractToDirectory($exportZip, $export)
$runtimeInputs = @(
    'Install-CodexBrowserCache.ps1', 'CodexBrowserInstall.psm1',
    'Start-CodexBrowserDeployment.js', 'Invoke-InstalledCodexBrowserCache.ps1',
    'Restore-CodexBrowserCache.ps1', 'CodexBrowserCache.psm1'
)
foreach ($runtimeInput in $runtimeInputs) {
    $expectedBlob = & $git -C $PSScriptRoot rev-parse ("{0}:{1}" -f $SourceRevision, $runtimeInput)
    if ($LASTEXITCODE -ne 0) { throw 'Cannot identify a runtime input in the source commit.' }
    $exportedBlob = & $git -C $PSScriptRoot hash-object --no-filters (Join-Path $export $runtimeInput)
    if ($LASTEXITCODE -ne 0 -or $exportedBlob -cne $expectedBlob) {
        throw "The exported runtime input differs from the committed bytes: $runtimeInput"
    }
}
$bundleInput = Join-Path $export 'New-CodexBrowserCacheBundle.ps1'
$bundlePath = Join-Path $export 'bundle'
$bundle = & $bundleInput -Version $Version -SourceRevision $SourceRevision -Destination $bundlePath | ConvertFrom-Json
$manifest = Join-Path $bundlePath 'bundle.json'
if ((Get-InstallFileHash $manifest) -cne $bundle.ManifestSha256) { throw 'Cannot bind the runtime bundle.' }

$relativePaths = [string[]] @(Get-ChildItem -LiteralPath $export -File -Force -Recurse | ForEach-Object {
    $_.FullName.Substring($export.Length + 1).Replace('\','/')
})
[Array]::Sort($relativePaths, [StringComparer]::Ordinal)
$inventory = @(foreach ($relativePath in $relativePaths) {
    $file = Join-Path $export $relativePath
    [ordered]@{Path=$relativePath; Bytes=(Get-Item -LiteralPath $file).Length; Sha256=(Get-InstallFileHash $file)}
})
$utf8 = [Text.UTF8Encoding]::new($false)
$metadataPath = Join-Path $export 'release.json'
if (Get-InstallItem $metadataPath) { throw 'The source export uses a reserved candidate path.' }
$metadata = [ordered]@{
    Version=$Version; SourceRevision=$SourceRevision; SourceTree=$tree
    BundleManifestSha256=$bundle.ManifestSha256; Files=$inventory
}
[IO.File]::WriteAllText($metadataPath, ($metadata | ConvertTo-Json -Depth 6), $utf8)

$entries = [string[]] ($relativePaths + 'release.json')
[Array]::Sort($entries, [StringComparer]::Ordinal)
$zipTime = [DateTimeOffset]::new(2000,1,1,0,0,0,[TimeSpan]::Zero)
$zip = [IO.Compression.ZipFile]::Open($archivePath, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($relativePath in $entries) {
        $entry = $zip.CreateEntry($relativePath, [IO.Compression.CompressionLevel]::Optimal)
        $entry.LastWriteTime = $zipTime
        $inputStream = [IO.File]::OpenRead((Join-Path $export $relativePath))
        try {
            $output = $entry.Open()
            try { $inputStream.CopyTo($output) } finally { $output.Dispose() }
        } finally { $inputStream.Dispose() }
    }
} finally { $zip.Dispose() }

$sha256 = Get-InstallFileHash $archivePath
[IO.File]::WriteAllText($checksumPath, "$sha256 *$name.zip" + [Environment]::NewLine, $utf8)
$receipt = [ordered]@{
    Archive=$archivePath; Sha256=$sha256; Bytes=(Get-Item -LiteralPath $archivePath).Length
    SourceRevision=$SourceRevision; SourceTree=$tree; SourceExportSha256=(Get-InstallFileHash $exportZip)
    BundleManifestSha256=$bundle.ManifestSha256; FileCount=$entries.Count; ReleaseManifestSha256=(Get-InstallFileHash $metadataPath)
}
$json = $receipt | ConvertTo-Json -Depth 5
[IO.File]::WriteAllText($receiptPath, $json, $utf8)
$json
