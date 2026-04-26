param(
    [ValidateSet("Full", "Resume", "RetryFailed", "RetryAdmt", "DiscoveryOnly", "PlanOnly", "RedeemBrokenState")]
    [string]$RunMode = "Full",
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [string]$RunId = "",
    [string]$Wave = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Initialize-MigrationAutomationBootstrap -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config -RunId $RunId
$logPath = Join-Path $run.LogRoot "99-Run-MigrationOrchestrator.log"
$state = Initialize-RunState -RunStatePath $run.RunStatePath -RunId $run.RunId -RunMode $RunMode

Write-MigrationLog -LogPath $logPath -Message "Orchestrator starting. RunId=$($run.RunId) RunMode=$RunMode"

function New-ReadyListFromRows {
    param(
        [Parameter(Mandatory)][array]$Rows,
        [Parameter(Mandatory)][string]$Path
    )

    $ready = @($Rows | Where-Object { $_.FinalStatus -eq "ReadyForAdmt" } | Select-Object -ExpandProperty ComputerName)
    $ready | Set-Content -Path $Path -Encoding ASCII
    return $ready
}

function Get-WaveInventoryRows {
    param(
        [Parameter(Mandatory)][string]$MasterInventoryPath,
        [Parameter(Mandatory)][string]$WaveId
    )

    @(Import-Csv $MasterInventoryPath | Where-Object { $_.InScope -eq "True" -and $_.Wave -eq $WaveId })
}

function Test-AllRowsStatus {
    param(
        [Parameter(Mandatory)][array]$Rows,
        [Parameter(Mandatory)][string]$PropertyName,
        [Parameter(Mandatory)][string[]]$AllowedValues
    )

    if (-not $Rows -or $Rows.Count -eq 0) {
        return $false
    }

    foreach ($row in $Rows) {
        $value = $row.$PropertyName
        if ($AllowedValues -notcontains $value) {
            return $false
        }
    }

    return $true
}

function Convert-InventoryRowsToStatusRows {
    param([Parameter(Mandatory)][array]$Rows)

    foreach ($row in $Rows) {
        [pscustomobject]@{
            ComputerName = $row.ComputerName
            IPAddress = $row.IPAddress
            FinalStatus = $row.MoveStatus
            Notes = "Derived from master inventory existing move state"
        }
    }
}

try {
    Set-GlobalStageState -State $state -StageName "Bootstrap" -Status "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    $requiredScripts = @(
        "07-Discover-SourceInventory.ps1",
        "08-Merge-MigrationInventory.ps1",
        "09-Resolve-TargetOuPaths.ps1",
        "10-Plan-MigrationWaves.ps1",
        "11-Test-MigrationWavePrechecks.ps1",
        "12-Test-MigrationWaveValidation.ps1",
        "05-Backup-ComputerState.ps1",
        "02-Start-ComputerMigration.ps1",
        "06-Run-AdmtSecurityTranslationBulk.ps1",
        "06a-Run-AdmtSecurityTranslationOnAdmtServer.ps1"
    )

    foreach ($scriptName in $requiredScripts) {
        $scriptPath = Join-Path $config.ScriptRoot $scriptName
        if (-not (Test-Path $scriptPath)) {
            throw "Required stage script missing: $scriptPath"
        }
    }

    $resumeSkipCompletedStages = [bool](Get-ConfigDefault -Config $config -Name "ResumeSkipCompletedStages" -Fallback $true)
    $enableBrokenStateRedemption = if ($RunMode -eq "RedeemBrokenState") { $true } else { [bool](Get-ConfigDefault -Config $config -Name "EnableBrokenStateRedemption" -Fallback $false) }
    $notifyOperatorOnBrokenState = [bool](Get-ConfigDefault -Config $config -Name "NotifyOperatorOnBrokenState" -Fallback $true)
    $failWaveOnBrokenStateWhenAutoRecoverDisabled = [bool](Get-ConfigDefault -Config $config -Name "FailWaveOnBrokenStateWhenAutoRecoverDisabled" -Fallback $true)

    if ($RunMode -eq "RetryAdmt") {
        Assert-PathExists -Path $config.InventoryFiles.Merged -Description "Merged inventory"
        $masterInventory = @(Import-Csv $config.InventoryFiles.Merged | Where-Object { $_.InScope -eq "True" })

        if (-not $masterInventory) {
            throw "No in-scope rows found in merged inventory. Refusing ADMT-only retry."
        }

        $waveGroups = if ($Wave) {
            @($masterInventory | Where-Object { $_.Wave -eq $Wave } | Group-Object Wave)
        }
        else {
            @($masterInventory | Group-Object Wave | Sort-Object Name)
        }

        if (-not $waveGroups) {
            throw "No waves found to execute."
        }

        foreach ($waveGroup in $waveGroups) {
            $waveId = $waveGroup.Name
            $paths = Get-WaveManifestPaths -Config $config -WaveId $waveId
            $currentWaveRows = Get-WaveInventoryRows -MasterInventoryPath $config.InventoryFiles.Merged -WaveId $waveId

            if (-not $currentWaveRows -or $currentWaveRows.Count -eq 0) {
                throw "Wave $waveId has no in-scope rows in merged inventory."
            }

            $allReadyForAdmt = Test-AllRowsStatus -Rows $currentWaveRows -PropertyName "MoveStatus" -AllowedValues @("ReadyForAdmt")
            if (-not $allReadyForAdmt) {
                throw "Wave $waveId cannot run ADMT-only retry because one or more machines are not in ReadyForAdmt move state."
            }

            Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId running ADMT-only retry path from existing merged inventory state."

            $migrationRows = @(Convert-InventoryRowsToStatusRows -Rows $currentWaveRows)

            New-Item -Path $paths.WaveFolder -ItemType Directory -Force | Out-Null
            $null = New-ReadyListFromRows -Rows $migrationRows -Path $paths.AdmtReadyList

            Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "06-Run-AdmtSecurityTranslationBulk.ps1") -Arguments @{
                ConfigPath = $ConfigPath
                ReadyListPath = $paths.AdmtReadyList
                MigrationManifestPath = $paths.MigrationManifest
                RunId = $run.RunId
            }

            $admtFolder = Join-Path $config.ResultRoot ("SecurityTranslation-" + $run.RunId)
            $admtSummary = Join-Path $admtFolder ("ADMT-SecurityTranslation-" + $run.RunId + ".txt")
            $admtOutcomeFile = Join-Path $admtFolder ("ADMT-Outcomes-" + $run.RunId + ".csv")

            Assert-PathExists -Path $admtSummary -Description "ADMT summary"

            if (Test-Path $admtOutcomeFile) {
                $admtStatusRows = @(Import-Csv $admtOutcomeFile)
            }
            else {
                $admtSummaryContent = Get-Content -Path $admtSummary -Raw
                $admtFinalStatus = "AdmtFailed"

                if ($admtSummaryContent -match 'FinalStatus:\s*AdmtTranslatedWithWarnings') {
                    $admtFinalStatus = "AdmtTranslatedWithWarnings"
                }
                elseif ($admtSummaryContent -match 'FinalStatus:\s*AdmtTranslated') {
                    $admtFinalStatus = "AdmtTranslated"
                }
                elseif ($admtSummaryContent -match 'FinalStatus:\s*AdmtFailed') {
                    $admtFinalStatus = "AdmtFailed"
                }

                $admtStatusRows = foreach ($row in $waveGroup.Group) {
                    [pscustomobject]@{
                        ComputerName = $row.ComputerName
                        FinalStatus = $admtFinalStatus
                        Notes = "See $admtSummary"
                    }
                }
            }

            Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $admtStatusRows -RunId $run.RunId -StageName "Admt"

            $admtFailures = @($admtStatusRows | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
            if ($admtFailures -gt 0) {
                throw "Wave $waveId ADMT stage failed. Review: $admtSummary"
            }

            Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Wave $waveId ADMT-only retry completed"
        }

        $state.Status = "Completed"
        Save-RunState -State $state -RunStatePath $run.RunStatePath
        Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Orchestrator completed successfully. RunId=$($run.RunId)"
        exit 0
    }

    if (-not ($config.PSObject.Properties.Name -contains "SourceDirectoryExecutionHostIp")) {
        throw "SourceDirectoryExecutionHostIp is missing from config."
    }

    if ([string]::IsNullOrWhiteSpace($config.SourceDirectoryExecutionHostIp)) {
        throw "SourceDirectoryExecutionHostIp is empty in config."
    }

    if (-not ($config.PSObject.Properties.Name -contains "TargetDirectoryExecutionHostIp")) {
        throw "TargetDirectoryExecutionHostIp is missing from config."
    }

    if ([string]::IsNullOrWhiteSpace($config.TargetDirectoryExecutionHostIp)) {
        throw "TargetDirectoryExecutionHostIp is empty in config."
    }

    $sourceDiscoveryHost = $config.SourceDirectoryExecutionHostIp
    $targetOuHost = $config.TargetDirectoryExecutionHostIp

    $generatedExists = Test-Path $config.InventoryFiles.Generated
    $discoveryNeeded = (-not $generatedExists) -or (-not [bool]$config.Defaults.UseExistingGeneratedInventoryIfPresent)

    if ($RunMode -in @("Full", "PlanOnly", "DiscoveryOnly", "Resume", "RetryFailed", "RedeemBrokenState")) {
        if ($discoveryNeeded -and [bool]$config.Defaults.AutoDiscoverIfGeneratedMissing) {
            Write-MigrationLog -LogPath $logPath -Message "Running remote inventory discovery via $sourceDiscoveryHost"
            Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "07-Discover-SourceInventory.ps1") -Arguments @{
                ConfigPath = $ConfigPath
            }
        }
        elseif (-not (Test-Path $config.InventoryFiles.Generated)) {
            throw "Generated inventory is missing and discovery is disabled by policy."
        }
    }

    if (Test-Path $config.InventoryFiles.Generated) {
        Set-GlobalStageState -State $state -StageName "Discovery" -Status "Completed"
        Save-RunState -State $state -RunStatePath $run.RunStatePath
    }
    else {
        throw "Generated inventory missing after discovery stage."
    }

    Write-MigrationLog -LogPath $logPath -Message "Running inventory merge"
    Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "08-Merge-MigrationInventory.ps1") -Arguments @{
        ConfigPath = $ConfigPath
    }
    Set-GlobalStageState -State $state -StageName "Merge" -Status "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    if ([bool]$config.Defaults.AutoResolveOu) {
        $ouMode = if ([bool]$config.Defaults.AutoCreateOu) { "ResolveAndCreate" } else { "ResolveOnly" }
        Write-MigrationLog -LogPath $logPath -Message "Running remote OU resolution via $targetOuHost in mode $ouMode"
        Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "09-Resolve-TargetOuPaths.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            Mode = $ouMode
        }
        Set-GlobalStageState -State $state -StageName "OuResolution" -Status "Completed"
    }
    else {
        Set-GlobalStageState -State $state -StageName "OuResolution" -Status "Skipped"
    }
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    Write-MigrationLog -LogPath $logPath -Message "Planning waves"
    Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "10-Plan-MigrationWaves.ps1") -Arguments @{
        ConfigPath = $ConfigPath
    }
    Set-GlobalStageState -State $state -StageName "WavePlanning" -Status "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath

    if ($RunMode -in @("DiscoveryOnly", "PlanOnly")) {
        $state.Status = "Completed"
        Save-RunState -State $state -RunStatePath $run.RunStatePath
        Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Run completed successfully at $RunMode stage"
        exit 0
    }

    Assert-PathExists -Path $config.InventoryFiles.Merged -Description "Merged inventory"
    $masterInventory = @(Import-Csv $config.InventoryFiles.Merged | Where-Object { $_.InScope -eq "True" })

    if (-not $masterInventory) {
        throw "No in-scope rows found in merged inventory. Refusing live execution."
    }

    $waveGroups = if ($Wave) {
        @($masterInventory | Where-Object { $_.Wave -eq $Wave } | Group-Object Wave)
    }
    else {
        @($masterInventory | Group-Object Wave | Sort-Object Name)
    }

    if (-not $waveGroups) {
        throw "No waves found to execute."
    }

    foreach ($waveGroup in $waveGroups) {
        $waveId = $waveGroup.Name
        $paths = Get-WaveManifestPaths -Config $config -WaveId $waveId

        Assert-PathExists -Path $paths.BackupManifest -Description "Backup manifest for wave $waveId"
        Assert-PathExists -Path $paths.MigrationManifest -Description "Migration manifest for wave $waveId"
        Assert-PathExists -Path $paths.ValidationManifest -Description "Validation manifest for wave $waveId"

        Write-MigrationLog -LogPath $logPath -Message "Starting wave $waveId"

        $currentWaveRows = Get-WaveInventoryRows -MasterInventoryPath $config.InventoryFiles.Merged -WaveId $waveId
        $retryFailedAdmt = $false

        if ($RunMode -eq "RetryFailed") {
            $allReadyForAdmt = Test-AllRowsStatus -Rows $currentWaveRows -PropertyName "MoveStatus" -AllowedValues @("ReadyForAdmt")
            $hasAdmtFailure = (@($currentWaveRows | Where-Object { $_.AdmtStatus -eq "AdmtFailed" }).Count -gt 0)
            if ($allReadyForAdmt -and $hasAdmtFailure) {
                $retryFailedAdmt = $true
                Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId entering ADMT-only retry path based on existing move state and ADMT failure."
            }
        }

        $skipPrecheck = $false
        $skipBackup = $false
        $skipMigration = $false

        if ($RunMode -eq "Resume" -or $RunMode -eq "RetryFailed") {
            if ($resumeSkipCompletedStages) {
                $skipPrecheck = Test-AllRowsStatus -Rows $currentWaveRows -PropertyName "PrecheckStatus" -AllowedValues @("PrecheckPassed")
            }
        }

        $alreadyMovedStates = @("ReadyForAdmt","JoinedTargetAwaitingBootstrap")
        $allAlreadyMoved = Test-AllRowsStatus -Rows $currentWaveRows -PropertyName "MoveStatus" -AllowedValues $alreadyMovedStates

        if (Test-AllRowsStatus -Rows $currentWaveRows -PropertyName "BackupStatus" -AllowedValues @("BackedUp","SkippedExisting")) {
            $skipBackup = $true
        }
        elseif ($allAlreadyMoved) {
            $skipBackup = $true
        }

        if ($allAlreadyMoved) {
            $skipMigration = $true
        }
        elseif (($RunMode -eq "Resume" -or $RunMode -eq "RetryFailed") -and $resumeSkipCompletedStages) {
            $skipMigration = Test-AllRowsStatus -Rows $currentWaveRows -PropertyName "MoveStatus" -AllowedValues @("ReadyForAdmt")
        }

        $migrationRows = @()

        if (-not $retryFailedAdmt) {
            if ($skipPrecheck) {
                Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId precheck skipped because all rows are already PrecheckPassed."
            }
            else {
                Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "11-Test-MigrationWavePrechecks.ps1") -Arguments @{
                    ConfigPath = $ConfigPath
                    ManifestPath = $paths.MigrationManifest
                    RunId = $run.RunId
                }

                $precheckResultPath = Join-Path $config.ResultRoot ("Wave-PrecheckResults-" + $run.RunId + ".csv")
                Assert-PathExists -Path $precheckResultPath -Description "Precheck result"
                $precheckRows = @(Import-Csv $precheckResultPath)
                Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $precheckRows -RunId $run.RunId -StageName "Precheck"

                $precheckFailures = @($precheckRows | Where-Object { $_.FinalStatus -ne "PrecheckPassed" }).Count
                if ($precheckFailures -gt 0) {
                    throw "Wave $waveId precheck failed for $precheckFailures computer(s)."
                }
            }

            if ($skipBackup) {
                Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId backup skipped because existing state indicates the machine was already backed up or moved."
            }
            else {
                Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "05-Backup-ComputerState.ps1") -Arguments @{
                    ConfigPath = $ConfigPath
                    ManifestPath = $paths.BackupManifest
                    RunId = $run.RunId
                    SkipExistingBackups = $true
                }

                $backupResultPath = Join-Path $config.RollbackBackupRoot ("Backup-ComputerState-" + $run.RunId + ".csv")
                Assert-PathExists -Path $backupResultPath -Description "Backup result"
                $backupRows = @(Import-Csv $backupResultPath)
                Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $backupRows -RunId $run.RunId -StageName "Backup"
            }

            if ($skipMigration) {
                Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId migration skipped because existing move state indicates the machine already moved."
                $currentWaveRows = Get-WaveInventoryRows -MasterInventoryPath $config.InventoryFiles.Merged -WaveId $waveId
                $migrationRows = @(Convert-InventoryRowsToStatusRows -Rows $currentWaveRows)
            }
            else {
                Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "02-Start-ComputerMigration.ps1") -Arguments @{
                    ConfigPath = $ConfigPath
                    ManifestPath = $paths.MigrationManifest
                    RunId = $run.RunId
                    EnableBrokenStateRedemption = $enableBrokenStateRedemption
                    NotifyOperatorOnBrokenState = $notifyOperatorOnBrokenState
                }

                $migrationResultPath = Join-Path $config.ResultRoot ("Phase1-MigrationResults-" + $run.RunId + ".csv")
                Assert-PathExists -Path $migrationResultPath -Description "Migration result"

                $migrationRows = @(Import-Csv $migrationResultPath)
                Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $migrationRows -RunId $run.RunId -StageName "Migration"

                $requiresRedemptionCount = @($migrationRows | Where-Object { $_.FinalStatus -eq "RequiresRedemption" }).Count
                if ($requiresRedemptionCount -gt 0 -and -not $enableBrokenStateRedemption) {
                    $message = "Wave $waveId encountered $requiresRedemptionCount broken/orphaned computer(s) that require redemption. Auto-recovery is disabled by policy."
                    if ($notifyOperatorOnBrokenState) {
                        Write-MigrationLog -LogPath $logPath -Level ERROR -Message $message
                    }

                    if ($failWaveOnBrokenStateWhenAutoRecoverDisabled) {
                        throw $message
                    }
                }
            }

            $migrationResultPath = Join-Path $config.ResultRoot ("Phase1-MigrationResults-" + $run.RunId + ".csv")
            if (-not (Test-Path $migrationResultPath)) {
                $migrationRows | Export-Csv -Path $migrationResultPath -NoTypeInformation -Encoding UTF8
            }

            $pendingBootstrapCount = @($migrationRows | Where-Object { $_.FinalStatus -eq "JoinedTargetAwaitingBootstrap" }).Count
            $readyCount = @($migrationRows | Where-Object { $_.FinalStatus -eq "ReadyForAdmt" }).Count

            if ($pendingBootstrapCount -gt 0) {
                Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId has $pendingBootstrapCount machine(s) awaiting target bootstrap/manageability recovery. Running validation recovery."

                Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "12-Test-MigrationWaveValidation.ps1") -Arguments @{
                    ConfigPath = $ConfigPath
                    ManifestPath = $paths.ValidationManifest
                    RunId = $run.RunId
                }

                $validationRecoveryPath = Join-Path $config.ResultRoot ("Wave-ValidationResults-" + $run.RunId + ".csv")
                Assert-PathExists -Path $validationRecoveryPath -Description "Recovery validation result"
                $validationRecoveryRows = @(Import-Csv $validationRecoveryPath)

                foreach ($row in $migrationRows) {
                    $match = $validationRecoveryRows | Where-Object { $_.ComputerName -eq $row.ComputerName } | Select-Object -First 1
                    if ($match -and $match.FinalStatus -eq "Validated") {
                        $row.FinalStatus = "ReadyForAdmt"
                        $row.SecureChannelOk = $true
                        $existingNotes = @()
                        if (-not [string]::IsNullOrWhiteSpace($row.Notes)) {
                            $existingNotes += $row.Notes
                        }
                        $existingNotes += "Recovered after target bootstrap/manageability returned"
                        $row.Notes = ($existingNotes -join "; ")
                    }
                }

                $migrationRows | Export-Csv -Path $migrationResultPath -NoTypeInformation -Encoding UTF8
                Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $migrationRows -RunId $run.RunId -StageName "Migration"

                $pendingBootstrapCount = @($migrationRows | Where-Object { $_.FinalStatus -eq "JoinedTargetAwaitingBootstrap" }).Count
                $readyCount = @($migrationRows | Where-Object { $_.FinalStatus -eq "ReadyForAdmt" }).Count

                if ($pendingBootstrapCount -gt 0) {
                    throw "Wave $waveId is waiting for target bootstrap/manageability recovery on $pendingBootstrapCount computer(s). Rerun after the target bootstrap/GPO has applied."
                }
            }

            if ($readyCount -eq 0) {
                Write-MigrationLog -LogPath $logPath -Level WARN -Message "Wave $waveId has no ReadyForAdmt rows from migration stage. Running recovery validation."

                Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "12-Test-MigrationWaveValidation.ps1") -Arguments @{
                    ConfigPath = $ConfigPath
                    ManifestPath = $paths.ValidationManifest
                    RunId = $run.RunId
                }

                $validationRecoveryPath = Join-Path $config.ResultRoot ("Wave-ValidationResults-" + $run.RunId + ".csv")
                Assert-PathExists -Path $validationRecoveryPath -Description "Recovery validation result"

                $validationRecoveryRows = @(Import-Csv $validationRecoveryPath)

                foreach ($row in $migrationRows) {
                    $match = $validationRecoveryRows | Where-Object { $_.ComputerName -eq $row.ComputerName } | Select-Object -First 1
                    if ($match -and $match.FinalStatus -eq "Validated") {
                        $row.FinalStatus = "ReadyForAdmt"
                        $row.SecureChannelOk = $true
                        $existingNotes = @()
                        if (-not [string]::IsNullOrWhiteSpace($row.Notes)) {
                            $existingNotes += $row.Notes
                        }
                        $existingNotes += "Recovered by validation stage after transient post-join remoting failure"
                        $row.Notes = ($existingNotes -join "; ")
                    }
                }

                $migrationRows | Export-Csv -Path $migrationResultPath -NoTypeInformation -Encoding UTF8
                Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $migrationRows -RunId $run.RunId -StageName "Migration"

                $readyCount = @($migrationRows | Where-Object { $_.FinalStatus -eq "ReadyForAdmt" }).Count
            }

            if ($readyCount -eq 0) {
                throw "Wave $waveId produced zero ReadyForAdmt computers even after recovery validation."
            }
        }
        else {
            $migrationRows = @(Convert-InventoryRowsToStatusRows -Rows $currentWaveRows)
        }

        $readyForAdmtPath = Join-Path $config.ResultRoot ("Phase1-ReadyForAdmt-" + $run.RunId + ".txt")
        $null = New-ReadyListFromRows -Rows $migrationRows -Path $readyForAdmtPath
        Copy-Item -Path $readyForAdmtPath -Destination $paths.AdmtReadyList -Force

        Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "06-Run-AdmtSecurityTranslationBulk.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            ReadyListPath = $paths.AdmtReadyList
            MigrationManifestPath = $paths.MigrationManifest
            RunId = $run.RunId
        }

        $admtFolder = Join-Path $config.ResultRoot ("SecurityTranslation-" + $run.RunId)
        $admtSummary = Join-Path $admtFolder ("ADMT-SecurityTranslation-" + $run.RunId + ".txt")
        $admtOutcomeFile = Join-Path $admtFolder ("ADMT-Outcomes-" + $run.RunId + ".csv")

        Assert-PathExists -Path $admtSummary -Description "ADMT summary"

        if (Test-Path $admtOutcomeFile) {
            $admtStatusRows = @(Import-Csv $admtOutcomeFile)
        }
        else {
            $admtSummaryContent = Get-Content -Path $admtSummary -Raw
            $admtFinalStatus = "AdmtFailed"

            if ($admtSummaryContent -match 'FinalStatus:\s*AdmtTranslatedWithWarnings') {
                $admtFinalStatus = "AdmtTranslatedWithWarnings"
            }
            elseif ($admtSummaryContent -match 'FinalStatus:\s*AdmtTranslated') {
                $admtFinalStatus = "AdmtTranslated"
            }
            elseif ($admtSummaryContent -match 'FinalStatus:\s*AdmtFailed') {
                $admtFinalStatus = "AdmtFailed"
            }

            $admtStatusRows = foreach ($row in $waveGroup.Group) {
                [pscustomobject]@{
                    ComputerName = $row.ComputerName
                    FinalStatus = $admtFinalStatus
                    Notes = "See $admtSummary"
                }
            }
        }

        Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $admtStatusRows -RunId $run.RunId -StageName "Admt"

        $admtFailures = @($admtStatusRows | Where-Object { $_.FinalStatus -eq "AdmtFailed" }).Count
        if ($admtFailures -gt 0) {
            throw "Wave $waveId ADMT stage failed. Review: $admtSummary"
        }

        Invoke-StageScript -ScriptPath (Join-Path $config.ScriptRoot "12-Test-MigrationWaveValidation.ps1") -Arguments @{
            ConfigPath = $ConfigPath
            ManifestPath = $paths.ValidationManifest
            RunId = $run.RunId
        }

        $validationResultPath = Join-Path $config.ResultRoot ("Wave-ValidationResults-" + $run.RunId + ".csv")
        Assert-PathExists -Path $validationResultPath -Description "Validation result"
        $validationRows = @(Import-Csv $validationResultPath)
        Update-MasterInventoryStage -MasterInventoryPath $config.InventoryFiles.Merged -StatusRows $validationRows -RunId $run.RunId -StageName "Validation"

        $validationFailures = @($validationRows | Where-Object { $_.FinalStatus -ne "Validated" }).Count
        if ($validationFailures -gt 0) {
            throw "Wave $waveId validation failed for $validationFailures computer(s)."
        }

        Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Wave $waveId completed"
    }

    $state.Status = "Completed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath
    Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Orchestrator completed successfully. RunId=$($run.RunId)"
}
catch {
    $state.Status = "Failed"
    Save-RunState -State $state -RunStatePath $run.RunStatePath
    Write-MigrationLog -LogPath $logPath -Level ERROR -Message $_.Exception.Message
    throw
}