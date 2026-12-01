function Start-TestWorker($Case, [string]$Label, [string]$Action = 'Restore', [string]$Gate = '', [switch]$OtherTarget) {
    $workerScript = Join-Path $PSScriptRoot 'Invoke-TestWorker.ps1'
    $launch = [Diagnostics.ProcessStartInfo]::new()
    $launch.FileName = Join-Path $PSHOME 'powershell.exe'
    $launch.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}" -CaseDirectory "{1}" -Label {2} -Action {3}' -f
        $workerScript,$Case.Directory,$Label,$Action
    if ($Gate) { $launch.Arguments += " -Gate $Gate" }
    if ($OtherTarget) { $launch.Arguments += ' -OtherTarget' }
    $launch.WorkingDirectory = $Case.Directory
    $launch.UseShellExecute = $false
    if ($Case.PSObject.Properties['WorkerStartupProfile']) {
        # Keep Windows PowerShell startup files in the test run and outside the product guard.
        $launch.EnvironmentVariables['USERPROFILE'] = $Case.WorkerStartupProfile
        $launch.Arguments += ' -UseGuardProfile'
    }
    $launch.CreateNoWindow = $true
    $launch.RedirectStandardOutput = $true
    $launch.RedirectStandardError = $true
    $launch.StandardOutputEncoding = [Text.Encoding]::UTF8
    $launch.StandardErrorEncoding = [Text.Encoding]::UTF8
    $child = [Diagnostics.Process]::Start($launch)
    $work = [pscustomobject]@{
        Process = $child; ChildId = $child.Id; Program = $launch.FileName; Arguments = $launch.Arguments
        Started = [DateTimeOffset]::Now.ToString('o'); Label = $Label; Directory = $Case.Directory
        OutputTask = $child.StandardOutput.ReadToEndAsync(); ErrorTask = $child.StandardError.ReadToEndAsync()
        Final = $null
    }
    $children.Add($work)
    $work
}

function Complete-TestWorker($Work, [switch]$Interrupt) {
    if ($Work.Final) { return $Work.Final }
    $terminated = $false
    if ($Interrupt) {
        if ($Work.Process.HasExited) { throw "Cannot interrupt an exited worker: $($Work.Label)" }
        $Work.Process.Kill()
        $terminated = $true
    }
    if (!$Work.Process.WaitForExit(20000)) { throw "Worker timed out: $($Work.Label)" }
    $stdout = $Work.OutputTask.GetAwaiter().GetResult()
    $stderr = $Work.ErrorTask.GetAwaiter().GetResult()
    $payload = $null
    if ($stdout.TrimStart().StartsWith('{')) { $payload = $stdout | ConvertFrom-Json }
    $receipt = [pscustomobject]@{
        PID = $Work.ChildId; Program = $Work.Program; Arguments = $Work.Arguments; WorkingDirectory = $Work.Directory
        Label = $Work.Label; Started = $Work.Started; Finished = [DateTimeOffset]::Now.ToString('o')
        InterruptedByTest = $terminated; Exit = $Work.Process.ExitCode; Payload = $payload
    }
    $Work.Final = $receipt
    Write-Utf8 (Join-Path $Work.Directory ($Work.Label + '.stdout.txt')) $stdout
    Write-Utf8 (Join-Path $Work.Directory ($Work.Label + '.stderr.txt')) $stderr
    Write-Utf8 (Join-Path $Work.Directory ($Work.Label + '.process.json')) ($receipt | ConvertTo-Json -Depth 12)
    $receipt
}

function Wait-TestGate($Work, [string]$Expected) {
    $path = Join-Path $Work.Directory ($Work.Label + '.gate.json')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($path)) {
        if ($Work.Process.HasExited) {
            $done = Complete-TestWorker $Work
            throw "Worker $($Work.Label) exited $($done.Exit) before $Expected."
        }
        if ($timer.Elapsed.TotalSeconds -gt 15) { throw "Worker did not reach $Expected." }
        Start-Sleep -Milliseconds 30
    }
    if ($Work.Process.HasExited) { throw "Worker exited as $Expected was observed." }
    $gate = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    Assert-Equal $gate.PID $Work.ChildId 'Gate process ownership'
    Assert-Equal $gate.Checkpoint $Expected 'Checkpoint'
    $gate
}

function Release-TestGate($Work) {
    Write-Utf8 (Join-Path $Work.Directory ($Work.Label + '.release')) 'release'
}
