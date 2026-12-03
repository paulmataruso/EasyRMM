<#
.SYNOPSIS
Sets the DNS servers of the connected network adapters, or puts them back to automatic (from DHCP).

.DESCRIPTION
EasyRMM built-in script win.network.set-dns-servers. Changes the computer: the DNS servers of the adapters named
(without -InterfaceAlias: every connected adapter that has a default gateway) are set to the addresses given, or
put back to automatic. Nothing else is touched, and no restart is needed. With -WhatIf it only says what it would do.
A computer with DNS servers that do not answer cannot be reached by name and may drop out of management, so the
script first asks each new server a question, and refuses when none answers, unless -Force is given.
Exit code 0: the servers were set (or would be, or were so already). Exit code 1: refused, or it did not happen.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Servers,

    [switch]$Automatic,

    [string]$InterfaceAlias,

    [switch]$Force
)

$ErrorActionPreference = 'Stop'

# With -WhatIf, loading a module would announce the aliases it makes: load what is used first, with the preference off.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name NetAdapter, NetTCPIP, DnsClient
    $WhatIfPreference = $true
}

function Write-Pair {
    param([string]$Name, $Value)
    $label = $Name + ':'
    foreach ($item in @($Value)) {
        Write-Output ('{0,-8} {1}' -f $label, $item)
        $label = ''
    }
}

# The DNS servers an adapter uses now, by family, and whether they were set by hand (the registry holds those).
function Get-DnsState {
    param($Adapter)
    $guid = "$($Adapter.InterfaceGuid)"
    $state = [pscustomobject]@{ V4 = @(); V6 = @(); Manual4 = $false; Manual6 = $false }
    foreach ($entry in @(Get-DnsClientServerAddress -InterfaceIndex $Adapter.InterfaceIndex -ErrorAction SilentlyContinue)) {
        # fec0:0:0:ffff::1 to ::3 are what Windows shows when an interface has no IPv6 DNS server at all.
        if ($entry.AddressFamily -eq 2) { $state.V4 = @($entry.ServerAddresses) } else { $state.V6 = @($entry.ServerAddresses | Where-Object { $_ -notlike 'fec0:0:0:ffff::*' }) }
    }
    foreach ($stack in 'Tcpip', 'Tcpip6') {
        $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\{0}\Parameters\Interfaces\{1}' -f $stack, $guid
        $value = (Get-ItemProperty -LiteralPath $path -Name NameServer -ErrorAction SilentlyContinue).NameServer
        $manual = $null -ne $value -and "$value".Trim() -ne ''
        if ($stack -eq 'Tcpip') { $state.Manual4 = $manual } else { $state.Manual6 = $manual }
    }
    $state
}

function Format-DnsState {
    param($State)
    $lines = @()
    if ($State.V4.Count -gt 0) { $lines += '{0} ({1})' -f ($State.V4 -join ', '), $(if ($State.Manual4) { 'set by hand' } else { 'automatic' }) }
    if ($State.V6.Count -gt 0) { $lines += '{0} ({1})' -f ($State.V6 -join ', '), $(if ($State.Manual6) { 'set by hand' } else { 'automatic' }) }
    if ($lines.Count -eq 0) { $lines += 'no DNS servers' }
    $lines
}

# --- What is asked for ---
if ([bool]$Servers -eq [bool]$Automatic) {
    Write-Output 'Result: nothing was changed: give either -Servers with the addresses, or -Automatic, and not both.'
    exit 1
}
$wanted4 = @()
$wanted6 = @()
if ($Servers) {
    foreach ($text in @($Servers -split '[,;\s]+' | Where-Object { $_ })) {
        $address = $null
        $shaped = $text -match '^(\d{1,3}\.){3}\d{1,3}$' -or ($text -match '^[0-9A-Fa-f:.]{2,45}$' -and $text -match ':')
        if (-not $shaped -or -not [System.Net.IPAddress]::TryParse($text, [ref]$address)) {
            Write-Output ('Result: nothing was changed: "{0}" is not an IP address. -Servers takes addresses separated by commas (for example 192.168.1.10,192.168.1.11).' -f $text)
            exit 1
        }
        $plain = "$address"
        if ($plain -eq '0.0.0.0' -or $plain -eq '::' -or $plain -eq '255.255.255.255') {
            Write-Output ('Result: nothing was changed: {0} cannot be a DNS server.' -f $plain)
            exit 1
        }
        if ($address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
            if ($wanted6 -notcontains $plain) { $wanted6 += $plain }
        } elseif ($wanted4 -notcontains $plain) {
            $wanted4 += $plain
        }
    }
    if ($wanted4.Count + $wanted6.Count -eq 0) {
        Write-Output 'Result: nothing was changed: -Servers holds no address.'
        exit 1
    }
}
$wantedText = (@($wanted4) + @($wanted6)) -join ', '

