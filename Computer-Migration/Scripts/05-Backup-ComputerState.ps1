param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,
    [string[]]$DataPaths = @("C:\MigrationValidation"),
    [string]$RunId = "",
    [string]$OutputRoot = "",
    [switch]$SkipExistingBackups
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Get-MigrationConfig -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config -RunId $RunId

if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $OutputRoot = $config.RollbackBackupRoot
}

New-Item -Path $OutputRoot -ItemType Directory -Force | Out-Null

$logPath = Join-Path $run.LogRoot "05-Backup-ComputerState.log"
Assert-PathExists -Path $config.CredentialFiles.LocalAdmin -Description "Local admin credential file"
Assert-PathExists -Path $ManifestPath -Description "Backup manifest"

$workstationAuth = Import-Clixml -Path $config.CredentialFiles.LocalAdmin
$manifest = @(Import-Csv $ManifestPath | Where-Object { $_.Enabled -eq "True" })
if (-not $manifest) {
    throw "No enabled machines found in manifest: $ManifestPath"
}

$results = @()

foreach ($row in $manifest) {
    $computerName = $row.ComputerName
    $ipAddress = $row.IPAddress
    $zipPath = Join-Path $OutputRoot ("{0}-{1}.zip" -f $computerName, $run.RunId)
    $session = $null
    $notes = @()
    $status = "Unknown"

    Write-MigrationLog -LogPath $logPath -Message "[$computerName][$ipAddress] Starting backup"

    try {
        if ($SkipExistingBackups -and (Test-Path $zipPath)) {
            $status = "SkippedExisting"
            $notes += "Backup zip already exists"
        }
        else {
            $session = New-TrustedRemoteSession -ComputerName $ipAddress -Credential $workstationAuth -LogPath $logPath

            $remoteResult = Invoke-Command -Session $session -ArgumentList @(
                $DataPaths,
                $run.RunId
            ) -ScriptBlock {
                param(
                    [string[]]$DataPaths,
                    [string]$RunId
                )

                $ErrorActionPreference = "Stop"

                function New-BackupDirectory {
                    param(
                        [string]$Path
                    )

                    if (-not (Test-Path $Path)) {
                        New-Item -Path $Path -ItemType Directory -Force | Out-Null
                    }
                }

                $computerName = $env:COMPUTERNAME
                $backupRoot = "C:\Temp\ADMT-ComputerBackup\$RunId"
                New-BackupDirectory -Path $backupRoot

                reg export "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" (Join-Path $backupRoot "ProfileList-before.reg") /y | Out-Null
                Get-LocalGroup | Sort-Object Name | Select-Object Name, Description, SID | Export-Csv -Path (Join-Path $backupRoot "LocalGroups-before.csv") -NoTypeInformation
                Get-LocalGroupMember -Group "Administrators" -ErrorAction SilentlyContinue | Select-Object Name, PrincipalSource, ObjectClass | Export-Csv -Path (Join-Path $backupRoot "Administrators-before.csv") -NoTypeInformation
                cmd /c net share > (Join-Path $backupRoot "NetShare-before.txt")
                icacls C:\ | Out-File -FilePath (Join-Path $backupRoot "Icacls-C-before.txt") -Encoding UTF8

                foreach ($path in $DataPaths) {
                    if (Test-Path $path) {
                        $safeLeaf = ($path -replace '[:\\\/]', '_').Trim('_')
                        $destination = Join-Path $backupRoot ("Data_" + $safeLeaf)
                        Copy-Item -Path $path -Destination $destination -Recurse -Force -ErrorAction Stop
                    }
                }

                $zipPath = "C:\Temp\ADMT-ComputerBackup\{0}-{1}.zip" -f $computerName, $RunId
                if (Test-Path $zipPath) {
                    Remove-Item -Path $zipPath -Force
                }

                Compress-Archive -Path (Join-Path $backupRoot "*") -DestinationPath $zipPath -Force

                [pscustomobject]@{
                    ComputerName = $computerName
                    RemoteZipPath = $zipPath
                    BackupRoot = $backupRoot
                }
            } -ErrorAction Stop

            Copy-Item -FromSession $session -Path $remoteResult.RemoteZipPath -Destination $zipPath -Force
            $status = "BackedUp"
            $notes += "Backup copied to $zipPath"
        }
    }
    catch {
        $status = "BackupFailed"
        $notes += $_.Exception.Message
        Write-MigrationLog -LogPath $logPath -Level ERROR -Message "[$computerName][$ipAddress] Backup failed: $($_.Exception.Message)"
    }
    finally {
        if ($session) {
            Remove-PSSession -Session $session -ErrorAction SilentlyContinue
        }
    }

    $results += [pscustomobject]@{
        ComputerName = $computerName
        IPAddress = $ipAddress
        FinalStatus = $status
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $OutputRoot ("Backup-ComputerState-{0}.csv" -f $run.RunId)
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
$results | Format-Table -AutoSize