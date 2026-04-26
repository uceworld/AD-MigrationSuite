param(
    [Parameter(Mandatory = $true)]
    [string]$RunId,

    [Parameter(Mandatory = $true)]
    [string[]]$DataPaths,

    [Parameter(Mandatory = $true)]
    [string]$WorkerRoot,

    [switch]$LightweightMode,
    [switch]$IncludeSmbMetadata,
    [switch]$IncludeRootAclSnapshot,
    [switch]$IncludeQueryUser,
    [switch]$IncludeNetShare,
    [switch]$QueryUserInformationalOnly,
    [switch]$NetShareInformationalOnly
)

$ErrorActionPreference = "Stop"

function Write-WorkerLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$LogPath,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet("INFO","WARN","ERROR","SUCCESS")]
        [string]$Level = "INFO"
    )

    $line = "{0} [{1}] {2}" -f (Get-Date -Format s), $Level, $Message
    Add-Content -Path $LogPath -Value $line
}

function New-DirectoryIfMissing {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path $Path)) {
        New-Item -Path $Path -ItemType Directory -Force | Out-Null
    }
}

New-DirectoryIfMissing -Path $WorkerRoot

$computerName = $env:COMPUTERNAME
$runRoot = Join-Path $WorkerRoot $RunId
$artifactRoot = Join-Path $runRoot 'Artifacts'
$logPath = Join-Path $runRoot 'backup-worker.log'
$resultPath = Join-Path $runRoot 'backup-result.json'
$statusPath = Join-Path $runRoot 'backup-status.txt'
$heartbeatPath = Join-Path $runRoot 'backup-heartbeat.txt'
$zipPath = Join-Path $runRoot ("{0}-{1}.zip" -f $computerName, $RunId)
$currentStep = "Initialize"

if (Test-Path $runRoot) {
    Remove-Item -Path $runRoot -Recurse -Force -ErrorAction Stop
}

New-DirectoryIfMissing -Path $runRoot
New-DirectoryIfMissing -Path $artifactRoot

function Update-WorkerHeartbeat {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Step
    )

    $script:currentStep = $Step
    Set-Content -Path $heartbeatPath -Value ([DateTime]::UtcNow.ToString("o")) -Encoding ASCII
    Write-WorkerLog -LogPath $logPath -Message "Step=$Step"
}

Set-Content -Path $statusPath -Value 'Running' -Encoding ASCII
Update-WorkerHeartbeat -Step 'WorkerStarted'
Write-WorkerLog -LogPath $logPath -Message "LightweightMode=$($LightweightMode.IsPresent) IncludeSmbMetadata=$($IncludeSmbMetadata.IsPresent) IncludeRootAclSnapshot=$($IncludeRootAclSnapshot.IsPresent) IncludeQueryUser=$($IncludeQueryUser.IsPresent) IncludeNetShare=$($IncludeNetShare.IsPresent)"

