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
    if ($null -eq $p.PSObject.Properties['credUser'] -or $null -eq $p.PSObject.Properties['credPassword']) {
        Stop-With 'no_credential' 'No Active Directory account was given for the repair.'
    }
    $secure = New-Object System.Security.SecureString
    foreach ($ch in ([string]$p.credPassword).ToCharArray()) { $secure.AppendChar($ch) }
    $secure.MakeReadOnly()
    $credential = New-Object System.Management.Automation.PSCredential([string]$p.credUser, $secure)
    $before = [bool](Test-ComputerSecureChannel)
    $repaired = [bool](Test-ComputerSecureChannel -Repair -Credential $credential)
    if (-not $repaired) { Stop-With 'command_failed' 'Windows could not repair the trust. Check the account and that a domain controller can be reached, or join the computer to the domain again.' }
    Write-Result $true ([ordered]@{ domain = $domain; wasOk = $before; ok = $repaired }) $null $null
} catch {
    Stop-With 'command_failed' ('The trust could not be repaired: ' + $_.Exception.Message)
}
