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

# The protected targets (ADR-0075 section 4): the privileged groups and everything nested in them, counted through the
# Global Catalog by SID, never by name. A member that cannot be resolved, or a set that is too large, refuses the request.
function Find-Group([string]$fn_Sid, [bool]$fn_ForestWide, [bool]$fn_Required, [hashtable]$fn_c) {
    $fn_common = @{ Server = $fn_c.Server }
    if ($fn_c.Common.ContainsKey('Credential')) { $fn_common['Credential'] = $fn_c.Common['Credential'] }
    if ($fn_ForestWide -and $fn_c.ForestSid -ne $fn_c.DomainSid) { $fn_common['Server'] = Join-Text $fn_c.Server ':3268' }
    try {
        return Get-ADGroup -Identity $fn_Sid -Properties member, whenChanged @fn_common
    } catch {
        if ($_.Exception.GetType().Name -eq 'ADIdentityNotFoundException' -and -not $fn_Required) { return $null }
        throw
    }
}
function Get-ProtectedSet([hashtable]$fn_c) {
    $fn_set = @{}
    $fn_dom = [string]$fn_c.DomainSid
    $fn_for = [string]$fn_c.ForestSid
    $fn_set[(Join-Text $fn_dom '-500')] = 'the built-in Administrator'
    $fn_set[(Join-Text $fn_dom '-502')] = 'the krbtgt account'
    $fn_roots = @(
        @((Join-Text $fn_dom '-512'), $false, $true), @((Join-Text $fn_for '-519'), $true, $true), @((Join-Text $fn_for '-518'), $true, $true),
        @('S-1-5-32-544', $false, $true), @('S-1-5-32-548', $false, $false), @('S-1-5-32-549', $false, $false),
        @('S-1-5-32-550', $false, $false), @('S-1-5-32-551', $false, $false), @('S-1-5-32-552', $false, $false),
        @((Join-Text $fn_dom '-516'), $false, $false), @((Join-Text $fn_dom '-520'), $false, $false), @((Join-Text $fn_dom '-521'), $false, $false),
        @((Join-Text $fn_dom '-526'), $false, $false), @((Join-Text $fn_for '-527'), $true, $false)
    )
    $fn_queue = New-Object System.Collections.Queue
    foreach ($fn_root in $fn_roots) {
        $fn_g = Find-Group ([string]$fn_root[0]) ([bool]$fn_root[1]) ([bool]$fn_root[2]) $fn_c
        if ($null -eq $fn_g) { continue }
        $fn_set[[string]$fn_g.SID.Value] = 'it is, or is inside, a privileged group'
        $fn_queue.Enqueue($fn_g)
    }
    $fn_dns = $null
    try { $fn_dns = Get-ADGroup -Identity 'DnsAdmins' -Properties member -Server $fn_c.Server } catch { $fn_dns = $null }
    if ($null -ne $fn_dns) { $fn_set[[string]$fn_dns.SID.Value] = 'it is, or is inside, a privileged group'; $fn_queue.Enqueue($fn_dns) }
    while ($fn_queue.Count -gt 0) {
        $fn_g = $fn_queue.Dequeue()
        foreach ($fn_dn in (Get-List $fn_g 'member')) {
            if ($fn_set.Count -gt 5000) { throw 'The set of privileged accounts is too large to check.' }
            $fn_srv = $fn_c.Server
            if (-not (Test-UnderDn ([string]$fn_dn) ([string]$fn_c.DomainDn))) { $fn_srv = Join-Text $fn_c.Server ':3268' }
            $fn_m = Get-ADObject -Identity $fn_dn -Properties objectSid, objectClass -Server $fn_srv
            $fn_sid = [string]$fn_m.objectSid.Value
            $fn_kind = [string]$fn_m.objectClass
            if ($fn_set.ContainsKey($fn_sid) -and $fn_kind -ne 'foreignSecurityPrincipal') { continue }
            $fn_set[$fn_sid] = 'it is, or is inside, a privileged group'
            if ($fn_kind -eq 'group') {
                $fn_queue.Enqueue((Get-ADGroup -Identity $fn_dn -Properties member -Server $fn_srv))
            } elseif ($fn_kind -eq 'foreignSecurityPrincipal') {
                $fn_fg = Find-Group $fn_sid $true $false $fn_c
                if ($null -ne $fn_fg) { $fn_queue.Enqueue($fn_fg) }
            }
        }
    }
    return $fn_set
}
# 'protected', 'service' or 'none', with why.
function Get-Protection($fn_o, [hashtable]$fn_Set, [string]$fn_DomainSid) {
    $fn_sid = [string]$fn_o.SID.Value
    $fn_cls = Get-Text $fn_o 'objectClass'
    if ($fn_Set.ContainsKey($fn_sid)) { return @{ level = 'protected'; reason = [string]$fn_Set[$fn_sid] } }
    if ($fn_cls -eq 'computer') { return @{ level = 'protected'; reason = 'it is a computer account' } }
    if ($fn_cls -eq 'msDS-GroupManagedServiceAccount' -or $fn_cls -eq 'msDS-ManagedServiceAccount') { return @{ level = 'protected'; reason = 'it is a managed service account' } }
    $fn_admin = Get-Prop $fn_o 'adminCount'
    if ($null -ne $fn_admin -and [int]$fn_admin -eq 1) { return @{ level = 'protected'; reason = 'adminCount is set (this can be left over from a past membership)' } }
    $fn_pg = Get-Prop $fn_o 'primaryGroupID'
    if ($null -ne $fn_pg -and $fn_Set.ContainsKey((Join-Text (Join-Text $fn_DomainSid '-') ([string]$fn_pg)))) { return @{ level = 'protected'; reason = 'its primary group is a privileged group' } }
    $fn_spn = Get-Prop $fn_o 'servicePrincipalName'
    if ($null -ne $fn_spn -and @($fn_spn).Count -gt 0) { return @{ level = 'service'; reason = 'it has a service principal name' } }
    $fn_uac = Get-Prop $fn_o 'userAccountControl'
    if ($null -ne $fn_uac -and (([int]$fn_uac -band 0x10000) -ne 0)) {
        $fn_last = Get-Prop $fn_o 'lastLogonTimestamp'
        if ($null -eq $fn_last -or [int64]$fn_last -le 0 -or [datetime]::FromFileTimeUtc([int64]$fn_last) -lt (Get-Date).ToUniversalTime().AddDays(-180)) {
            return @{ level = 'service'; reason = 'its password never expires and nobody has signed in with it for 180 days (a guess)' }
        }
    }
    return @{ level = 'none'; reason = '' }
}
function Assert-Writable($fn_o, [hashtable]$fn_Set, [hashtable]$fn_c, [string]$fn_Confirm) {
    $fn_verdict = Get-Protection $fn_o $fn_Set ([string]$fn_c.DomainSid)
    if ($fn_verdict.level -eq 'protected') { Stop-With 'protected_target' ('This target is protected: ' + $fn_verdict.reason + '.') }
    if ($fn_verdict.level -eq 'service' -and -not (Test-ServiceConfirm $fn_Confirm (Get-Text $fn_o 'SamAccountName'))) {
        Stop-With 'service_account_confirmation_required' ('This looks like a service account (' + $fn_verdict.reason + '); changing it can stop the services that run as it.')
    }
}
function Get-TargetUser([string]$fn_Id, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    return Get-ADUser -Identity $fn_Id -Properties SamAccountName, UserPrincipalName, DisplayName, Enabled, LockedOut, PasswordLastSet, PasswordNeverExpires, CannotChangePassword, adminCount, primaryGroupID, servicePrincipalName, userAccountControl, lastLogonTimestamp, objectClass, ProtectedFromAccidentalDeletion @fn_common
}
function Get-TargetGroup([string]$fn_Id, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    return Get-ADGroup -Identity $fn_Id -Properties SamAccountName, adminCount, objectClass, ProtectedFromAccidentalDeletion @fn_common
}
function Assert-Ou([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    if (-not (Test-UnderDn $fn_Dn ([string]$fn_c.DomainDn))) { Stop-With 'not_found' 'That container is not in this domain.' }
    if (Test-UnderDn $fn_Dn ([string]$fn_c.ControllersDn)) { Stop-With 'protected_target' 'Nothing is created in, moved into or moved out of the Domain Controllers container.' }
    $fn_o = Get-ADObject -Identity $fn_Dn -Properties objectClass @fn_common
    if (@('organizationalUnit', 'container', 'domainDNS') -notcontains [string]$fn_o.objectClass) { Stop-With 'not_found' 'That is not an organizational unit or a container.' }
}

# Group managed service accounts (ADR-0135). The password (msDS-ManagedPassword) is never asked for, here or anywhere.
# A domain controller hands out a root key only 10 hours after the key takes effect, so that every controller has it.
$fn_KdsWaitHours = 10
function Get-KdsState {
    try {
        # With no key the cmdlet returns one $null, which @() would count as one.
        $fn_keys = @(Get-KdsRootKey | Where-Object { $null -ne $_ })
    } catch {
        return [ordered]@{ state = 'unknown'; effectiveAt = $null; usableAt = $null }
    }
    if ($fn_keys.Count -eq 0) { return [ordered]@{ state = 'none'; effectiveAt = $null; usableAt = $null } }
    $fn_first = @($fn_keys | Sort-Object EffectiveTime)[0]
    $fn_effective = ([datetime]$fn_first.EffectiveTime).ToUniversalTime()
    $fn_usable = $fn_effective.AddHours($fn_KdsWaitHours)
    $fn_state = 'ready'
    if ($fn_usable -gt (Get-Date).ToUniversalTime()) { $fn_state = 'waiting' }
    return [ordered]@{ state = $fn_state; effectiveAt = Get-UtcText $fn_effective; usableAt = Get-UtcText $fn_usable }
}
# Why this account is never changed here; empty when it may be. A service account inside a privileged group holds the
# domain, so letting another computer read its password would hand that over.
function Get-GmsaRefusal($fn_o, [hashtable]$fn_Set, [string]$fn_DomainSid) {
    $fn_sid = [string]$fn_o.SID.Value
    if ($fn_Set.ContainsKey($fn_sid)) { return [string]$fn_Set[$fn_sid] }
    $fn_admin = Get-Prop $fn_o 'adminCount'
    if ($null -ne $fn_admin -and [int]$fn_admin -eq 1) { return 'adminCount is set (this can be left over from a past membership)' }
    $fn_pg = Get-Prop $fn_o 'primaryGroupID'
    if ($null -ne $fn_pg -and $fn_Set.ContainsKey((Join-Text (Join-Text $fn_DomainSid '-') ([string]$fn_pg)))) { return 'its primary group is a privileged group' }
    return ''
}
function Get-Gmsa([string]$fn_Id, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    $fn_o = Get-ADServiceAccount -Identity $fn_Id -Properties SamAccountName, DNSHostName, ServicePrincipalNames, PrincipalsAllowedToRetrieveManagedPassword, adminCount, primaryGroupID, objectClass, ProtectedFromAccidentalDeletion @fn_common
    if ([string]$fn_o.objectClass -ne 'msDS-GroupManagedServiceAccount') { Stop-With 'not_found' 'That is not a group managed service account.' }
    return $fn_o
}
function Get-ChangeableGmsa([string]$fn_Id, [hashtable]$fn_c) {
    $fn_set = Get-ProtectedSet $fn_c
    $fn_o = Get-Gmsa $fn_Id $fn_c
    $fn_why = Get-GmsaRefusal $fn_o $fn_set ([string]$fn_c.DomainSid)
    if ($fn_why -ne '') { Stop-With 'protected_target' ('This service account is not changed here: ' + $fn_why + '.') }
    return $fn_o
}
# The distinguished names of the computers and groups that may read the password. One of another domain is found
# through the Global Catalog.
function Resolve-Allowed([string]$fn_Sids, [hashtable]$fn_c) {
    $fn_names = @()
    foreach ($fn_sid in ($fn_Sids -split ',')) {
        if ($fn_sid -match '-51[345]$') { Stop-With 'protected_target' 'Every user or computer of the domain would be able to read the password. Choose the computers, or a group made for this.' }
        $fn_common = @{ Server = [string]$fn_c.Server }
        if ($fn_c.Common.ContainsKey('Credential')) { $fn_common['Credential'] = $fn_c.Common['Credential'] }
        if (-not $fn_sid.StartsWith((Join-Text ([string]$fn_c.DomainSid) '-'))) { $fn_common['Server'] = Join-Text ([string]$fn_c.Server) ':3268' }
        $fn_found = $null
        try { $fn_found = Get-ADComputer -Identity $fn_sid @fn_common } catch {
            if ($_.Exception.GetType().Name -ne 'ADIdentityNotFoundException') { throw }
            try { $fn_found = Get-ADGroup -Identity $fn_sid @fn_common } catch {
                if ($_.Exception.GetType().Name -ne 'ADIdentityNotFoundException') { throw }
                Stop-With 'not_found' 'Only computers and groups of the directory can be allowed to read the password; one chosen is neither.'
            }
        }
        $fn_names += [string]$fn_found.DistinguishedName
    }
    return $fn_names
}
function Assert-SpnFree([string[]]$fn_Spns, [string]$fn_OwnDn, [hashtable]$fn_c) {
    $fn_forest = @{ Server = Join-Text ([string]$fn_c.Server) ':3268' }
    if ($fn_c.Common.ContainsKey('Credential')) { $fn_forest['Credential'] = $fn_c.Common['Credential'] }
    foreach ($fn_spn in $fn_Spns) {
        foreach ($fn_o in @(Get-ADObject -Filter 'servicePrincipalName -eq $fn_spn' -SearchBase '' @fn_forest)) {
            if (-not ([string]$fn_o.DistinguishedName).Equals($fn_OwnDn, 'OrdinalIgnoreCase')) { Stop-With 'conflict' (Join-Text 'Another account already has this service principal name: ' (Join-Text ([string]$fn_o.Name) (Join-Text ' has ' $fn_spn))) }
        }
    }
}
# What was there before, as one line of text for the audit.
function Get-Line($fn_o, [string]$fn_Name) { return [string]::Join('; ', [string[]]@(Get-List $fn_o $fn_Name)) }

# Who may read a password, by name. One that cannot be resolved is shown by the name in its path, with no identifier.
function Get-AllowedEntry([string]$Dn, [hashtable]$Known, [hashtable]$c) {
    if ($Known.ContainsKey($Dn)) { return $Known[$Dn] }
    $common = @{ Server = [string]$c.Server }
    if ($c.Common.ContainsKey('Credential')) { $common['Credential'] = $c.Common['Credential'] }
    if (-not (Test-UnderDn $Dn ([string]$c.DomainDn))) { $common['Server'] = Join-Text ([string]$c.Server) ':3268' }
    try {
        $o = Get-ADObject -Identity $Dn -Properties objectClass, objectSid @common
        $kind = 'other'
        switch ([string]$o.objectClass) { 'computer' { $kind = 'computer' } 'group' { $kind = 'group' } 'user' { $kind = 'user' } }
        $entry = [ordered]@{ id = [string]$o.objectSid.Value; name = [string]$o.Name; kind = $kind }
    } catch {
        $entry = [ordered]@{ id = ''; name = (($Dn -split ',')[0] -replace '^CN=', ''); kind = 'other' }
    }
    $Known[$Dn] = $entry
    return $entry
}
try {
    Import-DirectoryModule
    $c = Get-Context $false
    $common = $c.Common
    $set = Get-ProtectedSet $c
    $found = @(Get-ADServiceAccount -Filter '*' -Properties DNSHostName, ServicePrincipalNames, PrincipalsAllowedToRetrieveManagedPassword, 'msDS-ManagedPasswordInterval', Enabled, whenCreated, adminCount, primaryGroupID, objectClass @common |
        Where-Object { [string]$_.objectClass -eq 'msDS-GroupManagedServiceAccount' } | Sort-Object Name)
    $known = @{}
    $rows = @()
    $more = $false
    foreach ($o in $found) {
        if ($rows.Count -ge 200) { $more = $true; break }
        $why = Get-GmsaRefusal $o $set ([string]$c.DomainSid)
        $level = 'none'
        if ($why -ne '') { $level = 'protected' }
        $allowed = @()
        foreach ($dn in (Get-List $o 'PrincipalsAllowedToRetrieveManagedPassword')) {
            if ($allowed.Count -ge 50) { break }
            $allowed += Get-AllowedEntry ([string]$dn) $known $c
        }
        $days = Get-Prop $o 'msDS-ManagedPasswordInterval'
        $rows += [ordered]@{
            id           = [string]$o.SID.Value
            name         = ([string]$o.SamAccountName -replace '\$$', '')
            dnsName      = Get-Text $o 'DNSHostName'
            enabled      = ($o.Enabled -eq $true)
            container    = ([string]$o.DistinguishedName -replace '^(?:\\.|[^,\\])+,', '')
            createdAt    = Get-UtcText (Get-Prop $o 'whenCreated')
            intervalDays = $(if ($null -ne $days) { [int]$days } else { $null })
            spns         = @(Get-List $o 'ServicePrincipalNames' | ForEach-Object { [string]$_ })
            allowed      = @($allowed)
            protection   = $level
            reason       = $why
        }
    }
    while ($rows.Count -gt 1 -and (ConvertTo-Json -InputObject $rows -Compress -Depth 5).Length -gt 58000) {
        $rows = @($rows[0..($rows.Count - 2)]); $more = $true
    }
    Write-Result $true ([ordered]@{ key = Get-KdsState; items = @($rows); more = $more }) $null $null
} catch {
    Stop-ForError $_
}
