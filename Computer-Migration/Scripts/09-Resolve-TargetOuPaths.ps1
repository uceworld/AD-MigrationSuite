param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [ValidateSet("AuditOnly", "ResolveOnly", "ResolveAndCreate")]
    [string]$Mode = "ResolveOnly"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Initialize-MigrationAutomationBootstrap -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config
$logPath = Join-Path $run.LogRoot "09-Resolve-TargetOuPaths.log"

Assert-PathExists -Path $config.InventoryFiles.Merged -Description "Merged inventory"
Assert-PathExists -Path $config.InventoryFiles.OuRules -Description "OU rules"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory admin credential file"

if (-not ($config.PSObject.Properties.Name -contains "TargetDirectoryExecutionHostIp")) {
    throw "TargetDirectoryExecutionHostIp is missing from config."
}

if ([string]::IsNullOrWhiteSpace($config.TargetDirectoryExecutionHostIp)) {
    throw "TargetDirectoryExecutionHostIp is empty in config."
}

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$executionHost = $config.TargetDirectoryExecutionHostIp

$inventory = @(Import-Csv $config.InventoryFiles.Merged)
$rules = @(Import-Csv $config.InventoryFiles.OuRules | Where-Object { $_.Enabled -eq "True" } | Sort-Object { [int]$_.Priority })

$inventoryJson = $inventory | ConvertTo-Json -Depth 10 -Compress
$rulesJson = $rules | ConvertTo-Json -Depth 10 -Compress

Write-MigrationLog -LogPath $logPath -Message "Running OU resolution on $executionHost in mode $Mode"

$updatedInventory = Invoke-TrustedRemoteCommand -ComputerName $executionHost -Credential $targetCred -LogPath $logPath -ArgumentList @(
    $inventoryJson,
    $rulesJson,
    $config.TargetDomainDn,
    $config.Defaults.FallbackTargetOu,
    $Mode
) -ScriptBlock {
    param(
        [string]$InventoryJson,
        [string]$RulesJson,
        [string]$TargetDomainDn,
        [string]$FallbackTargetOu,
        [string]$Mode
    )

    $ErrorActionPreference = "Stop"
    Import-Module ActiveDirectory -ErrorAction Stop

    $inventory = @()
    $parsedInventory = ConvertFrom-Json -InputObject $InventoryJson
    if ($parsedInventory -is [System.Array]) { $inventory = @($parsedInventory) } else { $inventory = @($parsedInventory) }

    $rules = @()
    $parsedRules = ConvertFrom-Json -InputObject $RulesJson
    if ($parsedRules) {
        if ($parsedRules -is [System.Array]) { $rules = @($parsedRules) } else { $rules = @($parsedRules) }
    }

    function Resolve-MirroredTargetOu {
        param(
            [string]$SourceOu,
            [string]$TargetDomainDn
        )

        if ([string]::IsNullOrWhiteSpace($SourceOu)) {
            return $null
        }

        $ouParts = @()
        foreach ($part in ($SourceOu -split ',')) {
            if ($part -match '^OU=') {
                $ouParts += $part
            }
        }

        if (-not $ouParts -or $ouParts.Count -eq 0) {
            return $null
        }

        return (($ouParts -join ',') + "," + $TargetDomainDn)
    }

    function New-TargetOuPath {
        param(
            [string]$OuDn
        )

        if ([string]::IsNullOrWhiteSpace($OuDn)) {
            return
        }

        $parts = $OuDn -split ','
        $ouOnly = @($parts | Where-Object { $_ -match '^OU=' })
        $domainOnly = @($parts | Where-Object { $_ -match '^DC=' })

        if (-not $ouOnly) {
            return
        }

        $domainDn = ($domainOnly -join ',')

        for ($index = $ouOnly.Count - 1; $index -ge 0; $index--) {
            $currentOuDn = ($ouOnly[$index..($ouOnly.Count - 1)] -join ',') + "," + $domainDn

            $existing = Get-ADOrganizationalUnit -LDAPFilter "(distinguishedName=$currentOuDn)" -ErrorAction SilentlyContinue
            if ($existing) {
                continue
            }

            $name = ($ouOnly[$index] -replace '^OU=', '')
            $path = if ($index -eq ($ouOnly.Count - 1)) {
                $domainDn
            }
            else {
                ($ouOnly[($index + 1)..($ouOnly.Count - 1)] -join ',') + "," + $domainDn
            }

            New-ADOrganizationalUnit -Name $name -Path $path -ProtectedFromAccidentalDeletion:$false -ErrorAction Stop | Out-Null
        }
    }

    foreach ($row in $inventory) {
        if ($row.InScope -ne "True") {
            continue
        }

        $resolved = $null
        $modeUsed = $null

        if (-not [string]::IsNullOrWhiteSpace($row.TargetOUOverride)) {
            $resolved = $row.TargetOUOverride
            $modeUsed = "ExplicitOverride"
        }

        if (-not $resolved) {
            foreach ($rule in $rules) {
                if ($row.SourceOU -like $rule.SourceOuPattern) {
                    if (-not [string]::IsNullOrWhiteSpace($rule.TargetOuOverride)) {
                        $resolved = $rule.TargetOuOverride
                        $modeUsed = "RuleOverride"
                        break
                    }

                    if ($rule.MirrorAllowed -eq "True") {
                        $resolved = Resolve-MirroredTargetOu -SourceOu $row.SourceOU -TargetDomainDn $TargetDomainDn
                        $modeUsed = "MirroredSourceOu"
                        break
                    }

                    if (-not [string]::IsNullOrWhiteSpace($rule.FallbackTargetOu)) {
                        $resolved = $rule.FallbackTargetOu
                        $modeUsed = "RuleFallback"
                        break
                    }
                }
            }
        }

        if (-not $resolved) {
            $resolved = Resolve-MirroredTargetOu -SourceOu $row.SourceOU -TargetDomainDn $TargetDomainDn
            if ($resolved) {
                $modeUsed = "MirroredSourceOu"
            }
        }

        if (-not $resolved) {
            $resolved = $FallbackTargetOu
            $modeUsed = "GlobalFallback"
        }

        if ($Mode -eq "ResolveAndCreate") {
            New-TargetOuPath -OuDn $resolved
        }

        $row.TargetOUResolved = $resolved
        $row.TargetOUResolutionMode = $modeUsed
        $row.UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")
    }

    $inventory
}

$updatedInventory |
    Select-Object ComputerName, DnsHostName, DistinguishedName, SourceOU, SourceDomain, TargetDomain, IPAddress, OperatingSystem, Enabled, IsDomainController, LastLogonDate, Description, Site, DiscoveredUtc, DiscoverySource, InScope, ExclusionReason, Wave, Batch, Criticality, Owner, SupportTeam, MaintenanceWindow, TargetOUOverride, PreferredLandingModel, Notes, TargetOUResolved, TargetOUResolutionMode, InventoryStatus, PrecheckStatus, BackupStatus, MoveStatus, AdmtStatus, ValidationStatus, LastRunId, LastSuccessfulStage, LastError, RetryCount, UpdatedUtc |
    Export-Csv -Path $config.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8

Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "OU resolution completed"
$updatedInventory | Select-Object ComputerName, InScope, SourceOU, TargetOUResolved, TargetOUResolutionMode | Format-Table -AutoSize