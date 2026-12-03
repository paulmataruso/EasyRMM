<#
.SYNOPSIS
Shows Windows' stability index and what the reliability history recorded in the last days: failures, updates and software changes.

.DESCRIPTION
EasyRMM built-in script win.logs.reliability. Read-only.
Exit code 0: the history was read, or the computer keeps none (an answer, not a failure). Exit code 1: Windows' management
service did not answer in time.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 14
)

$ErrorActionPreference = 'Stop'

# The most failures listed, and how long Windows may take to answer.
$maxRows = 30
$timeout = 120

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-Text {
    # One of a record's values, as text; '' when there is none.
    param($Record, [int]$Index)
    $strings = @($Record.InsertionStrings)
    if ($strings.Count -gt $Index -and "$($strings[$Index])" -ne '(NULL)') { return "$($strings[$Index])".Trim() }
    ''
}

function Get-Kind {
    # What a record is, from the event it was made of: the source and ID, never the text in the computer's language.
    param($Record)
    $id = [int]$Record.EventIdentifier
    $kind = 'Other'
    $detail = '{0} {1}' -f $Record.SourceName, $id
    switch ("$($Record.SourceName)") {
        'Application Error' {
            $kind = 'Application failures'
            $detail = 'crashed'
            $module = Get-Text $Record 3
            $code = Get-Text $Record 6
            if ($module -ne '') { $detail += ' in ' + $module }
            if ($code -ne '') { $detail += ', exception 0x' + ($code -replace '^0x', '') }
        }
        'Application Hang' {
            $kind = 'Application failures'
            $detail = 'stopped responding'
        }
        'Microsoft-Windows-WER-SystemErrorReporting' {
            $kind = 'Windows failures'
            $detail = 'stop error (blue screen) ' + (Get-Text $Record 0)
        }
        'EventLog' {
            if ($id -eq 6008) {
                $kind = 'Windows failures'
                $detail = 'unexpected shutdown'
            }
        }
        'Microsoft-Windows-WindowsUpdateClient' {
            if ($id -eq 19) {
                $kind = 'Updates installed'
                $detail = ''
            } elseif ($id -eq 20) {
                $kind = 'Failed updates and installations'
                $detail = 'update failed, error ' + (Get-Text $Record 0)
            }
        }
        'MsiInstaller' {
            # 1033 installed, 1034 removed, 1035 changed, 1036 updated; the fourth value is the result, 0 when it worked.
            $actions = @{ 1033 = 'installation'; 1034 = 'removal'; 1035 = 'change'; 1036 = 'update' }
            if ($actions.ContainsKey($id)) {
                $status = Get-Text $Record 3
                if ($status -eq '0' -or $status -eq '') {
                    $kind = 'Software installed, changed or removed'
                    $detail = $actions[$id]
                } else {
                    $kind = 'Failed updates and installations'
                    $detail = '{0} failed, error {1}' -f $actions[$id], $status
                }
            }
        }
        'Microsoft-Windows-UserPnp' {
            $kind = 'Drivers installed'
            $detail = ''
        }
    }
    [pscustomobject]@{ Kind = $kind; Detail = $detail }
}

$since = (Get-Date).AddDays(-$Days)
# Windows is asked for a day more than wanted, in case it reads the time without its zone; the exact cut is made here.
$from = $since.AddDays(-1).ToUniversalTime().ToString('yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture) + '.000000+000'
$filter = "TimeGenerated >= '$from'"

$trouble = ''
# Windows' management service is asked on a second thread, and waited for only so long: this history is slow to
# read, and on a computer in trouble the service may not answer at all.
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()
$script:NoAnswer = $false

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question is asked.
    param([string]$Command, [hashtable]$Parameters, [int]$Seconds)
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $script:NoAnswer = $true
        return
    }
    $shell.EndInvoke($pending)
    $shell.Dispose()
}

function Read-History {
    # The instances of one of the two reliability classes in the period; none when Windows does not give them.
    param([string]$ClassName)
    if ($script:NoAnswer) { return }
    try {
        $found = @(Invoke-Question 'Get-CimInstance' @{ ClassName = $ClassName; Filter = $filter; ErrorAction = 'Stop' } $timeout)
        if ($script:NoAnswer) {
            $script:trouble = 'Windows did not answer in {0} seconds' -f $timeout
            return
        }
        @($found | Where-Object { $_.TimeGenerated -ge $since })
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        $script:trouble = ("$($cause.Message)" -replace '\s+', ' ').Trim()
    }
}
$metrics = @(Read-History 'Win32_ReliabilityStabilityMetrics' | Sort-Object -Property TimeGenerated)
$records = @(Read-History 'Win32_ReliabilityRecords' | Sort-Object -Property TimeGenerated -Descending)

