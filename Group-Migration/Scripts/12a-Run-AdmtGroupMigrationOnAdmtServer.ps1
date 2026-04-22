param(
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$BatchFolderPath,
    [Parameter(Mandatory)][string]$SourceDomainFqdn,
    [Parameter(Mandatory)][string]$TargetDomainFqdn,
    [Parameter(Mandatory)][string]$LandingOuCanonical,
    [Parameter(Mandatory)][string]$SourceDomainControllerFqdn,
    [Parameter(Mandatory)][string]$TargetDomainControllerFqdn
)

$ErrorActionPreference = "Stop"
Import-Module ActiveDirectory -ErrorAction Stop

$runRoot = Split-Path -Path $BatchFolderPath -Parent
$stdoutPath = Join-Path $runRoot "group-admt-stdout.log"
$stderrPath = Join-Path $runRoot "group-admt-stderr.log"
$outcomePath = Join-Path $runRoot "group-batch-outcomes.csv"
$summaryPath = Join-Path $runRoot "worker-summary.json"
$eventsPath = Join-Path $runRoot "group-admt-events.csv"

Start-Transcript -Path (Join-Path $runRoot "group-worker-transcript.log") -Force | Out-Null

function Get-TargetGroup {
    param(
        [Parameter(Mandatory)][string]$DirectoryServer,
        [Parameter(Mandatory)][string]$SamAccountName
    )

    $group = $null

    try {
        $group = Get-ADGroup -Server $DirectoryServer -Identity $SamAccountName -ErrorAction Stop
    }
    catch {
        $group = $null
    }

    if ($null -eq $group) {
        try {
            $searchBase = (Get-ADDomain -Server $DirectoryServer).DistinguishedName
            $group = Get-ADGroup -Server $DirectoryServer -Filter "SamAccountName -eq '$SamAccountName'" -SearchBase $searchBase -ErrorAction SilentlyContinue
        }
        catch {
            $group = $null
        }
    }

    return $group
}

function Wait-TargetGroup {
    param(
        [Parameter(Mandatory)][string]$DirectoryServer,
        [Parameter(Mandatory)][string]$SamAccountName,
        [int]$MaxAttempts = 12,
        [int]$DelaySeconds = 10
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $group = Get-TargetGroup -DirectoryServer $DirectoryServer -SamAccountName $SamAccountName
        if ($null -ne $group) {
            return $group
        }

        if ($attempt -lt $MaxAttempts) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }

    return $null
}

try {
    & admt config setdomaincontroller /domain:"$SourceDomainFqdn" /sdc:"$SourceDomainControllerFqdn" 1>> $stdoutPath 2>> $stderrPath
    & admt config setdomaincontroller /domain:"$TargetDomainFqdn" /tdc:"$TargetDomainControllerFqdn" 1>> $stdoutPath 2>> $stderrPath

    $batchFiles = @(Get-ChildItem -Path $BatchFolderPath -Filter "groups-batch-*.txt" | Sort-Object Name)
    if (-not $batchFiles) {
        throw "No group batch files found in $BatchFolderPath"
    }

    $started = Get-Date
    $results = @()

    foreach ($batchFile in $batchFiles) {
        $members = @(Get-Content $batchFile.FullName | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
        $cmd = "admt group /F:`"$($batchFile.FullName)`" /SD:`"$SourceDomainFqdn`" /TD:`"$TargetDomainFqdn`" /TO:`"$LandingOuCanonical`" /CO:IGNORE"
        cmd.exe /c $cmd 1>> $stdoutPath 2>> $stderrPath
        $exitCode = $LASTEXITCODE

        foreach ($sam in $members) {
            $finalStatus = "Unknown"
            $notes = $cmd

            if ($exitCode -ne 0) {
                $finalStatus = "AdmtFailed"
            }
            else {
                $targetGroup = Wait-TargetGroup -DirectoryServer $TargetDomainControllerFqdn -SamAccountName $sam

                if ($null -ne $targetGroup) {
                    $finalStatus = "AdmtTranslated"
                    $notes = "Verified on target DC $TargetDomainControllerFqdn"
                }
                else {
                    $finalStatus = "AdmtMissing"
                    $notes = "ADMT exit code 0 but target group not found on $TargetDomainControllerFqdn after retry window; $cmd"
                }
            }

            $results += [pscustomobject]@{
                SamAccountName = $sam
                BatchFile = $batchFile.Name
                LandingOUCanonical = $LandingOuCanonical
                ExitCode = $exitCode
                FinalStatus = $finalStatus
                Notes = $notes
            }
        }
    }

    $results | Export-Csv -Path $outcomePath -NoTypeInformation -Encoding UTF8

    Get-WinEvent -LogName Application -MaxEvents 500 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $started.AddMinutes(-5) -and ($_.ProviderName -match 'ADMT' -or $_.Message -match 'ADMT') } |
        Select-Object TimeCreated, ProviderName, Id, LevelDisplayName, Message |
        Export-Csv -Path $eventsPath -NoTypeInformation -Encoding UTF8

    $failed = @($results | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
    $missing = @($results | Where-Object { $_.FinalStatus -eq "AdmtMissing" }).Count

    $summary = [ordered]@{
        RunId = $RunId
        FinalStatus = if ($failed -eq 0 -and $missing -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
        FailedObjectCount = $failed
        MissingObjectCount = $missing
        OutcomeFile = $outcomePath
        StdOutFile = $stdoutPath
        StdErrFile = $stderrPath
        EventFile = $eventsPath
    }

    $summary | ConvertTo-Json -Depth 6 | Set-Content -Path $summaryPath -Encoding UTF8
}
catch {
    $summary = [ordered]@{
        RunId = $RunId
        FinalStatus = "AdmtFailed"
        Error = $_.Exception.Message
        OutcomeFile = $outcomePath
        StdOutFile = $stdoutPath
        StdErrFile = $stderrPath
        EventFile = $eventsPath
    }

    $summary | ConvertTo-Json -Depth 6 | Set-Content -Path $summaryPath -Encoding UTF8
    throw
}
finally {
    Stop-Transcript | Out-Null
}
