param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,
    [string]$RunId = "",
    [string]$ResultRoot = "",
    [bool]$EnableBrokenStateRedemption = $false,
    [bool]$NotifyOperatorOnBrokenState = $true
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
Assert-PathExists -Path $config.CredentialFiles.TargetDirectoryAdmin -Description "Target directory admin credential file"
Assert-PathExists -Path $ManifestPath -Description "Migration manifest"

$localAdminCred = Import-Clixml -Path $config.CredentialFiles.LocalAdmin
$sourceUnjoinCred = Import-Clixml -Path $config.CredentialFiles.SourceUnjoin
$targetJoinCred = Import-Clixml -Path $config.CredentialFiles.TargetJoin
$targetDirectoryAdminCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin

$manifest = @(Import-Csv $ManifestPath | Where-Object { $_.Enabled -eq "True" })
$logPath = Join-Path $run.LogRoot "02-Start-ComputerMigration.log"
$executionResults = @()

function Write-MigrationStep {
    param(
        [string]$ComputerName,
        [string]$IpAddress,
        [string]$Message,
        [ValidateSet("INFO","WARN","ERROR","SUCCESS")][string]$Level = "INFO"
    )

    Write-MigrationLog -LogPath $logPath -Level $Level -Message "[$ComputerName][$IpAddress] $Message"
}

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

function Get-CurrentMembershipState {
    param(
        [string]$IpAddress,
        [pscredential]$Credential
    )

    try {
        $state = Invoke-TrustedRemoteCommand -ComputerName $IpAddress -Credential $Credential -LogPath $logPath -ScriptBlock {
            $cs = Get-CimInstance -ClassName Win32_ComputerSystem
            [pscustomobject]@{
                PartOfDomain = [bool]$cs.PartOfDomain
                Domain = $cs.Domain
                Name = $cs.Name
            }
        }

        return [pscustomobject]@{
            Success = $true
            PartOfDomain = [bool]$state.PartOfDomain
            Domain = $state.Domain
            Name = $state.Name
            Error = ""
        }
    }
    catch {
        return [pscustomobject]@{
            Success = $false
            PartOfDomain = $false
            Domain = ""
            Name = ""
            Error = $_.Exception.Message
        }
    }
}

function Get-MembershipClassification {
    param(
        [Parameter(Mandatory)][psobject]$MembershipState,
        [Parameter(Mandatory)][psobject]$Config
    )

    if (-not $MembershipState.Success) {
        return "Unknown"
    }

    if ($MembershipState.PartOfDomain -and $MembershipState.Domain -ieq $Config.SourceDomainFqdn) {
        return "HealthySourceJoined"
    }

    if ($MembershipState.PartOfDomain -and $MembershipState.Domain -ieq $Config.TargetDomainFqdn) {
        return "HealthyTargetJoined"
    }

    return "BrokenOrOrphaned"
}

function Set-TargetDnsClientServers {
    param(
        [string]$IpAddress,
        [pscredential]$Credential,
        [psobject]$Config
    )

    Invoke-TrustedRemoteCommand -ComputerName $IpAddress -Credential $Credential -LogPath $logPath -ArgumentList @(
        $Config.TargetDnsServers[0],
        $Config.TargetDnsServers[1]
    ) -ScriptBlock {
        param(
            [string]$TargetDns1,
            [string]$TargetDns2
        )

        $nic = Get-DnsClientServerAddress -AddressFamily IPv4 |
            Where-Object { $null -ne $_.ServerAddresses -and $_.InterfaceAlias -notmatch "Loopback|vEthernet" } |
            Select-Object -First 1

        if (-not $nic) {
            throw "No active IPv4 DNS client interface found"
        }

        Set-DnsClientServerAddress -InterfaceIndex $nic.InterfaceIndex -ServerAddresses @($TargetDns1, $TargetDns2)
        ipconfig /flushdns | Out-Null
        ipconfig /registerdns | Out-Null
        Start-Sleep -Seconds 5
    }
}

