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
$logPath = Join-Path $run.LogRoot "13-Test-GroupMigrationWaveValidation.log"

Assert-PathExists -Path $WaveCsvPath -Description "Wave CSV"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory credential"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$rows = @(Import-Csv $WaveCsvPath)

Write-SuiteLog -LogPath $logPath -Message "Starting group validation for $($rows.Count) row(s)"

$results = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $notes = @()
    $finalStatus = "Unknown"

    try {
        $exists = Invoke-Command -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -ArgumentList @($config.TargetDomainFqdn, $sam) -ScriptBlock {
            param($TargetDomainFqdn, $Sam)
            Import-Module ActiveDirectory -ErrorAction Stop
            $group = Get-ADGroup -Server $TargetDomainFqdn -Identity $Sam -ErrorAction SilentlyContinue
            [bool]($null -ne $group)
        } -ErrorAction Stop

        if ($exists) {
            $finalStatus = "Validated"
        }
        else {
            $finalStatus = "ValidationFailed"
            $notes += "Target group not found"
        }
    }
    catch {
        $finalStatus = "ValidationFailed"
        $notes += $_.Exception.Message
    }

    [pscustomobject]@{
        SamAccountName = $sam
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $node.ResultRoot ("GroupWave-ValidationResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group validation results written to $resultPath"
$results | Format-Table -AutoSize