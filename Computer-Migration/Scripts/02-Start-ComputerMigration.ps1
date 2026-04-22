param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,
    [string]$RunId = "",
    [string]$ResultRoot = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Get-MigrationConfig -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config -RunId $RunId

if ([string]::IsNullOrWhiteSpace($ResultRoot)) {
    $ResultRoot = $config.ResultRoot
}

New-Item -Path $ResultRoot -ItemType Directory -Force | Out-Null

Assert-PathExists -Path $config.CredentialFiles.LocalAdmin -Description "Local admin credential file"
Assert-PathExists -Path $config.CredentialFiles.SourceUnjoin -Description "Source unjoin credential file"
Assert-PathExists -Path $config.CredentialFiles.TargetJoin -Description "Target join credential file"
Assert-PathExists -Path $ManifestPath -Description "Migration manifest"

$localAdminCred = Import-Clixml -Path $config.CredentialFiles.LocalAdmin
$sourceUnjoinCred = Import-Clixml -Path $config.CredentialFiles.SourceUnjoin
$targetJoinCred = Import-Clixml -Path $config.CredentialFiles.TargetJoin

$manifest = @(Import-Csv $ManifestPath | Where-Object { $_.Enabled -eq "True" })
$logPath = Join-Path $run.LogRoot "02-Start-ComputerMigration.log"
$executionResults = @()

function Test-TargetReadyState {
    param(
        [string]$ComputerName,
        [string]$IpAddress,
        [pscredential]$Credential,
        [psobject]$Config
    )

    try {
        $result = Invoke-TrustedRemoteCommand -ComputerName $IpAddress -Credential $Credential -LogPath $logPath -ArgumentList @(
            $Config.TargetDomainFqdn,
            $Config.TargetDnsServers[0],
            $Config.TargetDnsServers[1],
            $Config.TargetDomainControllerFqdn
        ) -ScriptBlock {
            param(
                [string]$TargetDomainFqdn,
                [string]$TargetDns1,
                [string]$TargetDns2,
                [string]$TargetDc1
            )

            $cs = Get-CimInstance -ClassName Win32_ComputerSystem
            $nic = Get-DnsClientServerAddress -AddressFamily IPv4 |
                Where-Object { $null -ne $_.ServerAddresses -and $_.InterfaceAlias -notmatch "Loopback|vEthernet" } |
                Select-Object -First 1

            $dnsCutoverOk = $false
            if ($nic) {
                $servers = @($nic.ServerAddresses)
                $dnsCutoverOk = (($servers -contains $TargetDns1) -and ($servers -contains $TargetDns2))
            }

            Resolve-DnsName -Name $TargetDomainFqdn -Server $TargetDns1 -ErrorAction Stop | Out-Null
            Resolve-DnsName -Name $TargetDc1 -Server $TargetDns1 -ErrorAction Stop | Out-Null
            $secure = Test-ComputerSecureChannel

            [pscustomobject]@{
                PartOfDomain = [bool]$cs.PartOfDomain
                Domain = $cs.Domain
                DnsCutoverOk = [bool]$dnsCutoverOk
                SecureChannelOk = [bool]$secure
            }
        }

        return [pscustomobject]@{
            Success = $true
            PartOfDomain = [bool]$result.PartOfDomain
            Domain = $result.Domain
            DnsCutoverOk = [bool]$result.DnsCutoverOk
            SecureChannelOk = [bool]$result.SecureChannelOk
            ReadyForAdmt = ([bool]$result.PartOfDomain -and $result.Domain -ieq $Config.TargetDomainFqdn -and [bool]$result.DnsCutoverOk -and [bool]$result.SecureChannelOk)
            Error = ""
        }
    }
    catch {
        return [pscustomobject]@{
            Success = $false
            PartOfDomain = $false
            Domain = ""
            DnsCutoverOk = $false
            SecureChannelOk = $false
            ReadyForAdmt = $false
            Error = $_.Exception.Message
        }
    }
}

function Wait-ForTargetReturn {
    param(
        [string]$IpAddress,
        [pscredential]$Credential,
        [string]$TargetDomainFqdn,
        [int]$MaxAttempts = 40,
        [int]$DelaySeconds = 30
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        Start-Sleep -Seconds $DelaySeconds

        try {
            $check = Invoke-TrustedRemoteCommand -ComputerName $IpAddress -Credential $Credential -LogPath $logPath -ScriptBlock {
                $cs = Get-CimInstance -ClassName Win32_ComputerSystem
                [pscustomobject]@{
                    PartOfDomain = [bool]$cs.PartOfDomain
                    Domain = $cs.Domain
                }
            }

            if ($check.PartOfDomain -and $check.Domain -ieq $TargetDomainFqdn) {
                return $true
            }
        }
        catch {
        }
    }

    return $false
}

function Wait-ForReadyForAdmtState {
    param(
        [string]$ComputerName,
        [string]$IpAddress,
        [pscredential]$Credential,
        [psobject]$Config,
        [int]$MaxAttempts = 18,
        [int]$DelaySeconds = 20
    )

    $lastState = $null

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        Start-Sleep -Seconds $DelaySeconds
        $state = Test-TargetReadyState -ComputerName $ComputerName -IpAddress $IpAddress -Credential $Credential -Config $Config
        $lastState = $state

        if ($state.ReadyForAdmt) {
            return $state
        }
    }

    return $lastState
}

