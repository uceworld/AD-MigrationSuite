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

$precheckMap = @{}
$precheckPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")

if (Test-Path $precheckPath) {
    foreach ($precheckRow in @(Import-Csv $precheckPath)) {
        if ([string]::IsNullOrWhiteSpace($precheckRow.SamAccountName)) {
            continue
        }

        $precheckMap[$precheckRow.SamAccountName.Trim().ToUpperInvariant()] = $precheckRow
    }
}

$maxAttempts = 8
$delaySeconds = 10

Write-SuiteLog -LogPath $logPath -Message "Starting user validation for $($rows.Count) row(s)"

$results = foreach ($row in $rows) {
    $sam = $row.SamAccountName
    $notes = @()
    $finalStatus = "Unknown"
    $validated = $false

    $precheck = $null
    $key = ""
    if (-not [string]::IsNullOrWhiteSpace($sam)) {
        $key = $sam.Trim().ToUpperInvariant()
        if ($precheckMap.ContainsKey($key)) {
            $precheck = $precheckMap[$key]
        }
    }

    if ($null -ne $precheck -and $precheck.FinalStatus -eq "PrecheckSkipped") {
        [pscustomobject]@{
            SamAccountName = $sam
            FinalStatus = "Validated"
            Notes = "Validation skipped because precheck marked row as PrecheckSkipped."
        }
        continue
    }

    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $validation = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
                $config.TargetDomainFqdn,
                $sam
            ) -ScriptBlock {
                param($TargetDomainFqdn, $Sam)

                Import-Module ActiveDirectory -ErrorAction Stop

                $u = Get-ADUser -Server $TargetDomainFqdn -Identity $Sam -Properties pwdLastSet, PasswordLastSet -ErrorAction SilentlyContinue

                if ($null -eq $u) {
                    $searchBase = (Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName
                    $u = Get-ADUser -Server $TargetDomainFqdn -Filter "SamAccountName -eq '$Sam'" -SearchBase $searchBase -Properties pwdLastSet, PasswordLastSet -ErrorAction SilentlyContinue
                }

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
            }

            if ($validation.Exists -and -not $validation.MustChangeAtLogon) {
                $validated = $true
                break
            }

            if ($validation.Exists -and $validation.MustChangeAtLogon -and $attempt -eq $maxAttempts) {
                $notes += "pwdLastSet still indicates must-change-at-logon"
            }
        }
        catch {
            if ($attempt -eq $maxAttempts) {
                $notes += $_.Exception.Message
            }
        }

        if ($attempt -lt $maxAttempts) {
            Start-Sleep -Seconds $delaySeconds
        }
    }

    if ($validated) {
        $finalStatus = "Validated"
    }
    else {
        $finalStatus = "ValidationFailed"
        if (-not $notes) {
            $notes += "Target user not found after validation retry window"
        }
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
