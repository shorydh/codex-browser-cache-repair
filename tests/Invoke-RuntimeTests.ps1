param(
    [Parameter(Mandatory)][string]$FixturePath,
    [Parameter(Mandatory)][string]$RunDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestFixtures.ps1')
. (Join-Path $PSScriptRoot 'TestWorkers.ps1')

function New-RuntimeCase([string]$Name) {
    $directory = New-TestDirectory (Join-Path $run $Name)
    $package = New-Package $data $directory $data.package.Version $data.manifest.version
    $metadata = $package.Metadata.PSObject.Copy()
    $metadata.Version = $data.package.Version
    Write-Utf8 (Join-Path $directory 'sample-registration.json') ($metadata | ConvertTo-Json)
    $target = New-TestDirectory (Join-Path $directory 'target')
    $destination = Join-Path $target ('plugins\cache\openai-bundled\browser\' + $data.manifest.version)
    [pscustomobject]@{
        Directory = $directory; Target = $target; Destination = $destination
        Source = $package.Source; Metadata = $package.Metadata
        State = Join-Path $target 'browser-deployment'
        WorkerStartupProfile = $workerStartupProfile
    }
}

function Seed-Partial($Case, [string[]]$Missing) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Case.Destination))
    Copy-Item -LiteralPath $Case.Source -Destination $Case.Destination -Recurse
    Set-SnapshotTimes $Case.Destination
    foreach ($name in $Missing) { Remove-Item -LiteralPath (Join-Path $Case.Destination $name) }
}

function Assert-WorkerResult($Receipt, [int]$Exit, [string]$Status, [string]$ErrorKind = '') {
    Assert-Equal $Receipt.Exit $Exit 'Native exit'
    if (!$Receipt.Payload) { throw "Missing JSON for $($Receipt.Label)." }
    Assert-Equal $Receipt.Payload.Status $Status 'Structured status'
    Assert-Equal ([string]$Receipt.Payload.ErrorKind) $ErrorKind 'Diagnostic classification'
    if ($Receipt.Payload.RunId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Invalid run identity.' }
    Assert-Equal $Receipt.Payload.Trigger 'Unknown' 'Unknown trigger'
    if (([DateTimeOffset]$Receipt.Payload.FinishedAt) -lt ([DateTimeOffset]$Receipt.Payload.StartedAt) -or
        $Receipt.Payload.DurationMs -lt 0) { throw 'Invalid run timing.' }
}

function Invoke-LocalRestore([string]$Target, $Registration) {
    $execution = & $productModule {
        param($Target, $Metadata)
        Invoke-BrowserCacheRestore -CodexHome $Target -ReadPackages { $Metadata }
    } $Target $Registration
    [pscustomobject]@{ Exit = $execution.ExitCode; Payload = ($execution.Json | ConvertFrom-Json); Label = 'local' }
}

function Assert-Snapshots($Before, $After, [string]$What) {
    Assert-Equal (ConvertTo-Json -InputObject @($After) -Compress) (ConvertTo-Json -InputObject @($Before) -Compress) $What
}

function Write-RuntimeGuardSummary([string]$Phase) {
    $entries = @(Get-ChildItem -LiteralPath $guardProfile -Force)
    $codex = @($entries | Where-Object Name -EQ '.codex').Count
    $documents = @($entries | Where-Object Name -EQ 'Documents').Count
    $appData = @($entries | Where-Object Name -EQ 'AppData').Count
    $other = $entries.Count - $codex - $documents - $appData
    $startupWrites = @(Get-ChildItem -LiteralPath $workerStartupProfile -Force).Count
    Write-Host ('runtime-guard {0} appx={1} codex={2} documents={3} appdata={4} other={5} startup={6}' -f
        $Phase,$guard.Calls,$codex,$documents,$appData,$other,$startupWrites)
}

function Invoke-RuntimeCase([string]$Name, [scriptblock]$Body) {
    $start = [DateTimeOffset]::Now
    $details = $null
    $failure = $null
    try { $details = & $Body } catch { $failure = $_ }
    finally {
        foreach ($work in $children) {
            if ($work.Final) { continue }
            try {
                if ($work.Process.HasExited) { $null = Complete-TestWorker $work }
                else { $null = Complete-TestWorker $work -Interrupt }
            } catch { if (!$failure) { $failure = $_ } }
        }
        foreach ($work in $children) { $work.Process.Dispose() }
        $children.Clear()
    }
    $result = if ($failure) { 'FAIL' } else { 'PASS' }
    $results.Add([pscustomobject]@{
        Id = $Name; Result = $result; Started = $start.ToString('o'); Finished = [DateTimeOffset]::Now.ToString('o')
        Details = $details; Error = $(if ($failure) { $failure.Exception.Message })
        Stack = $(if ($failure) { $failure.ScriptStackTrace })
    })
    Write-Host "$Name $result"
    if ($failure) {
        $reason = switch -Regex ($failure.Exception.Message) {
            'Worker timed out|Worker did not reach' { 'worker-timeout'; break }
            'exited .+ before|Native exit - expected' { 'worker-exit'; break }
            'Missing JSON' { 'worker-output'; break }
            default { 'other' }
        }
        Write-Host "runtime-failure $Name reason=$reason"
    }
    Write-RuntimeGuardSummary $Name
}

$project = [IO.Path]::GetDirectoryName($PSScriptRoot)
$runParent = Join-Path $project '.test-runs'
$paths = Resolve-TestPaths $FixturePath $RunDirectory
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5 -or
    $PSVersionTable.PSVersion.Minor -ne 1) { throw 'Use Windows PowerShell 5.1.' }
