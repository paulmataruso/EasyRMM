# The harness never changes or deletes a service named EasyRMMAgent that was there before it (2026-12-13: a real agent's service was
# marked for deletion by a stand-in's cleanup). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
# Cases run on either backend and need an elevated session (they make a service): without one they are listed as skipped.
# A computer that has a real EasyRMMAgent service is its own proof: the service is the pre-existing one and is only read. A hosted
# runner has none, so a dummy one (a program that is not the stand-in's) is made first and removed at the end, by its own program.

$ErrorActionPreference = 'Stop'

function Get-AgSnapshot {
    $s = Get-GuardService 'EasyRMMAgent'
    if ($null -eq $s) { return $null }
    return ($s.ImagePath + '|' + [string]$s.Start + '|' + [string]$s.DeleteFlag)
}

Case 'a pre-existing EasyRMMAgent service is still there, unchanged, after the stand-in is asked for and removed' 'pure' {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { Write-Host '    (skipped: needs an elevated session)'; return }
    $mine = $false
    $dummyPath = Join-Path $env:SystemRoot 'System32\ping.exe'
    if ($null -eq (Get-GuardService 'EasyRMMAgent')) {
        $null = & sc.exe create EasyRMMAgent binPath= $dummyPath start= demand
        if ($LASTEXITCODE -ne 0) { throw "the dummy pre-existing service could not be made (sc.exe $LASTEXITCODE)" }
        $mine = $true
    }
    try {
        $before = Get-AgSnapshot
        Check-True 'a service is there to protect' ($null -ne $before)
        Check 'the stand-in is refused, with nothing made' (New-GuardStandInAgent) $false
        Check 'nothing changed by the refusal' (Get-AgSnapshot) $before
        Remove-GuardStandInAgent
        Check 'the removal of a stand-in that was never made leaves it' (Get-AgSnapshot) $before
        # even when the run believes it made one, a service that is not the stand-in's program is never deleted
        $script:GuardAgentMade = $true
        Remove-GuardStandInAgent
        $script:GuardAgentMade = $false
        Check 'a service that is not the stand-in is never deleted' (Get-AgSnapshot) $before
        $claim = Get-GuardHyperVClaim
        Check-True 'the Hyper-V runner claim names it' ($claim.Contains('a real EasyRMMAgent service exists'))
    } finally {
        $script:GuardAgentMade = $false
        if ($mine) {
            $now = Get-GuardService 'EasyRMMAgent'
            if ($null -ne $now -and $now.ImagePath.Trim().Trim('"').Equals($dummyPath, [StringComparison]::OrdinalIgnoreCase)) { $null = & sc.exe delete EasyRMMAgent 2>$null }
        }
    }
}

Case 'with no EasyRMMAgent service, the stand-in is made, is the cmd.exe one, and only that is deleted' 'pure' {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { Write-Host '    (skipped: needs an elevated session)'; return }
    if ($null -ne (Get-GuardService 'EasyRMMAgent')) { Write-Host '    (skipped: a real EasyRMMAgent service exists)'; return }
    try {
        Check 'made' (New-GuardStandInAgent) $true
        $s = Get-GuardService 'EasyRMMAgent'
        Check-True 'it is there' ($null -ne $s)
        $got = $s.ImagePath.Trim().Trim('"').ToLowerInvariant()
        $want = (Get-GuardStandInPath).ToLowerInvariant()
        Check 'it is the stand-in program' $got $want
        Remove-GuardStandInAgent
        # deletion is marked at once and done when the last handle closes: either way the service is no longer usable
        $gone = $false
        for ($i = 0; $i -lt 20 -and -not $gone; $i++) {
            $x = Get-GuardService 'EasyRMMAgent'
            if ($null -eq $x -or $null -ne $x.DeleteFlag) { $gone = $true } else { Start-Sleep -Milliseconds 250 }
        }
        Check-True 'the stand-in is gone' $gone
    } finally {
        Remove-GuardStandInAgent
    }
}
