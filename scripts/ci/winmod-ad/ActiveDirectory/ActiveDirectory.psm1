# A small stand-in for the ActiveDirectory module, for the tests of the catalogue scripts on a computer with no
# directory. It holds one fixed domain and records what the scripts ask it to change in $env:FAKEAD_LOG (one line per
# call; the text of a password is never written, only its length). $env:FAKEAD_READONLY=1 makes the controller
# read-only; $env:FAKEAD_FAIL="Cmdlet:ExceptionTypeName" makes that cmdlet throw an exception of that type name.
Set-StrictMode -Version Latest

Add-Type -TypeDefinition @'
public class ADIdentityNotFoundException : System.Exception { public ADIdentityNotFoundException(string m) : base(m) {} }
public class ADPasswordComplexityException : System.Exception { public ADPasswordComplexityException(string m) : base(m) {} }
public class ADServerDownException : System.Exception { public ADServerDownException(string m) : base(m) {} }
public class ADFakeFailureException : System.Exception { public ADFakeFailureException(string m) : base(m) {} }
'@

$script:DomainSid = 'S-1-5-21-1-2-3'
$script:DomainDn = 'DC=corp,DC=test'

function New-Sid([string]$v) { [pscustomobject]@{ Value = $v } }
function New-Entry($name, $sam, $rid, $class, $extra) {
    $o = [ordered]@{
        Name = $name; SamAccountName = $sam; SID = (New-Sid ($script:DomainSid + '-' + $rid)); objectSid = (New-Sid ($script:DomainSid + '-' + $rid))
        DistinguishedName = ('CN=' + $name + ',OU=Staff,' + $script:DomainDn); objectClass = $class
        Enabled = $true; LockedOut = $false; PasswordExpired = $false; PasswordNeverExpires = $false; CannotChangePassword = $false
        PasswordLastSet = [datetime]'2026-10-01'; UserPrincipalName = ($sam + '@corp.test'); ProtectedFromAccidentalDeletion = $false
    }
    foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }
    [pscustomobject]$o
}
$script:Users = @(
    (New-Entry 'Ann Ordinary' 'ann' 1104 'user' @{})
    (New-Entry 'Bob Locked' 'bob' 1105 'user' @{ Enabled = $false; LockedOut = $true })
    (New-Entry 'Dave Nested' 'dave' 1106 'user' @{})
    (New-Entry 'Admin Two' 'admin2' 1107 'user' @{})
    (New-Entry 'Primary Group' 'pgu' 1108 'user' @{ primaryGroupID = 512 })
    (New-Entry 'Old Admin' 'oldadmin' 1109 'user' @{ adminCount = 1 })
    (New-Entry 'Service Acct' 'svc_backup' 1110 'user' @{ servicePrincipalName = @('MSSQLSvc/db1') })
    (New-Entry 'Never Expires' 'neverexp' 1111 'user' @{ PasswordNeverExpires = $true })
    (New-Entry 'Managed' 'gmsa1$' 1112 'msDS-GroupManagedServiceAccount' @{})
    (New-Entry 'Computer One' 'comp1$' 1113 'computer' @{})
    (New-Entry 'Locked Prot' 'protdel' 1114 'user' @{ ProtectedFromAccidentalDeletion = $true })
)
function New-Group($name, $sam, $sid, $members) {
    [pscustomobject]@{ Name = $name; SamAccountName = $sam; SID = (New-Sid $sid); objectSid = (New-Sid $sid); objectClass = 'group'
        DistinguishedName = ('CN=' + $name + ',OU=Staff,' + $script:DomainDn); member = @($members); GroupScope = 'Global'; GroupCategory = 'Security'
        Description = 'd'; ProtectedFromAccidentalDeletion = $false; whenChanged = [datetime]'2026-11-26T05:00:00Z' }
}
$userDn = @{}
foreach ($u in $script:Users) { $userDn[$u.SamAccountName] = $u.DistinguishedName }
$script:Groups = @(
    (New-Group 'Domain Admins' 'Domain Admins' ($script:DomainSid + '-512') @($userDn['admin2'], 'CN=Helpdesk Admins,OU=Staff,DC=corp,DC=test'))
    (New-Group 'Enterprise Admins' 'Enterprise Admins' ($script:DomainSid + '-519') @())
    (New-Group 'Schema Admins' 'Schema Admins' ($script:DomainSid + '-518') @())
    (New-Group 'Administrators' 'Administrators' 'S-1-5-32-544' @('CN=Domain Admins,OU=Staff,DC=corp,DC=test'))
    (New-Group 'Helpdesk Admins' 'Helpdesk Admins' ($script:DomainSid + '-1201') @($userDn['dave']))
    (New-Group 'Sales' 'Sales' ($script:DomainSid + '-1300') @($userDn['ann']))
)

