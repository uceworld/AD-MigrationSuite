param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Get-MigrationConfig -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config
$logPath = Join-Path $run.LogRoot "10-Plan-MigrationWaves.log"

Assert-PathExists -Path $config.InventoryFiles.Merged -Description "Merged inventory"

$inventory = @(Import-Csv $config.InventoryFiles.Merged)
$autoAssignWaves = [bool](Get-ConfigDefault -Config $config -Name "AutoAssignWavesForUnmappedRows" -Fallback $true)
$autoWaveSize = [int](Get-ConfigDefault -Config $config -Name "AutoWaveSize" -Fallback 100)
$autoBatchSize = [int](Get-ConfigDefault -Config $config -Name "AutoBatchSize" -Fallback 25)
$waveStartNumber = [int](Get-ConfigDefault -Config $config -Name "WaveStartNumber" -Fallback 1)
$batchStartNumber = [int](Get-ConfigDefault -Config $config -Name "BatchStartNumber" -Fallback 1)
$wavePadding = [int](Get-ConfigDefault -Config $config -Name "WaveNumberPadding" -Fallback 3)
$batchPadding = [int](Get-ConfigDefault -Config $config -Name "BatchNumberPadding" -Fallback 3)
$sortByRaw = Get-ConfigDefault -Config $config -Name "AutoAssignmentSortBy" -Fallback @("Site","SourceOU","ComputerName")
$preserveExistingWaveAssignments = [bool](Get-ConfigDefault -Config $config -Name "PreserveExistingWaveAssignments" -Fallback $true)
$preserveExistingBatchAssignments = [bool](Get-ConfigDefault -Config $config -Name "PreserveExistingBatchAssignments" -Fallback $true)
$allowAutoBatchWithinExplicitWave = [bool](Get-ConfigDefault -Config $config -Name "AllowAutoBatchWithinExplicitWave" -Fallback $true)

if ($autoWaveSize -lt 1) { throw "AutoWaveSize must be at least 1." }
if ($autoBatchSize -lt 1) { throw "AutoBatchSize must be at least 1." }

$sortBy = @()
foreach ($item in @($sortByRaw)) {
    if (Test-MeaningfulValue -Value $item) {
        $sortBy += [string]$item
    }
}
if ($sortBy.Count -eq 0) {
    $sortBy = @("Site","SourceOU","ComputerName")
}

function Get-RowString {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$PropertyName,
        [string]$DefaultValue = ""
    )

    Get-ObjectPropertyValue -Object $Row -PropertyName $PropertyName -DefaultValue $DefaultValue
}

function Get-RowBool {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$PropertyName
    )

    $value = Get-RowString -Row $Row -PropertyName $PropertyName -DefaultValue "False"
    return ($value -eq "True")
}

function Get-WaveNumberFromId {
    param(
        [Parameter(Mandatory)][string]$WaveId
    )

    if ($WaveId -match '^\d+$') {
        return [int]$WaveId
    }

    return $null
}

function Get-NextUnusedWaveNumber {
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[int]]$UsedNumbers,

        [Parameter(Mandatory)][int]$StartNumber
    )

    if ($null -eq $UsedNumbers) {
        $UsedNumbers = New-Object 'System.Collections.Generic.HashSet[int]'
    }

    $candidate = $StartNumber
    while ($UsedNumbers.Contains($candidate)) {
        $candidate++
    }

    return $candidate
}

function Set-RowProperty {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$PropertyName,
        $Value
    )

    if ($Row.PSObject.Properties.Name -contains $PropertyName) {
        $Row.$PropertyName = $Value
    }
    else {
        $Row | Add-Member -NotePropertyName $PropertyName -NotePropertyValue $Value
    }
}

function Set-RowAssignment {
    param(
        [Parameter(Mandatory)][psobject]$Row,
        [Parameter(Mandatory)][string]$WaveId,
        [Parameter(Mandatory)][string]$BatchId,
        [Parameter(Mandatory)][string]$AssignmentSource
    )

    Set-RowProperty -Row $Row -PropertyName "Wave" -Value $WaveId
    Set-RowProperty -Row $Row -PropertyName "Batch" -Value $BatchId
    Set-RowProperty -Row $Row -PropertyName "AssignmentSource" -Value $AssignmentSource
}

# Clear old wave artifacts so planning output reflects current grouping only
if (Test-Path $config.WaveArtifactRoot) {
    Get-ChildItem -Path $config.WaveArtifactRoot -Force -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}
