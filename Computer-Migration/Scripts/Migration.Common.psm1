Set-StrictMode -Version Latest

function Get-MigrationConfig {
    [CmdletBinding()]
    param(
        [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json"
    )

    if (-not (Test-Path $ConfigPath)) {
        throw "Migration automation config not found: $ConfigPath"
    }

    Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
}

function Get-ConfigDefault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Config,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Fallback
    )

    if ($Config.PSObject.Properties.Name -contains "Defaults") {
        if ($Config.Defaults.PSObject.Properties.Name -contains $Name) {
            return $Config.Defaults.$Name
        }
    }

    return $Fallback
}

function Test-MeaningfulValue {
    [CmdletBinding()]
    param(
        [AllowNull()]$Value
    )

    if ($null -eq $Value) {
        return $false
    }

    return (-not [string]::IsNullOrWhiteSpace([string]$Value))
}

function Get-ObjectPropertyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Object,
        [Parameter(Mandatory)][string]$PropertyName,
        [string]$DefaultValue = ""
    )

    if ($Object.PSObject.Properties.Name -contains $PropertyName) {
        $value = $Object.$PropertyName
        if ($null -ne $value) {
            return [string]$value
        }
    }

    return $DefaultValue
}

function Convert-ToSortableString {
    [CmdletBinding()]
    param(
        [AllowNull()]$Value
    )

    if ($null -eq $Value) {
        return ""
    }

    return ([string]$Value).Trim().ToUpperInvariant()
}

function Format-SequenceNumber {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Number,
        [int]$Padding = 3
    )

    return $Number.ToString(("D{0}" -f $Padding))
}

function Get-SortedInventoryRows {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [array]$Rows,

        [Parameter(Mandatory)][string[]]$SortBy
    )

    if ($null -eq $Rows -or $Rows.Count -eq 0) {
        return @()
    }

    $decorated = foreach ($row in $Rows) {
        if ($null -eq $row) {
            continue
        }

        $sortParts = @()

        foreach ($propertyName in $SortBy) {
            $sortParts += Convert-ToSortableString -Value (Get-ObjectPropertyValue -Object $row -PropertyName $propertyName -DefaultValue "")
        }

        $sortParts += Convert-ToSortableString -Value (Get-ObjectPropertyValue -Object $row -PropertyName "ComputerName" -DefaultValue "")

        [pscustomobject]@{
            SortKey = ($sortParts -join "|")
            Row = $row
        }
    }

    if ($null -eq $decorated -or @($decorated).Count -eq 0) {
        return @()
    }

    return @($decorated | Sort-Object SortKey | ForEach-Object { $_.Row })
}