$script:Computers = @(
    (New-Entry 'PC1' 'PC1$' 3001 'computer' @{ DNSHostName = 'pc1.corp.test'; OperatingSystem = 'Windows 11'; primaryGroupID = 515 })
    (New-Entry 'DC1' 'DC1$' 3002 'computer' @{ DNSHostName = 'dc1.corp.test'; OperatingSystem = 'Windows Server 2025'; primaryGroupID = 516 })
)
function Write-Log([string]$Line) {
    if ($env:FAKEAD_LOG) { Add-Content -LiteralPath $env:FAKEAD_LOG -Value $Line }
}
function Test-Fail([string]$Cmdlet) {
    if ($env:FAKEAD_FAIL -and $env:FAKEAD_FAIL.StartsWith($Cmdlet + ':')) {
        $t = $env:FAKEAD_FAIL.Substring($Cmdlet.Length + 1)
        $ex = switch ($t) {
            'ADPasswordComplexityException' { New-Object ADPasswordComplexityException 'fake' }
            'ADServerDownException' { New-Object ADServerDownException 'fake' }
            'UnauthorizedAccessException' { New-Object System.UnauthorizedAccessException 'Access is denied' }
            default { New-Object ADFakeFailureException 'fake' }
        }
        throw $ex
    }
}
function Find-Entry($Identity) {
    if ($Identity -isnot [string]) { return $Identity }
    foreach ($e in $script:Computers) { if ($e.SID.Value -eq $Identity) { return $e } }
    if ($Identity -isnot [string]) { return $Identity }
    foreach ($e in @($script:Users) + @($script:Groups)) {
        if ($e.SID.Value -eq $Identity -or $e.DistinguishedName -eq $Identity -or $e.SamAccountName -eq $Identity) { return $e }
    }
    throw (New-Object ADIdentityNotFoundException 'not found')
}
function Show-Call([string]$Cmd, $Identity, [hashtable]$Extra) {
    $sam = ''
    if ($Identity -isnot [string]) { $sam = $Identity.SamAccountName } else { $sam = $Identity }
    $line = $Cmd + ' ' + $sam
    foreach ($k in ($Extra.Keys | Sort-Object)) {
        $v = $Extra[$k]
        if ($null -eq $v) { continue }
        if ($v -is [System.Security.SecureString]) { $v = 'secure(' + $v.Length + ')' }
        elseif ($v -is [pscredential]) { $v = 'credential' }
        $line += ' ' + $k + '=' + ($v -join ',')
    }
    Write-Log $line
}

