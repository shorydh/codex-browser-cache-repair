Set-StrictMode -Version Latest

function Stop-BrowserRestore([string]$Kind, [string]$Message) {
    $failure = [InvalidOperationException]::new($Message)
    $failure.Data['BrowserCacheError'] = $Kind
    throw $failure
}

function Get-PathItem([string]$Path) {
    try {
        Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch [System.Management.Automation.ItemNotFoundException] {}
}

function Get-PlainItem([string]$Path) {
    $item = Get-PathItem $Path
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        Stop-BrowserRestore 'Path' 'An unexpected reparse point was found.'
    }
    $item
}

function Get-PlainDirectory([string]$Path, [switch]$Create) {
    $full = [IO.Path]::GetFullPath($Path)
    if ($full -notmatch '\A[a-z]:\\' -or $full.Substring(2).Contains(':')) {
        Stop-BrowserRestore 'Path' 'A local drive path is required.'
    }
    $parents = [Collections.Generic.Stack[string]]::new()
    for ($part = $full; $part; $part = [IO.Path]::GetDirectoryName($part)) { $parents.Push($part) }
    while ($parents.Count) {
        $part = $parents.Pop()
        $item = Get-PlainItem $part
        if (!$item -and $Create) {
            [void][IO.Directory]::CreateDirectory($part)
            $item = Get-PlainItem $part
        }
        if (!$item -or !$item.PSIsContainer) {
            Stop-BrowserRestore 'Path' 'An expected ordinary directory is unavailable.'
        }
    }
    $item.FullName
}

function Get-PlainTree([string]$Root) {
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push((Get-PlainDirectory $Root))
    while ($pending.Count) {
        $current = Get-PlainDirectory ($pending.Pop())
        foreach ($item in Get-ChildItem -LiteralPath $current -Force) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                Stop-BrowserRestore 'Path' 'An unexpected reparse point was found in a component or staging tree.'
            }
            if ($item.PSIsContainer) { $pending.Push($item.FullName) }
            $item
        }
    }
}

function Get-BrowserSource {
    param([scriptblock]$ReadPackages, [System.Collections.IDictionary]$Result)
    $package = & $ReadPackages | Where-Object {
        $_.Name -eq 'OpenAI.Codex' -and $_.PublisherId -eq '2p2nqsd0c76g0' -and
        $_.SignatureKind -eq 'Store' -and $_.Status -eq 'Ok' -and
        !$_.IsDevelopmentMode -and !$_.IsFramework -and $_.InstallLocation
    } | Sort-Object -Property Version -Descending | Select-Object -First 1
    if (!$package) {
        Stop-BrowserRestore 'PackageUnavailable' 'The registered Microsoft Store package for OpenAI.Codex is unavailable.'
    }
    $Result.PackageVersion = ([version]$package.Version).ToString()
    $packagePath = [IO.Path]::GetFullPath($package.InstallLocation)
    $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($packagePath))
    $packageRoot = Get-PathItem $packagePath
    if (!$packageRoot -or !$packageRoot.PSIsContainer -or $packageRoot.Name -ne $package.PackageFullName) {
        Stop-BrowserRestore 'SourceMapping' 'The package installation path does not match its Windows registration.'
    }
    $source = $packageRoot.FullName
    if ($packageRoot.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        # Windows can expose a Store package on another drive through WindowsApps.
        $targets = @($packageRoot.Target)
        if ($packageRoot.LinkType -ne 'Junction' -or $targets.Count -ne 1 -or
            $targets[0] -notmatch '\A[a-z]:\\(?:Program Files\\)?WindowsApps\\[^\\]+\z' -or
            [IO.Path]::GetFileName($targets[0]) -ne $package.PackageFullName) {
            Stop-BrowserRestore 'SourceMapping' 'The registered Store package has an unexpected directory mapping.'
        }
        $source = Get-PlainDirectory $targets[0]
    }
    Get-PlainDirectory (Join-Path $source 'app\resources\plugins\openai-bundled\plugins\browser')
}

function Get-PlainFileHash([string]$Path) {
    $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($Path))
    $item = Get-PlainItem $Path
    if (!$item -or $item.PSIsContainer) { throw [IO.IOException]::new('An expected file is unavailable.') }
    (Get-FileHash -LiteralPath $Path).Hash
}

