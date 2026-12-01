param(
    [Parameter(Mandatory)][string]$FixturePath,
    [Parameter(Mandatory)][string]$RunDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestFixtures.ps1')
. (Join-Path $PSScriptRoot 'TestWorkers.ps1')
. (Join-Path $PSScriptRoot 'LifecycleFixtures.ps1')

function New-InstallCase([string]$Name) {
    $directory = New-TestDirectory (Join-Path $run $Name)
    $package = New-Package $fixture $directory $fixture.package.Version $fixture.manifest.version
    $registration = $package.Metadata.PSObject.Copy()
    $registration.Version = $fixture.package.Version
    Write-Utf8 (Join-Path $directory 'sample-registration.json') ($registration | ConvertTo-Json)
    $target = New-TestDirectory (Join-Path $directory 'target')
    [pscustomobject]@{
        Directory=$directory; Target=$target; Source=$package.Source; Scheduler=(New-SampleScheduler $directory)
        Install=Join-Path $target 'browser-deployment'; Task=Join-Path $directory 'synthetic-task.json'
    }
}

function Invoke-CaseLifecycle($Case, [string]$Action, $Bundle, [scriptblock]$Checkpoint) {
    $path = if ($Bundle) { $Bundle.Path } else { '' }
    $hash = if ($Bundle) { $Bundle.Hash } else { '' }
    & $installModule {
        param($Target, $Operation, $BundlePath, $Digest, $Scheduler, $Hook)
        Invoke-InstallLifecycle -Action $Operation -CodexHome $Target -BundlePath $BundlePath -ManifestSha256 $Digest -Scheduler $Scheduler -Checkpoint $Hook
    } $Case.Target $Action $path $hash $Case.Scheduler $Checkpoint
}

function New-CaseBundle($Case, [string]$Suffix, [switch]$DifferentCore) {
    $path = Join-Path $Case.Directory ('bundle-' + $Suffix)
    $script = Join-Path $project 'New-CodexBrowserCacheBundle.ps1'
    $version = if ($DifferentCore) { '0.1.0-test.2' } else { '0.1.0-test.1' }
    $raw = & $script -Destination $path -Version $version -SourceRevision ('a' * 40)
    $created = ($raw -join '') | ConvertFrom-Json
    $manifestPath = Join-Path $path 'bundle.json'
    if ($DifferentCore) {
        $modulePath = Join-Path $path 'CodexBrowserCache.psm1'
        $newContents = [IO.File]::ReadAllText($modulePath) + [char]10 + '# Synthetic bundle B variation.' + [char]10
        Write-Utf8 $modulePath $newContents
        $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        ($manifest.Files | Where-Object Name -EQ 'CodexBrowserCache.psm1').Sha256 = (Get-FileHash -LiteralPath $modulePath).Hash
        Write-Utf8 $manifestPath ($manifest | ConvertTo-Json -Depth 4)
    }
    [pscustomobject]@{ Path=$path; Version=$created.Version; Hash=(Get-FileHash -LiteralPath $manifestPath).Hash
        Manifest=([IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json) }
}

function Get-OwnedLedger($Case) {
    [IO.File]::ReadAllText((Join-Path $Case.Install 'install-state.json')) | ConvertFrom-Json
}

function Get-SampleTask($Case) {
    if ([IO.File]::Exists($Case.Task)) { [IO.File]::ReadAllText($Case.Task) | ConvertFrom-Json }
}

function Assert-LifecycleResult($Actual, [int]$Code, [string]$Status) {
    if (!$Actual) { throw 'No lifecycle result.' }
    if ($Actual.ExitCode -ne $Code -or $Actual.Status -ne $Status) {
        throw ("Expected lifecycle {0}/{1}; got {2}" -f $Status,$Code,($Actual | ConvertTo-Json -Compress))
    }
}

function Assert-InstalledRun($Entry, [int]$Expected, [string]$Status) {
    Assert-Equal $Entry.Exit $Expected 'Installed process exit'
    if (!$Entry.Payload) { throw 'Installed entry returned no JSON.' }
    Assert-Equal $Entry.Payload.Status $Status 'Installed result status'
}

function Invoke-LifecycleCase([string]$Name, [scriptblock]$Body) {
    $started=[DateTimeOffset]::Now
    $failure=$null
    $details=$null
    try { $details=& $Body } catch { $failure=$_ }
    finally {
        foreach ($work in $children) {
            try {
                if (!$work.Final) {
                    if ($work.Process.HasExited) { $null=Complete-TestWorker $work }
                    else { $null=Complete-TestWorker $work -Interrupt }
                }
            } catch { if (!$failure) { $failure=$_ } }
            finally { $work.Process.Dispose() }
        }
        $children.Clear()
    }
    $result = if ($failure) { 'FAIL' } else { 'PASS' }
    $results.Add([pscustomobject]@{Id=$Name;Result=$result;Started=$started.ToString('o');Finished=[DateTimeOffset]::Now.ToString('o');
        Details=$details;Error=$(if ($failure) { $failure.Exception.Message });Stack=$(if ($failure) { $failure.ScriptStackTrace })})
    Write-Host "$Name $result"
}

if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5 -or
    $PSVersionTable.PSVersion.Minor -ne 1) { throw 'Use Windows PowerShell 5.1.' }
$project = [IO.Path]::GetDirectoryName($PSScriptRoot)
$runParent = Join-Path $project '.test-runs'
$paths = Resolve-TestPaths $FixturePath $RunDirectory
[void][IO.Directory]::CreateDirectory($runParent)
$run = New-TestDirectory $paths.Run
$fixture = [IO.File]::ReadAllText($paths.Fixture) | ConvertFrom-Json
$installModule = Import-Module -Name (Join-Path $project 'CodexBrowserInstall.psm1') -PassThru
$children = [Collections.Generic.List[object]]::new()
$results = [Collections.Generic.List[object]]::new()

Invoke-LifecycleCase 'install-and-repeat' {
    $case = New-InstallCase 'install-repeat'
    $bundle = New-CaseBundle $case 'a'
    $new = Invoke-CaseLifecycle $case 'Install' $bundle
    Assert-LifecycleResult $new 0 'Installed'
    $ledger = Get-OwnedLedger $case
    $task = Get-SampleTask $case
    Assert-Equal $task.Enabled $true 'Task enabled only after install commits'
    Assert-Equal $task.Sid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value) 'Current user in task spec'
    Assert-Equal $task.RunLevel 0 'Least privilege task spec'
    Assert-Equal $task.LogonType 3 'Interactive user task spec'
    Assert-Equal $task.Interval 'PT5M' 'Timer cadence'
    Assert-Equal $task.Delay 'PT10S' 'Logon delay'
    $before = @(Get-FileSnapshot $case.Install)
    $repeat = Invoke-CaseLifecycle $case 'Install' $bundle
    Assert-LifecycleResult $repeat 0 'AlreadyInstalled'
    Assert-Equal (ConvertTo-Json -InputObject @(Get-FileSnapshot $case.Install) -Compress) (ConvertTo-Json -InputObject $before -Compress) 'Repeat leaves installed bytes and times unchanged'
    Assert-Equal (ConvertTo-Json (Get-SampleTask $case) -Compress) (ConvertTo-Json $task -Compress) 'Exactly the same task after repeat'
    $start = Complete-TestWorker (Start-TestWorker $case 'entry' 'InstalledEntry')
    Assert-InstalledRun $start 0 'Deployed'
    Assert-Components $case.Source $start.Payload.CachePath
    [ordered]@{ Install=$new; Repeat=$repeat; Ledger=$ledger; Task=$task; Entry=$start }
}