New-Item -Path $config.WaveArtifactRoot -ItemType Directory -Force | Out-Null

$scopedRows = @($inventory | Where-Object { $_.InScope -eq "True" })
if ($scopedRows.Count -eq 0) {
    Write-MigrationLog -LogPath $logPath -Level WARN -Message "No in-scope rows found for wave planning."
    exit 0
}

if (-not $autoAssignWaves) {
    foreach ($row in $scopedRows) {
        if (-not (Test-MeaningfulValue -Value $row.Wave)) {
            Set-RowProperty -Row $row -PropertyName "Wave" -Value ([string](Get-ConfigDefault -Config $config -Name "DefaultWave" -Fallback "001"))
        }
        if (-not (Test-MeaningfulValue -Value $row.Batch)) {
            Set-RowProperty -Row $row -PropertyName "Batch" -Value ([string](Get-ConfigDefault -Config $config -Name "DefaultBatch" -Fallback "001"))
        }
        if (-not (Test-MeaningfulValue -Value $row.AssignmentSource)) {
            Set-RowProperty -Row $row -PropertyName "AssignmentSource" -Value "DefaultFallback"
        }
    }
}
else {
    $explicitWaveRows = @($scopedRows | Where-Object { (Get-RowBool -Row $_ -PropertyName "OperatorWaveOverride") -and (Test-MeaningfulValue -Value $_.Wave) })
    $nonExplicitWaveRows = @($scopedRows | Where-Object { -not ((Get-RowBool -Row $_ -PropertyName "OperatorWaveOverride") -and (Test-MeaningfulValue -Value $_.Wave)) })

    $usedWaveNumbers = New-Object 'System.Collections.Generic.HashSet[int]'

    foreach ($row in $explicitWaveRows) {
        $waveNumber = Get-WaveNumberFromId -WaveId ([string]$row.Wave)
        if ($null -ne $waveNumber) {
            [void]$usedWaveNumbers.Add($waveNumber)
        }
    }

    foreach ($waveGroup in ($explicitWaveRows | Group-Object Wave | Sort-Object Name)) {
        $waveId = [string]$waveGroup.Name
        $groupRows = @(Get-SortedInventoryRows -Rows @($waveGroup.Group) -SortBy $sortBy)

        $explicitBatchRows = @($groupRows | Where-Object { (Get-RowBool -Row $_ -PropertyName "OperatorBatchOverride") -and (Test-MeaningfulValue -Value $_.Batch) })
        $nonExplicitBatchRows = @($groupRows | Where-Object { -not ((Get-RowBool -Row $_ -PropertyName "OperatorBatchOverride") -and (Test-MeaningfulValue -Value $_.Batch)) })

        foreach ($row in $explicitBatchRows) {
            Set-RowAssignment -Row $row -WaveId $waveId -BatchId ([string]$row.Batch) -AssignmentSource "ExplicitOverride"
        }

        if ($allowAutoBatchWithinExplicitWave -and $nonExplicitBatchRows.Count -gt 0) {
            $batchNumber = $batchStartNumber
            $countInCurrentBatch = 0

            foreach ($row in $nonExplicitBatchRows) {
                if ($countInCurrentBatch -ge $autoBatchSize) {
                    $batchNumber++
                    $countInCurrentBatch = 0
                }

                $batchId = Format-SequenceNumber -Number $batchNumber -Padding $batchPadding
                Set-RowAssignment -Row $row -WaveId $waveId -BatchId $batchId -AssignmentSource "ExplicitWaveAutoBatch"
                $countInCurrentBatch++
            }
        }
        else {
            foreach ($row in $nonExplicitBatchRows) {
                if (-not (Test-MeaningfulValue -Value $row.Batch)) {
                    Set-RowProperty -Row $row -PropertyName "Batch" -Value (Format-SequenceNumber -Number $batchStartNumber -Padding $batchPadding)
                }
                Set-RowProperty -Row $row -PropertyName "AssignmentSource" -Value "ExplicitOverride"
            }
        }
    }

    $preservedAutoRows = @()
    $unassignedAutoRows = @()

    foreach ($row in $nonExplicitWaveRows) {
        $hasExistingWave = Test-MeaningfulValue -Value $row.Wave
        $hasExistingBatch = Test-MeaningfulValue -Value $row.Batch

        if ($preserveExistingWaveAssignments -and $preserveExistingBatchAssignments -and $hasExistingWave -and $hasExistingBatch) {
            $preservedAutoRows += $row
        }
        else {
            $unassignedAutoRows += $row
        }
    }

    foreach ($row in $preservedAutoRows) {
        $waveNumber = Get-WaveNumberFromId -WaveId ([string]$row.Wave)
        if ($null -ne $waveNumber) {
            [void]$usedWaveNumbers.Add($waveNumber)
        }
        Set-RowProperty -Row $row -PropertyName "AssignmentSource" -Value "PreservedAuto"
    }

    $sortedUnassignedAutoRows = @(Get-SortedInventoryRows -Rows $unassignedAutoRows -SortBy $sortBy)

    if ($sortedUnassignedAutoRows.Count -gt 0) {
        $currentWaveNumber = Get-NextUnusedWaveNumber -UsedNumbers $usedWaveNumbers -StartNumber $waveStartNumber
        [void]$usedWaveNumbers.Add($currentWaveNumber)

        $positionInWave = 0
        $batchNumber = $batchStartNumber
        $positionInBatch = 0

        foreach ($row in $sortedUnassignedAutoRows) {
            if ($positionInWave -ge $autoWaveSize) {
                $currentWaveNumber = Get-NextUnusedWaveNumber -UsedNumbers $usedWaveNumbers -StartNumber $waveStartNumber
                [void]$usedWaveNumbers.Add($currentWaveNumber)

                $positionInWave = 0
                $batchNumber = $batchStartNumber
                $positionInBatch = 0
            }

            if ($positionInBatch -ge $autoBatchSize) {
                $batchNumber++
                $positionInBatch = 0
            }

            $waveId = Format-SequenceNumber -Number $currentWaveNumber -Padding $wavePadding
            $batchId = Format-SequenceNumber -Number $batchNumber -Padding $batchPadding

            Set-RowAssignment -Row $row -WaveId $waveId -BatchId $batchId -AssignmentSource "AutoAssigned"

            $positionInWave++
            $positionInBatch++
        }
    }
}

