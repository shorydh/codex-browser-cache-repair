function New-SampleScheduler([string]$CaseDirectory) {
    Assert-PlainAncestors $CaseDirectory
    $taskFile = Join-Path $CaseDirectory 'synthetic-task.json'
    {
        param([string]$Operation, [string]$Name, $Value, [bool]$Update)
        $current = if ([IO.File]::Exists($taskFile)) { [IO.File]::ReadAllText($taskFile) | ConvertFrom-Json }
        if ($Operation -eq 'Read') {
            if ($current -and $current.Name -ceq $Name) { return $current }
            return
        }
        if ($Operation -eq 'Register') {
            if ($Update -ne [bool]$current -or ($current -and $current.Name -cne $Name)) {
                throw 'Registration did not use the correct create/update mode.'
            }
            $current = $Value.PSObject.Copy()
            $current | Add-Member -NotePropertyName Name -NotePropertyValue $Name
            $current | Add-Member -NotePropertyName Enabled -NotePropertyValue $false
        } elseif (!$current -or $current.Name -cne $Name) {
            throw 'The named synthetic task is absent.'
        } elseif ($Operation -eq 'Enabled') {
            $current.Enabled = [bool]$Value
        } elseif ($Operation -eq 'Remove') {
            [IO.File]::Delete($taskFile)
            return
        }
        [IO.File]::WriteAllText($taskFile,($current | ConvertTo-Json -Depth 5))
    }.GetNewClosure()
}
