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

# Organizational units (ADR-0128). Only organizational units are changed: never a built-in container, never the
# domain itself, never Domain Controllers or anything inside it.
function Get-Ou([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    if (-not (Test-UnderDn $fn_Dn ([string]$fn_c.DomainDn))) { Stop-With 'not_found' 'That organizational unit is not in this domain.' }
    return Get-ADObject -Identity $fn_Dn -Properties objectClass, description, ProtectedFromAccidentalDeletion, isCriticalSystemObject, gPLink, gPOptions @fn_common
}
# Why this object is never changed here; empty when it may be.
function Get-OuRefusal($fn_o, [hashtable]$fn_c) {
    if ([string]$fn_o.objectClass -ne 'organizationalUnit') { return 'it is not an organizational unit (built-in containers and the domain are left as they are)' }
    if (Test-UnderDn ([string]$fn_o.DistinguishedName) ([string]$fn_c.ControllersDn)) { return 'it is the Domain Controllers organizational unit, or inside it' }
    if ((Get-Prop $fn_o 'isCriticalSystemObject') -eq $true) { return 'Active Directory needs it' }
    return ''
}
function Get-ChangeableOu([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_o = Get-Ou $fn_Dn $fn_c
    $fn_why = Get-OuRefusal $fn_o $fn_c
    if ($fn_why -ne '') { Stop-With 'protected_target' ('This is not changed here: ' + $fn_why + '.') }
    return $fn_o
}
# An organizational unit sits under the domain or under another organizational unit.
function Assert-OuParent([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_o = Get-Ou $fn_Dn $fn_c
    if (Test-UnderDn ([string]$fn_o.DistinguishedName) ([string]$fn_c.ControllersDn)) { Stop-With 'protected_target' 'Nothing is created in or moved into the Domain Controllers organizational unit.' }
    if (@('organizationalUnit', 'domainDNS') -notcontains [string]$fn_o.objectClass) { Stop-With 'conflict' 'An organizational unit can only be in the domain or in another organizational unit, not in a container.' }
}
function Join-OuDn([string]$fn_Name, [string]$fn_Parent) { return Join-Text (Join-Text 'OU=' $fn_Name) (Join-Text ',' $fn_Parent) }
function Get-ParentDn([string]$fn_Dn) { return ($fn_Dn -replace '^(?:\\.|[^,\\])+,', '') }
# How many objects are anywhere inside, counted up to 10,000.
function Get-InsideCount([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    $fn_found = @(Get-ADObject -SearchBase $fn_Dn -SearchScope Subtree -Filter '*' -ResultPageSize 500 -ResultSetSize 10001 @fn_common)
    return [Math]::Max(0, $fn_found.Count - 1)
}
function Set-OuProtection([string]$fn_Dn, [bool]$fn_On, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    Set-ADObject -Identity $fn_Dn -ProtectedFromAccidentalDeletion $fn_On @fn_common
}
# Turns protection back on after a step that needed it off. A failure is said, never swallowed.
function Restore-OuProtection([string]$fn_Dn, [string]$fn_Done, [hashtable]$fn_c) {
    try { Set-OuProtection $fn_Dn $true $fn_c } catch {
        Stop-With 'partial' ($fn_Done + ' Protection from accidental deletion could not be turned back on: turn it on again. ' + $_.Exception.Message)
    }
}
# The directory's own words for a name that is taken are not one of the types Stop-ForError knows.
function Stop-ForOuError($fn_err) {
    if ($fn_err.Exception.Message -match 'name that is already in use') { Stop-With 'conflict' 'There is already an object with that name there.' }
    Stop-ForError $fn_err
}

try {
    Import-DirectoryModule
    $c = Get-Context $false
    $common = $c.Common
    $o = Get-Ou ([string]$p.dn) $c
    $dn = [string]$o.DistinguishedName
    $why = Get-OuRefusal $o $c
    $counts = [ordered]@{ users = 0; computers = 0; groups = 0; units = 0; other = 0 }
    $kinds = @{ user = 'users'; inetOrgPerson = 'users'; computer = 'computers'; group = 'groups'; organizationalUnit = 'units' }
    foreach ($child in @(Get-ADObject -SearchBase $dn -SearchScope OneLevel -Filter '*' -Properties objectClass -ResultPageSize 500 -ResultSetSize 10000 @common)) {
        $key = 'other'
        if ($kinds.ContainsKey([string]$child.objectClass)) { $key = $kinds[[string]$child.objectClass] }
        $counts[$key] += 1
    }
    # gPLink is "[LDAP://cn={id},...;options]" per link: option 1 is a disabled link, 2 an enforced one.
    $gpos = @()
    foreach ($link in [regex]::Matches((Get-Text $o 'gPLink'), '\[LDAP://([^;\]]+);(\d+)\]', 'IgnoreCase')) {
        $path = $link.Groups[1].Value
        $options = [int]$link.Groups[2].Value
        $id = ''
        if ($path -match '\{([0-9A-Fa-f-]{36})\}') { $id = $Matches[1].ToLowerInvariant() }
        $name = ''
        try { $name = Get-Text (Get-ADObject -Identity $path -Properties displayName @common) 'displayName' } catch { $name = '' }
        $gpos += [ordered]@{ id = $id; name = $name; enabled = (($options -band 1) -eq 0); enforced = (($options -band 2) -ne 0) }
    }
    $blockOption = Get-Prop $o 'gPOptions'
    Write-Result $true ([ordered]@{
        dn = $dn; name = [string]$o.Name; parent = (Get-ParentDn $dn); description = (Get-Text $o 'description')
        protectedFromDelete = ($o.ProtectedFromAccidentalDeletion -eq $true); writable = ($why -eq ''); reason = $why
        children = $counts; inside = (Get-InsideCount $dn $c)
        blocksInheritance = ($null -ne $blockOption -and ([int]$blockOption -band 1) -ne 0); gpos = @($gpos)
    }) $null $null
} catch {
    Stop-ForError $_
}
