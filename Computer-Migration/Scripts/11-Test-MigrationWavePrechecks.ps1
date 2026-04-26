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

$logPath = Join-Path $run.LogRoot "11-Test-MigrationWavePrechecks.log"

Assert-PathExists -Path $config.CredentialFiles.LocalAdmin -Description "Local admin credential file"
Assert-PathExists -Path $config.CredentialFiles.TargetJoin -Description "Target join credential file"
Assert-PathExists -Path $ManifestPath -Description "Wave manifest"

$manifest = @(Import-Csv $ManifestPath | Where-Object { $_.Enabled -eq "True" })
if (-not $manifest) {
    throw "No enabled computers found in $ManifestPath"
}

$results = @()

foreach ($row in $manifest) {
    $computerName = $row.ComputerName
    $ipAddress = $row.IPAddress
    $notes = @()
    $finalStatus = "Unknown"

    Write-MigrationLog -LogPath $logPath -Message "[$computerName][$ipAddress] Starting precheck"

    $pingOk = $false
    $winRmOk = $false
    $targetDcResolveOk = $false
    $targetDcPort5985Ok = $false

    try {
        $pingOk = Test-Connection -ComputerName $ipAddress -Count 1 -Quiet -ErrorAction Stop
    }
    catch {
        $notes += "Ping failed: $($_.Exception.Message)"
    }

    try {
        $winRmOk = Test-TrustedWsManEndpoint -ComputerName $ipAddress -LogPath $logPath
    }
    catch {
        $notes += "WinRM failed: $($_.Exception.Message)"
    }

    try {
        Resolve-DnsName -Name $config.TargetDomainControllerFqdn -ErrorAction Stop | Out-Null
        $targetDcResolveOk = $true
    }
    catch {
        $notes += "Target DC resolution failed: $($_.Exception.Message)"
    }

    try {
        $previousProgressPreference = $ProgressPreference
        try {
            $ProgressPreference = 'SilentlyContinue'
            $tnc = Test-NetConnection -ComputerName $config.TargetDomainControllerFqdn -Port 5985 -WarningAction SilentlyContinue
        }
        finally {
            $ProgressPreference = $previousProgressPreference
        }

        $targetDcPort5985Ok = [bool]$tnc.TcpTestSucceeded
        if (-not $targetDcPort5985Ok) {
            $notes += "Target DC port 5985 failed"
        }
    }
    catch {
        $notes += "Target DC port test failed: $($_.Exception.Message)"
    }

    if ($winRmOk -and $targetDcResolveOk -and $targetDcPort5985Ok) {
        $finalStatus = "PrecheckPassed"

        if (-not $pingOk) {
            $notes += "ICMP/ping failed but WinRM succeeded; treating ping as informational only"
        }
    }
    else {
        $finalStatus = "PrecheckFailed"

        if (-not $winRmOk) {
            $notes += "WinRM is required"
        }

        if (-not $targetDcResolveOk) {
            $notes += "Target DC resolution is required"
        }

        if (-not $targetDcPort5985Ok) {
            $notes += "Target DC WinRM port 5985 is required"
        }
    }

    $results += [pscustomobject]@{
        ComputerName       = $computerName
        IPAddress          = $ipAddress
        PingOk             = $pingOk
        WinRmOk            = $winRmOk
        TargetDcResolveOk  = $targetDcResolveOk
        TargetDcPort5985Ok = $targetDcPort5985Ok
        FinalStatus        = $finalStatus
        Notes              = ($notes -join "; ")
    }
}

$resultPath = Join-Path $ResultRoot ("Wave-PrecheckResults-" + $run.RunId + ".csv")
$results | Export-Csv -Path $resultPath -NoTypeInformation -Encoding UTF8
$results | Format-Table -AutoSize