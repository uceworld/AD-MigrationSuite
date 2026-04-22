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

$runRoot = Split-Path -Path $BatchFolderPath -Parent
$stdoutPath = Join-Path $runRoot "group-admt-stdout.log"
$stderrPath = Join-Path $runRoot "group-admt-stderr.log"
$outcomePath = Join-Path $runRoot "group-batch-outcomes.csv"
$summaryPath = Join-Path $runRoot "worker-summary.json"
$eventsPath = Join-Path $runRoot "group-admt-events.csv"

Start-Transcript -Path (Join-Path $runRoot "group-worker-transcript.log") -Force | Out-Null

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

        $results += [pscustomobject]@{
            BatchFile = $batchFile.Name
            MemberCount = $members.Count
            ExitCode = $exitCode
            FinalStatus = if ($exitCode -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
            Notes = $cmd
        }
    }

    $results | Export-Csv -Path $outcomePath -NoTypeInformation -Encoding UTF8

    Get-WinEvent -LogName Application -MaxEvents 500 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $started.AddMinutes(-5) -and ($_.ProviderName -match 'ADMT' -or $_.Message -match 'ADMT') } |
        Select-Object TimeCreated, ProviderName, Id, LevelDisplayName, Message |
        Export-Csv -Path $eventsPath -NoTypeInformation -Encoding UTF8

    $failed = @($results | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
    $summary = [ordered]@{
        RunId = $RunId
        FinalStatus = if ($failed -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
        FailedBatchCount = $failed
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