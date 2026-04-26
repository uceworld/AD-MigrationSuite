param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [string]$ReadyListPath = "",
    [string]$MigrationManifestPath = "",
    [string[]]$ComputerNames = @(),
    [string]$RunId = "",
    [switch]$SkipSessionLogoff
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Get-MigrationConfig -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config -RunId $RunId
$logPath = Join-Path $run.LogRoot "06-Run-AdmtSecurityTranslationBulk.log"

Assert-PathExists -Path $config.CredentialFiles.TargetJoin -Description "Target join credential file"
Assert-PathExists -Path $config.AdmtWorkerScriptLocalPath -Description "ADMT worker script"

$workstationAuth = Import-Clixml -Path $config.CredentialFiles.TargetJoin
$admtServerAuth = Import-Clixml -Path $config.CredentialFiles.TargetJoin

$enableAdmtReadinessPrecheck = [bool](Get-ConfigDefault -Config $config -Name "EnableAdmtReadinessPrecheck" -Fallback $true)
$admtReadinessPorts = @(Get-ConfigDefault -Config $config -Name "AdmtReadinessPorts" -Fallback @(135, 445))
$admtHeartbeatSeconds = [int](Get-ConfigDefault -Config $config -Name "AdmtHeartbeatSeconds" -Fallback 60)

function Write-AdmtStageLog {
    param(
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR","SUCCESS")]
        [string]$Level = "INFO"
    )

    Write-MigrationLog -LogPath $logPath -Message $Message -Level $Level
}

function Get-PlainContentFromRemotePath {
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Runspaces.PSSession]$Session,

        [Parameter(Mandatory)]
        [string]$RemotePath
    )

    Invoke-Command -Session $Session -ArgumentList $RemotePath -ScriptBlock {
        param($Path)

        if (-not (Test-Path $Path)) {
            throw "Remote artifact not found: $Path"
        }

        Get-Content -Path $Path -Raw
    } -ErrorAction Stop
}

function Convert-ToSafeText {
    param(
        [AllowNull()]$Value
    )

    if ($null -eq $Value) {
        return ""
    }

    return [string]$Value
}

function Convert-ToSafeTextArray {
    param(
        [AllowNull()]$Values
    )

    $result = New-Object System.Collections.Generic.List[string]

    if ($null -eq $Values) {
        return @()
    }

    foreach ($item in @($Values)) {
        if ($null -eq $item) {
            $result.Add("")
        }
        else {
            $result.Add([string]$item)
        }
    }

    return @($result)
}

