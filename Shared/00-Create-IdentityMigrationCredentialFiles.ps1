param(
    [string]$SecretRoot = "C:\AD-MigrationSuite\Secrets"
)

$ErrorActionPreference = "Stop"
New-Item -Path $SecretRoot -ItemType Directory -Force | Out-Null

$SourceDirectoryRead = Get-Credential -Message "Enter source AD credential for source inventory discovery and PES verification"
$SourceDirectoryRead | Export-Clixml -Path (Join-Path $SecretRoot "SourceDirectoryReadCred.xml")

$TargetDirectoryAdmin = Get-Credential -Message "Enter target AD credential for OU preparation, validation, and password remediation"
$TargetDirectoryAdmin | Export-Clixml -Path (Join-Path $SecretRoot "TargetDirectoryAdminCred.xml")

$AdmtAdmin = Get-Credential -Message "Enter ADMT server credential for scheduled-task worker execution"
$AdmtAdmin | Export-Clixml -Path (Join-Path $SecretRoot "AdmtAdminCred.xml")

Write-Host "Credential files created successfully in $SecretRoot" -ForegroundColor Green
Get-ChildItem $SecretRoot