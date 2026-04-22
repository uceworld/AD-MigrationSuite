param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [Parameter(Mandatory)][string]$WaveCsvPath,
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "11-Test-UserMigrationWavePrechecks.log"

Assert-PathExists -Path $WaveCsvPath -Description "User wave CSV"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory credential"
Assert-PathExists -Path $config.CredentialFiles.SourceDirectoryRead -Description "Source credential"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$sourceCred = Import-Clixml -Path $config.CredentialFiles.SourceDirectoryRead
$rows = @(Import-Csv $WaveCsvPath)
$landingOu = $config.UserMigration.Admt.UserLandingOuDn
$isolatedEnabled = [bool](Get-ConfigDefault -Config $config -Name "UserIsolationEnabled" -Fallback $true)

Write-SuiteLog -LogPath $logPath -Message "Starting user wave precheck for $($rows.Count) row(s)"

$results = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $notes = @()
    $targetOuOk = $false
    $admtReachable = $false
    $targetReachable = $false
    $sourcePesReachable = $false
    $pesServiceExists = $false
    $sourceUserFound = $false
    $finalStatus = "Unknown"

    $landingOu = if (Test-MeaningfulValue -Value $row.LandingOU) { $row.LandingOU } else { $config.UserMigration.Admt.UserLandingOuDn }
    $landingOuCanonical = if (Test-MeaningfulValue -Value $row.LandingOUCanonical) { $row.LandingOUCanonical } else { $config.UserMigration.Admt.UserLandingOuCanonical }
    $conflictType = ""
    $conflictObjectDn = ""
    $executionAction = ""
    $previouslyMigratedByWorkflow = if ($row.PreviouslyMigratedByWorkflow -eq "True") { "True" } else { "False" }
    $isolationApplied = "False"

    try { $targetReachable = Test-TrustedWsManEndpoint -ComputerName $config.TargetDirectoryExecutionHostIp -LogPath $logPath } catch { $notes += $_.Exception.Message }
    try { $admtReachable = Test-TrustedWsManEndpoint -ComputerName $config.AdmtServerIp -LogPath $logPath } catch { $notes += $_.Exception.Message }
    try { $sourcePesReachable = Test-TrustedWsManEndpoint -ComputerName $config.SourcePesHostIp -LogPath $logPath } catch { $notes += $_.Exception.Message }

    try {
        $targetOuOk = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
            $config.TargetDomainFqdn,
            $landingOu
        ) -ScriptBlock {
            param([string]$TargetDomainFqdn,[string]$LandingOuDn)
            Import-Module ActiveDirectory -ErrorAction Stop
            [bool](Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $LandingOuDn -ErrorAction SilentlyContinue)
        }

        if (-not $targetOuOk) { $notes += "Landing OU not found: $landingOu" }
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $pesServiceExists = Invoke-TrustedRemoteCommand -ComputerName $config.SourcePesHostIp -Credential $sourceCred -LogPath $logPath -ScriptBlock {
            [bool](Get-Service PesSvc -ErrorAction SilentlyContinue)
        }
        if (-not $pesServiceExists) { $notes += "PesSvc not found on source PES host" }
    }
    catch {
        $notes += $_.Exception.Message
    }

    $sourceUser = $null
    try {
        $sourceUser = Invoke-TrustedRemoteCommand -ComputerName $config.SourceDirectoryExecutionHostIp -Credential $sourceCred -LogPath $logPath -ArgumentList @(
            $config.SourceDomainFqdn,
            $sam
        ) -ScriptBlock {
            param([string]$SourceDomainFqdn,[string]$SamAccountName)
            Import-Module ActiveDirectory -ErrorAction Stop
            $u = Get-ADUser -Server $SourceDomainFqdn -Identity $SamAccountName -Properties Name,SamAccountName,UserPrincipalName,DistinguishedName -ErrorAction SilentlyContinue
            if ($null -eq $u) { return $null }
            [pscustomobject]@{
                Name = $u.Name
                SamAccountName = $u.SamAccountName
                UserPrincipalName = $u.UserPrincipalName
                DistinguishedName = $u.DistinguishedName
            }
        }

        $sourceUserFound = ($null -ne $sourceUser)
        if (-not $sourceUserFound) { $notes += "Source user not found: $sam" }
    }
    catch {
        $notes += $_.Exception.Message
    }

    if ($targetReachable -and $targetOuOk -and $sourceUserFound) {
        try {
            $collision = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
                $config.TargetDomainFqdn,
                $landingOu,
                $sourceUser.Name,
                $sourceUser.SamAccountName,
                $sourceUser.UserPrincipalName
            ) -ScriptBlock {
                param([string]$TargetDomainFqdn,[string]$LandingOuDn,[string]$SourceName,[string]$SourceSam,[string]$SourceUpn)
                Import-Module ActiveDirectory -ErrorAction Stop

                $samMatch = Get-ADUser -Server $TargetDomainFqdn -Filter "SamAccountName -eq '$SourceSam'" -SearchBase ((Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName) -Properties Name,SamAccountName,UserPrincipalName,DistinguishedName -ErrorAction SilentlyContinue
                $cnMatch = Get-ADUser -Server $TargetDomainFqdn -LDAPFilter "(cn=$SourceName)" -SearchBase $LandingOuDn -Properties Name,SamAccountName,UserPrincipalName,DistinguishedName -ErrorAction SilentlyContinue
                $upnMatch = $null

                if (-not [string]::IsNullOrWhiteSpace($SourceUpn)) {
                    $upnMatch = Get-ADUser -Server $TargetDomainFqdn -Filter "UserPrincipalName -eq '$SourceUpn'" -SearchBase ((Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName) -Properties Name,SamAccountName,UserPrincipalName,DistinguishedName -ErrorAction SilentlyContinue
                }

                [pscustomobject]@{
                    SamMatchFound = [bool]($null -ne $samMatch)
                    SamMatchDistinguishedName = if ($null -ne $samMatch) { $samMatch.DistinguishedName } else { "" }
                    CnMatchFound = [bool]($null -ne $cnMatch)
                    CnMatchSamAccountName = if ($null -ne $cnMatch) { $cnMatch.SamAccountName } else { "" }
                    CnMatchDistinguishedName = if ($null -ne $cnMatch) { $cnMatch.DistinguishedName } else { "" }
                    UpnMatchFound = [bool]($null -ne $upnMatch)
                    UpnMatchSamAccountName = if ($null -ne $upnMatch) { $upnMatch.SamAccountName } else { "" }
                    UpnMatchDistinguishedName = if ($null -ne $upnMatch) { $upnMatch.DistinguishedName } else { "" }
                }
            }

            if ($collision.CnMatchFound -and ($collision.CnMatchSamAccountName -ne $sourceUser.SamAccountName)) {
                $conflictType = "TargetLandingOuCnConflict"
                $conflictObjectDn = $collision.CnMatchDistinguishedName
            }
            elseif ($collision.UpnMatchFound -and ($collision.UpnMatchSamAccountName -ne $sourceUser.SamAccountName)) {
                $conflictType = "TargetUpnConflict"
                $conflictObjectDn = $collision.UpnMatchDistinguishedName
            }
            elseif ($collision.SamMatchFound -and ($collision.SamMatchDistinguishedName -notmatch [regex]::Escape($landingOu))) {
                $conflictType = "TargetSamAccountNameConflict"
                $conflictObjectDn = $collision.SamMatchDistinguishedName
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
                elseif ($conflictType -in @("TargetLandingOuCnConflict","TargetUpnConflict")) {
                    if ($isolatedEnabled) {
                    $executionAction = "RerouteToIsolatedOu"
                    $landingOu = $config.UserMigration.Admt.UserIsolatedLandingOuDn
                    $landingOuCanonical = $config.UserMigration.Admt.UserIsolatedLandingOuCanonical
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
        if ($targetReachable -and $admtReachable -and $sourcePesReachable -and $targetOuOk -and $pesServiceExists -and $sourceUserFound) {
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

$resultPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User precheck results written to $resultPath"
$results | Format-Table -AutoSize