function Test-TargetDnsResolutionFromMachine {
    param(
        [string]$IpAddress,
        [pscredential]$Credential,
        [psobject]$Config
    )

    Invoke-TrustedRemoteCommand -ComputerName $IpAddress -Credential $Credential -LogPath $logPath -ArgumentList @(
        $Config.TargetDomainFqdn,
        $Config.TargetDomainControllerFqdn,
        $Config.TargetDnsServers[0]
    ) -ScriptBlock {
        param(
            [string]$TargetDomainFqdn,
            [string]$TargetDc1,
            [string]$TargetDns1
        )

        Resolve-DnsName -Name $TargetDomainFqdn -Server $TargetDns1 -ErrorAction Stop | Out-Null
        Resolve-DnsName -Name $TargetDc1 -Server $TargetDns1 -ErrorAction Stop | Out-Null
        $true
    } | Out-Null
}

function Test-TargetComputerObjectState {
    param(
        [string]$ComputerName,
        [string]$ExpectedTargetOu,
        [psobject]$Config,
        [pscredential]$Credential
    )

    try {
        $result = Invoke-Command -ComputerName $Config.TargetDirectoryExecutionHostIp -Credential $Credential -ArgumentList @(
            $ComputerName,
            $ExpectedTargetOu
        ) -ScriptBlock {
            param(
                [string]$ComputerName,
                [string]$ExpectedTargetOu
            )

            Import-Module ActiveDirectory -ErrorAction Stop
            $computer = Get-ADComputer -Identity $ComputerName -Properties DistinguishedName -ErrorAction SilentlyContinue

            if ($null -eq $computer) {
                [pscustomobject]@{
                    Success = $true
                    ObjectExists = $false
                    DistinguishedName = ""
                    InExpectedOu = $false
                    Error = ""
                }
            }
            else {
                $distinguishedName = [string]$computer.DistinguishedName
                $expectedSuffix = "CN=$ComputerName,$ExpectedTargetOu"
                [pscustomobject]@{
                    Success = $true
                    ObjectExists = $true
                    DistinguishedName = $distinguishedName
                    InExpectedOu = ($distinguishedName -ieq $expectedSuffix)
                    Error = ""
                }
            }
        } -ErrorAction Stop

        return $result
    }
    catch {
        return [pscustomobject]@{
            Success = $false
            ObjectExists = $false
            DistinguishedName = ""
            InExpectedOu = $false
            Error = $_.Exception.Message
        }
    }
}

