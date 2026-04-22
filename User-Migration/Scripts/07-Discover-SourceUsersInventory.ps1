param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node
$logPath = Join-Path $run.LogRoot "07-Discover-SourceUsersInventory.log"

Assert-PathExists -Path $config.CredentialFiles.SourceDirectoryRead -Description "Source directory credential file"
$sourceCred = Import-Clixml -Path $config.CredentialFiles.SourceDirectoryRead

Write-SuiteLog -LogPath $logPath -Message "Starting remote source user discovery via $($config.SourceDirectoryExecutionHostIp)"

$rows = Invoke-TrustedRemoteCommand -ComputerName $config.SourceDirectoryExecutionHostIp -Credential $sourceCred -LogPath $logPath -ArgumentList @(
    $config.SourceDomainFqdn,
    $config.SourceDomainDn
) -ScriptBlock {
    param(
        [string]$SourceDomainFqdn,
        [string]$SourceDomainDn
    )

    Import-Module ActiveDirectory -ErrorAction Stop

    Get-ADUser -Server $SourceDomainFqdn -SearchBase $SourceDomainDn -SearchScope Subtree -LDAPFilter "(&(objectCategory=person)(objectClass=user)(sAMAccountName=*)(!(isCriticalSystemObject=TRUE)))" -Properties DistinguishedName,UserPrincipalName,Enabled,DisplayName,GivenName,Surname,Description,MemberOf |
        Sort-Object SamAccountName |
        ForEach-Object {
            [pscustomobject]@{
                SamAccountName = $_.SamAccountName
                UserPrincipalName = $_.UserPrincipalName
                DisplayName = $_.DisplayName
                Enabled = [string]$_.Enabled
                DistinguishedName = $_.DistinguishedName
                SourceOU = ($_.DistinguishedName -replace '^CN=.*?,', '')
                GivenName = $_.GivenName
                Surname = $_.Surname
                Description = $_.Description
                DiscoveredUtc = (Get-Date).ToUniversalTime().ToString("o")
            }
        }
}

$rows | Export-Csv -Path $node.InventoryFiles.Generated -NoTypeInformation -Encoding UTF8

$userCount = @($rows).Count
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Generated user inventory written to $($node.InventoryFiles.Generated)"
Write-SuiteLog -LogPath $logPath -Message "Discovered $userCount user(s)"

[pscustomobject]@{
    GeneratedFile = $node.InventoryFiles.Generated
    DiscoveredCount = $userCount
} | Format-Table -AutoSize