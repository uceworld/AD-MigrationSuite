param(
    [Parameter(Mandatory)]
    [string[]]$ComputerNames,

    [switch]$PassThru
)

$ErrorActionPreference = "Stop"

function Get-TrustedHostsEntries {
    $current = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value

    if ([string]::IsNullOrWhiteSpace($current)) {
        return @()
    }

    return @(
        $current -split ',' |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
}

function Set-TrustedHostsEntries {
    param(
        [Parameter(Mandatory)]
        [string[]]$Entries
    )

    $merged = ($Entries | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique) -join ','
    Set-Item WSMan:\localhost\Client\TrustedHosts -Value $merged -Force -ErrorAction Stop
    return $merged
}

$existing = Get-TrustedHostsEntries
$requested = @(
    $ComputerNames |
    ForEach-Object { $_.Trim() } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)

$combined = @($existing + $requested | Select-Object -Unique)
$updatedValue = Set-TrustedHostsEntries -Entries $combined

$result = [pscustomobject]@{
    RequestedEntries = ($requested -join ', ')
    PreviousEntries  = ($existing -join ', ')
    UpdatedEntries   = $updatedValue
    AddedEntries     = (@($requested | Where-Object { $_ -notin $existing }) -join ', ')
}

Write-Host ""
Write-Host "TrustedHosts updated." -ForegroundColor Green
$result | Format-List

if ($PassThru) {
    $result
}