function Wait-ForPostJoinEvidence {
    param(
        [string]$ComputerName,
        [string]$IpAddress,
        [string]$ExpectedTargetOu,
        [pscredential]$LocalCredential,
        [pscredential]$TargetDirectoryCredential,
        [psobject]$Config,
        [int]$MaxAttempts = 40,
        [int]$DelaySeconds = 30
    )

    $lastResult = [pscustomobject]@{
        Status = "NoEvidence"
        PingOk = $false
        MembershipSuccess = $false
        MembershipDomain = ""
        AdObjectExists = $false
        AdObjectDn = ""
        InExpectedOu = $false
        Error = ""
    }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        Write-MigrationStep -ComputerName $ComputerName -IpAddress $IpAddress -Message "Waiting for post-join evidence (attempt $attempt/$MaxAttempts)"
        Start-Sleep -Seconds $DelaySeconds

        $pingOk = $false
        try {
            $pingOk = Test-Connection -ComputerName $IpAddress -Count 1 -Quiet -ErrorAction Stop
        }
        catch {
            $pingOk = $false
        }

        $membership = Get-CurrentMembershipState -IpAddress $IpAddress -Credential $LocalCredential
        if ($membership.Success -and $membership.PartOfDomain -and $membership.Domain -ieq $Config.TargetDomainFqdn) {
            Write-MigrationStep -ComputerName $ComputerName -IpAddress $IpAddress -Message "WinRM reachable and machine confirmed in target domain" -Level "SUCCESS"
            return [pscustomobject]@{
                Status = "WinRmTargetConfirmed"
                PingOk = $pingOk
                MembershipSuccess = $true
                MembershipDomain = $membership.Domain
                AdObjectExists = $false
                AdObjectDn = ""
                InExpectedOu = $false
                Error = ""
            }
        }

        $adState = Test-TargetComputerObjectState -ComputerName $ComputerName -ExpectedTargetOu $ExpectedTargetOu -Config $Config -Credential $TargetDirectoryCredential

        $lastResult = [pscustomobject]@{
            Status = "NoEvidence"
            PingOk = $pingOk
            MembershipSuccess = [bool]$membership.Success
            MembershipDomain = [string]$membership.Domain
            AdObjectExists = [bool]$adState.ObjectExists
            AdObjectDn = [string]$adState.DistinguishedName
            InExpectedOu = [bool]$adState.InExpectedOu
            Error = ""
        }

        if ($adState.Success -and $adState.ObjectExists -and $pingOk) {
            Write-MigrationStep -ComputerName $ComputerName -IpAddress $IpAddress -Message "Target AD object exists and host responds to ping; awaiting target bootstrap/manageability recovery" -Level "WARN"
            return [pscustomobject]@{
                Status = "AdObjectConfirmedAwaitingManageability"
                PingOk = $pingOk
                MembershipSuccess = [bool]$membership.Success
                MembershipDomain = [string]$membership.Domain
                AdObjectExists = $true
                AdObjectDn = [string]$adState.DistinguishedName
                InExpectedOu = [bool]$adState.InExpectedOu
                Error = ""
            }
        }

        if (-not $adState.Success) {
            $lastResult.Error = $adState.Error
        }
    }

    return $lastResult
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
        Write-MigrationStep -ComputerName $ComputerName -IpAddress $IpAddress -Message "Waiting for ReadyForAdmt stabilization (attempt $attempt/$MaxAttempts)"
        Start-Sleep -Seconds $DelaySeconds
        $state = Test-TargetReadyState -ComputerName $ComputerName -IpAddress $IpAddress -Credential $Credential -Config $Config
        $lastState = $state

        if ($state.ReadyForAdmt) {
            Write-MigrationStep -ComputerName $ComputerName -IpAddress $IpAddress -Message "Machine reached ReadyForAdmt state" -Level "SUCCESS"
            return $state
        }
    }

    return $lastState
}

