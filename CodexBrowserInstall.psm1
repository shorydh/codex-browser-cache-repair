Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Invoke-InstalledCodexBrowserCache.ps1')

function Write-LifecycleBytes([string]$Path, [byte[]]$Bytes) {
    $null = Get-InstallDirectory ([IO.Path]::GetDirectoryName($Path))
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($Bytes, 0, $Bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function Save-LifecycleLedger([string]$Directory, $Ledger) {
    $directory = Get-InstallDirectory $Directory
    $path = Join-Path $directory 'install-state.json'
    $candidate = Join-Path $directory ('.ledger-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $json = $Ledger | ConvertTo-Json -Depth 10
    Write-LifecycleBytes $candidate ([Text.Encoding]::UTF8.GetBytes($json))
    if (Get-InstallItem $path) {
        [IO.File]::Replace($candidate, $path, [NullString]::Value)
    } else {
        [IO.File]::Move($candidate, $path)
    }
}

function Read-LifecycleBundle([string]$Directory, [string]$ManifestSha256) {
    if ($ManifestSha256 -notmatch '\A[0-9a-f]{64}\z') { throw 'Supply the trusted bundle manifest SHA-256.' }
    $folder = Get-InstallDirectory $Directory
    $path = Join-Path $folder 'bundle.json'
    $item = Get-InstallItem $path
    if (!$item -or $item.PSIsContainer -or $item.Length -gt 1048576) {
        throw 'The bundle manifest is unavailable or too large.'
    }
    $bytes = [IO.File]::ReadAllBytes($item.FullName)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($hasher.ComputeHash($bytes)).Replace('-', '') } finally { $hasher.Dispose() }
    if ($hash -ine $ManifestSha256) { throw 'The bundle manifest differs from its trusted digest.' }
    # Read and verify the same manifest bytes used for the digest.
    $manifest = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    if ($manifest.Protocol -cne 'CodexBrowserCache.Bundle.v1' -or
        $manifest.Version -isnot [string] -or $manifest.Version -cnotmatch '\A[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?\z' -or
        $manifest.Revision -notmatch '\A[0-9a-f]{40}\z') { throw 'The bundle manifest identity is invalid.' }
    Assert-InstallFileSet $manifest.Files @('Start-CodexBrowserDeployment.js','Invoke-InstalledCodexBrowserCache.ps1',
        'Restore-CodexBrowserCache.ps1','CodexBrowserCache.psm1')
    $null = Assert-InstalledFiles $folder $manifest.Files
    [pscustomobject]@{ Path=$folder; Version=$manifest.Version; Revision=$manifest.Revision; Hash=$hash
        Bootstrap=@($manifest.Files | Where-Object Name -In 'Start-CodexBrowserDeployment.js','Invoke-InstalledCodexBrowserCache.ps1')
        Runtime=@($manifest.Files | Where-Object Name -In 'Restore-CodexBrowserCache.ps1','CodexBrowserCache.psm1') }
}

function Copy-LifecycleFiles([string]$Source, [string]$Destination, $Files, [switch]$ReuseMatching) {
    $null = Get-InstallDirectory $Destination
    $null = Get-InstallDirectory $Source
    foreach ($file in $Files) {
        $original = Join-Path $Source $file.Name
        $target = Join-Path $Destination $file.Name
        if ((Get-InstallFileHash $original) -ne $file.Sha256) { throw 'A source file changed during deployment.' }
        if (!(Get-InstallItem $target)) {
            $bytes = [IO.File]::ReadAllBytes($original)
            Write-LifecycleBytes $target $bytes
        } elseif (!$ReuseMatching) { throw 'The newly reserved release directory contains an existing file.' }
        if ((Get-InstallFileHash $target) -ne $file.Sha256) { throw 'A staged installation file differs from its digest.' }
    }
}

function New-LifecycleLedger($Identity, $Bundle) {
    [pscustomobject][ordered]@{ Protocol='CodexBrowserCache.Install.v1'; InstallId=[Guid]::NewGuid().ToString('N')
        Target=$Identity.Target; Sid=$Identity.Sid; TaskName=$Identity.TaskName
        Bootstrap=$Bundle.Bootstrap; Releases=@(); Current=$null; Pending=$null
        TimerStart=[DateTime]::Now.AddMinutes(1).ToString('s',[Globalization.CultureInfo]::InvariantCulture) }
}

function Get-LifecycleRelease($Ledger, [string]$Slot) {
    if ($Slot) { $Ledger.Releases | Where-Object Slot -CEQ $Slot }
}

function Get-LifecycleTaskSpec([string]$Folder, $Ledger, $Release) {
    if (!$Release) { return }
    [pscustomobject]@{
        Marker=('CodexBrowserCacheRepair|' + $Ledger.InstallId + '|' + $Release.Slot)
        Sid=$Ledger.Sid; Execute=(Join-Path $env:SystemRoot 'System32\wscript.exe')
        Arguments=('//B //NoLogo //E:JScript "' + (Join-Path $Folder 'Start-CodexBrowserDeployment.js') + '"')
        WorkingDirectory=$Folder; TimerStart=$Ledger.TimerStart; Interval='PT5M'; Delay='PT10S'
        ExecutionLimit='PT2M'; LogonType=3; RunLevel=0; MultipleInstances=2; SafeShape=$true
    }
}

function Test-LifecycleTask($Actual, $Expected) {
    if (!$Actual -or !$Expected) { return $false }
    foreach ($key in $Expected.PSObject.Properties.Name) {
        if (!$Actual.PSObject.Properties[$key] -or $Actual.$key -ne $Expected.$key) { return $false }
    }
    $true
}

function Assert-LifecycleTask($Actual, $First, $Second = $null) {
    if ($Actual -and !(Test-LifecycleTask $Actual $First) -and !(Test-LifecycleTask $Actual $Second)) {
        throw 'A task exists at this name without verified installation ownership and configuration.'
    }
}

function Assert-LifecycleBundleCompatible($Ledger, $Bundle) {
    foreach ($file in $Ledger.Bootstrap) {
        $offered = @($Bundle.Bootstrap | Where-Object Name -CEQ $file.Name)
        if ($offered.Count -ne 1 -or $offered[0].Sha256 -ne $file.Sha256) {
            throw 'Changing the stable launcher or dispatcher requires a separate migration.'
        }
    }
}

function Invoke-LifecycleCheckpoint([scriptblock]$Checkpoint, [string]$Point, $Context) {
    if ($Checkpoint) { $null = & $Checkpoint $Point $Context }
}

function Set-LifecycleTask([scriptblock]$Scheduler, $Identity, $Spec, $OldSpec, [bool]$Enabled) {
    $actual = & $Scheduler 'Read' $Identity.TaskName
    Assert-LifecycleTask $actual $OldSpec $Spec
    $null = & $Scheduler 'Register' $Identity.TaskName $Spec ([bool]$actual)
    $actual = & $Scheduler 'Read' $Identity.TaskName
    if (!(Test-LifecycleTask $actual $Spec) -or $actual.Enabled) {
        throw 'The scheduler did not register the expected disabled task.'
    }
    $null = & $Scheduler 'Enabled' $Identity.TaskName $Enabled
    $actual = & $Scheduler 'Read' $Identity.TaskName
    if (!(Test-LifecycleTask $actual $Spec) -or $actual.Enabled -ne $Enabled) {
        throw 'The scheduler did not retain the expected task state.'
    }
}

function Remove-LifecycleTask([scriptblock]$Scheduler, $Identity, $First, $Second = $null) {
    $actual = & $Scheduler 'Read' $Identity.TaskName
    Assert-LifecycleTask $actual $First $Second
    if ($actual) {
        $null = & $Scheduler 'Enabled' $Identity.TaskName $false
        $disabled = & $Scheduler 'Read' $Identity.TaskName
        Assert-LifecycleTask $disabled $First $Second
        if (!$disabled -or $disabled.Enabled) { throw 'The owned task could not be disabled safely.' }
        $null = & $Scheduler 'Remove' $Identity.TaskName
        if (& $Scheduler 'Read' $Identity.TaskName) { throw 'The scheduler did not remove the verified task.' }
    }
}

function Remove-LifecycleFiles([string]$Directory, $Files, [Collections.Generic.List[string]]$Preserved) {
    if (!(Get-InstallItem $Directory)) { return }
    $folder = Get-InstallDirectory $Directory
    foreach ($file in $Files) {
        $path = Join-Path $folder $file.Name
        try { $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] { continue }
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-InstallFileHash $path) -ne $file.Sha256) {
            $Preserved.Add($path)
        } else {
            [IO.File]::Delete($path)
        }
    }
}