function Get-PerComputerRelevantText {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string]$TargetDomainFqdn,
        [AllowNull()]$TextParts,
        [int]$ComputerCount = 1
    )

    $safeParts = Convert-ToSafeTextArray -Values $TextParts

    if ($ComputerCount -eq 1) {
        return (($safeParts | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`r`n")
    }

    $fqdn = "$ComputerName.$TargetDomainFqdn"
    $lines = @()

    foreach ($text in $safeParts) {
        if ([string]::IsNullOrWhiteSpace($text)) {
            continue
        }

        foreach ($line in ($text -split "`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }

            if ($line -match [regex]::Escape($fqdn) -or $line -match "(?i)\b$([regex]::Escape($ComputerName))\b") {
                $lines += $line.Trim()
            }
        }
    }

    return (($lines | Select-Object -Unique) -join "`r`n")
}

function Get-MachineAdmtOutcomeClassification {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string]$TargetDomainFqdn,
        [AllowEmptyString()][AllowNull()][string]$ReplaceStdOut = "",
        [AllowEmptyString()][AllowNull()][string]$ReplaceStdErr = "",
        [AllowEmptyString()][AllowNull()][string]$UserRightsStdOut = "",
        [AllowEmptyString()][AllowNull()][string]$UserRightsStdErr = "",
        [AllowNull()][string[]]$MigrationLogs = @(),
        [int]$ReplaceExitCode = 0,
        [int]$UserRightsExitCode = 0,
        [int]$ComputerCount = 1
    )

    $allTextParts = @(
        Convert-ToSafeText -Value $ReplaceStdOut
        Convert-ToSafeText -Value $ReplaceStdErr
        Convert-ToSafeText -Value $UserRightsStdOut
        Convert-ToSafeText -Value $UserRightsStdErr
    ) + (Convert-ToSafeTextArray -Values $MigrationLogs)

    $text = Get-PerComputerRelevantText -ComputerName $ComputerName -TargetDomainFqdn $TargetDomainFqdn -TextParts $allTextParts -ComputerCount $ComputerCount
    $notes = @()

    $strongFailurePatterns = @(
        "Pre-check Status='Failed'",
        "Agent-based operations completed with errors",
        "Not Started",
        "ERR:7666",
        "ERR2:7666",
        "RPC server is unavailable",
        "Unable to access server service on the machine",
        "ERR2:7401"
    )

    $warningPatterns = @(
        "completed with warnings or errors",
        "ERR:",
        "ERR2:",
        "WRN:",
        "Warning",
        "Completed with Errors"
    )

    $hasStrongFailure = $false
    foreach ($pattern in $strongFailurePatterns) {
        if ($text -match [regex]::Escape($pattern)) {
            $hasStrongFailure = $true
            $notes += "Detected strong failure signal: $pattern"
        }
    }

    $hasWarnings = $false
    foreach ($pattern in $warningPatterns) {
        if ($text -match [regex]::Escape($pattern)) {
            $hasWarnings = $true
            $notes += "Detected warning/error text: $pattern"
        }
    }

    if ($ReplaceExitCode -ne 0) {
        $hasStrongFailure = $true
        $notes += "Replace pass exit code was $ReplaceExitCode"
    }

    if ($UserRightsExitCode -ne 0) {
        $hasStrongFailure = $true
        $notes += "User-rights pass exit code was $UserRightsExitCode"
    }

    if ($hasStrongFailure) {
        return [pscustomobject]@{
            FinalStatus = "AdmtFailed"
            Notes = ($notes | Select-Object -Unique) -join "; "
        }
    }

    if ($hasWarnings) {
        return [pscustomobject]@{
            FinalStatus = "AdmtTranslatedWithWarnings"
            Notes = ($notes | Select-Object -Unique) -join "; "
        }
    }

    return [pscustomobject]@{
        FinalStatus = "AdmtTranslated"
        Notes = "ADMT evidence was clean"
    }
}

function Test-AdmtEndpointReadinessFromAdmtServer {
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string]$IpAddress,
        [Parameter(Mandatory)][string]$TargetDomainFqdn,
        [Parameter(Mandatory)][int[]]$Ports,
        [Parameter(Mandatory)][pscredential]$TargetCredential
    )

    $fqdn = "$ComputerName.$TargetDomainFqdn"

    Invoke-Command -ComputerName $config.AdmtServerIp -Credential $admtServerAuth -ArgumentList @(
        $fqdn,
        $IpAddress,
        $Ports,
        $TargetCredential
    ) -ScriptBlock {
        param(
            [string]$TargetFqdn,
            [string]$TargetIpAddress,
            [int[]]$Ports,
            [pscredential]$TargetCredential
        )

        $notes = @()
        $dnsOk = $false

        try {
            Resolve-DnsName -Name $TargetFqdn -ErrorAction Stop | Out-Null
            $dnsOk = $true
        }
        catch {
            $notes += "DNS resolution from ADMT server failed: $($_.Exception.Message)"
        }

        $portResults = @()
        foreach ($port in $Ports) {
            try {
                $tnc = Test-NetConnection -ComputerName $TargetIpAddress -Port $port -WarningAction SilentlyContinue
                $ok = [bool]$tnc.TcpTestSucceeded
                if (-not $ok) {
                    $notes += "Port $port from ADMT server to $TargetIpAddress failed"
                }

                $portResults += [pscustomobject]@{
                    Port = $port
                    Success = $ok
                }
            }
            catch {
                $notes += "Port $port test failed: $($_.Exception.Message)"
                $portResults += [pscustomobject]@{
                    Port = $port
                    Success = $false
                }
            }
        }

        $adminShareOk = $false
        $driveName = "ADMTCHECK"

        try {
            if (Get-PSDrive -Name $driveName -ErrorAction SilentlyContinue) {
                Remove-PSDrive -Name $driveName -Force -ErrorAction SilentlyContinue
            }

            New-PSDrive -Name $driveName -PSProvider FileSystem -Root "\\$TargetIpAddress\ADMIN$" -Credential $TargetCredential -ErrorAction Stop | Out-Null
            $adminShareOk = Test-Path "$($driveName):\" -ErrorAction Stop

            if (-not $adminShareOk) {
                $notes += "ADMIN$ share access from ADMT server failed"
            }
        }
        catch {
            $notes += "ADMIN$ share check failed: $($_.Exception.Message)"
        }
        finally {
            if (Get-PSDrive -Name $driveName -ErrorAction SilentlyContinue) {
                Remove-PSDrive -Name $driveName -Force -ErrorAction SilentlyContinue
            }
        }

        [pscustomobject]@{
            TargetFqdn = $TargetFqdn
            DnsOk = $dnsOk
            AdminShareOk = $adminShareOk
            Ports = $portResults
            Notes = ($notes -join "; ")
            Ready = ($dnsOk -and $adminShareOk -and @($portResults | Where-Object { -not $_.Success }).Count -eq 0)
        }
    } -ErrorAction Stop
}

