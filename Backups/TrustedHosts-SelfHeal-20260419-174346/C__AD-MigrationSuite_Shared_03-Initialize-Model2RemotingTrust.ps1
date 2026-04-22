param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string[]]$AdditionalComputerNames = @()
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ConfigPath)) {
    throw "Suite config not found: $ConfigPath"
}

$config = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json

$targets = @(
    $config.SourceDirectoryExecutionHostIp
    $config.TargetDirectoryExecutionHostIp
    $config.SourcePesHostIp
    $config.AdmtServerIp
) + @($AdditionalComputerNames)

$targets = @(
    $targets |
    ForEach-Object { [string]$_ } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
    Select-Object -Unique
)

$trustedHostsScript = "C:\AD-MigrationSuite\Shared\01-Ensure-WinRmTrustedHosts.ps1"

if (-not (Test-Path $trustedHostsScript)) {
    throw "TrustedHosts helper not found: $trustedHostsScript"
}

& $trustedHostsScript -ComputerNames $targets