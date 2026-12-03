<#
.SYNOPSIS
Resets Windows Update's components: sets its download store and its catalog store aside, so that Windows builds them anew.

.DESCRIPTION
EasyRMM built-in script win.repair.reset-windows-update. Changes the computer: the Windows Update services are
stopped, the folders SoftwareDistribution and catroot2 are set aside under a dated name (what an earlier run of this
script set aside is deleted), and the services that were running are started again, whatever happens. Windows then
builds both folders anew. The updates that are installed stay installed; the update history view starts empty, and
the next search for updates takes longer. No update is installed or removed and no restart is made. It refuses
while Windows waits for a restart. With -WhatIf it only says what it would do.
Exit code 0: the stores were set aside (or would be). Exit code 1: Windows waits for a restart, or a store could not
be set aside.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# File attributes as Windows numbers them.
$readOnlyBit = 0x1
$folderBit = 0x10
$reparseBit = 0x400

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f [math]::Ceiling($Bytes / 1KB)
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# The size of what a folder holds. Links are not followed.
function Measure-Folder {
    param([string]$Folder)
    [long]$bytes = 0
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Folder)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                $attributes = [int]$entry.Attributes
                if (-not ($attributes -band $reparseBit)) {
                    if ($attributes -band $folderBit) { $stack.Push($entry.FullName) } else { $bytes += $entry.Length }
                }
            }
        } catch {
            # What cannot be read is not counted.
            $null = $_
        }
    }
    return $bytes
}

# Deletes a folder with all that is in it. A link in it is removed as the link it is and never entered. Returns
# whether the folder is gone.
function Remove-Folder {
    param([string]$Folder)
    $visited = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Folder)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            if (([int][System.IO.File]::GetAttributes($current)) -band $reparseBit) {
                [System.IO.Directory]::Delete($current, $false)
                continue
            }
            $visited.Add($current)
            foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                $attributes = [int]$entry.Attributes
                try {
                    if (-not ($attributes -band $folderBit)) {
                        if ($attributes -band $readOnlyBit) { [System.IO.File]::SetAttributes($entry.FullName, [System.IO.FileAttributes]::Normal) }
                        [System.IO.File]::Delete($entry.FullName)
                    } elseif ($attributes -band $reparseBit) {
                        [System.IO.Directory]::Delete($entry.FullName, $false)
                    } else {
                        $stack.Push($entry.FullName)
                    }
                } catch {
                    $null = $_
                }
            }
        } catch {
            $null = $_
        }
    }
    # A folder is listed after the folder it is in, so the list backwards is the bottom first.
    for ($i = $visited.Count - 1; $i -ge 0; $i--) {
        try {
            [System.IO.File]::SetAttributes($visited[$i], [System.IO.FileAttributes]::Normal)
            [System.IO.Directory]::Delete($visited[$i], $false)
        } catch {
            $null = $_
        }
    }
    return (-not [System.IO.Directory]::Exists($Folder))
}

# The two stores: where Windows Update keeps what it downloaded and what it knows of updates, and where Windows
# keeps the catalogs it checks signatures against. Each is held open by a service.
$stores = @(
    [pscustomobject]@{ Name = 'download store'; Folder = (Join-Path $env:SystemRoot 'SoftwareDistribution') },
    [pscustomobject]@{ Name = 'catalog store'; Folder = (Join-Path $env:SystemRoot 'System32\catroot2') }
)
# Stopped in this order, started again in the opposite one. The Update Orchestrator would otherwise start Windows
# Update again at once; the Cryptographic Services hold the catalog store.
$serviceNames = 'UsoSvc', 'wuauserv', 'BITS', 'CryptSvc'
$mark = '.easyrmm-'
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')

# Windows must not be in the middle of installing: what waits for a restart needs these stores to finish.
$servicing = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
$waiting = @()
if (Test-Path -LiteralPath (Join-Path $servicing 'RebootPending')) { $waiting += 'the servicing of Windows components' }
if (Test-Path -LiteralPath (Join-Path $servicing 'PackagesPending')) { $waiting += 'packages being installed' }
if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $waiting += 'Windows Update' }

Write-Output '== Before =='
$running = New-Object 'System.Collections.Generic.List[string]'
foreach ($name in $serviceNames) {
    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $service) { continue }
    Write-Pair ('Service ' + $name) ('{0}, start type {1}' -f $service.Status, $service.StartType)
    if ([string]$service.Status -ne 'Stopped') { $running.Add($name) }
}
foreach ($store in $stores) {
    $text = if ([System.IO.Directory]::Exists($store.Folder)) { '{0}, {1}' -f $store.Folder, (Format-Size (Measure-Folder $store.Folder)) } else { '{0}, which does not exist' -f $store.Folder }
    Write-Pair ('The ' + $store.Name) $text
}
# What an earlier run of this script set aside.
$earlier = @(foreach ($store in $stores) {
        $parent = Split-Path -Path $store.Folder -Parent
        $leaf = Split-Path -Path $store.Folder -Leaf
        [System.IO.Directory]::GetDirectories($parent, ($leaf + $mark + '*'))
    })