if ((Test-Path Function:Get-AppxPackage) -or (Get-Module -Name CodexBrowserCache)) { throw 'Use a fresh test process.' }
[void][IO.Directory]::CreateDirectory($runParent)
$run = New-TestDirectory $paths.Run
$data = [IO.File]::ReadAllText($paths.Fixture) | ConvertFrom-Json
$children = [Collections.Generic.List[object]]::new()
$results = [Collections.Generic.List[object]]::new()
$originalProfile = $env:USERPROFILE
$guardProfile = New-TestDirectory (Join-Path $run 'guard-profile')
$workerStartupProfile = New-TestDirectory (Join-Path $run 'worker-startup-profile')
$guard = [pscustomobject]@{ Calls = 0 }
Set-Item -Path Function:global:Get-AppxPackage -Value ({
    $guard.Calls++
    throw 'The runtime test parent must not query Appx.'
}.GetNewClosure())
$env:USERPROFILE = $guardProfile

try {
$productPath = Join-Path $project 'CodexBrowserCache.psm1'
Assert-PlainAncestors $productPath
$productModule = Import-Module -Name $productPath -PassThru
Write-RuntimeGuardSummary 'setup'

Invoke-RuntimeCase 'C3-path-and-ownership' {
    $boundary = New-RuntimeCase 'path-boundary'
    $sentinel = New-TestDirectory (Join-Path $boundary.Directory 'sentinel')
    [void](New-TestDirectory (Join-Path $sentinel 'nested'))
    Write-Utf8 (Join-Path $sentinel 'keep.txt') 'unrelated sentinel'
    $before = @(Get-FileSnapshot $sentinel)
    $alias = Join-Path $boundary.Directory 'alias'
    [void](New-Item -ItemType Junction -Path $alias -Target $sentinel)
    $viaAncestor = Invoke-LocalRestore (Join-Path $alias 'nested') $boundary.Metadata
    Assert-WorkerResult $viaAncestor 1 'Failed' 'Path'
    Assert-Equal $viaAncestor.Payload.StatusSaved $false 'Linked target ancestor must not receive state'
    [void](New-Item -ItemType Junction -Path (Join-Path $boundary.Target 'plugins') -Target $sentinel)
    $viaPlugins = Invoke-LocalRestore $boundary.Target $boundary.Metadata
    Assert-WorkerResult $viaPlugins 1 'Failed' 'Path'
    Assert-Snapshots $before @(Get-FileSnapshot $sentinel) 'Target links preserve the independent sentinel'

    $mapping = New-RuntimeCase 'source-mapping'
    $linkRoot = New-TestDirectory (Join-Path $mapping.Directory 'untrusted-mapping')
    $link = Join-Path $linkRoot $mapping.Metadata.PackageFullName
    [void](New-Item -ItemType Junction -Path $link -Target $mapping.Metadata.InstallLocation)
    $mapped = $mapping.Metadata.PSObject.Copy()
    $mapped.InstallLocation = $link
    $badMapping = Invoke-LocalRestore $mapping.Target $mapped
    Assert-WorkerResult $badMapping 1 'Failed' 'SourceMapping'
    Assert-Equal (Test-Path -LiteralPath $mapping.Destination) $false 'Unaccepted source mapping never publishes'

    $cleanup = New-RuntimeCase 'unknown-staging'
    $staging = Join-Path $cleanup.State 'staging'
    [void][IO.Directory]::CreateDirectory($staging)
    $unknown = New-TestDirectory (Join-Path $staging '.codex-browser-unknown')
    Write-Utf8 (Join-Path $unknown 'keep.txt') 'unknown provenance'
    $foreign = '1234567890abcdef1234567890abcdef'
    $claimed = New-TestDirectory (Join-Path $staging $foreign)
    $payload = New-TestDirectory (Join-Path $claimed 'payload')
    Write-Utf8 (Join-Path $payload 'known-name.txt') 'bytes that do not match the journal'
    Write-Utf8 (Join-Path $claimed 'owner.json') ([ordered]@{Protocol='CodexBrowserCache.stage.v1'; RunId=$foreign} | ConvertTo-Json)
    Write-Utf8 (Join-Path $claimed 'plan.json') ([ordered]@{
        RunId=$foreign; Entries=@([ordered]@{Path='known-name.txt'; Directory=$false; Hash=('0' * 64)})
    } | ConvertTo-Json -Depth 4)
    $untouched = @(Get-FileSnapshot $staging)
    $cleanRun = Complete-TestWorker (Start-TestWorker $cleanup 'run')
    Assert-WorkerResult $cleanRun 0 'Deployed'
    Assert-Equal $cleanRun.Payload.RetainedStages 2 'Unknown and inconsistent staging slots remain'
    Assert-Snapshots $untouched @(Get-FileSnapshot $staging) 'Recovery did not modify unidentified bytes'

    $invalid = New-RuntimeCase 'invalid-version'
    $invalidManifest = Join-Path $invalid.Source '.codex-plugin\plugin.json'
    Write-Utf8 $invalidManifest ([ordered]@{ name='browser'; version=($data.manifest.version + [char]10) } | ConvertTo-Json)
    $invalidResult = Complete-TestWorker (Start-TestWorker $invalid 'run')
    Assert-WorkerResult $invalidResult 1 'Failed' 'Manifest'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $invalid.Target 'plugins')) $false 'Invalid version did not build a target'
    [ordered]@{
        Ancestor=$viaAncestor.Payload; Plugins=$viaPlugins.Payload; RejectedMapping=$badMapping.Payload
        SentinelBefore=$before; SentinelAfter=@(Get-FileSnapshot $sentinel)
        StagingBefore=$untouched; StagingAfter=@(Get-FileSnapshot $staging)
        Retained=$cleanRun.Payload.RetainedStages; InvalidManifest=$invalidResult.Payload
    }
}

