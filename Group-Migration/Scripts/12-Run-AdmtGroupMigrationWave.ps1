param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [Parameter(Mandatory)][string]$WaveId,
    [Parameter(Mandatory)][string]$BatchFolderPath,
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.GroupMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "12-Run-AdmtGroupMigrationWave.log"

Assert-PathExists -Path $BatchFolderPath -Description "Group batch folder"
Assert-PathExists -Path $config.CredentialFiles.AdmtAdmin -Description "ADMT credential"
Assert-PathExists -Path $node.InventoryFiles.Merged -Description "Merged group inventory"

$admtCred = Import-Clixml -Path $config.CredentialFiles.AdmtAdmin
$workerLocalPath = Join-Path $node.ScriptRoot "12a-Run-AdmtGroupMigrationOnAdmtServer.ps1"
Assert-PathExists -Path $workerLocalPath -Description "Group ADMT worker script"

Write-SuiteLog -LogPath $logPath -Message "Preparing ADMT group wave $WaveId"

$mergedRows = @(Import-Csv $node.InventoryFiles.Merged | Where-Object { $_.Wave -eq $WaveId })
$inventoryMap = @{}
foreach ($row in $mergedRows) {
    if ([string]::IsNullOrWhiteSpace($row.SamAccountName)) {
        continue
    }

    $inventoryMap[$row.SamAccountName.Trim().ToUpperInvariant()] = $row
}

$precheckMap = @{}
$precheckPath = Join-Path $node.ResultRoot ("GroupWave-PrecheckResults-" + $run.RunId + ".csv")

if (Test-Path $precheckPath) {
    foreach ($precheckRow in @(Import-Csv $precheckPath)) {
        if ([string]::IsNullOrWhiteSpace($precheckRow.SamAccountName)) {
            continue
        }

        $precheckMap[$precheckRow.SamAccountName.Trim().ToUpperInvariant()] = [pscustomobject]@{
            SamAccountName = $precheckRow.SamAccountName
            PrecheckStatus = $precheckRow.FinalStatus
            LandingOUCanonical = $precheckRow.LandingOUCanonical
        }
    }
}

$batchFiles = @(Get-ChildItem -Path $BatchFolderPath -Filter "groups-batch-*.txt" -File | Sort-Object Name)
if (-not $batchFiles) {
    throw "No group batch files found in $BatchFolderPath"
}

$bucketInputRoot = Join-Path $run.RunRoot ("GroupWave-" + $WaveId + "-BucketInputs")
if (Test-Path $bucketInputRoot) {
    Remove-Item -Path $bucketInputRoot -Recurse -Force -ErrorAction SilentlyContinue
}
New-Item -Path $bucketInputRoot -ItemType Directory -Force | Out-Null

$bucketMap = @{}
$bucketOrder = New-Object System.Collections.Generic.List[string]
$defaultCanonical = [string]$node.Admt.GroupLandingOuCanonical
$bucketIndex = 0