Invoke-LifecycleCase 'bundle-and-ownership-refusals' {
    $case = New-InstallCase 'invalid-bundle'
    $bundle = New-CaseBundle $case 'a'
    $modulePath = Join-Path $bundle.Path 'CodexBrowserCache.psm1'
    $original = [IO.File]::ReadAllBytes($modulePath)
    Remove-Item -LiteralPath $modulePath
    $missing = Invoke-CaseLifecycle $case 'Install' $bundle
    Assert-LifecycleResult $missing 1 'Failed'
    [IO.File]::WriteAllBytes($modulePath,$original)
    $null = [IO.File]::AppendAllText($modulePath,'# unrelated bytes')
    $mixed = Invoke-CaseLifecycle $case 'Install' $bundle
    Assert-LifecycleResult $mixed 1 'Failed'
    Assert-Equal (Test-Path -LiteralPath $case.Install) $false 'Unsupported bundles never touch target'
    [IO.File]::WriteAllBytes($modulePath,$original)

    $foreign = New-TestDirectory $case.Install
    $sentinel = Join-Path $foreign 'keep.txt'
    Write-Utf8 $sentinel 'unknown content'
    $before = (Get-FileHash -LiteralPath $sentinel).Hash
    $refusal = Invoke-CaseLifecycle $case 'Install' $bundle
    Assert-LifecycleResult $refusal 1 'Failed'
    Assert-Equal (Get-FileHash -LiteralPath $sentinel).Hash $before 'Existing directory sentinel survives'
    Assert-Equal @(Get-ChildItem -LiteralPath $foreign -Force).Count 1 'No additions to unowned directory'

    $other = New-InstallCase 'foreign-task'
    $taskName = & $installModule { param($Target) (Get-InstallIdentity $Target).TaskName } $other.Target
    Write-Utf8 $other.Task ([ordered]@{Name=$taskName;Enabled=$true;Marker='unrelated marker'} | ConvertTo-Json)
    $taskSha = (Get-FileHash -LiteralPath $other.Task).Hash
    $foreignTask = Invoke-CaseLifecycle $other 'Install' $bundle
    Assert-LifecycleResult $foreignTask 1 'Failed'
    Assert-Equal (Get-FileHash -LiteralPath $other.Task).Hash $taskSha 'Unknown same-name task unchanged'
    Assert-Equal (Test-Path -LiteralPath $other.Install) $false 'Foreign task prevents building installation'

    $linked = New-InstallCase 'linked-target'
    $otherRoot = New-TestDirectory (Join-Path $linked.Directory 'sentinel')
    Write-Utf8 (Join-Path $otherRoot 'keep.txt') 'separate owned target fixture'
    [void](New-Item -ItemType Junction -Path $linked.Install -Target $otherRoot)
    $invalidTarget = Invoke-CaseLifecycle $linked 'Install' $bundle
    Assert-LifecycleResult $invalidTarget 1 'Failed'
    Assert-Equal @(Get-ChildItem -LiteralPath $otherRoot -Force).Count 1 'Installation does not cross junction'

    [ordered]@{ Missing=$missing; Mixed=$mixed; UnknownDirectory=$refusal; UnknownTask=$foreignTask;
        TargetLink=$invalidTarget; UnknownTaskSha256=$taskSha; DirectorySentinel=$before }
}

