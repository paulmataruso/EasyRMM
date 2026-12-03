<#
.SYNOPSIS
Lists the Group Policy objects in this computer's scope, which of them apply, and when each kind of policy was last processed and with what result.

.DESCRIPTION
EasyRMM built-in script win.domain.group-policy-results. Read-only.
It reads the computer's Group Policy state in the registry and the Group Policy log, not the translated text of gpresult.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-20} {1}' -f ($Name + ':'), $Value)
}

# The registry keeps a time as two halves of a file time.
function ConvertFrom-TimeHalves {
    param($High, $Low)
    if ($null -eq $High -or $null -eq $Low) { return $null }
    $stamp = (([long]$High -band 4294967295) * 4294967296) + ([long]$Low -band 4294967295)
    if ($stamp -le 0) { return $null }
    [datetime]::FromFileTime($stamp)
}

# An event's named values.
function Get-EventValue {
    param($Record)
    $values = @{}
    foreach ($node in ([xml]$Record.ToXml()).GetElementsByTagName('Data')) {
        $name = $node.GetAttribute('Name')
        if ($name) { $values[$name] = $node.InnerText }
    }
    $values
}

# What names an object in the state and in the log alike: its GUID where it has one, otherwise its ID as it stands.
function Get-ObjectKey {
    param([string]$Id)
    if ($Id -match '\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}') { return $Matches[0].ToUpper() }
    $Id.ToUpper()
}

# The objects an event of the Group Policy log lists (5312: applied, 5313: not applied), with the reason it gives.
function Get-ListedObject {
    param($Record)
    $listed = @{}
    $text = (Get-EventValue $Record)['GPOInfoList']
    if (-not $text) { return $listed }
    try { $document = [xml]('<list>' + $text + '</list>') } catch { return $listed }
    foreach ($node in $document.GetElementsByTagName('GPO')) {
        $reason = ''
        $reasonNode = $node.SelectSingleNode('Reason')
        if ($reasonNode) { $reason = $reasonNode.InnerText }
        $id = $node.GetAttribute('ID')
        if ($id) { $listed[(Get-ObjectKey $id)] = $reason }
    }
    $listed
}

function Get-ExtensionName {
    param([string]$Id)
    if ($Id -eq '{00000000-0000-0000-0000-000000000000}') { return 'Group Policy itself (finding and reading the objects)' }
    $name = ''
    $key = Get-Item -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\GPExtensions\' + $Id) -ErrorAction SilentlyContinue
    if ($key) { $name = [string]$key.GetValue('') }
    if (-not $name -and $Id -eq '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}') { $name = 'Registry (administrative templates)' }
    if (-not $name) { $name = $Id }
    $name
}

function Get-ErrorText {
    param([long]$Code)
    # Small numbers are Windows error codes; large ones are written as Windows writes them, in hexadecimal.
    $shown = "$Code"
    $signed = $Code
    if ($Code -gt 65535) { $shown = '0x{0:X8}' -f $Code }
    if ($Code -gt 2147483647) { $signed = $Code - 4294967296 }
    $text = ''
    try { $text = ([System.ComponentModel.Win32Exception][int]$signed).Message } catch { $text = '' }
    if ($text) { return ('error {0}: {1}' -f $shown, $text) }
    'error {0}' -f $shown
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy'
$statePath = Join-Path $base 'State\Machine'
$state = Get-Item -LiteralPath $statePath -ErrorAction SilentlyContinue
$log = 'Microsoft-Windows-GroupPolicy/Operational'

Write-Output '== Computer =='
Write-Pair 'Computer' $env:COMPUTERNAME
if ($cs.PartOfDomain) {
    Write-Pair 'Member of' ('domain ' + $cs.Domain)
} else {
    Write-Pair 'Member of' ('workgroup {0}: only the local Group Policy applies' -f $cs.Workgroup)
}
if ($state) {
    $place = [string]$state.GetValue('Distinguished-Name')
    $site = [string]$state.GetValue('Site-Name')
    if ($place) { Write-Pair 'In the directory' $place }
    if ($site) { Write-Pair 'Site' $site }
    if ([int]$state.GetValue('SlowLink', 0) -eq 1) { Write-Pair 'Connection' 'slow link at the last refresh: some kinds of policy are skipped over a slow link' }
}
$history = Get-ItemProperty -LiteralPath (Join-Path $base 'History') -ErrorAction SilentlyContinue
if ($history -and $history.PSObject.Properties['DCName'] -and $history.DCName) { Write-Pair 'Read from' $history.DCName }
Write-Output ''

# The last time the computer's policy was processed to its end, from the log. The last digit of the event's ID is the
# occasion (0 startup, 2 network change, 4 on request, 6 periodic), its thousands the outcome (8 success, 6 warnings, 7 error).
$last = $null
$lastValues = @{}
$ended = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Id = 8000, 8002, 8004, 8006, 7000, 7002, 7004, 7006, 6000, 6002, 6004, 6006 } -MaxEvents 20 -ErrorAction SilentlyContinue)
if ($ended.Count -gt 0) {
    $last = $ended[0]
    $lastValues = Get-EventValue $last
}
$applied = @{}
$notApplied = @{}
if ($last) {
    $window = @{ LogName = $log; Id = 5312, 5313; StartTime = $last.TimeCreated.AddMinutes(-30); EndTime = $last.TimeCreated.AddSeconds(1) }
    foreach ($record in @(Get-WinEvent -FilterHashtable $window -ErrorAction SilentlyContinue | Where-Object { $_.ActivityId -eq $last.ActivityId })) {
        if ($record.Id -eq 5312) { $applied = Get-ListedObject $record } else { $notApplied = Get-ListedObject $record }
    }
}