foreach ($row in $manifest) {
    $computerName = $row.ComputerName
    $ipAddress = $row.IPAddress
    $targetOu = $row.TargetOU

    Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Starting migration"

    $moveIssued = $false
    $cameBackInTarget = $false
    $dnsCutoverOk = $false
    $secureChannelOk = $false
    $finalStatus = "Unknown"
    $notes = @()
    $redemptionUsed = $false
    $membershipClassification = "Unknown"

    $preState = Test-TargetReadyState -ComputerName $computerName -IpAddress $ipAddress -Credential $localAdminCred -Config $config
    if ($preState.ReadyForAdmt) {
        $cameBackInTarget = $true
        $dnsCutoverOk = $true
        $secureChannelOk = $true
        $finalStatus = "ReadyForAdmt"
        $notes += "Machine already healthy in target domain; skipping move"
        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Machine already ReadyForAdmt; skipping move" -Level "SUCCESS"
    }
    else {
        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Probing current membership state"
        $currentMembership = Get-CurrentMembershipState -IpAddress $ipAddress -Credential $localAdminCred
        $membershipClassification = Get-MembershipClassification -MembershipState $currentMembership -Config $config

        if (-not $currentMembership.Success) {
            $finalStatus = "MembershipProbeFailed"
            $notes += $currentMembership.Error
            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Membership probe failed: $($currentMembership.Error)" -Level "ERROR"
        }
        else {
            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Membership probe: PartOfDomain=$($currentMembership.PartOfDomain) Domain=$($currentMembership.Domain) Classification=$membershipClassification"

            try {
                if ($membershipClassification -eq "HealthySourceJoined") {
                    Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Issuing single-command source unjoin + target join + restart"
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
                    Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Move command issued; restart expected" -Level "SUCCESS"
                }
                elseif ($membershipClassification -eq "HealthyTargetJoined") {
                    $cameBackInTarget = $true
                    $dnsCutoverOk = $true
                    $secureChannelOk = $true
                    $finalStatus = "ReadyForAdmt"
                    $notes += "Machine already target-joined; migration move skipped"
                    Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Machine already target-joined; move skipped" -Level "SUCCESS"
                }
                else {
                    if (-not $EnableBrokenStateRedemption) {
                        $finalStatus = "RequiresRedemption"
                        $notes += "Broken or orphaned membership state detected. Auto-recovery is disabled by policy."
                        if ($NotifyOperatorOnBrokenState) {
                            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Broken/orphaned state detected. Redemption is required and auto-recovery is disabled." -Level "ERROR"
                        }
                    }
                    else {
                        $redemptionUsed = $true
                        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Broken/orphaned state detected. Starting redemption flow." -Level "WARN"

                        if ([bool](Get-ConfigDefault -Config $config -Name "BrokenStateTargetDnsCutoverBeforeJoin" -Fallback $true)) {
                            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Applying target DNS before redemption join"
                            Set-TargetDnsClientServers -IpAddress $ipAddress -Credential $localAdminCred -Config $config
                            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Target DNS applied for redemption" -Level "SUCCESS"

                            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Validating target DNS resolution from machine before redemption join"
                            Test-TargetDnsResolutionFromMachine -IpAddress $ipAddress -Credential $localAdminCred -Config $config
                            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Target DNS resolution validated for redemption" -Level "SUCCESS"
                        }

                        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Issuing redemption join-only command with restart" -Level "WARN"
                        Invoke-TrustedRemoteCommand -ComputerName $ipAddress -Credential $localAdminCred -LogPath $logPath -ArgumentList @(
                            $config.TargetDomainFqdn,
                            $targetJoinCred,
                            $targetOu
                        ) -ScriptBlock {
                            param(
                                [string]$TargetDomain,
                                [System.Management.Automation.PSCredential]$JoinCred,
                                [string]$OUPath
                            )

                            Add-Computer -DomainName $TargetDomain -Credential $JoinCred -OUPath $OUPath -Restart -Force -ErrorAction Stop
                        }

                        $moveIssued = $true
                        $notes += "Broken-state redemption flow used"
                        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Redemption join command issued; restart expected" -Level "SUCCESS"
                    }
                }
            }
            catch {
                $message = $_.Exception.Message

                if ($message -match 'Closing the remote server shell instance failed' -or
                    $message -match 'The I/O operation has been aborted' -or
                    $message -match 'The client cannot connect because the destination computer is restarting') {

                    $moveIssued = $true
                    if ($redemptionUsed) {
                        $notes += "Remote shell closed during restart after redemption join; treating move as issued"
                        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Remote shell closed during redemption restart; treating move as issued" -Level "WARN"
                    }
                    else {
                        $notes += "Remote shell closed during restart after Add-Computer; treating move as issued"
                        Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Remote shell closed during restart; treating move as issued" -Level "WARN"
                    }
                }
                else {
                    $finalStatus = "MoveCommandFailed"
                    $notes += $message
                    Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Move command failed: $message" -Level "ERROR"
                }
            }
        }

        if ($moveIssued) {
            $waitMaxAttempts = if ($redemptionUsed) { [int](Get-ConfigDefault -Config $config -Name "BrokenStateWaitMaxAttempts" -Fallback 40) } else { 40 }
            $waitDelaySeconds = if ($redemptionUsed) { [int](Get-ConfigDefault -Config $config -Name "BrokenStateWaitDelaySeconds" -Fallback 30) } else { 30 }

            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Waiting for machine to reboot and present post-join evidence"
            $postJoinState = Wait-ForPostJoinEvidence -ComputerName $computerName -IpAddress $ipAddress -ExpectedTargetOu $targetOu -LocalCredential $localAdminCred -TargetDirectoryCredential $targetDirectoryAdminCred -Config $config -MaxAttempts $waitMaxAttempts -DelaySeconds $waitDelaySeconds

            if ($postJoinState.Status -eq "WinRmTargetConfirmed") {
                $cameBackInTarget = $true
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Machine returned with WinRM in target domain" -Level "SUCCESS"
            }
            elseif ($postJoinState.Status -eq "AdObjectConfirmedAwaitingManageability") {
                $finalStatus = "JoinedTargetAwaitingBootstrap"
                $notes += "Target join confirmed in AD but WinRM/manageability not yet recovered"
                if (-not [string]::IsNullOrWhiteSpace($postJoinState.AdObjectDn)) {
                    $notes += "TargetAdObject=$($postJoinState.AdObjectDn)"
                }
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Target join likely succeeded; waiting for target bootstrap/GPO to restore manageability" -Level "WARN"
            }
            else {
                $finalStatus = "DidNotReturnInTarget"
                $notes += "Machine did not present target-join evidence within wait window"
                if (-not [string]::IsNullOrWhiteSpace($postJoinState.Error)) {
                    $notes += $postJoinState.Error
                }
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Machine did not present target-join evidence within wait window" -Level "ERROR"
            }
        }

        if ($cameBackInTarget) {
            try {
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Performing DNS client handoff to target DCs"
                Set-TargetDnsClientServers -IpAddress $ipAddress -Credential $localAdminCred -Config $config
                $dnsCutoverOk = $true
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "DNS client handoff completed" -Level "SUCCESS"
            }
            catch {
                $finalStatus = "DnsCutoverFailed"
                $notes += $_.Exception.Message
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "DNS cutover failed: $($_.Exception.Message)" -Level "ERROR"
            }
        }

        if ($dnsCutoverOk) {
            $validationMaxAttempts = if ($redemptionUsed) { [int](Get-ConfigDefault -Config $config -Name "BrokenStateValidationMaxAttempts" -Fallback 18) } else { 18 }
            $validationDelaySeconds = if ($redemptionUsed) { [int](Get-ConfigDefault -Config $config -Name "BrokenStateValidationDelaySeconds" -Fallback 20) } else { 20 }

            Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Waiting for secure channel / ReadyForAdmt stabilization"
            $validation = Wait-ForReadyForAdmtState -ComputerName $computerName -IpAddress $ipAddress -Credential $localAdminCred -Config $config -MaxAttempts $validationMaxAttempts -DelaySeconds $validationDelaySeconds

            if ($validation -and $validation.ReadyForAdmt) {
                $secureChannelOk = $true
                $finalStatus = "ReadyForAdmt"
                if ($redemptionUsed) {
                    $notes += "Broken-state redemption succeeded"
                }
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Machine validated as ReadyForAdmt" -Level "SUCCESS"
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
                Write-MigrationStep -ComputerName $computerName -IpAddress $ipAddress -Message "Machine did not reach ReadyForAdmt" -Level "ERROR"
            }
        }
    }

    $executionResults += [pscustomobject]@{
        ComputerName = $computerName
        IPAddress = $ipAddress
        MembershipClassification = $membershipClassification
        RedemptionUsed = $redemptionUsed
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

$hardFailures = @($executionResults | Where-Object { $_.FinalStatus -notin @("ReadyForAdmt","JoinedTargetAwaitingBootstrap") })
if ($hardFailures.Count -gt 0) {
    throw "Migration stage failed for $($hardFailures.Count) computer(s). Stopping workflow before validation/ADMT."
}