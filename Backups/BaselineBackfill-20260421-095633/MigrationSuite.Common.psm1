Set-StrictMode -Version Latest

function Get-IdentityMigrationConfig {
    [CmdletBinding()]
    param(
        [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json"
    )

    if (-not (Test-Path $ConfigPath)) {
        throw "Suite config not found: $ConfigPath"
    }

    Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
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

function New-IdentityRunContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$RootNode,
        [string]$RunId
    )

    if ([string]::IsNullOrWhiteSpace($RunId)) {
        $RunId = Get-Date -Format "yyyyMMdd-HHmmss"
    }

    $runRoot = Join-Path $RootNode.RunRoot $RunId
    $logRoot = Join-Path $runRoot "Logs"
    $artifactRoot = Join-Path $runRoot "Artifacts"

    @($runRoot, $logRoot, $artifactRoot) | ForEach-Object {
        New-Item -Path $_ -ItemType Directory -Force | Out-Null
    }

    [pscustomobject]@{
        RunId = $RunId
        RunRoot = $runRoot
        LogRoot = $logRoot
        ArtifactRoot = $artifactRoot
        RunStatePath = Join-Path $runRoot "run-state.json"
    }
}

function Write-SuiteLog {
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
        "WARN" { Write-Host $line -ForegroundColor Yellow }
        "SUCCESS" { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line }
    }
}

function Test-MeaningfulValue {
    [CmdletBinding()]
    param(
        [AllowNull()]$Value
    )

    if ($null -eq $Value) {
        return $false
    }

    $text = [string]$Value
    return (-not [string]::IsNullOrWhiteSpace($text))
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

function Get-ConfigDefault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Config,
        [Parameter(Mandatory)][string]$Name,
        $Fallback = $null
    )

    if ($Config.Defaults.PSObject.Properties.Name -contains $Name) {
        return $Config.Defaults.$Name
    }

    return $Fallback
}

function New-PaddedNumber {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Number,
        [Parameter(Mandatory)][int]$Padding
    )

    $Number.ToString().PadLeft($Padding, '0')
}

function Get-InventoryKeyMap {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [array]$Rows,

        [Parameter(Mandatory)]
        [string]$KeyName
    )

    $map = @{}

    if ($null -eq $Rows -or $Rows.Count -eq 0) {
        return $map
    }

    foreach ($row in $Rows) {
        if ($null -eq $row) {
            continue
        }

        $key = Get-ObjectPropertyValue -Object $row -PropertyName $KeyName
        if (Test-MeaningfulValue -Value $key) {
            $map[$key.Trim().ToUpperInvariant()] = $row
        }
    }

    return $map
}

function Initialize-RunState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunStatePath,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$RunMode
    )

    if (-not (Test-Path $RunStatePath)) {
        $state = [ordered]@{
            RunId = $RunId
            RunMode = $RunMode
            Status = "Running"
            StartedUtc = (Get-Date).ToUniversalTime().ToString("o")
            UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")
            GlobalStages = [ordered]@{
                Bootstrap = "Pending"
                Discovery = "Pending"
                Merge = "Pending"
                Planning = "Pending"
            }
            Waves = [ordered]@{}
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

function Get-WaveState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$WaveId
    )

    if ($null -eq $State.Waves) {
        $State | Add-Member -NotePropertyName Waves -NotePropertyValue ([pscustomobject]@{}) -Force
    }

    $existingWaveNames = @(
        $State.Waves.PSObject.Properties |
        Select-Object -ExpandProperty Name
    )

    if ($WaveId -notin $existingWaveNames) {
        $wave = [ordered]@{
            WaveId = $WaveId
            Status = "Pending"
            StartedUtc = ""
            CompletedUtc = ""
            Stages = [ordered]@{
                Precheck = "Pending"
                Admt = "Pending"
                Validation = "Pending"
                FinalOuRelocation = "Pending"
            }
            ArtifactPaths = [ordered]@{}
            LastError = ""
        }

        $State.Waves | Add-Member -MemberType NoteProperty -Name $WaveId -Value $wave -Force
    }

    $State.Waves.$WaveId
}

