param(
    [Parameter(Mandatory)]
    [string[]]$ComputerNames,

    [switch]$PassThru
)

$ErrorActionPreference = "Stop"

function Get-WinRmTrustedHostEntries {
    $current = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value

    if ([string]::IsNullOrWhiteSpace($current)) {
        return @()
    }

    $ipv4Matches = [regex]::Matches($current, '\b(?:\d{1,3}\.){3}\d{1,3}\b') | ForEach-Object { $_.Value }

    $tokenMatches = @(
        $current -split '[,\s]+' |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )

    @($ipv4Matches + $tokenMatches | Select-Object -Unique)
}
function Set-WinRmTrustedHostEntries {
    param(
        [Parameter(Mandatory)]
        [string[]]$Entries
    )

    $merged = ($Entries | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique) -join ','
    Set-Item WSMan:\localhost\Client\TrustedHosts -Value $merged -Force -ErrorAction Stop
    return $merged
}

$existingEntries = Get-WinRmTrustedHostEntries
$requestedEntries = @(
    $ComputerNames |
    ForEach-Object { $_.Trim() } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)

$combinedEntries = @((@($existingEntries) + @($requestedEntries)) | Select-Object -Unique)
$updatedValue = Set-WinRmTrustedHostEntries -Entries $combinedEntries

$result = [pscustomobject]@{
    RequestedEntries = ($requestedEntries -join ', ')
    PreviousEntries  = ($existingEntries -join ', ')
    UpdatedEntries   = $updatedValue
    AddedEntries     = (@($requestedEntries | Where-Object { $_ -notin $existingEntries }) -join ', ')
}

Write-Host ""
Write-Host "TrustedHosts updated." -ForegroundColor Green
$result | Format-List

if ($PassThru) {
    $result
}
