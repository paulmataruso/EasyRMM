<#
.SYNOPSIS
Lists the enabled firewall rules that let inbound connections in, by default without Windows' built-in ones.

.DESCRIPTION
EasyRMM built-in script win.security.firewall-inbound-rules. Read-only.
Exit code 0 always, unless Windows Firewall cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$IncludeBuiltIn
)

$ErrorActionPreference = 'Stop'

$maxRows = 200

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Shortens a text that would make the table too wide; a path keeps its end, where the program's name is.
function Limit-Text {
    param([string]$Text, [int]$Length, [switch]$KeepEnd)
    if ($Text.Length -le $Length) { return $Text }
    if ($KeepEnd) { return '...' + $Text.Substring($Text.Length - $Length + 3) }
    $Text.Substring(0, $Length - 3) + '...'
}

# The filters of every rule, by the rule's identifier. Asking each rule for its filters takes a second per rule;
# asking for all filters at once and joining them here takes a few seconds in all.
function Get-FilterMap {
    param($Filters)
    $map = @{}
    foreach ($filter in @($Filters)) { $map[[string]$filter.InstanceID] = $filter }
    $map
}

function Join-Value {
    param($Values, [int]$Length)
    $text = (@($Values | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { "$_" }) -join ', ')
    if ($text -eq '' -or $text -eq 'Any') { return 'any' }
    Limit-Text $text $Length
}

$rules = $null
try {
    # The active store is what is in force: the local rules and those of policy.
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow -Enabled True -ErrorAction Stop)
} catch {
    Write-Output ('Result: Windows Firewall does not answer, so its rules cannot be listed. Windows says: {0}' -f $_.Exception.Message.Trim())
    exit 1
}

# A rule of one of Windows' own groups names its group by a resource ("@FirewallAPI.dll,-28502"); a rule that a
# program or a person added has a plain group name or none.
$added = @($rules | Where-Object { [string]$_.Group -notlike '@*' })
$listed = if ($IncludeBuiltIn) { $rules } else { $added }
$listed = @($listed | Sort-Object -Property DisplayName, Name)

$ports = @{}
$addresses = @{}
$programs = @{}
if ($listed.Count -gt 0) {
    $ports = Get-FilterMap (Get-NetFirewallPortFilter -PolicyStore ActiveStore)
    $addresses = Get-FilterMap (Get-NetFirewallAddressFilter -PolicyStore ActiveStore)
    $programs = Get-FilterMap (Get-NetFirewallApplicationFilter -PolicyStore ActiveStore)
}

$anyAddress = 0
$rows = @($listed | Select-Object -First $maxRows | ForEach-Object {
        $id = [string]$_.InstanceID
        $port = $ports[$id]
        $address = $addresses[$id]
        $program = $programs[$id]
        $remote = if ($null -ne $address) { Join-Value $address.RemoteAddress 40 } else { 'any' }
        if ($remote -eq 'any') { $anyAddress++ }
        $name = if ($_.DisplayName) { [string]$_.DisplayName } else { [string]$_.Name }
        # A rule that Windows made for an app from the Store belongs to the user who has the app (its owner) and lets
        # in that app only, though it names no program.
        $programText = if ($null -ne $program -and $program.Program -and [string]$program.Program -ne 'Any') {
            [string]$program.Program
        } elseif ($_.Owner -or ($null -ne $program -and $program.Package)) {
            'the Store app of this name'
        } else {
            'any'
        }
        $protocol = if ($null -ne $port -and [string]$port.Protocol -ne 'Any') { [string]$port.Protocol } else { 'any' }
        [pscustomobject]@{
            Name               = Limit-Text $name 55
            Profiles           = ([string]$_.Profile).Replace('Any', 'all')
            Program            = Limit-Text $programText 70 -KeepEnd
            Protocol           = $protocol
            # ICMP has no ports.
            'Local port'       = if ($protocol -like 'ICMP*') { '-' } elseif ($null -ne $port) { Join-Value $port.LocalPort 30 } else { 'any' }
            'Remote addresses' = $remote
        }
    })

$title = if ($IncludeBuiltIn) { 'Enabled inbound rules that allow' } else { 'Enabled inbound rules that allow, without those of Windows'' built-in groups' }
Write-Output ('== {0} ==' -f $title)
if ($rows.Count -eq 0) {
    Write-Output 'none'
} else {
    Write-Table $rows
    if ($listed.Count -gt $rows.Count) { Write-Output ('... and {0} more rules.' -f ($listed.Count - $rows.Count)) }
}
Write-Output ''

# Where a profile is off, its rules do not matter: everything is let in.
$off = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction SilentlyContinue | Where-Object { [string]$_.Enabled -ne 'True' } | ForEach-Object { $_.Name })
if ($off.Count -gt 0) {
    Write-Output ('Note: the firewall is OFF in the profile {0}; there every inbound connection is let in, whatever the rules say.' -f ($off -join ', '))
    Write-Output ''
}

$builtIn = $rules.Count - $added.Count
if ($IncludeBuiltIn) {
    Write-Output ('Result: {0} enabled inbound rules allow connections: {1} of Windows'' built-in groups and {2} added ones. {3} of the {4} listed accept any remote address.' -f $rules.Count, $builtIn, $added.Count, $anyAddress, $rows.Count)
} else {
    Write-Output ('Result: {0} enabled inbound rules that allow were added to this computer; {1} of the {2} listed accept any remote address. Windows'' built-in groups have {3} more (-IncludeBuiltIn lists them).' -f $added.Count, $anyAddress, $rows.Count, $builtIn)
}
exit 0