$inventory | Sort-Object `
    @{ Expression = { if (Test-MeaningfulValue -Value $_.Wave) { $_.Wave } else { "ZZZ" } } }, `
    @{ Expression = { if (Test-MeaningfulValue -Value $_.Batch) { $_.Batch } else { "ZZZ" } } }, `
    ComputerName |
    Export-Csv -Path $config.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8

$plannedRows = @($inventory | Where-Object { $_.InScope -eq "True" -and (Test-MeaningfulValue -Value $_.Wave) })

$waves = $plannedRows | Group-Object Wave | Sort-Object Name

foreach ($waveGroup in $waves) {
    $wave = [string]$waveGroup.Name
    $waveFolder = Join-Path $config.WaveArtifactRoot ("Wave-" + $wave)
    New-Item -Path $waveFolder -ItemType Directory -Force | Out-Null

    $rows = @(Get-SortedInventoryRows -Rows @($waveGroup.Group) -SortBy @("Batch","ComputerName"))

    $backupCsv = Join-Path $waveFolder ("Wave-" + $wave + "-ReadyForBackup.csv")
    $migrationCsv = Join-Path $waveFolder ("Wave-" + $wave + "-ReadyForMigration.csv")
    $validationCsv = Join-Path $waveFolder ("Wave-" + $wave + "-ReadyForValidation.csv")

    $backupRows = foreach ($row in $rows) {
        [pscustomobject]@{
            ComputerName = $row.ComputerName
            IPAddress = $row.IPAddress
            Enabled = "True"
        }
    }

    $migrationRows = foreach ($row in $rows) {
        [pscustomobject]@{
            ComputerName = $row.ComputerName
            IPAddress = $row.IPAddress
            SourceDomain = $row.SourceDomain
            TargetDomain = $row.TargetDomain
            TargetOU = $row.TargetOUResolved
            Wave = $row.Wave
            Batch = $row.Batch
            Enabled = "True"
        }
    }

    $backupRows | Export-Csv -Path $backupCsv -NoTypeInformation -Encoding UTF8
    $migrationRows | Export-Csv -Path $migrationCsv -NoTypeInformation -Encoding UTF8
    $migrationRows | Export-Csv -Path $validationCsv -NoTypeInformation -Encoding UTF8

    Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Planned wave $wave artifacts in $waveFolder"
}

$waves | Select-Object Name, Count | Format-Table -AutoSize



