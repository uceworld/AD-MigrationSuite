param(
    [Parameter(Mandatory = $true)]
    [string]$RunId,

    [Parameter(Mandatory = $true)]
    [string]$ComputerListPath,

    [string]$AdmtExePath = "C:\Windows\ADMT\admt.exe",
    [string]$SourceDomainFqdn = "admdp.local",
    [string]$TargetDomainFqdn = "peopleinc.local",
    [string]$TargetDomainControllerFqdn = "LAB-TARGET-DC1.peopleinc.local",
    [string]$RunRootBase = "C:\ADMT-Automation-Test\SecurityTranslation\Runs",

    [int]$PostReplaceCooldownSeconds = 45,
    [int]$AgentDrainTimeoutSeconds = 420,
    [int]$AgentDrainPollSeconds = 10,
    [int]$RequiredQuietSamples = 3
)

$ErrorActionPreference = "Stop"

function Write-RunLog {
    param(
        [string]$Message
    )

    $line = "{0} {1}" -f (Get-Date -Format s), $Message
    Add-Content -Path $Script:WorkerLogPath -Value $line
    Write-Host $line
}

function Get-AdmtServiceStateSnapshot {
    $service = Get-Service -Name "OnePointDomainAgent" -ErrorAction SilentlyContinue
    $processes = @(Get-Process -Name "DCTAgentService", "DCTAgent", "OnePointDomainAgent" -ErrorAction SilentlyContinue)

    [pscustomobject]@{
        ServicePresent = ($null -ne $service)
        ServiceStatus  = if ($null -ne $service) { $service.Status.ToString() } else { "NotPresent" }
        ProcessCount   = $processes.Count
    }
}

function Wait-ForAdmtAgentQuiet {
    param(
        [datetime]$ReplaceFinishedTime,
        [int]$InitialCooldownSeconds = 45,
        [int]$TimeoutSeconds = 420,
        [int]$PollSeconds = 10,
        [int]$QuietSamplesRequired = 3
    )

    Write-RunLog "Applying post-replace cooldown of $InitialCooldownSeconds seconds before user-rights pass"
    Start-Sleep -Seconds $InitialCooldownSeconds

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $quietSamples = 0

    do {
        $snapshot = Get-AdmtServiceStateSnapshot

        $isQuiet = ($snapshot.ServiceStatus -ne 'Running' -and $snapshot.ProcessCount -eq 0)

        if ($isQuiet) {
            $quietSamples++
            Write-RunLog "ADMT agent appears quiet. Quiet sample $quietSamples of $QuietSamplesRequired."
        }
        else {
            $quietSamples = 0
            Write-RunLog "ADMT agent still active. ServiceStatus=$($snapshot.ServiceStatus) ProcessCount=$($snapshot.ProcessCount)"
        }

        if ($quietSamples -ge $QuietSamplesRequired) {
            Write-RunLog "ADMT agent/service drain confirmed."
            return
        }

        Start-Sleep -Seconds $PollSeconds
    }
    while ((Get-Date) -lt $deadline)

    throw "ADMT agent/service did not become quiet within $TimeoutSeconds seconds."
}

function Get-RelevantMigrationLogs {
    param(
        [datetime]$WindowStartUtc
    )

    Get-ChildItem C:\Windows\ADMT\Logs\Migration*.log -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -ge $WindowStartUtc.AddSeconds(-5) } |
        Sort-Object LastWriteTimeUtc |
        Select-Object FullName, Name, Length, LastWriteTime
}

if (-not (Test-Path $AdmtExePath)) {
    throw "ADMT executable not found: $AdmtExePath"
}

if (-not (Test-Path $ComputerListPath)) {
    throw "Computer list file not found: $ComputerListPath"
}

$ComputerNames = Get-Content $ComputerListPath | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() }

if (-not $ComputerNames -or $ComputerNames.Count -eq 0) {
    throw "No computer names found in $ComputerListPath"
}

$RunRoot = Join-Path $RunRootBase $RunId
New-Item -Path $RunRoot -ItemType Directory -Force | Out-Null

