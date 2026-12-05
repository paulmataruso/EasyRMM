# EasyRMM maintenance action (feature 11, slice 3), run by the EasyRMM agent
# as LocalSystem. Arguments: restart, shutdown, service_start, service_stop or
# service_restart; for the service actions, the service's name. The EasyRMM
# server accepts only plain names, and they are never part of this script's
# text. A restart or shutdown starts one minute from now, so that the run can
# report before the computer goes down.
$ErrorActionPreference = 'Stop'

# A Hyper-V operation runs, or stopped half-way, on this computer (ADR-0099 section 1b.4): a restart now could damage a virtual machine.
# Its hold is in the registry, written by the operation before it began. By this computer's own clock a hold is live while the
# operation is under its ceiling and has not stalled; a hold that cannot be read counts as live. No hold at all is not a hold.
function Test-HyperVHold {
    try {
        $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $holds = $root.OpenSubKey('SOFTWARE\EasyRMM\HyperV\Hold')
        if ($null -eq $holds) { return $false }
        $now = [datetime]::UtcNow
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        foreach ($id in $holds.GetSubKeyNames()) {
            $live = $true
            try {
                $h = ConvertFrom-Json -InputObject ([string]($holds.OpenSubKey($id).GetValue('hold')))
                $started = [datetime]::Parse([string]$h.startedAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                $last = [datetime]::Parse([string]$h.lastProgressAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                $live = ((($now - $started).TotalSeconds -lt [double]$h.ceilingSeconds) -and (($now - $last).TotalSeconds -lt [double]$h.stalledLimitSeconds))
            } catch { $live = $true }
            if ($live) { return $true }
        }
    } catch { return $true }
    return $false
}
# A restart, a shutdown, and a stop or restart of one of the five services Hyper-V depends on wait for a Hyper-V operation (exit 3).
function Stop-IfHeld {
    if (Test-HyperVHold) {
        Write-Output 'Held by a Hyper-V operation; not run. A virtual machine operation is running or stopped half-way on this computer.'
        exit 3
    }
}
$action = $args[0]
$name = if ($args.Count -gt 1) { $args[1] } else { '' }
switch ($action) {
    'restart' {
        Stop-IfHeld
        Write-Output 'Restarting in one minute.'
        & "$env:SystemRoot\System32\shutdown.exe" /r /t 60 /d p:4:1 /c 'EasyRMM scheduled restart'
        exit $LASTEXITCODE
    }
    'shutdown' {
        Stop-IfHeld
        Write-Output 'Shutting down in one minute.'
        & "$env:SystemRoot\System32\shutdown.exe" /s /t 60 /d p:4:1 /c 'EasyRMM scheduled shutdown'
        exit $LASTEXITCODE
    }
    { $_ -in 'service_start', 'service_stop', 'service_restart' } {
        if (-not $name) { Write-Output 'Name the service.'; exit 2 }
        if ($action -ne 'service_start' -and @('vmms', 'vmcompute', 'clussvc', 'bits', 'winmgmt') -contains $name.Trim().ToLowerInvariant()) { Stop-IfHeld }
        $svc = Get-Service -Name $name -ErrorAction Stop
        switch ($action) {
            'service_start' { if ($svc.Status -ne 'Running') { Start-Service -Name $name } }
            'service_stop' { if ($svc.Status -ne 'Stopped') { Stop-Service -Name $name -Force } }
            'service_restart' { Restart-Service -Name $name -Force }
        }
        $svc.Refresh()
        Write-Output "$name is $($svc.Status)."
        if ($action -ne 'service_stop' -and $svc.Status -ne 'Running') { exit 1 }
        exit 0
    }
    default { Write-Output "Unknown action: $action"; exit 2 }
}