function Complete-LifecycleRemoval([string]$Install, $Identity, $Ledger, [scriptblock]$Scheduler, [scriptblock]$Checkpoint) {
    $release = Get-LifecycleRelease $Ledger $Ledger.Current
    $spec = Get-LifecycleTaskSpec $Install $Ledger $release
    Remove-LifecycleTask $Scheduler $Identity $spec
    Invoke-LifecycleCheckpoint $Checkpoint 'TaskRemoved' $Install
    $preserved = [Collections.Generic.List[string]]::new()
    $releaseRoot = Join-Path $Install 'releases'
    if (Get-InstallItem $releaseRoot) {
        $null = Get-InstallDirectory $releaseRoot
        foreach ($known in $Ledger.Releases) {
            $slot = Join-Path $releaseRoot $known.Slot
            Remove-LifecycleFiles $slot $known.Files $preserved
            if ((Get-InstallItem $slot) -and !@(Get-ChildItem -LiteralPath $slot -Force).Count) {
                [IO.Directory]::Delete($slot)
            }
        }
        if (!@(Get-ChildItem -LiteralPath $releaseRoot -Force).Count) {
            [IO.Directory]::Delete($releaseRoot)
        } else { $preserved.Add($releaseRoot) }
    }
    Remove-LifecycleFiles $Install $Ledger.Bootstrap $preserved
    $Ledger.Current = $null
    $Ledger.Releases = @()
    $Ledger.Pending = $null
    Save-LifecycleLedger $Install $Ledger
    $preserved.ToArray()
}