$Script:WorkerLogPath = Join-Path $RunRoot "worker-log.txt"
$ReplaceStdOutPath = Join-Path $RunRoot "admt-security-replace-stdout.txt"
$ReplaceStdErrPath = Join-Path $RunRoot "admt-security-replace-stderr.txt"
$RightsStdOutPath = Join-Path $RunRoot "admt-security-userrights-append-stdout.txt"
$RightsStdErrPath = Join-Path $RunRoot "admt-security-userrights-append-stderr.txt"
$SummaryPath = Join-Path $RunRoot "worker-summary.json"

Write-RunLog "Starting ADMT-local security translation worker"
Write-RunLog "RunId=$RunId"
Write-RunLog "ComputerListPath=$ComputerListPath"
Write-RunLog "TargetDC=$TargetDomainControllerFqdn"

$QuotedNames = ($ComputerNames | ForEach-Object { '"{0}"' -f $_ }) -join ' '

$ReplaceArguments = "security /sd:`"$SourceDomainFqdn`" /td:`"$TargetDomainFqdn`" /tdc:`"$TargetDomainControllerFqdn`" /tot:REPLACE /tff:YES /tlg:YES /trg:YES /tss:YES /tup:YES /tur:NO /tps:NO /n $QuotedNames"
$RightsArguments = "security /sd:`"$SourceDomainFqdn`" /td:`"$TargetDomainFqdn`" /tdc:`"$TargetDomainControllerFqdn`" /tot:ADD /tff:NO /tlg:NO /trg:NO /tss:NO /tup:NO /tur:YES /tps:NO /n $QuotedNames"

$ReplaceStart = Get-Date
Write-RunLog "Launching replace pass"
$ReplaceProcess = Start-Process -FilePath $AdmtExePath -ArgumentList $ReplaceArguments -Wait -PassThru -NoNewWindow -RedirectStandardOutput $ReplaceStdOutPath -RedirectStandardError $ReplaceStdErrPath
$ReplaceEnd = Get-Date
Write-RunLog "Replace pass completed with exit code $($ReplaceProcess.ExitCode)"

Write-RunLog "Waiting for ADMT agent/service to drain before user-rights pass"
Wait-ForAdmtAgentQuiet -ReplaceFinishedTime $ReplaceEnd -InitialCooldownSeconds $PostReplaceCooldownSeconds -TimeoutSeconds $AgentDrainTimeoutSeconds -PollSeconds $AgentDrainPollSeconds -QuietSamplesRequired $RequiredQuietSamples

$RightsStart = Get-Date
Write-RunLog "Launching user-rights append pass"
$RightsProcess = Start-Process -FilePath $AdmtExePath -ArgumentList $RightsArguments -Wait -PassThru -NoNewWindow -RedirectStandardOutput $RightsStdOutPath -RedirectStandardError $RightsStdErrPath
$RightsEnd = Get-Date
Write-RunLog "User-rights append pass completed with exit code $($RightsProcess.ExitCode)"

$RelevantLogs = Get-RelevantMigrationLogs -WindowStartUtc $ReplaceStart.ToUniversalTime()

$Summary = [pscustomobject]@{
    RunId                  = $RunId
    ComputerNames          = $ComputerNames
    SourceDomainFqdn       = $SourceDomainFqdn
    TargetDomainFqdn       = $TargetDomainFqdn
    TargetDomainController = $TargetDomainControllerFqdn

    ReplaceArguments       = $ReplaceArguments
    ReplaceExitCode        = $ReplaceProcess.ExitCode
    ReplaceStartedUtc      = $ReplaceStart.ToUniversalTime().ToString("o")
    ReplaceFinishedUtc     = $ReplaceEnd.ToUniversalTime().ToString("o")
    ReplaceStdOutPath      = $ReplaceStdOutPath
    ReplaceStdErrPath      = $ReplaceStdErrPath

    UserRightsArguments    = $RightsArguments
    UserRightsExitCode     = $RightsProcess.ExitCode
    UserRightsStartedUtc   = $RightsStart.ToUniversalTime().ToString("o")
    UserRightsFinishedUtc  = $RightsEnd.ToUniversalTime().ToString("o")
    UserRightsStdOutPath   = $RightsStdOutPath
    UserRightsStdErrPath   = $RightsStdErrPath

    RelevantLogs           = $RelevantLogs
    WorkerLogPath          = $Script:WorkerLogPath
}

$Summary | ConvertTo-Json -Depth 6 | Set-Content -Path $SummaryPath -Encoding UTF8
Write-RunLog "Worker summary written: $SummaryPath"
Write-RunLog "ADMT-local worker completed"