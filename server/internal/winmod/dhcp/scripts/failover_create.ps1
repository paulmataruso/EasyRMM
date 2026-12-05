Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Get-Prop($o, $name) {
    if ($null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}
function Get-ServiceState([string]$name) {
    $s = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($null -eq $s) { return 'absent' }
    return ([string]$s.Status).ToLowerInvariant()
}
function Get-NextOffset($fx_off, $fx_count, $fx_total) {
    if ($fx_off + $fx_count -lt $fx_total) { return $fx_off + $fx_count }
    return $null
}
function Get-Utc($t) {
    if ($null -eq $t) { return $null }
    return ([datetime]$t).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function ConvertTo-UInt([string]$fx_ip) {
    $fx_b = ([System.Net.IPAddress]::Parse($fx_ip)).GetAddressBytes()
    return ([uint32]$fx_b[0] -shl 24) + ([uint32]$fx_b[1] -shl 16) + ([uint32]$fx_b[2] -shl 8) + [uint32]$fx_b[3]
}
function ConvertTo-ClientId([string]$fx_mac) {
    $fx_h = ($fx_mac -replace '[-:]', '').ToLowerInvariant()
    return ($fx_h -replace '(..)(?=.)', '$1-')
}
function Convert-Scope($fx_s, $fx_st) {
    $fx_free = 0; $fx_used = 0; $fx_pct = 0
    if ($null -ne $fx_st) {
        $fx_free = [int64]$fx_st.Free; $fx_used = [int64]$fx_st.InUse; $fx_pct = [int][math]::Round([double]$fx_st.PercentageInUse)
    }
    return [ordered]@{
        scopeId              = $fx_s.ScopeId.IPAddressToString
        name                 = [string]$fx_s.Name
        description          = [string]$fx_s.Description
        state                = [string]$fx_s.State
        startRange           = $fx_s.StartRange.IPAddressToString
        endRange             = $fx_s.EndRange.IPAddressToString
        subnetMask           = $fx_s.SubnetMask.IPAddressToString
        leaseDurationSeconds = [int64]$fx_s.LeaseDuration.TotalSeconds
        free                 = $fx_free
        inUse                = $fx_used
        percentageInUse      = $fx_pct
    }
}
function Get-ScopeRow([string]$fx_scopeId) {
    $fx_s = Get-DhcpServerv4Scope -ScopeId $fx_scopeId
    $fx_st = Get-DhcpServerv4ScopeStatistics -ScopeId $fx_scopeId -ErrorAction SilentlyContinue
    return Convert-Scope $fx_s $fx_st
}
function Test-InFailover([string]$fx_scopeId) {
    $fx_f = Get-DhcpServerv4Failover -ScopeId $fx_scopeId -ErrorAction SilentlyContinue
    return ($null -ne $fx_f)
}

# The partner server refuses the computer account (the agent runs as SYSTEM, which is this computer's account on the
# network). Windows says PermissionDenied (WIN32 5); the cmdlet's exception is only a CimException, which tells nobody
# what to do. The message names the account to grant and where.
function Test-PartnerDenied($fx_err) {
    $fx_text = [string]$fx_err.FullyQualifiedErrorId + ' ' + [string]$fx_err.CategoryInfo.Category + ' ' + [string]$fx_err.Exception.Message
    return ($fx_text -match 'PermissionDenied|AccessDenied|Access is denied|WIN32 5\b|0x80070005' -or $fx_err.Exception.GetType().Name -match 'UnauthorizedAccess')
}
function Get-PartnerDeniedMessage([string]$fx_partner) {
    $fx_self = [System.Net.Dns]::GetHostName().ToUpperInvariant()
    if ($fx_self.Length -gt 15) { $fx_self = $fx_self.Substring(0, 15) }
    $fx_account = $fx_self + '$'
    $fx_where = 'the partner server'
    if ($fx_partner.Length -gt 0) { $fx_where = 'the partner server ' + $fx_partner }
    return ('The partner refused this computer, even after a second try with new Kerberos tickets. Add the computer account ' + $fx_account + ' to the "DHCP Administrators" group on ' + $fx_where +
        ' (on a domain controller that group is a domain-local group in the domain, in its Users container; use Directory, then the group, then Add member, with a domain administrator). ' +
        'EasyRMM already cleared this computer''s Kerberos tickets and tried again, so the grant is not on the partner yet: if you added the account just now, wait a minute for the directory to copy it to the partner, then try again.')
}

# Kerberos tickets are kept for ten hours, so a grant made just now (the partner's "DHCP Administrators" group) does not show in the
# tickets this computer already holds. The agent runs as SYSTEM: its logon session is 0x3e7, and clearing that session's tickets makes
# the next call ask for new ones, which carry the group. Done once, after the partner refused, then the call is repeated.
function Clear-OwnTickets {
    $fx_before = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        [void](& klist.exe -li 0x3e7 purge 2>&1)
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $fx_before
    }
}

$fx_partnerName = ''
$fx_purged = $false
while ($true) {
    try {
        if (-not (Get-Module -ListAvailable -Name DhcpServer)) {
            Write-Result $false $null 'module_missing' 'The DhcpServer PowerShell module is not installed on this computer.'
            exit 0
        }
        Import-Module DhcpServer
        $name = [string](Get-Prop $p 'name')
        $partner = [string](Get-Prop $p 'partnerServer')
        $fx_partnerName = $partner
        $mode = [string](Get-Prop $p 'mode')
        $ids = @(([string](Get-Prop $p 'scopeIds')).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | ForEach-Object { [System.Net.IPAddress]::Parse($_) })
        if ($ids.Count -eq 0) { Write-Result $false $null 'no_scopes' 'Choose at least one scope.'; exit 0 }
        if ($null -ne (Get-DhcpServerv4Failover -Name $name -ErrorAction SilentlyContinue)) { Write-Result $false $null 'name_in_use' 'A failover relationship of this name exists.'; exit 0 }
        foreach ($id in $ids) {
            if ($null -eq (Get-DhcpServerv4Scope -ScopeId $id -ErrorAction SilentlyContinue)) { Write-Result $false $null 'scope_not_found' 'A chosen scope does not exist on this server.'; exit 0 }
            if ($null -ne (Get-DhcpServerv4Failover -ScopeId $id -ErrorAction SilentlyContinue)) { Write-Result $false $null 'in_failover' 'A chosen scope is already in a failover relationship.'; exit 0 }
        }
        # No shared secret is set: the two servers do not authenticate each other's messages.
        if ($mode -eq 'load_balance') {
            Add-DhcpServerv4Failover -Name $name -PartnerServer $partner -ScopeId $ids -LoadBalancePercent ([int](Get-Prop $p 'loadBalancePercent')) -Force | Out-Null
        } else {
            $role = 'Active'
            if ([string](Get-Prop $p 'serverRole') -eq 'standby') { $role = 'Standby' }
            Add-DhcpServerv4Failover -Name $name -PartnerServer $partner -ScopeId $ids -ServerRole $role -ReservePercent ([int](Get-Prop $p 'reservePercent')) -Force | Out-Null
        }
        Write-Result $true ([ordered]@{ count = $ids.Count }) $null $null
        break
    } catch {
        if (Test-PartnerDenied $_) {
            if (-not $fx_purged) {
                $fx_purged = $true
                if (Clear-OwnTickets) { continue }
            }
            Write-Result $false $null 'partner_access_denied' (Get-PartnerDeniedMessage $fx_partnerName)
            exit 0
        }
        Write-Result $false $null 'command_failed' ('Creating the failover relationship failed: ' + $_.Exception.GetType().Name)
        exit 0
    }
}
