param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,
    [string[]]$DataPaths = @("C:\MigrationValidation"),
    [string]$RunId = "",
    [string]$OutputRoot = "",
    [switch]$SkipExistingBackups
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Get-MigrationConfig -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config -RunId $RunId

if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $OutputRoot = $config.RollbackBackupRoot
}

New-Item -Path $OutputRoot -ItemType Directory -Force | Out-Null

$logPath = Join-Path $run.LogRoot "05-Backup-ComputerState.log"
Assert-PathExists -Path $config.CredentialFiles.LocalAdmin -Description "Local admin credential file"
Assert-PathExists -Path $ManifestPath -Description "Backup manifest"

$workerLocalPath = "C:\AD-MigrationSuite\Computer-Migration\Scripts\05a-Run-ComputerBackupWorker.ps1"
Assert-PathExists -Path $workerLocalPath -Description "Computer backup worker script"

$workstationAuth = Import-Clixml -Path $config.CredentialFiles.LocalAdmin
$manifest = @(Import-Csv $ManifestPath | Where-Object { $_.Enabled -eq "True" })
if (-not $manifest) {
    throw "No enabled machines found in manifest: $ManifestPath"
}

$lightweightBackupMode = [bool](Get-ConfigDefault -Config $config -Name "LightweightBackupMode" -Fallback $true)
$includeSmbMetadata = [bool](Get-ConfigDefault -Config $config -Name "IncludeSmbMetadataInBackup" -Fallback $false)
$includeRootAclSnapshot = [bool](Get-ConfigDefault -Config $config -Name "IncludeRootAclSnapshotInBackup" -Fallback $false)
$includeQueryUser = [bool](Get-ConfigDefault -Config $config -Name "IncludeQueryUserInBackup" -Fallback $false)
$includeNetShare = [bool](Get-ConfigDefault -Config $config -Name "IncludeNetShareInBackup" -Fallback $false)
$queryUserInformationalOnly = [bool](Get-ConfigDefault -Config $config -Name "QueryUserInformationalOnly" -Fallback $true)
$netShareInformationalOnly = [bool](Get-ConfigDefault -Config $config -Name "NetShareInformationalOnly" -Fallback $true)

function Write-BackupStep {
    param(
        [string]$ComputerName,
        [string]$IpAddress,
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR","SUCCESS")][string]$Level = "INFO"
    )

    Write-MigrationLog -LogPath $logPath -Level $Level -Message "[$ComputerName][$IpAddress] $Message"
}

$results = @()

