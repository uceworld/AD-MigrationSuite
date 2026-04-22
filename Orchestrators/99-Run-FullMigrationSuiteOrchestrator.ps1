param(
    [ValidateSet("Full","PlanOnly")]
    [string]$RunMode = "Full",
    [string]$IdentityConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$GroupWave = "",
    [string]$UserWave = "",
    [string]$ComputerWave = ""
)

$identityOrchestrator = "C:\AD-MigrationSuite\Orchestrators\99-Run-DirectoryIdentityMigrationOrchestrator.ps1"
$computerOrchestrator = "C:\AD-MigrationSuite\Orchestrators\99-Run-ComputerMigrationOrchestrator.ps1"

if (-not (Test-Path $identityOrchestrator)) {
    throw "Identity orchestrator not found: $identityOrchestrator"
}

if (-not (Test-Path $computerOrchestrator)) {
    throw "Computer wrapper orchestrator not found: $computerOrchestrator"
}

$identityArgs = @(
    "-ExecutionPolicy", "Bypass",
    "-File", $identityOrchestrator,
    "-RunMode", $RunMode,
    "-ConfigPath", $IdentityConfigPath
)

if (-not [string]::IsNullOrWhiteSpace($GroupWave)) {
    $identityArgs += "-GroupWave"
    $identityArgs += $GroupWave
}

if (-not [string]::IsNullOrWhiteSpace($UserWave)) {
    $identityArgs += "-UserWave"
    $identityArgs += $UserWave
}

& powershell @identityArgs
if ($LASTEXITCODE -ne 0) {
    throw "Groups + Users orchestration failed."
}

$computerArgs = @(
    "-ExecutionPolicy", "Bypass",
    "-File", $computerOrchestrator,
    "-RunMode", $RunMode
)

if (-not [string]::IsNullOrWhiteSpace($ComputerWave)) {
    $computerArgs += "-Wave"
    $computerArgs += $ComputerWave
}

& powershell @computerArgs
if ($LASTEXITCODE -ne 0) {
    throw "Computer orchestration failed."
}