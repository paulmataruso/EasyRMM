# What a CI script must not touch when it runs on a real computer (a test host with a real EasyRMM agent), shared by the proofs that
# make a service, a registry key, a folder or a scheduled task of the product's own names. A proof records what existed BEFORE, never
# changes or removes any of it, removes only what it made itself, and skips with a clear line when its stand-in would collide.
# Dot-sourced by hyperv-standins/harness.ps1 and the other proofs that make EasyRMM keys and folders.
$script:GuardAgentMade = $false

function Get-GuardService([string]$Name) {
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $Name
    if (-not (Test-Path -LiteralPath $k)) { return $null }
    $p = Get-ItemProperty -LiteralPath $k
    $img = ''
    if ($null -ne $p.PSObject.Properties['ImagePath']) { $img = [string]$p.ImagePath }
    $start = $null
    if ($null -ne $p.PSObject.Properties['Start']) { $start = $p.Start }
    $del = $null
    if ($null -ne $p.PSObject.Properties['DeleteFlag']) { $del = $p.DeleteFlag }
    return [pscustomobject]@{ Name = $Name; ImagePath = $img; Start = $start; DeleteFlag = $del }
}
function Get-GuardStandInPath { return (Join-Path $env:SystemRoot 'System32\cmd.exe') }
# Reasons a proof must not run its stand-in world: '' when nothing the proof would make exists yet.
#   -Keys    registry keys under HKLM (e.g. 'SOFTWARE\EasyRMM\HyperV')
#   -Folders folders under Program Files (e.g. 'EasyRMM\HyperV')
#   -Tasks   scheduled task name wildcards (e.g. 'EasyRMM Hyper-V *')
#   -Agent   also the EasyRMMAgent service
function Get-GuardClaim([string[]]$Keys = @(), [string[]]$Folders = @(), [string[]]$Tasks = @(), [switch]$Agent) {
    $why = New-Object System.Collections.Generic.List[string]
    if ($Agent -and $null -ne (Get-GuardService 'EasyRMMAgent')) { $why.Add('a real EasyRMMAgent service exists') }
    foreach ($k in $Keys) { if (Test-Path -LiteralPath ('HKLM:\' + $k)) { $why.Add("the registry key HKLM\$k exists") } }
    foreach ($f in $Folders) { if (Test-Path -LiteralPath (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) $f)) { $why.Add("the folder Program Files\$f exists") } }
    foreach ($t in $Tasks) {
        if (@(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like $t }).Count -gt 0) { $why.Add("a scheduled task '$t' exists") }
    }
    return ($why.ToArray() -join '; ')
}
# The claim of the Hyper-V runner's world: the agent service, the journal key, the runner's folder and its tasks.
function Get-GuardHyperVClaim {
    return (Get-GuardClaim -Agent -Keys @('SOFTWARE\EasyRMM\HyperV') -Folders @('EasyRMM\HyperV') -Tasks @('EasyRMM Hyper-V *'))
}
# Makes the stand-in agent service (a service named EasyRMMAgent whose program is cmd.exe, never started). Returns $false, and
# changes nothing, when any service of that name exists or the creation fails.
function New-GuardStandInAgent {
    if ($null -ne (Get-GuardService 'EasyRMMAgent')) { Write-Host '    skipped: a real EasyRMMAgent service exists'; return $false }
    $null = & sc.exe create EasyRMMAgent binPath= (Get-GuardStandInPath) start= demand
    if ($LASTEXITCODE -ne 0) { Write-Host "    skipped: the stand-in EasyRMMAgent service could not be made (sc.exe $LASTEXITCODE)"; return $false }
    $script:GuardAgentMade = $true
    return $true
}
# Deletes the stand-in agent service, only when this run made it and it is still the stand-in (its program is the stand-in's cmd.exe).
function Remove-GuardStandInAgent {
    if (-not $script:GuardAgentMade) { return }
    $svc = Get-GuardService 'EasyRMMAgent'
    if ($null -eq $svc) { $script:GuardAgentMade = $false; return }
    $path = $svc.ImagePath.Trim().Trim('"')
    if (-not $path.Equals((Get-GuardStandInPath), [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host "    not removed: the EasyRMMAgent service is not the stand-in ($($svc.ImagePath))"
        return
    }
    $null = & sc.exe delete EasyRMMAgent 2>$null
    $script:GuardAgentMade = $false
}
