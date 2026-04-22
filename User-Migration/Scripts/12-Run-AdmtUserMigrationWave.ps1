param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [Parameter(Mandatory)][string]$WaveId,
    [Parameter(Mandatory)][string]$BatchFolderPath,
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "12-Run-AdmtUserMigrationWave.log"

Assert-PathExists -Path $BatchFolderPath -Description "User batch folder"
Assert-PathExists -Path $config.CredentialFiles.AdmtAdmin -Description "ADMT credential"
Assert-PathExists -Path $node.InventoryFiles.Merged -Description "Merged user inventory"

$admtCred = Import-Clixml -Path $config.CredentialFiles.AdmtAdmin
$workerLocalPath = Join-Path $node.ScriptRoot "12a-Run-AdmtUserMigrationOnAdmtServer.ps1"
Assert-PathExists -Path $workerLocalPath -Description "User ADMT worker script"

Write-SuiteLog -LogPath $logPath -Message "Preparing ADMT user wave $WaveId"

$mergedRows = @(Import-Csv $node.InventoryFiles.Merged | Where-Object { $_.Wave -eq $WaveId })
$inventoryMap = @{}
foreach ($row in $mergedRows) {
    if ([string]::IsNullOrWhiteSpace($row.SamAccountName)) {
        continue
    }

    $inventoryMap[$row.SamAccountName.Trim().ToUpperInvariant()] = $row
}

$precheckMap = @{}
$precheckPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")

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

$batchFiles = @(Get-ChildItem -Path $BatchFolderPath -Filter "users-batch-*.txt" -File | Sort-Object Name)
if (-not $batchFiles) {
    throw "No user batch files found in $BatchFolderPath"
}

$bucketInputRoot = Join-Path $run.RunRoot ("UserWave-" + $WaveId + "-BucketInputs")
if (Test-Path $bucketInputRoot) {
    Remove-Item -Path $bucketInputRoot -Recurse -Force -ErrorAction SilentlyContinue
}
New-Item -Path $bucketInputRoot -ItemType Directory -Force | Out-Null

$bucketMap = @{}
$bucketOrder = New-Object System.Collections.Generic.List[string]
$defaultCanonical = [string]$node.Admt.UserLandingOuCanonical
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
    $localResultRoot = Join-Path $node.ResultRoot ("UserAdmt-" + $run.RunId)
    New-Item -Path $localResultRoot -ItemType Directory -Force | Out-Null

    @() | Export-Csv -Path (Join-Path $localResultRoot "user-batch-outcomes.csv") -NoTypeInformation -Encoding UTF8
    @() | Export-Csv -Path (Join-Path $localResultRoot "user-password-remediation.csv") -NoTypeInformation -Encoding UTF8

    [ordered]@{
        RunId = $run.RunId
        FinalStatus = "AdmtTranslated"
        FailedObjectCount = 0
        MissingObjectCount = 0
        RemediationFailedCount = 0
        OutcomeFile = (Join-Path $localResultRoot "user-batch-outcomes.csv")
        RemediationFile = (Join-Path $localResultRoot "user-password-remediation.csv")
        StdOutFile = (Join-Path $localResultRoot "user-admt-stdout.log")
        StdErrFile = (Join-Path $localResultRoot "user-admt-stderr.log")
        EventFile = (Join-Path $localResultRoot "user-admt-events.csv")
    } | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $localResultRoot "worker-summary.json") -Encoding UTF8

    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "No executable user rows remained after precheck filtering."
    return
}

$session = $null

