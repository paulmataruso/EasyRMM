<#
.SYNOPSIS
Shows each volume's shadow copies, the space they take and may take, the restore points, and whether System Protection is on.

.DESCRIPTION
EasyRMM built-in script win.disk.shadow-copies. Read-only.
Windows' management service is asked on a second thread, and the script waits for each answer only so long: when no
answer comes (the service can hang on a disk that stopped responding), the run says so and fails within a few minutes
instead of waiting for its whole timeout.
Exit code 0: the shadow copies and restore points were listed. Exit code 1: Windows did not answer or could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return '{0:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f ($Bytes / 1MB)
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# A second place to run the questions in, so that a question that hangs does not hold the script.
$askSeconds = 60
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()

function Invoke-Ask {
    # Runs one cmdlet on the second thread and waits no longer than $askSeconds. No answer in time ends the run (the
    # question stays behind and ends with the script). A failed question is an empty answer, unless it is Required.
    param([string]$Command, [hashtable]$Parameters, [switch]$Required)
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $askSeconds)) {
        Write-Output ('Result: Windows did not answer in {0} seconds when asked for {1}, so the shadow copies could not be listed. A disk may have stopped responding.' -f $askSeconds, $Parameters.ClassName)
        exit 1
    }
    try {
        return @($shell.EndInvoke($pending))
    } catch {
        if ($Required) {
            $inner = $_.Exception
            while ($inner.InnerException) { $inner = $inner.InnerException }
            Write-Output ('Result: Windows could not be asked for {0}: {1}' -f $Parameters.ClassName, (([string]$inner.Message) -split "\r?\n")[0].Trim())
            exit 1
        }
        return @()
    } finally {
        $shell.Dispose()
    }
}

# Shadow copies name their volume as \\?\Volume{...}\: this gives the drive letter, or the label where it has none.
$volumeNames = @{}
$volumeSizes = @{}
foreach ($volume in @(Invoke-Ask 'Get-CimInstance' @{ ClassName = 'Win32_Volume' })) {
    $name = if ($volume.DriveLetter) { [string]$volume.DriveLetter } elseif ($volume.Label) { '({0})' -f $volume.Label } else { '(no letter)' }
    $volumeNames[[string]$volume.DeviceID] = $name
    $volumeSizes[[string]$volume.DeviceID] = [double]$volume.Capacity
}
function Get-VolumeName {
    param([string]$DeviceId)
    if ($volumeNames.ContainsKey($DeviceId)) { return $volumeNames[$DeviceId] }
    return $DeviceId
}

Write-Output '== Shadow copies =='
$copies = @(Invoke-Ask 'Get-CimInstance' @{ ClassName = 'Win32_ShadowCopy' })
if ($copies.Count -eq 0) {
    Write-Output 'None on any volume.'
} else {
    $rows = @($copies | Group-Object -Property VolumeName | ForEach-Object {
            $dates = @($_.Group | ForEach-Object { $_.InstallDate } | Where-Object { $_ } | Sort-Object)
            [pscustomobject]@{
                Volume = Get-VolumeName ([string]$_.Name)
                Copies = $_.Count
                Newest = if ($dates.Count -gt 0) { $dates[-1].ToString('yyyy-MM-dd HH:mm') } else { '' }
                Oldest = if ($dates.Count -gt 0) { $dates[0].ToString('yyyy-MM-dd HH:mm') } else { '' }
            }
        } | Sort-Object -Property Volume)
    Write-Table $rows
}
Write-Output ''

Write-Output '== Space for shadow copies =='
# One entry for each volume that has, or had, shadow copies: where they are kept and how much room they may take.
$stores = @(Invoke-Ask 'Get-CimInstance' @{ ClassName = 'Win32_ShadowStorage' })
[double]$usedTotal = 0
if ($stores.Count -eq 0) {
    Write-Output 'No volume has space set aside for shadow copies.'
} else {
    $rows = @(foreach ($store in $stores) {
            $source = [string]$store.Volume.DeviceID
            $usedTotal += [double]$store.UsedSpace
            # Windows writes "no limit" as the largest number there is.
            $maximum = if ([double]$store.MaxSpace -ge 9e18) {
                'no limit'
            } elseif ($volumeSizes[$source] -gt 0) {
                '{0} ({1:N0}% of the volume)' -f (Format-Size $store.MaxSpace), (100 * [double]$store.MaxSpace / $volumeSizes[$source])
            } else {
                Format-Size $store.MaxSpace
            }
            [pscustomobject]@{
                'For volume' = Get-VolumeName $source
                'Kept on'    = Get-VolumeName ([string]$store.DiffVolume.DeviceID)
                Used         = Format-Size $store.UsedSpace
                Allocated    = Format-Size $store.AllocatedSpace
                'May take'   = $maximum
            }
        })
    Write-Table ($rows | Sort-Object -Property 'For volume')
}
Write-Output ''