# The forest's controllers for the role actions (ADR-0134): dc1 (this one, holding every role), dc2 and a read-only one.
function New-Dc($name, $readOnly) {
    [pscustomobject]@{ HostName = $name; Domain = 'corp.test'; Site = 'HQ'; IsReadOnly = $readOnly; IsGlobalCatalog = $true }
}
$script:Holders = @{ SchemaMaster = 'dc1.corp.test'; DomainNamingMaster = 'dc1.corp.test'; PDCEmulator = 'dc1.corp.test'; RIDMaster = 'dc1.corp.test'; InfrastructureMaster = 'dc1.corp.test' }
function Get-ADDomainController {
    [CmdletBinding()] param($Identity, $Server, $Filter, $Credential)
    $all = @((New-Dc 'dc1.corp.test' ($env:FAKEAD_READONLY -eq '1')), (New-Dc 'dc2.corp.test' $false), (New-Dc 'rodc.corp.test' $true))
    if ($PSBoundParameters.ContainsKey('Filter')) { return $all }
    $named = @($all | Where-Object { $_.HostName -eq $Identity })
    if ($named.Count -gt 0) { return $named[0] }
    return $all[0]
}
function Move-ADDirectoryServerOperationMasterRole {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')] param($Identity, $OperationMasterRole, $Server, $Credential, [switch]$Force)
    Test-Fail 'Move-ADDirectoryServerOperationMasterRole'
    if ($env:FAKEAD_MOVEFAILS -and $env:FAKEAD_MOVEFAILS -eq [string]$OperationMasterRole) { throw (New-Object ADFakeFailureException 'the transfer failed') }
    if (-not $PSCmdlet.ShouldProcess($Identity.HostName)) { return }
    $script:Holders[[string]$OperationMasterRole] = $Identity.HostName
    Write-Log ('Move-ADDirectoryServerOperationMasterRole ' + $Identity.HostName + ' role=' + $OperationMasterRole + ' force=' + [bool]$Force)
}
# Stands in for the script's RootDSE read: an alias wins over the function. FAKEAD_DOWN names a controller that is down.
function Test-FakeDcAnswers([string]$Name) { return ($Name -ne $env:FAKEAD_DOWN) }
Set-Alias -Name Test-DcAnswers -Value Test-FakeDcAnswers
function Get-ADDomain {
    [CmdletBinding()] param($Identity, $Server)
    [pscustomobject]@{ DomainSID = (New-Sid $script:DomainSid); DNSRoot = 'corp.test'; DistinguishedName = $script:DomainDn
        DomainControllersContainer = 'OU=Domain Controllers,DC=corp,DC=test'; PDCEmulator = $script:Holders['PDCEmulator']; RIDMaster = $script:Holders['RIDMaster']
        InfrastructureMaster = $script:Holders['InfrastructureMaster']; DomainMode = 'Windows2016Domain'; DeletedObjectsContainer = 'CN=Deleted Objects,DC=corp,DC=test' }
}
function Get-ADForest {
    [CmdletBinding()] param($Server)
    [pscustomobject]@{ RootDomain = 'corp.test'; Name = 'corp.test'; ForestMode = 'Windows2016Forest'; Domains = @('corp.test'); SchemaMaster = $script:Holders['SchemaMaster']; DomainNamingMaster = $script:Holders['DomainNamingMaster'] }
}
function Get-ADDefaultDomainPasswordPolicy {
    [CmdletBinding()] param($Server, $Credential)
    [pscustomobject]@{ MinPasswordLength = 7; ComplexityEnabled = $true; PasswordHistoryCount = 24; MaxPasswordAge = [timespan]::FromDays(42)
        LockoutThreshold = 0; LockoutDuration = [timespan]::FromMinutes(30); LockoutObservationWindow = [timespan]::FromMinutes(30) }
}
function Get-ADOptionalFeature {
    [CmdletBinding()] param($Filter, $Server, $Credential)
    $scopes = @()
    if ($env:FAKEAD_RECYCLEBIN -eq '1') { $scopes = @('CN=Partitions') }
    [pscustomobject]@{ EnabledScopes = $scopes }
}
function Get-ADRootDSE { [CmdletBinding()] param($Server, $Credential) [pscustomobject]@{ configurationNamingContext = 'CN=Configuration,DC=corp,DC=test' } }
function Restore-ADObject { [CmdletBinding()] param($Identity, $TargetPath, $Confirm, $Server, $Credential) Show-Call 'Restore-ADObject' $Identity @{ TargetPath = $TargetPath } }
function Enable-ADOptionalFeature { [CmdletBinding()] param($Identity, $Scope, $Target, $Confirm, $Server, $Credential) Show-Call 'Enable-ADOptionalFeature' $Identity @{ Target = $Target; Server = $Server } }
function Get-ADGroup {
    [CmdletBinding()] param($Identity, $Properties, $Server, $Credential, $SearchBase, $SearchScope, $Filter, $ResultSetSize)
    if ($PSBoundParameters.ContainsKey('Filter')) { return @($script:Groups) }
    Test-Fail 'Get-ADGroup'
    foreach ($g in $script:Groups) {
        if ($g.SID.Value -eq $Identity -or $g.DistinguishedName -eq $Identity) { return $g }
    }
    throw (New-Object ADIdentityNotFoundException 'not found')
}
# Deleted objects, by the last digit of their GUID.
function New-Deleted($n, $name, $sam, $class, $extra) {
    $o = [ordered]@{
        ObjectGUID = [guid]('00000000-0000-0000-0000-00000000000' + $n); Name = ($name + "`nDEL:x"); 'msDS-LastKnownRDN' = $name
        objectClass = $class; isDeleted = $true; lastKnownParent = 'OU=Staff,DC=corp,DC=test'; whenChanged = [datetime]('2026-11-0' + $n + 'T10:00:00Z')
    }
    if ($sam) { $o['sAMAccountName'] = $sam; $o['SamAccountName'] = $sam; $o['objectSid'] = (New-Sid ($script:DomainSid + '-400' + $n)) }
    foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }
    [pscustomobject]$o
}
$script:Deleted = @(
    (New-Deleted 1 'Gone User' 'gone' 'user' @{})
    (New-Deleted 2 'Gone Admin' 'goneadmin' 'user' @{ memberOf = @('CN=Helpdesk Admins,OU=Staff,DC=corp,DC=test') })
    (New-Deleted 3 'Gone Counted' 'counted' 'user' @{ adminCount = 1 })
    (New-Deleted 4 'Gone Orphan' 'orphan' 'user' @{ lastKnownParent = "OU=Old\0ADEL:00000000-0000-0000-0000-000000000005,CN=Deleted Objects,DC=corp,DC=test" })
    (New-Deleted 5 'Old' '' 'organizationalUnit' @{})
    (New-Deleted 6 'PC9' 'PC9$' 'computer' @{ primaryGroupID = 515; servicePrincipalName = @('HOST/pc9') })
    (New-Deleted 7 'Gone Service' 'gonesvc' 'user' @{ servicePrincipalName = @('MSSQLSvc/db9') })
    (New-Deleted 8 'DC9' 'DC9$' 'computer' @{ primaryGroupID = 516 })
)
# Organizational units are answered from the name asked for. $env:FAKEAD_OU_PROTECTED=1 protects them from accidental
# deletion, $env:FAKEAD_OU_INSIDE is how many objects each holds, $env:FAKEAD_OU_HELD=1 puts a privileged one inside.
function Get-ADObject {
    [CmdletBinding()] param($Identity, $Properties, $Server, $Credential, $SearchBase, $SearchScope, $Filter, $LDAPFilter, [switch]$IncludeDeletedObjects, $ResultSetSize, $ResultPageSize)
    if ($Identity -like 'CN=Directory Service,*') { return [pscustomobject]@{ tombstoneLifetime = 180 } }
    if ($LDAPFilter -eq '(isDeleted=TRUE)') { return @($script:Deleted) }
    if ($Filter -eq 'sAMAccountName -eq $sam') { if ($env:FAKEAD_CONFLICT -eq 'sam') { return $script:Users[0] } return @() }
    if ($Filter -eq 'name -eq $name') { if ($env:FAKEAD_CONFLICT -eq 'name') { return $script:Users[0] } return @() }
    foreach ($d in $script:Deleted) { if ([string]$d.ObjectGUID -eq $Identity) { return $d } }
    if ($PSBoundParameters.ContainsKey('LDAPFilter')) {
        if ($env:FAKEAD_OU_HELD) { return [pscustomobject]@{ DistinguishedName = ('CN=Admin,' + $SearchBase) } }
        return
    }
    if ($PSBoundParameters.ContainsKey('Filter') -and $null -ne $SearchBase -and ([string]$SearchBase) -like 'OU=*') {
        $inside = 0
        if ($env:FAKEAD_OU_INSIDE) { $inside = [int]$env:FAKEAD_OU_INSIDE }
        if ($SearchScope -eq 'Subtree') { [pscustomobject]@{ objectClass = 'organizationalUnit' } }
        for ($i = 0; $i -lt $inside; $i++) { [pscustomobject]@{ objectClass = 'user' } }
        return
    }
    if ($PSBoundParameters.ContainsKey('Filter')) {
        return @([pscustomobject]@{ Name = 'Staff'; DistinguishedName = 'OU=Staff,DC=corp,DC=test'; objectClass = 'organizationalUnit'; ProtectedFromAccidentalDeletion = $true },
            [pscustomobject]@{ Name = 'Domain Controllers'; DistinguishedName = 'OU=Domain Controllers,DC=corp,DC=test'; objectClass = 'organizationalUnit'; ProtectedFromAccidentalDeletion = $true })
    }
    Test-Fail 'Get-ADObject'
    if ($Identity -like 'CN={*') { return [pscustomobject]@{ displayName = 'Staff policy' } }
    $class = $null
    if ($Identity -like 'OU=*') { $class = 'organizationalUnit' }
    if ($Identity -like 'CN=Users,DC=*') { $class = 'container' }
    if ($Identity -like 'DC=*') { $class = 'domainDNS' }
    if ($class) {
        return [pscustomobject]@{ Name = (($Identity -split ',')[0] -replace '^..=', ''); DistinguishedName = $Identity; objectClass = $class; description = 'People'
            ProtectedFromAccidentalDeletion = [bool]$env:FAKEAD_OU_PROTECTED; gPOptions = 0
            gPLink = '[LDAP://CN={31B2F340-016D-11D2-945F-00C04FB984F9},CN=Policies,CN=System,DC=corp,DC=test;2]' }
    }
    return Find-Entry $Identity
}
function New-ADOrganizationalUnit { [CmdletBinding()] param($Name, $Path, $Description, $ProtectedFromAccidentalDeletion, $Server, $Credential)
    Show-Call 'New-ADOrganizationalUnit' $Name @{ Path = $Path; Protected = $ProtectedFromAccidentalDeletion } }
