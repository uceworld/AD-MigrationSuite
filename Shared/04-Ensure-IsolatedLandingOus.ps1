param(
    [ValidateSet("User","Group")]
    [Parameter(Mandatory)][string]$Mode,
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$run = New-IdentityRunContext -RootNode ([pscustomobject]@{ RunRoot = $config.RunRoot }) -RunId $RunId
$logPath = Join-Path $run.LogRoot "04-Ensure-IsolatedLandingOus.log"

$targetCred = Import-Clixml -Path $config.CredentialFiles.TargetDirectoryAdmin

if ($Mode -eq "User") {
    $enabled = [bool](Get-ConfigDefault -Config $config -Name "UserIsolationEnabled" -Fallback $true)
    $ouDn = [string]$config.UserMigration.Admt.UserIsolatedLandingOuDn
}
else {
    $enabled = [bool](Get-ConfigDefault -Config $config -Name "GroupIsolationEnabled" -Fallback $true)
    $ouDn = [string]$config.GroupMigration.Admt.GroupIsolatedLandingOuDn
}

$autoCreate = [bool](Get-ConfigDefault -Config $config -Name "AutoCreateIsolatedOuIfMissing" -Fallback $true)

if (-not $enabled) {
    Write-SuiteLog -LogPath $logPath -Level WARN -Message "$Mode isolation is disabled. Skipping isolated OU ensure."
    exit 0
}

if (-not (Test-MeaningfulValue -Value $ouDn)) {
    throw "$Mode isolated landing OU DN is not configured."
}

Write-SuiteLog -LogPath $logPath -Message "Ensuring isolated OU for $Mode mode: $ouDn"

$result = Invoke-TrustedRemoteCommand -ComputerName $config.TargetDirectoryExecutionHostIp -Credential $targetCred -LogPath $logPath -ArgumentList @(
    $config.TargetDomainFqdn,
    $ouDn,
    $autoCreate
) -ScriptBlock {
    param(
        [string]$TargetDomainFqdn,
        [string]$OuDn,
        [bool]$AutoCreateIfMissing
    )

    Import-Module ActiveDirectory -ErrorAction Stop

    $domainDn = (Get-ADDomain -Server $TargetDomainFqdn).DistinguishedName
    $parts = @($OuDn -split '(?<!\\),')
    $domainParts = @($parts | Where-Object { $_ -like 'DC=*' })
    $ouParts = @($parts | Where-Object { $_ -like 'OU=*' })
    $targetDomainPath = ($domainParts -join ',')

    if ($targetDomainPath -ne $domainDn) {
        throw "Target OU domain path does not match target domain. OU='$OuDn' Domain='$domainDn'"
    }

    $currentPath = $domainDn
    $createdAny = $false

    for ($idx = $ouParts.Count - 1; $idx -ge 0; $idx--) {
        $ouPart = $ouParts[$idx]
        $ouName = $ouPart.Substring(3)

        $child = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -LDAPFilter "(ou=$ouName)" -SearchBase $currentPath -SearchScope OneLevel -ErrorAction SilentlyContinue | Select-Object -First 1

        if ($null -eq $child) {
            if (-not $AutoCreateIfMissing) {
                return [pscustomobject]@{
                    Exists = $false
                    Created = $false
                    DistinguishedName = ""
                }
            }

            New-ADOrganizationalUnit -Server $TargetDomainFqdn -Name $ouName -Path $currentPath -ProtectedFromAccidentalDeletion:$false -ErrorAction Stop | Out-Null
            $child = Get-ADOrganizationalUnit -Server $TargetDomainFqdn -LDAPFilter "(ou=$ouName)" -SearchBase $currentPath -SearchScope OneLevel -ErrorAction Stop | Select-Object -First 1
            $createdAny = $true
        }

        $currentPath = $child.DistinguishedName
    }

    [pscustomobject]@{
        Exists = $true
        Created = $createdAny
        DistinguishedName = $currentPath
    }
}

if (-not $result.Exists) {
    throw "Isolated OU missing and auto-create is disabled: $ouDn"
}

if ($result.Created) {
    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Created isolated OU path: $($result.DistinguishedName)"
}
else {
    Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "Isolated OU already exists: $($result.DistinguishedName)"
}