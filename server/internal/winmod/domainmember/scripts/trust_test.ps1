Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($fn_ok, $fn_data, $fn_code, $fn_message) {
    $fn_r = [ordered]@{ ok = $fn_ok; version = $version; data = $fn_data; error = $null }
    if (-not $fn_ok) { $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $fn_r -Compress -Depth 8))
}
function Stop-With($fn_code, $fn_message) {
    Write-Result $false $null $fn_code $fn_message
    exit 0
}
function Get-Membership {
    $fn_cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ([int]$fn_cs.DomainRole -ge 4) { Stop-With 'domain_controller' 'This computer is a domain controller. Its trust is not tested or repaired from here.' }
    if ($fn_cs.PartOfDomain -ne $true) { Stop-With 'not_domain_member' 'This computer is not joined to a domain.' }
    return [string]$fn_cs.Domain
}

try {
    $domain = Get-Membership
    $ok = [bool](Test-ComputerSecureChannel)
    Write-Result $true ([ordered]@{ domain = $domain; ok = $ok }) $null $null
} catch {
    Stop-With 'command_failed' ('The trust could not be tested: ' + $_.Exception.Message)
}