function Set-ADObject { [CmdletBinding()] param($Identity, $ProtectedFromAccidentalDeletion, $Replace, $Clear, $Server, $Credential)
    $x = @{}
    foreach ($k in $PSBoundParameters.Keys) { if ($k -ne 'Identity') { $x[$k] = $PSBoundParameters[$k] } }
    Show-Call 'Set-ADObject' $Identity $x }
function Rename-ADObject { [CmdletBinding()] param($Identity, $NewName, $Server, $Credential) Show-Call 'Rename-ADObject' $Identity @{ NewName = $NewName } }
function Remove-ADOrganizationalUnit { [CmdletBinding()] param($Identity, $Confirm, $Server, $Credential) Test-Fail 'Remove-ADOrganizationalUnit'; Show-Call 'Remove-ADOrganizationalUnit' $Identity @{} }
function Get-ADComputer {
    [CmdletBinding()] param($Identity, $Properties, $Server, $Credential, $SearchBase, $SearchScope, $Filter, $ResultSetSize)
    if ($PSBoundParameters.ContainsKey('Filter')) { return @($script:Computers) }
    return Find-Entry $Identity
}
function Search-ADAccount { [CmdletBinding()] param([switch]$LockedOut, [switch]$UsersOnly, $Server, $Credential) @($script:Users | Where-Object { $_.LockedOut }) }
function Get-ADUser {
    [CmdletBinding()] param($Identity, $Properties, $Server, $Credential, $SearchBase, $SearchScope, $Filter, $ResultSetSize)
    if ($PSBoundParameters.ContainsKey('Filter')) { return @($script:Users) }
    return Find-Entry $Identity
}
function Get-ADGroupMember {
    [CmdletBinding()] param($Identity, $Server, $Credential)
    $g = Find-Entry $Identity
    foreach ($dn in $g.member) { Find-Entry $dn }
}
function Disable-ADAccount { [CmdletBinding()] param($Identity, $Server, $Credential) Test-Fail 'Disable-ADAccount'; Show-Call 'Disable-ADAccount' $Identity @{ Server = $Server; Credential = $Credential } }
function Enable-ADAccount { [CmdletBinding()] param($Identity, $Server, $Credential) Show-Call 'Enable-ADAccount' $Identity @{ Server = $Server } }
function Unlock-ADAccount { [CmdletBinding()] param($Identity, $Server, $Credential) Test-Fail 'Unlock-ADAccount'; Show-Call 'Unlock-ADAccount' $Identity @{ Server = $Server } }
function Set-ADAccountPassword { [CmdletBinding()] param($Identity, [switch]$Reset, $NewPassword, $Server, $Credential) Test-Fail 'Set-ADAccountPassword'; Show-Call 'Set-ADAccountPassword' $Identity @{ NewPassword = $NewPassword; Server = $Server; Credential = $Credential } }
function Set-ADUser { [CmdletBinding()] param($Identity, $Server, $Credential, $ChangePasswordAtLogon, $GivenName, $Surname, $DisplayName, $Description, $EmailAddress, $OfficePhone, $Title, $Department, $Company, $Office, $Clear)
    Test-Fail 'Set-ADUser'
    $x = @{}
    foreach ($k in $PSBoundParameters.Keys) { if ($k -ne 'Identity') { $x[$k] = $PSBoundParameters[$k] } }
    Show-Call 'Set-ADUser' $Identity $x }
