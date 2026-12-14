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

# 1b. an enum type that is already loaded: the same one is accepted (a background load of the real assembly, or a second install),
# a different one is refused, so a real type that is not what the stand-ins model still fails the run.
$probe = Join-Path ([IO.Path]::GetTempPath()) ('hvprobe-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
$standins = Join-Path $here 'standins.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) ('hvprobe-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
@"
param([string]`$Mode)
. '$standins'
if (`$Mode -eq 'twice') { Install-HvStandIns -Root '$work'; Remove-Module -Name 'Hyper-V' -Force; Install-HvStandIns -Root '$work'; 'accepted' }
if (`$Mode -eq 'different') { Add-Type -TypeDefinition 'namespace Microsoft.HyperV.PowerShell { public enum ApicMode : int { Other = 7 } }'; try { Install-HvStandIns -Root '$work'; 'accepted' } catch { 'refused: ' + `$_.Exception.Message } }
"@ | Set-Content -LiteralPath $probe
try {
    $same = (& $exe -NoProfile -NonInteractive -File $probe twice 2>&1 | Out-String)
    if ($same -match 'accepted') { Write-Host 'ok   a second install in the same process is accepted' } else { Fail "a second install was refused: $same" }
    $diff = (& $exe -NoProfile -NonInteractive -File $probe different 2>&1 | Out-String)
    if ($diff -match 'refused: .*differs from enums.txt') { Write-Host 'ok   a loaded type that differs from enums.txt is refused' } else { Fail "a different loaded type was not refused: $diff" }
} finally { Remove-Item -LiteralPath $probe, $work -Recurse -Force -ErrorAction SilentlyContinue }

