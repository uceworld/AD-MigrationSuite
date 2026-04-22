param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [Parameter(Mandatory)][string]$WaveCsvPath,
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.GroupMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "11-Test-GroupMigrationWavePrechecks.log"

Assert-PathExists -Path $WaveCsvPath -Description "Group wave CSV"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory credential"
Assert-PathExists -Path $config.CredentialFiles.SourceDirectoryRead -Description "Source credential"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$sourceCred = Import-Clixml -Path $config.CredentialFiles.SourceDirectoryRead
$rows = @(Import-Csv $WaveCsvPath)
$landingOu = $config.GroupMigration.Admt.GroupLandingOuDn
$isolatedEnabled = [bool](Get-ConfigDefault -Config $config -Name "GroupIsolationEnabled" -Fallback $true)

Write-SuiteLog -LogPath $logPath -Message "Starting group wave precheck for $($rows.Count) row(s)"

$precheck = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $notes = @()
    $targetOuOk = $false
    $admtReachable = $false
    $targetReachable = $false
    $sourceGroupFound = $false
    $finalStatus = "Unknown"

    $landingOu = if (Test-MeaningfulValue -Value $row.LandingOU) { $row.LandingOU } else { $config.GroupMigration.Admt.GroupLandingOuDn }
    $landingOuCanonical = if (Test-MeaningfulValue -Value $row.LandingOUCanonical) { $row.LandingOUCanonical } else { $config.GroupMigration.Admt.GroupLandingOuCanonical }
    $conflictType = ""
    $conflictObjectDn = ""
    $executionAction = ""
    $previouslyMigratedByWorkflow = if ($row.PreviouslyMigratedByWorkflow -eq "True") { "True" } else { "False" }
    $isolationApplied = "False"

    try { $targetReachable = Test-TrustedWsManEndpoint -ComputerName $config.TargetDirectoryExecutionHostIp -LogPath $logPath } catch { $notes += "Target execution host WinRM failed: $($_.Exception.Message)" }
    try { $admtReachable = Test-TrustedWsManEndpoint -ComputerName $config.AdmtServerIp -LogPath $logPath } catch { $notes += "ADMT server WinRM failed: $($_.Exception.Message)" }

    try {
        $exists = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
            $config.TargetDomainFqdn,
            $landingOu
        ) -ScriptBlock {
            param([string]$TargetDomainFqdn,[string]$LandingOuDn)
            Import-Module ActiveDirectory -ErrorAction Stop
            [bool](Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $LandingOuDn -ErrorAction SilentlyContinue)
        }

        $targetOuOk = [bool]$exists
        if (-not $targetOuOk) { $notes += "Landing OU not found: $landingOu" }
    }
    catch {
        $notes += $_.Exception.Message
    }

    $sourceGroup = $null
    try {
        $sourceGroup = Invoke-TrustedRemoteCommand -ComputerName $config.SourceDirectoryExecutionHostIp -Credential $sourceCred -LogPath $logPath -ArgumentList @(
            $config.SourceDomainFqdn,
            $sam
        ) -ScriptBlock {
            param([string]$SourceDomainFqdn,[string]$SamAccountName)
            Import-Module ActiveDirectory -ErrorAction Stop
            $g = Get-ADGroup -Server $SourceDomainFqdn -Identity $SamAccountName -Properties Name,SamAccountName,DistinguishedName -ErrorAction SilentlyContinue
            if ($null -eq $g) { return $null }
            [pscustomobject]@{
                Name = $g.Name
                SamAccountName = $g.SamAccountName
                DistinguishedName = $g.DistinguishedName
            }
        }

        $sourceGroupFound = ($null -ne $sourceGroup)
        if (-not $sourceGroupFound) { $notes += "Source group not found: $sam" }
    }
    catch {
        $notes += $_.Exception.Message
    }

    if ($targetReachable -and $targetOuOk -and $sourceGroupFound) {
        try {
            $collision = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
                $config.TargetDomainFqdn,
                $landingOu,
                $sourceGroup.Name,
                $sourceGroup.SamAccountName
            ) -ScriptBlock {
                param([string]$TargetDomainFqdn,[string]$LandingOuDn,[string]$SourceName,[string]$SourceSam)
                Import-Module ActiveDirectory -ErrorAction Stop

                $samMatch = Get-ADGroup -Server $TargetDomainFqdn -Filter "SamAccountName -eq '$SourceSam'" -SearchBase ((Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName) -Properties Name,SamAccountName,DistinguishedName -ErrorAction SilentlyContinue
                $cnMatch = Get-ADGroup -Server $TargetDomainFqdn -LDAPFilter "(cn=$SourceName)" -SearchBase $LandingOuDn -Properties Name,SamAccountName,DistinguishedName -ErrorAction SilentlyContinue

                [pscustomobject]@{
                    SamMatchFound = [bool]($null -ne $samMatch)
                    SamMatchDistinguishedName = if ($null -ne $samMatch) { $samMatch.DistinguishedName } else { "" }
                    CnMatchFound = [bool]($null -ne $cnMatch)
                    CnMatchSamAccountName = if ($null -ne $cnMatch) { $cnMatch.SamAccountName } else { "" }
                    CnMatchDistinguishedName = if ($null -ne $cnMatch) { $cnMatch.DistinguishedName } else { "" }
                }
            }

            if ($collision.SamMatchFound) {
                $conflictType = "TargetSamAccountNameConflict"
                $conflictObjectDn = $collision.SamMatchDistinguishedName
            }
            elseif ($collision.CnMatchFound -and ($collision.CnMatchSamAccountName -ne $sourceGroup.SamAccountName)) {
                $conflictType = "TargetLandingOuCnConflict"
                $conflictObjectDn = $collision.CnMatchDistinguishedName
            }

            if (Test-MeaningfulValue -Value $conflictType) {
                if ($conflictType -eq "TargetSamAccountNameConflict") {
                    if ($previouslyMigratedByWorkflow -eq "True") {
                        $executionAction = "SkipAlreadyMigrated"
                        $finalStatus = "PrecheckSkipped"
                        $notes += "Previously migrated by workflow. Skipping due to $conflictType at '$conflictObjectDn'"
                    }
                    else {
                        $executionAction = "FailConflict"
                        $finalStatus = "PrecheckFailed"
                        $notes += "SamAccountName conflict detected ($conflictType) at '$conflictObjectDn'"
                    }
                }
                elseif ($conflictType -eq "TargetLandingOuCnConflict") {
                    if ($isolatedEnabled) {
                        $executionAction = "RerouteToIsolatedOu"
                        $landingOu = $config.GroupMigration.Admt.GroupIsolatedLandingOuDn
                        $landingOuCanonical = $config.GroupMigration.Admt.GroupIsolatedLandingOuCanonical
                        $isolationApplied = "True"

                        try {
                            $isolatedOuResult = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
                                $config.TargetDomainFqdn,
                                $landingOu
                            ) -ScriptBlock {
                                param([string]$TargetDomainFqdn,[string]$OuDn)
                                Import-Module ActiveDirectory -ErrorAction Stop

                                $existing = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $OuDn -ErrorAction SilentlyContinue
                                if ($null -ne $existing) {
                                    [pscustomobject]@{ Exists = $true; Created = $false; DistinguishedName = $existing.DistinguishedName }
                                    return
                                }

                                $parts = $OuDn -split '(?<!\\),'
                                $domainParts = @($parts | Where-Object { $_ -like 'DC=*' })
                                $ouParts = @($parts | Where-Object { $_ -like 'OU=*' })
                                $currentPath = ($domainParts -join ',')

                                for ($idx = $ouParts.Count - 1; $idx -ge 0; $idx--) {
                                    $ouPart = $ouParts[$idx]
                                    $ouName = $ouPart.Substring(3)
                                    $candidateDn = "OU=$ouName,$currentPath"
                                    $candidate = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $candidateDn -ErrorAction SilentlyContinue

                                    if ($null -eq $candidate) {
                                        New-ADOrganizationalUnit -Server $TargetDomainFqdn -Name $ouName -Path $currentPath -ProtectedFromAccidentalDeletion:$false -ErrorAction Stop | Out-Null
                                    }

                                    $currentPath = $candidateDn
                                }

                                $finalOu = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $OuDn -ErrorAction SilentlyContinue
                                [pscustomobject]@{ Exists = [bool]($null -ne $finalOu); Created = $true; DistinguishedName = if ($null -ne $finalOu) { $finalOu.DistinguishedName } else { "" } }
                            }

                            $targetOuOk = [bool]$isolatedOuResult.Exists
                        }
                        catch {
                            $targetOuOk = $false
                            $notes += "Failed to ensure isolated OU '$landingOu': $($_.Exception.Message)"
                        }

                        if ($targetOuOk) {
                            $finalStatus = "PrecheckPassed"
                            $notes += "Conflict detected ($conflictType). Redirecting to isolated OU '$landingOu'"
                        }
                        else {
                            $executionAction = "FailConflict"
                            $finalStatus = "PrecheckFailed"
                            $notes += "Isolated OU unavailable: '$landingOu'"
                        }
                    }
                    else {
                        $executionAction = "FailConflict"
                        $finalStatus = "PrecheckFailed"
                        $notes += "Conflict detected ($conflictType) at '$conflictObjectDn'"
                    }
                }
            }
        }
        catch {
            $notes += $_.Exception.Message
        }
    }

    if ($finalStatus -eq "Unknown") {
        if ($targetReachable -and $admtReachable -and $targetOuOk -and $sourceGroupFound) {
            $finalStatus = "PrecheckPassed"
            $executionAction = "ExecuteNormally"
        }
        else {
            $finalStatus = "PrecheckFailed"
            if (-not (Test-MeaningfulValue -Value $executionAction)) {
                $executionAction = "FailPrecheck"
            }
        }
    }

    [pscustomobject]@{
        SamAccountName = $sam
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
        LandingOU = $landingOu
        LandingOUCanonical = $landingOuCanonical
        ConflictType = $conflictType
        ConflictObjectDn = $conflictObjectDn
        ExecutionAction = $executionAction
        PreviouslyMigratedByWorkflow = $previouslyMigratedByWorkflow
        IsolationApplied = $isolationApplied
    }
}

$resultPath = Join-Path $node.ResultRoot ("GroupWave-PrecheckResults-" + $run.RunId + ".csv")
$precheck | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group precheck results written to $resultPath"
$precheck | Format-Table -AutoSize