function Initialize-MigrationAutomationBootstrap {
    [CmdletBinding()]
    param(
        [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json"
    )

    if (-not (Test-Path $ConfigPath)) {
        throw "Migration automation config not found. Generate it first with 00-Initialize-MigrationAutomationConfig.ps1: $ConfigPath"
    }

    $config = Get-MigrationConfig -ConfigPath $ConfigPath

    $requiredTopLevel = @(
        "ProjectRoot",
        "ConfigRoot",
        "LogRoot",
        "ResultRoot",
        "RollbackBackupRoot",
        "RunRoot",
        "ScriptRoot",
        "SecretRoot",
        "WaveArtifactRoot",
        "SourceDomainFqdn",
        "TargetDomainFqdn",
        "SourceDomainDn",
        "TargetDomainDn",
        "SourceDomainControllerFqdn",
        "TargetDomainControllerFqdn",
        "SourceDirectoryExecutionHostIp",
        "TargetDirectoryExecutionHostIp",
        "AdmtServerName",
        "AdmtServerIp",
        "CredentialFiles",
        "InventoryFiles",
        "Defaults"
    )

    foreach ($name in $requiredTopLevel) {
        if (-not ($config.PSObject.Properties.Name -contains $name)) {
            throw "Required config property missing: $name. Regenerate config with 00-Initialize-MigrationAutomationConfig.ps1"
        }
    }

    foreach ($path in @(
        $config.ProjectRoot,
        $config.ConfigRoot,
        $config.LogRoot,
        $config.ResultRoot,
        $config.RollbackBackupRoot,
        $config.RunRoot,
        $config.ScriptRoot,
        $config.SecretRoot,
        $config.WaveArtifactRoot
    )) {
        if (-not (Test-Path $path)) {
            New-Item -Path $path -ItemType Directory -Force | Out-Null
        }
    }

    if (-not (Test-Path $config.InventoryFiles.Overrides)) {
@'
ComputerName,InScope,ExclusionReason,Wave,Batch,Criticality,Owner,SupportTeam,MaintenanceWindow,TargetOUOverride,PreferredLandingModel,Notes
LAB-MBR-01,False,Already migrated with old workflow,001,001,Low,Ucee,Infra,Any,"OU=ADMDP,OU=Computers,OU=Migrated,DC=peopleinc,DC=local",Explicit,Do not re-migrate during orchestrator validation
LAB-MBR-02,False,Already migrated with old workflow,001,001,Low,Ucee,Infra,Any,"OU=ADMDP,OU=Computers,OU=Migrated,DC=peopleinc,DC=local",Explicit,Do not re-migrate during orchestrator validation
'@ | Set-Content -Path $config.InventoryFiles.Overrides -Encoding UTF8
    }

    if (-not (Test-Path $config.InventoryFiles.OuRules)) {
@'
Priority,SourceOuPattern,TargetOuOverride,MirrorAllowed,AutoCreateAllowed,FallbackTargetOu,Enabled
1,"OU=Workstations,OU=Corp,DC=admdp,DC=local","OU=ADMDP,OU=Computers,OU=Migrated,DC=peopleinc,DC=local",False,False,"OU=ADMDP,OU=Computers,OU=Migrated,DC=peopleinc,DC=local",True
'@ | Set-Content -Path $config.InventoryFiles.OuRules -Encoding UTF8
    }

    return $config
}

function New-MigrationRunContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Config,
        [string]$RunId
    )

    if ([string]::IsNullOrWhiteSpace($RunId)) {
        $RunId = Get-Date -Format "yyyyMMdd-HHmmss"
    }

    $runRoot = Join-Path $Config.RunRoot $RunId
    $logRoot = Join-Path $runRoot "Logs"
    $artifactRoot = Join-Path $runRoot "Artifacts"
    $waveArtifactRoot = Join-Path $runRoot "WaveArtifacts"

    foreach ($path in @($runRoot, $logRoot, $artifactRoot, $waveArtifactRoot)) {
        if (-not (Test-Path $path)) {
            New-Item -Path $path -ItemType Directory -Force | Out-Null
        }
    }

    [pscustomobject]@{
        RunId = $RunId
        RunRoot = $runRoot
        LogRoot = $logRoot
        ArtifactRoot = $artifactRoot
        WaveArtifactRoot = $waveArtifactRoot
        RunStatePath = Join-Path $runRoot "run-state.json"
    }
}

function Write-MigrationLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LogPath,
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet("INFO","WARN","ERROR","SUCCESS")][string]$Level = "INFO"
    )

    $line = "{0} [{1}] {2}" -f (Get-Date -Format s), $Level, $Message
    Add-Content -Path $LogPath -Value $line

    switch ($Level) {
        "ERROR" { Write-Host $line -ForegroundColor Red }
        "WARN" { Write-Host $line -ForegroundColor DarkYellow }
        "SUCCESS" { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
}

function Assert-PathExists {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Description
    )

    if (-not (Test-Path $Path)) {
        throw "$Description not found: $Path"
    }
}