Invoke-RuntimeCase 'C4-process-lock' {
    $lockCase = New-RuntimeCase 'process-lock'
    $other = New-TestDirectory (Join-Path $lockCase.Directory 'other-target')
    $holder = Start-TestWorker $lockCase 'holder' 'Restore' 'LockAcquired'
    $gate = Wait-TestGate $holder 'LockAcquired'
    $busy = Complete-TestWorker (Start-TestWorker $lockCase 'same-target' 'Entry')
    Assert-WorkerResult $busy 2 'Busy' 'Busy'
    Assert-Equal $busy.Payload.StatusSaved $false 'Busy run must not replace status'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $lockCase.State 'status.json')) $false 'Holder has not yet published state'
    Assert-Equal $holder.Process.HasExited $false 'Holder remains active while the contender returns'
    $independent = Complete-TestWorker (Start-TestWorker $lockCase 'other' -OtherTarget)
    Assert-WorkerResult $independent 0 'Deployed'
    Assert-Components $lockCase.Source $independent.Payload.CachePath
    Assert-Equal $holder.Process.HasExited $false 'Separate target completed while holder was still paused'
    Release-TestGate $holder
    $current = Complete-TestWorker $holder
    Assert-WorkerResult $current 0 'Deployed'
    Assert-Equal $current.Payload.RunId $gate.Context.RunId 'Lock holder run identity matches its native output'
    Assert-Equal ($busy.Payload.RunId -ceq $current.Payload.RunId) $false 'Busy and publisher have distinct run identities'
    Assert-Components $lockCase.Source $lockCase.Destination
    $after = Complete-TestWorker (Start-TestWorker $lockCase 'after-exit')
    Assert-WorkerResult $after 0 'AlreadyPresent'
    [ordered]@{ Gate=$gate; Holder=$current; Busy=$busy; Independent=$independent; After=$after; OtherTarget=$other }
}

