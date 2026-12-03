<#
.SYNOPSIS
Lists the failed sign-ins of the last hours, grouped by account and source, and the account lockouts.

.DESCRIPTION
EasyRMM built-in script win.security.failed-sign-ins. Read-only.
Exit code 0 always, unless the Security log cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 720)]
    [int]$Hours = 24,

    [ValidateRange(1, 200)]
    [int]$Top = 20
)

$ErrorActionPreference = 'Stop'

# No more events than this are read, the newest first: a server that is being guessed at can log a million.
$maxEvents = 10000

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Format-Count {
    param([int]$Number, [string]$One, [string]$Many)
    if ($Number -eq 1) { '1 {0}' -f $One } else { '{0} {1}' -f $Number, $Many }
}

# A status code of Windows as eight hexadecimal digits, whether the event gives it as a signed or an unsigned number.
function ConvertTo-StatusText {
    param($Value)
    if ($null -eq $Value) { return '00000000' }
    '{0:X8}' -f ([int64]$Value -band [int64][uint32]::MaxValue)
}

# Whether failed sign-ins are audited at all: $true, $false, or $null when it cannot be told. The audit policy is
# written to a file and read from there, because that form has the setting as a number (2 and 3 include failures);
# what auditpol prints on the screen is in the language of Windows.
function Test-FailureAudited {
    $file = Join-Path ([IO.Path]::GetTempPath()) ('easyrmm-audit-{0}.csv' -f [guid]::NewGuid().ToString('N'))
    try {
        $null = Invoke-Native (Join-Path $env:SystemRoot 'System32\auditpol.exe') @('/backup', ('/file:{0}' -f $file))
        if ($script:NativeExit -ne 0 -or -not (Test-Path -LiteralPath $file)) { return $null }
        # The columns by position: the fourth is the subcategory's identifier, the seventh the setting.
        $rows = @(Get-Content -LiteralPath $file | Select-Object -Skip 1 | ConvertFrom-Csv -Header 'Machine', 'Target', 'Name', 'Id', 'Inclusion', 'Exclusion', 'Value')
        # The subcategory "Logon".
        $logon = $rows | Where-Object { $_.Id -eq '{0CCE9215-69AE-11D9-BED3-505054503030}' } | Select-Object -First 1
        if ($null -eq $logon) { return $false }
        return ([int]$logon.Value -band 2) -eq 2
    } catch {
        return $null
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

$reasons = @{
    'C0000064' = 'no such account'
    'C000006A' = 'wrong password'
    'C000006D' = 'bad user name or password'
    'C000006E' = 'account restriction'
    'C000006F' = 'outside the allowed hours'
    'C0000070' = 'not allowed from this workstation'
    'C0000071' = 'password expired'
    'C0000072' = 'account disabled'
    'C0000193' = 'account expired'
    'C0000224' = 'password must be changed first'
    'C0000234' = 'account locked out'
    'C0000133' = 'clocks too far apart'
    'C000015B' = 'this kind of sign-in is not granted'
    'C000005E' = 'no domain controller reachable'
    'C0000192' = 'Netlogon service not running'
    'C00000DC' = 'domain controller not ready'
    'C0000413' = 'not allowed by an authentication policy'
    'C000018C' = 'trust with the domain failed'
    'C000018D' = 'trust with the domain failed'
}
$logonTypes = @{
    2 = 'at the computer'; 3 = 'network'; 4 = 'batch'; 5 = 'service'; 7 = 'unlock'; 8 = 'network (clear text)'
    9 = 'new credentials'; 10 = 'Remote Desktop'; 11 = 'cached'
}

$since = (Get-Date).AddHours(-$Hours)
$events = $null
try {
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625; StartTime = $since } -MaxEvents $maxEvents -ErrorAction Stop)
} catch {
    # Nothing found comes as an error too; anything else is a log that cannot be read.
    if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
        $events = @()
    } else {
        Write-Output ('Result: the Security log cannot be read. Windows says: {0}' -f $_.Exception.Message.Trim())
        exit 1
    }
}

# Group by who, from where, how and why. The values are taken from the event's data by position, not from its
# message, which is in the language of Windows.
$groups = @{}
foreach ($entry in $events) {
    $data = $entry.Properties
    if ($data.Count -lt 21) { continue }
    $user = [string]$data[5].Value
    $domain = [string]$data[6].Value
    $account = if ($user -and $domain) { '{0}\{1}' -f $domain, $user } elseif ($user) { $user } else { '(none given)' }
    $sub = ConvertTo-StatusText $data[9].Value
    $code = if ($sub -ne '00000000') { $sub } else { ConvertTo-StatusText $data[7].Value }
    $reason = if ($reasons.ContainsKey($code)) { $reasons[$code] } else { 'code 0x' + $code }
    $typeNumber = [int]$data[10].Value
    $type = if ($logonTypes.ContainsKey($typeNumber)) { $logonTypes[$typeNumber] } else { 'type {0}' -f $typeNumber }
    $address = [string]$data[19].Value
    if (-not $address) { $address = '-' }
    $workstation = [string]$data[13].Value
    if (-not $workstation) { $workstation = '-' }
    $key = $account, $address, $workstation, $type, $reason -join '|'
    $group = $groups[$key]
    if ($null -eq $group) {
        $group = [pscustomobject]@{ Count = 0; Account = $account; From = $address; Workstation = $workstation; Type = $type; Reason = $reason; First = $entry.TimeCreated; Last = $entry.TimeCreated }
        $groups[$key] = $group
    }
    $group.Count++
    if ($entry.TimeCreated -lt $group.First) { $group.First = $entry.TimeCreated }
    if ($entry.TimeCreated -gt $group.Last) { $group.Last = $entry.TimeCreated }
}