function Restore-LifecycleSwitch([string]$Install, $Identity, $Ledger, [scriptblock]$Scheduler) {
    $previous = Get-LifecycleRelease $Ledger $Ledger.Current
    $attempted = Get-LifecycleRelease $Ledger $Ledger.Pending.Next
    $oldSpec = Get-LifecycleTaskSpec $Install $Ledger $previous
    $attemptedSpec = Get-LifecycleTaskSpec $Install $Ledger $attempted
    if ($previous) {
        $null = Assert-InstalledFiles $Install $Ledger.Bootstrap
        $null = Assert-InstalledFiles (Join-Path $Install ('releases\' + $previous.Slot)) $previous.Files
        Set-LifecycleTask $Scheduler $Identity $oldSpec $attemptedSpec $Ledger.Pending.Enabled
    } else {
        Remove-LifecycleTask $Scheduler $Identity $attemptedSpec
    }
    $Ledger.Pending = $null
    Save-LifecycleLedger $Install $Ledger
}

function Invoke-LifecycleLocked {
    param([string]$Install, $Identity, [string]$Action, $Bundle, [bool]$HadLockFile,
        [scriptblock]$Scheduler, [scriptblock]$Checkpoint)

    $ledgerPath = Join-Path $Install 'install-state.json'
    if (Get-InstallItem $ledgerPath) {
        $ledger = Read-InstallLedger $Install $Identity
    } else {
        $foreign = @(Get-ChildItem -LiteralPath $Install -Force | Where-Object Name -CNE 'install.lock')
        if ($HadLockFile -or $foreign.Count -or (& $Scheduler 'Read' $Identity.TaskName)) {
            throw 'Cannot prove ownership of this task or installation directory.'
        }
        if ($Action -ne 'Install') { return [pscustomobject]@{Status='NotInstalled';ExitCode=0} }
        $ledger = New-LifecycleLedger $Identity $Bundle
        Save-LifecycleLedger $Install $ledger
    }
    if ($ledger.Pending) {
        if ($ledger.Pending.Kind -eq 'Remove') {
            $residue = @(Complete-LifecycleRemoval $Install $Identity $ledger $Scheduler $Checkpoint)
            if ($Action -in 'Uninstall','Recover') {
                return [pscustomobject]@{Status='Uninstalled';Resumed=$true;Preserved=$residue;ExitCode=0}
            }
        } else { Restore-LifecycleSwitch $Install $Identity $ledger $Scheduler }
    }
    $previous = Get-LifecycleRelease $ledger $ledger.Current
    if ($Action -eq 'Recover') {
        return [pscustomobject]@{Status='Recovered';Version=$(if ($previous) { $previous.Version });ExitCode=0}
    }
    $spec = Get-LifecycleTaskSpec $Install $ledger $previous
    $existing = & $Scheduler 'Read' $Identity.TaskName
    Assert-LifecycleTask $existing $spec
    if ($Action -eq 'Uninstall') {
        if (!$previous -and !@($ledger.Releases).Count) {
            return [pscustomobject]@{Status='AlreadyUninstalled';ExitCode=0}
        }
        $ledger.Pending = [pscustomobject]@{Kind='Remove';Next=$null;Enabled=$false}
        Save-LifecycleLedger $Install $ledger
        $residue = @(Complete-LifecycleRemoval $Install $identity $ledger $Scheduler $Checkpoint)
        return [pscustomobject]@{Status='Uninstalled';Resumed=$false;Preserved=$residue;ExitCode=0}
    }
    Assert-LifecycleBundleCompatible $ledger $Bundle
    if ($previous) {
        $null = Assert-InstalledFiles $Install $ledger.Bootstrap
        $null = Assert-InstalledFiles (Join-Path $Install ('releases\' + $previous.Slot)) $previous.Files
        if (!$existing) { throw 'The owned task is missing.' }
        if ($previous.ManifestSha256 -eq $Bundle.Hash) {
            return [pscustomobject]@{Status='AlreadyInstalled';Version=$previous.Version;TaskEnabled=$existing.Enabled;ExitCode=0}
        }
        if ($Action -ne 'Upgrade' -or $previous.Version -eq $Bundle.Version) {
            throw 'A different bundle requires Upgrade and a distinct version.'
        }
    } elseif ($Action -eq 'Upgrade') { throw 'There is no active installation to upgrade.' }
    $slotId = [Guid]::NewGuid().ToString('N')
    $next = [pscustomobject]@{Slot=$slotId;ManifestSha256=$Bundle.Hash;Version=$Bundle.Version;Revision=$Bundle.Revision;Files=$Bundle.Runtime}
    $newSpec = Get-LifecycleTaskSpec $Install $ledger $next
    $enabled = if ($previous) { [bool]$existing.Enabled } else { $true }
    $ledger.Releases = @($ledger.Releases) + @($next)
    $ledger.Pending = [pscustomobject]@{Kind='Switch';Next=$next.Slot;Enabled=$enabled}
    Save-LifecycleLedger $Install $ledger
    # Retain the previous ledger even if writing the final state fails.
    $rollbackLedger = ($ledger | ConvertTo-Json -Depth 10) | ConvertFrom-Json
    try {
        if ($existing) { $null = & $Scheduler 'Enabled' $Identity.TaskName $false }
        $releases = Get-InstallDirectory (Join-Path $Install 'releases') -Create
        $newSlot = Join-Path $releases $slotId
        if (Get-InstallItem $newSlot) { throw 'A new release slot already exists.' }
        $newSlot = Get-InstallDirectory $newSlot -Create
        Copy-LifecycleFiles $Bundle.Path $newSlot $next.Files
        Copy-LifecycleFiles $Bundle.Path $Install $ledger.Bootstrap -ReuseMatching
        Invoke-LifecycleCheckpoint $Checkpoint 'FilesStaged' $newSlot
        $null = Assert-InstalledFiles $newSlot $next.Files
        $null = Assert-InstalledFiles $Install $ledger.Bootstrap
        Set-LifecycleTask $Scheduler $Identity $newSpec $spec $enabled
        Invoke-LifecycleCheckpoint $Checkpoint 'TaskSwitched' $newSlot
        $ledger.Current = $next.Slot
        $ledger.Pending = $null
        Save-LifecycleLedger $Install $ledger
        $outcome = if ($previous) { 'Upgraded' } else { 'Installed' }
        [pscustomobject]@{Status=$outcome;Version=$next.Version;TaskEnabled=$enabled;ExitCode=0}
    } catch {
        $fault = $_.Exception.GetBaseException().Message
        try {
            Restore-LifecycleSwitch $Install $Identity $rollbackLedger $Scheduler
            [pscustomobject]@{Status='Failed';Recovered=$true;Error=$fault;ExitCode=1}
        } catch {
            [pscustomobject]@{Status='Failed';Recovered=$false;Error=$fault;RecoveryError=$_.Exception.GetBaseException().Message;ExitCode=1}
        }
    }
}

function Invoke-InstallLifecycle {
    param([string]$Action, [string]$CodexHome, [string]$BundlePath, [string]$ManifestSha256,
        [scriptblock]$Scheduler, [scriptblock]$Checkpoint)

    $ErrorActionPreference = 'Stop'
    $lease = $null
    try {
        $target = Get-InstallDirectory $CodexHome
        $identity = Get-InstallIdentity $target
        $bundle = if ($Action -in 'Install','Upgrade') { Read-LifecycleBundle $BundlePath $ManifestSha256 }
        $installPath = Join-Path $target 'browser-deployment'
        if (!(Get-InstallItem $installPath)) {
            if (& $Scheduler 'Read' $identity.TaskName) { throw 'Cannot prove ownership of the existing scheduled task.' }
            if ($Action -eq 'Upgrade') { throw 'There is no active installation to upgrade.' }
            if ($Action -ne 'Install') { return [pscustomobject]@{Status='NotInstalled';ExitCode=0} }
        }
        $install = Get-InstallDirectory $installPath -Create
        $lockPath = Join-Path $install 'install.lock'
        $lockItem = Get-InstallItem $lockPath
        if ($lockItem -and $lockItem.PSIsContainer) { throw 'Installation lock is not an ordinary file.' }
        if (!(Get-InstallItem (Join-Path $install 'install-state.json'))) {
            if (@(Get-ChildItem -LiteralPath $install -Force | Where-Object Name -CNE 'install.lock').Count -or
                (& $Scheduler 'Read' $identity.TaskName)) {
                throw 'Cannot prove ownership of the existing task or installation directory.'
            }
            if (!$lockItem -and $Action -ne 'Install') {
                if ($Action -eq 'Upgrade') { throw 'There is no active installation to upgrade.' }
                return [pscustomobject]@{Status='NotInstalled';ExitCode=0}
            }
        }
        try {
            $lease = [IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        } catch [IO.IOException] {
            if (($_.Exception.GetBaseException().HResult -band 65535) -in 32,33) {
                return [pscustomobject]@{Status='Busy';Error='An installed run or maintenance operation holds the lease.';ExitCode=2}
            }
            throw
        }
        $paramsForOperation = @{ Install=$install; Identity=$identity; Action=$Action; Bundle=$bundle;
            HadLockFile=[bool]$lockItem; Scheduler=$Scheduler; Checkpoint=$Checkpoint }
        Invoke-LifecycleLocked @paramsForOperation
    } catch {
        [pscustomobject]@{Status='Failed';Error=$_.Exception.GetBaseException().Message;ExitCode=1}
    } finally {
        if ($lease) { $lease.Dispose() }
    }
}

function New-WindowsLifecycleScheduler {
    $connection = New-Object -ComObject 'Schedule.Service'
    $connection.Connect()
    $folder = $connection.GetFolder('\')
    {
        param([string]$Operation, [string]$Name, $Value, [bool]$Update)
        if ($Operation -eq 'Read') {
            try { $task = $folder.GetTask($Name) }
            catch {
                if ($_.Exception.GetBaseException().HResult -eq -2147024894) { return }
                throw
            }
            $definition = $task.Definition
            if ($definition.Actions.Count -ne 1 -or $definition.Triggers.Count -ne 2) {
                return [pscustomobject]@{Enabled=[bool]$task.Enabled;SafeShape=$false}
            }
            $action = $definition.Actions.Item(1)
            $timer = $definition.Triggers.Item(1)
            $logon = $definition.Triggers.Item(2)
            if ($action.Type -ne 0 -or $timer.Type -ne 1 -or $logon.Type -ne 9) {
                return [pscustomobject]@{Enabled=[bool]$task.Enabled;SafeShape=$false}
            }
            $sidValue = {
                param($Account)
                if ($Account -match '\AS-[0-9]+-') { return $Account }
                ([Security.Principal.NTAccount]::new($Account)).Translate([Security.Principal.SecurityIdentifier]).Value
            }
            $principal = & $sidValue $definition.Principal.UserId
            $logonSid = & $sidValue $logon.UserId
            return [pscustomobject]@{
                Marker=$definition.RegistrationInfo.Description; Sid=$principal
                Execute=$action.Path; Arguments=$action.Arguments; WorkingDirectory=$action.WorkingDirectory
                TimerStart=([DateTime]$timer.StartBoundary).ToString('s',[Globalization.CultureInfo]::InvariantCulture)
                Interval=$timer.Repetition.Interval; Delay=$logon.Delay
                ExecutionLimit=$definition.Settings.ExecutionTimeLimit; LogonType=[int]$definition.Principal.LogonType
                RunLevel=[int]$definition.Principal.RunLevel; MultipleInstances=[int]$definition.Settings.MultipleInstances
                Enabled=[bool]$task.Enabled
                SafeShape=([bool]$timer.Enabled -and [bool]$logon.Enabled -and $logonSid -eq $principal -and
                    $definition.Settings.AllowDemandStart -and $definition.Settings.StartWhenAvailable -and
                    !$timer.EndBoundary -and !$logon.EndBoundary -and !$timer.Repetition.Duration -and !$timer.Repetition.StopAtDurationEnd -and
                    !$definition.Settings.DisallowStartIfOnBatteries -and !$definition.Settings.StopIfGoingOnBatteries -and
                    !$definition.Settings.RunOnlyIfIdle -and !$definition.Settings.RunOnlyIfNetworkAvailable)
            }
        }
        if ($Operation -eq 'Register') {
            $definition = $connection.NewTask(0)
            $definition.RegistrationInfo.Description = $Value.Marker
            $definition.RegistrationInfo.Author = $Value.Sid
            $definition.Principal.UserId = $Value.Sid
            $definition.Principal.LogonType = $Value.LogonType
            $definition.Principal.RunLevel = $Value.RunLevel
            $definition.Settings.Enabled = $false
            $definition.Settings.AllowDemandStart = $true
            $definition.Settings.StartWhenAvailable = $true
            $definition.Settings.ExecutionTimeLimit = $Value.ExecutionLimit
            $definition.Settings.MultipleInstances = $Value.MultipleInstances
            $definition.Settings.DisallowStartIfOnBatteries = $false
            $definition.Settings.StopIfGoingOnBatteries = $false
            $timer = $definition.Triggers.Create(1)
            $timer.StartBoundary = $Value.TimerStart
            $timer.Enabled = $true
            $timer.Repetition.Interval = $Value.Interval
            $timer.Repetition.StopAtDurationEnd = $false
            $logon = $definition.Triggers.Create(9)
            $logon.Enabled = $true
            $logon.UserId = $Value.Sid
            $logon.Delay = $Value.Delay
            $action = $definition.Actions.Create(0)
            $action.Path = $Value.Execute
            $action.Arguments = $Value.Arguments
            $action.WorkingDirectory = $Value.WorkingDirectory
            $flag = if ($Update) { 4 } else { 2 }
            $null = $folder.RegisterTaskDefinition($Name,$definition,$flag,$Value.Sid,$null,$Value.LogonType,$null)
        } elseif ($Operation -eq 'Enabled') {
            $task = $folder.GetTask($Name)
            $task.Enabled = [bool]$Value
        } elseif ($Operation -eq 'Remove') {
            $folder.DeleteTask($Name,0)
        }
    }.GetNewClosure()
}

function Invoke-CodexBrowserCacheLifecycle {
    param([ValidateSet('Install','Upgrade','Uninstall','Recover')][string]$Action, [string]$CodexHome,
        [string]$BundlePath, [string]$ManifestSha256)
    $ErrorActionPreference = 'Stop'
    try {
        $scheduler = New-WindowsLifecycleScheduler
        Invoke-InstallLifecycle -Action $Action -CodexHome $CodexHome -BundlePath $BundlePath -ManifestSha256 $ManifestSha256 -Scheduler $scheduler
    } catch {
        [pscustomobject]@{Status='Failed';Error=$_.Exception.GetBaseException().Message;ExitCode=1}
    }
}

Export-ModuleMember -Function Invoke-CodexBrowserCacheLifecycle
