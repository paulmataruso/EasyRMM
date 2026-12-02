<#
.SYNOPSIS
Checks that WMI works: its service runs, it answers queries in good time, and Windows finds its repository consistent.

.DESCRIPTION
EasyRMM built-in script win.repair.wmi-repository-check. Read-only.
Exit code 0: WMI works. Exit code 1: the service does not run, a query fails or gets no answer in time, or the
repository is not consistent or could not be verified.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# A WMI that hangs is what this script is here to find, so nothing may wait for it without end. Each question is
# asked on a second thread and waited for this many seconds: the time limit that CIM itself offers does not apply
# to questions asked on the same computer.
$querySeconds = 45
$verifySeconds = 120
$script:QueryRunspace = $null

# Asks one question, a cmdlet with its parameters, and returns the answer, or says that none came in time.
function Invoke-Query {
    param([string]$Command, [hashtable]$Parameters = @{})
    $answer = [pscustomobject]@{ Silent = $false; Items = @(); Failure = '' }
    if ($null -eq $script:QueryRunspace) {
        $script:QueryRunspace = [runspacefactory]::CreateRunspace()
        $script:QueryRunspace.Open()
    }
    $shell = [powershell]::Create()
    $shell.Runspace = $script:QueryRunspace
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $querySeconds)) {
        # The question is left where it hangs; it ends with the script.
        $answer.Silent = $true
        return $answer
    }
    try {
        $answer.Items = @($shell.EndInvoke($pending))
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $answer.Failure = (([string]$inner.Message) -split "\r?\n")[0].Trim()
    } finally {
        $shell.Dispose()
    }
    return $answer
}

# Runs Windows' own check of the repository (winmgmt /verifyrepository), and stops waiting, and the program, after
# the limit. It ends with code 0 when the repository is consistent; its words are in the computer's language.
function Invoke-Verify {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path $env:SystemRoot 'System32\wbem\WinMgmt.exe'
    $info.Arguments = '/verifyrepository'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::InstalledUICulture.TextInfo.OEMCodePage)
    $info.StandardErrorEncoding = $info.StandardOutputEncoding
    $process = [System.Diagnostics.Process]::Start($info)
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(1000 * $verifySeconds)) {
        try { $process.Kill() } catch { $null = $_ }
        return [pscustomobject]@{ Ended = $false; ExitCode = $null; Text = '' }
    }
    $process.WaitForExit()
    [pscustomobject]@{ Ended = $true; ExitCode = $process.ExitCode; Text = (($output.Result + ' ' + $errors.Result) -replace '\s+', ' ').Trim() }
}

$problems = New-Object 'System.Collections.Generic.List[string]'

Write-Output '== Service =='
# Asked of the service manager, not of WMI: this is what is being tested.
$service = Get-Service -Name Winmgmt -ErrorAction SilentlyContinue
$runs = $false
if (-not $service) {
    Write-Output 'The service Winmgmt (Windows Management Instrumentation) does not exist.'
    $problems.Add('the WMI service does not exist')
} else {
    Write-Pair 'Winmgmt' ('{0}, start type {1}' -f $service.Status, $service.StartType)
    $runs = [string]$service.Status -eq 'Running'
    if (-not $runs) { $problems.Add(('the WMI service is {0}' -f $service.Status)) }
}
$repository = Join-Path $env:SystemRoot 'System32\wbem\Repository'
$size = (Get-ChildItem -LiteralPath $repository -File -Recurse -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
Write-Pair 'Repository' ('{0}, {1:N0} MB' -f $repository, ($size / 1MB))
Write-Output ''

Write-Output '== Queries =='
$answers = $true
if (-not $runs) {
    Write-Output 'Not asked: that needs the service.'
    $answers = $false
} else {
    $tests = @(
        @{ Name = 'The operating system'; Command = 'Get-CimInstance'; Parameters = @{ Namespace = 'root/cimv2'; ClassName = 'Win32_OperatingSystem' } },
        @{ Name = 'The computer'; Command = 'Get-CimInstance'; Parameters = @{ Namespace = 'root/cimv2'; ClassName = 'Win32_ComputerSystem' } },
        @{ Name = 'The services'; Command = 'Get-CimInstance'; Parameters = @{ Namespace = 'root/cimv2'; ClassName = 'Win32_Service' } },
        @{ Name = 'The disks'; Command = 'Get-CimInstance'; Parameters = @{ Namespace = 'root/cimv2'; ClassName = 'Win32_LogicalDisk' } },
        # A class without instances: that WMI knows it is the answer.
        @{ Name = 'The registry provider'; Command = 'Get-CimClass'; Parameters = @{ Namespace = 'root/default'; ClassName = 'StdRegProv' } }
    )
    foreach ($test in $tests) {
        $class = $test.Parameters.ClassName
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $asked = Invoke-Query $test.Command $test.Parameters
        if ($asked.Silent) {
            Write-Output ('{0,-22} {1,-24} NO ANSWER within {2} seconds' -f ($test.Name + ':'), $class, $querySeconds)
            $problems.Add(('WMI did not answer within {0} seconds when asked for {1}' -f $querySeconds, $class))
            $answers = $false
            # Nothing more can be asked while that question hangs.
            break
        }
        if ($asked.Failure) {
            $text = 'FAILED: ' + $asked.Failure
            $problems.Add(('the query for {0} failed' -f $class))
        } elseif ($asked.Items.Count -lt 1) {
            $text = 'answered with nothing'
            $problems.Add(('the query for {0} came back empty' -f $class))
        } elseif ($test.Command -eq 'Get-CimClass') {
            $text = 'known'
        } else {
            $text = '{0} found' -f $asked.Items.Count
        }
        Write-Output ('{0,-22} {1,-24} {2} ({3:N1} s)' -f ($test.Name + ':'), $class, $text, $clock.Elapsed.TotalSeconds)
    }
}
Write-Output ''

Write-Output '== Repository =='
if (-not $answers) {
    Write-Output 'Not verified: Windows verifies the repository through the WMI service, which does not answer.'
} else {
    $verify = Invoke-Verify
    if (-not $verify.Ended) {
        Write-Pair 'Windows says' ('nothing within {0} seconds; the check was stopped' -f $verifySeconds)
        $problems.Add(('the repository could not be verified within {0} seconds' -f $verifySeconds))
    } else {
        Write-Pair 'Windows says' $(if ($verify.Text) { $verify.Text } else { '(nothing)' })
        Write-Pair 'Exit code' $verify.ExitCode
        if ($verify.ExitCode -ne 0) { $problems.Add(('the repository is not consistent, or could not be verified (code {0})' -f $verify.ExitCode)) }
    }
}
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output 'What to do: start the service if it is stopped. A WMI that does not answer usually does again after the'
    Write-Output 'computer is restarted. A repository that is not consistent is rebuilt with "winmgmt /salvagerepository".'
    Write-Output 'This script changes nothing.'
    Write-Output ''
    Write-Output ('Result: WMI has a problem: {0}.' -f ($problems -join '; '))
    exit 1
}
Write-Output 'Result: WMI works: the service runs, every test query answered, and the repository is consistent.'
exit 0