if ($metrics.Count -eq 0 -and $records.Count -eq 0) {
    if ($trouble -ne '') {
        Write-Output ('Windows did not give its reliability history: {0}' -f $trouble)
        Write-Output ''
    }
    if ($script:NoAnswer) {
        Write-Output 'Result: Windows'' management service did not answer, so the reliability history could not be read. Look at the computer: WMI may be stuck.'
        exit 1
    }
    Write-Output ('Result: this computer has no reliability history for the last {0} days. Windows Server keeps none unless that is turned on by policy.' -f $Days)
    exit 0
}

Write-Output '== Stability index (1 is worst, 10 is best) =='
$indexText = 'no stability index'
if ($metrics.Count -eq 0) {
    Write-Output 'Windows has not worked out an index for this period.'
} else {
    $latest = $metrics[$metrics.Count - 1]
    $lowest = $metrics | Sort-Object -Property SystemStabilityIndex, TimeGenerated | Select-Object -First 1
    $latestValue = '{0:0.0}' -f [double]$latest.SystemStabilityIndex
    $lowestValue = '{0:0.0}' -f [double]$lowest.SystemStabilityIndex
    Write-Output ('Latest: {0} ({1})' -f $latestValue, (Format-When $latest.TimeGenerated))
    Write-Output ('Lowest in the last {0} days: {1} ({2})' -f $Days, $lowestValue, (Format-When $lowest.TimeGenerated))
    $indexText = 'stability index {0} of 10, lowest {1} in the last {2} days' -f $latestValue, $lowestValue, $Days
}
Write-Output ''

$items = @($records | ForEach-Object {
    $what = Get-Kind $_
    [pscustomobject]@{ Time = $_.TimeGenerated; Kind = $what.Kind; Detail = $what.Detail; Product = "$($_.ProductName)".Trim() }
})

Write-Output ('== Recorded in the last {0} days ==' -f $Days)
$order = 'Application failures', 'Windows failures', 'Failed updates and installations', 'Updates installed', 'Software installed, changed or removed', 'Drivers installed', 'Other'
$counts = @{}
if ($items.Count -eq 0) {
    Write-Output 'Nothing.'
} else {
    $kindRows = @()
    foreach ($kind in $order) {
        $of = @($items | Where-Object { $_.Kind -eq $kind })
        $counts[$kind] = $of.Count
        if ($of.Count -eq 0) { continue }
        # The records are sorted newest first.
        $kindRows += [pscustomobject]@{ Kind = $kind; Count = $of.Count; Latest = Format-When $of[0].Time; 'Latest one' = $of[0].Product }
    }
    Write-Table $kindRows
}
Write-Output ''

$failures = @($items | Where-Object { $_.Kind -eq 'Application failures' -or $_.Kind -eq 'Windows failures' -or $_.Kind -eq 'Failed updates and installations' })
if ($failures.Count -gt 0) {
    Write-Output '== Failures, the newest first =='
    $failureRows = @($failures | Select-Object -First $maxRows | ForEach-Object {
        [pscustomobject]@{ Time = Format-When $_.Time; Kind = $_.Kind; What = $_.Product; Detail = $_.Detail }
    })
    Write-Table $failureRows
    if ($failures.Count -gt $maxRows) { Write-Output ('... and {0} older ones.' -f ($failures.Count - $maxRows)) }
    Write-Output ''
}
if ($trouble -ne '') {
    Write-Output ('Windows did not give all of its reliability history: {0}' -f $trouble)
    Write-Output ''
}

$numbers = @()
foreach ($kind in $order) {
    if ($counts.ContainsKey($kind) -and ($counts[$kind] -gt 0 -or $kind -like '*failures')) { $numbers += '{0}: {1}' -f $kind, $counts[$kind] }
}
if ($numbers.Count -eq 0) { $numbers = @('nothing recorded') }
Write-Output ('Result: {0}; {1}.' -f $indexText, ($numbers -join ', '))
exit 0
