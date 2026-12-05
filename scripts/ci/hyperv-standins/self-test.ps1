# Self-test of the Hyper-V helper harness (ADR-0099, section 3.2): proves the harness itself still catches what it is for, so a
# harness that stopped checking fails CI instead of passing.
#
#   1. The stand-ins are what Hyper-V\Get-VM resolves to, and when they go away (a real cmdlet answering in their place, or
#      none) the backend check refuses to go on.
#   2. The cases pass on the helpers as they are, and fail on each of several deliberately broken copies of hvlib's lib.txt:
#      a changed refusal code, a lookup that stops going by ID, a changed reserve, a cursor that repeats a row, a disk chain
#      that forgets who owns a parent, an enum text that loses its word breaks.
#
# Run it in Windows PowerShell 5.1 and in 7, in a fresh process, like the harness:
#   powershell -File scripts/ci/hyperv-standins/self-test.ps1
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $here))
$exe = (Get-Process -Id $PID).Path
$entry = Join-Path (Split-Path -Parent $here) 'test-hyperv-helpers.ps1'
$lib = Join-Path $repo 'server/internal/winmod/hyperv/hvlib/src/lib.txt'
$failed = 0
function Fail([string]$m) { Write-Host "SELF-TEST FAIL: $m"; $script:failed++ }

# 1. the backend check
. (Join-Path $here 'harness.ps1')
$null = Initialize-HvBackend 'standin'
try { Assert-HvBackend; Write-Host 'ok   the stand-ins are what Hyper-V\Get-VM resolves to' } catch { Fail "the stand-ins did not resolve: $($_.Exception.Message)" }
Remove-Module -Name 'Hyper-V' -Force
$caught = $false
try { Assert-HvBackend } catch { $caught = $true; Write-Host "ok   without the stand-ins the check refuses: $($_.Exception.Message)" }
if (-not $caught) { Fail 'the backend check passed with the stand-in module removed' }
Remove-HvWork

# 2. the cases against the real helpers and against broken ones
function Invoke-Cases([string]$LibPath) {
    $argv = @('-NoProfile', '-NonInteractive', '-File', $entry, '-Backend', 'standin')
    if ($LibPath) { $argv += @('-Lib', $LibPath) }
    $out = & $exe @argv 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Out = $out }
}
$base = Invoke-Cases ''
if ($base.Exit -ne 0) { Fail "the cases fail on the helpers as they are:`n$($base.Out)" } else { Write-Host 'ok   the cases pass on the helpers as they are' }

$baseFails = @([regex]::Matches($base.Out, '(?m)^FAIL .*$') | ForEach-Object { $_.Value })
$text = Get-Content -LiteralPath $lib -Raw
$mutations = [ordered]@{
    'a changed refusal code'          = @("32774 { Stop-With 'vm_busy'", "32774 { Stop-With 'vm_state'")
    'a lookup that stops going by ID' = @('$found = @(Hyper-V\Get-VM -Id $g -ErrorAction SilentlyContinue)', '$found = @(Hyper-V\Get-VM -ErrorAction SilentlyContinue | Select-Object -First 1)')
    'a changed reserve'               = @('$di.TotalSize / 10', '$di.TotalSize / 20')
    'a cursor that repeats a row'     = @('-gt 0) { $start = $i; break }', '-ge 0) { $start = $i; break }')
    'a chain that forgets the parent' = @("        `$kind = 'parent'", "        `$kind = 'vm'")
    'enum text without word breaks'   = @("'_')).ToLowerInvariant()", "'')).ToLowerInvariant()")
    'a name compared as a pattern'    = @('-not ([string]$vm.Name).Equals($Name, [StringComparison]::Ordinal)', '-not ([string]$vm.Name -like $Name)')
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('hvself-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp
try {
    $i = 0
    foreach ($k in $mutations.Keys) {
        $i++
        $from = $mutations[$k][0]
        $to = $mutations[$k][1]
        if (-not $text.Contains($from)) { Fail "mutation '$k': the text to change is not in lib.txt any more: $from"; continue }
        $mutant = Join-Path $tmp "lib$i.txt"
        [IO.File]::WriteAllText($mutant, $text.Replace($from, $to))
        $r = Invoke-Cases $mutant
        # a case that fails with the broken copy and not with the real helpers
        $new = @([regex]::Matches($r.Out, '(?m)^FAIL .*$') | ForEach-Object { $_.Value } | Where-Object { $baseFails -notcontains $_ })
        if ($r.Exit -eq 0 -or $new.Count -eq 0) { Fail "the cases did not catch: $k`n$($r.Out)" } else { Write-Host "ok   the cases catch $k" }
    }
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

if ($failed -gt 0) { Write-Host "$failed self-test failure(s)"; exit 1 }
Write-Host 'harness self-test passed.'
exit 0