try {
    $machineStatePath = Join-Path $artifactRoot "machine-state.txt"
    @(
        "ComputerName=$computerName"
        "Date=$(Get-Date -Format s)"
        "Domain=$((Get-CimInstance Win32_ComputerSystem).Domain)"
        "PartOfDomain=$((Get-CimInstance Win32_ComputerSystem).PartOfDomain)"
    ) | Set-Content -Path $machineStatePath -Encoding UTF8

    Update-WorkerHeartbeat -Step 'ExportProfileRegistry'
    reg export "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" (Join-Path $artifactRoot "ProfileList-before.reg") /y | Out-Null

    Update-WorkerHeartbeat -Step 'ExportUserProfiles'
    Get-CimInstance Win32_UserProfile |
        Select-Object LocalPath,SID,Loaded,Special |
        Sort-Object LocalPath |
        Export-Csv -Path (Join-Path $artifactRoot "profiles-before.csv") -NoTypeInformation

    if ($IncludeSmbMetadata) {
        Update-WorkerHeartbeat -Step 'ExportSmbMetadata'
        try {
            Get-SmbShare |
                Export-Csv -Path (Join-Path $artifactRoot "smbshares-before.csv") -NoTypeInformation

            Get-SmbShare |
                ForEach-Object { Get-SmbShareAccess -Name $_.Name } |
                Export-Csv -Path (Join-Path $artifactRoot "share-access-before.csv") -NoTypeInformation
        }
        catch {
            Write-WorkerLog -LogPath $logPath -Message "SMB share metadata export skipped/failed: $($_.Exception.Message)" -Level 'WARN'
        }
    }
    else {
        Write-WorkerLog -LogPath $logPath -Message 'SMB share metadata collection skipped by policy'
    }

    Update-WorkerHeartbeat -Step 'ExportLocalGroups'
    Get-LocalGroup |
        Sort-Object Name |
        Select-Object Name, Description, SID |
        Export-Csv -Path (Join-Path $artifactRoot "LocalGroups-before.csv") -NoTypeInformation

    Get-LocalGroupMember -Group "Administrators" -ErrorAction SilentlyContinue |
        Select-Object Name, PrincipalSource, ObjectClass |
        Export-Csv -Path (Join-Path $artifactRoot "Administrators-before.csv") -NoTypeInformation

    if ($IncludeQueryUser) {
        Update-WorkerHeartbeat -Step 'ExportQueryUser'
        try {
            cmd /c "query user" | Set-Content -Path (Join-Path $artifactRoot "sessions-before.txt") -Encoding UTF8
        }
        catch {
            if ($QueryUserInformationalOnly) {
                Write-WorkerLog -LogPath $logPath -Message "query user returned informational failure: $($_.Exception.Message)" -Level 'WARN'
            }
            else {
                throw
            }
        }
    }
    else {
        Write-WorkerLog -LogPath $logPath -Message 'query user collection skipped by policy'
    }

    Update-WorkerHeartbeat -Step 'ExportIpconfig'
    ipconfig /all | Set-Content -Path (Join-Path $artifactRoot "ipconfig-before.txt") -Encoding UTF8

    if ($IncludeNetShare) {
        Update-WorkerHeartbeat -Step 'ExportNetShare'
        try {
            cmd /c net share > (Join-Path $artifactRoot "NetShare-before.txt")
        }
        catch {
            if ($NetShareInformationalOnly) {
                Write-WorkerLog -LogPath $logPath -Message "net share failed: $($_.Exception.Message)" -Level 'WARN'
            }
            else {
                throw
            }
        }
    }
    else {
        Write-WorkerLog -LogPath $logPath -Message 'net share collection skipped by policy'
    }

    if ($IncludeRootAclSnapshot) {
        Update-WorkerHeartbeat -Step 'ExportRootAclSnapshot'
        icacls C:\ | Out-File -FilePath (Join-Path $artifactRoot "Icacls-C-before.txt") -Encoding UTF8
    }
    else {
        Write-WorkerLog -LogPath $logPath -Message 'Root ACL snapshot skipped by policy'
    }

    foreach ($path in $DataPaths) {
        if (Test-Path $path) {
            $safeLeaf = ($path -replace '[:\\\/ ]', '_').Trim('_')
            $destination = Join-Path $artifactRoot ("Data_" + $safeLeaf)

            Update-WorkerHeartbeat -Step ("CopyData:" + $path)
            Copy-Item -Path $path -Destination $destination -Recurse -Force -ErrorAction Stop

            try {
                Update-WorkerHeartbeat -Step ("ExportAcl:" + $path)
                icacls $path /save (Join-Path $artifactRoot ("acl-" + $safeLeaf + ".txt")) /t /c | Out-Null
            }
            catch {
                Write-WorkerLog -LogPath $logPath -Message "ACL export failed for $path : $($_.Exception.Message)" -Level 'WARN'
            }

            Update-WorkerHeartbeat -Step ("ExportTree:" + $path)
            Get-ChildItem -Path $path -Recurse -Force |
                Select-Object FullName,Length,LastWriteTime,Attributes |
                Export-Csv (Join-Path $artifactRoot ("tree-" + $safeLeaf + ".csv")) -NoTypeInformation
        }
        else {
            Write-WorkerLog -LogPath $logPath -Message "Data path not found and skipped: $path" -Level 'WARN'
        }
    }

    if (Test-Path $zipPath) {
        Remove-Item -Path $zipPath -Force -ErrorAction Stop
    }

    Update-WorkerHeartbeat -Step 'CompressArchive'
    Compress-Archive -Path (Join-Path $artifactRoot '*') -DestinationPath $zipPath -Force

    $result = [pscustomobject]@{
        Success = $true
        ComputerName = $computerName
        RunId = $RunId
        WorkerRoot = $WorkerRoot
        RunRoot = $runRoot
        ArtifactRoot = $artifactRoot
        LogPath = $logPath
        ZipPath = $zipPath
        LastStep = $currentStep
        Error = ''
    }

    $result | ConvertTo-Json -Depth 5 | Set-Content -Path $resultPath -Encoding UTF8
    Set-Content -Path $statusPath -Value 'Completed' -Encoding ASCII
    Update-WorkerHeartbeat -Step 'Completed'
    Write-WorkerLog -LogPath $logPath -Message 'Backup worker completed successfully' -Level 'SUCCESS'
}
catch {
    $errorMessage = $_.Exception.Message
    Write-WorkerLog -LogPath $logPath -Message "Backup worker failed at step '$currentStep': $errorMessage" -Level 'ERROR'

    $result = [pscustomobject]@{
        Success = $false
        ComputerName = $computerName
        RunId = $RunId
        WorkerRoot = $WorkerRoot
        RunRoot = $runRoot
        ArtifactRoot = $artifactRoot
        LogPath = $logPath
        ZipPath = $zipPath
        LastStep = $currentStep
        Error = $errorMessage
    }

    $result | ConvertTo-Json -Depth 5 | Set-Content -Path $resultPath -Encoding UTF8
    Set-Content -Path $statusPath -Value 'Failed' -Encoding ASCII
    Update-WorkerHeartbeat -Step 'Failed'
    throw
}