function Get-SourceInventory([string]$Source) {
    $inventory = @{}
    foreach ($entry in Get-PlainTree $Source) {
        $relative = $entry.FullName.Substring($Source.Length + 1)
        $hash = if (!$entry.PSIsContainer) { Get-PlainFileHash $entry.FullName }
        $length = if (!$entry.PSIsContainer) { $entry.Length }
        $inventory.Add($relative, [pscustomobject]@{ Directory = $entry.PSIsContainer; Hash = $hash; Length = $length })
    }
    $inventory
}

function Assert-SourceUnchanged([string]$Source, [hashtable]$Expected) {
    $current = Get-SourceInventory $Source
    if ($current.Count -ne $Expected.Count) {
        Stop-BrowserRestore 'SourceChanged' 'The component source changed during verification.'
    }
    foreach ($name in $Expected.Keys) {
        if (!$current.ContainsKey($name) -or $current[$name].Directory -ne $Expected[$name].Directory -or
            $current[$name].Hash -ne $Expected[$name].Hash -or $current[$name].Length -ne $Expected[$name].Length) {
            Stop-BrowserRestore 'SourceChanged' 'The component source changed during verification.'
        }
    }
}

function Write-NewText([string]$Path, [string]$Text) {
    $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($Path))
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
}

function New-RunStage([string]$StagingRoot, [string]$RunId) {
    $slot = Join-Path $StagingRoot $RunId
    if (Get-PathItem $slot) { throw [IO.IOException]::new('A staging slot already exists.') }
    $slot = Get-PlainDirectory $slot -Create
    Write-NewText (Join-Path $slot 'owner.json') (
        [ordered]@{ Protocol = 'CodexBrowserCache.stage.v1'; RunId = $RunId } | ConvertTo-Json -Compress
    )
    $slot
}

function Read-SmallJson([string]$Path, [int]$Limit) {
    $item = Get-PlainItem $Path
    if (!$item -or $item.PSIsContainer -or $item.Length -gt $Limit) {
        throw [IO.IOException]::new('The expected JSON file is unavailable or too large.')
    }
    [IO.File]::ReadAllText($Path) | ConvertFrom-Json
}

