param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [Parameter(Mandatory = $true)][string]$ManifestPath,
    [string]$RunId = "",
    [string]$ResultRoot = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Initialize-MigrationAutomationBootstrap -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config -RunId $RunId

if ([string]::IsNullOrWhiteSpace($ResultRoot)) {
    $ResultRoot = $config.ResultRoot
}

New-Item -Path $ResultRoot -ItemType Directory -Force | Out-Null

$logPath = Join-Path $run.LogRoot "12-Test-MigrationWaveValidation.log"

Assert-PathExists -Path $config.CredentialFiles.TargetJoin -Description "Target join credential file"
Assert-PathExists -Path $ManifestPath -Description "Validation manifest"

$targetJoinCred = Import-Clixml -Path $config.CredentialFiles.TargetJoin
$manifest = @(Import-Csv $ManifestPath | Where-Object { $_.Enabled -eq "True" })

$results = @()

foreach ($row in $manifest) {
    $computerName = $row.ComputerName
    $ipAddress = $row.IPAddress
    $notes = @()
    $finalStatus = "Unknown"

    Write-MigrationLog -LogPath $logPath -Message "[$computerName][$ipAddress] Starting validation"

    $targetMembershipOk = $false
    $dnsCutoverOk = $false
    $secureChannelOk = $false

    try {
        $validation = Invoke-TrustedRemoteCommand -ComputerName $ipAddress -Credential $targetJoinCred -LogPath $logPath -ArgumentList @(
            $config.TargetDomainFqdn,
            $config.TargetDnsServers[0],
            $config.TargetDnsServers[1]
        ) -ScriptBlock {
            param(
                [string]$TargetDomainFqdn,
                [string]$TargetDns1,
                [string]$TargetDns2
            )

            $cs = Get-CimInstance -ClassName Win32_ComputerSystem
            $nic = Get-DnsClientServerAddress -AddressFamily IPv4 |
                Where-Object { $_.ServerAddresses -ne $null -and $_.InterfaceAlias -notmatch "Loopback|vEthernet" } |
                Select-Object -First 1

            $dnsOk = $false
            if ($nic) {
                $servers = @($nic.ServerAddresses)
                $dnsOk = (($servers -contains $TargetDns1) -and ($servers -contains $TargetDns2))
            }

            $secure = Test-ComputerSecureChannel

            [pscustomobject]@{
                PartOfDomain = [bool]$cs.PartOfDomain
                Domain = $cs.Domain
                DnsCutoverOk = $dnsOk
                SecureChannelOk = [bool]$secure
            }
        }

        $targetMembershipOk = ($validation.PartOfDomain -and $validation.Domain -ieq $config.TargetDomainFqdn)
        $dnsCutoverOk = [bool]$validation.DnsCutoverOk
        $secureChannelOk = [bool]$validation.SecureChannelOk

        if (-not $targetMembershipOk) { $notes += "Computer is not joined to target domain" }
        if (-not $dnsCutoverOk) { $notes += "DNS cutover not confirmed" }
        if (-not $secureChannelOk) { $notes += "Secure channel failed" }

        if ($targetMembershipOk -and $dnsCutoverOk -and $secureChannelOk) {
            $finalStatus = "Validated"
        }
        else {
            $finalStatus = "ValidationFailed"
        }
    }
    catch {
        $finalStatus = "ValidationFailed"
        $notes += $_.Exception.Message
    }

    $results += [pscustomobject]@{
        ComputerName = $computerName
        IPAddress = $ipAddress
        TargetMembershipOk = $targetMembershipOk
        DnsCutoverOk = $dnsCutoverOk
        SecureChannelOk = $secureChannelOk
        FinalStatus = $finalStatus
        Notes = ($notes -join "; ")
    }
}

$resultPath = Join-Path $ResultRoot ("Wave-ValidationResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
$results | Format-Table -AutoSize