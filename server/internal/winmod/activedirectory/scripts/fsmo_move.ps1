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

# The operations master roles (ADR-0134): the forest's controllers, and whether one answers.
# Every controller of every domain of the forest. A domain that does not answer is left out and said so.
function Get-ForestControllers([hashtable]$fn_c) {
    $fn_found = @()
    $fn_complete = $true
    foreach ($fn_name in @($fn_c.Forest.Domains)) {
        $fn_where = @{ Server = [string]$fn_name }
        if (([string]$fn_name).Equals([string]$fn_c.DomainName, 'OrdinalIgnoreCase')) { $fn_where['Server'] = [string]$fn_c.Server }
        if ($fn_c.Common.ContainsKey('Credential')) { $fn_where['Credential'] = $fn_c.Common['Credential'] }
        try {
            foreach ($fn_d in @(Get-ADDomainController -Filter 'Name -like "*"' @fn_where)) {
                $fn_found += @{ name = [string]$fn_d.HostName; domain = [string]$fn_d.Domain; site = [string]$fn_d.Site; gc = ($fn_d.IsGlobalCatalog -eq $true); readOnly = ($fn_d.IsReadOnly -eq $true) }
            }
        } catch {
            if (([string]$fn_name).Equals([string]$fn_c.DomainName, 'OrdinalIgnoreCase')) { throw }
            $fn_complete = $false
        }
    }
    return @{ list = @($fn_found); complete = $fn_complete }
}
# Whether a controller answers an anonymous read of its RootDSE, waiting seconds at most.
function Test-DcAnswers([string]$fn_Name) {
    if ([string]::IsNullOrEmpty($fn_Name)) { return $false }
    $fn_tcp = New-Object System.Net.Sockets.TcpClient
    try {
        if (-not $fn_tcp.ConnectAsync($fn_Name, 389).Wait(3000)) { return $false }
    } catch { return $false } finally { $fn_tcp.Close() }
    $fn_ldap = $null
    try {
        Add-Type -AssemblyName System.DirectoryServices.Protocols
        $fn_ldap = New-Object System.DirectoryServices.Protocols.LdapConnection((New-Object System.DirectoryServices.Protocols.LdapDirectoryIdentifier($fn_Name, 389)))
        $fn_ldap.AuthType = [System.DirectoryServices.Protocols.AuthType]::Anonymous
        $fn_ldap.SessionOptions.ProtocolVersion = 3
        $fn_ask = New-Object System.DirectoryServices.Protocols.SearchRequest('', '(objectClass=*)', [System.DirectoryServices.Protocols.SearchScope]::Base, [string[]]@('dnsHostName'))
        $fn_reply = $fn_ldap.SendRequest($fn_ask, [TimeSpan]::FromSeconds(5))
        return ($fn_reply.Entries.Count -eq 1)
    } catch { return $false } finally { if ($null -ne $fn_ldap) { $fn_ldap.Dispose() } }
}

