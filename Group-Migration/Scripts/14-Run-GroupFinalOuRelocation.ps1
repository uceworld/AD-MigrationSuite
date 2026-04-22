param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [Parameter(Mandatory)][string]$InventoryPath,
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.GroupMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "14-Run-GroupFinalOuRelocation.log"

Assert-PathExists -Path $InventoryPath -Description "Group merged inventory"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory credential"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$rows = @(Import-Csv $InventoryPath | Where-Object { $_.InScope -eq "True" -and $_.ValidationStatus -eq "Validated" })

Write-SuiteLog -LogPath $logPath -Message "Starting optional group final OU relocation for $($rows.Count) row(s)"

$results = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $targetOu = $row.TargetOUOverride
    $notes = @()
    $finalStatus = "Skipped"

    if (-not (Test-MeaningfulValue -Value $targetOu)) {
        [pscustomobject]@{
            SamAccountName = $sam
            FinalStatus = "Skipped"
            Notes = "No final target OU specified"
        }
        continue
    }

    try {
        Invoke-Command -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -ArgumentList @($config.TargetDomainFqdn, $sam, $targetOu) -ScriptBlock {
            param($TargetDomainFqdn, $Sam, $TargetOu)
            Import-Module ActiveDirectory -ErrorAction Stop
            $group = Get-ADGroup -Server $TargetDomainFqdn -Identity $Sam -ErrorAction Stop
            $group | Move-ADObject -TargetPath $TargetOu -Server $TargetDomainFqdn -Confirm:$false
        } -ErrorAction Stop

        $finalStatus = "FinalOuRelocated"
    }
    catch {
        $finalStatus = "FinalOuRelocationFailed"
        $notes += $_.Exception.Message
    }

    [pscustomobject]@{
        SamAccountName = $sam
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $node.ResultRoot ("GroupFinalOuRelocation-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group final OU relocation results written to $resultPath"
$results | Format-Table -AutoSize