function Remove-OwnedStage([string]$StagingRoot, [string]$RunId) {
    # Interruptions between mkdir and marker creation leave unowned content intact.
    if ($RunId -cnotmatch '\A[0-9a-f]{32}\z') { return $false }
    try {
        $root = Get-PlainDirectory $StagingRoot
        $slot = Get-PlainDirectory (Join-Path $root $RunId)
        # Validate the entire slot before deleting any entry. The plan is written
        # before payload creation and also covers files left by a partial copy.
        $owner = Read-SmallJson (Join-Path $slot 'owner.json') 4096
        if ($owner.Protocol -cne 'CodexBrowserCache.stage.v1' -or $owner.RunId -cne $RunId) { return $false }
        $fileHashes = @{}
        $owned = @{ 'owner.json' = $false; 'status.pending' = $false; 'plan.json' = $false }
        $planPath = Join-Path $slot 'plan.json'
        if (Get-PathItem $planPath) {
            $plan = Read-SmallJson $planPath 1048576
            if ($plan.RunId -cne $RunId) { return $false }
            $owned.Add('payload', $true)
            foreach ($entry in $plan.Entries) {
                if ($entry.Path -isnot [string] -or $entry.Directory -isnot [bool]) { return $false }
                $parts = @($entry.Path.Split('\'))
                foreach ($part in $parts) {
                    if (!$part -or $part -match '[. ]\z' -or $part.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
                        return $false
                    }
                }
                $relative = 'payload\' + $entry.Path
                $owned.Add($relative, $entry.Directory)
                if (!$entry.Directory) {
                    if ($entry.Hash -isnot [string] -or $entry.Hash -cnotmatch '\A[0-9A-F]{64}\z') { return $false }
                    $fileHashes.Add($relative, $entry.Hash)
                }
            }
        }
        $actual = @(Get-PlainTree $slot)
        foreach ($item in $actual) {
            $name = $item.FullName.Substring($slot.Length + 1)
            if (!$owned.ContainsKey($name) -or $owned[$name] -ne $item.PSIsContainer) { return $false }
            if ($fileHashes.ContainsKey($name) -and (Get-PlainFileHash $item.FullName) -ne $fileHashes[$name]) { return $false }
            if ($name -eq 'status.pending') {
                $pendingStatus = Read-SmallJson $item.FullName 1048576
                if ($pendingStatus.RunId -cne $RunId) { return $false }
            }
        }
        # Delete only validated names; empty-directory deletion cannot remove
        # new or unexpected children. Keep the journal until the payload is gone.
        $journal = $planPath, (Join-Path $slot 'owner.json')
        foreach ($item in $actual | Where-Object { $_.FullName -notin $journal } |
                Sort-Object { $_.FullName.Length } -Descending) {
            $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($item.FullName))
            $current = Get-PlainItem $item.FullName
            if (!$current -or $current.PSIsContainer -ne $item.PSIsContainer) { return $false }
            if ($current.PSIsContainer) { [IO.Directory]::Delete($current.FullName) }
            else { [IO.File]::Delete($current.FullName) }
        }
        if (Get-PathItem $planPath) { [IO.File]::Delete((Get-PlainItem $planPath).FullName) }
        [IO.File]::Delete((Get-PlainItem (Join-Path $slot 'owner.json')).FullName)
        [IO.Directory]::Delete($slot)
        $true
    } catch { $false }
}

function Invoke-RestoreCheckpoint([scriptblock]$Checkpoint, [string]$Name, $Context) {
    if ($Checkpoint) { $null = & $Checkpoint $Name $Context }
}

function Get-CacheInventory([string]$Destination, [hashtable]$Expected, $Result) {
    $inventory = @{}
    $Result.HashChecked = 0
    if (!(Get-PathItem $Destination)) { return $inventory }
    foreach ($item in Get-PlainTree $Destination) {
        $relative = $item.FullName.Substring($Destination.Length + 1)
        if (!$Expected.ContainsKey($relative)) { continue }
        $entry = $Expected[$relative]
        if ($item.PSIsContainer -ne $entry.Directory -or (!$entry.Directory -and $item.Length -ne $entry.Length)) {
            Stop-BrowserRestore 'Conflict' "Existing cache entry differs from the installed package: $relative"
        }
        if (!$entry.Directory) {
            if ((Get-PlainFileHash $item.FullName) -ne $entry.Hash) {
                Stop-BrowserRestore 'Conflict' "File differs from the installed package: $relative"
            }
            $Result.HashChecked++
        }
        $inventory.Add($relative, $true)
    }
    $inventory
}

function Copy-Component([string]$Source, [string]$Destination, [string]$ExpectedHash) {
    $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($Source))
    $item = Get-PlainItem $Source
    if (!$item -or $item.PSIsContainer) { Stop-BrowserRestore 'SourceChanged' 'An expected source file changed.' }
    $reader = [IO.File]::OpenRead($Source)
    try {
        $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($Destination))
        $writer = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $reader.CopyTo($writer) } finally { $writer.Dispose() }
    } finally { $reader.Dispose() }
    if ((Get-PlainFileHash $Destination) -ne $ExpectedHash) {
        Stop-BrowserRestore 'SourceChanged' 'A staged component does not match the source snapshot.'
    }
}

