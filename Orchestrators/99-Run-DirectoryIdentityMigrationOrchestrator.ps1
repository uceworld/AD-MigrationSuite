param(
    [ValidateSet("Full","PlanOnly","Resume","RetryFailed")]
    [string]$RunMode = "Full",
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$GroupWave = "",
    [string]$UserWave = "",
    [switch]$StartFresh
)

$groupOrchestrator = "C:\AD-MigrationSuite\Orchestrators\99-Run-GroupMigrationOrchestrator.ps1"
$userOrchestrator = "C:\AD-MigrationSuite\Orchestrators\99-Run-UserMigrationOrchestrator.ps1"

if (-not (Test-Path $groupOrchestrator)) {
    throw "Group orchestrator not found: $groupOrchestrator"
}

if (-not (Test-Path $userOrchestrator)) {
    throw "User orchestrator not found: $userOrchestrator"
}

$groupArgs = @(
    "-ExecutionPolicy", "Bypass",
    "-File", $groupOrchestrator,
    "-RunMode", $RunMode,
    "-ConfigPath", $ConfigPath
)

if (-not [string]::IsNullOrWhiteSpace($GroupWave)) {
    $groupArgs += "-Wave"
    $groupArgs += $GroupWave
}

if ($StartFresh.IsPresent) {
    $groupArgs += "-StartFresh"
}

& powershell @groupArgs
if ($LASTEXITCODE -ne 0) {
    throw "Group migration orchestrator failed."
}

$userArgs = @(
    "-ExecutionPolicy", "Bypass",
    "-File", $userOrchestrator,
    "-RunMode", $RunMode,
    "-ConfigPath", $ConfigPath
)

if (-not [string]::IsNullOrWhiteSpace($UserWave)) {
    $userArgs += "-Wave"
    $userArgs += $UserWave
}

if ($StartFresh.IsPresent) {
    $userArgs += "-StartFresh"
}

& powershell @userArgs
if ($LASTEXITCODE -ne 0) {
    throw "User migration orchestrator failed."
}