foreach ($folder in $earlier) { Write-Pair 'Set aside earlier' ('{0}, {1}' -f $folder, (Format-Size (Measure-Folder $folder))) }
Write-Pair 'Waits for restart' $(if ($waiting.Count -gt 0) { $waiting -join ', ' } else { 'no' })
Write-Output ''

if ($waiting.Count -gt 0) {
    Write-Output ('Result: nothing was changed: Windows waits for a restart to finish ({0}). Restart the computer, then run this again.' -f ($waiting -join ', '))
    exit 1
}

$plan = 'stop {0}; set SoftwareDistribution and catroot2 aside as *{1}{2}; delete {3} folders set aside earlier; start the services again' -f $(if ($running.Count -gt 0) { $running -join ', ' } else { 'no service (none is running)' }), $mark, $stamp, $earlier.Count
if (-not $PSCmdlet.ShouldProcess('Windows Update', $plan)) {
    Write-Output ('Result: nothing was changed (dry run). It would {0}.' -f $plan)
    exit 0
}

$setAside = New-Object 'System.Collections.Generic.List[string]'
$failures = New-Object 'System.Collections.Generic.List[string]'
$dependents = New-Object 'System.Collections.Generic.List[string]'
try {
    foreach ($name in $running) {
        # A service that depends on one of these and runs is stopped with it, and started again afterwards.
        foreach ($dependent in @((Get-Service -Name $name).DependentServices | Where-Object { [string]$_.Status -ne 'Stopped' })) {
            if (-not $dependents.Contains($dependent.Name) -and -not $running.Contains($dependent.Name)) { $dependents.Add($dependent.Name) }
        }
        try {
            Stop-Service -Name $name -Force -ErrorAction Stop
            (Get-Service -Name $name).WaitForStatus('Stopped', [timespan]::FromSeconds(60))
        } catch {
            # Tried all the same: the folder shows whether it is free.
            Write-Output ('The service {0} did not stop: {1}' -f $name, (([string]$_.Exception.Message) -split "\r?\n")[0].Trim())
        }
    }
    foreach ($store in $stores) {
        if (-not [System.IO.Directory]::Exists($store.Folder)) { continue }
        $target = $store.Folder + $mark + $stamp
        $moved = $false
        $reason = ''
        # A service that has just been stopped lets go of its folder a moment later, and Windows starts some of
        # them again on its own: tried a few times, with the services stopped again in between.
        foreach ($attempt in 1..6) {
            try {
                [System.IO.Directory]::Move($store.Folder, $target)
                $moved = $true
                break
            } catch {
                $reason = (([string]$_.Exception.Message) -split "\r?\n")[0].Trim()
                Start-Sleep -Seconds 3
                foreach ($name in $running) { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue }
            }
        }
        if ($moved) { $setAside.Add($target) } else { $failures.Add(('the {0} could not be set aside: {1}' -f $store.Name, $reason)) }
    }
} finally {
    # Whatever happened: what was running runs again, the last one stopped first, then what depends on them.
    $restart = @($running)
    [array]::Reverse($restart)
    $restart += @($dependents)
    foreach ($name in $restart) {
        try {
            if ([string](Get-Service -Name $name).Status -ne 'Running') { Start-Service -Name $name -ErrorAction Stop }
        } catch {
            $failures.Add(('the service {0} could not be started again: {1}' -f $name, (([string]$_.Exception.Message) -split "\r?\n")[0].Trim()))
        }
    }
}

# Only now, with the new set-aside in place, what earlier runs kept is deleted.
$deleted = 0
if ($failures.Count -eq 0) {
    foreach ($folder in $earlier) {
        if (Remove-Folder $folder) { $deleted++ } else { Write-Output ('Could not delete all of {0}; it is left.' -f $folder) }
    }
}

Write-Output '== After =='
foreach ($name in $serviceNames) {
    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($service) { Write-Pair ('Service ' + $name) $service.Status }
}
foreach ($folder in $setAside) { Write-Pair 'Set aside' ('{0}, {1}' -f $folder, (Format-Size (Measure-Folder $folder))) }
Write-Pair 'Deleted' ('{0} of {1} folders set aside by earlier runs' -f $deleted, $earlier.Count)
foreach ($failure in $failures) { Write-Pair 'Problem' $failure }
Write-Output ''
Write-Output 'Windows builds both stores anew by itself. The updates that are installed stay installed; the update'
Write-Output 'history view starts empty, and the next search for updates takes longer than usual. The folders set'
Write-Output 'aside can be deleted once updates work again; the next run of this script deletes them.'
Write-Output ''

if ($failures.Count -gt 0) {
    Write-Output ('Result: Windows Update was not fully reset: {0}.' -f ($failures -join '; '))
    exit 1
}
if ($setAside.Count -eq 0) {
    Write-Output 'Result: there was nothing to set aside: neither store exists. Windows builds them when it next looks for updates.'
    exit 0
}
Write-Output ('Result: Windows Update was reset: {0} stores set aside, and the services that were running are running again. The update history view starts empty.' -f $setAside.Count)
exit 0
