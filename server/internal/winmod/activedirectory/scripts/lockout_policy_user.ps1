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
    $f = Get-ADUserResultantPasswordPolicy -Identity ([string]$p.id) @common
    if ($null -eq $f) {
        $data = [ordered]@{ source = 'default'; id = ''; name = ''; precedence = 0 }
        $settings = ConvertTo-PolicySettings (Get-ADDefaultDomainPasswordPolicy @common)
    } else {
        $data = [ordered]@{ source = 'fine_grained'; id = [string]$f.ObjectGUID; name = [string]$f.Name; precedence = [int]$f.Precedence }
        $settings = ConvertTo-PolicySettings $f
    }
    foreach ($k in $settings.Keys) { $data[$k] = $settings[$k] }
    Write-Result $true $data $null $null
} catch {
    Stop-ForError $_
}
