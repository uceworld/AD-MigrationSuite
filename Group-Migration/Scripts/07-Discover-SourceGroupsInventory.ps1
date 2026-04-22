param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$groupNode = $config.GroupMigration
$run = New-IdentityRunContext -RootNode $groupNode
$logPath = Join-Path $run.LogRoot "07-Discover-SourceGroupsInventory.log"

Assert-PathExists -Path $config.CredentialFiles.SourceDirectoryRead -Description "Source directory credential file"
$sourceCred = Import-Clixml -Path $config.CredentialFiles.SourceDirectoryRead

Write-SuiteLog -LogPath $logPath -Message "Starting remote source group discovery via $($config.SourceDirectoryExecutionHostIp)"

$rows = Invoke-TrustedRemoteCommand -ComputerName $config.SourceDirectoryExecutionHostIp -Credential $sourceCred -LogPath $logPath -ArgumentList @(
    $config.SourceDomainFqdn,
    $config.SourceDomainDn
) -ScriptBlock {
    param(
        [string]$SourceDomainFqdn,
        [string]$SourceDomainDn
    )

    Import-Module ActiveDirectory -ErrorAction Stop

    Get-ADGroup -Server $SourceDomainFqdn -SearchBase $SourceDomainDn -SearchScope Subtree -LDAPFilter "(&(objectCategory=group)(sAMAccountName=*)(!(isCriticalSystemObject=TRUE)))" -Properties DistinguishedName,GroupScope,GroupCategory,Description,Name |
        Sort-Object SamAccountName |
        ForEach-Object {
            [pscustomobject]@{
                SamAccountName = $_.SamAccountName
                Name = $_.Name
                DistinguishedName = $_.DistinguishedName
                SourceOU = ($_.DistinguishedName -replace '^CN=.*?,', '')
                GroupScope = $_.GroupScope
                GroupCategory = $_.GroupCategory
                Description = $_.Description
                DiscoveredUtc = (Get-Date).ToUniversalTime().ToString("o")
            }
        }
}

$rows | Export-Csv -Path $groupNode.InventoryFiles.Generated -NoTypeInformation -Encoding UTF8

$groupCount = @($rows).Count
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Generated group inventory written to $($groupNode.InventoryFiles.Generated)"
Write-SuiteLog -LogPath $logPath -Message "Discovered $groupCount group(s)"

[pscustomobject]@{
    GeneratedFile = $groupNode.InventoryFiles.Generated
    DiscoveredCount = $groupCount
} | Format-Table -AutoSize