function Restore-BrowserCache {
    param(
        [string]$HomePath,
        [System.Collections.IDictionary]$Result,
        [scriptblock]$ReadPackages,
        [string]$Stage,
        [scriptblock]$Checkpoint
    )

    $Result.Phase = 'Source'
    $source = Get-BrowserSource -ReadPackages $ReadPackages -Result $Result
    $expected = Get-SourceInventory $source
    $required = @('.codex-plugin\plugin.json', 'scripts\browser-client.mjs', 'scripts\browser-service.mjs')
    foreach ($relative in $required) {
        if (!$expected.ContainsKey($relative) -or $expected[$relative].Directory) {
            Stop-BrowserRestore 'Manifest' "The installed browser package is missing $relative"
        }
    }
    try { $manifest = Read-SmallJson (Join-Path $source $required[0]) 1048576 } catch {
        Stop-BrowserRestore 'Manifest' 'The installed browser package has an unexpected manifest.'
    }
    if (!$manifest -or !$manifest.PSObject.Properties['name'] -or !$manifest.PSObject.Properties['version'] -or
        $manifest.name -cne 'browser' -or $manifest.version -isnot [string] -or
        $manifest.version -cnotmatch '\A[0-9]+\.[0-9]+\.[0-9]+\z') {
        Stop-BrowserRestore 'Manifest' 'The installed browser package has an unexpected manifest.'
    }
    $Result.BrowserVersion = $manifest.version
    $files = @($expected.Keys | Where-Object { !$expected[$_].Directory } | Sort-Object)
    $Result.FileCount = $files.Count
    $Result.Phase = 'Integrity'
    $family = Get-PlainDirectory (Join-Path $HomePath 'plugins\cache\openai-bundled\browser') -Create
    $destination = Join-Path $family $manifest.version
    $Result.CachePath = $destination
    $targetExists = [bool](Get-PathItem $destination)
    if ($targetExists -and !(Get-PlainItem $destination).PSIsContainer) {
        Stop-BrowserRestore 'Conflict' 'The component version path is occupied by a file.'
    }
    $present = Get-CacheInventory $destination $expected $Result
    $missing = @($files | Where-Object { !$present.ContainsKey($_) })
    $context = [pscustomobject]@{ Source = $source; Destination = $destination; Stage = $Stage; Relative = $null }
    if ($missing.Count) {
        $Result.Phase = 'Staging'
        $planEntries = @(foreach ($name in $expected.Keys) {
            [ordered]@{ Path = $name; Directory = $expected[$name].Directory; Hash = $expected[$name].Hash }
        })
        Write-NewText (Join-Path $Stage 'plan.json') ([ordered]@{
            RunId = $Result.RunId; Entries = $planEntries
        } | ConvertTo-Json -Depth 4 -Compress)
        $stagePayload = Get-PlainDirectory (Join-Path $Stage 'payload') -Create
        $directories = @($expected.Keys | Where-Object { $expected[$_].Directory } | Sort-Object Length)
        foreach ($relative in $directories) { $null = Get-PlainDirectory (Join-Path $stagePayload $relative) -Create }
        foreach ($relative in $missing) {
            $context.Relative = $relative
            Invoke-RestoreCheckpoint $Checkpoint 'BeforeCopy' $context
            Copy-Component (Join-Path $source $relative) (Join-Path $stagePayload $relative) $expected[$relative].Hash
        }
        Invoke-RestoreCheckpoint $Checkpoint 'StageReady' $context
        $Result.Phase = 'Source'
        Assert-SourceUnchanged $source $expected
        $Result.Phase = 'Publish'
        if (!$targetExists) {
            Invoke-RestoreCheckpoint $Checkpoint 'BeforeDirectoryPublish' $context
            $null = Get-PlainDirectory $family
            $null = Get-PlainDirectory $stagePayload
            # A same-volume move has no replace option. If a competitor won,
            # the final inventory still has to prove every expected file.
            try {
                [IO.Directory]::Move($stagePayload, $destination)
                $Result.InstalledFiles = $files.Count
            } catch [IO.IOException] {
                if (!(Get-PathItem $destination)) { throw }
            }
        } else {
            foreach ($relative in $directories) { $null = Get-PlainDirectory (Join-Path $destination $relative) -Create }
            # Publish entry points last when filling a previously partial cache.
            foreach ($relative in $missing | Sort-Object @{ Expression = { [int]($_ -in $required) } }, @{ Expression = { $_ } }) {
                $context.Relative = $relative
                Invoke-RestoreCheckpoint $Checkpoint 'BeforeFilePublish' $context
                $target = Join-Path $destination $relative
                $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($target))
                $copy = Join-Path $stagePayload $relative
                $null = Get-PlainDirectory ([IO.Path]::GetDirectoryName($copy))
                $moved = $false
                try {
                    [IO.File]::Move($copy, $target)
                    $moved = $true
                } catch [IO.IOException] {
                    if (!(Get-PathItem $target)) { throw }
                }
                $targetItem = Get-PlainItem $target
                if (!$targetItem -or $targetItem.PSIsContainer -or
                    (Get-PlainFileHash $target) -ne $expected[$relative].Hash) {
                    Stop-BrowserRestore 'Conflict' "File differs from the installed package: $relative"
                }
                if ($moved) {
                    $Result.InstalledFiles++
                    Invoke-RestoreCheckpoint $Checkpoint 'AfterFilePublish' $context
                }
            }
        }
        if ((Get-PathItem $destination) -and !(Get-PlainItem $destination).PSIsContainer) {
            Stop-BrowserRestore 'Conflict' 'The component version path is occupied by a file.'
        }
        $present = Get-CacheInventory $destination $expected $Result
        if (@($files | Where-Object { !$present.ContainsKey($_) }).Count) {
            Stop-BrowserRestore 'Conflict' 'The published component version is incomplete.'
        }
    } else {
        $Result.Phase = 'Source'
        Assert-SourceUnchanged $source $expected
    }
    $Result.Phase = 'Complete'
    $Result.Status = if ($Result.InstalledFiles) { 'Deployed' } else { 'AlreadyPresent' }
}