# Transfers the named roles to another controller. Never with -Force: a role whose holder is gone is seized by hand.
function Format-Holders($Holders, $Keys, $Titles) {
    $parts = @()
    foreach ($key in $Keys) { $parts += ('{0}: {1}' -f $Titles[$key], $Holders[$key]) }
    return ($parts -join '; ')
}
# A controller's own computer account may not transfer a role, so a refusal says which account can.
function Test-Refused($err) {
    return ($err.Exception.GetType().Name -match 'UnauthorizedAccessException|ADException' -and $err.Exception.Message -match 'denied|authoriz|access')
}
$hint = 'Set the organization''s Active Directory account on its Credentials tab (or the site''s): moving roles needs Domain Admins, Enterprise Admins for the domain naming master and Schema Admins for the schema master.'
try {
    Import-DirectoryModule
    $c = Get-Context $true
    $common = $c.Common
    $titles = @{ schema = 'Schema master'; naming = 'Domain naming master'; pdc = 'PDC emulator'; rid = 'RID master'; infrastructure = 'Infrastructure master' }
    $cmdletNames = @{ schema = 'SchemaMaster'; naming = 'DomainNamingMaster'; pdc = 'PDCEmulator'; rid = 'RIDMaster'; infrastructure = 'InfrastructureMaster' }
    $asked = @(([string]$p.roles) -split ',')
    # The keys used from here on are the script's own words, picked by what was asked.
    $keys = @()
    foreach ($key in @('schema', 'naming', 'pdc', 'rid', 'infrastructure')) { if ($asked -contains $key) { $keys += $key } }
    if ($keys.Count -eq 0) { Stop-With 'conflict' 'No role was named.' }
    $found = $null
    foreach ($d in (Get-ForestControllers $c).list) { if (([string]$d.name).Equals([string]$p.target, 'OrdinalIgnoreCase')) { $found = $d } }
    if ($null -eq $found) { Stop-With 'not_found' 'The forest has no domain controller of that name.' }
    $newHolder = [string]$found.name
    if ($found.readOnly) { Stop-With 'read_only_target' ($newHolder + ' is a read-only domain controller; it cannot hold a role.') }
    $holders = Get-RoleHolders $c.Domain $c.Forest
    foreach ($key in $keys) {
        if (@('pdc', 'rid', 'infrastructure') -contains $key -and -not ([string]$found.domain).Equals([string]$c.DomainName, 'OrdinalIgnoreCase')) {
            Stop-With 'wrong_domain' ('The {0} of {1} can only move to a controller of that domain.' -f $titles[$key], $c.DomainName)
        }
        if (([string]$holders[$key]).Equals($newHolder, 'OrdinalIgnoreCase')) { Stop-With 'already_holder' ('{0} already holds the {1} role.' -f $newHolder, $titles[$key]) }
    }
    if (-not (Test-DcAnswers $newHolder)) { Stop-With 'target_unreachable' ($newHolder + ' does not answer, so nothing was moved.') }
    foreach ($key in $keys) {
        $old = [string]$holders[$key]
        if (-not (Test-DcAnswers $old)) { Stop-With 'holder_unreachable' ('{0}, which holds the {1} role, does not answer. A role is only transferred while its holder is online; nothing was moved.' -f $old, $titles[$key]) }
    }
    $before = Format-Holders $holders $keys $titles
    $newDc = Get-ADDomainController -Identity $newHolder -Server $newHolder
    $moved = @()
    foreach ($key in $keys) {
        try {
            Move-ADDirectoryServerOperationMasterRole -Identity $newDc -OperationMasterRole $cmdletNames[$key] -Confirm:$false @common
            $moved += $key
        } catch {
            if ($moved.Count -eq 0) {
                if (Test-Refused $_) { Stop-With 'access_denied' ('The directory refused the move: the account used may not make it. ' + $hint) }
                throw
            }
            $done = @(foreach ($k in $moved) { $titles[$k] }) -join ', '
            $why = $_.Exception.Message
            if (Test-Refused $_) { $why = 'the account used may not move it. ' + $hint }
            Stop-With 'partly_moved' ('Moved to {0}: {1}. Not moved: {2} and any role after it: {3}' -f $newHolder, $done, $titles[$key], $why)
        }
    }
    # Read back from the new holder: it has the change first.
    $where = @{ Server = $newHolder }
    if ($common.ContainsKey('Credential')) { $where['Credential'] = $common['Credential'] }
    $after = ''
    try {
        $after = Format-Holders (Get-RoleHolders (Get-ADDomain @where) (Get-ADForest @where)) $keys $titles
    } catch { $after = 'moved; the new holders could not be read back' }
    Write-Result $true ([ordered]@{ target = $newHolder; moved = @($moved); before = $before; after = $after }) $null $null
} catch {
    Stop-ForError $_
}
