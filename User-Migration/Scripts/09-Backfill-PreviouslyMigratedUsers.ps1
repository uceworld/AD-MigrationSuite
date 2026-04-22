param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "09-Backfill-PreviouslyMigratedUsers.log"

Assert-PathExists -Path $node.InventoryFiles.Merged -Description "Merged user inventory"
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory credential"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin
$inventory = @(Import-Csv $node.InventoryFiles.Merged)

$bulkOuDn = [string]$config.UserMigration.Admt.UserLandingOuDn
$bulkOuCanonical = [string]$config.UserMigration.Admt.UserLandingOuCanonical

$isolatedOuDn = ""
$isolatedOuCanonical = ""

if ($config.UserMigration.Admt.PSObject.Properties.Name -contains "UserIsolatedLandingOuDn") {
    $isolatedOuDn = [string]$config.UserMigration.Admt.UserIsolatedLandingOuDn
}
if ($config.UserMigration.Admt.PSObject.Properties.Name -contains "UserIsolatedLandingOuCanonical") {
    $isolatedOuCanonical = [string]$config.UserMigration.Admt.UserIsolatedLandingOuCanonical
}

Write-SuiteLog -LogPath $logPath -Message "Starting exact-match user baseline backfill"

function Ensure-RowProperty {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$Name,
        [string]$Value = ""
    )

    if (-not ($Row.PSObject.Properties.Name -contains $Name)) {
        $Row | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
    else {
        $Row.$Name = $Value
    }
}

$report = foreach ($row in $inventory) {
    $sam = [string]$row.SamAccountName

    if ([string]::IsNullOrWhiteSpace($sam)) {
        continue
    }

    $lookup = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
        $config.TargetDomainFqdn,
        $sam,
        $bulkOuDn,
        $isolatedOuDn
    ) -ScriptBlock {
        param(
            [string]$TargetDomainFqdn,
            [string]$SamAccountName,
            [string]$BulkOuDn,
            [string]$IsolatedOuDn
        )

        Import-Module ActiveDirectory -ErrorAction Stop

        $targetMatches = @(Get-ADUser -Server $TargetDomainFqdn -Filter "SamAccountName -eq '$SamAccountName'" -SearchBase ((Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName) -SearchScope Subtree -Properties DistinguishedName,SamAccountName,UserPrincipalName,Name -ErrorAction SilentlyContinue)

        if (-not $targetMatches) {
            return [pscustomobject]@{
                Result = "NoTargetMatch"
                DistinguishedName = ""
                ParentOuDn = ""
                Notes = "No target user found by exact SamAccountName"
            }
        }

        $approved = @()
        $outside = @()

        foreach ($m in $targetMatches) {
            $dn = [string]$m.DistinguishedName
            if ($dn -like "CN=*,$BulkOuDn" -or (-not [string]::IsNullOrWhiteSpace($IsolatedOuDn) -and $dn -like "CN=*,$IsolatedOuDn")) {
                $approved += $m
            }
            else {
                $outside += $m
            }
        }

        if ($approved.Count -eq 1) {
            $parentOu = $bulkOuDn
            if (-not [string]::IsNullOrWhiteSpace($IsolatedOuDn) -and $approved[0].DistinguishedName -like "CN=*,$IsolatedOuDn") {
                $parentOu = $IsolatedOuDn
            }

            return [pscustomobject]@{
                Result = "AutoBackfilled"
                DistinguishedName = [string]$approved[0].DistinguishedName
                ParentOuDn = $parentOu
                Notes = "Exact SamAccountName match found in approved workflow OU"
            }
        }

        if ($approved.Count -gt 1) {
            return [pscustomobject]@{
                Result = "NeedsReview"
                DistinguishedName = ($approved | ForEach-Object { $_.DistinguishedName }) -join " | "
                ParentOuDn = ""
                Notes = "Multiple approved-OU matches found"
            }
        }

        return [pscustomobject]@{
            Result = "NeedsReview"
            DistinguishedName = ($outside | ForEach-Object { $_.DistinguishedName }) -join " | "
            ParentOuDn = ""
            Notes = "Match exists in target AD but outside approved workflow landing/isolation OUs"
        }
    }

    if ($lookup.Result -eq "AutoBackfilled") {
        Ensure-RowProperty -Row $row -Name "MigrationStatus" -Value "AdmtTranslated"
        Ensure-RowProperty -Row $row -Name "ValidationStatus" -Value "Validated"
        Ensure-RowProperty -Row $row -Name "LastSuccessfulStage" -Value "Validation"
        Ensure-RowProperty -Row $row -Name "PreviouslyMigratedByWorkflow" -Value "True"
        Ensure-RowProperty -Row $row -Name "ExecutionAction" -Value "BaselineBackfill"
        Ensure-RowProperty -Row $row -Name "ConflictType" -Value ""
        Ensure-RowProperty -Row $row -Name "ConflictObjectDn" -Value ""
        Ensure-RowProperty -Row $row -Name "LastError" -Value ""
        Ensure-RowProperty -Row $row -Name "LastRunId" -Value "BaselineBackfill"
        Ensure-RowProperty -Row $row -Name "UpdatedUtc" -Value ((Get-Date).ToUniversalTime().ToString("o"))

        if (-not ($row.PSObject.Properties.Name -contains "PasswordRemediationStatus") -or [string]::IsNullOrWhiteSpace($row.PasswordRemediationStatus)) {
            Ensure-RowProperty -Row $row -Name "PasswordRemediationStatus" -Value "Remediated"
        }

        Ensure-RowProperty -Row $row -Name "LandingOU" -Value $lookup.ParentOuDn

        if ($lookup.ParentOuDn -eq $bulkOuDn) {
            Ensure-RowProperty -Row $row -Name "LandingOUCanonical" -Value $bulkOuCanonical
            Ensure-RowProperty -Row $row -Name "IsolationApplied" -Value "False"
        }
        elseif (-not [string]::IsNullOrWhiteSpace($isolatedOuDn) -and $lookup.ParentOuDn -eq $isolatedOuDn) {
            Ensure-RowProperty -Row $row -Name "LandingOUCanonical" -Value $isolatedOuCanonical
            Ensure-RowProperty -Row $row -Name "IsolationApplied" -Value "True"
        }
    }

    [pscustomobject]@{
        SamAccountName = $sam
        Result = $lookup.Result
        TargetDistinguishedName = $lookup.DistinguishedName
        TargetParentOu = $lookup.ParentOuDn
        Notes = $lookup.Notes
    }
}

$inventory | Export-Csv -Path $node.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8

$reportPath = Join-Path $node.ResultRoot ("UserBaselineBackfill-" + $run.RunId + ".csv")
$report | Export-Csv -Path $reportPath -NoTypeInformation -Encoding UTF8

Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User exact-match baseline backfill completed. Report: $reportPath"
$report | Group-Object Result | Select-Object Name,Count | Format-Table -AutoSize