Write-Output '== Group Policy objects in the computer''s scope =='
$rows = @()
$listPath = Join-Path $statePath 'GPO-List'
if (Test-Path -LiteralPath $listPath) {
    $order = @{ Expression = { $n = 0; [void][int]::TryParse($_.PSChildName, [ref]$n); $n } }
    $rows = @(foreach ($entry in @(Get-ChildItem -LiteralPath $listPath | Sort-Object -Property $order)) {
            $id = [string]$entry.GetValue('GPOID')
            $name = [string]$entry.GetValue('DisplayName')
            if (-not $name) { $name = $id }
            $raw = [long]$entry.GetValue('Version', 0) -band 4294967295
            # The version is two numbers in one: the object's version in the directory and that of its files in SYSVOL.
            $inDirectory = $raw -band 65535
            $inSysvol = ($raw -shr 16) -band 65535
            $local = ([string]$entry.GetValue('SOM') -eq 'Local')
            $version = "$inDirectory"
            if ($local) {
                $version = '{0}' -f [math]::Max($inDirectory, $inSysvol)
            } elseif ($inDirectory -ne $inSysvol) {
                $version = '{0} in the directory, {1} in SYSVOL' -f $inDirectory, $inSysvol
            }
            # What the last processing said of the object, where the log still has it; otherwise the state's own flags.
            $key = Get-ObjectKey $id
            $reason = $null
            if ($notApplied.ContainsKey($key)) { $reason = $notApplied[$key] }
            $isApplied = $applied.ContainsKey($key)
            if ($null -eq $reason -and -not $isApplied) {
                if ([int]$entry.GetValue('AccessDenied', 0) -eq 1) {
                    $reason = 'DENIED-SECURITY'
                } elseif ([int]$entry.GetValue('GPO-Disabled', 0) -eq 1) {
                    $reason = 'DISABLED'
                } elseif ([int]$entry.GetValue('WQLFilterPass', 1) -eq 0) {
                    $reason = 'DENIED-WMIFILTER'
                } elseif ($raw -eq 0) {
                    $reason = 'NOTAPPLIED-EMPTY'
                }
            }
            $appliedText = 'yes'
            if ($null -ne $reason) {
                $appliedText = switch ($reason) {
                    'NOTAPPLIED-EMPTY' { 'no: it has no settings for computers' }
                    'DENIED-SECURITY' { 'no: this computer may not read it (security filtering)' }
                    'DENIED-WMIFILTER' { 'no: its WMI filter does not match this computer' }
                    'DISABLED' { 'no: it is disabled' }
                    '' { 'no (the log gives no reason)' }
                    default { 'no: ' + $reason }
                }
            }
            [pscustomobject]@{
                Name        = $name
                'Linked at' = [string]$entry.GetValue('SOM')
                Version     = $version
                Applied     = $appliedText
            }
        })
}
if ($rows.Count -eq 0) {
    Write-Output 'The computer''s Group Policy state lists no object: policy has not been processed on it yet.'
} else {
    Write-Table $rows
}
Write-Output ''

