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
$landingOuDn = $config.UserMigration.Admt.UserLandingOuDn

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
    $targetCollisionFound = $false
    $finalStatus = "Unknown"

    try {
        $targetReachable = Test-TrustedWsManEndpoint -ComputerName $config.TargetDirectoryExecutionHostIp -LogPath $logPath
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $admtReachable = Test-TrustedWsManEndpoint -ComputerName $config.AdmtServerIp -LogPath $logPath
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $sourcePesReachable = Test-TrustedWsManEndpoint -ComputerName $config.SourcePesHostIp -LogPath $logPath
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $targetOuOk = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
            $config.TargetDomainFqdn,
            $landingOuDn
        ) -ScriptBlock {
            param(
                [string]$TargetDomainFqdn,
                [string]$LandingOuDn
            )

            Import-Module ActiveDirectory -ErrorAction Stop
            [bool](Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $LandingOuDn -ErrorAction SilentlyContinue)
        }

        if (-not $targetOuOk) {
            $notes += "Landing OU not found: $landingOuDn"
        }
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $pesServiceExists = Invoke-TrustedRemoteCommand -ComputerName $config.SourcePesHostIp -Credential $sourceCred -LogPath $logPath -ScriptBlock {
            [bool](Get-Service PesSvc -ErrorAction SilentlyContinue)
        }

        if (-not $pesServiceExists) {
            $notes += "PesSvc not found on source PES host"
        }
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
            param(
                [string]$SourceDomainFqdn,
                [string]$SamAccountName
            )

            Import-Module ActiveDirectory -ErrorAction Stop

            $u = Get-ADUser -Server $SourceDomainFqdn -Identity $SamAccountName -Properties Name,SamAccountName,UserPrincipalName,DistinguishedName -ErrorAction SilentlyContinue

            if ($null -eq $u) {
                return $null
            }

            [pscustomobject]@{
                Name = $u.Name
                SamAccountName = $u.SamAccountName
                UserPrincipalName = $u.UserPrincipalName
                DistinguishedName = $u.DistinguishedName
            }
        }

        $sourceUserFound = ($null -ne $sourceUser)

        if (-not $sourceUserFound) {
            $notes += "Source user not found: $sam"
        }
    }
    catch {
        $notes += $_.Exception.Message
    }

    if ($targetReachable -and $targetOuOk -and $sourceUserFound) {
        try {
            $collision = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
                $config.TargetDomainFqdn,
                $landingOuDn,
                $sourceUser.Name,
                $sourceUser.SamAccountName,
                $sourceUser.UserPrincipalName
            ) -ScriptBlock {
                param(
                    [string]$TargetDomainFqdn,
                    [string]$LandingOuDn,
                    [string]$SourceName,
                    [string]$SourceSam,
                    [string]$SourceUpn
                )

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
                $targetCollisionFound = $true
                $notes += "Target landing OU CN conflict: Name '$($sourceUser.Name)' already exists as SamAccountName '$($collision.CnMatchSamAccountName)' at '$($collision.CnMatchDistinguishedName)'"
            }

            if ($collision.UpnMatchFound -and ($collision.UpnMatchSamAccountName -ne $sourceUser.SamAccountName)) {
                $targetCollisionFound = $true
                $notes += "Target UPN conflict: UPN '$($sourceUser.UserPrincipalName)' already exists as SamAccountName '$($collision.UpnMatchSamAccountName)' at '$($collision.UpnMatchDistinguishedName)'"
            }
        }
        catch {
            $notes += $_.Exception.Message
        }
    }

    if ($targetReachable -and $admtReachable -and $sourcePesReachable -and $targetOuOk -and $pesServiceExists -and $sourceUserFound -and (-not $targetCollisionFound)) {
        $finalStatus = "PrecheckPassed"
    }
    else {
        $finalStatus = "PrecheckFailed"
    }

    [pscustomobject]@{
        SamAccountName = $sam
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User precheck results written to $resultPath"
$results | Format-Table -AutoSize