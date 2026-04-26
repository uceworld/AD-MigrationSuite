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

$enableSourceOuMirroring = [bool](Get-ConfigDefault -Config $config -Name "EnableSourceOuMirroring" -Fallback $false)
$createMirroredTargetOusWhenMissing = [bool](Get-ConfigDefault -Config $config -Name "CreateMirroredTargetOusWhenMissing" -Fallback $false)
$useFallbackOuWhenMirroredOuMissing = [bool](Get-ConfigDefault -Config $config -Name "UseFallbackOuWhenMirroredOuMissing" -Fallback $true)
$validateResolvedTargetOuExists = [bool](Get-ConfigDefault -Config $config -Name "ValidateResolvedTargetOuExists" -Fallback $true)

Write-MigrationLog -LogPath $logPath -Message "Running OU resolution on $executionHost in mode $Mode"

$updatedInventory = Invoke-TrustedRemoteCommand -ComputerName $executionHost -Credential $targetCred -LogPath $logPath -ArgumentList @(
    $inventoryJson,
    $rulesJson,
    $config.TargetDomainDn,
    $config.Defaults.FallbackTargetOu,
    $Mode,
    $enableSourceOuMirroring,
    $createMirroredTargetOusWhenMissing,
    $useFallbackOuWhenMirroredOuMissing,
    $validateResolvedTargetOuExists
) -ScriptBlock {
    param(
        [string]$InventoryJson,
        [string]$RulesJson,
        [string]$TargetDomainDn,
        [string]$FallbackTargetOu,
        [string]$Mode,
        [bool]$EnableSourceOuMirroring,
        [bool]$CreateMirroredTargetOusWhenMissing,
        [bool]$UseFallbackOuWhenMirroredOuMissing,
        [bool]$ValidateResolvedTargetOuExists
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

    function Set-RowProperty {
        param(
            [Parameter(Mandatory = $true)][psobject]$Row,
            [Parameter(Mandatory = $true)][string]$Name,
            $Value
        )

        if ($Row.PSObject.Properties.Name -contains $Name) {
            $Row.$Name = $Value
        }
        else {
            $Row | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
        }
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

    function Test-TargetOuExists {
        param(
            [string]$OuDn
        )

        if ([string]::IsNullOrWhiteSpace($OuDn)) {
            return $false
        }

        return ($null -ne (Get-ADOrganizationalUnit -Identity $OuDn -ErrorAction SilentlyContinue))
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

            if (Test-TargetOuExists -OuDn $currentOuDn) {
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
        $resolutionNotes = @()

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

                    $ruleMirrorAllowed = ($rule.MirrorAllowed -eq "True")
                    $ruleAutoCreateAllowed = ($rule.AutoCreateAllowed -eq "True")

                    if ($ruleMirrorAllowed -and $EnableSourceOuMirroring) {
                        $mirroredOu = Resolve-MirroredTargetOu -SourceOu $row.SourceOU -TargetDomainDn $TargetDomainDn

                        if (-not [string]::IsNullOrWhiteSpace($mirroredOu)) {
                            if (Test-TargetOuExists -OuDn $mirroredOu) {
                                $resolved = $mirroredOu
                                $modeUsed = "RuleMirroredExisting"
                                break
                            }

                            if ($Mode -eq "ResolveAndCreate" -and $CreateMirroredTargetOusWhenMissing -and $ruleAutoCreateAllowed) {
                                New-TargetOuPath -OuDn $mirroredOu
                                $resolved = $mirroredOu
                                $modeUsed = "RuleMirroredCreated"
                                break
                            }

                            if ($UseFallbackOuWhenMirroredOuMissing -and -not [string]::IsNullOrWhiteSpace($rule.FallbackTargetOu)) {
                                $resolved = $rule.FallbackTargetOu
                                $modeUsed = "RuleFallbackAfterMirrorMissing"
                                $resolutionNotes += "Requested mirrored OU missing"
                                break
                            }

                            if (-not $UseFallbackOuWhenMirroredOuMissing) {
                                $resolved = $mirroredOu
                                $modeUsed = "RuleMirroredUnvalidated"
                                $resolutionNotes += "Requested mirrored OU missing"
                                break
                            }
                        }
                    }

                    if (-not $resolved -and -not [string]::IsNullOrWhiteSpace($rule.FallbackTargetOu)) {
                        $resolved = $rule.FallbackTargetOu
                        $modeUsed = "RuleFallback"
                        break
                    }
                }
            }
        }

        if (-not $resolved) {
            if ($EnableSourceOuMirroring) {
                $mirroredOu = Resolve-MirroredTargetOu -SourceOu $row.SourceOU -TargetDomainDn $TargetDomainDn

                if (-not [string]::IsNullOrWhiteSpace($mirroredOu)) {
                    if (Test-TargetOuExists -OuDn $mirroredOu) {
                        $resolved = $mirroredOu
                        $modeUsed = "GlobalMirroredExisting"
                    }
                    elseif ($Mode -eq "ResolveAndCreate" -and $CreateMirroredTargetOusWhenMissing) {
                        New-TargetOuPath -OuDn $mirroredOu
                        $resolved = $mirroredOu
                        $modeUsed = "GlobalMirroredCreated"
                    }
                    elseif ($UseFallbackOuWhenMirroredOuMissing) {
                        $resolved = $FallbackTargetOu
                        $modeUsed = "GlobalFallbackAfterMirrorMissing"
                        $resolutionNotes += "Requested mirrored OU missing"
                    }
                    else {
                        $resolved = $mirroredOu
                        $modeUsed = "GlobalMirroredUnvalidated"
                        $resolutionNotes += "Requested mirrored OU missing"
                    }
                }
            }
            else {
                $resolved = $FallbackTargetOu
                $modeUsed = "GlobalFallback"
            }
        }

        if (-not $resolved) {
            $resolved = $FallbackTargetOu
            $modeUsed = "GlobalFallback"
        }

        $resolvedExists = $true
        if ($ValidateResolvedTargetOuExists) {
            $resolvedExists = Test-TargetOuExists -OuDn $resolved
        }

        if (-not $resolvedExists) {
            if ($resolved -ne $FallbackTargetOu -and $UseFallbackOuWhenMirroredOuMissing -and (Test-TargetOuExists -OuDn $FallbackTargetOu)) {
                $resolutionNotes += "Resolved OU missing; switched to fallback OU"
                $resolved = $FallbackTargetOu
                $modeUsed = "GlobalFallbackAfterValidation"
                $resolvedExists = $true
            }
            else {
                $resolutionNotes += "Resolved OU does not exist in target AD"
            }
        }

        Set-RowProperty -Row $row -Name "TargetOUResolved" -Value $resolved
        Set-RowProperty -Row $row -Name "TargetOUResolutionMode" -Value $modeUsed
        Set-RowProperty -Row $row -Name "TargetOUResolvedExists" -Value ([string]$resolvedExists)
        Set-RowProperty -Row $row -Name "TargetOUResolutionNotes" -Value ($resolutionNotes -join "; ")
        Set-RowProperty -Row $row -Name "UpdatedUtc" -Value ((Get-Date).ToUniversalTime().ToString("o"))
    }

    $inventory
}

$updatedInventory |
    Select-Object ComputerName, DnsHostName, DistinguishedName, SourceOU, SourceDomain, TargetDomain, IPAddress, OperatingSystem, Enabled, IsDomainController, LastLogonDate, Description, Site, DiscoveredUtc, DiscoverySource, InScope, ExclusionReason, Wave, Batch, Criticality, Owner, SupportTeam, MaintenanceWindow, TargetOUOverride, PreferredLandingModel, Notes, TargetOUResolved, TargetOUResolutionMode, TargetOUResolvedExists, TargetOUResolutionNotes, InventoryStatus, PrecheckStatus, BackupStatus, MoveStatus, AdmtStatus, ValidationStatus, LastRunId, LastSuccessfulStage, LastError, RetryCount, UpdatedUtc |
    Export-Csv -Path $config.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8

Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "OU resolution completed"
$updatedInventory | Select-Object ComputerName, InScope, SourceOU, TargetOUResolved, TargetOUResolutionMode, TargetOUResolvedExists, TargetOUResolutionNotes | Format-Table -AutoSize