function Get-HistorySummary($Value) {
    if (!$Value) { return }
    $fields = $Value.PSObject.Properties
    foreach ($name in 'RunId','StartedAt','FinishedAt','Status','ErrorKind') {
        if (!$fields[$name]) { return }
    }
    if ($Value.RunId -cnotmatch '\A[0-9a-f]{32}\z' -or
        $Value.Status -cnotin 'AlreadyPresent','Deployed','Failed' -or
        ($Value.ErrorKind -and $Value.ErrorKind -cnotin 'PackageUnavailable','SourceMapping','Manifest','Path','Conflict','SourceChanged',
            'SourceIO','IntegrityIO','StagingIO','PublishIO','RecoveryIO','LockIO','StatusIO','RestoreIO')) { return }
    foreach ($time in $Value.StartedAt,$Value.FinishedAt) {
        if ($time -isnot [string] -or $time -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+[+-][0-9]{2}:[0-9]{2}\z') { return }
    }
    [ordered]@{
        RunId = $Value.RunId; StartedAt = $Value.StartedAt; FinishedAt = $Value.FinishedAt
        Status = $Value.Status; ErrorKind = $Value.ErrorKind
    }
}

function Save-RunStatus([string]$StatePath, [string]$Stage, $Result, [scriptblock]$Checkpoint) {
    $null = Get-PlainDirectory $StatePath
    $path = Join-Path $StatePath 'status.json'
    $existed = [bool](Get-PathItem $path)
    if ($existed) {
        $prior = Read-SmallJson $path 1048576
        if (!$prior -or !$prior.PSObject.Properties['Status']) {
            throw [IO.IOException]::new('The previous status is not a recognizable snapshot.')
        }
        $previousRuns = @(Get-HistorySummary $prior)
        if ($prior.PSObject.Properties['History']) {
            foreach ($entry in $prior.History) {
                if ($previousRuns.Count -ge 7) { break }
                $previousRuns += @(Get-HistorySummary $entry)
            }
        }
        $Result.History = $previousRuns
    }
    $Result.StatusSaved = $true
    $json = $Result | ConvertTo-Json -Depth 5
    $pending = Join-Path $Stage 'status.pending'
    Write-NewText $pending $json
    Invoke-RestoreCheckpoint $Checkpoint 'BeforeStatusPublish' ([pscustomobject]@{
        Stage = $Stage; StatusPath = $path; RunId = $Result.RunId
    })
    $null = Get-PlainDirectory $StatePath
    $null = Get-PlainDirectory $Stage
    $null = Get-PlainItem $pending
    $null = Get-PlainItem $path
    if ($existed) {
        [IO.File]::Replace($pending, $path, [NullString]::Value)
    } else {
        [IO.File]::Move($pending, $path)
    }
    $json
}

function Set-RestoreFailure($Result, [Exception]$Exception) {
    $Result.Status = 'Failed'
    $Result.StatusSaved = $false
    $failure = $Exception.GetBaseException()
    if ($failure.Data.Contains('BrowserCacheError')) {
        $Result.ErrorKind = $failure.Data['BrowserCacheError']
        $Result.Error = $failure.Message
        return
    }
    # I/O and parser exceptions can contain arbitrary paths or input. Emit a
    # stable phase-specific message and keep diagnostic output free of raw input.
    switch ($Result.Phase) {
        'Source'    { $Result.ErrorKind = 'SourceIO';    $Result.Error = 'The component source could not be read.' }
        'Integrity' { $Result.ErrorKind = 'IntegrityIO'; $Result.Error = 'The destination could not be verified.' }
        'Staging'   { $Result.ErrorKind = 'StagingIO';   $Result.Error = 'The component could not be staged.' }
        'Publish'   { $Result.ErrorKind = 'PublishIO';   $Result.Error = 'The component could not be published.' }
        'Recovery'  { $Result.ErrorKind = 'RecoveryIO';  $Result.Error = 'The staging area could not be opened.' }
        'Lock'      { $Result.ErrorKind = 'LockIO';      $Result.Error = 'The target lock could not be opened.' }
        default     { $Result.ErrorKind = 'RestoreIO';   $Result.Error = 'The restore could not start or finish.' }
    }
}

function Invoke-BrowserCacheRestore {
    param([string]$CodexHome, [scriptblock]$ReadPackages, [scriptblock]$Checkpoint)

    $ErrorActionPreference = 'Stop'
    $start = [DateTimeOffset]::Now
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $result = [ordered]@{
        RunId = [Guid]::NewGuid().ToString('N')
        CheckedAt = $start.ToString('o')
        StartedAt = $start.ToString('o')
        FinishedAt = $null
        DurationMs = 0
        Phase = 'Target'
        Trigger = 'Unknown'
        Status = 'Failed'
        StatusSaved = $false
        PackageVersion = $null
        BrowserVersion = $null
        CachePath = $null
        FileCount = 0
        HashChecked = 0
        InstalledFiles = 0
        RecoveredStages = 0
        RetainedStages = 0
        ErrorKind = $null
        Error = $null
        History = @()
    }
    $lock = $null
    $stage = $null
    $json = $null
    try {
        try {
            $targetRoot = Get-PlainDirectory $CodexHome
            $statePath = Get-PlainDirectory (Join-Path $targetRoot 'browser-deployment') -Create
            $result.Phase = 'Lock'
            $lockPath = Join-Path $statePath 'restore.lock'
            $lockEntry = Get-PlainItem $lockPath
            if ($lockEntry -and $lockEntry.PSIsContainer) { Stop-BrowserRestore 'Path' 'The lock path is occupied by a directory.' }
            try {
                $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            } catch [IO.IOException] {
                $win32Code = $_.Exception.GetBaseException().HResult -band 65535
                if ($win32Code -notin 32,33) { throw }
                $result.Status = 'Busy'
                $result.ErrorKind = 'Busy'
                $result.Error = 'Another restore holds the target lock.'
            }
            if ($lock) {
                $result.Phase = 'Recovery'
                $stagingRoot = Get-PlainDirectory (Join-Path $statePath 'staging') -Create
                foreach ($entry in Get-ChildItem -LiteralPath $stagingRoot -Force) {
                    if ($entry.PSIsContainer -and (Remove-OwnedStage $stagingRoot $entry.Name)) { $result.RecoveredStages++ }
                    else { $result.RetainedStages++ }
                }
                $stage = New-RunStage $stagingRoot $result.RunId
                Invoke-RestoreCheckpoint $Checkpoint 'LockAcquired' ([pscustomobject]@{ Stage = $stage; RunId = $result.RunId })
                Restore-BrowserCache -HomePath $targetRoot -Result $result -ReadPackages $ReadPackages -Stage $stage -Checkpoint $Checkpoint
            }
        } catch {
            Set-RestoreFailure $result $_.Exception
        }

        $result.FinishedAt = [DateTimeOffset]::Now.ToString('o')
        $result.DurationMs = $timer.ElapsedMilliseconds
        if ($stage) {
            try {
                $json = Save-RunStatus $statePath $stage $result $Checkpoint
            } catch {
                $result.Phase = 'Status'
                $result.Status = 'Failed'
                $result.StatusSaved = $false
                $result.ErrorKind = 'StatusIO'
                $result.Error = 'The current diagnostic could not be saved; use this run output.'
            }
        }
        if (!$json) { $json = $result | ConvertTo-Json -Depth 5 }
    } finally {
        if ($stage) { $null = Remove-OwnedStage $stagingRoot $result.RunId }
        if ($lock) { $lock.Dispose() }
    }
    $exitCode = switch ($result.Status) { 'Failed' { 1 }; 'Busy' { 2 }; default { 0 } }
    [pscustomobject]@{ Json = $json; Status = $result.Status; ExitCode = $exitCode }
}

function Invoke-CodexBrowserCacheRestore {
    param([string]$CodexHome)

    Invoke-BrowserCacheRestore -CodexHome $CodexHome -ReadPackages {
        Get-AppxPackage -Name 'OpenAI.Codex'
    }
}

Export-ModuleMember -Function Invoke-CodexBrowserCacheRestore
