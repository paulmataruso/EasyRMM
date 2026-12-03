<#
.SYNOPSIS
Turns Remote Desktop on or off: whether the computer accepts connections, and the firewall rules that go with it.

.DESCRIPTION
EasyRMM built-in script win.network.set-remote-desktop. Changes the computer: the setting by which the computer
accepts Remote Desktop connections is turned on or off, and the firewall's Remote Desktop rule group is enabled or
disabled to match. When it is turned on, Network Level Authentication is made required if it was not; it is never
made weaker. Nothing else is touched, and no restart is needed. With -WhatIf it only says what it would do.
Exit code 0: Remote Desktop is as asked (or would be), or the edition cannot host it. Exit code 1: it is not.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('On', 'Off')]
    [string]$State
)

$ErrorActionPreference = 'Stop'

# With -WhatIf, loading a module would announce the aliases it makes: load what is used first, with the preference off.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name NetSecurity, NetTCPIP
    $WhatIfPreference = $true
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-29} {1}' -f ($Name + ':'), $Value)
}

$serverKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$listenerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
$policyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
# The firewall's "Remote Desktop" group, by the name of its resource: its display name differs by language.
$ruleGroup = '@FirewallAPI.dll,-28752'

function Test-Listening {
    param([int]$Port)
    @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue).Count -gt 0
}

function Get-RdpState {
    $deny = (Get-ItemProperty -LiteralPath $serverKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
    $listener = Get-ItemProperty -LiteralPath $listenerKey -ErrorAction SilentlyContinue
    $port = if ($listener -and $listener.PortNumber) { [int]$listener.PortNumber } else { 3389 }
    $rules = @(Get-NetFirewallRule -Group $ruleGroup -ErrorAction SilentlyContinue)
    [pscustomobject]@{
        # Without the value Windows does not accept connections.
        Allowed      = ($null -ne $deny -and $deny -eq 0)
        Nla          = [bool]($listener -and $listener.UserAuthentication -eq 1)
        Port         = $port
        Rules        = $rules.Count
        RulesEnabled = @($rules | Where-Object { "$($_.Enabled)" -eq 'True' }).Count
        Listening    = Test-Listening $port
    }
}

function Write-RdpState {
    param($Current)
    Write-Pair 'Remote Desktop' $(if ($Current.Allowed) { 'on' } else { 'off' })
    Write-Pair 'Network Level Authentication' $(if ($Current.Nla) { 'required' } else { 'NOT required' })
    Write-Pair 'Firewall rules' $(if ($Current.Rules -eq 0) { 'none of the Remote Desktop group were found' } else { '{0} of {1} of the Remote Desktop group are enabled' -f $Current.RulesEnabled, $Current.Rules })
    Write-Pair 'Port' ('{0} ({1})' -f $Current.Port, $(if ($Current.Listening) { 'the computer listens on it' } else { 'nothing listens on it' }))
}

# The Home editions of Windows have no Remote Desktop host; their edition names all start with "Core".
$edition = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name EditionID -ErrorAction SilentlyContinue).EditionID
if ("$edition" -match '^Core') {
    Write-Output ('Result: nothing was changed: this is a Home edition of Windows ({0}), which cannot be reached by Remote Desktop.' -f $edition)
    exit 0
}

$wantOn = $State -eq 'On'
$before = Get-RdpState
Write-Output '== Before =='
Write-RdpState $before
Write-Output ''

# A group policy that sets this wins over the computer's own setting.
$policy = Get-ItemProperty -LiteralPath $policyKey -ErrorAction SilentlyContinue
if ($policy -and $null -ne $policy.fDenyTSConnections) {
    $policyOn = $policy.fDenyTSConnections -eq 0
    if ($policyOn -ne $wantOn) {
        Write-Output ('Result: nothing was changed: a group policy turns Remote Desktop {0} on this computer, and the policy wins. Change the policy instead.' -f $(if ($policyOn) { 'on' } else { 'off' }))
        exit 1
    }
    Write-Output ('A group policy also turns Remote Desktop {0} on this computer.' -f $(if ($policyOn) { 'on' } else { 'off' }))
    Write-Output ''
}