foreach ($row in $manifest) {
    $computerName = $row.ComputerName
    $ipAddress = $row.IPAddress
    $targetOu = $row.TargetOU

    Write-MigrationLog -LogPath $logPath -Message "[$computerName][$ipAddress] Starting migration"

    $moveIssued = $false
    $cameBackInTarget = $false
    $dnsCutoverOk = $false
    $secureChannelOk = $false
    $finalStatus = "Unknown"
    $notes = @()

    $preState = Test-TargetReadyState -ComputerName $computerName -IpAddress $ipAddress -Credential $targetJoinCred -Config $config
    if ($preState.ReadyForAdmt) {
        $cameBackInTarget = $true
        $dnsCutoverOk = $true
        $secureChannelOk = $true
        $finalStatus = "ReadyForAdmt"
        $notes += "Machine already healthy in target domain; skipping move"
        Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "[$computerName][$ipAddress] Machine already ReadyForAdmt; skipping move"
    }
    else {
        try {
            Invoke-TrustedRemoteCommand -ComputerName $ipAddress -Credential $localAdminCred -LogPath $logPath -ArgumentList @(
                $config.TargetDomainFqdn,
                $sourceUnjoinCred,
                $targetJoinCred,
                $targetOu
            ) -ScriptBlock {
                param(
                    [string]$TargetDomain,
                    [System.Management.Automation.PSCredential]$UnjoinCred,
                    [System.Management.Automation.PSCredential]$JoinCred,
                    [string]$OUPath
                )

                Add-Computer -DomainName $TargetDomain -UnjoinDomainCredential $UnjoinCred -Credential $JoinCred -OUPath $OUPath -Restart -Force -ErrorAction Stop
            }

            $moveIssued = $true
            Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "[$computerName][$ipAddress] Move command issued"
        }
        catch {
            $finalStatus = "MoveCommandFailed"
            $notes += $_.Exception.Message
            Write-MigrationLog -LogPath $logPath -Level ERROR -Message "[$computerName][$ipAddress] Move command failed: $($_.Exception.Message)"
        }

        if ($moveIssued) {
            $cameBackInTarget = Wait-ForTargetReturn -IpAddress $ipAddress -Credential $targetJoinCred -TargetDomainFqdn $config.TargetDomainFqdn

            if (-not $cameBackInTarget) {
                $finalStatus = "DidNotReturnInTarget"
                $notes += "Machine did not return in target domain within wait window"
            }
        }

        if ($cameBackInTarget) {
            try {
                Invoke-TrustedRemoteCommand -ComputerName $ipAddress -Credential $targetJoinCred -LogPath $logPath -ArgumentList @(
                    $config.TargetDnsServers[0],
                    $config.TargetDnsServers[1]
                ) -ScriptBlock {
                    param(
                        [string]$TargetDns1,
                        [string]$TargetDns2
                    )

                    $nic = Get-DnsClientServerAddress -AddressFamily IPv4 |
                        Where-Object { $_.ServerAddresses -ne $null -and $_.InterfaceAlias -notmatch "Loopback|vEthernet" } |
                        Select-Object -First 1

                    if (-not $nic) {
                        throw "No active IPv4 DNS client interface found"
                    }

                    Set-DnsClientServerAddress -InterfaceIndex $nic.InterfaceIndex -ServerAddresses @($TargetDns1, $TargetDns2)
                    ipconfig /flushdns | Out-Null
                    ipconfig /registerdns | Out-Null
                    Start-Sleep -Seconds 5
                }

                $dnsCutoverOk = $true
            }
            catch {
                $finalStatus = "DnsCutoverFailed"
                $notes += $_.Exception.Message
            }
        }

        if ($dnsCutoverOk) {
            $validation = Wait-ForReadyForAdmtState -ComputerName $computerName -IpAddress $ipAddress -Credential $targetJoinCred -Config $config

            if ($validation -and $validation.ReadyForAdmt) {
                $secureChannelOk = $true
                $finalStatus = "ReadyForAdmt"
            }
            else {
                if ($validation) {
                    $secureChannelOk = [bool]$validation.SecureChannelOk

                    if (-not [string]::IsNullOrWhiteSpace($validation.Error)) {
                        $notes += $validation.Error
                    }
                    elseif (-not $validation.SecureChannelOk) {
                        $notes += "Secure channel test did not become healthy within stabilization window"
                    }
                    else {
                        $notes += "Machine did not become ReadyForAdmt within stabilization window"
                    }
                }
                else {
                    $notes += "No validation state returned"
                }

                $finalStatus = "ValidationFailed"
            }
        }
    }

    $executionResults += [pscustomobject]@{
        ComputerName = $computerName
        IPAddress = $ipAddress
        MoveIssued = $moveIssued
        CameBackInTarget = $cameBackInTarget
        DnsCutoverOk = $dnsCutoverOk
        SecureChannelOk = $secureChannelOk
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
    }
}

$resultFile = Join-Path $ResultRoot ("Phase1-MigrationResults-{0}.csv" -f $run.RunId)
$executionResults | Export-Csv -Path $resultFile -NoTypeInformation -Encoding UTF8

$readyPath = Join-Path $ResultRoot ("Phase1-ReadyForAdmt-{0}.txt" -f $run.RunId)
$readyComputers = @($executionResults | Where-Object { $_.FinalStatus -eq "ReadyForAdmt" } | Select-Object -ExpandProperty ComputerName)
$readyComputers | Set-Content -Path $readyPath -Encoding ASCII

$executionResults | Format-Table -AutoSize