function Move-ADObject { [CmdletBinding()] param($Identity, $TargetPath, $Server, $Credential) Show-Call 'Move-ADObject' $Identity @{ TargetPath = $TargetPath } }
function Remove-ADUser { [CmdletBinding()] param($Identity, $Confirm, $Server, $Credential) Show-Call 'Remove-ADUser' $Identity @{} }
function Remove-ADGroup { [CmdletBinding()] param($Identity, $Confirm, $Server, $Credential) Show-Call 'Remove-ADGroup' $Identity @{} }
function Add-ADGroupMember { [CmdletBinding()] param($Identity, $Members, $Server, $Credential) Show-Call 'Add-ADGroupMember' $Identity @{ Members = $Members } }
function Remove-ADGroupMember { [CmdletBinding()] param($Identity, $Members, $Confirm, $Server, $Credential) Show-Call 'Remove-ADGroupMember' $Identity @{ Members = $Members } }
function New-ADUser {
    [CmdletBinding()] param($Name, $SamAccountName, $Path, $AccountPassword, $Enabled, $ChangePasswordAtLogon, [switch]$PassThru, $UserPrincipalName, $GivenName, $Surname, $DisplayName, $Server, $Credential)
    Test-Fail 'New-ADUser'
    Show-Call 'New-ADUser' $SamAccountName @{ Path = $Path; AccountPassword = $AccountPassword; Enabled = $Enabled; ChangePasswordAtLogon = $ChangePasswordAtLogon }
    New-Entry $Name $SamAccountName 2001 'user' @{}
}
function New-ADGroup {
    [CmdletBinding()] param($Name, $SamAccountName, $Path, $GroupScope, $GroupCategory, [switch]$PassThru, $Description, $Server, $Credential)
    Show-Call 'New-ADGroup' $SamAccountName @{ Path = $Path; GroupScope = $GroupScope; GroupCategory = $GroupCategory }
    New-Group $Name $SamAccountName ($script:DomainSid + '-2002') @()
}
function Get-ADReplicationFailure { [CmdletBinding()] param($Scope, $Target, $EnumeratingServer, $Credential) @() }
function Get-ADReplicationPartnerMetadata { [CmdletBinding()] param($Target, $Scope, $EnumerationServer, $Credential) @() }
# Trusts (ADR-0133): none unless FAKEAD_TRUSTS is set. The names and flags are made up.
function Get-ADTrust {
    [CmdletBinding()] param($Filter, $Properties, $Server, $Credential)
    if ($env:FAKEAD_TRUSTS -ne '1') { return }
    $made = [datetime]'2026-10-01T08:00:00Z'
    foreach ($row in @(
            @('partner.test', 'BiDirectional', 'Uplevel', $true, $false, 8),
            @('old.example', 'Inbound', 'Uplevel', $false, $false, 4),
            @('child.corp.test', 'BiDirectional', 'Uplevel', $false, $true, 32),
            @('REALM.EXAMPLE', 'Outbound', 'MIT', $false, $false, 1),
            @('gone.example', 'Disabled', 'Downlevel', $false, $false, 0))) {
        [pscustomobject]@{ Name = $row[0]; Direction = $row[1]; TrustType = $row[2]; ForestTransitive = $row[3]; IntraForest = $row[4]
            trustAttributes = $row[5]; SelectiveAuthentication = ($row[0] -eq 'partner.test'); SIDFilteringQuarantined = ($row[0] -eq 'old.example')
            SIDFilteringForestAware = $false; whenCreated = $made; whenChanged = $made }
    }
}
# nltest, as Windows prints it. FAKEAD_NLTEST = 'down' is a partner that cannot be reached.
function nltest.exe {
    Write-Log ('nltest ' + ($args -join ' '))
    $down = ($env:FAKEAD_NLTEST -eq 'down')
    if ([string]$args[0] -like '/dsgetdc:*') {
        if ($down) { Write-Error 'Getting DC name failed: Status = 1355 0x54b ERROR_NO_SUCH_DOMAIN' -ErrorAction Continue; $global:LASTEXITCODE = 1; return }
        '           DC: \\pdc.partner.test'; '      Address: \\192.0.2.10'; 'The command completed successfully'; $global:LASTEXITCODE = 0; return
    }
    if ($down) {
        Write-Error 'I_NetLogonControl failed: Status = 1311 0x51f ERROR_NO_LOGON_SERVERS' -ErrorAction Continue; $global:LASTEXITCODE = 1; return
    }
    'Flags: b0 HAS_IP  HAS_TIMESERV'; 'Trusted DC Name \\dc2.partner.test'
    'Trusted DC Connection Status Status = 0 0x0 NERR_Success'; 'Trust Verification Status = 0 0x0 NERR_Success'
    'The command completed successfully'; $global:LASTEXITCODE = 0
}
Export-ModuleMember -Function *-AD*, nltest.exe, Test-FakeDcAnswers -Alias Test-DcAnswers
