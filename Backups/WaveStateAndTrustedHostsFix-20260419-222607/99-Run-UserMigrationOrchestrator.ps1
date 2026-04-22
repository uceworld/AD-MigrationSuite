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
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "99-Run-UserMigrationOrchestrator.log"
$state = Initialize-RunState -RunStatePath $run.RunStatePath -RunId $run.RunId -RunMode $RunMode

Write-SuiteLog -LogPath $logPath -Message "Starting user orchestrator RunId=$($run.RunId) RunMode=$RunMode"

try {
    if (-not (Test-Path $node.InventoryFiles.Generated) -and [bool]$config.Defaults.AutoDiscoverIfGeneratedMissing) {
        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "07-Discover-SourceUsersInventory.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    }

    Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "08-Merge-UserMigrationInventory.ps1") -Arguments @{ ConfigPath = $ConfigPath }
    Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "10-Plan-UserMigrationWaves.ps1") -Arguments @{ ConfigPath = $ConfigPath }

    if ($RunMode -eq "PlanOnly") {
        Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "PlanOnly completed successfully"
        exit 0
    }

    $merged = @(Import-Csv $node.InventoryFiles.Merged | Where-Object { $_.InScope -eq "True" })
    if (-not $merged) { throw "No in-scope users found in merged inventory." }

    $waves = if ($Wave) { @($merged | Where-Object { $_.Wave -eq $Wave } | Group-Object Wave) } else { @($merged | Group-Object Wave | Sort-Object Name) }
    if (-not $waves) { throw "No user waves found to execute." }

    foreach ($waveGroup in $waves) {
        $waveId = $waveGroup.Name
        $waveState = Ensure-WaveState -State $state -WaveId $waveId
        $waveState.Status = "Running"
        Save-RunState -State $state -RunStatePath $run.RunStatePath

        $paths = Get-WaveArtifactPaths -WaveRoot $node.WaveArtifactRoot -ObjectPrefix "users" -WaveId $waveId

        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "11-Test-UserMigrationWavePrechecks.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            WaveCsvPath = $paths.ReadyCsv
            RunId = $run.RunId
        }

        $precheckPath = Join-Path $node.ResultRoot ("UserWave-PrecheckResults-" + $run.RunId + ".csv")
        $precheckRows = @(Import-Csv $precheckPath)
        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $precheckRows -KeyName "SamAccountName" -StageName "Precheck" -RunId $run.RunId

        if (@($precheckRows | Where-Object { $_.FinalStatus -ne "PrecheckPassed" }).Count -gt 0) {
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

        $admtRows = foreach ($row in $waveGroup.Group) {
            [pscustomobject]@{
                SamAccountName = $row.SamAccountName
                FinalStatus = "AdmtTranslated"
                Notes = "See $outcomePath"
            }
        }
        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $admtRows -KeyName "SamAccountName" -StageName "Admt" -RunId $run.RunId

        $remRows = @(Import-Csv $remediationPath)
        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $remRows -KeyName "SamAccountName" -StageName "PasswordRemediation" -RunId $run.RunId

        if (@($remRows | Where-Object { $_.FinalStatus -eq "RemediationFailed" }).Count -gt 0) {
            throw "User wave $waveId password remediation failed."
        }

        Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "14-Test-UserMigrationWaveValidation.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            WaveCsvPath = $paths.ReadyCsv
            RunId = $run.RunId
        }

        $validationPath = Join-Path $node.ResultRoot ("UserWave-ValidationResults-" + $run.RunId + ".csv")
        $validationRows = @(Import-Csv $validationPath)
        Update-InventoryStatusRows -InventoryPath $node.InventoryFiles.Merged -StatusRows $validationRows -KeyName "SamAccountName" -StageName "Validation" -RunId $run.RunId

        if (@($validationRows | Where-Object { $_.FinalStatus -ne "Validated" }).Count -gt 0) {
            throw "User wave $waveId validation failed."
        }

        if ([bool]$config.Defaults.FinalUserOuRelocationEnabled) {
            Invoke-StageScript -ScriptPath (Join-Path $node.ScriptRoot "15-Run-UserFinalOuRelocation.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                InventoryPath = $node.InventoryFiles.Merged
                RunId = $run.RunId
            }
        }

        $waveState.Status = "Completed"
        $waveState.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
        Save-RunState -State $state -RunStatePath $run.RunStatePath
        Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "User wave $waveId completed"
    }
}
catch {
    $state.Status = "Failed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath
    Write-SuiteLog -LogPath $logPath -Level ERROR -Message $_.Exception.Message
    throw
}