# --- Which adapters ---
$adapters = @(Get-NetAdapter | Sort-Object -Property InterfaceIndex)
if ($InterfaceAlias) {
    # Compared as text: a name is never taken as a pattern.
    $targets = @($adapters | Where-Object { $_.Name -eq $InterfaceAlias })
    if ($targets.Count -eq 0) {
        Write-Output ('Result: nothing was changed: there is no adapter named "{0}". The adapters are: {1}.' -f $InterfaceAlias, (($adapters | ForEach-Object { $_.Name }) -join ', '))
        exit 1
    }
} else {
    $withGateway = @(Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { ($_.DestinationPrefix -eq '0.0.0.0/0' -or $_.DestinationPrefix -eq '::/0') -and $_.NextHop -ne '0.0.0.0' -and $_.NextHop -ne '::' } | ForEach-Object { $_.InterfaceIndex } | Select-Object -Unique)
    $targets = @($adapters | Where-Object { $_.Status -eq 'Up' -and $withGateway -contains $_.InterfaceIndex })
    if ($targets.Count -eq 0) {
        Write-Output 'Result: nothing was changed: no connected adapter has a default gateway. Name the adapter with -InterfaceAlias.'
        exit 1
    }
}

# --- Do the new servers answer? ---
$refusal = ''
if ($Servers) {
    Write-Output '== The servers asked for =='
    # One lookup that Windows answers by itself and sends nowhere, thrown away: the first call is slow to start, and
    # the first server would look slow.
    try { $null = Resolve-DnsName -Name 'localhost' -CacheOnly -ErrorAction SilentlyContinue } catch { $null = $_ }
    $alive = 0
    foreach ($server in (@($wanted4) + @($wanted6))) {
        # A question the server must not pass on: one that is up answers at once, whatever it knows.
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $answers = $true
        $how = ''
        try {
            $null = Resolve-DnsName -Name 'example.com' -Type A -Server $server -DnsOnly -NoRecursion -QuickTimeout -ErrorAction Stop
        } catch {
            # The error's identifier is the same in every language. Any answer counts, also "no such name" or "refused".
            $errorId = ($_.FullyQualifiedErrorId -split ',')[0]
            if ($errorId -notmatch 'RCODE|INFO_NO_RECORDS|RECORD_DOES_NOT_EXIST') {
                $answers = $false
                $how = if ($errorId -match 'ERROR_TIMEOUT') { 'no answer in time' } else { $errorId }
            }
        }
        $watch.Stop()
        if ($answers) {
            $alive++
            Write-Output ('{0}: answers DNS questions ({1} ms).' -f $server, $watch.ElapsedMilliseconds)
        } else {
            Write-Output ('{0}: does NOT answer DNS questions from this computer ({1}).' -f $server, $how)
        }
    }
    Write-Output ''
    if ($alive -eq 0 -and -not $Force) {
        $refusal = 'none of the servers asked for answers a DNS question from this computer, so it would be left without name resolution. Check the addresses; -Force sets them all the same'
    }
} else {
    foreach ($adapter in $targets) {
        $ip = Get-NetIPInterface -InterfaceIndex $adapter.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        # Only an adapter that has servers set by hand loses something; one that has none is left as it is.
        $now = Get-DnsState $adapter
        if ($ip -and $ip.Dhcp -eq 'Disabled' -and ($now.Manual4 -or $now.Manual6) -and -not $Force) {
            $refusal = 'the adapter {0} has a static address, so no DHCP server would give it DNS servers and it would be left without name resolution. -Force does it all the same' -f $adapter.Name
        }
    }
}

