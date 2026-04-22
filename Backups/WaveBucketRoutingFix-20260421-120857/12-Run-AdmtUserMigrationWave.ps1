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

$admtCred = Import-Clixml -Path $config.CredentialFiles.AdmtAdmin
$workerLocalPath = Join-Path $node.ScriptRoot "12a-Run-AdmtUserMigrationOnAdmtServer.ps1"
Assert-PathExists -Path $workerLocalPath -Description "User ADMT worker script"

Write-SuiteLog -LogPath $logPath -Message "Preparing ADMT user wave $WaveId"

$remoteRunRoot = Join-Path $node.Admt.RemoteRunRoot $run.RunId
$remoteBatchRoot = Join-Path $remoteRunRoot "Batches"
$remoteWorkerScript = Join-Path $node.Admt.RemoteScriptRoot $node.Admt.WorkerScriptName
$remoteSummaryPath = Join-Path $remoteRunRoot "worker-summary.json"

$session = $null

try {
    $session = New-TrustedRemoteSession -ComputerName $config.AdmtServerIp -Credential $admtCred -LogPath $logPath

    Invoke-Command -Session $session -ArgumentList @(
        $node.Admt.RemoteScriptRoot,
        $remoteRunRoot,
        $remoteBatchRoot
    ) -ScriptBlock {
        param($ScriptRoot, $RunRoot, $BatchRoot)

        New-Item -Path $ScriptRoot -ItemType Directory -Force | Out-Null
        New-Item -Path $RunRoot -ItemType Directory -Force | Out-Null
        New-Item -Path $BatchRoot -ItemType Directory -Force | Out-Null
    } -ErrorAction Stop

    Invoke-Command -Session $session -ArgumentList @(
        $remoteSummaryPath,
        (Join-Path $remoteRunRoot "user-batch-outcomes.csv"),
        (Join-Path $remoteRunRoot "user-password-remediation.csv"),
        (Join-Path $remoteRunRoot "user-admt-stdout.log"),
        (Join-Path $remoteRunRoot "user-admt-stderr.log"),
        (Join-Path $remoteRunRoot "user-admt-events.csv"),
        (Join-Path $remoteRunRoot "user-worker-transcript.log"),
        $remoteBatchRoot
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

    $batchFiles = @(Get-ChildItem -Path $BatchFolderPath -File)
    foreach ($batchFile in $batchFiles) {
        Copy-Item -Path $batchFile.FullName -Destination (Join-Path $remoteBatchRoot $batchFile.Name) -ToSession $session -Force
    }

    $launcherPath = Join-Path $remoteRunRoot "launch-user-worker.cmd"

    Invoke-Command -Session $session -ArgumentList @(
        $launcherPath,
        $remoteWorkerScript,
        $run.RunId,
        $remoteBatchRoot,
        $config.SourceDomainFqdn,
        $config.TargetDomainFqdn,
        $config.SourcePesHostFqdn,
        $node.Admt.UserLandingOuCanonical,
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

        $exists = Invoke-Command -Session $session -ArgumentList $remoteSummaryPath -ScriptBlock {
            param($RemoteSummaryPath)
            Test-Path $RemoteSummaryPath
        } -ErrorAction Stop

        if ($exists) {
            break
        }
    }

    $exists = Invoke-Command -Session $session -ArgumentList $remoteSummaryPath -ScriptBlock {
        param($RemoteSummaryPath)
        Test-Path $RemoteSummaryPath
    } -ErrorAction Stop

    if (-not $exists) {
        throw "Timed out waiting for user ADMT worker summary."
    }

    $localResultRoot = Join-Path $node.ResultRoot ("UserAdmt-" + $run.RunId)
    New-Item -Path $localResultRoot -ItemType Directory -Force | Out-Null

    @(
        "worker-summary.json",
        "user-batch-outcomes.csv",
        "user-password-remediation.csv",
        "user-admt-stdout.log",
        "user-admt-stderr.log",
        "user-admt-events.csv"
    ) | ForEach-Object {
        $localPath = Join-Path $localResultRoot $_
        if (Test-Path $localPath) {
            Remove-Item -Path $localPath -Force -ErrorAction SilentlyContinue
        }
    }

    $artifactPairs = @(
        @{ Remote = $remoteSummaryPath; Local = (Join-Path $localResultRoot "worker-summary.json") },
        @{ Remote = (Join-Path $remoteRunRoot "user-batch-outcomes.csv"); Local = (Join-Path $localResultRoot "user-batch-outcomes.csv") },
        @{ Remote = (Join-Path $remoteRunRoot "user-password-remediation.csv"); Local = (Join-Path $localResultRoot "user-password-remediation.csv") },
        @{ Remote = (Join-Path $remoteRunRoot "user-admt-stdout.log"); Local = (Join-Path $localResultRoot "user-admt-stdout.log") },
        @{ Remote = (Join-Path $remoteRunRoot "user-admt-stderr.log"); Local = (Join-Path $localResultRoot "user-admt-stderr.log") },
        @{ Remote = (Join-Path $remoteRunRoot "user-admt-events.csv"); Local = (Join-Path $localResultRoot "user-admt-events.csv") }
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

    $outcomePath = Join-Path $localResultRoot "user-batch-outcomes.csv"
    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User ADMT results retrieved to $localResultRoot"

    if (Test-Path $outcomePath) {
        Import-Csv $outcomePath | Format-Table -AutoSize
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