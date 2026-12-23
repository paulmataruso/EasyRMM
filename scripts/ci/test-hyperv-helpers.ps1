# Runs the Hyper-V scripts' shared helper functions (server/internal/winmod/hyperv/*/src/lib.txt, as built into every script)
# on the cases in scripts/ci/hyperv-standins/cases, in the PowerShell that runs this file (ADR-0099, section 3.2).
#
# One backend per run. -Backend real uses the computer's own Hyper-V (a hosted Windows runner has it); -Backend standin uses the
# in-memory stand-ins (any Windows computer, with or without Hyper-V, in a fresh PowerShell); auto picks real when the
# Virtual Machine Management service runs. Every result line names the backend that ran it, and a case that needs the other one
# is listed as skipped. See hyperv-standins/harness.ps1 for what the case kinds mean.
#
#   powershell -File scripts/ci/test-hyperv-helpers.ps1 -Backend standin
#   pwsh       -File scripts/ci/test-hyperv-helpers.ps1 -Backend real
#
# -SkipCase names the case files to leave out (a comma-separated list) (the self-test leaves out install.ps1 in the mutant runs: it tests no hvlib code and uses the
# machine's one Task Scheduler, which a second process registering and removing tasks at the same moment makes unreliable to read).
# -Lib runs the cases against another copy of hvlib's lib.txt (the self-test uses it to prove a broken helper is caught).
param(
    [ValidateSet('auto', 'real', 'standin')][string]$Backend = 'auto',
    [string]$Lib = '',
    [string]$CaseFilter = '*',
    [string]$SkipCase = ''
)

$ErrorActionPreference = 'Stop'
$here = Join-Path $PSScriptRoot 'hyperv-standins'
. (Join-Path $here 'harness.ps1')
$script:HvLibOverride = $Lib

Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)); requested backend $Backend"
$failedRun = $false
try {
    $null = Initialize-HvBackend $Backend
    Assert-HvBackend
    $n = Use-HvLib 'hvlib'
    Write-Host "$n hvlib functions loaded$(if ($Lib) { " from $Lib" })"
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $here 'cases') -Filter $CaseFilter -File | Where-Object { $_.Extension -eq '.ps1' -and @($SkipCase -split ',') -notcontains $_.Name } | Sort-Object Name)) {
        Write-Host "--- $($f.Name)"
        . $f.FullName
    }
} catch {
    Write-Host "the run stopped: $($_.Exception.Message)"
    $failedRun = $true
} finally {
    if ($script:HvClean) { Remove-HvRunnerWorld }
    $left = @(Remove-HvReal)
    foreach ($x in $left) { Write-Host "LEFT BEHIND: $x"; $failedRun = $true }
    Remove-HvWork
}

$c = $script:HvCounts
Write-Host "backend $($script:HvBackend): $($c.pass) passed, $($c.fail) failed, $($c.skip) skipped"
if ($c.pass + $c.fail -lt 1) { Write-Host 'no case ran'; $failedRun = $true }
if ($failedRun -or $c.fail -gt 0) { exit 1 }
exit 0