Invoke-RuntimeCase 'C5-nonoverwriting-competition' {
    foreach ($mode in 'DirectoryMatch','DirectoryConflict','FileMatch','FileConflict') {
        $race = New-RuntimeCase $mode.ToLowerInvariant()
        $fileRace = $mode.StartsWith('File')
        $checkpoint = if ($fileRace) { 'BeforeFilePublish' } else { 'BeforeDirectoryPublish' }
        if ($fileRace) { Seed-Partial $race @('scripts\browser-service.mjs') }
        $restore = Start-TestWorker $race 'restorer' 'Restore' $checkpoint
        $gate = Wait-TestGate $restore $checkpoint
        if ($fileRace) { Assert-Equal $gate.Context.Relative 'scripts\browser-service.mjs' 'Missing service race' }
        $external = Complete-TestWorker (Start-TestWorker $race 'external' $mode)
        Assert-Equal $external.Exit 0 'Controlled external publisher exit'
        Assert-Equal $external.Payload.PID $external.PID 'External process ownership'
        Assert-Equal $restore.Process.HasExited $false 'External write happens before publication'
        $before = @(Get-FileSnapshot $race.Destination)
        Assert-Snapshots $external.Payload.Files $before 'External published files match its output'
        Release-TestGate $restore
        $result = Complete-TestWorker $restore
        if ($mode.EndsWith('Conflict')) {
            Assert-WorkerResult $result 1 'Failed' 'Conflict'
        } else {
            Assert-WorkerResult $result 0 'AlreadyPresent'
            Assert-Components $race.Source $race.Destination
            Assert-Equal $result.Payload.HashChecked @($before).Count 'All externally supplied files verified'
        }
        Assert-Equal $result.Payload.InstalledFiles 0 'Competing files were never copied over'
        $after = @(Get-FileSnapshot $race.Destination)
        Assert-Snapshots $before $after 'The competitor content and timestamps survive publication'
        [ordered]@{ Mode=$mode; Gate=$gate; External=$external; Result=$result; Before=$before; After=$after }
    }
}