try {
    $session = New-TrustedRemoteSession -ComputerName $config.AdmtServerIp -Credential $admtCred -LogPath $logPath

    $localResultRoot = Join-Path $node.ResultRoot ("UserAdmt-" + $run.RunId)
    New-Item -Path $localResultRoot -ItemType Directory -Force | Out-Null

    $combinedOutcomeRows = @()
    $combinedRemediationRows = @()
    $combinedStdOut = Join-Path $localResultRoot "user-admt-stdout.log"
    $combinedStdErr = Join-Path $localResultRoot "user-admt-stderr.log"
    $combinedEvents = Join-Path $localResultRoot "user-admt-events.csv"
    $combinedSummary = Join-Path $localResultRoot "worker-summary.json"
    $combinedOutcome = Join-Path $localResultRoot "user-batch-outcomes.csv"
    $combinedRemediation = Join-Path $localResultRoot "user-password-remediation.csv"

    @($combinedStdOut, $combinedStdErr, $combinedEvents, $combinedSummary, $combinedOutcome, $combinedRemediation) | ForEach-Object {
        if (Test-Path $_) {
            Remove-Item -Path $_ -Force -ErrorAction SilentlyContinue
        }
    }

    foreach ($landingCanonical in $bucketOrder) {
        $bucket = $bucketMap[$landingCanonical]
        $remoteWorkerScript = Join-Path $node.Admt.RemoteScriptRoot $node.Admt.WorkerScriptName
        $launcherPath = Join-Path $bucket.RemoteRunRoot "launch-user-worker.cmd"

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
            (Join-Path $bucket.RemoteRunRoot "user-batch-outcomes.csv"),
            (Join-Path $bucket.RemoteRunRoot "user-password-remediation.csv"),
            (Join-Path $bucket.RemoteRunRoot "user-admt-stdout.log"),
            (Join-Path $bucket.RemoteRunRoot "user-admt-stderr.log"),
            (Join-Path $bucket.RemoteRunRoot "user-admt-events.csv"),
            (Join-Path $bucket.RemoteRunRoot "user-worker-transcript.log"),
            $bucket.RemoteBatchRoot
        ) -ScriptBlock {
            param($SummaryPath, $OutcomePath, $RemediationPath, $StdOutPath, $StdErrPath, $EventsPath, $TranscriptPath, $BatchRoot)

            @($SummaryPath, $OutcomePath, $RemediationPath, $StdOutPath, $StdErrPath, $EventsPath, $TranscriptPath) | ForEach-Object {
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
            $config.SourcePesHostFqdn,
            $bucket.LandingCanonical,
            $config.SourceDomainControllerFqdn,
            $config.TargetDomainControllerFqdn
        ) -ScriptBlock {
            param($LauncherPath, $WorkerScript, $RunId, $RemoteBatchRoot, $SourceDomainFqdn, $TargetDomainFqdn, $SourcePesHostFqdn, $LandingOuCanonical, $SourceDc, $TargetDc)

$cmd = @"
@echo off
powershell.exe -ExecutionPolicy Bypass -File "$WorkerScript" -RunId "$RunId" -BatchFolderPath "$RemoteBatchRoot" -SourceDomainFqdn "$SourceDomainFqdn" -TargetDomainFqdn "$TargetDomainFqdn" -SourcePesHostFqdn "$SourcePesHostFqdn" -LandingOuCanonical "$LandingOuCanonical" -SourceDomainControllerFqdn "$SourceDc" -TargetDomainControllerFqdn "$TargetDc"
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
            $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 6)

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
            throw "Timed out waiting for user ADMT worker summary for landing target '$($bucket.LandingCanonical)'."
        }

        $bucketLocalRoot = Join-Path $localResultRoot $bucket.BucketId
        New-Item -Path $bucketLocalRoot -ItemType Directory -Force | Out-Null

        $artifactPairs = @(
            @{ Remote = $bucket.RemoteSummaryPath; Local = (Join-Path $bucketLocalRoot "worker-summary.json") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "user-batch-outcomes.csv"); Local = (Join-Path $bucketLocalRoot "user-batch-outcomes.csv") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "user-password-remediation.csv"); Local = (Join-Path $bucketLocalRoot "user-password-remediation.csv") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "user-admt-stdout.log"); Local = (Join-Path $bucketLocalRoot "user-admt-stdout.log") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "user-admt-stderr.log"); Local = (Join-Path $bucketLocalRoot "user-admt-stderr.log") },
            @{ Remote = (Join-Path $bucket.RemoteRunRoot "user-admt-events.csv"); Local = (Join-Path $bucketLocalRoot "user-admt-events.csv") }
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

        $bucketOutcomePath = Join-Path $bucketLocalRoot "user-batch-outcomes.csv"
        if (Test-Path $bucketOutcomePath) {
            $combinedOutcomeRows += @(Import-Csv $bucketOutcomePath)
        }

        $bucketRemediationPath = Join-Path $bucketLocalRoot "user-password-remediation.csv"
        if (Test-Path $bucketRemediationPath) {
            $combinedRemediationRows += @(Import-Csv $bucketRemediationPath)
        }

        foreach ($textName in @("user-admt-stdout.log","user-admt-stderr.log")) {
            $sourcePath = Join-Path $bucketLocalRoot $textName
            $targetPath = if ($textName -eq "user-admt-stdout.log") { $combinedStdOut } else { $combinedStdErr }

            if (Test-Path $sourcePath) {
                Add-Content -Path $targetPath -Value ("===== {0} | {1} =====" -f $bucket.BucketId, $bucket.LandingCanonical)
                Get-Content $sourcePath | Add-Content -Path $targetPath
            }
        }

        $bucketEventsPath = Join-Path $bucketLocalRoot "user-admt-events.csv"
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
    $combinedRemediationRows | Export-Csv -Path $combinedRemediation -NoTypeInformation -Encoding UTF8

    $failed = @($combinedOutcomeRows | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
    $missing = @($combinedOutcomeRows | Where-Object { $_.FinalStatus -eq "AdmtMissing" }).Count
    $remediationFailures = @($combinedRemediationRows | Where-Object { $_.FinalStatus -eq "RemediationFailed" }).Count

    $summary = [ordered]@{
        RunId = $run.RunId
        FinalStatus = if ($failed -eq 0 -and $missing -eq 0 -and $remediationFailures -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
        FailedObjectCount = $failed
        MissingObjectCount = $missing
        RemediationFailedCount = $remediationFailures
        OutcomeFile = $combinedOutcome
        RemediationFile = $combinedRemediation
        StdOutFile = $combinedStdOut
        StdErrFile = $combinedStdErr
        EventFile = $combinedEvents
    }

    $summary | ConvertTo-Json -Depth 6 | Set-Content -Path $combinedSummary -Encoding UTF8

    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User ADMT results retrieved to $localResultRoot"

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

