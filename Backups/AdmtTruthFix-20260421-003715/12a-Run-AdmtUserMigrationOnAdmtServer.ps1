param(
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$BatchFolderPath,
    [Parameter(Mandatory)][string]$SourceDomainFqdn,
    [Parameter(Mandatory)][string]$TargetDomainFqdn,
    [Parameter(Mandatory)][string]$SourcePesHostFqdn,
    [Parameter(Mandatory)][string]$LandingOuCanonical,
    [Parameter(Mandatory)][string]$SourceDomainControllerFqdn,
    [Parameter(Mandatory)][string]$TargetDomainControllerFqdn
)

$ErrorActionPreference = "Stop"
Import-Module ActiveDirectory -ErrorAction Stop

$runRoot = Split-Path -Path $BatchFolderPath -Parent
$stdoutPath = Join-Path $runRoot "user-admt-stdout.log"
$stderrPath = Join-Path $runRoot "user-admt-stderr.log"
$outcomePath = Join-Path $runRoot "user-batch-outcomes.csv"
$remediationPath = Join-Path $runRoot "user-password-remediation.csv"
$summaryPath = Join-Path $runRoot "worker-summary.json"
$eventsPath = Join-Path $runRoot "user-admt-events.csv"

Start-Transcript -Path (Join-Path $runRoot "user-worker-transcript.log") -Force | Out-Null

try {
    & admt config setdomaincontroller /domain:"$SourceDomainFqdn" /sdc:"$SourceDomainControllerFqdn" 1>> $stdoutPath 2>> $stderrPath
    & admt config setdomaincontroller /domain:"$TargetDomainFqdn" /tdc:"$TargetDomainControllerFqdn" 1>> $stdoutPath 2>> $stderrPath

    $batchFiles = @(Get-ChildItem -Path $BatchFolderPath -Filter "users-batch-*.txt" | Sort-Object Name)
    if (-not $batchFiles) {
        throw "No user batch files found in $BatchFolderPath"
    }

    $started = Get-Date
    $results = @()
    $fixResults = @()

    foreach ($batchFile in $batchFiles) {
        $members = @(Get-Content $batchFile.FullName | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })

        $cmd = "admt user /F:`"$($batchFile.FullName)`" /SD:`"$SourceDomainFqdn`" /TD:`"$TargetDomainFqdn`" /TO:`"$LandingOuCanonical`" /UGR:YES /FGM:YES /CO:IGNORE /PS:`"$SourcePesHostFqdn`" /PO:COPY"
        cmd.exe /c $cmd 1>> $stdoutPath 2>> $stderrPath
        $exitCode = $LASTEXITCODE

        $results += [pscustomobject]@{
            BatchFile = $batchFile.Name
            MemberCount = $members.Count
            ExitCode = $exitCode
            FinalStatus = if ($exitCode -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
            Notes = $cmd
        }

        foreach ($sam in $members) {
            try {
                Set-ADUser -Server $TargetDomainFqdn -Identity $sam -Replace @{ pwdLastSet = -1 } -ErrorAction Stop
                $u = Get-ADUser -Server $TargetDomainFqdn -Identity $sam -Properties pwdLastSet, PasswordLastSet -ErrorAction Stop

                $fixResults += [pscustomobject]@{
                    SamAccountName = $sam
                    FinalStatus = "Remediated"
                    pwdLastSet = $u.pwdLastSet
                    PasswordLastSet = $u.PasswordLastSet
                    MustChangeAtLogon = ($u.pwdLastSet -eq 0)
                    Notes = $batchFile.Name
                }
            }
            catch {
                $fixResults += [pscustomobject]@{
                    SamAccountName = $sam
                    FinalStatus = "RemediationFailed"
                    pwdLastSet = $null
                    PasswordLastSet = $null
                    MustChangeAtLogon = $null
                    Notes = $_.Exception.Message
                }
            }
        }
    }

    $results | Export-Csv -Path $outcomePath -NoTypeInformation -Encoding UTF8
    $fixResults | Export-Csv -Path $remediationPath -NoTypeInformation -Encoding UTF8

    Get-WinEvent -LogName Application -MaxEvents 500 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $started.AddMinutes(-5) -and ($_.ProviderName -match 'ADMT' -or $_.Message -match 'ADMT') } |
        Select-Object TimeCreated, ProviderName, Id, LevelDisplayName, Message |
        Export-Csv -Path $eventsPath -NoTypeInformation -Encoding UTF8

    $failed = @($results | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
    $remediationFailures = @($fixResults | Where-Object { $_.FinalStatus -eq "RemediationFailed" }).Count

    $summary = [ordered]@{
        RunId = $RunId
        FinalStatus = if ($failed -eq 0 -and $remediationFailures -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
        FailedBatchCount = $failed
        RemediationFailedCount = $remediationFailures
        OutcomeFile = $outcomePath
        RemediationFile = $remediationPath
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
        RemediationFile = $remediationPath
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