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

# Password and lockout policies (ADR-0130).
# A lockout that lasts until someone unlocks the account reads back as 0 (or, written through the cmdlets' largest
# time span, as tens of thousands of years).
function ConvertTo-PolicySettings($fn_o) {
    $fn_minutes = ([timespan]$fn_o.LockoutDuration).TotalMinutes
    if ($fn_minutes -gt 99999) { $fn_minutes = 0 }
    return [ordered]@{
        minLength = [int]$fn_o.MinPasswordLength; complexity = [bool]$fn_o.ComplexityEnabled; historyCount = [int]$fn_o.PasswordHistoryCount
        minAgeDays = [int]([timespan]$fn_o.MinPasswordAge).TotalDays; maxAgeDays = [int]([timespan]$fn_o.MaxPasswordAge).TotalDays
        reversibleEncryption = [bool]$fn_o.ReversibleEncryptionEnabled; lockoutThreshold = [int]$fn_o.LockoutThreshold
        lockoutDurationMinutes = [int]$fn_minutes
        lockoutObservationMinutes = [int]([timespan]$fn_o.LockoutObservationWindow).TotalMinutes
    }
}
# The settings asked for, as the cmdlets take them.
function Get-PolicyArgs {
    # The cmdlets write 0 as no time at all, and the directory refuses that beside a counting window. "Until someone
    # unlocks it" is written as the longest time span first, then as the directory's own value (Set-NeverUnlock).
    $fn_duration = [timespan]::FromMinutes([int]$p.lockoutDurationMinutes)
    if ([int]$p.lockoutDurationMinutes -eq 0) { $fn_duration = [timespan]::MaxValue }
    return @{
        MinPasswordLength = [int]$p.minLength; ComplexityEnabled = [bool]$p.complexity; PasswordHistoryCount = [int]$p.historyCount
        MinPasswordAge = [timespan]::FromDays([int]$p.minAgeDays); MaxPasswordAge = [timespan]::FromDays([int]$p.maxAgeDays)
        ReversibleEncryptionEnabled = [bool]$p.reversibleEncryption; LockoutThreshold = [int]$p.lockoutThreshold
        LockoutDuration = $fn_duration
        LockoutObservationWindow = [timespan]::FromMinutes([int]$p.lockoutObservationMinutes)
    }
}
function Set-NeverUnlock([string]$fn_Dn, [string]$fn_Attribute, [hashtable]$fn_c) {
    if ([int]$p.lockoutDurationMinutes -ne 0) { return }
    $fn_common = $fn_c.Common
    try {
        Set-ADObject -Identity $fn_Dn -Replace @{ $fn_Attribute = [int64]::MinValue } @fn_common
    } catch {
        Stop-With 'partial' 'The policy was saved, but not as "until someone unlocks it": accounts stay locked far longer instead. Save it again.'
    }
}
function ConvertTo-PolicyLine($fn_s) {
    $fn_parts = @()
    foreach ($fn_k in $fn_s.Keys) { $fn_parts += ($fn_k + '=' + [string]$fn_s[$fn_k]) }
    return ($fn_parts -join '; ')
}
# What a policy was before a change, for the audit.
function ConvertTo-PreviousLine($fn_policy, $fn_settings) {
    return 'precedence=' + [string]$fn_policy.Precedence + '; ' + (ConvertTo-PolicyLine $fn_settings)
}
# The Group Policies linked at the domain whose security template sets password or lockout values: the primary domain
# controller writes those back over the domain's own values. Only read, from this controller's SYSVOL.
function Get-PolicyGroupPolicy([hashtable]$fn_c) {
    $fn_names = @()
    $fn_common = $fn_c.Common
    try {
        $fn_root = [string](Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters' -Name 'SysVol').SysVol
        $fn_folder = Join-Path (Join-Path $fn_root ([string]$fn_c.DomainName)) 'Policies'
        if (-not (Test-Path -LiteralPath $fn_folder)) { return [ordered]@{ state = 'unknown'; names = @() } }
        $fn_link = [string](Get-ADObject -Identity ([string]$fn_c.DomainDn) -Properties gPLink @fn_common).gPLink
        $fn_pattern = '\[LDAP://cn=(\{[0-9A-Fa-f-]{36}\}),[^;\]]*;([0-9]+)\]'
        foreach ($fn_m in [regex]::Matches($fn_link, $fn_pattern, 'IgnoreCase')) {
            if (([int]$fn_m.Groups[2].Value -band 1) -ne 0) { continue }
            $fn_id = [string]$fn_m.Groups[1].Value
            $fn_file = Join-Path (Join-Path $fn_folder $fn_id) 'MACHINE\Microsoft\Windows NT\SecEdit\GptTmpl.inf'
            if (-not (Test-Path -LiteralPath $fn_file)) { continue }
            $fn_hit = @(Get-Content -LiteralPath $fn_file | Where-Object { $_ -match '^\s*(MinimumPasswordLength|PasswordComplexity|PasswordHistorySize|MaximumPasswordAge|MinimumPasswordAge|ClearTextPassword|LockoutBadCount|ResetLockoutCount|LockoutDuration)\s*=' })
            if ($fn_hit.Count -eq 0) { continue }
            $fn_gpo = Get-ADObject -Identity ('CN=' + $fn_id + ',CN=Policies,CN=System,' + [string]$fn_c.DomainDn) -Properties displayName @fn_common
            $fn_names += [string]$fn_gpo.displayName
        }
    } catch {
        return [ordered]@{ state = 'unknown'; names = @() }
    }
    $fn_state = 'none'
    if ($fn_names.Count -gt 0) { $fn_state = 'sets' }
    return [ordered]@{ state = $fn_state; names = @($fn_names) }
}
# A subject of a policy as the guard sees it. $null when the object cannot be read.
function Get-PolicySubject([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    try {
        $fn_o = Get-ADObject -Identity $fn_Dn -Properties objectSid, objectClass, sAMAccountName, adminCount, primaryGroupID, servicePrincipalName, userAccountControl, lastLogonTimestamp @fn_common
    } catch {
        return $null
    }
    $fn_shape = @{ SID = $fn_o.objectSid; Name = [string]$fn_o.Name; SamAccountName = [string]$fn_o.sAMAccountName }
    foreach ($fn_n in @('objectClass', 'adminCount', 'primaryGroupID', 'servicePrincipalName', 'userAccountControl', 'lastLogonTimestamp')) { $fn_shape[$fn_n] = Get-Prop $fn_o $fn_n }
    return New-Object PSObject -Property $fn_shape
}
# A policy that applies to a protected account or group is not changed or deleted (ADR-0075 section 4).
function Assert-PolicyWritable($fn_Policy, [hashtable]$fn_Set, [hashtable]$fn_c) {
    foreach ($fn_dn in (Get-List $fn_Policy 'AppliesTo')) {
        $fn_s = Get-PolicySubject ([string]$fn_dn) $fn_c
        if ($null -eq $fn_s) { Stop-With 'protected_target' 'Someone this policy applies to could not be checked.' }
        $fn_verdict = Get-Protection $fn_s $fn_Set ([string]$fn_c.DomainSid)
        if ($fn_verdict.level -eq 'protected') { Stop-With 'protected_target' ('This policy applies to ' + $fn_s.Name + ', which is protected: ' + $fn_verdict.reason + '.') }
    }
}
# The user or group a policy is applied to or removed from: only users and global security groups can have one.
function Get-PolicyTarget([string]$fn_Sid, [hashtable]$fn_c) {
    try {
        return Get-TargetUser $fn_Sid $fn_c
    } catch {
        if ($_.Exception.GetType().Name -ne 'ADIdentityNotFoundException') { throw }
    }
    $fn_g = Get-TargetGroup $fn_Sid $fn_c
    if ([string]$fn_g.GroupScope -ne 'Global' -or [string]$fn_g.GroupCategory -ne 'Security') {
        Stop-With 'not_supported' 'A password policy works only on users and on global security groups.'
    }
    return $fn_g
}

try {
    Import-DirectoryModule
    $c = Get-Context $false
    $common = $c.Common
    $set = Get-ProtectedSet $c
    $default = ConvertTo-PolicySettings (Get-ADDefaultDomainPasswordPolicy @common)
    $all = @(Get-ADFineGrainedPasswordPolicy -Filter '*' @common | Sort-Object { [int]$_.Precedence }, { [string]$_.Name })
    $rows = @()
    foreach ($f in $all) {
        if ($rows.Count -ge 100) { break }
        $dns = @(Get-List $f 'AppliesTo')
        $subjects = @()
        foreach ($dn in $dns) {
            if ($subjects.Count -ge 50) { break }
            $s = Get-PolicySubject ([string]$dn) $c
            if ($null -eq $s) {
                $first = ([string]$dn -split ',')[0] -replace '^CN=', ''
                $subjects += [ordered]@{ id = ''; name = $first; kind = 'other'; protection = 'protected'; reason = 'it could not be read' }
                continue
            }
            $verdict = Get-Protection $s $set ([string]$c.DomainSid)
            $kind = [string]$s.objectClass
            if ($kind -ne 'user' -and $kind -ne 'group') { $kind = 'other' }
            $subjects += [ordered]@{ id = [string]$s.SID.Value; name = [string]$s.Name; kind = $kind; protection = [string]$verdict.level; reason = [string]$verdict.reason }
        }
        $row = [ordered]@{ id = [string]$f.ObjectGUID; name = [string]$f.Name; precedence = [int]$f.Precedence }
        $settings = ConvertTo-PolicySettings $f
        foreach ($k in $settings.Keys) { $row[$k] = $settings[$k] }
        $row['appliesTo'] = @($subjects)
        $row['appliesToTotal'] = $dns.Count
        $rows += $row
    }
    while ($rows.Count -gt 1 -and (ConvertTo-Json -InputObject $rows -Compress -Depth 6).Length -gt 56000) {
        $rows = @($rows[0..($rows.Count - 2)])
    }
    $data = [ordered]@{ domain = [string]$c.DomainName; default = $default; groupPolicy = Get-PolicyGroupPolicy $c; items = @($rows); total = $all.Count }
    Write-Result $true $data $null $null
} catch {
    Stop-ForError $_
}
