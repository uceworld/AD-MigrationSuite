param(
    [string]$ProjectRoot = "C:\AD-MigrationSuite",

    [string]$SourceDomainFqdn = "admdp.local",
    [string]$TargetDomainFqdn = "peopleinc.local",

    [string]$SourceDomainDn = "DC=admdp,DC=local",
    [string]$TargetDomainDn = "DC=peopleinc,DC=local",

    [string]$SourceDomainNetbios = "ADMDP",
    [string]$TargetDomainNetbios = "PEOPLEINC",

    [string]$SourceDirectoryExecutionHostIp = "10.30.2.10",
    [string]$SourceDirectoryExecutionHostName = "LAB-LEGACY-A-DC.admdp.local",
    [string]$SourceDomainControllerFqdn = "LAB-LEGACY-A-DC.admdp.local",

    [string]$TargetDirectoryExecutionHostIp = "10.30.2.20",
    [string]$TargetDirectoryExecutionHostName = "LAB-TARGET-DC1.peopleinc.local",
    [string]$TargetDomainControllerFqdn = "LAB-TARGET-DC1.peopleinc.local",

    [string]$SourcePesHostFqdn = "LAB-LEGACY-A-DC.admdp.local",
    [string]$SourcePesHostIp = "10.30.2.10",

    [string]$AdmtServerName = "LAB-ADMT-01",
    [string]$AdmtServerFqdn = "LAB-ADMT-01.peopleinc.local",
    [string]$AdmtServerIp = "10.30.2.30",

    [string]$TargetGroupsLandingOuDn = "OU=Source-Bulk-Groups,OU=Groups,OU=Migrated,DC=peopleinc,DC=local",
    [string]$TargetUsersLandingOuDn = "OU=Source-Bulk-Users,OU=Users,OU=Migrated,DC=peopleinc,DC=local",

    [string]$TargetGroupsLandingOuCanonical = "Migrated/Groups/Source-Bulk-Groups",
    [string]$TargetUsersLandingOuCanonical = "Migrated/Users/Source-Bulk-Users",

    [string]$TargetGroupsIsolatedOuDn = "OU=Source-Isolated-Groups,OU=Groups,OU=Migrated,DC=peopleinc,DC=local",
    [string]$TargetUsersIsolatedOuDn = "OU=Source-Isolated-Users,OU=Users,OU=Migrated,DC=peopleinc,DC=local",

    [string]$TargetGroupsIsolatedOuCanonical = "Migrated/Groups/Source-Isolated-Groups",
    [string]$TargetUsersIsolatedOuCanonical = "Migrated/Users/Source-Isolated-Users"
)

$ErrorActionPreference = "Stop"

