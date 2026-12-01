
param(
    [Parameter(Mandatory)][string]$FixturePath,
    [Parameter(Mandatory)][string]$RunDirectory,
    [switch]$DiagnoseEqualLengthChange
)

if ($MyInvocation.InvocationName -eq '.') { throw 'Run tests in a fresh Windows PowerShell process.' }

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'TestFixtures.ps1')

function Invoke-SyntheticRestore([string]$Target, [object[]]$Packages) {
    $execution = & $script:cacheModule {
        param($HomePath, $Registered)
        Invoke-BrowserCacheRestore -CodexHome $HomePath -ReadPackages { $Registered }
    } $Target $Packages
    $statusPath = Join-Path $Target 'browser-deployment\status.json'
    Assert-Equal ([IO.File]::ReadAllText($statusPath)) $execution.Json 'Persisted and returned JSON'
    $status = $execution.Json | ConvertFrom-Json
    Assert-Equal $execution.Status $status.Status 'Returned status'
    $expectedExit = if ($status.Status -eq 'Failed') { 1 } else { 0 }
    Assert-Equal $execution.ExitCode $expectedExit 'Returned exit status'
    $status
}

function Get-RestoreException([string]$Target, $Metadata) {
    try {
        & $script:cacheModule {
            param($HomePath, $Registered)
            $result = [ordered]@{ PackageVersion = $null; BrowserVersion = $null; CachePath = $null; Phase = $null; FileCount = 0; HashChecked = 0; InstalledFiles = 0 }
            Restore-BrowserCache -HomePath $HomePath -Result $result -ReadPackages { $Registered }
        } $Target $Metadata
    } catch {
        return $_.Exception.GetBaseException().Message
    }
    throw 'Restore-BrowserCache should have raised a conflict.'
}

function Assert-NoCache([string]$Target, $Status, [string]$Reason) {
    Assert-Equal $Status.Status 'Failed' 'Failure status'
    Assert-Equal $Status.Error $Reason 'Failure reason'
    Assert-Equal $Status.InstalledFiles 0 'Installed files'
    Assert-Equal $Status.CachePath $null 'Published cache path'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $Target 'plugins')) $false 'Target plugins tree exists'
}

function Invoke-Case([string]$Id, [scriptblock]$Body) {
    $receipt = [ordered]@{
        Id = $Id
        Result = 'FAIL'
        Started = [DateTimeOffset]::Now.ToString('o')
        Finished = $null
        Details = $null
        Error = $null
        Stack = $null
    }
    try {
        $receipt.Details = & $Body
        Assert-Equal $guard.Calls 0 'Calls to production Appx discovery'
        $receipt.Result = 'PASS'
    } catch {
        $receipt.Error = $_.Exception.Message
        $receipt.Stack = $_.ScriptStackTrace
    }
    $receipt.Finished = [DateTimeOffset]::Now.ToString('o')
    $results.Add([pscustomobject]$receipt)
    Write-Host ("{0} {1} {2}" -f $Id, $receipt.Result, $receipt.Error)
    $receipt.Result -eq 'PASS'
}

$root = [IO.Path]::GetDirectoryName($PSScriptRoot)
$runParent = Join-Path $root '.test-runs'
$paths = Resolve-TestPaths $FixturePath $RunDirectory
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5 -or
    $PSVersionTable.PSVersion.Minor -ne 1) { throw 'Use Windows PowerShell 5.1.' }
if ((Test-Path Function:Get-AppxPackage) -or (Get-Module -Name CodexBrowserCache)) {
    throw 'Run tests in a fresh Windows PowerShell process.'
}
[void][IO.Directory]::CreateDirectory($runParent)
$run = New-TestDirectory $paths.Run
$data = [IO.File]::ReadAllText($paths.Fixture) | ConvertFrom-Json
$fixtureFileCount = @($data.files).Count + 1
$results = [Collections.Generic.List[object]]::new()
$guard = [pscustomobject]@{ Calls = 0 }
$guardCommand = {
    $guard.Calls++
    throw 'Appx discovery must not run in the synthetic suite.'
}.GetNewClosure()
$originalProfile = $env:USERPROFILE
$guardHome = New-TestDirectory (Join-Path $run 'guard-profile')
$script:cacheModule = $null
$mode = if ($DiagnoseEqualLengthChange) { 'extension' } else { 'baseline' }