Write-Output '== System Protection and restore points =='
$os = @(Invoke-Ask 'Get-CimInstance' @{ ClassName = 'Win32_OperatingSystem' } -Required)[0]
$protection = ''
$newest = $null
$points = @()
if ($os.ProductType -ne 1) {
    Write-Output 'This is Windows Server, which has no System Restore.'
    $protection = 'not part of Windows Server'
} else {
    $settings = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -ErrorAction SilentlyContinue
    $policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore' -ErrorAction SilentlyContinue
    # Windows lists the volumes System Protection is on for here, as \\?\Volume{...}\:(C:).
    $clients = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SPP\Clients' -ErrorAction SilentlyContinue
    $protected = @()
    if ($clients) {
        $protected = @(@($clients.'{09F7EDC5-294E-4180-AF6A-FB0E6A0E9513}') | Where-Object { $_ } | ForEach-Object {
                if ($_ -match '\(([A-Za-z]:)\)') { $Matches[1] } else { Get-VolumeName (($_ -split ':\(')[0]) }
            })
    }
    if ($policy -and $policy.DisableSR -eq 1) {
        $protection = 'off, by policy'
    } elseif ($protected.Count -gt 0 -and $settings -and $settings.RPSessionInterval -eq 1) {
        $protection = 'on for ' + ($protected -join ', ')
    } else {
        $protection = 'off'
    }
    Write-Pair 'System Protection' $protection

    $points = @(Invoke-Ask 'Get-CimInstance' @{ Namespace = 'root/default'; ClassName = 'SystemRestore' } | Sort-Object -Property SequenceNumber -Descending)
    Write-Pair 'Restore points' $points.Count
    if ($points.Count -gt 0) {
        $kinds = @{ 0 = 'Software installed'; 1 = 'Software removed'; 6 = 'Restore'; 7 = 'System checkpoint'; 10 = 'Driver installed'; 12 = 'Settings changed'; 13 = 'Cancelled'; 18 = 'Windows Update' }
        $rows = @($points | Select-Object -First 15 | ForEach-Object {
                $created = $null
                try { $created = [System.Management.ManagementDateTimeConverter]::ToDateTime([string]$_.CreationTime) } catch { $created = $null }
                if ($created -and (-not $newest -or $created -gt $newest)) { $newest = $created }
                $kind = if ($kinds.ContainsKey([int]$_.RestorePointType)) { $kinds[[int]$_.RestorePointType] } else { 'Type {0}' -f $_.RestorePointType }
                [pscustomobject]@{
                    Number      = $_.SequenceNumber
                    Created     = if ($created) { $created.ToString('yyyy-MM-dd HH:mm') } else { [string]$_.CreationTime }
                    Kind        = $kind
                    Description = [string]$_.Description
                }
            })
        Write-Output ''
        Write-Table $rows
        if ($points.Count -gt $rows.Count) { Write-Output ('... and {0} older ones.' -f ($points.Count - $rows.Count)) }
    }
}
Write-Output ''

$copyText = if ($copies.Count -eq 0) { 'no shadow copies' } else { 'shadow copies: {0}, using {1}' -f $copies.Count, (Format-Size $usedTotal) }
if ($os.ProductType -ne 1) {
    Write-Output ('Result: {0}.' -f $copyText)
} elseif ($newest) {
    Write-Output ('Result: {0}; System Protection is {1}; restore points: {2}, the newest from {3}.' -f $copyText, $protection, $points.Count, $newest.ToString('yyyy-MM-dd HH:mm'))
} else {
    Write-Output ('Result: {0}; System Protection is {1}; restore points: {2}.' -f $copyText, $protection, $points.Count)
}
exit 0
