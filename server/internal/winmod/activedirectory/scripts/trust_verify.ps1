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
function Test-Param($fn_name) {
    return ($null -ne $p.PSObject.Properties[$fn_name])
}
function Get-Prop($fn_o, $fn_name) {
    if ($null -ne $fn_o -and $null -ne $fn_o.PSObject.Properties[$fn_name]) { return $fn_o.$fn_name }
    return $null
}
function Get-List($fn_o, $fn_name) {
    $fn_v = Get-Prop $fn_o $fn_name
    if ($null -eq $fn_v) { return @() }
    return @($fn_v)
}
function Get-Text($fn_o, $fn_name) {
    $fn_v = Get-Prop $fn_o $fn_name
    if ($null -eq $fn_v) { return '' }
    return [string]$fn_v
}
function Get-UtcText($fn_v) {
    if ($null -eq $fn_v) { return $null }
    return ([datetime]$fn_v).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
function Get-First($fn_o, $fn_name) {
    $fn_v = Get-Prop $fn_o $fn_name
    if ($null -eq $fn_v) { return '' }
    $fn_a = @($fn_v)
    if ($fn_a.Count -eq 0) { return '' }
    return [string]$fn_a[0]
}
function Join-Text([string]$fn_Left, [string]$fn_Right) { return $fn_Left + $fn_Right }
function Test-UnderDn([string]$fn_Dn, [string]$fn_Root) {
    return ($fn_Dn.Equals($fn_Root, 'OrdinalIgnoreCase') -or $fn_Dn.EndsWith(',' + $fn_Root, 'OrdinalIgnoreCase'))
}
function Test-ServiceConfirm([string]$fn_GivenText, [string]$fn_AccountName) {
    return ($fn_GivenText -ceq ('service-account:' + $fn_AccountName))
}
function Import-DirectoryModule {
    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        Stop-With 'module_missing' 'The ActiveDirectory PowerShell module is not installed on this computer. Install the RSAT-AD-PowerShell feature.'
    }
    Import-Module ActiveDirectory
}
# The controller this script runs on: every cmdlet addresses it by name, so a change never lands on another one.
function Get-Context([bool]$fn_Write) {
    $fn_dc = Get-ADDomainController -Identity ([System.Net.Dns]::GetHostName())
    $fn_domain = Get-ADDomain -Server ([string]$fn_dc.HostName)
    $fn_forest = Get-ADForest -Server ([string]$fn_dc.HostName)
    $fn_readOnly = ($fn_dc.IsReadOnly -eq $true)
    if ($fn_Write -and $fn_readOnly) { Stop-With 'read_only_dc' 'This is a read-only domain controller; nothing is changed through it.' }
    $fn_rootSid = [string]$fn_domain.DomainSID.Value
    if ($fn_forest.RootDomain -ne $fn_domain.DNSRoot) {
        $fn_rootSid = [string](Get-ADDomain -Identity ([string]$fn_forest.RootDomain) -Server ([string]$fn_dc.HostName)).DomainSID.Value
    }
    $fn_ctxCommon = @{ Server = [string]$fn_dc.HostName }
    $fn_ctxCred = $null
    $fn_hasUser = Test-Param 'credUser'
    $fn_hasPass = Test-Param 'credPassword'
    if ($fn_hasUser -ne $fn_hasPass) { Stop-With 'conflict' 'A credential needs both a user name and a password.' }
    if ($fn_hasUser) {
        $fn_ctxCred = New-Object System.Management.Automation.PSCredential([string]$p.credUser, (ConvertTo-Secure ([string]$p.credPassword)))
        $fn_ctxCommon['Credential'] = $fn_ctxCred
    }
    return @{
        Server = [string]$fn_dc.HostName; Common = $fn_ctxCommon; ReadOnly = $fn_readOnly; Gc = [string]$fn_dc.HostName
        DomainSid = $fn_domain.DomainSID.Value; DomainDn = [string]$fn_domain.DistinguishedName; DomainName = [string]$fn_domain.DNSRoot
        ForestSid = $fn_rootSid; ControllersDn = [string]$fn_domain.DomainControllersContainer
        Forest = $fn_forest; Domain = $fn_domain; Dc = $fn_dc
    }
}
# A SecureString from text without ConvertTo-SecureString -AsPlainText: the text is only ever a variable.
function ConvertTo-Secure([string]$fn_Text) {
    $fn_s = New-Object System.Security.SecureString
    foreach ($fn_ch in $fn_Text.ToCharArray()) { $fn_s.AppendChar($fn_ch) }
    $fn_s.MakeReadOnly()
    return $fn_s
}
# The holder of each of the five operations master roles, by the role's key, as this controller's directory names it.
function Get-RoleHolders($fn_Domain, $fn_Forest) {
    return [ordered]@{
        schema = [string]$fn_Forest.SchemaMaster; naming = [string]$fn_Forest.DomainNamingMaster
        pdc = [string]$fn_Domain.PDCEmulator; rid = [string]$fn_Domain.RIDMaster; infrastructure = [string]$fn_Domain.InfrastructureMaster
    }
}
function Stop-ForError($fn_err) {
    $fn_t = $fn_err.Exception.GetType().Name
    switch -Regex ($fn_t) {
        'ADIdentityNotFoundException' { Stop-With 'not_found' 'The directory has no such object.' }
        'ADIdentityAlreadyExistsException' { Stop-With 'conflict' 'An object with that name already exists.' }
        'ADPasswordComplexityException|ADInvalidPasswordException|PasswordException' { Stop-With 'password_policy' 'The domain refused the password (length, complexity or history).' }
        'UnauthorizedAccessException|ADException' {
            if ($fn_err.Exception.Message -match 'denied|authoriz|access') { Stop-With 'access_denied' 'The directory refused the change: this computer is not allowed to make it.' }
            Stop-With 'command_failed' ('The directory returned an error: ' + $fn_err.Exception.Message)
        }
        'ADServerDownException|ADWS|ADServerDown' { Stop-With 'adws_unavailable' 'Active Directory Web Services is not running on this controller.' }
        'ADDefaultDomainPasswordPolicy' { Stop-With 'command_failed' ('The directory returned an error: ' + $fn_err.Exception.Message) }
    }
    if ($fn_err.Exception.Message -match 'object not found|Cannot find an object with identity|directory object .* not found') { Stop-With 'not_found' 'The directory has no such object.' }
    if ($fn_err.Exception.Message -match 'Web Services|ADWS|9389') { Stop-With 'adws_unavailable' 'Active Directory Web Services is not running on this controller.' }
    Stop-With 'command_failed' ('The action failed: ' + $fn_t + ': ' + $fn_err.Exception.Message)
}