function Update-InventoryStatusRows {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InventoryPath,
        [AllowNull()]
        [AllowEmptyCollection()]
        [array]$StatusRows,
        [Parameter(Mandatory)][string]$KeyName,
        [Parameter(Mandatory)][string]$StageName,
        [Parameter(Mandatory)][string]$RunId
    )

    $inventory = @(Import-Csv $InventoryPath)

    if ($null -eq $StatusRows -or $StatusRows.Count -eq 0) {
        $inventory | Export-Csv -Path $InventoryPath -NoTypeInformation -Encoding UTF8
        return
    }

    $statusMap = Get-InventoryKeyMap -Rows $StatusRows -KeyName $KeyName

    foreach ($row in $inventory) {
        $keyValue = Get-ObjectPropertyValue -Object $row -PropertyName $KeyName
        if (-not (Test-MeaningfulValue -Value $keyValue)) {
            continue
        }

        $key = $keyValue.Trim().ToUpperInvariant()
        if ($statusMap.ContainsKey($key)) {
            $status = $statusMap[$key]

            $row.LastRunId = $RunId
            $row.LastError = Get-ObjectPropertyValue -Object $status -PropertyName "Notes"
            $row.LastSuccessfulStage = $StageName
            $row.UpdatedUtc = (Get-Date).ToUniversalTime().ToString("o")

            switch ($StageName) {
                "Precheck" { $row.PrecheckStatus = $status.FinalStatus }
                "Admt" { $row.MigrationStatus = $status.FinalStatus }
                "Validation" { $row.ValidationStatus = $status.FinalStatus }
                "PasswordRemediation" { $row.PasswordRemediationStatus = $status.FinalStatus }
                "FinalOuRelocation" { $row.FinalOuRelocationStatus = $status.FinalStatus }
            }

            foreach ($propertyName in @(
                "LandingOU",
                "LandingOUCanonical",
                "ConflictType",
                "ConflictObjectDn",
                "ExecutionAction",
                "PreviouslyMigratedByWorkflow",
                "IsolationApplied"
            )) {
                if ($status.PSObject.Properties.Name -contains $propertyName) {
                    $row.$propertyName = [string]$status.$propertyName
                }
            }
        }
    }

    $inventory | Export-Csv -Path $InventoryPath -NoTypeInformation -Encoding UTF8
}

function Invoke-StageScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [hashtable]$Arguments = @{}
    )

    $argList = @("-ExecutionPolicy", "Bypass", "-File", $ScriptPath)

    foreach ($key in $Arguments.Keys) {
        $value = $Arguments[$key]

        if ($value -is [bool]) {
            if ($value) {
                $argList += "-$key"
            }
        }
        else {
            $argList += "-$key"
            $argList += [string]$value
        }
    }

    & powershell @argList
    if ($LASTEXITCODE -ne 0) {
        throw "Stage script failed: $ScriptPath"
    }
}

function Get-WaveArtifactPaths {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WaveRoot,
        [Parameter(Mandatory)][string]$ObjectPrefix,
        [Parameter(Mandatory)][string]$WaveId
    )

    $waveFolder = Join-Path $WaveRoot ("Wave-" + $WaveId)

    [pscustomobject]@{
        WaveFolder = $waveFolder
        ReadyCsv = Join-Path $waveFolder ("Wave-" + $WaveId + "-Ready.csv")
        BatchFolder = Join-Path $waveFolder "Batches"
        ValidationCsv = Join-Path $waveFolder ("Wave-" + $WaveId + "-Validation.csv")
        OutcomeCsv = Join-Path $waveFolder ("Wave-" + $WaveId + "-Outcomes.csv")
        ObjectPrefix = $ObjectPrefix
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
                Write-SuiteLog -LogPath $LogPath -Level WARN -Message "TrustedHosts auto-added for $ComputerName after WinRM trust failure"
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
                Write-SuiteLog -LogPath $LogPath -Level WARN -Message "TrustedHosts auto-added for $ComputerName after WinRM trust failure"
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
                Write-SuiteLog -LogPath $LogPath -Level WARN -Message "TrustedHosts auto-added for $ComputerName after WinRM trust failure"
            }

            return New-PSSession -ComputerName $ComputerName -Credential $Credential -ErrorAction Stop
        }

        throw
    }
}

Export-ModuleMember -Function *-*

