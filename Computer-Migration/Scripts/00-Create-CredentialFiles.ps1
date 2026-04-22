$SecretRoot = "C:\AD-MigrationSuite\Computer-Migration\Secrets"

New-Item -Path $SecretRoot -ItemType Directory -Force | Out-Null

$LocalAdminCred = Get-Credential -Message "Enter local admin credential for LAB-MBR-01 and LAB-MBR-02"
$LocalAdminCred | Export-Clixml -Path "$SecretRoot\LocalAdminCred.xml"

$SourceJoinCred = Get-Credential -Message "Enter source domain credential for joining computers to admdp.local"
$SourceJoinCred | Export-Clixml -Path "$SecretRoot\SourceJoinCred.xml"

$SourceUnjoinCred = Get-Credential -Message "Enter source domain credential for unjoining computers from admdp.local"
$SourceUnjoinCred | Export-Clixml -Path "$SecretRoot\SourceUnjoinCred.xml"

$TargetJoinCred = Get-Credential -Message "Enter target domain credential for joining computers to peopleinc.local"
$TargetJoinCred | Export-Clixml -Path "$SecretRoot\TargetJoinCred.xml"

Write-Host "Credential files created successfully in $SecretRoot"
Get-ChildItem $SecretRoot