Invoke-RuntimeCase 'C6-killed-process-recovery' {
    foreach ($checkpoint in 'StageReady','AfterFilePublish','BeforeStatusPublish') {
        $interrupt = New-RuntimeCase $checkpoint.ToLowerInvariant()
        $statePath = Join-Path $interrupt.State 'status.json'
        $oldStatus = $null
        $statusDigest = $null
        if ($checkpoint -eq 'BeforeStatusPublish') {
            $seed = Complete-TestWorker (Start-TestWorker $interrupt 'seed')
            Assert-WorkerResult $seed 0 'Deployed'
            $oldStatus = $seed.Payload.RunId
            $statusDigest = (Get-FileHash -LiteralPath $statePath).Hash
            Set-SnapshotTimes $interrupt.Destination
            Remove-Item -LiteralPath (Join-Path $interrupt.Destination 'scripts\browser-service.mjs')
        } else {
            Seed-Partial $interrupt @('scripts\browser-client.mjs','scripts\browser-service.mjs')
        }
        $baseline = @(Get-FileSnapshot $interrupt.Destination)
        $victim = Start-TestWorker $interrupt 'victim' 'Restore' $checkpoint
        $gate = Wait-TestGate $victim $checkpoint
        $activeFiles = @(Get-FileSnapshot $interrupt.Destination)
        $expectedDelta = if ($checkpoint -eq 'StageReady') { 0 } else { 1 }
        Assert-Equal $activeFiles.Count ($baseline.Count + $expectedDelta) 'Checkpoint publishes the expected number of files'
        $stagePath = $gate.Context.Stage
        $ownership = [IO.File]::ReadAllText((Join-Path $stagePath 'owner.json')) | ConvertFrom-Json
        $staged = @(Get-FileSnapshot $stagePath)
        if ($checkpoint -eq 'BeforeStatusPublish') {
            Assert-Equal (Test-Path -LiteralPath (Join-Path $stagePath 'status.pending')) $true 'New snapshot is staged before termination'
            Assert-Equal (Get-FileHash -LiteralPath $statePath).Hash $statusDigest 'Old valid status prior to atomic replacement'
        }
        $death = Complete-TestWorker $victim -Interrupt
        Assert-Equal $death.InterruptedByTest $true 'The identified child process was terminated'
        Assert-Equal (Test-Path -LiteralPath $stagePath) $true 'Interrupted run leaves staged evidence'
        Assert-Snapshots $staged @(Get-FileSnapshot $stagePath) 'Staged evidence remains after terminating only the child'
        if ($statusDigest) {
            Assert-Equal (Get-FileHash -LiteralPath $statePath).Hash $statusDigest 'Previous valid snapshot survives interruption'
        }
        $retry = Complete-TestWorker (Start-TestWorker $interrupt 'retry')
        $nextStatus = if ($checkpoint -eq 'BeforeStatusPublish') { 'AlreadyPresent' } else { 'Deployed' }
        Assert-WorkerResult $retry 0 $nextStatus
        Assert-Equal $retry.Payload.RecoveredStages 1 'Owned interrupted staging was reclaimed'
        Assert-Equal (Test-Path -LiteralPath $stagePath) $false 'Recovered slot no longer remains'
        Assert-Components $interrupt.Source $interrupt.Destination
        $retainedNames = @($activeFiles.Path)
        Assert-Snapshots $activeFiles @(Get-FileSnapshot $interrupt.Destination | Where-Object { $_.Path -in $retainedNames }) 'Files present at interruption retain hash and write time'
        if ($oldStatus) {
            Assert-Equal $retry.Payload.History[0].RunId $oldStatus 'Prior completed status is retained in history'
            Assert-Equal ($ownership.RunId -in @($retry.Payload.History.RunId)) $false 'Killed run is not history success'
        }
        [ordered]@{ Gate=$gate; Ownership=$ownership; Staged=$staged; NativeDeath=$death; OldCompletedRun=$oldStatus
            PreviousStatusSHA256=$statusDigest; Retry=$retry; Preserved=$activeFiles }
    }
}