function Initialize-RunState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunStatePath,
        [Parameter(Mandatory)][string]$RunId,
        [string]$RunMode = "Full"
    )

    if (-not (Test-Path $RunStatePath)) {
        $state = [ordered]@{
            RunId = $RunId
            RunMode = $RunMode
            StartedUtc = (Get-Date).ToUniversalTime().ToString("o")
            UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")
            Status = "Running"
            GlobalStages = [ordered]@{
                Bootstrap = "Pending"
                Discovery = "Pending"
                Merge = "Pending"
                OuResolution = "Pending"
                WavePlanning = "Pending"
            }
            Waves = @{}
        }
        $state | ConvertTo-Json -Depth 12 | Set-Content -Path $RunStatePath -Encoding UTF8
    }

    Get-Content -Path $RunStatePath -Raw | ConvertFrom-Json
}

function Save-RunState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$RunStatePath
    )

    $State.UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")
    $State | ConvertTo-Json -Depth 12 | Set-Content -Path $RunStatePath -Encoding UTF8
}

function Set-GlobalStageState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$StageName,
        [Parameter(Mandatory)][string]$Status
    )

    $State.GlobalStages.$StageName = $Status
}

function Get-WaveManifestPaths {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Config,
        [Parameter(Mandatory)][string]$WaveId
    )

    $waveFolder = Join-Path $Config.WaveArtifactRoot ("Wave-" + $WaveId)

    [pscustomobject]@{
        WaveFolder = $waveFolder
        BackupManifest = Join-Path $waveFolder ("Wave-" + $WaveId + "-ReadyForBackup.csv")
        MigrationManifest = Join-Path $waveFolder ("Wave-" + $WaveId + "-ReadyForMigration.csv")
        AdmtReadyList = Join-Path $waveFolder ("Wave-" + $WaveId + "-ReadyForAdmt.txt")
        ValidationManifest = Join-Path $waveFolder ("Wave-" + $WaveId + "-ReadyForValidation.csv")
    }
}

function Get-InventoryRowMap {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [array]$Rows,

        [string]$KeyProperty = "ComputerName"
    )

    $map = @{}

    if ($null -eq $Rows -or $Rows.Count -eq 0) {
        return $map
    }

    foreach ($row in $Rows) {
        if ($null -eq $row) {
            continue
        }

        $key = $row.$KeyProperty
        if (-not [string]::IsNullOrWhiteSpace($key)) {
            $map[$key.Trim().ToUpperInvariant()] = $row
        }
    }

    return $map
}

function Update-MasterInventoryStage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MasterInventoryPath,
        [Parameter(Mandatory)][array]$StatusRows,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$StageName
    )

    Assert-PathExists -Path $MasterInventoryPath -Description "Master inventory"
    $inventory = @(Import-Csv $MasterInventoryPath)
    $statusMap = Get-InventoryRowMap -Rows $StatusRows

    foreach ($row in $inventory) {
        $key = $row.ComputerName.Trim().ToUpperInvariant()
        if ($statusMap.ContainsKey($key)) {
            $status = $statusMap[$key]
            $row.LastRunId = $RunId
            $row.LastError = $status.Notes
            $row.UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")

            switch ($StageName) {
                "Precheck" {
                    $row.PrecheckStatus = $status.FinalStatus
                    if ($status.FinalStatus -eq "PrecheckPassed") { $row.LastSuccessfulStage = "Precheck" }
                }
                "Backup" {
                    $row.BackupStatus = $status.FinalStatus
                    if ($status.FinalStatus -eq "BackedUp" -or $status.FinalStatus -eq "SkippedExisting") { $row.LastSuccessfulStage = "Backup" }
                }
                "Migration" {
                    $row.MoveStatus = $status.FinalStatus
                    if ($status.FinalStatus -eq "ReadyForAdmt") { $row.LastSuccessfulStage = "Migration" }
                }
                "Admt" {
                    $row.AdmtStatus = $status.FinalStatus
                    if ($status.FinalStatus -eq "AdmtTranslated" -or $status.FinalStatus -eq "AdmtTranslatedWithWarnings") {
                        $row.LastSuccessfulStage = "Admt"
                    }
                }
                "Validation" {
                    $row.ValidationStatus = $status.FinalStatus
                    if ($status.FinalStatus -eq "Validated") { $row.LastSuccessfulStage = "Validation" }
                }
            }
        }
    }

    $inventory | Export-Csv -Path $MasterInventoryPath -NoTypeInformation -Encoding UTF8
}

