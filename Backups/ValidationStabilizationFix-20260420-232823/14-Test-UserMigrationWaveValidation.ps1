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
$logPath = Join-Path $run.LogRoot "14-Test-UserMigrationWaveValidation.log"

Assert-PathExists -Path $WaveCsvPath -Description "Wave CSV"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory credential"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$rows = @(Import-Csv $WaveCsvPath)

Write-SuiteLog -LogPath $logPath -Message "Starting user validation for $($rows.Count) row(s)"

$results = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $notes = @()
    $finalStatus = "Unknown"

    try {
        $validation = Invoke-Command -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -ArgumentList @($config.TargetDomainFqdn, $sam) -ScriptBlock {
            param($TargetDomainFqdn, $Sam)
            Import-Module ActiveDirectory -ErrorAction Stop
            $u = Get-ADUser -Server $TargetDomainFqdn -Identity $Sam -Properties pwdLastSet, PasswordLastSet -ErrorAction SilentlyContinue

            if ($null -eq $u) {
                [pscustomobject]@{
                    Exists = $false
                    MustChangeAtLogon = $null
                }
            }
            else {
                [pscustomobject]@{
                    Exists = $true
                    MustChangeAtLogon = ($u.pwdLastSet -eq 0)
                }
            }
        } -ErrorAction Stop

        if ($validation.Exists -and -not $validation.MustChangeAtLogon) {
            $finalStatus = "Validated"
        }
        else {
            $finalStatus = "ValidationFailed"

            if (-not $validation.Exists) {
                $notes += "Target user not found"
            }

            if ($validation.MustChangeAtLogon) {
                $notes += "pwdLastSet still indicates must-change-at-logon"
            }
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

$resultPath = Join-Path $node.ResultRoot ("UserWave-ValidationResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User validation results written to $resultPath"
$results | Format-Table -AutoSize