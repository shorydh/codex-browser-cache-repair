function Assert-Equal($Actual, $Expected, [string]$What) {
    if ($Actual -cne $Expected) { throw "$What - expected [$Expected], got [$Actual]." }
}

function Assert-PlainAncestors([string]$Path) {
    $current = $Path
    while ($current) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Test paths must not contain a reparse point: $current"
        }
        $current = [IO.Path]::GetDirectoryName($current)
    }
}

function Resolve-TestPaths([string]$Fixture, [string]$Run) {
    $fixtureFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Fixture)
    $runFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Run)
    $expectedFixture = Join-Path $PSScriptRoot 'fixtures\synthetic.json'
    $runName = [IO.Path]::GetFileName($runFullPath)
    if ($fixtureFullPath -ine $expectedFixture -or ![IO.File]::Exists($fixtureFullPath)) {
        throw 'Fixture must be tests\fixtures\synthetic.json in this project.'
    }
    if ([IO.Path]::GetDirectoryName($runFullPath) -ine $runParent -or
        $runName -notmatch '^[a-z0-9][a-z0-9_-]{0,62}\z') {
        throw 'Run directory must be a named child of the project .test-runs directory.'
    }
    Assert-PlainAncestors $fixtureFullPath
    Assert-PlainAncestors $runFullPath
    if (Get-Item -LiteralPath $runFullPath -Force -ErrorAction SilentlyContinue) {
        throw "Run directory already exists: $runFullPath"
    }
    [pscustomobject]@{ Fixture = $fixtureFullPath; Run = $runFullPath }
}

function New-TestDirectory([string]$Path) {
    # Create a fresh run or case directory without accepting an existing path.
    [void](New-Item -ItemType Directory -Path $Path -ErrorAction Stop)
    $Path
}

function Write-Utf8([string]$Path, [string]$Content) {
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

function New-Package($Data, [string]$Run, [string]$Version, [string]$BrowserVersion) {
    $metadata = [ordered]@{}
    foreach ($property in $Data.package.PSObject.Properties) { $metadata[$property.Name] = $property.Value }
    $metadata.Version = [version]$Version
    $metadata.PackageFullName = 'Synthetic.Codex_{0}_x64__sample' -f $metadata.Version
    $metadata.InstallLocation = New-TestDirectory (Join-Path $Run $metadata.PackageFullName)

    $source = Join-Path $metadata.InstallLocation 'app\resources\plugins\openai-bundled\plugins\browser'
    $manifestDir = Join-Path $source '.codex-plugin'
    [void][IO.Directory]::CreateDirectory($manifestDir)
    Write-Utf8 (Join-Path $manifestDir 'plugin.json') ([ordered]@{
        name = $Data.manifest.name
        version = $BrowserVersion
    } | ConvertTo-Json)

    foreach ($file in $Data.files) {
        $parts = @($file.path -split '/')
        if ($file.path -notmatch '^[a-z0-9_.-]+(?:/[a-z0-9_.-]+)*\z' -or
            @($parts | Where-Object { $_ -match '(\.$|^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$))' }).Count) {
            throw "Invalid relative fixture path: $($file.path)"
        }
        $path = Join-Path $source ($file.path.Replace('/', '\'))
        if ([IO.File]::Exists($path)) { throw "Duplicate fixture path: $($file.path)" }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        Write-Utf8 $path $file.content
    }
    [pscustomobject]@{ Metadata = [pscustomobject]$metadata; Source = $source }
}

function Get-FileSnapshot([string]$Path) {
    foreach ($item in Get-ChildItem -LiteralPath $Path -File -Recurse -Force | Sort-Object FullName) {
        [pscustomobject]@{
            Path = $item.FullName.Substring($Path.Length + 1).Replace('\', '/')
            SHA256 = (Get-FileHash -LiteralPath $item.FullName).Hash
            Bytes = $item.Length
            LastWriteUtc = $item.LastWriteTimeUtc.ToString('o')
        }
    }
}

function Assert-Components([string]$Source, [string]$Cache) {
    $expected = @(Get-FileSnapshot $Source | Select-Object Path, SHA256, Bytes)
    $actual = @(Get-FileSnapshot $Cache | Select-Object Path, SHA256, Bytes)
    Assert-Equal (ConvertTo-Json -InputObject $actual -Compress) (ConvertTo-Json -InputObject $expected -Compress) 'Published file set and bytes'
}

function Set-SnapshotTimes([string]$Cache) {
    foreach ($file in Get-ChildItem -LiteralPath $Cache -File -Recurse -Force) {
        [IO.File]::SetLastWriteTimeUtc($file.FullName, [DateTime]::new(2020, 1, 2, 3, 4, 5, [DateTimeKind]::Utc))
    }
}
