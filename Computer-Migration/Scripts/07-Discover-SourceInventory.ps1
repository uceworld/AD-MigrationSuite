param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Computer-Migration\Config\MigrationAutomationConfig.json",
    [switch]$IncludeDisabled
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Computer-Migration\Scripts\Migration.Common.psm1" -Force

$config = Initialize-MigrationAutomationBootstrap -ConfigPath $ConfigPath
$run = New-MigrationRunContext -Config $config
$logPath = Join-Path $run.LogRoot "07-Discover-SourceInventory.log"

Assert-PathExists -Path $config.CredentialFiles.SourceDirectoryRead -Description "Source directory read credential file"

if (-not ($config.PSObject.Properties.Name -contains "SourceDirectoryExecutionHostIp")) {
    throw "SourceDirectoryExecutionHostIp is missing from config."
}

if ([string]::IsNullOrWhiteSpace($config.SourceDirectoryExecutionHostIp)) {
    throw "SourceDirectoryExecutionHostIp is empty in config."
}

$sourceCred = Import-Clixml -Path $config.CredentialFiles.SourceDirectoryRead
$executionHost = $config.SourceDirectoryExecutionHostIp

Write-MigrationLog -LogPath $logPath -Message "Starting source inventory discovery on $executionHost"

$generated = Invoke-TrustedRemoteCommand -ComputerName $executionHost -Credential $sourceCred -LogPath $logPath -ArgumentList @(
    $config.SourceDomainControllerFqdn,
    $config.SourceDomainFqdn,
    [bool]$IncludeDisabled
) -ScriptBlock {
    param(
        [string]$SourceDomainControllerFqdn,
        [string]$SourceDomainFqdn,
        [bool]$IncludeDisabled
    )

    $ErrorActionPreference = "Stop"
    Import-Module ActiveDirectory -ErrorAction Stop

    $computerFilter = if ($IncludeDisabled) { "*" } else { "Enabled -eq 'True'" }
    $computers = Get-ADComputer -Server $SourceDomainControllerFqdn -Filter $computerFilter -Properties DNSHostName,DistinguishedName,OperatingSystem,Enabled,LastLogonDate,Description,IPv4Address
    $domainControllers = @(Get-ADDomainController -Server $SourceDomainControllerFqdn -Filter * | Select-Object -ExpandProperty HostName) | ForEach-Object { $_.Trim().ToUpperInvariant() }

    foreach ($computer in $computers) {
        $fqdn = if ($computer.DNSHostName) { $computer.DNSHostName } else { "" }
        $isDc = $false

        if ($fqdn) {
            $isDc = $domainControllers -contains $fqdn.Trim().ToUpperInvariant()
        }

        if ($isDc) { continue }
        if ((-not $IncludeDisabled) -and (-not $computer.Enabled)) { continue }

        $sourceOu = ($computer.DistinguishedName -replace '^CN=.*?,', '')

        [pscustomobject]@{
            ComputerName = $computer.Name
            DnsHostName = $computer.DNSHostName
            DistinguishedName = $computer.DistinguishedName
            SourceOU = $sourceOu
            SourceDomain = $SourceDomainFqdn
            IPAddress = $computer.IPv4Address
            OperatingSystem = $computer.OperatingSystem
            Enabled = [string]$computer.Enabled
            IsDomainController = [string]$isDc
            LastLogonDate = if ($computer.LastLogonDate) { $computer.LastLogonDate.ToString("s") } else { "" }
            Description = $computer.Description
            Site = ""
            DiscoveredUtc = (Get-Date).ToUniversalTime().ToString("o")
            DiscoverySource = $SourceDomainControllerFqdn
        }
    }
}

if (-not $generated) {
    throw "Remote discovery returned zero rows from $executionHost"
}

$generatedPath = $config.InventoryFiles.Generated
$generated |
    Select-Object ComputerName, DnsHostName, DistinguishedName, SourceOU, SourceDomain, IPAddress, OperatingSystem, Enabled, IsDomainController, LastLogonDate, Description, Site, DiscoveredUtc, DiscoverySource |
    Sort-Object ComputerName |
    Export-Csv -Path $generatedPath -NoTypeInformation -Encoding UTF8

$computerCount = @($generated).Count
Write-MigrationLog -LogPath $logPath -Level SUCCESS -Message "Generated inventory written to $generatedPath"
Write-MigrationLog -LogPath $logPath -Message "Discovered $computerCount computer(s)"

[pscustomobject]@{
    GeneratedFile = $generatedPath
    DiscoveredCount = $computerCount
} | Format-Table -AutoSize