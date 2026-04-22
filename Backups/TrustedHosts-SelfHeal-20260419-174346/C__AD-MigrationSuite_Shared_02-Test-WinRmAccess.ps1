param(
    [Parameter(Mandatory)]
    [string]$ComputerName,

    [Parameter(Mandatory)]
    [pscredential]$Credential,

    [switch]$AutoAddToTrustedHosts,

    [switch]$PassThru
)

$ErrorActionPreference = "Stop"

function Test-WinRmDirect {
    param(
        [Parameter(Mandatory)]
        [string]$Target
    )

    try {
        Test-WSMan -ComputerName $Target -ErrorAction Stop | Out-Null
        return [pscustomobject]@{
            Success        = $true
            ErrorText      = ""
            IsTrustFailure = $false
        }
    }
    catch {
        $message = $_.Exception.Message
        $isTrustFailure = (
            $message -match 'TrustedHosts' -or
            $message -match 'ServerNotTrusted' -or
            $message -match 'client cannot process the request'
        )

        return [pscustomobject]@{
            Success        = $false
            ErrorText      = $message
            IsTrustFailure = $isTrustFailure
        }
    }
}

$firstTest = Test-WinRmDirect -Target $ComputerName
$trustedHostsUpdated = $false
$finalTest = $firstTest

if (-not $firstTest.Success -and $firstTest.IsTrustFailure -and $AutoAddToTrustedHosts) {
    & "C:\AD-MigrationSuite\Shared\01-Ensure-WinRmTrustedHosts.ps1" -ComputerNames @($ComputerName) | Out-Null
    $trustedHostsUpdated = $true
    $finalTest = Test-WinRmDirect -Target $ComputerName
}

$result = [pscustomobject]@{
    ComputerName         = $ComputerName
    TrustedHostsUpdated  = $trustedHostsUpdated
    Success              = [bool]$finalTest.Success
    ErrorText            = [string]$finalTest.ErrorText
    IsTrustFailure       = [bool]$finalTest.IsTrustFailure
}

if ($PassThru) {
    $result
}
else {
    $result | Format-Table -AutoSize
}