foreach ($row in $manifest) {
    $computerName = $row.ComputerName
    $ipAddress = $row.IPAddress
    $zipPath = Join-Path $OutputRoot ("{0}-{1}.zip" -f $computerName, $run.RunId)
    $workerRoot = "C:\Temp\ADMT-ComputerBackup"
    $remoteRunRoot = Join-Path $workerRoot $run.RunId
    $remoteWorkerPath = Join-Path $workerRoot "05a-Run-ComputerBackupWorker.ps1"
    $remoteStatusPath = Join-Path $remoteRunRoot "backup-status.txt"
    $remoteResultPath = Join-Path $remoteRunRoot "backup-result.json"
    $remoteLogPath = Join-Path $remoteRunRoot "backup-worker.log"
    $remoteHeartbeatPath = Join-Path $remoteRunRoot "backup-heartbeat.txt"
    $remoteZipPath = Join-Path $remoteRunRoot ("{0}-{1}.zip" -f $computerName, $run.RunId)

    $session = $null
    $notes = @()
    $status = "Unknown"
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Starting backup"
    Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Backup mode: Lightweight=$lightweightBackupMode IncludeSmbMetadata=$includeSmbMetadata IncludeRootAclSnapshot=$includeRootAclSnapshot IncludeQueryUser=$includeQueryUser IncludeNetShare=$includeNetShare"

    try {
        if ($SkipExistingBackups -and (Test-Path $zipPath)) {
            $status = "SkippedExisting"
            $notes += "Backup zip already exists"
            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Skipping backup because existing zip was found"
        }
        else {
            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Opening remote session"
            $session = New-TrustedRemoteSession -ComputerName $ipAddress -Credential $workstationAuth -LogPath $logPath
            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Remote session opened"

            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Ensuring remote worker root exists"
            Invoke-Command -Session $session -ArgumentList @($workerRoot, $remoteRunRoot) -ScriptBlock {
                param(
                    [string]$WorkerRoot,
                    [string]$RunRoot
                )

                if (-not (Test-Path $WorkerRoot)) {
                    New-Item -Path $WorkerRoot -ItemType Directory -Force | Out-Null
                }

                if (-not (Test-Path $RunRoot)) {
                    New-Item -Path $RunRoot -ItemType Directory -Force | Out-Null
                }
            } -ErrorAction Stop

            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Copying backup worker script to endpoint"
            Copy-Item -ToSession $session -Path $workerLocalPath -Destination $remoteWorkerPath -Force

            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Launching backup worker locally on endpoint"
            Invoke-Command -Session $session -ArgumentList @(
                $remoteWorkerPath,
                $run.RunId,
                $DataPaths,
                $workerRoot,
                $lightweightBackupMode,
                $includeSmbMetadata,
                $includeRootAclSnapshot,
                $includeQueryUser,
                $includeNetShare,
                $queryUserInformationalOnly,
                $netShareInformationalOnly
            ) -ScriptBlock {
                param(
                    [string]$WorkerScriptPath,
                    [string]$RunId,
                    [string[]]$DataPaths,
                    [string]$WorkerRoot,
                    [bool]$LightweightBackupMode,
                    [bool]$IncludeSmbMetadata,
                    [bool]$IncludeRootAclSnapshot,
                    [bool]$IncludeQueryUser,
                    [bool]$IncludeNetShare,
                    [bool]$QueryUserInformationalOnly,
                    [bool]$NetShareInformationalOnly
                )

                $argumentList = @(
                    "-NoProfile",
                    "-ExecutionPolicy", "Bypass",
                    "-File", $WorkerScriptPath,
                    "-RunId", $RunId,
                    "-WorkerRoot", $WorkerRoot,
                    "-DataPaths"
                ) + $DataPaths

                if ($LightweightBackupMode) {
                    $argumentList += "-LightweightMode"
                }

                if ($IncludeSmbMetadata) {
                    $argumentList += "-IncludeSmbMetadata"
                }

                if ($IncludeRootAclSnapshot) {
                    $argumentList += "-IncludeRootAclSnapshot"
                }

                if ($IncludeQueryUser) {
                    $argumentList += "-IncludeQueryUser"
                }

                if ($IncludeNetShare) {
                    $argumentList += "-IncludeNetShare"
                }

                if ($QueryUserInformationalOnly) {
                    $argumentList += "-QueryUserInformationalOnly"
                }

                if ($NetShareInformationalOnly) {
                    $argumentList += "-NetShareInformationalOnly"
                }

                Start-Process -FilePath "powershell.exe" -ArgumentList $argumentList -WindowStyle Hidden | Out-Null
            } -ErrorAction Stop

            $maxAttempts = [int](Get-ConfigDefault -Config $config -Name "BackupWorkerMaxAttempts" -Fallback 24)
            $delaySeconds = [int](Get-ConfigDefault -Config $config -Name "BackupWorkerPollSeconds" -Fallback 10)
            $stallSeconds = [int](Get-ConfigDefault -Config $config -Name "BackupWorkerStallSeconds" -Fallback 90)
            $startGraceAttempts = [int](Get-ConfigDefault -Config $config -Name "BackupWorkerStartGraceAttempts" -Fallback 3)

            $completed = $false
            $failed = $false
            $lastHeartbeatUtc = $null
            $lastStatus = ""
            $lastTail = ""

            for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
                Start-Sleep -Seconds $delaySeconds

                $poll = Invoke-Command -Session $session -ArgumentList @(
                    $remoteStatusPath,
                    $remoteResultPath,
                    $remoteLogPath,
                    $remoteZipPath,
                    $remoteHeartbeatPath
                ) -ScriptBlock {
                    param(
                        [string]$StatusPath,
                        [string]$ResultPath,
                        [string]$LogPath,
                        [string]$ZipPath,
                        [string]$HeartbeatPath
                    )

                    $tail = @()
                    $heartbeat = ""

                    if (Test-Path $LogPath) {
                        $tail = @(Get-Content $LogPath -Tail 3)
                    }

                    if (Test-Path $HeartbeatPath) {
                        $heartbeat = (Get-Content $HeartbeatPath -Raw)
                    }

                    [pscustomobject]@{
                        StatusExists = (Test-Path $StatusPath)
                        Status = if (Test-Path $StatusPath) { Get-Content $StatusPath -Raw } else { "" }
                        ResultExists = (Test-Path $ResultPath)
                        LogExists = (Test-Path $LogPath)
                        ZipExists = (Test-Path $ZipPath)
                        HeartbeatExists = (Test-Path $HeartbeatPath)
                        HeartbeatUtc = $heartbeat
                        LogTail = $tail
                    }
                } -ErrorAction Stop

                $lastStatus = ([string]$poll.Status).Trim()
                $lastTail = if ($poll.LogTail) { ($poll.LogTail -join " | ") } else { "" }

                if ($poll.HeartbeatExists -and -not [string]::IsNullOrWhiteSpace($poll.HeartbeatUtc)) {
                    try {
                        $lastHeartbeatUtc = [datetime]::Parse(([string]$poll.HeartbeatUtc).Trim())
                    }
                    catch {
                    }
                }

                if (($attempt -eq 1) -or ($attempt % 3 -eq 0)) {
                    Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Backup worker status=$lastStatus attempt=$attempt/$maxAttempts tail=$lastTail"
                }

                if (-not $poll.StatusExists -and -not $poll.LogExists -and ($attempt -ge $startGraceAttempts)) {
                    throw "Backup worker did not start correctly. No status or log file was created on the endpoint."
                }

                if ($lastStatus -eq 'Completed') {
                    $completed = $true
                    break
                }

                if ($lastStatus -eq 'Failed') {
                    $failed = $true
                    break
                }

                if ($null -ne $lastHeartbeatUtc) {
                    $idleSeconds = ([datetime]::UtcNow - $lastHeartbeatUtc).TotalSeconds
                    if ($idleSeconds -ge $stallSeconds) {
                        throw "Backup worker appears stalled for $([math]::Round($idleSeconds,0)) seconds. LastTail=$lastTail"
                    }
                }
            }

            $localWorkerLog = Join-Path $OutputRoot ("{0}-{1}-worker.log" -f $computerName, $run.RunId)
            $localWorkerResult = Join-Path $OutputRoot ("{0}-{1}-worker-result.json" -f $computerName, $run.RunId)

            if (Invoke-Command -Session $session -ArgumentList @($remoteLogPath) -ScriptBlock { param($p) Test-Path $p } -ErrorAction SilentlyContinue) {
                Copy-Item -FromSession $session -Path $remoteLogPath -Destination $localWorkerLog -Force
            }

            if (Invoke-Command -Session $session -ArgumentList @($remoteResultPath) -ScriptBlock { param($p) Test-Path $p } -ErrorAction SilentlyContinue) {
                Copy-Item -FromSession $session -Path $remoteResultPath -Destination $localWorkerResult -Force
            }

            if (-not $completed -and -not $failed) {
                throw "Backup worker did not complete within the wait window. LastStatus=$lastStatus LastTail=$lastTail"
            }

            if ($failed) {
                if (-not (Test-Path $localWorkerResult)) {
                    throw "Backup worker failed and no result file was copied back."
                }

                $workerResult = Get-Content $localWorkerResult -Raw | ConvertFrom-Json
                throw "Backup worker failed at step '$($workerResult.LastStep)': $($workerResult.Error)"
            }

            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Backup worker completed successfully"

            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Copying backup zip to jump box"
            Copy-Item -FromSession $session -Path $remoteZipPath -Destination $zipPath -Force
            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Backup zip copied to $zipPath" -Level "SUCCESS"

            $status = "BackedUp"
            $notes += "Backup copied to $zipPath"

            if (Test-Path $localWorkerLog) {
                $notes += "Worker log copied to $localWorkerLog"
            }

            if (Test-Path $localWorkerResult) {
                $notes += "Worker result copied to $localWorkerResult"
            }
        }
    }
    catch {
        $status = "BackupFailed"
        $notes += $_.Exception.Message
        Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Backup failed: $($_.Exception.Message)" -Level "ERROR"
    }
    finally {
        $stopwatch.Stop()

        if ($session) {
            Write-BackupStep -ComputerName $computerName -IpAddress $ipAddress -Message "Closing remote session"
            Remove-PSSession -Session $session -ErrorAction SilentlyContinue
        }
    }

    $results += [pscustomobject]@{
        ComputerName = $computerName
        IPAddress = $ipAddress
        FinalStatus = $status
        DurationSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $OutputRoot ("Backup-ComputerState-{0}.csv" -f $run.RunId)
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
$results | Format-Table -AutoSize

$backupFailures = @($results | Where-Object { $_.FinalStatus -eq "BackupFailed" })
if ($backupFailures.Count -gt 0) {
    throw "Backup stage failed for $($backupFailures.Count) computer(s). Stopping workflow before migration."
}