Invoke-LifecycleCase 'coordination-and-recovery' {
    $case = New-InstallCase 'coordinated'
    $a = New-CaseBundle $case 'a'
    $b = New-CaseBundle $case 'b' -DifferentCore
    Assert-Equal ($a.Manifest.Files[-1].Sha256 -eq $b.Manifest.Files[-1].Sha256) $false 'A and B use traceably different runtime bytes'
    $installed = Invoke-CaseLifecycle $case 'Install' $a
    Assert-LifecycleResult $installed 0 'Installed'
    $oldTask = Get-SampleTask $case
    $old = Get-OwnedLedger $case

    $holder = Start-TestWorker $case 'holder' 'InstalledEntry' 'InstalledEntered'
    $inside = Wait-TestGate $holder 'InstalledEntered'
    $upgradeBusy = Invoke-CaseLifecycle $case 'Upgrade' $b
    Assert-LifecycleResult $upgradeBusy 2 'Busy'
    $removeBusy = Invoke-CaseLifecycle $case 'Uninstall'
    Assert-LifecycleResult $removeBusy 2 'Busy'
    Assert-Equal (Get-OwnedLedger $case).Current $old.Current 'In-flight run keeps its immutable slot'
    Release-TestGate $holder
    $firstRun = Complete-TestWorker $holder
    Assert-InstalledRun $firstRun 0 'Deployed'

    $injected = {
        param($Point, $Context)
        if ($Point -eq 'FilesStaged') { throw 'Synthetic failure after staging files.' }
    }
    $failed = Invoke-CaseLifecycle $case 'Upgrade' $b $injected
    Assert-LifecycleResult $failed 1 'Failed'
    Assert-Equal $failed.Recovered $true 'File-stage failure rolls back'
    Assert-Equal (Get-OwnedLedger $case).Current $old.Current 'Old release remains active'
    Assert-Equal (ConvertTo-Json (Get-SampleTask $case) -Compress) (ConvertTo-Json $oldTask -Compress) 'Task restored after file-stage failure'

    $switching = Start-TestWorker $case 'interrupt-upgrade' 'InstallUpgrade' 'TaskSwitched'
    $change = Wait-TestGate $switching 'TaskSwitched'
    $switchTask = Get-SampleTask $case
    Assert-Equal ($switchTask.Marker -eq $oldTask.Marker) $false 'Candidate task actually switched'
    $concurrent = Complete-TestWorker (Start-TestWorker $case 'during-switch' 'InstalledEntry')
    Assert-InstalledRun $concurrent 2 'Busy'
    Assert-Equal $concurrent.Payload.ErrorKind 'InstallationMaintenance' 'New supported entry cannot start mixed runtime'
    $dead = Complete-TestWorker $switching -Interrupt
    Assert-Equal $dead.PID $change.PID 'Only the explicitly owned child was terminated'
    Assert-Equal $dead.InterruptedByTest $true 'Real interruption recorded'
    $blocked = Complete-TestWorker (Start-TestWorker $case 'pending-switch' 'InstalledEntry')
    Assert-InstalledRun $blocked 2 'Busy'
    $recovered = Invoke-CaseLifecycle $case 'Recover'
    Assert-LifecycleResult $recovered 0 'Recovered'
    Assert-Equal $recovered.Version $a.Version 'Recovery selects the previous tested version'
    Assert-Equal (ConvertTo-Json (Get-SampleTask $case) -Compress) (ConvertTo-Json $oldTask -Compress) 'Previous task settings and enabled state restored'
    $afterRollback = Complete-TestWorker (Start-TestWorker $case 'rollback-entry' 'InstalledEntry')
    Assert-InstalledRun $afterRollback 0 'AlreadyPresent'
    Assert-Components $case.Source $afterRollback.Payload.CachePath

    $upgraded = Invoke-CaseLifecycle $case 'Upgrade' $b
    Assert-LifecycleResult $upgraded 0 'Upgraded'
    Assert-Equal $upgraded.Version $b.Version 'Activated bundle B'
    $active = Get-OwnedLedger $case
    $expected = @($active.Releases | Where-Object Slot -EQ $active.Current)[0]
    Assert-Equal $expected.ManifestSha256 $b.Hash 'Committed slot digest belongs to B'
    $newRun = Complete-TestWorker (Start-TestWorker $case 'upgraded-entry' 'InstalledEntry')
    Assert-InstalledRun $newRun 0 'AlreadyPresent'
    [ordered]@{ A=$a.Manifest; B=$b.Manifest; Held=$inside; DuringRun=@($upgradeBusy,$removeBusy);
        FirstRun=$firstRun; StageFailure=$failed; SwitchPoint=$change; SwitchTask=$switchTask;
        NewDuringSwitch=$concurrent; NativeDeath=$dead; PendingEntry=$blocked; Recovered=$recovered;
        RollbackEntry=$afterRollback; Upgraded=$upgraded; NewEntry=$newRun }
}

