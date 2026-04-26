param(
    [ValidateSet("Full","Resume","RetryFailed","RetryAdmt","DiscoveryOnly","PlanOnly","RedeemBrokenState")]
    [string]$RunMode = "Full",

    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [string]$RunId = "",
    [string]$Wave = "",
    [switch]$StartFresh
)

$ErrorActionPreference = "Stop"

function Get-ResumableRunId {
    param(
        [Parameter(Mandatory)][string]$ResolvedConfigPath,
        [Parameter(Mandatory)][string]$RequestedRunMode,
        [string]$ExplicitRunId,
        [bool]$ForceFresh
    )

    if ($ForceFresh -or -not [string]::IsNullOrWhiteSpace($ExplicitRunId) -or $RequestedRunMode -in @("PlanOnly","DiscoveryOnly")) {
        return ""
    }

    if (-not (Test-Path $ResolvedConfigPath)) {
        return ""
    }

    $config = Get-Content -Path $ResolvedConfigPath -Raw | ConvertFrom-Json
    if (-not ($config.PSObject.Properties.Name -contains "RunRoot")) {
        return ""
    }

    if ([string]::IsNullOrWhiteSpace([string]$config.RunRoot) -or -not (Test-Path $config.RunRoot)) {
        return ""
    }

    $latestStateFile = Get-ChildItem -Path $config.RunRoot -Recurse -Filter "run-state.json" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $latestStateFile) {
        return ""
    }

    $latestState = Get-Content -Path $latestStateFile.FullName -Raw | ConvertFrom-Json
    return [string]$latestState.RunId
}

$computerOrchestratorPath = "C:\AD-MigrationSuite\Computer-Migration\Scripts\99-Run-MigrationOrchestrator.ps1"

if (-not (Test-Path $computerOrchestratorPath)) {
    throw "Model 2.0 computer orchestrator not found: $computerOrchestratorPath"
}

$resumeRunId = Get-ResumableRunId -ResolvedConfigPath $ConfigPath -RequestedRunMode $RunMode -ExplicitRunId $RunId -ForceFresh $StartFresh.IsPresent
if (-not [string]::IsNullOrWhiteSpace($resumeRunId)) {
    $RunId = $resumeRunId
}

if (-not [string]::IsNullOrWhiteSpace($resumeRunId)) {
    Write-Host ("{0} [WARN] Resuming prior computer run-state RunId={1}" -f (Get-Date -Format s), $resumeRunId) -ForegroundColor Yellow
}

Write-Host ("{0} [INFO] Starting computer wrapper RunMode={1} RunId={2} StartFresh={3}" -f (Get-Date -Format s), $RunMode, $(if ([string]::IsNullOrWhiteSpace($RunId)) { "<new>" } else { $RunId }), $StartFresh.IsPresent)

$computerPowerShellArgs = @(
    "-ExecutionPolicy", "Bypass",
    "-File", $computerOrchestratorPath,
    "-RunMode", $RunMode,
    "-ConfigPath", $ConfigPath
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