Write-Output '== Last processing of the computer''s policy =='
$lastText = 'the Group Policy log has no record of its policy being processed'
if ($last) {
    $occasion = switch ($last.Id % 10) {
        0 { 'at startup' }
        2 { 'after a change of network' }
        4 { 'on request (gpupdate)' }
        6 { 'periodic refresh' }
        default { 'event ' + $last.Id }
    }
    $code = 0
    [void][long]::TryParse([string]$lastValues['ErrorCode'], [ref]$code)
    $outcome = switch ([int][math]::Floor($last.Id / 1000)) {
        8 { 'succeeded' }
        6 { 'succeeded with warnings' }
        default { 'failed' }
    }
    Write-Pair 'When' $last.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
    Write-Pair 'Occasion' $occasion
    if ($outcome -eq 'succeeded') {
        Write-Pair 'Outcome' $outcome
    } else {
        Write-Pair 'Outcome' ('{0} ({1}, event {2} in the log {3})' -f $outcome, (Get-ErrorText $code), $last.Id, $log)
    }
    if ($lastValues.ContainsKey('PolicyElaspedTimeInSeconds')) { Write-Pair 'Took' ('{0} seconds' -f $lastValues['PolicyElaspedTimeInSeconds']) }
    if ($lastValues['IsConnectivityFailure'] -eq 'true') { Write-Pair 'Network' 'the domain could not be reached' }
    $lastText = 'its policy was last processed {0}, {1}, and {2}' -f $last.TimeCreated.ToString('yyyy-MM-dd HH:mm'), $occasion, $outcome
} else {
    Write-Output 'The Group Policy log has no record of the computer''s policy being processed.'
}
$failed = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Id = 7000, 7002, 7004, 7006; StartTime = (Get-Date).AddDays(-7) } -ErrorAction SilentlyContinue)
Write-Pair 'Failed, last 7 days' ('{0} times' -f $failed.Count)
Write-Output ''

Write-Output '== Kinds of policy, as last processed =='
$kinds = @()
$extensionPath = Join-Path $statePath 'Extension-List'
if (Test-Path -LiteralPath $extensionPath) {
    $kinds = @(foreach ($entry in @(Get-ChildItem -LiteralPath $extensionPath)) {
            $when = ConvertFrom-TimeHalves $entry.GetValue('EndTimeHi') $entry.GetValue('EndTimeLo')
            if (-not $when) { $when = ConvertFrom-TimeHalves $entry.GetValue('StartTimeHi') $entry.GetValue('StartTimeLo') }
            $whenText = 'unknown'
            if ($when) { $whenText = $when.ToString('yyyy-MM-dd HH:mm') }
            $status = [long]$entry.GetValue('Status', 0) -band 4294967295
            # 1252 and 1274 are not failures: the extension asks to be run again, or waits for a restart or a sign-in.
            $result = switch ($status) {
                0 { 'ok' }
                1252 { 'ok (it asks to be run at every refresh)' }
                1274 { 'waits for the next restart or sign-in to apply its settings' }
                default { Get-ErrorText $status }
            }
            [pscustomobject]@{
                'Kind of policy' = Get-ExtensionName $entry.PSChildName
                'Last processed' = $whenText
                Result           = $result
            }
        })
    $kinds = @($kinds | Sort-Object -Property 'Kind of policy')
}
if ($kinds.Count -eq 0) {
    Write-Output 'The computer''s Group Policy state names no kind of policy as processed.'
} else {
    Write-Table $kinds
}
Write-Output ''

$count = @($rows | Where-Object { $_.Applied -eq 'yes' }).Count
$failedKinds = @($kinds | Where-Object { $_.Result -like 'error*' }).Count
$scope = '{0} of {1} Group Policy objects apply to {2}' -f $count, $rows.Count, $env:COMPUTERNAME
if (-not $cs.PartOfDomain) {
    $scope = '{0} is not in a domain: only its local Group Policy applies' -f $env:COMPUTERNAME
    if ($count -eq 0) { $scope = '{0} is not in a domain, and its local Group Policy has no settings for computers' -f $env:COMPUTERNAME }
}
$tail = ''
if ($failedKinds -gt 0) { $tail = '; {0} kinds of policy ended in an error' -f $failedKinds }
Write-Output ('Result: {0}; {1}{2}.' -f $scope, $lastText, $tail)
exit 0
