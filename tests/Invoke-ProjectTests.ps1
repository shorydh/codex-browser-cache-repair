param(
    [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9][a-z0-9_-]{0,45}\z')][string]$RunName,
    [switch]$RedactedOutput
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'TestFixtures.ps1')

try {
    if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5 -or
        $PSVersionTable.PSVersion.Minor -ne 1) { throw 'Use Windows PowerShell 5.1.' }
    $project = [IO.Path]::GetDirectoryName($PSScriptRoot)
    $runParent = Join-Path $project '.test-runs'
    $fixture = Join-Path $PSScriptRoot 'fixtures\synthetic.json'
    $paths = Resolve-TestPaths $fixture (Join-Path $runParent ($RunName + '-command'))
    [void][IO.Directory]::CreateDirectory($runParent)
    $logs = New-TestDirectory $paths.Run
    $desktop = Join-Path $PSHOME 'powershell.exe'
    $results = [Collections.Generic.List[object]]::new()
    $exitCode = 0

    foreach ($suite in @(
        @{ Name='baseline'; Script='Invoke-Baseline.ps1'; Options=@() },
        @{ Name='d1'; Script='Invoke-Baseline.ps1'; Options=@('-DiagnoseEqualLengthChange') },
        @{ Name='runtime'; Script='Invoke-RuntimeTests.ps1'; Options=@() },
        @{ Name='lifecycle'; Script='Invoke-LifecycleTests.ps1'; Options=@() }
    )) {
        $scriptPath = Join-Path $PSScriptRoot $suite.Script
        $runDirectory = Join-Path $runParent ($RunName + '-' + $suite.Name)
        Assert-PlainAncestors $scriptPath
        $paramsForTest = @('-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','RemoteSigned','-File',
            $scriptPath,'-FixturePath',$fixture,'-RunDirectory',$runDirectory) + $suite.Options
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $savedErrorPreference = $ErrorActionPreference
        try {
            # Desktop PowerShell treats redirected native stderr as an error record.
            $ErrorActionPreference = 'Continue'
            $output = & $desktop @paramsForTest 2>&1
            $exitCode = $LASTEXITCODE
        } finally { $ErrorActionPreference = $savedErrorPreference }
        $timer.Stop()
        $lines = @($output | ForEach-Object { $_.ToString() })
        Write-Utf8 (Join-Path $logs ($suite.Name + '.txt')) ($lines -join [Environment]::NewLine)
        $state = if ($exitCode) { 'FAIL' } else { 'PASS' }
        $results.Add([ordered]@{
            Name=$suite.Name; Status=$state; Exit=$exitCode; WallSeconds=$timer.Elapsed.TotalSeconds
            Program=$desktop; Arguments=$paramsForTest
        })
        if ($RedactedOutput) {
            foreach ($line in $lines) {
                $item = [regex]::Match($line, '\A(B[1-7]|D1|SOURCE|C[3-8]-[a-z-]+|install-and-repeat|bundle-and-ownership-refusals|coordination-and-recovery|uninstall-preserves-and-retries) (PASS|FAIL)(?:\s|\z)')
                if ($item.Success) { Write-Host ($item.Groups[1].Value + ' ' + $item.Groups[2].Value) }
                if ($suite.Name -eq 'runtime' -and ($line -cmatch '\Aruntime-guard (?:setup|before-node|after-node|final|C[3-8]-[a-z-]+) appx=[0-9]+ codex=[0-9]+ documents=[0-9]+ appdata=[0-9]+ other=[0-9]+ startup=[0-9]+\z' -or
                    $line -cmatch '\Aruntime-checks cases=[0-9]+ failed=[0-9]+ guard-writes=[0-9]+\z' -or
                    $line -cmatch '\Aruntime-failure C[3-8]-[a-z-]+ reason=(?:worker-timeout|worker-exit|worker-output|other)\z')) {
                    Write-Host $line
                }
            }
        } else { $lines | Write-Host }
        Write-Host ("{0}: {1} (exit {2})" -f $suite.Name,$state,$exitCode)
        if ($exitCode) { break }
    }
    Write-Utf8 (Join-Path $logs 'results.json') ([ordered]@{
        PowerShell=$PSVersionTable.PSVersion.ToString(); FixtureSHA256=(Get-FileHash -LiteralPath $fixture).Hash
        Cases=@($results.ToArray()); Exit=$exitCode
    } | ConvertTo-Json -Depth 8)
    exit $exitCode
} catch {
    if ($RedactedOutput) { Write-Host 'project-tests: FAIL (exit 1)' }
    else { Write-Error $_ -ErrorAction Continue }
    exit 1
}
