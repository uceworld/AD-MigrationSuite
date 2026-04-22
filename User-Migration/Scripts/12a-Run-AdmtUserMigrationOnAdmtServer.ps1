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

function Get-TargetUser {
    param(
        [Parameter(Mandatory)][string]$DirectoryServer,
        [Parameter(Mandatory)][string]$SamAccountName
    )

    $user = $null

    try {
        $user = Get-ADUser -Server $DirectoryServer -Identity $SamAccountName -Properties pwdLastSet, PasswordLastSet -ErrorAction Stop
    }
    catch {
        $user = $null
    }

    if ($null -eq $user) {
        try {
            $searchBase = (Get-ADDomain -Server $DirectoryServer).DistinguishedName
            $user = Get-ADUser -Server $DirectoryServer -Filter "SamAccountName -eq '$SamAccountName'" -SearchBase $searchBase -Properties pwdLastSet, PasswordLastSet -ErrorAction SilentlyContinue
        }
        catch {
            $user = $null
        }
    }

    return $user
}

function Wait-TargetUser {
    param(
        [Parameter(Mandatory)][string]$DirectoryServer,
        [Parameter(Mandatory)][string]$SamAccountName,
        [int]$MaxAttempts = 12,
        [int]$DelaySeconds = 10
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $user = Get-TargetUser -DirectoryServer $DirectoryServer -SamAccountName $SamAccountName
        if ($null -ne $user) {
            return $user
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

        foreach ($sam in $members) {
            $finalStatus = "Unknown"
            $notes = $cmd
            $targetUser = $null

            if ($exitCode -ne 0) {
                $finalStatus = "AdmtFailed"
            }
            else {
                $targetUser = Wait-TargetUser -DirectoryServer $TargetDomainControllerFqdn -SamAccountName $sam

                if ($null -ne $targetUser) {
                    $finalStatus = "AdmtTranslated"
                    $notes = "Verified on target DC $TargetDomainControllerFqdn"
                }
                else {
                    $finalStatus = "AdmtMissing"
                    $notes = "ADMT exit code 0 but target user not found on $TargetDomainControllerFqdn after retry window; $cmd"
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

            if ($finalStatus -eq "AdmtTranslated") {
                try {
                    Set-ADUser -Server $TargetDomainControllerFqdn -Identity $sam -Replace @{ pwdLastSet = -1 } -ErrorAction Stop
                    $u = Wait-TargetUser -DirectoryServer $TargetDomainControllerFqdn -SamAccountName $sam -MaxAttempts 3 -DelaySeconds 3

                    $fixResults += [pscustomobject]@{
                        SamAccountName = $sam
                        FinalStatus = "Remediated"
                        pwdLastSet = if ($null -ne $u) { $u.pwdLastSet } else { $null }
                        PasswordLastSet = if ($null -ne $u) { $u.PasswordLastSet } else { $null }
                        MustChangeAtLogon = if ($null -ne $u) { ($u.pwdLastSet -eq 0) } else { $null }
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
            else {
                $fixResults += [pscustomobject]@{
                    SamAccountName = $sam
                    FinalStatus = "RemediationFailed"
                    pwdLastSet = $null
                    PasswordLastSet = $null
                    MustChangeAtLogon = $null
                    Notes = "Skipped remediation because ADMT did not produce a target user"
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
    $missing = @($results | Where-Object { $_.FinalStatus -eq "AdmtMissing" }).Count
    $remediationFailures = @($fixResults | Where-Object { $_.FinalStatus -eq "RemediationFailed" }).Count

    $summary = [ordered]@{
        RunId = $RunId
        FinalStatus = if ($failed -eq 0 -and $missing -eq 0 -and $remediationFailures -eq 0) { "AdmtTranslated" } else { "AdmtFailed" }
        FailedObjectCount = $failed
        MissingObjectCount = $missing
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
