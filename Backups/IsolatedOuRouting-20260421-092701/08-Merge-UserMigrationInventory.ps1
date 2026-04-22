param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node
$logPath = Join-Path $run.LogRoot "08-Merge-UserMigrationInventory.log"

Assert-PathExists -Path $node.InventoryFiles.Generated -Description "Generated user inventory"
Assert-PathExists -Path $node.InventoryFiles.Overrides -Description "User overrides"

$generated = @(Import-Csv $node.InventoryFiles.Generated)
$overrides = @(Import-Csv $node.InventoryFiles.Overrides)
$overrideMap = Get-InventoryKeyMap -Rows $overrides -KeyName "SamAccountName"

$defaultInScope = [bool](Get-ConfigDefault -Config $config -Name "DefaultInScopeForDiscoveredRows" -Fallback $true)

$excludeSamRegex = [string](Get-ConfigDefault -Config $config -Name "UserAutoExcludeSamAccountNameRegex" -Fallback '^(Administrator|Guest|krbtgt|DefaultAccount|WDAGUtilityAccount)$')
$excludeDisabled = [bool](Get-ConfigDefault -Config $config -Name "UserAutoExcludeDisabledAccounts" -Fallback $false)

function Get-UserPolicyExclusionReason {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [string]$SamAccountNameRegex,
        [bool]$ExcludeDisabled
    )

    if ($ExcludeDisabled -and $Row.Enabled -ne "True") {
        return "PolicyExcluded:DisabledAccount"
    }

    if (Test-MeaningfulValue -Value $SamAccountNameRegex) {
        if ($Row.SamAccountName -match $SamAccountNameRegex) {
            return "PolicyExcluded:SystemUserName"
        }
    }

    return ""
}

$merged = foreach ($row in $generated) {
    $key = $row.SamAccountName.Trim().ToUpperInvariant()
    $override = if ($overrideMap.ContainsKey($key)) { $overrideMap[$key] } else { $null }

    $operatorInScope = if ($override) { Get-ObjectPropertyValue -Object $override -PropertyName "InScope" } else { "" }
    $operatorWave = if ($override) { Get-ObjectPropertyValue -Object $override -PropertyName "Wave" } else { "" }
    $operatorBatch = if ($override) { Get-ObjectPropertyValue -Object $override -PropertyName "Batch" } else { "" }
    $targetOuOverride = if ($override) { Get-ObjectPropertyValue -Object $override -PropertyName "TargetOUOverride" } else { "" }
    $operatorNotes = if ($override) { Get-ObjectPropertyValue -Object $override -PropertyName "Notes" } else { "" }

    $policyExclusionReason = Get-UserPolicyExclusionReason -Row $row -SamAccountNameRegex $excludeSamRegex -ExcludeDisabled $excludeDisabled

    $effectiveInScope = ""
    $inScopeSource = ""

    if (Test-MeaningfulValue -Value $operatorInScope) {
        $effectiveInScope = $operatorInScope
        $inScopeSource = "OperatorOverride"
    }
    elseif (Test-MeaningfulValue -Value $policyExclusionReason) {
        $effectiveInScope = "False"
        $inScopeSource = "PolicyExcluded"
    }
    else {
        $effectiveInScope = [string]$defaultInScope
        $inScopeSource = "DefaultPolicy"
    }

    [pscustomobject]@{
        SamAccountName = $row.SamAccountName
        UserPrincipalName = $row.UserPrincipalName
        DisplayName = $row.DisplayName
        Enabled = $row.Enabled
        DistinguishedName = $row.DistinguishedName
        SourceOU = $row.SourceOU
        GivenName = $row.GivenName
        Surname = $row.Surname
        Description = $row.Description
        LandingOU = if (Test-MeaningfulValue -Value $targetOuOverride) { $targetOuOverride } else { $config.UserMigration.Admt.UserLandingOuDn }

        InScope = $effectiveInScope
        Wave = $operatorWave
        Batch = $operatorBatch

        OperatorInScopeOverride = $operatorInScope
        OperatorWaveOverride = $operatorWave
        OperatorBatchOverride = $operatorBatch

        InScopeSource = $inScopeSource
        PolicyExclusionReason = $policyExclusionReason

        AssignmentSource = if ((Test-MeaningfulValue -Value $operatorWave) -or (Test-MeaningfulValue -Value $operatorBatch)) { "OperatorOverride" } else { "" }

        PrecheckStatus = ""
        PesStatus = ""
        MigrationStatus = ""
        PasswordRemediationStatus = ""
        ValidationStatus = ""
        FinalOuRelocationStatus = ""
        LastRunId = ""
        LastSuccessfulStage = ""
        LastError = ""
        RetryCount = "0"
        UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")
        Notes = $operatorNotes
    }
}

$merged | Export-Csv -Path $node.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Merged user inventory written to $($node.InventoryFiles.Merged)"