foreach ($batchFile in $batchFiles) {
    $members = @(Get-Content $batchFile.FullName | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
    $membersByCanonical = @{}

    foreach ($sam in $members) {
        $key = $sam.Trim().ToUpperInvariant()
        $row = $null
        if ($inventoryMap.ContainsKey($key)) {
            $row = $inventoryMap[$key]
        }

        $effectivePrecheck = $null
        if ($precheckMap.ContainsKey($key)) {
            $effectivePrecheck = $precheckMap[$key]
        }

        if ($null -ne $effectivePrecheck -and $effectivePrecheck.PrecheckStatus -eq "PrecheckSkipped") {
            continue
        }

        $landingCanonical = $defaultCanonical
        if ($null -ne $effectivePrecheck -and (Test-MeaningfulValue -Value $effectivePrecheck.LandingOUCanonical)) {
            $landingCanonical = [string]$effectivePrecheck.LandingOUCanonical
        }
        elseif ($null -ne $row -and (Test-MeaningfulValue -Value $row.LandingOUCanonical)) {
            $landingCanonical = [string]$row.LandingOUCanonical
        }

        if (-not $membersByCanonical.ContainsKey($landingCanonical)) {
            $membersByCanonical[$landingCanonical] = New-Object System.Collections.Generic.List[string]
        }

        $membersByCanonical[$landingCanonical].Add($sam)
    }

    foreach ($landingCanonical in $membersByCanonical.Keys) {
        if (-not $bucketMap.ContainsKey($landingCanonical)) {
            $bucketIndex++
            $bucketId = ("bucket-{0:D3}" -f $bucketIndex)
            $localBucketFolder = Join-Path $bucketInputRoot $bucketId
            New-Item -Path $localBucketFolder -ItemType Directory -Force | Out-Null

            $bucketMap[$landingCanonical] = [pscustomobject]@{
                BucketId = $bucketId
                LandingCanonical = $landingCanonical
                LocalFolder = $localBucketFolder
                RemoteRunRoot = Join-Path $node.Admt.RemoteRunRoot ($run.RunId + "-" + $bucketId)
                RemoteBatchRoot = Join-Path (Join-Path $node.Admt.RemoteRunRoot ($run.RunId + "-" + $bucketId)) "Batches"
                RemoteSummaryPath = Join-Path (Join-Path $node.Admt.RemoteRunRoot ($run.RunId + "-" + $bucketId)) "worker-summary.json"
            }

            $bucketOrder.Add($landingCanonical) | Out-Null
        }

                $targetFileName = $batchFile.Name
        if ($landingCanonical -ne $defaultCanonical) {
            $targetFileName = ([System.IO.Path]::GetFileNameWithoutExtension($batchFile.Name) + "-isolated.txt")
        }

        $targetFile = Join-Path $bucketMap[$landingCanonical].LocalFolder $targetFileName
        $membersByCanonical[$landingCanonical] | Set-Content -Path $targetFile -Encoding UTF8
    }
}

if ($bucketOrder.Count -eq 0) {
    $localResultRoot = Join-Path $node.ResultRoot ("GroupAdmt-" + $run.RunId)
    New-Item -Path $localResultRoot -ItemType Directory -Force | Out-Null

    @() | Export-Csv -Path (Join-Path $localResultRoot "group-batch-outcomes.csv") -NoTypeInformation -Encoding UTF8
    [ordered]@{
        RunId = $run.RunId
        FinalStatus = "AdmtTranslated"
        FailedObjectCount = 0
        MissingObjectCount = 0
        OutcomeFile = (Join-Path $localResultRoot "group-batch-outcomes.csv")
        StdOutFile = (Join-Path $localResultRoot "group-admt-stdout.log")
        StdErrFile = (Join-Path $localResultRoot "group-admt-stderr.log")
        EventFile = (Join-Path $localResultRoot "group-admt-events.csv")
    } | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $localResultRoot "worker-summary.json") -Encoding UTF8

    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "No executable group rows remained after precheck filtering."
    return
}

$session = $null

