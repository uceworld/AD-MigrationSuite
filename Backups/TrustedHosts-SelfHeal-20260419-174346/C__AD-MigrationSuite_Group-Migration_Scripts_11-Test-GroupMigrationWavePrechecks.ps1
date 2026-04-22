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

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$rows = @(Import-Csv $WaveCsvPath)

$landingOuDn = $config.GroupMigration.Admt.GroupLandingOuDn

Write-SuiteLog -LogPath $logPath -Message "Starting group wave precheck for $($rows.Count) row(s)"

$precheck = foreach ($row in $rows) {
    $notes = @()
    $targetOuOk = $false
    $admtReachable = $false
    $targetReachable = $false
    $finalStatus = "Unknown"

    try {
        $null = Test-WSMan -ComputerName $config.TargetDirectoryExecutionHostIp -ErrorAction Stop
        $targetReachable = $true
    }
    catch {
        $notes += "Target execution host WinRM failed: $($_.Exception.Message)"
    }

    try {
        $null = Test-WSMan -ComputerName $config.AdmtServerIp -ErrorAction Stop
        $admtReachable = $true
    }
    catch {
        $notes += "ADMT server WinRM failed: $($_.Exception.Message)"
    }

    try {
        $exists = Invoke-Command -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -ArgumentList @($config.TargetDomainFqdn, $landingOuDn) -ScriptBlock {
            param($TargetDomainFqdn, $LandingOuDn)
            Import-Module ActiveDirectory -ErrorAction Stop
            $ou = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $LandingOuDn -ErrorAction SilentlyContinue
            [bool]($null -ne $ou)
        } -ErrorAction Stop

        $targetOuOk = [bool]$exists
        if (-not $targetOuOk) {
            $notes += "Landing OU not found: $landingOuDn"
        }
    }
    catch {
        $notes += $_.Exception.Message
    }

    if ($targetReachable -and $admtReachable -and $targetOuOk) {
        $finalStatus = "PrecheckPassed"
    }
    else {
        $finalStatus = "PrecheckFailed"
    }

    [pscustomobject]@{
        SamAccountName = $row.SamAccountName
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $node.ResultRoot ("GroupWave-PrecheckResults-" + $run.RunId + ".csv")
$precheck | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group precheck results written to $resultPath"
$precheck | Format-Table -AutoSize