$config = [ordered]@{
    ProjectRoot = $ProjectRoot
    SharedRoot = Join-Path $ProjectRoot "Shared"
    ConfigRoot = Join-Path $ProjectRoot "Config"
    SecretRoot = Join-Path $ProjectRoot "Secrets"
    RunRoot = Join-Path $ProjectRoot "Runs"
    LogRoot = Join-Path $ProjectRoot "Logs"
    ResultRoot = Join-Path $ProjectRoot "Results"
    OrchestratorRoot = Join-Path $ProjectRoot "Orchestrators"

    SourceDomainFqdn = $SourceDomainFqdn
    TargetDomainFqdn = $TargetDomainFqdn
    SourceDomainDn = $SourceDomainDn
    TargetDomainDn = $TargetDomainDn
    SourceDomainNetbios = $SourceDomainNetbios
    TargetDomainNetbios = $TargetDomainNetbios

    SourceDirectoryExecutionHostIp = $SourceDirectoryExecutionHostIp
    SourceDirectoryExecutionHostName = $SourceDirectoryExecutionHostName
    SourceDomainControllerFqdn = $SourceDomainControllerFqdn

    TargetDirectoryExecutionHostIp = $TargetDirectoryExecutionHostIp
    TargetDirectoryExecutionHostName = $TargetDirectoryExecutionHostName
    TargetDomainControllerFqdn = $TargetDomainControllerFqdn

    SourcePesHostFqdn = $SourcePesHostFqdn
    SourcePesHostIp = $SourcePesHostIp

    AdmtServerName = $AdmtServerName
    AdmtServerFqdn = $AdmtServerFqdn
    AdmtServerIp = $AdmtServerIp

    DirectoryRemotingTransport = "IP"

    CredentialFiles = [ordered]@{
        SourceDirectoryRead = Join-Path $ProjectRoot "Secrets\SourceDirectoryReadCred.xml"
        TargetDirectoryAdmin = Join-Path $ProjectRoot "Secrets\TargetDirectoryAdminCred.xml"
        AdmtAdmin = Join-Path $ProjectRoot "Secrets\AdmtAdminCred.xml"
    }

    GroupMigration = [ordered]@{
        Root = Join-Path $ProjectRoot "Group-Migration"
        ConfigRoot = Join-Path $ProjectRoot "Group-Migration\Config"
        ScriptRoot = Join-Path $ProjectRoot "Group-Migration\Scripts"
        ResultRoot = Join-Path $ProjectRoot "Group-Migration\Results"
        RunRoot = Join-Path $ProjectRoot "Group-Migration\Runs"
        WaveArtifactRoot = Join-Path $ProjectRoot "Group-Migration\Config\WaveArtifacts"
        InventoryFiles = [ordered]@{
            Generated = Join-Path $ProjectRoot "Group-Migration\Config\MasterGroups-Generated.csv"
            Overrides = Join-Path $ProjectRoot "Group-Migration\Config\MasterGroups-Overrides.csv"
            Merged = Join-Path $ProjectRoot "Group-Migration\Config\MasterGroups-Merged.csv"
        }
        Admt = [ordered]@{
            RemoteScriptRoot = "C:\ADMT-Automation-Test\GroupMigration\Scripts"
            RemoteRunRoot = "C:\ADMT-Automation-Test\GroupMigration\Runs"
            WorkerScriptName = "12a-Run-AdmtGroupMigrationOnAdmtServer.ps1"
            ScheduledTaskName = "ADMT-GroupMigration-Worker"
            RemoteBatchRoot = "C:\ADMT-Automation-Test\GroupMigration\Batches"
            GroupLandingOuDn = $TargetGroupsLandingOuDn
            GroupLandingOuCanonical = $TargetGroupsLandingOuCanonical
            GroupIsolatedLandingOuDn = $TargetGroupsIsolatedOuDn
            GroupIsolatedLandingOuCanonical = $TargetGroupsIsolatedOuCanonical
        }
    }

    UserMigration = [ordered]@{
        Root = Join-Path $ProjectRoot "User-Migration"
        ConfigRoot = Join-Path $ProjectRoot "User-Migration\Config"
        ScriptRoot = Join-Path $ProjectRoot "User-Migration\Scripts"
        ResultRoot = Join-Path $ProjectRoot "User-Migration\Results"
        RunRoot = Join-Path $ProjectRoot "User-Migration\Runs"
        WaveArtifactRoot = Join-Path $ProjectRoot "User-Migration\Config\WaveArtifacts"
        InventoryFiles = [ordered]@{
            Generated = Join-Path $ProjectRoot "User-Migration\Config\MasterUsers-Generated.csv"
            Overrides = Join-Path $ProjectRoot "User-Migration\Config\MasterUsers-Overrides.csv"
            Merged = Join-Path $ProjectRoot "User-Migration\Config\MasterUsers-Merged.csv"
        }
        Admt = [ordered]@{
            RemoteScriptRoot = "C:\ADMT-Automation-Test\UserMigration\Scripts"
            RemoteRunRoot = "C:\ADMT-Automation-Test\UserMigration\Runs"
            WorkerScriptName = "12a-Run-AdmtUserMigrationOnAdmtServer.ps1"
            ScheduledTaskName = "ADMT-UserMigration-Worker"
            RemoteBatchRoot = "C:\ADMT-Automation-Test\UserMigration\Batches"
            UserLandingOuDn = $TargetUsersLandingOuDn
            UserLandingOuCanonical = $TargetUsersLandingOuCanonical
            UserIsolatedLandingOuDn = $TargetUsersIsolatedOuDn
            UserIsolatedLandingOuCanonical = $TargetUsersIsolatedOuCanonical
        }
    }

    Defaults = [ordered]@{
        AutoDiscoverIfGeneratedMissing = $true
        UseExistingGeneratedInventoryIfPresent = $true
        DefaultInScopeForDiscoveredRows = $false

        GroupAutoExcludeDistinguishedNameRegex = "^CN=.*?,CN=Builtin,"
        GroupAutoExcludeSamAccountNameRegex = "^(Allowed RODC Password Replication Group|Denied RODC Password Replication Group)$"
        UserAutoExcludeSamAccountNameRegex = "^(Administrator|Guest|krbtgt|DefaultAccount|WDAGUtilityAccount)$"
        UserAutoExcludeDisabledAccounts = $false

        AutoAssignWavesForUnassignedRows = $true
        AutoWaveSize = 25
        AutoBatchSize = 25
        WaveStartNumber = 1
        BatchStartNumber = 1
        WaveNumberPadding = 3
        BatchNumberPadding = 3
        AutoAssignmentSortBy = @("SourceOU","SamAccountName","Name")
        PreserveExistingWaveAssignments = $true
        PreserveExistingBatchAssignments = $true
        AllowAutoBatchWithinExplicitWave = $true

        GroupIsolationEnabled = $true
        UserIsolationEnabled = $true
        AutoCreateIsolatedOuIfMissing = $true

        FinalGroupOuRelocationEnabled = $false
        FinalUserOuRelocationEnabled = $false

        TaskTimeoutMinutes = 90
        AdmtHeartbeatSeconds = 30
        RecentEventLookbackMinutes = 180
    }
}

