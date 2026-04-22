param(
    [ValidateSet("Full","Resume","RetryFailed","PlanOnly")]
    [string]$RunMode = "Full",
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$RunId = "",
    [string]$Wave = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.GroupMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "99-Run-GroupMigrationOrchestrator.log"
$state = Initialize-RunState -RunStatePath $run.RunStatePath -RunId $run.RunId -RunMode $RunMode

Write-SuiteLog -LogPath $logPath -Message "Starting group orchestrator RunId=$($run.RunId) RunMode=$RunMode"

try {
    if (-not (Test-Path $node.InventoryFiles.Generated) -and [bool]$config.Defaults.AutoDiscoverIfGeneratedMissing) {
        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "07-Discover-SourceGroupsInventory.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    }

    Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "08-Merge-GroupMigrationInventory.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "10-Plan-GroupMigrationWaves.ps1") -Arguments @{ ConfigPath = $ConfigPath }

    if ($RunMode -eq "PlanOnly") {
        Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "PlanOnly completed successfully"
        exit 0
    }

    $merged = @(Import-Csv $node.InventoryFiles.Merged | Where-Object { $_.InScope -eq "True" })
    if (-not $merged) { throw "No in-scope groups found in merged inventory." }

    $waves = if ($Wave) { @($merged | Where-Object { $_.Wave -eq $Wave } | Group-Object Wave) } else { @($merged | Group-Object Wave | Sort-Object Name) }
    if (-not $waves) { throw "No group waves found to execute." }

    foreach ($waveGroup in $waves) {
        $waveId = $waveGroup.Name
        $waveState = Ensure-WaveState -State $state -WaveId $waveId
        $waveState.Status = "Running"
        Save-RunState -State $state -RunStatePath $run.RunStatePath

        $paths = Get-WaveArtifactPaths -WaveRoot $node.WaveArtifactRoot -ObjectPrefix "groups" -WaveId $waveId

        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "11-Test-GroupMigrationWavePrechecks.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            WaveCsvPath = $paths.ReadyCsv
            RunId = $run.RunId
        }

        $precheckPath = Join-Path $node.ResultRoot ("GroupWave-PrecheckResults-" + $run.RunId + ".csv")
        $precheckRows = @(Import-Csv $precheckPath)
        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $precheckRows -KeyName "SamAccountName" -StageName "Precheck" -RunId $run.RunId

        if (@($precheckRows | Where-Object { $_.FinalStatus -ne "PrecheckPassed" }).Count -gt 0) {
            throw "Group wave $waveId precheck failed."
        }

        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "12-Run-AdmtGroupMigrationWave.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            WaveId = $waveId
            BatchFolderPath = $paths.BatchFolder
            RunId = $run.RunId
        }

        $outcomePath = Join-Path $node.ResultRoot ("GroupAdmt-" + $run.RunId + "\group-batch-outcomes.csv")
        if (Test-Path $outcomePath) {
            $admtRows = foreach ($row in $waveGroup.Group) {
                [pscustomobject]@{
                    SamAccountName = $row.SamAccountName
                    FinalStatus = "AdmtTranslated"
                    Notes = "See $outcomePath"
                }
            }
        } else {
            throw "Group ADMT outcome file missing: $outcomePath"
        }

        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $admtRows -KeyName "SamAccountName" -StageName "Admt" -RunId $run.RunId

        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "13-Test-GroupMigrationWaveValidation.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            WaveCsvPath = $paths.ReadyCsv
            RunId = $run.RunId
        }

        $validationPath = Join-Path $node.ResultRoot ("GroupWave-ValidationResults-" + $run.RunId + ".csv")
        $validationRows = @(Import-Csv $validationPath)
        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $validationRows -KeyName "SamAccountName" -StageName "Validation" -RunId $run.RunId

        if (@($validationRows | Where-Object { $_.FinalStatus -ne "Validated" }).Count -gt 0) {
            throw "Group wave $waveId validation failed."
        }

        if ([bool]$config.Defaults.FinalGroupOuRelocationEnabled) {
            Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "14-Run-GroupFinalOuRelocation.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                InventoryPath = $node.InventoryFiles.Merged
                RunId = $run.RunId
            }
        }

        $waveState.Status = "Completed"
        $waveState.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
        Save-RunState -State $state -RunStatePath $run.RunStatePath
        Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group wave $waveId completed"
    }
}
catch {
    $state.Status = "Failed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath
    Write-SuiteLog -LogPath $logPath -Level ERROR -Message $_.Exception.Message
    throw
}