Invoke-LifecycleCase 'uninstall-preserves-and-retries' {
    $case = New-InstallCase 'uninstall'
    $bundle = New-CaseBundle $case 'a'
    Assert-LifecycleResult (Invoke-CaseLifecycle $case 'Install' $bundle) 0 'Installed'
    $first = Complete-TestWorker (Start-TestWorker $case 'prepare-cache' 'InstalledEntry')
    Assert-InstalledRun $first 0 'Deployed'
    $cacheBefore = @(Get-FileSnapshot $first.Payload.CachePath)
    $statusPath = Join-Path $case.Install 'status.json'
    $statusBefore = (Get-FileHash -LiteralPath $statusPath).Hash
    $unrelated = Join-Path $case.Install 'foreign-note.txt'
    Write-Utf8 $unrelated 'retained by the installer'
    $unknown = New-TestDirectory (Join-Path $case.Install 'staging\external-run')
    Write-Utf8 (Join-Path $unknown 'foreign.txt') 'unknown staging data'
    $foreignBefore = @(Get-FileHash -LiteralPath $unrelated,(Join-Path $unknown 'foreign.txt') | Select-Object -ExpandProperty Hash)

    $verifiedTask = Get-SampleTask $case
    $foreignTask = $verifiedTask.PSObject.Copy()
    $foreignTask.Execute = 'X:\synthetic-foreign.exe'
    Write-Utf8 $case.Task ($foreignTask | ConvertTo-Json)
    $configurationConflict = Invoke-CaseLifecycle $case 'Uninstall'
    Assert-LifecycleResult $configurationConflict 1 'Failed'
    Assert-Equal (Get-SampleTask $case).Execute $foreignTask.Execute 'Matching name and marker are insufficient'
    Write-Utf8 $case.Task ($verifiedTask | ConvertTo-Json)

    $ledger = Get-OwnedLedger $case
    $slot = Join-Path $case.Install ('releases\' + $ledger.Current)
    $modulePath = Join-Path $slot 'CodexBrowserCache.psm1'
    $held = [IO.File]::Open($modulePath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try { $partial = Invoke-CaseLifecycle $case 'Uninstall' } finally { $held.Dispose() }
    Assert-LifecycleResult $partial 1 'Failed'
    Assert-Equal (Test-Path -LiteralPath $case.Task) $false 'Task removed before deleting any owned code'
    Assert-Equal (Get-OwnedLedger $case).Pending.Kind 'Remove' 'Removal must be resumable'
    Assert-Equal (Test-Path -LiteralPath $modulePath) $true 'Locked owned file still exists'
    $retry = Invoke-CaseLifecycle $case 'Uninstall'
    Assert-LifecycleResult $retry 0 'Uninstalled'
    Assert-Equal $retry.Resumed $true 'Interrupted cleanup resumed'
    Assert-LifecycleResult (Invoke-CaseLifecycle $case 'Uninstall') 0 'AlreadyUninstalled'
    Assert-Equal (Test-Path -LiteralPath $modulePath) $false 'Known runtime removed after releasing file'
    Assert-Equal (Get-FileHash -LiteralPath $statusPath).Hash $statusBefore 'Previous restore state retained'
    $cacheAfter = @(Get-FileSnapshot $first.Payload.CachePath)
    Assert-Equal (ConvertTo-Json -InputObject $cacheAfter -Compress) (ConvertTo-Json -InputObject $cacheBefore -Compress) 'Cache exact before and after'
    $foreignAfter = @(Get-FileHash -LiteralPath $unrelated,(Join-Path $unknown 'foreign.txt') | Select-Object -ExpandProperty Hash)
    Assert-Equal ($foreignAfter -join ',') ($foreignBefore -join ',') 'Unknown and staging data retained'
    [ordered]@{ OwnershipFailure=$configurationConflict; Partial=$partial; Retry=$retry; CacheBefore=$cacheBefore;
        CacheAfter=$cacheAfter; OriginalStatus=$statusBefore; UnknownBefore=$foreignBefore; UnknownAfter=$foreignAfter }
}

$summary = [ordered]@{
    PowerShell=$PSVersionTable.PSVersion.ToString(); TaskAdapter='Synthetic file-backed scheduler'
    RunDirectory=$run; FixtureSHA256=(Get-FileHash -LiteralPath $paths.Fixture).Hash; Cases=@($results.ToArray())
}
Write-Utf8 (Join-Path $run 'results.json') ($summary | ConvertTo-Json -Depth 22)
if ($results.Count -ne 4 -or @($results | Where-Object Result -ne 'PASS').Count) { exit 1 }
