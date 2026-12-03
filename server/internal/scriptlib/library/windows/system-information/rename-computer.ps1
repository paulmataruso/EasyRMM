<#
.SYNOPSIS
Renames a computer that is not in an Active Directory domain; the new name takes effect at the next restart.

.DESCRIPTION
EasyRMM built-in script win.system.rename-computer. Changes the computer: its name, from the next restart on.
It does not restart the computer. A domain member is refused: that one is renamed with an account of the domain.
With -WhatIf it only says what it would do.
Exit code 0: the computer was renamed (or would be), or has the name already. Exit code 1: the name is not allowed,
the computer is in a domain, or Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$NewName
)

$ErrorActionPreference = 'Stop'
# -WhatIf would also apply to the loading of the module, and print its set-up.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    $WhatIfPreference = $true
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-20} {1}' -f ($Name + ':'), $Value)
}

function Exit-Unchanged {
    param([string]$Why)
    Write-Output ('Result: nothing was changed: {0}' -f $Why)
    exit 1
}

# The name is checked before anything else is looked at: letters, digits and hyphens, as DNS and NetBIOS both allow.
$name = "$NewName".Trim()
if (-not $name) { Exit-Unchanged 'no new name was given (-NewName).' }
if ($name -notmatch '^[A-Za-z0-9-]+$') { Exit-Unchanged 'a computer name has only the letters A to Z, digits and hyphens.' }
if ($name.Length -gt 15) { Exit-Unchanged ('the name {0} has {1} characters; a computer name has at most 15.' -f $name, $name.Length) }
if ($name -match '^[0-9]+$') { Exit-Unchanged 'a computer name cannot be digits only.' }
if ($name.StartsWith('-') -or $name.EndsWith('-')) { Exit-Unchanged 'a computer name cannot start or end with a hyphen.' }

$computer = Get-CimInstance -ClassName Win32_ComputerSystem
$names = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName'
$current = "$((Get-ItemProperty -LiteralPath (Join-Path $names 'ActiveComputerName')).ComputerName)"
$waiting = "$((Get-ItemProperty -LiteralPath (Join-Path $names 'ComputerName')).ComputerName)"

Write-Pair 'Name now' $current
if ($waiting -ne $current) { Write-Pair 'Name after restart' ('{0} (an earlier rename waits for the restart)' -f $waiting) }
Write-Pair 'New name' $name
Write-Output ''

if ($computer.PartOfDomain) {
    Exit-Unchanged ('this computer is a member of the domain {0}. Rename it with an account of the domain, so that its account in the directory is renamed with it.' -f $computer.Domain)
}
if ($name -eq $waiting) {
    if ($waiting -eq $current) {
        Write-Output ('Result: nothing was changed: the computer is named {0} already.' -f $current)
    } else {
        Write-Output ('Result: nothing was changed: the computer is set to become {0} at the next restart already.' -f $waiting)
    }
    exit 0
}
if ($name -eq $current) {
    # Windows does not take a rename to the name it runs with, even to undo one that waits.
    Exit-Unchanged ('the computer runs as {0} and a rename to {1} waits for a restart. Windows cannot take that back before the restart: restart, then rename.' -f $current, $waiting)
}

if ($PSCmdlet.ShouldProcess($current, ('rename to {0}' -f $name))) {
    try {
        Rename-Computer -NewName $name -Force -WarningAction SilentlyContinue
    } catch {
        Exit-Unchanged ('Windows refused the name {0}: {1}' -f $name, ("$($_.Exception.Message)" -replace '[^\x20-\x7E]', '?'))
    }
    $set = "$((Get-ItemProperty -LiteralPath (Join-Path $names 'ComputerName')).ComputerName)"
    if ($set -ne $name) {
        Write-Output ('Result: Windows took the rename without an error, but the name that waits for the restart is {0}, not {1}.' -f $set, $name)
        exit 1
    }
    Write-Output ('Result: the computer is renamed to {0} from its next restart on; until then it is still {1}. This script does not restart it.' -f $name, $current)
} else {
    Write-Output ('Result: nothing was changed (dry run): the computer would be renamed from {0} to {1} at its next restart.' -f $current, $name)
}
exit 0