Invoke-RuntimeCase 'C7-failures-and-stale-state' {
    $sourceCase = New-RuntimeCase 'unreadable-source'
    $sampleFile = Join-Path $sourceCase.Source 'assets\payload.txt'
    $held = [IO.File]::Open($sampleFile, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try { $sourceFailure = Complete-TestWorker (Start-TestWorker $sourceCase 'run') } finally { $held.Dispose() }
    Assert-WorkerResult $sourceFailure 1 'Failed' 'SourceIO'
    Assert-Equal (Test-Path -LiteralPath $sourceCase.Destination) $false 'Unreadable source must not publish'

    $copyCase = New-RuntimeCase 'copy-io'
    $copyRestore = Start-TestWorker $copyCase 'restorer' 'Restore' 'BeforeCopy'
    $copyGate = Wait-TestGate $copyRestore 'BeforeCopy'
    $copySource = Join-Path $copyCase.Source $copyGate.Context.Relative
    $held = [IO.File]::Open($copySource, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        Release-TestGate $copyRestore
        $copyFailure = Complete-TestWorker $copyRestore
    } finally { $held.Dispose() }
    Assert-WorkerResult $copyFailure 1 'Failed' 'StagingIO'
    Assert-Equal (Test-Path -LiteralPath $copyCase.Destination) $false 'Copy error must not publish'

    $changeCase = New-RuntimeCase 'changed-source'
    $changing = Start-TestWorker $changeCase 'restorer' 'Restore' 'StageReady'
    $changeGate = Wait-TestGate $changing 'StageReady'
    $sourcePayload = Join-Path $changeCase.Source 'assets\payload.txt'
    $oldDigest = (Get-FileHash -LiteralPath $sourcePayload).Hash
    Write-Utf8 $sourcePayload ([IO.File]::ReadAllText($sourcePayload).ToUpperInvariant())
    $newDigest = (Get-FileHash -LiteralPath $sourcePayload).Hash
    Assert-Equal ($oldDigest -ceq $newDigest) $false 'Source bytes really changed'
    Release-TestGate $changing
    $changeFailure = Complete-TestWorker $changing
    Assert-WorkerResult $changeFailure 1 'Failed' 'SourceChanged'
    Assert-Equal (Test-Path -LiteralPath $changeCase.Destination) $false 'Changed source must not publish'

    $writeCase = New-RuntimeCase 'locked-status'
    $seed = Complete-TestWorker (Start-TestWorker $writeCase 'seed')
    Assert-WorkerResult $seed 0 'Deployed'
    $stateFile = Join-Path $writeCase.State 'status.json'
    $before = (Get-FileHash -LiteralPath $stateFile).Hash
    $held = [IO.File]::Open($stateFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { $stateFailure = Complete-TestWorker (Start-TestWorker $writeCase 'failed') } finally { $held.Dispose() }
    Assert-WorkerResult $stateFailure 1 'Failed' 'StatusIO'
    Assert-Equal $stateFailure.Payload.StatusSaved $false 'Current output indicates no status replacement'
    Assert-Equal ($stateFailure.Payload.RunId -ceq $seed.Payload.RunId) $false 'New failed run identity differs from old success'
    $after = (Get-FileHash -LiteralPath $stateFile).Hash
    Assert-Equal $after $before 'Unwritable status preserves old valid snapshot'
    Assert-Components $writeCase.Source $writeCase.Destination
    [ordered]@{ SourceRead=$sourceFailure; CopyGate=$copyGate; Copy=$copyFailure; ChangeGate=$changeGate
        ChangedSource=$changeFailure; OldSourceHash=$oldDigest; NewSourceHash=$newDigest
        PriorStatus=$seed.Payload; WriteFailure=$stateFailure; StatusBefore=$before; StatusAfter=$after }
}

Invoke-RuntimeCase 'C8-diagnostic-and-exit' {
    $logging = New-RuntimeCase 'history'
    $completed = @(for ($i = 0; $i -lt 9; $i++) {
        $receipt = Invoke-LocalRestore $logging.Target $logging.Metadata
        $expected = if ($i -eq 0) { 'Deployed' } else { 'AlreadyPresent' }
        Assert-WorkerResult $receipt 0 $expected
        Assert-Equal $receipt.Payload.StatusSaved $true 'Successful status persisted'
        Assert-Equal $receipt.Payload.Phase 'Complete' 'Successful terminal phase'
        Assert-Equal $receipt.Payload.FileCount $receipt.Payload.HashChecked 'Successful integrity counts'
        $receipt.Payload.RunId
    })
    $snapshot = [IO.File]::ReadAllText((Join-Path $logging.State 'status.json')) | ConvertFrom-Json
    Assert-Equal $snapshot.RunId $completed[8] 'Latest snapshot belongs to the last run'
    Assert-Equal @($snapshot.History).Count 7 'History has at most seven prior runs'
    for ($i = 0; $i -lt 7; $i++) {
        Assert-Equal $snapshot.History[$i].RunId $completed[7 - $i] 'History keeps only the seven newest prior runs'
    }

    $entry = New-RuntimeCase 'entry-exit'
    $entryOk = Complete-TestWorker (Start-TestWorker $entry 'entry-ok' 'Entry')
    Assert-WorkerResult $entryOk 0 'Deployed'
    $assetPath = Join-Path $entry.Destination 'assets\payload.txt'
    Write-Utf8 $assetPath ([IO.File]::ReadAllText($assetPath).ToUpperInvariant())
    $entryFailure = Complete-TestWorker (Start-TestWorker $entry 'entry-failure' 'Entry')
    Assert-WorkerResult $entryFailure 1 'Failed' 'Conflict'
    Assert-Equal $entryFailure.Payload.StatusSaved $true 'Failed snapshot saved'
    if ($entryFailure.Payload.Error -match '[a-z]:\\' -or
        ($entryFailure.Payload.History[0].PSObject.Properties.Name -contains 'Error')) {
        throw 'Diagnostics contain raw paths or previous free-form errors.'
    }
    $unsafeText = 'synthetic-private-token-that-must-not-escape'
    $safe = New-RuntimeCase 'diagnostic-redaction'
    $unsafeManifest = Join-Path $safe.Source '.codex-plugin\plugin.json'
    Write-Utf8 $unsafeManifest ('{"name": "' + $unsafeText)
    $redacted = Complete-TestWorker (Start-TestWorker $safe 'redacted')
    Assert-WorkerResult $redacted 1 'Failed' 'Manifest'
    if ((ConvertTo-Json $redacted.Payload -Depth 6) -like ('*' + $unsafeText + '*')) { throw 'Raw manifest data leaked into diagnostics.' }

    $node = (Get-Command node.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $launcherTest = Join-Path $PSScriptRoot 'Test-LauncherContract.cjs'
    Assert-PlainAncestors $launcherTest
    Write-RuntimeGuardSummary 'before-node'
    $launcherRaw = & $node $launcherTest 2>&1
    $launcherExit = $LASTEXITCODE
    Write-RuntimeGuardSummary 'after-node'
    Write-Utf8 (Join-Path $entry.Directory 'launcher-contract.stdout.txt') (($launcherRaw | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine)
    Assert-Equal $launcherExit 0 'Isolated launcher contract test exit'
    $launcherResult = ($launcherRaw -join '') | ConvertFrom-Json
    Assert-Equal @($launcherResult.results).Count 4 'Launcher forwards all supplied exit codes'
    [ordered]@{ CompletedRuns=$completed; History=$snapshot.History; EntrySuccess=$entryOk; EntryFailure=$entryFailure
        RedactedFailure=$redacted; Launcher=[ordered]@{ Program=$node; Argument=$launcherTest; Exit=$launcherExit; Result=$launcherResult } }
}
} finally {
    $env:USERPROFILE = $originalProfile
    Remove-Item -Path Function:Get-AppxPackage
    Write-RuntimeGuardSummary 'final'
    $guardWrites = @(Get-ChildItem -LiteralPath $guardProfile -Force)
    $summary = [ordered]@{
        PowerShell=$PSVersionTable.PSVersion.ToString(); Edition=$PSVersionTable.PSEdition
        RunDirectory=$run; FixtureSHA256=(Get-FileHash -LiteralPath $paths.Fixture).Hash
        AppxParentCalls=$guard.Calls; GuardWrites=$guardWrites.Count; Cases=@($results.ToArray())
    }
    Write-Utf8 (Join-Path $run 'results.json') ($summary | ConvertTo-Json -Depth 18)
}
Write-Host ('runtime-checks cases={0} failed={1} guard-writes={2}' -f
    $results.Count,@($results | Where-Object Result -ne 'PASS').Count,$summary.GuardWrites)
if ($summary.AppxParentCalls -ne 0 -or $summary.GuardWrites -ne 0 -or
    $results.Count -ne 6 -or @($results | Where-Object Result -ne 'PASS').Count) { exit 1 }
