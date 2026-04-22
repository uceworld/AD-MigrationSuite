param(
    [string]$ConfigPath = "C:\AD-MigrationSuite\Config\IdentityMigrationSuiteConfig.json",
    [string]$RunId = ""
)

$ErrorActionPreference = "Stop"
Import-Module "C:\AD-MigrationSuite\Shared\MigrationSuite.Common.psm1" -Force

$config = Get-IdentityMigrationConfig -ConfigPath $ConfigPath
$node = $config.UserMigration
$run = New-IdentityRunContext -RootNode $node -RunId $RunId
$logPath = Join-Path $run.LogRoot "11a-Ensure-PesServiceReady.log"

Assert-PathExists -Path $config.CredentialFiles.SourceDirectoryRead -Description "Source credential"
$sourceCred = Import-Clixml -Path $config.CredentialFiles.SourceDirectoryRead

$result = Invoke-TrustedRemoteCommand -ComputerName $config.SourcePesHostIp -Credential $sourceCred -LogPath $logPath -ScriptBlock {
    $svc = Get-Service PesSvc -ErrorAction Stop

    if ($svc.Status -ne "Running") {
        Start-Service PesSvc -ErrorAction Stop
        Start-Sleep -Seconds 3
        $svc = Get-Service PesSvc -ErrorAction Stop
    }

    [pscustomobject]@{
        Name = $svc.Name
        Status = $svc.Status.ToString()
        StartType = $svc.StartType.ToString()
    }
}

if ($result.Status -ne "Running") {
    throw "PesSvc is not running after start attempt."
}

$result | Format-Table -AutoSize
Write-SuiteLog -LogPath $logPath -Level SUCCESS -Message "PesSvc is running on $($config.SourcePesHostIp)"