$paths = @(
    $config.ProjectRoot,
    $config.SharedRoot,
    $config.ConfigRoot,
    $config.SecretRoot,
    $config.RunRoot,
    $config.LogRoot,
    $config.ResultRoot,
    $config.OrchestratorRoot,
    $config.GroupMigration.Root,
    $config.GroupMigration.ConfigRoot,
    $config.GroupMigration.ScriptRoot,
    $config.GroupMigration.ResultRoot,
    $config.GroupMigration.RunRoot,
    $config.GroupMigration.WaveArtifactRoot,
    $config.UserMigration.Root,
    $config.UserMigration.ConfigRoot,
    $config.UserMigration.ScriptRoot,
    $config.UserMigration.ResultRoot,
    $config.UserMigration.RunRoot,
    $config.UserMigration.WaveArtifactRoot
)

$paths | ForEach-Object { New-Item -Path $_ -ItemType Directory -Force | Out-Null }

$configPath = Join-Path $config.ConfigRoot "IdentityMigrationSuiteConfig.json"
$config | ConvertTo-Json -Depth 12 | Set-Content -Path $configPath -Encoding UTF8

if (-not (Test-Path $config.GroupMigration.InventoryFiles.Overrides)) {
@'
SamAccountName,InScope,Wave,Batch,TargetOUOverride,Notes
'@ | Set-Content -Path $config.GroupMigration.InventoryFiles.Overrides -Encoding UTF8
}

if (-not (Test-Path $config.UserMigration.InventoryFiles.Overrides)) {
@'
SamAccountName,InScope,Wave,Batch,TargetOUOverride,Notes
'@ | Set-Content -Path $config.UserMigration.InventoryFiles.Overrides -Encoding UTF8
}

Write-Host "Created: $configPath" -ForegroundColor Green