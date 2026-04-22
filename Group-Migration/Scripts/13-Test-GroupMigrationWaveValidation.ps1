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

$precheckMap = @{}
$precheckPath = Join-Path $node.ResultRoot ("GroupWave-PrecheckResults-" + $run.RunId + ".csv")

if (Test-Path $precheckPath) {
    foreach ($precheckRow in @(Import-Csv $precheckPath)) {
        if ([string]::IsNullOrWhiteSpace($precheckRow.SamAccountName)) {
            continue
        }

        $precheckMap[$precheckRow.SamAccountName.Trim().ToUpperInvariant()] = $precheckRow
    }
}

$maxAttempts = 6
$delaySeconds = 10

Write-SuiteLog -LogPath $logPath -Message "Starting group validation for $($rows.Count) row(s)"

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

                $group = Get-ADGroup -Server $TargetDomainFqdn -Identity $Sam -ErrorAction SilentlyContinue

                if ($null -eq $group) {
                    $group = Get-ADGroup -Server $TargetDomainFqdn -Filter "SamAccountName -eq '$Sam'" -SearchBase ((Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName) -ErrorAction SilentlyContinue
                }

                [pscustomobject]@{
                    Exists = [bool]($null -ne $group)
                }
            }

            if ($validation.Exists) {
                $validated = $true
                break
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
            $notes += "Target group not found after validation retry window"
        }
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
