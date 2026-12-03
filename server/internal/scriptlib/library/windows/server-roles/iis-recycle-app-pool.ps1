<#
.SYNOPSIS
Recycles one application pool of IIS, so that its worker processes are replaced by new ones.

.DESCRIPTION
EasyRMM built-in script win.server.iis-recycle-app-pool. Changes the computer: the named application pool is
recycled, which means that its worker processes finish the requests they have and are replaced by new ones;
what the web application kept in memory, such as sessions, is lost. Nothing else is touched, and no restart is
needed. With -WhatIf it only says what it would do.
Exit code 0: the pool was recycled (or would be); also when IIS is not installed on this computer.
Exit code 1: no pool has that name, the pool is not started, or IIS refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-State {
    # The state of a pool. IIS cannot tell it when its services are stopped, and says so with an error.
    param($Item)
    $state = ''
    try { $state = "$($Item.State)" } catch { $state = '' }
    if ($state -eq '') { return 'unknown' }
    $state.ToLowerInvariant()
}

function Get-Reason {
    param($ErrorRecord)
    $cause = $ErrorRecord.Exception
    while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
    ("$($cause.Message)" -replace '\s+', ' ').Trim()
}

# IIS's own management library, which every installation of IIS has.
$service = Get-Service -Name 'W3SVC' -ErrorAction SilentlyContinue
$library = Join-Path $env:SystemRoot 'System32\inetsrv\Microsoft.Web.Administration.dll'
if ($null -eq $service -or -not (Test-Path -LiteralPath $library -PathType Leaf)) {
    Write-Output 'Result: this computer is not a web server (IIS is not installed), so there is no application pool to recycle.'
    exit 0
}

$manager = $null
try {
    Add-Type -Path $library
    $manager = New-Object Microsoft.Web.Administration.ServerManager
    $pools = @($manager.ApplicationPools | Sort-Object -Property Name)
} catch {
    Write-Output ('Result: the configuration of IIS could not be read: {0}' -f (Get-Reason $_))
    if ($null -ne $manager) { $manager.Dispose() }
    exit 1
}

# The name is only compared with the names of the pools; it is never handed to a program.
$wanted = "$Name".Trim()
$pool = $null
if ($wanted -ne '' -and $wanted.Length -le 64) { $pool = @($pools | Where-Object { $_.Name -eq $wanted }) | Select-Object -First 1 }
if ($null -eq $pool) {
    Write-Output '== Application pools =='
    if ($pools.Count -eq 0) { Write-Output 'None.' } else { Write-Table @($pools | ForEach-Object { [pscustomobject]@{ Pool = $_.Name; State = Get-State $_ } }) }
    Write-Output ''
    if ($wanted -eq '') {
        Write-Output 'Result: nothing was recycled: -Name is required, the name of one of the application pools above.'
    } else {
        Write-Output ('Result: nothing was recycled: no application pool is named "{0}"; the pools are listed above.' -f $wanted)
    }
    $manager.Dispose()
    exit 1
}

$state = Get-State $pool
Write-Output ('Application pool: {0}' -f $pool.Name)
Write-Output ('State:            {0}' -f $state)
if ($state -ne 'started') {
    if ($state -eq 'unknown') {
        Write-Output ('Result: nothing was recycled: IIS cannot tell the state of the application pool "{0}" (is the Windows Process Activation Service running?).' -f $pool.Name)
    } else {
        Write-Output ('Result: nothing was recycled: the application pool "{0}" is {1}; only a started pool can be recycled.' -f $pool.Name, $state)
    }
    $manager.Dispose()
    exit 1
}

$code = 0
if ($PSCmdlet.ShouldProcess(('the application pool "{0}"' -f $pool.Name), 'recycle')) {
    try {
        $null = $pool.Recycle()
        Write-Output ('State now:        {0}' -f (Get-State $pool))
        Write-Output ('Result: the application pool "{0}" was recycled: new worker processes take over, the old ones end when their requests are done.' -f $pool.Name)
    } catch {
        Write-Output ('Result: the application pool "{0}" was NOT recycled: {1}' -f $pool.Name, (Get-Reason $_))
        $code = 1
    }
} else {
    Write-Output ('Result: nothing was changed (dry run): the application pool "{0}" would be recycled.' -f $pool.Name)
}
$manager.Dispose()
exit $code