$sorted = @($groups.Values | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Last'; Descending = $true })
$period = if ($Hours -eq 1) { 'the last hour' } else { 'the last {0} hours' -f $Hours }

Write-Output ('== Failed sign-ins in {0} ==' -f $period)
if ($sorted.Count -eq 0) {
    Write-Output 'none'
} else {
    Write-Table @($sorted | Select-Object -First $Top | ForEach-Object {
            [pscustomobject]@{
                Count       = $_.Count
                Account     = $_.Account
                From        = $_.From
                Workstation = $_.Workstation
                Type        = $_.Type
                Reason      = $_.Reason
                First       = $_.First.ToString('yyyy-MM-dd HH:mm')
                Last        = $_.Last.ToString('yyyy-MM-dd HH:mm')
            }
        })
    if ($sorted.Count -gt $Top) { Write-Output ('... and {0} with fewer failures (-Top shows more).' -f (Format-Count ($sorted.Count - $Top) 'more combination' 'more combinations')) }
}
if ($events.Count -ge $maxEvents) {
    Write-Output ('Only the newest {0} failures were read; there are more in the period.' -f $maxEvents)
}
Write-Output ''

# Lockouts are recorded where the account lives: on this computer for its own accounts, on a domain controller for
# the domain's.
$lockouts = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4740; StartTime = $since } -MaxEvents 200 -ErrorAction SilentlyContinue)
Write-Output ('== Account lockouts in {0} ==' -f $period)
if ($lockouts.Count -eq 0) {
    Write-Output 'none'
} else {
    Write-Table @($lockouts | Select-Object -First 50 | ForEach-Object {
            [pscustomobject]@{
                When              = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm')
                Account           = [string]$_.Properties[0].Value
                'Locked out from' = [string]$_.Properties[1].Value
            }
        })
    if ($lockouts.Count -gt 50) { Write-Output ('... and {0} more.' -f ($lockouts.Count - 50)) }
}
Write-Output ''

# A full Security log overwrites its oldest events: on a busy computer it may not reach back as far as was asked.
$oldest = $null
try { $oldest = (Get-WinEvent -LogName Security -MaxEvents 1 -Oldest -ErrorAction Stop).TimeCreated } catch { $oldest = $null }
$reach = ''
if ($null -ne $oldest -and $oldest -gt $since) {
    $reach = ' The Security log only reaches back to {0}.' -f $oldest.ToString('yyyy-MM-dd HH:mm')
    Write-Output ('The Security log only reaches back to {0}, less than the {1} hours asked for: it is full and overwrites its oldest events, so earlier failures are gone.' -f $oldest.ToString('yyyy-MM-dd HH:mm'), $Hours)
    Write-Output ''
}

$audited = Test-FailureAudited
if ($audited -eq $false) {
    Write-Output 'Auditing of failed sign-ins is OFF on this computer (audit policy, subcategory Logon), so failures are not recorded: the list above says nothing.'
    Write-Output ''
} elseif ($null -eq $audited) {
    Write-Output 'Whether failed sign-ins are audited could not be read from the audit policy.'
    Write-Output ''
}
if ((Get-CimInstance -ClassName Win32_OperatingSystem).ProductType -eq 2) {
    Write-Output 'This is a domain controller: the failed sign-ins of domain accounts at other computers are recorded here as events 4771 and 4776, which are not in this list.'
    Write-Output ''
}

$total = $events.Count
$atLeast = if ($total -ge $maxEvents) { 'more than ' } else { '' }
$locked = Format-Count $lockouts.Count 'lockout' 'lockouts'
if ($audited -eq $false -and $total -eq 0) {
    Write-Output 'Result: no failed sign-in is recorded, but auditing of failed sign-ins is off, so none would be.'
} elseif ($total -eq 0) {
    Write-Output ('Result: no failed sign-in in {0}; {1}.{2}' -f $period, $locked, $reach)
} else {
    $accounts = @($sorted | ForEach-Object { $_.Account } | Sort-Object -Unique).Count
    $sources = @($sorted | ForEach-Object { $_.From } | Where-Object { $_ -ne '-' } | Sort-Object -Unique).Count
    $worst = $sorted[0]
    Write-Output ('Result: {0}{1} in {2}, for {3} from {4}; most often {5} ({6}, {7}). {8}.{9}' -f $atLeast, (Format-Count $total 'failed sign-in' 'failed sign-ins'), $period,
            (Format-Count $accounts 'account' 'accounts'), (Format-Count $sources 'address' 'addresses'), $worst.Account, (Format-Count $worst.Count 'time' 'times'), $worst.Reason, $locked, $reach)
}
exit 0