$did = @()
$problems = @()
if ($wantOn) {
    # First the stronger sign-in, then the door: never the other way round.
    if (-not $before.Nla -and $PSCmdlet.ShouldProcess('Network Level Authentication for Remote Desktop', 'require')) {
        try {
            Set-ItemProperty -LiteralPath $listenerKey -Name UserAuthentication -Value 1 -Type DWord
            $did += 'Network Level Authentication was made required'
        } catch {
            $problems += 'Network Level Authentication could not be made required: ' + $_.Exception.Message
        }
    }
    if (-not $before.Allowed -and $problems.Count -eq 0 -and $PSCmdlet.ShouldProcess('Remote Desktop connections to this computer', 'allow')) {
        try {
            Set-ItemProperty -LiteralPath $serverKey -Name fDenyTSConnections -Value 0 -Type DWord
            $did += 'Remote Desktop was turned on'
        } catch {
            $problems += 'Remote Desktop could not be turned on: ' + $_.Exception.Message
        }
    }
    if ($before.Rules -gt 0 -and $before.RulesEnabled -lt $before.Rules -and $problems.Count -eq 0 -and $PSCmdlet.ShouldProcess('the firewall rules of the Remote Desktop group', 'enable')) {
        try {
            Enable-NetFirewallRule -Group $ruleGroup -Confirm:$false
            $did += 'its firewall rules were enabled'
        } catch {
            $problems += 'the firewall rules could not be enabled: ' + $_.Exception.Message
        }
    }
} else {
    if ($before.Allowed -and $PSCmdlet.ShouldProcess('Remote Desktop connections to this computer', 'refuse')) {
        try {
            Set-ItemProperty -LiteralPath $serverKey -Name fDenyTSConnections -Value 1 -Type DWord
            $did += 'Remote Desktop was turned off'
        } catch {
            $problems += 'Remote Desktop could not be turned off: ' + $_.Exception.Message
        }
    }
    if ($before.RulesEnabled -gt 0 -and $PSCmdlet.ShouldProcess('the firewall rules of the Remote Desktop group', 'disable')) {
        try {
            Disable-NetFirewallRule -Group $ruleGroup -Confirm:$false
            $did += 'its firewall rules were disabled'
        } catch {
            $problems += 'the firewall rules could not be disabled: ' + $_.Exception.Message
        }
    }
}

if ($WhatIfPreference) {
    $asIs = if ($wantOn) { $before.Allowed -and $before.Nla -and ($before.Rules -eq 0 -or $before.RulesEnabled -eq $before.Rules) } else { -not $before.Allowed -and $before.RulesEnabled -eq 0 }
    if ($asIs) {
        Write-Output ('Result: nothing would change (dry run): Remote Desktop is {0} already.' -f $State.ToLower())
    } else {
        Write-Output ('Result: nothing was changed (dry run); Remote Desktop would be turned {0}, as the lines above say.' -f $State.ToLower())
    }
    exit 0
}

# The service takes the setting within moments: wait for the port to follow.
for ($waited = 0; $waited -lt 15 -and $did.Count -gt 0 -and (Test-Listening $before.Port) -ne $wantOn; $waited++) {
    Start-Sleep -Seconds 1
}
$after = Get-RdpState
Write-Output '== After =='
Write-RdpState $after
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output ('Result: Remote Desktop was NOT fully turned {0}: {1}.' -f $State.ToLower(), ($problems -join '; '))
    exit 1
}
if ($wantOn -and -not $after.Listening) {
    $service = Get-Service -Name TermService -ErrorAction SilentlyContinue
    $serviceText = if ($service) { 'its service (TermService) is {0}, start type {1}' -f "$($service.Status)".ToLower(), "$($service.StartType)".ToLower() } else { 'its service (TermService) was not found' }
    Write-Output ('Result: Remote Desktop is set to on, and yet nothing listens on port {0}: {1}. Connections will not be accepted until it does.' -f $after.Port, $serviceText)
    exit 1
}
if (-not $wantOn -and ($after.Allowed -or $after.Listening)) {
    Write-Output ('Result: Remote Desktop was set to off, and yet the computer still listens on port {0}. Connections may still be accepted.' -f $after.Port)
    exit 1
}
if ($did.Count -eq 0) {
    Write-Output ('Result: nothing was changed: Remote Desktop is {0} already.' -f $State.ToLower())
    exit 0
}
$sentence = if ($did.Count -gt 1) { ($did[0..($did.Count - 2)] -join ', ') + ' and ' + $did[-1] } else { $did[0] }
Write-Output ('Result: {0}{1}.' -f $sentence.Substring(0, 1).ToUpper(), $sentence.Substring(1))
exit 0