# --- Change ---
$changed = @()
$already = @()
$failed = @()
foreach ($adapter in $targets) {
    Write-Output ('== {0} ==' -f $adapter.Name)
    $before = Get-DnsState $adapter
    Write-Pair 'Before' (Format-DnsState $before)
    if ($refusal) {
        Write-Output ''
        continue
    }
    if ($Servers) {
        $same4 = $wanted4.Count -eq 0 -or ($before.Manual4 -and ($before.V4 -join ',') -eq ($wanted4 -join ','))
        $same6 = $wanted6.Count -eq 0 -or ($before.Manual6 -and ($before.V6 -join ',') -eq ($wanted6 -join ','))
        $isSame = $same4 -and $same6
        $action = 'set to {0}' -f $wantedText
    } else {
        $isSame = -not $before.Manual4 -and -not $before.Manual6
        $action = 'put back to automatic'
    }
    if ($isSame) {
        Write-Pair 'After' 'the same: it is so already'
        $already += $adapter.Name
        Write-Output ''
        continue
    }
    if ($PSCmdlet.ShouldProcess(('the DNS servers of the adapter {0}' -f $adapter.Name), $action)) {
        $problem = ''
        try {
            if ($Servers) {
                # Each family by itself: the one that was not named keeps its servers.
                if ($wanted4.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ServerAddresses $wanted4 -Confirm:$false }
                if ($wanted6.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ServerAddresses $wanted6 -Confirm:$false }
            } else {
                Set-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ResetServerAddresses -Confirm:$false
            }
        } catch {
            $problem = $_.Exception.Message
        }
        $after = Get-DnsState $adapter
        Write-Pair 'After' (Format-DnsState $after)
        if ($Servers) {
            $took = ($wanted4.Count -eq 0 -or ($after.V4 -join ',') -eq ($wanted4 -join ',')) -and ($wanted6.Count -eq 0 -or ($after.V6 -join ',') -eq ($wanted6 -join ','))
        } else {
            $took = -not $after.Manual4 -and -not $after.Manual6
        }
        if ($problem -or -not $took) {
            Write-Pair 'Problem' $(if ($problem) { $problem } else { 'Windows took the change, and the adapter does not show it.' })
            $failed += $adapter.Name
        } else {
            $changed += $adapter.Name
            if ($after.V4.Count + $after.V6.Count -eq 0) { Write-Output 'Mind: this adapter now has no DNS server at all.' }
        }
    }
    Write-Output ''
}

$what = if ($Servers) { 'set to {0}' -f $wantedText } else { 'put back to automatic' }
$whatIs = if ($Servers) { 'set to {0}' -f $wantedText } else { 'automatic' }
if ($refusal) {
    Write-Output ('Result: nothing was changed: {0}.' -f $refusal)
    exit 1
}
if ($failed.Count -gt 0) {
    Write-Output ('Result: the DNS servers of {0} were NOT {1}; see the problem above.' -f ($failed -join ', '), $what)
    exit 1
}
if ($WhatIfPreference) {
    $would = @($targets | Where-Object { $already -notcontains $_.Name } | ForEach-Object { $_.Name })
    if ($would.Count -eq 0) {
        Write-Output ('Result: nothing would change (dry run): the DNS servers of {0} are {1} already.' -f ($already -join ', '), $whatIs)
    } else {
        Write-Output ('Result: nothing was changed (dry run); the DNS servers of {0} would be {1}.' -f ($would -join ', '), $what)
    }
    exit 0
}
if ($changed.Count -eq 0) {
    Write-Output ('Result: nothing was changed: the DNS servers of {0} are {1} already.' -f ($already -join ', '), $whatIs)
    exit 0
}
$also = if ($already.Count -gt 0) { ' ({0} had them already)' -f ($already -join ', ') } else { '' }
Write-Output ('Result: the DNS servers of {0} were {1}{2}.' -f ($changed -join ', '), $what, $also)
exit 0
