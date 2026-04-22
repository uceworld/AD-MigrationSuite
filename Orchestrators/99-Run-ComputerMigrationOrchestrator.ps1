param(
    [ValidateSet("Full","Resume","RetryFailed","RetryAdmt","DiscoveryOnly","PlanOnly")]
    [string]$RunMode = "Full",
    [string]$RunId = "",
    [string]$Wave = ""
)

$computerOrchestratorPath = "C:\AD-MigrationSuite\Computer-Migration\Scripts\99-Run-MigrationOrchestrator.ps1"

if (-not (Test-Path $computerOrchestratorPath)) {
    throw "Model 2.0 computer orchestrator not found: $computerOrchestratorPath"
}

$computerPowerShellArgs = @(
    "-ExecutionPolicy", "Bypass",
    "-File", $computerOrchestratorPath,
    "-RunMode", $RunMode
)

if (-not [string]::IsNullOrWhiteSpace($RunId)) {
    $computerPowerShellArgs += "-RunId"
    $computerPowerShellArgs += $RunId
}

if (-not [string]::IsNullOrWhiteSpace($Wave)) {
    $computerPowerShellArgs += "-Wave"
    $computerPowerShellArgs += $Wave
}

& powershell @computerPowerShellArgs
exit $LASTEXITCODE