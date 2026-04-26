param(
    [string]$ProjectRoot = "C:\AD-MigrationSuite\Computer-Migration",

    [string]$SourceDomainFqdn = "admdp.local",
    [string]$TargetDomainFqdn = "peopleinc.local",

    [string]$SourceDomainDn = "DC=admdp,DC=local",
    [string]$TargetDomainDn = "DC=peopleinc,DC=local",

    [string]$SourceDirectoryExecutionHostIp = "10.30.2.10",
    [string]$SourceDomainControllerFqdn = "LAB-LEGACY-A-DC.admdp.local",
    [string]$SourceDirectoryExecutionHostName = "LAB-LEGACY-A-DC.admdp.local",

    [string]$TargetDirectoryExecutionHostIp = "10.30.2.20",
    [string]$TargetDomainControllerFqdn = "LAB-TARGET-DC1.peopleinc.local",
    [string]$TargetDirectoryExecutionHostName = "LAB-TARGET-DC1.peopleinc.local",

    [string]$JumpBoxName = "LAB-JUMP-01",
    [string]$JumpBoxIp = "10.30.1.10",

    [string]$AdmtServerName = "LAB-ADMT-01",
    [string]$AdmtServerIp = "10.30.2.30",

    [string]$AdmtServerScriptRoot = "C:\ADMT-Automation-Test\SecurityTranslation\Scripts",
    [string]$AdmtServerRunRoot = "C:\ADMT-Automation-Test\SecurityTranslation\Runs",

    [string]$FallbackTargetOu = "OU=ADMDP,OU=Computers,OU=Migrated,DC=peopleinc,DC=local"
)

$ErrorActionPreference = "Stop"

