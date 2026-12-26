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

# The DFS Replication events worth showing for SYSVOL, newest first. $null when the log could not be read.
function Get-DfsrEvents([hashtable]$Where) {
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = 'DFS Replication'; Id = 2212, 2213, 2214, 4012, 4604, 4614, 5002, 5008, 5014 } -MaxEvents 5 -ErrorAction Stop @Where)
    } catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return , @() }
        return $null
    }
    $out = @($found | ForEach-Object {
        $text = ([string]$_.Message -replace '\s+', ' ').Trim()
        if ($text.Length -gt 400) { $text = $text.Substring(0, 400) }
        [ordered]@{ id = [int]$_.Id; at = Get-UtcText $_.TimeCreated; message = $text }
    })
    return , $out
}
function Get-SysvolFolder([hashtable]$Where) {
    return @(Get-CimInstance -Namespace 'root/microsoftdfs' -ClassName DfsrReplicatedFolderInfo -OperationTimeoutSec 20 -ErrorAction Stop @Where |
        Where-Object { $_.ReplicatedFolderName -eq 'SYSVOL Share' }) | Select-Object -First 1
}
# Files waiting to go from the member holding $Source to the one holding $Target; $null when it cannot be read.
function Get-Backlog($Source, $Target) {
    try {
        $vector = Invoke-CimMethod -InputObject $Target -MethodName GetVersionVector -OperationTimeoutSec 20 -ErrorAction Stop
        if ($vector.ReturnValue -ne 0) { return $null }
        $count = Invoke-CimMethod -InputObject $Source -MethodName GetOutboundBacklogFileCount -Arguments @{ VersionVector = $vector.VersionVector } -OperationTimeoutSec 20 -ErrorAction Stop
        if ($count.ReturnValue -ne 0) { return $null }
        return [int]$count.BacklogFileCount
    } catch { return $null }
}
function Test-Port445([string]$HostName) {
    $client = New-Object System.Net.Sockets.TcpClient
    try { return ($client.ConnectAsync($HostName, 445).Wait(3000) -and $client.Connected) }
    catch { return $false }
    finally { $client.Close() }
}
# Whether another controller offers a share. Only Windows' "network name cannot be found" (67) means it does not;
# any other failure (access refused, no credential to pass on) is $null: it could not be seen from here.
function Test-RemoteShare([string]$HostName, [string]$Share) {
    try { $null = [System.IO.File]::GetAttributes('\\' + $HostName + '\' + $Share); return $true }
    catch {
        $inner = $_.Exception
        while ($null -ne $inner.InnerException) { $inner = $inner.InnerException }
        if (($inner.HResult -band 0xFFFF) -eq 67) { return $false }
        return $null
    }
}
try {
    Import-DirectoryModule
    $c = Get-Context $false
    $common = $c.Common
    # How SYSVOL is replicated: the global state dfsrmig sets (48 Eliminated is the only finished one). Read from the
    # directory, because dfsrmig prints it in the computer's language.
    $migration = 'unknown'
    try {
        $flags = $null
        try {
            $settings = Get-ADObject -Identity ('CN=DFSR-GlobalSettings,CN=System,' + $c.DomainDn) -Properties 'msDFSR-Flags' @common
            $flags = Get-Prop $settings 'msDFSR-Flags'
        } catch { if ($_.Exception.GetType().Name -ne 'ADIdentityNotFoundException') { throw } }
        if ($null -ne $flags) {
            $migration = switch ([int]$flags) { 48 { 'eliminated' } 32 { 'redirected' } 16 { 'prepared' } 0 { 'start' } default { 'unknown' } }
        } else {
            # No migration was ever recorded: a domain born on DFS Replication has its SYSVOL group, an old one does not.
            try {
                $null = Get-ADObject -Identity ('CN=Domain System Volume,CN=DFSR-GlobalSettings,CN=System,' + $c.DomainDn) @common
                $migration = 'eliminated'
            } catch {
                if ($_.Exception.GetType().Name -ne 'ADIdentityNotFoundException') { throw }
                $migration = 'start'
            }
        }
    } catch { $migration = 'unknown' }

    $me = [string]$c.Dc.HostName
    $all = @(Get-ADDomainController -Filter '*' @common | Sort-Object HostName)
    $mine = $null
    try { $mine = Get-SysvolFolder @{} } catch { $mine = $null }
    $paused = $false
    $rows = @()
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($dc in @($all | Select-Object -First 30)) {
        $name = [string]$dc.HostName
        $row = [ordered]@{
            name = $name; self = $name.Equals($me, 'OrdinalIgnoreCase'); sysvolShared = $null; netlogonShared = $null
            state = $null; events = $null; backlogTo = $null; backlogFrom = $null; notRead = ''
        }
        if ($row.self) {
            try {
                $shares = @(Get-CimInstance -ClassName Win32_Share | ForEach-Object { [string]$_.Name })
                $row.sysvolShared = ($shares -contains 'SYSVOL')
                $row.netlogonShared = ($shares -contains 'NETLOGON')
            } catch { $row.notRead = 'The shares could not be read.' }
            if ($null -ne $mine) { $row.state = [int]$mine.State }
            else { $row.notRead = 'DFS Replication reports no SYSVOL folder on this controller.' }
            $row.events = Get-DfsrEvents @{}
            # Paused means the newest of 2212 (recovering), 2213 (paused) and 2214 (recovered) for SYSVOL's volume is 2213.
            try {
                $folder = @(Get-CimInstance -Namespace 'root/microsoftdfs' -ClassName DfsrReplicatedFolderConfig | Where-Object { $_.ReplicatedFolderName -eq 'SYSVOL Share' })[0]
                $drive = ([string]$folder.RootPath).Substring(0, 2)
                $volume = @(Get-CimInstance -Namespace 'root/microsoftdfs' -ClassName DfsrVolumeConfig | Where-Object { ([string]$_.VolumePath).EndsWith($drive, 'OrdinalIgnoreCase') })[0]
                $newest = @(Get-WinEvent -FilterHashtable @{ LogName = 'DFS Replication'; Id = 2212, 2213, 2214 } -MaxEvents 50 -ErrorAction Stop |
                    Where-Object { ([string]$_.Message).IndexOf([string]$volume.VolumeGuid, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
                $paused = ($newest.Count -gt 0 -and $newest[0].Id -eq 2213)
            } catch { $paused = $false }
        } elseif ($clock.Elapsed.TotalSeconds -gt 200) {
            $row.notRead = 'Not read: the check ran out of time.'
        } elseif (-not (Test-Port445 $name)) {
            $row.notRead = 'This controller could not be reached from here.'
        } else {
            $row.sysvolShared = Test-RemoteShare $name 'SYSVOL'
            $row.netlogonShared = Test-RemoteShare $name 'NETLOGON'
            try {
                $theirs = Get-SysvolFolder @{ ComputerName = $name }
                if ($null -ne $theirs) {
                    $row.state = [int]$theirs.State
                    if ($null -ne $mine) {
                        $row.backlogTo = Get-Backlog $mine $theirs
                        $row.backlogFrom = Get-Backlog $theirs $mine
                    }
                } else { $row.notRead = 'DFS Replication reports no SYSVOL folder on that controller.' }
                $row.events = Get-DfsrEvents @{ ComputerName = $name }
            } catch {
                $row.notRead = 'Its replication state, events and backlog could not be read from this controller.'
            }
        }
        $rows += $row
    }
    $data = [ordered]@{
        controller = $me
        domain = [string]$c.DomainName
        migration = $migration
        paused = $paused
        notListed = [math]::Max(0, $all.Count - 30)
        controllers = @($rows)
    }
    Write-Result $true $data $null $null
} catch {
    Stop-ForError $_
}