# 2. the cases against the real helpers and against broken ones
# Every call starts a fresh process of its own, so one case never sees another's loaded types. Windows PowerShell can still load a
# real Hyper-V type in the background of that process (the runner image decides), and then the stand-ins refuse to model it and no
# case runs. That says nothing about the harness: the call is tried once more in another fresh process, and if the type is there
# again the result carries its name and the caller records a skip instead of a failure.
function Start-Cases([string]$LibPath, [string]$Tag, [string]$Dir) {
    $q = { param($x) '"' + $x + '"' }
    $argv = @('-NoProfile', '-NonInteractive', '-File', (& $q $entry), '-Backend', 'standin')
    # A mutant only changes hvlib, and install.ps1 tests other code against the machine's one Task Scheduler and HKLM: run beside other
    # processes, Get-ScheduledTask can miss a task that exists. The base run keeps it. agentguard.ps1 makes a service of one fixed name: one process at a time (the base run).
    if ($LibPath) { $argv += @('-Lib', (& $q $LibPath), '-SkipCase', 'install.ps1,agentguard.ps1') }
    $o = Join-Path $Dir "$Tag.out"; $e = Join-Path $Dir "$Tag.err"
    $p = Start-Process -FilePath $exe -ArgumentList $argv -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    # Windows PowerShell 5.1 returns a null ExitCode for a -PassThru process whose handle was never touched; reading it caches the handle.
    $null = $p.Handle
    return @{ Proc = $p; Out = $o; Err = $e; Lib = $LibPath; Tag = $Tag; Try = 1 }
}
function Get-CasesResult($h) {
    $null = $h.Proc.WaitForExit()
    $code = $h.Proc.ExitCode
    if ($null -eq $code) { $code = 1; $h.Proc.Refresh() ; if ($null -ne $h.Proc.ExitCode) { $code = $h.Proc.ExitCode } }
    $out = ((Get-Content -LiteralPath $h.Out -Raw -ErrorAction SilentlyContinue), (Get-Content -LiteralPath $h.Err -Raw -ErrorAction SilentlyContinue)) -join "`n"
    $loaded = [regex]::Match($out, 'The type (\S+) is already loaded in this process and differs from enums\.txt')
    return @{ Exit = $code; Out = $out; LoadedType = $(if ($loaded.Success) { $loaded.Groups[1].Value } else { $null }) }
}
# The calls are independent processes (each makes its own work folder and loads its own stand-ins), so they run side by side, a few
# at a time, instead of one after the other. A call that hit the loaded-type case is run once more, as before.
function Invoke-CasesMany([object[]]$Jobs, [int]$Throttle, [string]$Dir) {
    $results = @{}
    $running = @{}
    $queue = [System.Collections.Queue]::new()
    foreach ($j in $Jobs) { $queue.Enqueue($j) }
    $n = 0
    while ($queue.Count -gt 0 -or $running.Count -gt 0) {
        while ($queue.Count -gt 0 -and $running.Count -lt $Throttle) {
            $j = $queue.Dequeue(); $n++
            $running[$j.Key] = Start-Cases $j.Lib "c$n" $Dir
        }
        Start-Sleep -Milliseconds 500
        foreach ($k in @($running.Keys)) {
            $h = $running[$k]
            if (-not $h.Proc.HasExited) { continue }
            $r = Get-CasesResult $h
            if ($r.LoadedType -and $h.Try -lt 2) {
                $n++
                $h2 = Start-Cases $h.Lib "c$n" $Dir; $h2.Try = 2; $running[$k] = $h2
            } else { $results[$k] = $r; $running.Remove($k) }
        }
    }
    return $results
}
$runDir = Join-Path ([IO.Path]::GetTempPath()) ('hvself-run-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $runDir
$text = Get-Content -LiteralPath $lib -Raw
$mutations = [ordered]@{
    'a changed refusal code'          = @("32774 { Stop-With 'vm_busy'", "32774 { Stop-With 'vm_state'")
    'a lookup that stops going by ID' = @('$found = @(Hyper-V\Get-VM -Id $g -ErrorAction SilentlyContinue)', '$found = @(Hyper-V\Get-VM -ErrorAction SilentlyContinue | Select-Object -First 1)')
    'a changed reserve'               = @('$vol.total / 10', '$vol.total / 20')
    'a cursor that repeats a row'     = @('-gt 0) { $start = $i; break }', '-ge 0) { $start = $i; break }')
    'a chain that forgets the parent' = @("        `$kind = 'parent'", "        `$kind = 'vm'")
    'enum text without word breaks'   = @("'_')).ToLowerInvariant()", "'')).ToLowerInvariant()")
    'a name compared as a pattern'    = @('-not ([string]$vm.Name).Equals($Name, [StringComparison]::Ordinal)', '-not ([string]$vm.Name -like $Name)')
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('hvself-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp
$jobs = @(@{ Key = 'base'; Lib = '' })
$i = 0
foreach ($k in $mutations.Keys) {
    $i++
    $from = $mutations[$k][0]
    if (-not $text.Contains($from)) { continue }
    $mutant = Join-Path $tmp "lib$i.txt"
    [IO.File]::WriteAllText($mutant, $text.Replace($from, $mutations[$k][1]))
    $jobs += @{ Key = $k; Lib = $mutant }
}
$throttle = [Math]::Max(2, [Math]::Min(4, [Environment]::ProcessorCount))
$all = Invoke-CasesMany $jobs $throttle $runDir
$base = $all['base']
$skipAll = $false
if ($base.LoadedType) { Write-Host "skip the cases: the real type $($base.LoadedType) was already loaded in the process, twice, and differs from enums.txt; the stand-ins cannot model it here"; $skipAll = $true }
elseif ($base.Exit -ne 0) { Fail "the cases fail on the helpers as they are:`n$($base.Out)" } else { Write-Host 'ok   the cases pass on the helpers as they are' }

if ($skipAll) {
    Remove-Item -LiteralPath $tmp, $runDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($failed -gt 0) { Write-Host "$failed self-test failure(s)"; exit 1 }
    Write-Host 'harness self-test passed (the cases were skipped).'
    exit 0
}
$baseFails = @([regex]::Matches($base.Out, '(?m)^FAIL .*$') | ForEach-Object { $_.Value })
try {
    foreach ($k in $mutations.Keys) {
        if (-not $all.ContainsKey($k)) { Fail "mutation '$k': the text to change is not in lib.txt any more: $($mutations[$k][0])"; continue }
        $r = $all[$k]
        if ($r.LoadedType) { Write-Host "skip $k : the real type $($r.LoadedType) was already loaded in the process, twice, and differs from enums.txt"; continue }
        # a case that fails with the broken copy and not with the real helpers
        $new = @([regex]::Matches($r.Out, '(?m)^FAIL .*$') | ForEach-Object { $_.Value } | Where-Object { $baseFails -notcontains $_ })
        if ($r.Exit -eq 0 -or $new.Count -eq 0) { Fail "the cases did not catch: $k`n$($r.Out)" } else { Write-Host "ok   the cases catch $k" }
    }
} finally { Remove-Item -LiteralPath $tmp, $runDir -Recurse -Force -ErrorAction SilentlyContinue }

if ($failed -gt 0) { Write-Host "$failed self-test failure(s)"; exit 1 }
Write-Host 'harness self-test passed.'
exit 0