function New-Check([string]$Name, [string]$State, [string]$Detail) {
    return [ordered]@{ name = $Name; state = $State; detail = $Detail }
}
# nltest's words are translated with Windows; its status numbers are not. Every status is printed as
# "= <number> 0x<hex> <NAME>", and the first one that is not 0 is what went wrong.
function Get-Fault([string]$Text) {
    foreach ($m in [regex]::Matches($Text, '=\s*(\d+)\s+0x[0-9a-fA-F]+\s*(\S*)')) {
        if ($m.Groups[1].Value -ne '0') { return ('Windows returned status ' + $m.Groups[1].Value + ' ' + $m.Groups[2].Value).Trim() + '.' }
    }
    return ''
}
# A failing nltest says why on its error stream, so both are read. Windows PowerShell stops on that stream unless
# told to continue.
function Get-NltestText([string[]]$Words) {
    $ErrorActionPreference = 'Continue'
    return (@(& nltest.exe @Words 2>&1 | ForEach-Object { [string]$_ }) -join "`n")
}
try {
    Import-DirectoryModule
    $c = Get-Context $false
    $common = $c.Common
    # Only a trust the directory has is checked, under the directory's own spelling of its name.
    $name = ''
    $direction = ''
    $trustType = ''
    foreach ($t in @(Get-ADTrust -Filter '*' @common)) {
        if ([string]$t.Name -eq [string]$p.partner) { $name = [string]$t.Name; $direction = [string]$t.Direction; $trustType = [string]$t.TrustType }
    }
    if ($name.Length -eq 0) { Stop-With 'not_found' 'This domain has no trust with that name.' }
    $checks = @()
    $controller = ''
    if ($direction -eq 'Disabled') {
        $checks += New-Check 'find_controller' 'not_applicable' 'The trust is turned off.'
        $checks += New-Check 'secure_channel' 'not_applicable' 'The trust is turned off.'
    } elseif ($trustType -eq 'MIT') {
        $checks += New-Check 'find_controller' 'not_applicable' 'This is a Kerberos realm, not a Windows domain: Windows cannot check it.'
        $checks += New-Check 'secure_channel' 'not_applicable' 'This is a Kerberos realm, not a Windows domain: Windows cannot check it.'
    } else {
        try {
            $text = Get-NltestText @(('/dsgetdc:' + $name), '/force')
            $found = [regex]::Match($text, '\\\\([A-Za-z0-9_.-]+)')
            if ($LASTEXITCODE -eq 0 -and $found.Success) {
                $controller = $found.Groups[1].Value
                $checks += New-Check 'find_controller' 'ok' 'DNS and the network lead to a domain controller of the partner.'
            } else {
                $checks += New-Check 'find_controller' 'critical' (('No domain controller of the partner was found. Check DNS and the network. ' + (Get-Fault $text)).Trim())
            }
        } catch {
            $checks += New-Check 'find_controller' 'could_not_run' 'The search for a partner controller could not run.'
        }
        if ($direction -eq 'Inbound') {
            $checks += New-Check 'secure_channel' 'not_applicable' 'Only the partner trusts in this direction, so the channel can only be checked from a controller of the partner.'
        } else {
            try {
                $text = Get-NltestText @(('/sc_verify:' + $name))
                $fault = Get-Fault $text
                if ($fault.Length -gt 0) {
                    $checks += New-Check 'secure_channel' 'critical' ('This controller cannot authenticate to the partner. ' + $fault)
                } elseif ($LASTEXITCODE -eq 0 -and [regex]::IsMatch($text, '=\s*0\s+0x0')) {
                    $checks += New-Check 'secure_channel' 'ok' 'This controller authenticated to the partner with the trust''s password.'
                    $dc = [regex]::Match($text, '\\\\([A-Za-z0-9_.-]+)')
                    if ($dc.Success) { $controller = $dc.Groups[1].Value }
                } else {
                    $checks += New-Check 'secure_channel' 'could_not_run' 'Windows gave no status for the channel.'
                }
            } catch {
                $checks += New-Check 'secure_channel' 'could_not_run' 'The channel check could not run.'
            }
        }
    }
    Write-Result $true ([ordered]@{ partner = $name; partnerController = $controller; checks = @($checks) }) $null $null
} catch {
    Stop-ForError $_
}
