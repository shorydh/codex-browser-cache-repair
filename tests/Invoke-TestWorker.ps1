param(
    [Parameter(Mandatory)][string]$CaseDirectory,
    [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9-]+\z')][string]$Label,
    [ValidateSet('Restore','Entry','InstalledEntry','InstallUpgrade','DirectoryMatch','DirectoryConflict','FileMatch','FileConflict')]
    [string]$Action = 'Restore',
    [ValidateSet('None','InstalledEntered','TaskSwitched','LockAcquired','StageReady','BeforeDirectoryPublish','BeforeFilePublish','AfterFilePublish','BeforeStatusPublish','BeforeCopy')]
    [string]$Gate = 'None',
    [switch]$OtherTarget,
    [switch]$UseGuardProfile
)

[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestFixtures.ps1')
$project = [IO.Path]::GetDirectoryName($PSScriptRoot)
$testRoot = Join-Path $project '.test-runs'
$casePath = [IO.Path]::GetFullPath($CaseDirectory)
if ([IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($casePath)) -ine $testRoot) {
    throw 'Worker case must be inside a designated test run.'
}
Assert-PlainAncestors $casePath
$testTarget = Join-Path $casePath $(if ($OtherTarget) { 'other-target' } else { 'target' })
Assert-PlainAncestors $testTarget

$metadataPath = Join-Path $casePath 'sample-registration.json'
Assert-PlainAncestors $metadataPath
$registration = [IO.File]::ReadAllText($metadataPath) | ConvertFrom-Json
$registration.Version = [version]$registration.Version
$registration.InstallLocation = [IO.Path]::GetFullPath($registration.InstallLocation)
if ([IO.Path]::GetDirectoryName($registration.InstallLocation) -ine $casePath) {
    throw 'Worker source must be inside the current sample case.'
}
Assert-PlainAncestors $registration.InstallLocation

if ($Action -in 'DirectoryMatch','DirectoryConflict','FileMatch','FileConflict') {
    $source = Join-Path $registration.InstallLocation 'app\resources\plugins\openai-bundled\plugins\browser'
    $manifest = [IO.File]::ReadAllText((Join-Path $source '.codex-plugin\plugin.json')) | ConvertFrom-Json
    if ($manifest.version -cnotmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') { throw 'Worker sample has an invalid version.' }
    $destination = Join-Path $testTarget ('plugins\cache\openai-bundled\browser\' + $manifest.version)
    Assert-PlainAncestors $source
    Assert-PlainAncestors $destination
    if ($Action -like 'Directory*') {
        if (Test-Path -LiteralPath $destination) { throw 'External directory must be absent.' }
        Copy-Item -LiteralPath $source -Destination $destination -Recurse
        if ($Action -eq 'DirectoryConflict') {
            $asset = Join-Path $destination 'assets\payload.txt'
            Write-Utf8 $asset ([IO.File]::ReadAllText($asset).ToUpperInvariant())
        }
    } else {
        $relative = 'scripts\browser-service.mjs'
        $targetFile = Join-Path $destination $relative
        Assert-PlainAncestors $targetFile
        if (Test-Path -LiteralPath $targetFile) { throw 'External file must be absent.' }
        $content = [IO.File]::ReadAllText((Join-Path $source $relative))
        if ($Action -eq 'FileConflict') { $content = $content.ToUpperInvariant() }
        Write-Utf8 $targetFile $content
    }
    [ordered]@{ Action = $Action; PID = $PID; Files = @(Get-FileSnapshot $destination) } | ConvertTo-Json -Depth 5
    exit 0
}

$pause = $null
if ($Gate -ne 'None') {
    $signal = Join-Path $casePath ($Label + '.gate.json')
    $release = Join-Path $casePath ($Label + '.release')
    $pause = {
        param($Name, $Context)
        if ($Name -ne $Gate) { return }
        $pending = $signal + '.tmp'
        [IO.File]::WriteAllText($pending, ([ordered]@{
            Checkpoint = $Name; PID = $PID; Context = $Context
        } | ConvertTo-Json -Depth 4))
        [IO.File]::Move($pending, $signal)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($release)) {
            if ($timer.Elapsed.TotalSeconds -gt 40) { throw 'Test checkpoint timed out.' }
            Start-Sleep -Milliseconds 30
        }
    }.GetNewClosure()
}

if ($Action -eq 'InstallUpgrade') {
    . (Join-Path $PSScriptRoot 'LifecycleFixtures.ps1')
    $bundle = Join-Path $casePath 'bundle-b'
    Assert-PlainAncestors $bundle
    $hash = (Get-FileHash -LiteralPath (Join-Path $bundle 'bundle.json')).Hash
    $taskAdapter = New-SampleScheduler $casePath
    $module = Import-Module -Name (Join-Path $project 'CodexBrowserInstall.psm1') -PassThru
    $result = & $module {
        param($Target, $Bundle, $Hash, $Scheduler, $Hook)
        Invoke-InstallLifecycle -Action Upgrade -CodexHome $Target -BundlePath $Bundle -ManifestSha256 $Hash -Scheduler $Scheduler -Checkpoint $Hook
    } $testTarget $bundle $hash $taskAdapter $pause
    $result | ConvertTo-Json -Depth 6
    exit $result.ExitCode
}

# The only package source available to these workers is self-authored.
if ($UseGuardProfile) {
    $guardProfile = Join-Path ([IO.Path]::GetDirectoryName($casePath)) 'guard-profile'
    Assert-PlainAncestors $guardProfile
    if (![IO.Directory]::Exists($guardProfile)) { throw 'Runtime guard profile is absent.' }
    $env:USERPROFILE = $guardProfile
}
Set-Item -Path Function:global:Get-AppxPackage -Value ({
    param([string]$Name)
    if ($Action -notin 'Entry','InstalledEntry' -or $Name -cne 'OpenAI.Codex') { throw 'Unexpected Appx discovery in a test worker.' }
    if ($Action -eq 'InstalledEntry' -and $pause) { & $pause 'InstalledEntered' @{Target=$testTarget} }
    $registration
}.GetNewClosure())
if ($Action -in 'Entry','InstalledEntry') {
    $entry = if ($Action -eq 'InstalledEntry') {
        Join-Path $testTarget 'browser-deployment\Invoke-InstalledCodexBrowserCache.ps1'
    } else { Join-Path $project 'Restore-CodexBrowserCache.ps1' }
    Assert-PlainAncestors $entry
    & $entry -CodexHome $testTarget
    exit $LASTEXITCODE
}

$module = Import-Module -Name (Join-Path $project 'CodexBrowserCache.psm1') -PassThru
$execution = & $module {
    param($Target, $Metadata, $Hook)
    Invoke-BrowserCacheRestore -CodexHome $Target -ReadPackages { $Metadata } -Checkpoint $Hook
} $testTarget $registration $pause
$execution.Json
exit $execution.ExitCode
