# Runs built-in library scripts on a test computer the way the EasyRMM agent runs a script, and records what each did.
#
# It is started as SYSTEM (by a scheduled task that run-on-vm.py makes), since the agent is LocalSystem, with:
#   powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File harness.ps1 -Root C:\EasyRMMLibTest
# Root holds cases.json and the scripts under scripts\. It writes results.json and, last, done.txt.
param(
    [Parameter(Mandatory = $true)]
    [string]$Root
)

$ErrorActionPreference = 'Stop'
$cases = Get-Content -Raw -Path (Join-Path $Root 'cases.json') | ConvertFrom-Json
$out = Join-Path $Root 'out'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$results = @()

foreach ($case in $cases) {
    $script = Join-Path (Join-Path $Root 'scripts') $case.file
    $stdout = Join-Path $out ($case.id + '.out.txt')
    $stderr = Join-Path $out ($case.id + '.err.txt')
    # As agent/jobs/exec_windows.go starts PowerShell, with the arguments after the file.
    $argumentList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $script + '"'))
    foreach ($a in @($case.args)) {
        if ($null -ne $a) { $argumentList += ('"' + ($a -replace '"', '\"') + '"') }
    }
    $started = Get-Date
    $timedOut = $false
    $exit = $null
    try {
        $p = Start-Process -FilePath $ps -ArgumentList $argumentList -WorkingDirectory $out -RedirectStandardOutput $stdout -RedirectStandardError $stderr -NoNewWindow -PassThru
        # Read the handle now: without it the exit code of a process that has ended is not kept.
        $null = $p.Handle
        if (-not $p.WaitForExit(1000 * [int]$case.timeoutSeconds)) {
            $timedOut = $true
            # taskkill ends the script's whole tree, but it asks WMI, and when WMI itself hangs (which is what
            # makes scripts time out) it never returns: it gets 20 seconds, then the process is ended directly.
            $killer = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\taskkill.exe') -ArgumentList @('/PID', $p.Id, '/T', '/F') -NoNewWindow -PassThru `
                -RedirectStandardOutput (Join-Path $out ($case.id + '.kill.txt')) -RedirectStandardError (Join-Path $out ($case.id + '.kill.err.txt'))
            if (-not $killer.WaitForExit(20000)) { try { $killer.Kill() } catch { $null = $_ } }
            if (-not $p.HasExited) { try { $p.Kill() } catch { $null = $_ } }
            $p.WaitForExit(15000) | Out-Null
        }
        # A process that cannot be ended must not hold the rest of the run: its case is recorded as timed out.
        if ($p.HasExited) {
            $p.WaitForExit()
            $exit = $p.ExitCode
        }
    } catch {
        Set-Content -Path $stderr -Value ('The harness could not start the script: ' + $_.Exception.Message)
    }
    $seconds = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
    $outText = if (Test-Path $stdout) { [IO.File]::ReadAllText($stdout) } else { '' }
    $errText = if (Test-Path $stderr) { [IO.File]::ReadAllText($stderr) } else { '' }
    $results += [pscustomobject]@{
        id       = $case.id
        key      = $case.key
        file     = $case.file
        args     = @($case.args)
        exit     = $exit
        timedOut = $timedOut
        seconds  = $seconds
        outBytes = $outText.Length
        outLines = @($outText -split "`n").Count
        # A long listing keeps its start and its end: the Result line is the last one.
        stdout   = if ($outText.Length -gt 9000) { $outText.Substring(0, 6500) + "`n[... cut ...]`n" + $outText.Substring($outText.Length - 2000) } else { $outText }
        stderr   = if ($errText.Length -gt 3000) { $errText.Substring(0, 3000) + "`n[... cut ...]" } else { $errText }
    }
}

$results | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $Root 'results.json') -Encoding UTF8
Set-Content -Path (Join-Path $Root 'done.txt') -Value (Get-Date).ToString('o')
