param(
    [ValidateSet("Full","Resume","RetryFailed","PlanOnly")]
    [string]$RunMode = "Full",
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$RunId = "",
    [string]$Wave = "",
    [switch]$StartFresh
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

function Get-ResumableRunId {
    param(
        [Parameter(Mandatory)][psobject]$Node,
        [Parameter(Mandatory)][string]$RequestedRunMode,
        [string]$ExplicitRunId,
        [bool]$ForceFresh
    )

    if ($ForceFresh -or -not [string]::IsNullOrWhiteSpace($ExplicitRunId) -or $RequestedRunMode -eq "PlanOnly") {
        return ""
    }

    $latestStateFile = Get-ChildItem -Path $Node.RunRoot -Recurse -Filter "run-state.json" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($null -eq $latestStateFile) {
        return ""
    }

    $latestState = Get-Content -Path $latestStateFile.FullName -Raw | ConvertFrom-Json

    return [string]$latestState.RunId
}
$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration

$resumeRunId = Get-ResumableRunId -Node $node -RequestedRunMode $RunMode -ExplicitRunId $RunId -ForceFresh $StartFresh.IsPresent
if (-not [string]::IsNullOrWhiteSpace($resumeRunId)) {
    $RunId = $resumeRunId
}

$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "99-Run-UserMigrationOrchestrator.log"
$state = Initialize-RunState -RunStatePath $run.RunStatePath -RunId $run.RunId -RunMode $RunMode

if (-not [string]::IsNullOrWhiteSpace($resumeRunId)) {
    Write-SuiteLog -LogPath $logPath -Level WARN -Message "Resuming prior user run-state RunId=$resumeRunId"
}

Write-SuiteLog -LogPath $logPath -Message "Starting user orchestrator RunId=$($run.RunId) RunMode=$RunMode StartFresh=$($StartFresh.IsPresent)"

try {
    if (-not (Test-Path $node.InventoryFiles.Generated) -and [bool]$config.Defaults.AutoDiscoverIfGeneratedMissing) {
        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "07-Discover-SourceUsersInventory.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    }

    $state.GlobalStages.Discovery = "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "08-Merge-UserMigrationInventory.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    $state.GlobalStages.Merge = "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "10-Plan-UserMigrationWaves.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    $state.GlobalStages.Planning = "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    if ($RunMode -eq "PlanOnly") {
        $state.Status = "Completed"
        Save-RunState -State $state -RunStatePath $run.RunStatePath
        Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "PlanOnly completed successfully"
        exit 0
    }

    $merged = @(Import-Csv $node.InventoryFiles.Merged | Where-Object { $_.InScope -eq "True" })
    if (-not $merged) {
        throw "No in-scope users found in merged inventory."
    }

    $waves = if ($Wave) {
        @($merged | Where-Object { $_.Wave -eq $Wave } | Group-Object Wave)
    }
    else {
        @($merged | Group-Object Wave | Sort-Object Name)
    }

    if (-not $waves) {
        throw "No user waves found to execute."
    }

    foreach ($waveGroup in $waves) {
        $waveId = $waveGroup.Name
        $waveState = Get-WaveState -State $state -WaveId $waveId

        if (-not $StartFresh.IsPresent) {
            if ($RunMode -in @("Full","Resume","RetryFailed") -and $waveState.Status -eq "Completed") {
                Write-SuiteLog -LogPath $logPath -Level WARN -Message "Skipping already completed user wave $waveId"
                continue
            }
        }

        $waveState.Status = "Running"
        if ([string]::IsNullOrWhiteSpace($waveState.StartedUtc)) {
            $waveState.StartedUtc = (Get-Date).ToUniversalTime().ToString("o")
        }
        $waveState.LastError = ""
        Save-RunState -State $state -RunStatePath $run.RunStatePath

        $paths = Get-WaveArtifactPaths -WaveRoot $node.WaveArtifactRoot -ObjectPrefix "users" -WaveId $waveId

        try {
            $waveState.Stages.Precheck = "Running"
            Save-RunState -State $state -RunStatePath $run.RunStatePath

            Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "11-Test-UserMigrationWavePrechecks.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                WaveCsvPath = $paths.ReadyCsv
                RunId = $run.RunId
            }

            $precheckPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")
            $precheckRows = @(Import-Csv $precheckPath)
            Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $precheckRows -KeyName "SamAccountName" -StageName "Precheck" -RunId $run.RunId

            if (@($precheckRows | Where-Object { $_.ExecutionAction -eq "RerouteToIsolatedOu" }).Count -gt 0) {
                Invoke-StageScript -ScriptPath "C:\AD-MigrationSuite\Shared\04-Ensure-IsolatedLandingOus.ps1" -Arguments @{
                    Mode = "User"
                    ConfigPath = $ConfigPath
                    RunId = $run.RunId
                }
            }

            if (@($precheckRows | Where-Object { $_.FinalStatus -notin @("PrecheckPassed","PrecheckSkipped") }).Count -gt 0) {
                $waveState.Stages.Precheck = "Failed"
                throw "User wave $waveId precheck failed."
            }

            Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "11a-Ensure-PesServiceReady.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                RunId = $run.RunId
            }

            $pesRows = foreach ($r in $waveGroup.Group) {
                [pscustomobject]@{
                    SamAccountName = $r.SamAccountName
                    FinalStatus = "PesReady"
                    Notes = "PesSvc confirmed running"
                }
            }

            Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $pesRows -KeyName "SamAccountName" -StageName "Precheck" -RunId $run.RunId
            $waveState.Stages.Precheck = "Completed"
            Save-RunState -State $state -RunStatePath $run.RunStatePath

            $waveState.Stages.Admt = "Running"
            Save-RunState -State $state -RunStatePath $run.RunStatePath

            Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "12-Run-AdmtUserMigrationWave.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                WaveId = $waveId
                BatchFolderPath = $paths.BatchFolder
                RunId = $run.RunId
            }

            $outcomePath = Join-Path $node.ResultRoot ("UserAdmt-" + $run.RunId + "\user-batch-outcomes.csv")
            $remediationPath = Join-Path $node.ResultRoot ("UserAdmt-" + $run.RunId + "\user-password-remediation.csv")

            Assert-PathExists -Path $outcomePath -Description "User ADMT outcome file"
            Assert-PathExists -Path $remediationPath -Description "User password remediation file"

            $admtRows = @(Import-Csv $outcomePath)

            if (-not $admtRows) {
                $waveState.Stages.Admt = "Failed"
                throw "User wave $waveId ADMT outcome file contained no rows."
            }
            Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $admtRows -KeyName "SamAccountName" -StageName "Admt" -RunId $run.RunId

            if (@($admtRows | Where-Object { $_.FinalStatus -ne "AdmtTranslated" }).Count -gt 0) {
                $waveState.Stages.Admt = "Failed"
                throw "User wave $waveId ADMT outcome failures detected."
            }

            $waveState.Stages.Admt = "Completed"
            Save-RunState -State $state -RunStatePath $run.RunStatePath

            $remRows = @(Import-Csv $remediationPath)

            if (-not $remRows) {
                throw "User wave $waveId remediation file contained no rows."
            }
            Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $remRows -KeyName "SamAccountName" -StageName "PasswordRemediation" -RunId $run.RunId

            if (@($remRows | Where-Object { $_.FinalStatus -eq "RemediationFailed" }).Count -gt 0) {
                throw "User wave $waveId password remediation failed."
            }

            $waveState.Stages.Validation = "Running"
            Save-RunState -State $state -RunStatePath $run.RunStatePath

            Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "14-Test-UserMigrationWaveValidation.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                WaveCsvPath = $paths.ReadyCsv
                RunId = $run.RunId
            }

            $validationPath = Join-Path $node.ResultRoot ("UserWave-ValidationResults-" + $run.RunId + ".csv")
            $validationRows = @(Import-Csv $validationPath)
            Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $validationRows -KeyName "SamAccountName" -StageName "Validation" -RunId $run.RunId

            if (@($validationRows | Where-Object { $_.FinalStatus -ne "Validated" }).Count -gt 0) {
                $waveState.Stages.Validation = "Failed"
                throw "User wave $waveId validation failed."
            }

            $waveState.Stages.Validation = "Completed"

            if ([bool]$config.Defaults.FinalUserOuRelocationEnabled) {
                $waveState.Stages.FinalOuRelocation = "Running"
                Save-RunState -State $state -RunStatePath $run.RunStatePath

                Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "15-Run-UserFinalOuRelocation.ps1") -Arguments @{
                    ConfigPath = $ConfigPath
                    InventoryPath = $node.InventoryFiles.Merged
                    RunId = $run.RunId
                }

                $waveState.Stages.FinalOuRelocation = "Completed"
            }
            else {
                $waveState.Stages.FinalOuRelocation = "Skipped"
            }

            $waveState.Status = "Completed"
            $waveState.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
            $waveState.LastError = ""
            Save-RunState -State $state -RunStatePath $run.RunStatePath

            Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User wave $waveId completed"
        }
        catch {
            $waveState.Status = "Failed"
            $waveState.LastError = $_.Exception.Message
            Save-RunState -State $state -RunStatePath $run.RunStatePath
            throw
        }
    }

    $state.Status = "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath
}
catch {
    $state.Status = "Failed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath
    Write-SuiteLog -LogPath $logPath -Level ERROR -Message $_.Exception.Message
    throw
}

