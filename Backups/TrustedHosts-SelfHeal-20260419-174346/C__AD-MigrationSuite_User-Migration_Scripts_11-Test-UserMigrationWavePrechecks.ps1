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
    $notes = @()
    $targetOuOk = $false
    $admtReachable = $false
    $targetReachable = $false
    $sourcePesReachable = $false
    $pesServiceExists = $false
    $finalStatus = "Unknown"

    try {
        $null = Test-WSMan -ComputerName $config.TargetDirectoryExecutionHostIp -ErrorAction Stop
        $targetReachable = $true
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $null = Test-WSMan -ComputerName $config.AdmtServerIp -ErrorAction Stop
        $admtReachable = $true
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $null = Test-WSMan -ComputerName $config.SourcePesHostIp -ErrorAction Stop
        $sourcePesReachable = $true
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $targetOuOk = Invoke-Command -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -ArgumentList @($config.TargetDomainFqdn, $landingOuDn) -ScriptBlock {
            param($TargetDomainFqdn, $LandingOuDn)
            Import-Module ActiveDirectory -ErrorAction Stop
            [bool](Get-ADOrganizationalUnit -Server $TargetDomainFqdn -Identity $LandingOuDn -ErrorAction SilentlyContinue)
        } -ErrorAction Stop

        if (-not $targetOuOk) {
            $notes += "Landing OU not found: $landingOuDn"
        }
    }
    catch {
        $notes += $_.Exception.Message
    }

    try {
        $pesServiceExists = Invoke-Command -ComputerName $config.SourcePesHostIp -Credential $sourceCred -ScriptBlock {
            [bool](Get-Service PesSvc -ErrorAction SilentlyContinue)
        } -ErrorAction Stop

        if (-not $pesServiceExists) {
            $notes += "PesSvc not found on source PES host"
        }
    }
    catch {
        $notes += $_.Exception.Message
    }

    if ($targetReachable -and $admtReachable -and $sourcePesReachable -and $targetOuOk -and $pesServiceExists) {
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

$resultPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User precheck results written to $resultPath"
$results | Format-Table -AutoSize