function Get-ArtifactTextValue {
    param(
        [Parameter(Mandatory)][hashtable]$ArtifactContents,
        [Parameter(Mandatory)][string]$Key
    )

    if ($ArtifactContents.ContainsKey($Key)) {
        return Convert-ToSafeText -Value $ArtifactContents[$Key]
    }

    return ""
}

if (-not $ComputerNames -or $ComputerNames.Count -eq 0) {
    if ($ReadyListPath -and (Test-Path $ReadyListPath)) {
        $ComputerNames = @(Get-Content $ReadyListPath | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
    }
    elseif ($MigrationManifestPath -and (Test-Path $MigrationManifestPath)) {
        $ComputerNames = @((Import-Csv $MigrationManifestPath | Where-Object { $_.Enabled -eq "True" }).ComputerName)
    }
    else {
        throw "No computer list supplied and no usable ReadyListPath or MigrationManifestPath found."
    }
}

if (-not $ComputerNames -or $ComputerNames.Count -eq 0) {
    throw "No computer names available for translation."
}

$manifestMap = @{}
if ($MigrationManifestPath -and (Test-Path $MigrationManifestPath)) {
    foreach ($row in (Import-Csv $MigrationManifestPath | Where-Object { $_.Enabled -eq "True" })) {
        $manifestMap[$row.ComputerName] = $row.IPAddress
    }
}

$localRunRoot = Join-Path $config.ResultRoot ("SecurityTranslation-" + $run.RunId)
New-Item -Path $localRunRoot -ItemType Directory -Force | Out-Null

$sessionResults = @()
$admtOutcomeRows = @()
$outcomeFile = Join-Path $localRunRoot ("ADMT-Outcomes-" + $run.RunId + ".csv")
$summaryFile = Join-Path $localRunRoot ("ADMT-SecurityTranslation-" + $run.RunId + ".txt")

if (-not $SkipSessionLogoff) {
    foreach ($computerName in $ComputerNames) {
        $ipAddress = if ($manifestMap.ContainsKey($computerName)) { $manifestMap[$computerName] } else { $computerName }

        Write-AdmtStageLog -Message "[$computerName][$ipAddress] Starting session eviction"

        try {
            $result = Invoke-Command -ComputerName $ipAddress -Credential $workstationAuth -ArgumentList @($config.Defaults.AllowedInteractiveUsers) -ScriptBlock {
                param([string[]]$AllowedInteractiveUsers)

                $ErrorActionPreference = "Stop"

                function Get-QueryUserText {
                    $previous = $ErrorActionPreference
                    try {
                        $ErrorActionPreference = "Continue"
                        $output = quser 2>&1 | ForEach-Object { $_.ToString() }
                        return ($output -join "`r`n").Trim()
                    }
                    finally {
                        $ErrorActionPreference = $previous
                    }
                }

                $rawText = Get-QueryUserText

                if (-not $rawText -or $rawText -match 'No User exists for \*') {
                    [pscustomobject]@{
                        ParsedSessions = ""
                        KilledUsers = ""
                        SessionsAfter = if ($rawText) { $rawText } else { "No User exists for *" }
                        NoUsersFound = $true
                    }
                    return
                }

                $lines = $rawText -split "`r?`n" | Where-Object {
                    $_ -and $_.Trim() -and ($_ -notmatch 'USERNAME\s+SESSIONNAME')
                }

                $sessions = @()

                foreach ($line in $lines) {
                    $normalized = ($line -replace '^\s*>', '').Trim()
                    if (-not $normalized) {
                        continue
                    }

                    $match = [regex]::Match(
                        $normalized,
                        '^(?<User>\S+)\s+(?:(?<SessionName>\S+)\s+)?(?<Id>\d+)\s+(?<State>Active|Disc|Disconnected)\b',
                        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
                    )

                    if (-not $match.Success) {
                        continue
                    }

                    $userName = $match.Groups['User'].Value.Trim()
                    $sessionId = [int]$match.Groups['Id'].Value
                    if (-not $userName) {
                        continue
                    }

                    $sessions += [pscustomobject]@{
                        UserName = $userName
                        SessionId = $sessionId
                        RawLine = $line
                    }
                }

                if (-not $sessions -or $sessions.Count -eq 0) {
                    [pscustomobject]@{
                        ParsedSessions = ""
                        KilledUsers = ""
                        SessionsAfter = $rawText
                        NoUsersFound = $true
                    }
                    return
                }

                $killed = @()

                foreach ($session in $sessions) {
                    if ($AllowedInteractiveUsers -contains $session.UserName) {
                        continue
                    }

                    & logoff.exe $session.SessionId
                    $killed += "$($session.UserName)[$($session.SessionId)]"
                }

                $afterText = Get-QueryUserText

                [pscustomobject]@{
                    ParsedSessions = ($sessions | ForEach-Object { "$($_.UserName)[$($_.SessionId)]" }) -join "; "
                    KilledUsers = ($killed -join "; ")
                    SessionsAfter = $afterText
                    NoUsersFound = $false
                }
            } -ErrorAction Stop

            $notes = if ($result.NoUsersFound) {
                "No interactive sessions found"
            }
            elseif ($result.KilledUsers) {
                "Logged off: $($result.KilledUsers)"
            }
            else {
                "No user/admin sessions required logoff"
            }

            $sessionResults += [pscustomobject]@{
                ComputerName = $computerName
                IPAddress = $ipAddress
                FinalStatus = "Success"
                Notes = $notes
            }

            if ($result.NoUsersFound) {
                Write-AdmtStageLog -Message "[$computerName][$ipAddress] No interactive sessions found" -Level "SUCCESS"
            }
            elseif ($result.KilledUsers) {
                Write-AdmtStageLog -Message "[$computerName][$ipAddress] Logged off sessions: $($result.KilledUsers)" -Level "SUCCESS"
            }
            else {
                Write-AdmtStageLog -Message "[$computerName][$ipAddress] No disallowed sessions required logoff" -Level "SUCCESS"
            }
        }
        catch {
            $message = $_.Exception.Message

            if ($message -match 'No User exists for \*') {
                $sessionResults += [pscustomobject]@{
                    ComputerName = $computerName
                    IPAddress = $ipAddress
                    FinalStatus = "Success"
                    Notes = "No interactive sessions found"
                }

                Write-AdmtStageLog -Message "[$computerName][$ipAddress] No interactive sessions found" -Level "SUCCESS"
            }
            else {
                $sessionResults += [pscustomobject]@{
                    ComputerName = $computerName
                    IPAddress = $ipAddress
                    FinalStatus = "Failed"
                    Notes = $message
                }

                Write-AdmtStageLog -Message "[$computerName][$ipAddress] Session eviction failed: $message" -Level "ERROR"
            }
        }
    }

    $sessionResultFile = Join-Path $localRunRoot ("SessionEviction-" + $run.RunId + ".csv")
    $sessionResults | Export-Csv -Path $sessionResultFile -NoTypeInformation -Encoding UTF8

    $failedEvictions = @($sessionResults | Where-Object { $_.FinalStatus -ne "Success" })
    if ($failedEvictions.Count -gt 0) {
        throw "Session eviction failed for one or more computers. Review: $sessionResultFile"
    }
}
else {
    Write-AdmtStageLog -Message "Session logoff phase skipped by operator request" -Level "WARN"
}

if ($enableAdmtReadinessPrecheck) {
    $readinessRows = @()

    foreach ($computerName in $ComputerNames) {
        $ipAddress = if ($manifestMap.ContainsKey($computerName)) { $manifestMap[$computerName] } else { $computerName }
        Write-AdmtStageLog -Message "[$computerName][$ipAddress] Starting ADMT readiness precheck"

        try {
            $readiness = Test-AdmtEndpointReadinessFromAdmtServer -ComputerName $computerName -IpAddress $ipAddress -TargetDomainFqdn $config.TargetDomainFqdn -Ports $admtReadinessPorts -TargetCredential $workstationAuth
            $readinessRows += [pscustomobject]@{
                ComputerName = $computerName
                IPAddress = $ipAddress
                FinalStatus = if ($readiness.Ready) { "Ready" } else { "Failed" }
                Notes = $readiness.Notes
            }
        }
        catch {
            $readinessRows += [pscustomobject]@{
                ComputerName = $computerName
                IPAddress = $ipAddress
                FinalStatus = "Failed"
                Notes = $_.Exception.Message
            }
        }
    }

    $readinessFile = Join-Path $localRunRoot ("ADMT-Readiness-" + $run.RunId + ".csv")
    $readinessRows | Export-Csv -Path $readinessFile -NoTypeInformation -Encoding UTF8

    $readinessFailures = @($readinessRows | Where-Object { $_.FinalStatus -ne "Ready" })
    if ($readinessFailures.Count -gt 0) {
        $admtOutcomeRows = foreach ($row in $readinessRows) {
            [pscustomobject]@{
                ComputerName = $row.ComputerName
                IPAddress = $row.IPAddress
                FinalStatus = "AdmtFailed"
                Notes = "ADMT readiness precheck failed. See $readinessFile :: $($row.Notes)"
            }
        }

        $admtOutcomeRows | Export-Csv -Path $outcomeFile -NoTypeInformation -Encoding UTF8

        @(
            "RunId: $($run.RunId)"
            "ADMT Server: $($config.AdmtServerIp)"
            "TargetDC: $($config.TargetDomainControllerFqdn)"
            "FinalStatus: AdmtFailed"
            "Assessment: ADMT readiness precheck failed before worker launch"
            "ReadinessFile: $readinessFile"
        ) | Set-Content -Path $summaryFile -Encoding UTF8

        Write-AdmtStageLog -Message "ADMT readiness precheck failed before worker launch" -Level "ERROR"
        $admtOutcomeRows | Format-Table -AutoSize
        return
    }
}

$remoteRunRoot = Join-Path $config.AdmtServerRunRoot $run.RunId
$remoteComputerListPath = Join-Path $remoteRunRoot "computers.txt"
$remoteWorkerScriptPath = Join-Path $config.AdmtServerScriptRoot $config.AdmtWorkerScriptRemoteName
$remoteSummaryPath = Join-Path $remoteRunRoot "worker-summary.json"

$session = $null

try {
    $session = New-TrustedRemoteSession -ComputerName $config.AdmtServerIp -Credential $admtServerAuth -LogPath $logPath

    Write-AdmtStageLog -Message "Preparing remote ADMT run folders"
    Invoke-Command -Session $session -ArgumentList @(
        $config.AdmtServerScriptRoot,
        $remoteRunRoot
    ) -ScriptBlock {
        param($ScriptRoot, $RunRoot)

        New-Item -Path $ScriptRoot -ItemType Directory -Force | Out-Null
        New-Item -Path $RunRoot -ItemType Directory -Force | Out-Null
    } -ErrorAction Stop

    Invoke-Command -Session $session -ArgumentList @(
        $remoteSummaryPath,
        (Join-Path $remoteRunRoot "admt-security-replace-stdout.txt"),
        (Join-Path $remoteRunRoot "admt-security-replace-stderr.txt"),
        (Join-Path $remoteRunRoot "admt-security-userrights-append-stdout.txt"),
        (Join-Path $remoteRunRoot "admt-security-userrights-append-stderr.txt"),
        (Join-Path $remoteRunRoot "worker-log.txt"),
        $remoteComputerListPath
    ) -ScriptBlock {
        param(
            $SummaryPath,
            $ReplaceStdOutPath,
            $ReplaceStdErrPath,
            $UserRightsStdOutPath,
            $UserRightsStdErrPath,
            $WorkerLogPath,
            $ComputerListPath
        )

        @($SummaryPath, $ReplaceStdOutPath, $ReplaceStdErrPath, $UserRightsStdOutPath, $UserRightsStdErrPath, $WorkerLogPath, $ComputerListPath) | ForEach-Object {
            if (Test-Path $_) {
                Remove-Item -Path $_ -Force -ErrorAction SilentlyContinue
            }
        }
    } -ErrorAction Stop

    Write-AdmtStageLog -Message "Copying ADMT worker script to ADMT server via session"
    Copy-Item -Path $config.AdmtWorkerScriptLocalPath -Destination $remoteWorkerScriptPath -ToSession $session -Force

    $localComputerListPath = Join-Path $localRunRoot "computers.txt"
    $ComputerNames | Set-Content -Path $localComputerListPath -Encoding ASCII

    Write-AdmtStageLog -Message "Copying computer list to ADMT server via session"
    Copy-Item -Path $localComputerListPath -Destination $remoteComputerListPath -ToSession $session -Force

    $remoteLauncherPath = Join-Path $remoteRunRoot "launch-worker.cmd"

    Invoke-Command -Session $session -ArgumentList @(
        $remoteLauncherPath,
        $remoteWorkerScriptPath,
        $run.RunId,
        $remoteComputerListPath,
        $config.SourceDomainFqdn,
        $config.TargetDomainFqdn,
        $config.TargetDomainControllerFqdn,
        $config.AdmtServerRunRoot
    ) -ScriptBlock {
        param(
            $RemoteLauncherPath,
            $RemoteWorkerScriptPath,
            $RunId,
            $RemoteComputerListPath,
            $SourceDomainFqdn,
            $TargetDomainFqdn,
            $TargetDomainControllerFqdn,
            $AdmtServerRunRoot
        )

        $launcherContent = @"
@echo off
powershell.exe -ExecutionPolicy Bypass -File "$RemoteWorkerScriptPath" -RunId "$RunId" -ComputerListPath "$RemoteComputerListPath" -SourceDomainFqdn "$SourceDomainFqdn" -TargetDomainFqdn "$TargetDomainFqdn" -TargetDomainControllerFqdn "$TargetDomainControllerFqdn" -RunRootBase "$AdmtServerRunRoot"
exit /b %errorlevel%
"@
        Set-Content -Path $RemoteLauncherPath -Value $launcherContent -Encoding ASCII
    } -ErrorAction Stop

    $admtRunAsUser = $admtServerAuth.UserName
    if ([string]::IsNullOrWhiteSpace($admtRunAsUser)) {
        $netCred = $admtServerAuth.GetNetworkCredential()
        if (-not [string]::IsNullOrWhiteSpace($netCred.Domain) -and -not [string]::IsNullOrWhiteSpace($netCred.UserName)) {
            $admtRunAsUser = "$($netCred.Domain)\$($netCred.UserName)"
        }
    }

    if ([string]::IsNullOrWhiteSpace($admtRunAsUser)) {
        $admtRunAsUser = "labadmin@peopleinc.local"
    }

    Write-AdmtStageLog -Message "Registering and starting scheduled task on ADMT server"
    Invoke-Command -Session $session -ArgumentList @(
        $config.ScheduledTaskName,
        $remoteLauncherPath,
        $admtRunAsUser,
        $admtServerAuth
    ) -ScriptBlock {
        param(
            $ScheduledTaskName,
            $RemoteLauncherPath,
            $RunAsUser,
            [pscredential]$RunAsCredential
        )

        $runAsPassword = $RunAsCredential.GetNetworkCredential().Password
        if ([string]::IsNullOrWhiteSpace($runAsPassword)) {
            throw "ADMT run-as password resolved to empty"
        }

        try {
            Unregister-ScheduledTask -TaskName $ScheduledTaskName -Confirm:$false -ErrorAction SilentlyContinue
        }
        catch {
        }

        $action = New-ScheduledTaskAction -Execute $RemoteLauncherPath
        $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(2))
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)

        Register-ScheduledTask -TaskName $ScheduledTaskName -Action $action -Trigger $trigger -User $RunAsUser -Password $runAsPassword -RunLevel Highest -Settings $settings -Force | Out-Null
        Start-ScheduledTask -TaskName $ScheduledTaskName
    } -ErrorAction Stop

    Write-AdmtStageLog -Message "Waiting for ADMT worker summary from scheduled task on $($config.AdmtServerIp)"

    $deadline = (Get-Date).AddMinutes([int]$config.Defaults.TaskTimeoutMinutes)
    $workerCompleted = $false
    $waitStarted = Get-Date
    $lastHeartbeat = Get-Date

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 10

        $taskState = Invoke-Command -Session $session -ArgumentList @(
            $config.ScheduledTaskName,
            $remoteSummaryPath
        ) -ScriptBlock {
            param($ScheduledTaskName, $RemoteSummaryPath)

            $task = Get-ScheduledTask -TaskName $ScheduledTaskName -ErrorAction Stop
            $taskInfo = Get-ScheduledTaskInfo -TaskName $ScheduledTaskName -ErrorAction Stop

            [pscustomobject]@{
                State = $task.State.ToString()
                LastTaskResult = $taskInfo.LastTaskResult
                LastRunTime = $taskInfo.LastRunTime
                SummaryExists = (Test-Path $RemoteSummaryPath)
            }
        } -ErrorAction Stop

        if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge $admtHeartbeatSeconds) {
            $elapsed = [int]((Get-Date) - $waitStarted).TotalMinutes
            Write-AdmtStageLog -Message "Waiting for ADMT worker summary... Elapsed=${elapsed}m State=$($taskState.State) LastTaskResult=$($taskState.LastTaskResult) SummaryExists=$($taskState.SummaryExists)"
            $lastHeartbeat = Get-Date
        }

        if ($taskState.SummaryExists) {
            $workerCompleted = $true
            $elapsed = [int]((Get-Date) - $waitStarted).TotalMinutes
            Write-AdmtStageLog -Message "ADMT worker summary detected after ${elapsed}m" -Level "SUCCESS"
            break
        }

        if ($taskState.State -eq "Ready" -and $taskState.LastRunTime -ne [datetime]::MinValue) {
            throw "Scheduled task returned to Ready state without worker-summary.json. LastTaskResult=$($taskState.LastTaskResult)"
        }
    }

    if (-not $workerCompleted) {
        throw "Timed out waiting for ADMT worker summary at $remoteSummaryPath"
    }

    $workerResultJson = Invoke-Command -Session $session -ArgumentList $remoteSummaryPath -ScriptBlock {
        param($SummaryPath)

        if (-not (Test-Path $SummaryPath)) {
            throw "ADMT worker summary not found: $SummaryPath"
        }

        Get-Content -Path $SummaryPath -Raw
    } -ErrorAction Stop

    $workerSummaryPath = Join-Path $localRunRoot "worker-summary.json"
    Set-Content -Path $workerSummaryPath -Value $workerResultJson -Encoding UTF8
    $workerSummary = Get-Content $workerSummaryPath -Raw | ConvertFrom-Json

    $remoteArtifactPaths = @(
        $workerSummary.ReplaceStdOutPath,
        $workerSummary.ReplaceStdErrPath,
        $workerSummary.UserRightsStdOutPath,
        $workerSummary.UserRightsStdErrPath,
        $workerSummary.WorkerLogPath
    )

    foreach ($logItem in $workerSummary.RelevantLogs) {
        $remoteArtifactPaths += $logItem.FullName
    }

    $remoteArtifactPaths = $remoteArtifactPaths | Where-Object { $_ } | Select-Object -Unique

    $retrievedArtifacts = @()
    $artifactContents = @{}

    foreach ($remoteArtifactPath in $remoteArtifactPaths) {
        try {
            $safeName = [System.IO.Path]::GetFileName($remoteArtifactPath)
            $localPath = Join-Path $localRunRoot $safeName

            try {
                Copy-Item -Path $remoteArtifactPath -Destination $localPath -FromSession $session -Force -ErrorAction Stop
                $content = Get-Content -Path $localPath -Raw -ErrorAction Stop
            }
            catch {
                $content = Get-PlainContentFromRemotePath -Session $session -RemotePath $remoteArtifactPath
                Set-Content -Path $localPath -Value $content -Encoding UTF8
            }

            $retrievedArtifacts += [pscustomobject]@{
                RemotePath = $remoteArtifactPath
                LocalPath = $localPath
                Status = "Retrieved"
            }

            $artifactContents[$safeName] = $content
        }
        catch {
            $retrievedArtifacts += [pscustomobject]@{
                RemotePath = $remoteArtifactPath
                LocalPath = ""
                Status = "Failed"
            }

            Write-AdmtStageLog -Message "Could not retrieve remote artifact: $remoteArtifactPath :: $($_.Exception.Message)" -Level "WARN"
        }
    }

    $retrievedArtifactsFile = Join-Path $localRunRoot ("Retrieved-Admt-Artifacts-" + $run.RunId + ".csv")
    $retrievedArtifacts | Export-Csv -Path $retrievedArtifactsFile -NoTypeInformation -Encoding UTF8

    $replaceStdOut = Get-ArtifactTextValue -ArtifactContents $artifactContents -Key "admt-security-replace-stdout.txt"
    $replaceStdErr = Get-ArtifactTextValue -ArtifactContents $artifactContents -Key "admt-security-replace-stderr.txt"
    $userRightsStdOut = Get-ArtifactTextValue -ArtifactContents $artifactContents -Key "admt-security-userrights-append-stdout.txt"
    $userRightsStdErr = Get-ArtifactTextValue -ArtifactContents $artifactContents -Key "admt-security-userrights-append-stderr.txt"

    $migrationLogs = @()
    foreach ($key in $artifactContents.Keys) {
        if ($key -like "Migration*.log") {
            $migrationLogs += Convert-ToSafeText -Value $artifactContents[$key]
        }
    }
    $migrationLogs = Convert-ToSafeTextArray -Values $migrationLogs

    $computerCount = @($ComputerNames).Count

    $admtOutcomeRows = foreach ($computerName in $ComputerNames) {
        $ipAddress = if ($manifestMap.ContainsKey($computerName)) { $manifestMap[$computerName] } else { "" }

        $class = Get-MachineAdmtOutcomeClassification `
            -ComputerName $computerName `
            -TargetDomainFqdn $config.TargetDomainFqdn `
            -ReplaceStdOut $replaceStdOut `
            -ReplaceStdErr $replaceStdErr `
            -UserRightsStdOut $userRightsStdOut `
            -UserRightsStdErr $userRightsStdErr `
            -MigrationLogs $migrationLogs `
            -ReplaceExitCode ([int]$workerSummary.ReplaceExitCode) `
            -UserRightsExitCode ([int]$workerSummary.UserRightsExitCode) `
            -ComputerCount $computerCount

        [pscustomobject]@{
            ComputerName = $computerName
            IPAddress = $ipAddress
            FinalStatus = $class.FinalStatus
            Notes = $class.Notes
        }
    }

    $admtOutcomeRows | Export-Csv -Path $outcomeFile -NoTypeInformation -Encoding UTF8

    $overallFinalStatus = if (@($admtOutcomeRows | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count -gt 0) {
        "AdmtFailed"
    }
    elseif (@($admtOutcomeRows | Where-Object { $_.FinalStatus -eq "AdmtTranslatedWithWarnings" }).Count -gt 0) {
        "AdmtTranslatedWithWarnings"
    }
    else {
        "AdmtTranslated"
    }

    $summaryLines = @(
        "RunId: $($run.RunId)"
        "ADMT Server: $($config.AdmtServerIp)"
        "TargetDC: $($config.TargetDomainControllerFqdn)"
        "ReplaceExitCode: $($workerSummary.ReplaceExitCode)"
        "UserRightsExitCode: $($workerSummary.UserRightsExitCode)"
        "FinalStatus: $overallFinalStatus"
        "RemoteRunRoot: $remoteRunRoot"
        "RetrievedArtifactsFile: $retrievedArtifactsFile"
        "OutcomeFile: $outcomeFile"
        "PerComputerResults:"
    ) + ($admtOutcomeRows | ForEach-Object { "  $($_.ComputerName): $($_.FinalStatus) :: $($_.Notes)" })

    $summaryLines | Set-Content -Path $summaryFile -Encoding UTF8

    if ($overallFinalStatus -eq "AdmtTranslated") {
        Write-AdmtStageLog -Message "ADMT evidence classified as success" -Level "SUCCESS"
    }
    elseif ($overallFinalStatus -eq "AdmtTranslatedWithWarnings") {
        Write-AdmtStageLog -Message "ADMT evidence classified as success with warnings" -Level "WARN"
    }
    else {
        Write-AdmtStageLog -Message "ADMT evidence classified as failure" -Level "ERROR"
    }

    $admtOutcomeRows | Format-Table -AutoSize
}
finally {
    if ($session) {
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
    }
}