try {
    $session = New-TrustedRemoteSession -ComputerName $config.AdmtServerIp -Credential $admtCred -LogPath $logPath

    $localResultRoot = Join-Path $node.ResultRoot ("GroupAdmt-" + $run.RunId)
    New-Item -Path $localResultRoot -ItemType Directory -Force | Out-Null

    $combinedOutcomeRows = @()
    $combinedStdOut = Join-Path $localResultRoot "group-admt-stdout.log"
    $combinedStdErr = Join-Path $localResultRoot "group-admt-stderr.log"
    $combinedEvents = Join-Path $localResultRoot "group-admt-events.csv"
    $combinedSummary = Join-Path $localResultRoot "worker-summary.json"
    $combinedOutcome = Join-Path $localResultRoot "group-batch-outcomes.csv"

    @($combinedStdOut, $combinedStdErr, $combinedEvents, $combinedSummary, $combinedOutcome) | ForEach-Object {
        if (Test-Path $_) {
            Remove-Item -Path $_ -Force -ErrorAction SilentlyContinue
        }
    }

    foreach ($landingCanonical in $bucketOrder) {
        $bucket = $bucketMap[$landingCanonical]
        $remoteWorkerScript = Join-Path $node.Admt.RemoteScriptRoot $node.Admt.WorkerScriptName
        $launcherPath = Join-Path $bucket.RemoteRunRoot "launch-group-worker.cmd"

        Invoke-Command -Session $session -ArgumentList @(
            $node.Admt.RemoteScriptRoot,
            $bucket.RemoteRunRoot,
            $bucket.RemoteBatchRoot
        ) -ScriptBlock {
            param($ScriptRoot, $RunRoot, $BatchRoot)

            New-Item -Path $ScriptRoot -ItemType Directory -Force | Out-Null
            New-Item -Path $RunRoot -ItemType Directory -Force | Out-Null
            New-Item -Path $BatchRoot -ItemType Directory -Force | Out-Null
        } -ErrorAction Stop

        Invoke-Command -Session $session -ArgumentList @(
            $bucket.RemoteSummaryPath,
            (Join-Path $bucket.RemoteRunRoot "group-batch-outcomes.csv"),
            (Join-Path $bucket.RemoteRunRoot "group-admt-stdout.log"),
            (Join-Path $bucket.RemoteRunRoot "group-admt-stderr.log"),
            (Join-Path $bucket.RemoteRunRoot "group-admt-events.csv"),
            (Join-Path $bucket.RemoteRunRoot "group-worker-transcript.log"),
            $bucket.RemoteBatchRoot
        ) -ScriptBlock {
            param($SummaryPath, $OutcomePath, $StdOutPath, $StdErrPath, $EventsPath, $TranscriptPath, $BatchRoot)

            @($SummaryPath, $OutcomePath, $StdOutPath, $StdErrPath, $EventsPath, $TranscriptPath) | ForEach-Object {
                if (Test-Path $_) {
                    Remove-Item -Path $_ -Force -ErrorAction SilentlyContinue
                }
            }

            if (Test-Path $BatchRoot) {
                Get-ChildItem -Path $BatchRoot -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            }
        } -ErrorAction Stop

        Copy-Item -Path $workerLocalPath -Destination $remoteWorkerScript -ToSession $session -Force

        $bucketBatchFiles = @(Get-ChildItem -Path $bucket.LocalFolder -File | Sort-Object Name)
        foreach ($bucketBatchFile in $bucketBatchFiles) {
            Copy-Item -Path $bucketBatchFile.FullName -Destination (Join-Path $bucket.RemoteBatchRoot $bucketBatchFile.Name) -ToSession $session -Force
        }

        Invoke-Command -Session $session -ArgumentList @(
            $launcherPath,
            $remoteWorkerScript,
            $run.RunId,
            $bucket.RemoteBatchRoot,
            $config.SourceDomainFqdn,
            $config.TargetDomainFqdn,
            $bucket.LandingCanonical,
            $config.SourceDomainControllerFqdn,
            $config.TargetDomainControllerFqdn
        ) -ScriptBlock {
            param($LauncherPath, $WorkerScript, $RunId, $RemoteBatchRoot, $SourceDomainFqdn, $TargetDomainFqdn, $LandingOuCanonical, $SourceDc, $TargetDc)

$cmd = @"
@echo off
powershell.exe -ExecutionPolicy Bypass -File "$WorkerScript" -RunId "$RunId" -BatchFolderPath "$RemoteBatchRoot" -SourceDomainFqdn "$SourceDomainFqdn" -TargetDomainFqdn "$TargetDomainFqdn" -LandingOuCanonical "$LandingOuCanonical" -SourceDomainControllerFqdn "$SourceDc" -TargetDomainControllerFqdn "$TargetDc"
exit /b %errorlevel%
"@
            Set-Content -Path $LauncherPath -Value $cmd -Encoding ASCII
        } -ErrorAction Stop

        Invoke-Command -Session $session -ArgumentList @(
            $node.Admt.ScheduledTaskName,
            $launcherPath,
            $admtCred
        ) -ScriptBlock {
            param($TaskName, $LauncherPath, [pscredential]$TaskCredential)

            try {
                Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
            }
            catch {
            }

            $taskUser = $TaskCredential.UserName
            if ([string]::IsNullOrWhiteSpace($taskUser)) {
                $net = $TaskCredential.GetNetworkCredential()
                $taskUser = "$($net.Domain)\$($net.UserName)"
            }

            $taskPassword = $TaskCredential.GetNetworkCredential().Password

            $action = New-ScheduledTaskAction -Execute $LauncherPath
            $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(2))
            $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 4)

            Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -User $taskUser -Password $taskPassword -RunLevel Highest -Settings $settings -Force | Out-Null
            Start-ScheduledTask -TaskName $TaskName
        } -ErrorAction Stop

        $deadline = (Get-Date).AddMinutes([int]$config.Defaults.TaskTimeoutMinutes)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds ([int]$config.Defaults.AdmtHeartbeatSeconds)

            $exists = Invoke-Command -Session $session -ArgumentList $bucket.RemoteSummaryPath -ScriptBlock {
                param($RemoteSummaryPath)
                Test-Path $RemoteSummaryPath
            } -ErrorAction Stop

            if ($exists) {
                break
            }
        }

        $exists = Invoke-Command -Session $session -ArgumentList $bucket.RemoteSummaryPath -ScriptBlock {
            param($RemoteSummaryPath)
            Test-Path $RemoteSummaryPath
        } -ErrorAction Stop

        if (-not $exists) {
            throw "Timed out waiting for group ADMT worker summary for landing target '$($bucket.LandingCanonical)'."
        }

        $bucketLocalRoot = Join-Path $localResultRoot $bucket.BucketId
        New-Item -Path $bucketLocalRoot -ItemType Directory -Force | Out-Null

        $artifactPairs = @(
            @{ Remote = $bucket.RemoteSummaryPath; Local = (Join-Path $bucketLocalRoot "worker-summary.json") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "group-batch-outcomes.csv"); Local = (Join-Path $bucketLocalRoot "group-batch-outcomes.csv") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "group-admt-stdout.log"); Local = (Join-Path $bucketLocalRoot "group-admt-stdout.log") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "group-admt-stderr.log"); Local = (Join-Path $bucketLocalRoot "group-admt-stderr.log") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "group-admt-events.csv"); Local = (Join-Path $bucketLocalRoot "group-admt-events.csv") }
        )

        foreach ($pair in $artifactPairs) {
            try {
                Copy-Item -Path $pair.Remote -Destination $pair.Local -FromSession $session -Force -ErrorAction Stop
            }
            catch {
                try {
                    $content = Invoke-Command -Session $session -ArgumentList $pair.Remote -ScriptBlock {
                        param($Path)
                        if (Test-Path $Path) { Get-Content -Path $Path -Raw } else { "" }
                    } -ErrorAction Stop

                    Set-Content -Path $pair.Local -Value $content -Encoding UTF8
                }
                catch {
                }
            }
        }

        $bucketOutcomePath = Join-Path $bucketLocalRoot "group-batch-outcomes.csv"
        if (Test-Path $bucketOutcomePath) {
            $combinedOutcomeRows += @(Import-Csv $bucketOutcomePath)
        }

        foreach ($textName in @("group-admt-stdout.log","group-admt-stderr.log")) {
            $sourcePath = Join-Path $bucketLocalRoot $textName
            $targetPath = if ($textName -eq "group-admt-stdout.log") { $combinedStdOut } else { $combinedStdErr }

            if (Test-Path $sourcePath) {
                Add-Content -Path $targetPath -Value ("===== {0} | {1} =====" -f $bucket.BucketId, $bucket.LandingCanonical)
                Get-Content $sourcePath | Add-Content -Path $targetPath
            }
        }

        $bucketEventsPath = Join-Path $bucketLocalRoot "group-admt-events.csv"
        if (Test-Path $bucketEventsPath) {
            $eventRows = @(Import-Csv $bucketEventsPath)
            if ($eventRows.Count -gt 0) {
                if (-not (Test-Path $combinedEvents)) {
                    $eventRows | Export-Csv -Path $combinedEvents -NoTypeInformation -Encoding UTF8
                }
                else {
                    $eventRows | Export-Csv -Path $combinedEvents -NoTypeInformation -Encoding UTF8 -Append
                }
            }
        }
    }

    $combinedOutcomeRows | Export-Csv -Path $combinedOutcome -NoTypeInformation -Encoding UTF8

    $failed = @($combinedOutcomeRows | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
    $missing = @($combinedOutcomeRows | Where-Object { $_.FinalStatus -eq "AdmtMissing" }).Count

    $summary = [ordered]@{
        RunId = $run.RunId
        FinalStatus = if ($failed -eq 0 -and $missing -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
        FailedObjectCount = $failed
        MissingObjectCount = $missing
        OutcomeFile = $combinedOutcome
        StdOutFile = $combinedStdOut
        StdErrFile = $combinedStdErr
        EventFile = $combinedEvents
    }

    $summary | ConvertTo-Json -Depth 6 | Set-Content -Path $combinedSummary -Encoding UTF8

    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group ADMT results retrieved to $localResultRoot"

    if (Test-Path $combinedOutcome) {
        Import-Csv $combinedOutcome | Format-Table -AutoSize
    }
    else {
        [pscustomobject]@{
            WaveId = $WaveId
            FinalStatus = "Unknown"
            Notes = "See $localResultRoot"
        } | Format-Table -AutoSize
    }
}
finally {
    if ($session) {
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
    }
}