function Invoke-StageScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][hashtable]$Arguments
    )

    if (-not (Test-Path $ScriptPath)) {
        throw "Stage script not found: $ScriptPath"
    }

    & $ScriptPath @Arguments
    if (-not $?) {
        throw "Stage script failed: $ScriptPath"
    }
}

function Get-WinRmTrustedHostEntries {
    [CmdletBinding()]
    param()

    $current = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value

    if ([string]::IsNullOrWhiteSpace($current)) {
        return @()
    }

    return @(
        $current -split ',' |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
}

function Add-WinRmTrustedHostEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComputerName
    )

    $candidate = $ComputerName.Trim()
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        throw "ComputerName for TrustedHosts update cannot be empty."
    }

    $existingEntries = @(Get-WinRmTrustedHostEntries)

    if ($candidate -notin $existingEntries) {
        $updatedEntries = @($existingEntries + $candidate | Select-Object -Unique)
        $mergedValue = $updatedEntries -join ','
        Set-Item WSMan:\localhost\Client\TrustedHosts -Value $mergedValue -Force -ErrorAction Stop
    }

    return [pscustomobject]@{
        ComputerName = $candidate
        TrustedHosts = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value
    }
}

function Test-WinRmTrustedHostsFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message
    )

    return (
        $Message -match 'TrustedHosts' -or
        $Message -match 'ServerNotTrusted' -or
        $Message -match 'client cannot process the request'
    )
}

function Test-TrustedWsManEndpoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [string]$LogPath = ""
    )

    try {
        Test-WSMan -ComputerName $ComputerName -ErrorAction Stop | Out-Null
        return $true
    }
    catch {
        $message = $_.Exception.Message

        if (Test-WinRmTrustedHostsFailure -Message $message) {
            Add-WinRmTrustedHostEntry -ComputerName $ComputerName | Out-Null

            if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
                Write-MigrationLog -LogPath $LogPath -Level WARN -Message "TrustedHosts auto-added for $ComputerName after WinRM trust failure"
            }

            Test-WSMan -ComputerName $ComputerName -ErrorAction Stop | Out-Null
            return $true
        }

        throw
    }
}

function Invoke-TrustedRemoteCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @(),
        [string]$LogPath = ""
    )

    try {
        return Invoke-Command -ComputerName $ComputerName -Credential $Credential -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
    }
    catch {
        $message = $_.Exception.Message

        if (Test-WinRmTrustedHostsFailure -Message $message) {
            Add-WinRmTrustedHostEntry -ComputerName $ComputerName | Out-Null

            if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
                Write-MigrationLog -LogPath $LogPath -Level WARN -Message "TrustedHosts auto-added for $ComputerName after WinRM trust failure"
            }

            return Invoke-Command -ComputerName $ComputerName -Credential $Credential -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop
        }

        throw
    }
}

function New-TrustedRemoteSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][pscredential]$Credential,
        [string]$LogPath = ""
    )

    try {
        return New-PSSession -ComputerName $ComputerName -Credential $Credential -ErrorAction Stop
    }
    catch {
        $message = $_.Exception.Message

        if (Test-WinRmTrustedHostsFailure -Message $message) {
            Add-WinRmTrustedHostEntry -ComputerName $ComputerName | Out-Null

            if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
                Write-MigrationLog -LogPath $LogPath -Level WARN -Message "TrustedHosts auto-added for $ComputerName after WinRM trust failure"
            }

            return New-PSSession -ComputerName $ComputerName -Credential $Credential -ErrorAction Stop
        }

        throw
    }
}

Export-ModuleMember -Function *-*