$config = [ordered]@{
    ProjectRoot = $ProjectRoot
    ConfigRoot = Join-Path $ProjectRoot "Config"
    LogRoot = Join-Path $ProjectRoot "Logs"
    ResultRoot = Join-Path $ProjectRoot "Results"
    RollbackBackupRoot = Join-Path $ProjectRoot "RollbackBackups"
    RunRoot = Join-Path $ProjectRoot "Runs"
    ScriptRoot = Join-Path $ProjectRoot "Scripts"
    SecretRoot = Join-Path $ProjectRoot "Secrets"
    WaveArtifactRoot = Join-Path (Join-Path $ProjectRoot "Config") "WaveArtifacts"

    SourceDomainFqdn = $SourceDomainFqdn
    TargetDomainFqdn = $TargetDomainFqdn
    SourceDomainDn = $SourceDomainDn
    TargetDomainDn = $TargetDomainDn

    SourceDnsServers = @(
        "10.30.2.10",
        "10.30.2.12"
    )

    TargetDnsServers = @(
        "10.30.2.20",
        "10.30.2.21"
    )

    JumpBoxName = $JumpBoxName
    JumpBoxIp = $JumpBoxIp

    SourceDomainControllerFqdn = $SourceDomainControllerFqdn
    SourceDirectoryExecutionHostName = $SourceDirectoryExecutionHostName
    SourceDirectoryExecutionHostIp = $SourceDirectoryExecutionHostIp

    TargetDomainControllerFqdn = $TargetDomainControllerFqdn
    TargetDirectoryExecutionHostName = $TargetDirectoryExecutionHostName
    TargetDirectoryExecutionHostIp = $TargetDirectoryExecutionHostIp

    DirectoryRemotingTransport = "IP"

    AdmtServerName = $AdmtServerName
    AdmtServerIp = $AdmtServerIp
    AdmtServerScriptRoot = $AdmtServerScriptRoot
    AdmtServerRunRoot = $AdmtServerRunRoot
    AdmtWorkerScriptLocalPath = Join-Path $ProjectRoot "Scripts\06a-Run-AdmtSecurityTranslationOnAdmtServer.ps1"
    AdmtWorkerScriptRemoteName = "06a-Run-AdmtSecurityTranslationOnAdmtServer.ps1"
    ScheduledTaskName = "ADMT-SecurityTranslation-Worker"

    CredentialFiles = [ordered]@{
        LocalAdmin = Join-Path $ProjectRoot "Secrets\LocalAdminCred.xml"
        SourceUnjoin = Join-Path $ProjectRoot "Secrets\SourceUnjoinCred.xml"
        TargetJoin = Join-Path $ProjectRoot "Secrets\TargetJoinCred.xml"
        SourceDirectoryRead = Join-Path $ProjectRoot "Secrets\SourceUnjoinCred.xml"
        TargetDirectoryAdmin = Join-Path $ProjectRoot "Secrets\TargetJoinCred.xml"
    }

    InventoryFiles = [ordered]@{
        Generated = Join-Path $ProjectRoot "Config\MasterInventory-Generated.csv"
        Overrides = Join-Path $ProjectRoot "Config\MasterInventory-Overrides.csv"
        Merged = Join-Path $ProjectRoot "Config\MasterInventory-Merged.csv"
        OuRules = Join-Path $ProjectRoot "Config\OuResolutionRules.csv"
    }

    Defaults = [ordered]@{
        FallbackTargetOu = $FallbackTargetOu
        ExcludeDisabled = $true
        AutoDiscoverIfGeneratedMissing = $true
        UseExistingGeneratedInventoryIfPresent = $true
        AutoResolveOu = $true
        AutoCreateOu = $false

        EnableSourceOuMirroring = $false
        CreateMirroredTargetOusWhenMissing = $false
        UseFallbackOuWhenMirroredOuMissing = $true
        ValidateResolvedTargetOuExists = $true

        ResumeSkipCompletedStages = $true

        PrecheckThrottle = 25
        BackupThrottle = 10
        MigrationThrottle = 8
        ValidationThrottle = 15
        TaskTimeoutMinutes = 60

        AllowedInteractiveUsers = @("LocalMigrationAdmin")

        DefaultWave = "001"
        DefaultBatch = "001"

        EnableAdmtReadinessPrecheck = $true
        AdmtReadinessPorts = @(
            135,
            445
        )
        AdmtHeartbeatSeconds = 60

        DefaultInScopeForDiscoveredRows = $true
        AutoAssignWavesForUnmappedRows = $true
        AutoWaveSize = 100
        AutoBatchSize = 25
        WaveStartNumber = 1
        BatchStartNumber = 1
        WaveNumberPadding = 3
        BatchNumberPadding = 3
        AutoAssignmentSortBy = @(
            "Site",
            "SourceOU",
            "ComputerName"
        )
        PreserveExistingWaveAssignments = $true
        PreserveExistingBatchAssignments = $true
        AllowAutoBatchWithinExplicitWave = $true

        EnableBrokenStateRedemption = $true
        NotifyOperatorOnBrokenState = $true
        FailWaveOnBrokenStateWhenAutoRecoverDisabled = $true
        BrokenStateTargetDnsCutoverBeforeJoin = $true
        BrokenStateWaitMaxAttempts = 40
        BrokenStateWaitDelaySeconds = 30
        BrokenStateValidationMaxAttempts = 18
        BrokenStateValidationDelaySeconds = 20

        LightweightBackupMode = $true
        IncludeSmbMetadataInBackup = $false
        IncludeRootAclSnapshotInBackup = $false
        IncludeQueryUserInBackup = $false
        IncludeNetShareInBackup = $false
        QueryUserInformationalOnly = $true
        NetShareInformationalOnly = $true
        BackupWorkerMaxAttempts = 24
        BackupWorkerPollSeconds = 10
        BackupWorkerStallSeconds = 90
        BackupWorkerStartGraceAttempts = 3
    }
}

$paths = @(
    $config.ProjectRoot,
    $config.ConfigRoot,
    $config.LogRoot,
    $config.ResultRoot,
    $config.RollbackBackupRoot,
    $config.RunRoot,
    $config.ScriptRoot,
    $config.SecretRoot,
    $config.WaveArtifactRoot
)

$paths | ForEach-Object {
    New-Item -Path $_ -ItemType Directory -Force | Out-Null
}

$configPath = Join-Path $config.ConfigRoot "MigrationAutomationConfig.json"
$config | ConvertTo-Json -Depth 10 | Set-Content -Path $configPath -Encoding UTF8

Write-Host ""
Write-Host "Created: $configPath" -ForegroundColor Green
