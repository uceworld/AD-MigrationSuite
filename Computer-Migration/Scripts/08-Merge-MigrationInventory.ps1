param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Get-MigrationConfig -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config
$logPath = Join-Path $run.LogRoot "08-Merge-MigrationInventory.log"

Assert-PathExists -Path $config.InventoryFiles.Generated -Description "Generated inventory"
Assert-PathExists -Path $config.InventoryFiles.Overrides -Description "Overrides inventory"

$generated = @(Import-Csv $config.InventoryFiles.Generated)
$overrides = @(Import-Csv $config.InventoryFiles.Overrides)
$overrideMap = Get-InventoryRowMap -Rows $overrides -KeyProperty "ComputerName"

$existingMerged = @()
if (Test-Path $config.InventoryFiles.Merged) {
    $existingMerged = @(Import-Csv $config.InventoryFiles.Merged)
}
$existingMergedMap = Get-InventoryRowMap -Rows $existingMerged -KeyProperty "ComputerName"

$defaultInScope = [bool](Get-ConfigDefault -Config $config -Name "DefaultInScopeForDiscoveredRows" -Fallback $false)

function Get-PreservedValue {
    param(
        $ExistingRow,
        [string]$PropertyName,
        [string]$DefaultValue = ""
    )

    if ($null -ne $ExistingRow -and ($ExistingRow.PSObject.Properties.Name -contains $PropertyName)) {
        $value = $ExistingRow.$PropertyName
        if ($null -ne $value) {
            return [string]$value
        }
    }

    return $DefaultValue
}

$merged = foreach ($row in $generated) {
    $key = $row.ComputerName.Trim().ToUpperInvariant()
    $override = if ($overrideMap.ContainsKey($key)) { $overrideMap[$key] } else { $null }
    $existing = if ($existingMergedMap.ContainsKey($key)) { $existingMergedMap[$key] } else { $null }

    $operatorInScope = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "InScope" } else { "" }
    $operatorWave = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "Wave" } else { "" }
    $operatorBatch = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "Batch" } else { "" }

    $hasExplicitInScope = Test-MeaningfulValue -Value $operatorInScope
    $hasExplicitWave = Test-MeaningfulValue -Value $operatorWave
    $hasExplicitBatch = Test-MeaningfulValue -Value $operatorBatch

    # FIX:
    # InScope must be recalculated fresh on every merge.
    # It must NOT inherit a stale prior merged value when no explicit override exists.
    $resolvedInScope = if ($hasExplicitInScope) {
        $operatorInScope
    }
    else {
        if ($defaultInScope) { "True" } else { "False" }
    }

    # Preserve prior wave/batch unless explicit operator values now exist.
    $resolvedWave = if ($hasExplicitWave) {
        $operatorWave
    }
    else {
        Get-PreservedValue -ExistingRow $existing -PropertyName "Wave" -DefaultValue ""
    }

    $resolvedBatch = if ($hasExplicitBatch) {
        $operatorBatch
    }
    else {
        Get-PreservedValue -ExistingRow $existing -PropertyName "Batch" -DefaultValue ""
    }

    [pscustomobject]@{
        ComputerName = $row.ComputerName
        DnsHostName = $row.DnsHostName
        DistinguishedName = $row.DistinguishedName
        SourceOU = $row.SourceOU
        SourceDomain = $row.SourceDomain
        TargetDomain = $config.TargetDomainFqdn
        IPAddress = $row.IPAddress
        OperatingSystem = $row.OperatingSystem
        Enabled = $row.Enabled
        IsDomainController = $row.IsDomainController
        LastLogonDate = $row.LastLogonDate
        Description = $row.Description
        Site = $row.Site
        DiscoveredUtc = $row.DiscoveredUtc
        DiscoverySource = $row.DiscoverySource

        InScope = $resolvedInScope
        ExclusionReason = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "ExclusionReason" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "ExclusionReason" -DefaultValue "" }
        Wave = $resolvedWave
        Batch = $resolvedBatch
        Criticality = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "Criticality" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "Criticality" -DefaultValue "" }
        Owner = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "Owner" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "Owner" -DefaultValue "" }
        SupportTeam = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "SupportTeam" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "SupportTeam" -DefaultValue "" }
        MaintenanceWindow = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "MaintenanceWindow" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "MaintenanceWindow" -DefaultValue "" }
        TargetOUOverride = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "TargetOUOverride" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "TargetOUOverride" -DefaultValue "" }
        PreferredLandingModel = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "PreferredLandingModel" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "PreferredLandingModel" -DefaultValue "" }
        Notes = if ($null -ne $override) { Get-ObjectPropertyValue -Object $override -PropertyName "Notes" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "Notes" -DefaultValue "" }

        OperatorInScopeOverride = if ($hasExplicitInScope) { "True" } else { "False" }
        OperatorWaveOverride = if ($hasExplicitWave) { "True" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "OperatorWaveOverride" -DefaultValue "False" }
        OperatorBatchOverride = if ($hasExplicitBatch) { "True" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "OperatorBatchOverride" -DefaultValue "False" }
        AssignmentSource = if ($hasExplicitWave -or $hasExplicitBatch) { "OperatorOverride" } else { Get-PreservedValue -ExistingRow $existing -PropertyName "AssignmentSource" -DefaultValue "" }

        TargetOUResolved = Get-PreservedValue -ExistingRow $existing -PropertyName "TargetOUResolved" -DefaultValue ""
        TargetOUResolutionMode = Get-PreservedValue -ExistingRow $existing -PropertyName "TargetOUResolutionMode" -DefaultValue ""
        InventoryStatus = "InventoryMerged"
        PrecheckStatus = Get-PreservedValue -ExistingRow $existing -PropertyName "PrecheckStatus" -DefaultValue ""
        BackupStatus = Get-PreservedValue -ExistingRow $existing -PropertyName "BackupStatus" -DefaultValue ""
        MoveStatus = Get-PreservedValue -ExistingRow $existing -PropertyName "MoveStatus" -DefaultValue ""
        AdmtStatus = Get-PreservedValue -ExistingRow $existing -PropertyName "AdmtStatus" -DefaultValue ""
        ValidationStatus = Get-PreservedValue -ExistingRow $existing -PropertyName "ValidationStatus" -DefaultValue ""
        LastRunId = Get-PreservedValue -ExistingRow $existing -PropertyName "LastRunId" -DefaultValue ""
        LastSuccessfulStage = Get-PreservedValue -ExistingRow $existing -PropertyName "LastSuccessfulStage" -DefaultValue ""
        LastError = Get-PreservedValue -ExistingRow $existing -PropertyName "LastError" -DefaultValue ""
        RetryCount = Get-PreservedValue -ExistingRow $existing -PropertyName "RetryCount" -DefaultValue "0"
        UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")
    }
}

$merged | Sort-Object ComputerName | Export-Csv -Path $config.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8
Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Merged inventory written to $($config.InventoryFiles.Merged)"

[pscustomobject]@{
    MergedFile = $config.InventoryFiles.Merged
    MergedCount = @($merged).Count
} | Format-Table -AutoSize