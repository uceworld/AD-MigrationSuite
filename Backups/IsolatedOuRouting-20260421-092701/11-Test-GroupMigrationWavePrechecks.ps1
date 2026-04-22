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
$landingOuDn = $config.GroupMigration.Admt.GroupLandingOuDn

Write-SuiteLog -LogPath $logPath -Message "Starting group wave precheck for $($rows.Count) row(s)"

$precheck = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $notes = @()
    $targetOuOk = $false
    $admtReachable = $false
    $targetReachable = $false
    $sourceGroupFound = $false
    $targetCollisionFound = $false
    $finalStatus = "Unknown"

    try {
        $targetReachable = Test-TrustedWsManEndpoint -ComputerName $config.TargetDirectoryExecutionHostIp -LogPath $logPath
    }
    catch {
        $notes += "Target execution host WinRM failed: $($_.Exception.Message)"
    }

    try {
        $admtReachable = Test-TrustedWsManEndpoint -ComputerName $config.AdmtServerIp -LogPath $logPath
    }
    catch {
        $notes += "ADMT server WinRM failed: $($_.Exception.Message)"
    }

    try {
        $exists = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
            $config.TargetDomainFqdn,
            $landingOuDn
        ) -ScriptBlock {
            param(
                [string]$TargetDomainFqdn,
                [string]$LandingOuDn
            )

            Import-Module ActiveDirectory -ErrorAction Stop
            $ou = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $LandingOuDn -ErrorAction SilentlyContinue
            [bool]($null -ne $ou)
        }

        $targetOuOk = [bool]$exists
        if (-not $targetOuOk) {
            $notes += "Landing OU not found: $landingOuDn"
        }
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
            param(
                [string]$SourceDomainFqdn,
                [string]$SamAccountName
            )

            Import-Module ActiveDirectory -ErrorAction Stop

            $g = Get-ADGroup -Server $SourceDomainFqdn -Identity $SamAccountName -Properties Name,SamAccountName,GroupScope,GroupCategory,DistinguishedName -ErrorAction SilentlyContinue

            if ($null -eq $g) {
                return $null
            }

            [pscustomobject]@{
                Name = $g.Name
                SamAccountName = $g.SamAccountName
                GroupScope = $g.GroupScope
                GroupCategory = $g.GroupCategory
                DistinguishedName = $g.DistinguishedName
            }
        }

        $sourceGroupFound = ($null -ne $sourceGroup)

        if (-not $sourceGroupFound) {
            $notes += "Source group not found: $sam"
        }
    }
    catch {
        $notes += $_.Exception.Message
    }

    if ($targetReachable -and $targetOuOk -and $sourceGroupFound) {
        try {
            $collision = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
                $config.TargetDomainFqdn,
                $landingOuDn,
                $sourceGroup.Name,
                $sourceGroup.SamAccountName
            ) -ScriptBlock {
                param(
                    [string]$TargetDomainFqdn,
                    [string]$LandingOuDn,
                    [string]$SourceName,
                    [string]$SourceSam
                )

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
                $targetCollisionFound = $true
                $notes += "Target SamAccountName conflict: SamAccountName '$($sourceGroup.SamAccountName)' already exists at '$($collision.SamMatchDistinguishedName)'"
            }

            if ($collision.CnMatchFound -and ($collision.CnMatchSamAccountName -ne $sourceGroup.SamAccountName)) {
                $targetCollisionFound = $true
                $notes += "Target landing OU CN conflict: Name '$($sourceGroup.Name)' already exists as SamAccountName '$($collision.CnMatchSamAccountName)' at '$($collision.CnMatchDistinguishedName)'"
            }
        }
        catch {
            $notes += $_.Exception.Message
        }
    }

    if ($targetReachable -and $admtReachable -and $targetOuOk -and $sourceGroupFound -and (-not $targetCollisionFound)) {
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

$resultPath = Join-Path $node.ResultRoot ("GroupWave-PrecheckResults-" + $run.RunId + ".csv")
$precheck | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group precheck results written to $resultPath"
$precheck | Format-Table -AutoSize