Set-Item -Path Function:global:Get-AppxPackage -Value $guardCommand
try {
    $env:USERPROFILE = $guardHome
    [void](New-TestDirectory (Join-Path $guardHome '.codex'))
    $isolatedLoad = Invoke-Case 'B7' {
        $entry = Join-Path $root 'Restore-CodexBrowserCache.ps1'
        $modulePath = Join-Path $root 'CodexBrowserCache.psm1'
        Assert-PlainAncestors $entry
        Assert-PlainAncestors $modulePath
        $entryOutput = @(. $entry)
        Assert-Equal $entryOutput.Count 0 'Dot-source output lines'
        Assert-Equal @(Get-Module -Name CodexBrowserCache).Count 0 'Dot-source module loads'
        $script:cacheModule = Import-Module -Name $modulePath -Scope Local -PassThru
        Assert-Equal ($script:cacheModule.ExportedFunctions.Keys -join ',') 'Invoke-CodexBrowserCacheRestore' 'Module exports'
        $public = $script:cacheModule.ExportedFunctions['Invoke-CodexBrowserCacheRestore']
        Assert-Equal ($public.Parameters.Keys -join ',') 'CodexHome' 'Public module parameters'
        $profileWrites = @(Get-ChildItem -LiteralPath (Join-Path $guardHome '.codex') -Force -Recurse)
        Assert-Equal $profileWrites.Count 0 'Default Codex home entries after loading'
        $rejected = @()
        foreach ($invalid in @(
            @{ Fixture = $modulePath; Run = (Join-Path $runParent 'unused-fixture-probe'); Expected = 'Fixture must be' },
            @{ Fixture = $paths.Fixture; Run = (Join-Path $run 'outside-run-probe'); Expected = 'Run directory must be' },
            @{ Fixture = $paths.Fixture; Run = $run; Expected = 'Run directory already exists' }
        )) {
            try {
                [void](Resolve-TestPaths $invalid.Fixture $invalid.Run)
            } catch {
                if ($_.Exception.Message.StartsWith($invalid.Expected)) { $rejected += $invalid.Expected; continue }
                throw
            }
            throw "Path validation accepted $($invalid.Run)."
        }
        [ordered]@{ dotSourceOutput = $entryOutput.Count; profileWrites = $profileWrites.Count; publicParameters = @($public.Parameters.Keys); exports = @($script:cacheModule.ExportedFunctions.Keys); pathsRejected = $rejected }
    }
    if ($isolatedLoad) {
        $package = New-Package $data $run $data.package.Version $data.manifest.version
        $cacheStarted = {
            param([string]$Case)
            $caseRoot = New-TestDirectory (Join-Path $run $Case)
            $status = Invoke-SyntheticRestore $caseRoot @($package.Metadata)
            $expectedCache = Join-Path $caseRoot ('plugins\cache\openai-bundled\browser\' + $data.manifest.version)
            Assert-Equal $status.Status 'Deployed' 'Initial deployment status'
            Assert-Equal $status.PackageVersion $data.package.Version 'Package version'
            Assert-Equal $status.BrowserVersion $data.manifest.version 'Browser version'
            Assert-Equal $status.CachePath $expectedCache 'Cache destination'
            Assert-Equal $status.FileCount $fixtureFileCount 'Initial file count'
            Assert-Equal $status.InstalledFiles $fixtureFileCount 'Initial copy count'
            Assert-Equal $status.HashChecked $fixtureFileCount 'Initial hash count'
            Assert-Equal $status.Error $null 'Initial error'
            Assert-Components $package.Source $expectedCache
            [pscustomobject]@{ Home = $caseRoot; Cache = $expectedCache; Status = $status }
        }
        if ($DiagnoseEqualLengthChange) {
            $diagnostic = & $cacheStarted 'D1'
            $asset = Join-Path $diagnostic.Cache 'assets\payload.txt'
            $old = Get-Item -LiteralPath $asset
            $originalBytes = $old.Length
            $sourceHash = (Get-FileHash -LiteralPath (Join-Path $package.Source 'assets\payload.txt')).Hash
            Write-Utf8 $asset (([IO.File]::ReadAllText($asset)).ToUpperInvariant())
            $mutated = @(Get-FileSnapshot $diagnostic.Cache | Where-Object Path -eq 'assets/payload.txt')[0]
            Assert-Equal $mutated.Bytes $originalBytes 'Diagnostic preserves asset length'
            Assert-Equal ($mutated.SHA256 -ceq $sourceHash) $false 'Diagnostic changes asset hash'
            $sourceFilenamesAndLengths = @(Get-FileSnapshot $package.Source | Select-Object Path, Bytes)
            $cacheFilenamesAndLengths = @(Get-FileSnapshot $diagnostic.Cache | Select-Object Path, Bytes)
            Assert-Equal (ConvertTo-Json -InputObject $cacheFilenamesAndLengths -Compress) (ConvertTo-Json -InputObject $sourceFilenamesAndLengths -Compress) 'Diagnostic keeps the complete file tree and lengths'
            $before = @(Get-FileSnapshot $diagnostic.Cache)
            $observed = Invoke-SyntheticRestore $diagnostic.Home @($package.Metadata)
            $after = @(Get-FileSnapshot $diagnostic.Cache)
            $diagnosticEvidence = [ordered]@{ OriginalSHA256 = $sourceHash; Asset = $mutated; Status = $observed; FilesAndLengths = $cacheFilenamesAndLengths; Before = $before; After = $after }
            Write-Utf8 (Join-Path $run 'diagnostic-observation.json') ($diagnosticEvidence | ConvertTo-Json -Depth 8)
            [void](Invoke-Case 'D1' {
                Assert-Equal $observed.Status 'Failed' 'A corrupted existing asset should be diagnosed'
                Assert-Equal $observed.ErrorKind 'Conflict' 'Non-critical digest conflict classification'
                Assert-Equal $observed.Error 'File differs from the installed package: assets\payload.txt' 'Conflict diagnostic'
                Assert-Equal $observed.InstalledFiles 0 'A conflicting existing file is never replaced'
                Assert-Equal (ConvertTo-Json -InputObject $before -Compress) (ConvertTo-Json -InputObject $after -Compress) 'Conflict preserves the full tree and timestamps'
                $diagnosticEvidence
            })
        } else {
            [void](Invoke-Case 'B1' {
                $initial = & $cacheStarted 'B1'
                [ordered]@{ Status = $initial.Status; Files = @(Get-FileSnapshot $initial.Cache) }
            })
            [void](Invoke-Case 'B2' {
                $initial = & $cacheStarted 'B2'
                Set-SnapshotTimes $initial.Cache
                $before = @(Get-FileSnapshot $initial.Cache)
                $repeat = Invoke-SyntheticRestore $initial.Home @($package.Metadata)
                $after = @(Get-FileSnapshot $initial.Cache)
                Assert-Equal $repeat.Status 'AlreadyPresent' 'Repeated deployment status'
                Assert-Equal $repeat.FileCount $fixtureFileCount 'Repeated deployment file count'
                Assert-Equal $repeat.HashChecked $fixtureFileCount 'All expected files were hashed'
                Assert-Equal $repeat.InstalledFiles 0 'Repeated deployment copy count'
                Assert-Equal (ConvertTo-Json -InputObject $after -Compress) (ConvertTo-Json -InputObject $before -Compress) 'Repeat leaves existing files and write times intact'
                [ordered]@{ Status = $repeat; Before = $before; After = $after }
            })
            [void](Invoke-Case 'B3' {
                $initial = & $cacheStarted 'B3'
                Set-SnapshotTimes $initial.Cache
                $missing = 'scripts/browser-service.mjs'
                Remove-Item -LiteralPath (Join-Path $initial.Cache ($missing.Replace('/', '\')))
                $before = @(Get-FileSnapshot $initial.Cache)
                Assert-Equal $before.Count ($fixtureFileCount - 1) 'Exactly one fixture file is absent'
                $repaired = Invoke-SyntheticRestore $initial.Home @($package.Metadata)
                $after = @(Get-FileSnapshot $initial.Cache)
                $retained = @($after | Where-Object Path -cne $missing)
                Assert-Equal $repaired.Status 'Deployed' 'Partial repair status'
                Assert-Equal $repaired.InstalledFiles 1 'Partial repair copy count'
                Assert-Equal $repaired.HashChecked $fixtureFileCount 'Partial repair hash count'
                Assert-Equal (ConvertTo-Json -InputObject $retained -Compress) (ConvertTo-Json -InputObject $before -Compress) 'Repair leaves retained files and write times intact'
                Assert-Components $package.Source $initial.Cache
                [ordered]@{ Status = $repaired; Before = $before; After = $after }
            })
            [void](Invoke-Case 'B4' {
                foreach ($conflict in @(
                    @{ Case = 'B4-length'; Path = 'assets\payload.txt'; SameLength = $false; Expected = 'Existing cache entry differs from the installed package: assets\payload.txt' },
                    @{ Case = 'B4-critical'; Path = 'scripts\browser-client.mjs'; SameLength = $true; Expected = 'File differs from the installed package: ' }
                )) {
                    $initial = & $cacheStarted $conflict.Case
                    $conflictPath = Join-Path $initial.Cache $conflict.Path
                    $original = [IO.File]::ReadAllText($conflictPath)
                    $originalHash = (Get-FileHash -LiteralPath $conflictPath).Hash
                    $originalBytes = (Get-Item -LiteralPath $conflictPath).Length
                    $expected = $conflict.Expected
                    if ($conflict.SameLength) { $changed = $original.ToUpperInvariant(); $expected += $conflict.Path }
                    else { $changed = $original + 'length conflict' }
                    Write-Utf8 $conflictPath $changed
                    Assert-Equal ((Get-Item -LiteralPath $conflictPath).Length -eq $originalBytes) $conflict.SameLength 'Conflict length precondition'
                    Assert-Equal ((Get-FileHash -LiteralPath $conflictPath).Hash -ceq $originalHash) $false 'Conflict content precondition'
                    Set-SnapshotTimes $initial.Cache
                    $before = @(Get-FileSnapshot $initial.Cache)
                    $failed = Invoke-SyntheticRestore $initial.Home @($package.Metadata)
                    $exception = Get-RestoreException $initial.Home $package.Metadata
                    $after = @(Get-FileSnapshot $initial.Cache)
                    Assert-Equal $failed.Status 'Failed' 'Conflict status'
                    Assert-Equal $failed.Error $expected 'Persisted conflict diagnostic'
                    Assert-Equal $exception $expected 'Conflict exception'
                    Assert-Equal $failed.InstalledFiles 0 'Conflict copy count'
                    Assert-Equal (ConvertTo-Json -InputObject $after -Compress) (ConvertTo-Json -InputObject $before -Compress) 'Conflict preserves all cache files and write times'
                    [ordered]@{ Case = $conflict.Case; Status = $failed; Exception = $exception; Before = $before; After = $after }
                }
            })
            [void](Invoke-Case 'B5' {
                $rejected = @(
                    @{ Name = 'Example.Other' }, @{ PublisherId = 'other' },
                    @{ SignatureKind = 'Developer' }, @{ Status = 'Error' },
                    @{ IsDevelopmentMode = $true }, @{ IsFramework = $true },
                    @{ InstallLocation = '' }
                )
                $observed = @(foreach ($variant in $rejected) {
                    $name = @($variant.Keys)[0]
                    $different = $package.Metadata.PSObject.Copy()
                    $different.$name = $variant[$name]
                    $caseRoot = New-TestDirectory (Join-Path $run ('B5-' + $name))
                    $status = Invoke-SyntheticRestore $caseRoot @($different)
                    Assert-NoCache $caseRoot $status 'The registered Microsoft Store package for OpenAI.Codex is unavailable.'
                    [ordered]@{ Filter = $name; Status = $status }
                })
                $caseRoot = New-TestDirectory (Join-Path $run 'B5-none')
                $empty = Invoke-SyntheticRestore $caseRoot @()
                Assert-NoCache $caseRoot $empty 'The registered Microsoft Store package for OpenAI.Codex is unavailable.'
                [ordered]@{ Filter = 'No registrations'; Status = $empty }
                $observed
            })
            [void](Invoke-Case 'B6' {
                $bad = New-Package $data $run '9.8.8.0' '..\outside-test-cache'
                $caseRoot = New-TestDirectory (Join-Path $run 'B6')
                $status = Invoke-SyntheticRestore $caseRoot @($bad.Metadata)
                Assert-NoCache $caseRoot $status 'The installed browser package has an unexpected manifest.'
                [ordered]@{ InvalidVersion = '..\outside-test-cache'; Status = $status }
            })
            [void](Invoke-Case 'SOURCE' {
                $older = New-Package $data $run '1.2.3.0' $data.manifest.version
                $caseRoot = New-TestDirectory (Join-Path $run 'SOURCE-selection')
                $newest = Invoke-SyntheticRestore $caseRoot @($older.Metadata, $package.Metadata)
                Assert-Equal $newest.Status 'Deployed' 'Multiple trusted package status'
                Assert-Equal $newest.PackageVersion $data.package.Version 'Highest trusted package selected'
                Assert-Components $package.Source $newest.CachePath
                $mismatch = $package.Metadata.PSObject.Copy()
                $mismatch.PackageFullName = 'Synthetic.Mismatched'
                $caseRoot = New-TestDirectory (Join-Path $run 'SOURCE-mismatch')
                $invalid = Invoke-SyntheticRestore $caseRoot @($mismatch)
                Assert-NoCache $caseRoot $invalid 'The package installation path does not match its Windows registration.'
                [ordered]@{ Highest = $newest; MismatchedRoot = $invalid }
            })
        }
    }
} finally {
    $env:USERPROFILE = $originalProfile
    Remove-Item -Path Function:Get-AppxPackage
    if ($script:cacheModule) { Remove-Module -ModuleInfo $script:cacheModule -ErrorAction SilentlyContinue }
    $summary = [ordered]@{
        Mode = $mode
        PowerShell = $PSVersionTable.PSVersion.ToString()
        Edition = $PSVersionTable.PSEdition
        OS = [Environment]::OSVersion.Version.ToString()
        Is64BitProcess = [Environment]::Is64BitProcess
        RunDirectory = $run
        Fixture = $paths.Fixture
        FixtureSHA256 = (Get-FileHash -LiteralPath $paths.Fixture).Hash
        ProductionAppxCalls = $guard.Calls
        GuardProfileEntries = @(Get-ChildItem -LiteralPath (Join-Path $guardHome '.codex') -Force -Recurse | Select-Object -ExpandProperty FullName)
        Cases = @($results.ToArray())
    }
    Write-Utf8 (Join-Path $run 'results.json') ($summary | ConvertTo-Json -Depth 12)
}

$expectedCount = if ($DiagnoseEqualLengthChange) { 2 } else { 8 }
if ($results.Count -ne $expectedCount -or $summary.ProductionAppxCalls -ne 0 -or $summary.GuardProfileEntries.Count -ne 0 -or
    @($results | Where-Object Result -ne 'PASS').Count) { exit 1 }
