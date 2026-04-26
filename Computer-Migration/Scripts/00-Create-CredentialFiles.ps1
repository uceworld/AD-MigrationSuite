param(
    [string]$SecretRoot = "C:\AD-MigrationSuite\Computer-Migration\Secrets"
)

$ErrorActionPreference = "Stop"

New-Item -Path $SecretRoot -ItemType Directory -Force | Out-Null

$localAdminCred = Get-Credential -Message "Enter local admin credential for source-joined validation computers"
$localAdminCred | Export-Clixml -Path (Join-Path $SecretRoot "LocalAdminCred.xml")

$sourceJoinCred = Get-Credential -Message "Enter source domain credential for joining computers to source AD"
$sourceJoinCred | Export-Clixml -Path (Join-Path $SecretRoot "SourceJoinCred.xml")

$sourceUnjoinCred = Get-Credential -Message "Enter source domain credential for unjoining computers from source AD"
$sourceUnjoinCred | Export-Clixml -Path (Join-Path $SecretRoot "SourceUnjoinCred.xml")

$targetJoinCred = Get-Credential -Message "Enter target domain credential for joining computers to Target AD"
$targetJoinCred | Export-Clixml -Path (Join-Path $SecretRoot "TargetJoinCred.xml")

Write-Host "Credential files created successfully in $SecretRoot" -ForegroundColor Green
Get-ChildItem $SecretRoot