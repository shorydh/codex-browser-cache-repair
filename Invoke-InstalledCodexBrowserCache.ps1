param([string]$CodexHome = (Split-Path -Parent $PSScriptRoot))

function Get-InstallItem([string]$Path) {
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch [System.Management.Automation.ItemNotFoundException] {
        return
    }
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'An installation path is a reparse point.'
    }
    $item
}

function Get-InstallDirectory([string]$Path, [switch]$Create) {
    $full = [IO.Path]::GetFullPath($Path)
    if ($full -notmatch '\A[a-z]:\\' -or $full.Substring(2).Contains(':')) {
        throw 'Installation requires a local drive path.'
    }
    $parents = [Collections.Generic.Stack[string]]::new()
    for ($part = $full; $part; $part = [IO.Path]::GetDirectoryName($part)) { $parents.Push($part) }
    while ($parents.Count) {
        $part = $parents.Pop()
        $item = Get-InstallItem $part
        if (!$item -and $Create) {
            [void][IO.Directory]::CreateDirectory($part)
            $item = Get-InstallItem $part
        }
        if (!$item -or !$item.PSIsContainer) { throw 'An expected ordinary installation directory is unavailable.' }
    }
    $item.FullName
}

function Read-InstallJson([string]$Path) {
    $item = Get-InstallItem $Path
    if (!$item -or $item.PSIsContainer -or $item.Length -gt 1048576) {
        throw 'An installation record is unavailable or too large.'
    }
    [IO.File]::ReadAllText($item.FullName) | ConvertFrom-Json
}

function Get-InstallFileHash([string]$Path) {
    $null = Get-InstallDirectory ([IO.Path]::GetDirectoryName($Path))
    $file = Get-InstallItem $Path
    if (!$file -or $file.PSIsContainer) { throw 'An installation file is missing or is a directory.' }
    (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
}

function Assert-InstallFileSet($Files, [string[]]$Names) {
    $list = @($Files)
    if ($list.Count -ne $Names.Count -or (Compare-Object @($list.Name) $Names -CaseSensitive)) {
        throw 'The installation file list is incomplete or contains unexpected names.'
    }
    foreach ($file in $list) {
        if ($file.Sha256 -isnot [string] -or $file.Sha256 -notmatch '\A[0-9a-f]{64}\z') {
            throw 'The installation file list has an invalid digest.'
        }
    }
}

function Get-InstallIdentity([string]$Target) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid + '|' + $Target.ToUpperInvariant())) }
    finally { $sha.Dispose() }
    $name = [BitConverter]::ToString($bytes, 0, 8).Replace('-', '')
    [pscustomobject]@{ Sid=$sid; TaskName=('CodexBrowserCacheRepair-' + $name); Target=$Target }
}

function Read-InstallLedger([string]$Directory, $Identity) {
    $state = Read-InstallJson (Join-Path $Directory 'install-state.json')
    if ($state.Protocol -cne 'CodexBrowserCache.Install.v1' -or $state.InstallId -notmatch '\A[0-9a-f]{32}\z' -or
        $state.Sid -ne $Identity.Sid -or $state.Target -ine $Identity.Target -or $state.TaskName -cne $Identity.TaskName) {
        throw 'Installation ownership cannot be verified.'
    }
    Assert-InstallFileSet $state.Bootstrap @('Start-CodexBrowserDeployment.js','Invoke-InstalledCodexBrowserCache.ps1')
    foreach ($release in $state.Releases) {
        if ($release.Slot -notmatch '\A[0-9a-f]{32}\z' -or $release.ManifestSha256 -notmatch '\A[0-9a-f]{64}\z' -or
            $release.Version -cnotmatch '\A[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?\z') {
            throw 'An installed release identity is invalid.'
        }
        Assert-InstallFileSet $release.Files @('Restore-CodexBrowserCache.ps1','CodexBrowserCache.psm1')
    }
    if ($state.Current -and @($state.Releases | Where-Object Slot -CEQ $state.Current).Count -ne 1) {
        throw 'The active release is absent from the ownership record.'
    }
    if ($state.Pending) {
        if ($state.Pending.Kind -cnotin 'Switch','Remove' -or $state.Pending.Enabled -isnot [bool]) {
            throw 'The installation transaction is invalid.'
        }
        if ($state.Pending.Kind -eq 'Switch' -and
            @($state.Releases | Where-Object Slot -CEQ $state.Pending.Next).Count -ne 1) {
            throw 'The pending release is absent from the ownership record.'
        }
    }
    $state
}

function Assert-InstalledFiles([string]$Directory, $Files) {
    $checked = Get-InstallDirectory $Directory
    foreach ($file in $Files) {
        if ((Get-InstallFileHash (Join-Path $checked $file.Name)) -ne $file.Sha256) {
            throw 'An installed file differs from its recorded digest.'
        }
    }
    $checked
}

if ($MyInvocation.InvocationName -eq '.') { return }

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$lease = $null
$code = 1
try {
    $install = Get-InstallDirectory $PSScriptRoot
    $target = Get-InstallDirectory $CodexHome
    if ([IO.Path]::GetDirectoryName($install) -ine $target -or [IO.Path]::GetFileName($install) -ine 'browser-deployment') {
        throw 'The installed entry must use its own Codex target.'
    }
    $lockPath = Join-Path $install 'install.lock'
    $lockEntry = Get-InstallItem $lockPath
    if (!$lockEntry -or $lockEntry.PSIsContainer) { throw 'The installation coordination file is missing.' }
    try {
        $lease = [IO.File]::Open($lockPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    } catch [IO.IOException] {
        if (($_.Exception.GetBaseException().HResult -band 65535) -notin 32,33) { throw }
    }
    if ($lease) {
        $ledger = Read-InstallLedger $install (Get-InstallIdentity $target)
        if ($ledger.Pending) {
            $code = 2
        } elseif (!$ledger.Current) {
            throw 'There is no active installed version.'
        } else {
            $null = Assert-InstalledFiles $install $ledger.Bootstrap
            $release = @($ledger.Releases | Where-Object Slot -CEQ $ledger.Current)[0]
            $slot = Join-Path $install ('releases\' + $release.Slot)
            $null = Assert-InstalledFiles $slot $release.Files
            & (Join-Path $slot 'Restore-CodexBrowserCache.ps1') -CodexHome $target
            $code = $LASTEXITCODE
        }
    } else { $code = 2 }
    if ($code -eq 2 -and (!$lease -or $ledger.Pending)) {
        [ordered]@{ Status='Busy'; ErrorKind='InstallationMaintenance' } | ConvertTo-Json -Compress
    }
} catch {
    [ordered]@{ Status='Failed'; ErrorKind='InstallationUnavailable' } | ConvertTo-Json -Compress
    $code = 1
} finally {
    if ($lease) { $lease.Dispose() }
}
exit $code
