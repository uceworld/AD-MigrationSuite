param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json"
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.GroupMigration
$run = New-IdentityRunContext -RootNode $node
$logPath = Join-Path $run.LogRoot "10-Plan-GroupMigrationWaves.log"

Assert-PathExists -Path $node.InventoryFiles.Merged -Description "Merged group inventory"

$inventory = @(Import-Csv $node.InventoryFiles.Merged)
$waveRoot = $node.WaveArtifactRoot

New-Item -Path $waveRoot -ItemType Directory -Force | Out-Null
Get-ChildItem -Path $waveRoot -Force -ErrorAction SilentlyContinue | ForEach-Object {
    Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
}

$autoAssign = [bool](Get-ConfigDefault -Config $config -Name "AutoAssignWavesForUnassignedRows" -Fallback $true)
$autoWaveSize = [int](Get-ConfigDefault -Config $config -Name "AutoWaveSize" -Fallback 500)
$autoBatchSize = [int](Get-ConfigDefault -Config $config -Name "AutoBatchSize" -Fallback 500)
$waveStart = [int](Get-ConfigDefault -Config $config -Name "WaveStartNumber" -Fallback 1)
$batchStart = [int](Get-ConfigDefault -Config $config -Name "BatchStartNumber" -Fallback 1)
$wavePad = [int](Get-ConfigDefault -Config $config -Name "WaveNumberPadding" -Fallback 3)
$batchPad = [int](Get-ConfigDefault -Config $config -Name "BatchNumberPadding" -Fallback 3)

$scoped = @($inventory | Where-Object { $_.InScope -eq "True" } | Sort-Object SourceOU, SamAccountName)

if ($autoAssign) {
    $waveIndex = 0
    $batchIndex = 0

    foreach ($row in $scoped) {
        $hasWave = Test-MeaningfulValue -Value $row.Wave
        $hasBatch = Test-MeaningfulValue -Value $row.Batch

        if ($hasWave -and $hasBatch) {
            $row.AssignmentSource = "OperatorOverride"
            continue
        }

        if (-not $hasWave) {
            $waveNumber = $waveStart + [math]::Floor($waveIndex / $autoWaveSize)
            $row.Wave = New-PaddedNumber -Number $waveNumber -Padding $wavePad
            $row.AssignmentSource = "AutoAssigned"
        }

        if (-not $hasBatch) {
            $batchNumber = $batchStart + [math]::Floor($batchIndex / $autoBatchSize)
            $row.Batch = New-PaddedNumber -Number $batchNumber -Padding $batchPad

            if (-not (Test-MeaningfulValue -Value $row.AssignmentSource)) {
                $row.AssignmentSource = "AutoAssigned"
            }
        }

        $waveIndex++
        $batchIndex++
    }
}

$scoped | Group-Object Wave | Sort-Object Name | ForEach-Object {
    $waveId = $_.Name
    $paths = Get-WaveArtifactPaths -WaveRoot $waveRoot -ObjectPrefix "groups" -WaveId $waveId

    New-Item -Path $paths.WaveFolder -ItemType Directory -Force | Out-Null
    New-Item -Path $paths.BatchFolder -ItemType Directory -Force | Out-Null

    $waveRows = @($_.Group)
    $waveRows | Export-Csv -Path $paths.ReadyCsv -NoTypeInformation -Encoding UTF8

    $waveRows | Group-Object Batch | Sort-Object Name | ForEach-Object {
        $batchId = $_.Name
        $batchFile = Join-Path $paths.BatchFolder ("groups-batch-" + $batchId + ".txt")
        $_.Group | Select-Object -ExpandProperty SamAccountName | Set-Content -Path $batchFile -Encoding ASCII
    }
}

$inventory | Export-Csv -Path $node.InventoryFiles.Merged -NoTypeInformation -Encoding UTF8
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Group wave artifacts generated in $waveRoot"