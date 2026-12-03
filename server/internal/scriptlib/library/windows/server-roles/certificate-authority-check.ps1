<#
.SYNOPSIS
Checks this certification authority: its service, when its own certificate expires, and whether the revocation list it published is overdue.

.DESCRIPTION
EasyRMM built-in script win.server.certificate-authority-check. Read-only.
Exit code 0: the service runs, the authority's certificate is valid for at least MinDays more and its newest
revocation list is not overdue; also when this computer is not a certification authority.
Exit code 1: the service is not running, the certificate expires within MinDays, or a revocation list is overdue.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(0, 3650)]
    [int]$MinDays = 30
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-14} {1}' -f ($Name + ':'), $Value)
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Format-Span {
    # A length of time in hours, or in days from two days on.
    param([timespan]$Span)
    if ([math]::Abs($Span.TotalHours) -lt 48) { return '{0} hours' -f [math]::Round([math]::Abs($Span.TotalHours), 1) }
    '{0} days' -f [math]::Round([math]::Abs($Span.TotalDays))
}

function Read-CrlDates {
    # When a revocation list was issued and when the next one is due, read from the file itself.
    # Windows PowerShell has no class that reads a revocation list, and what certutil prints is in the computer's
    # language. So the start of the file is read as what it is, DER: a list is a SEQUENCE that holds a SEQUENCE of
    # an optional version, the signature algorithm, the issuer's name, the time of this update and, optionally,
    # the time of the next one. Only those first fields are read, however large the list is.
    param([string]$Path)
    $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $bytes = New-Object byte[] ([math]::Min(65536, $stream.Length))
        $read = 0
        while ($read -lt $bytes.Length) {
            $got = $stream.Read($bytes, $read, $bytes.Length - $read)
            if ($got -le 0) { break }
            $read += $got
        }
    } finally {
        $stream.Dispose()
    }

    # One DER element at a position: its tag, where its content starts and how long the content is.
    function Read-Element {
        param([int]$At)
        if ($At + 2 -gt $read) { throw 'the file ends too early' }
        $length = [int]$bytes[$At + 1]
        $start = $At + 2
        if ($length -ge 0x80) {
            $count = $length -band 0x7F
            if ($count -lt 1 -or $count -gt 4 -or $start + $count -gt $read) { throw 'a length in the file cannot be read' }
            $length = 0
            for ($i = 0; $i -lt $count; $i++) { $length = $length * 256 + $bytes[$start + $i] }
            $start += $count
        }
        [pscustomobject]@{ Tag = [int]$bytes[$At]; Start = $start; Length = $length; Next = $start + $length }
    }

    function Read-Time {
        # UTCTime is YYMMDDHHMMSSZ, for the years 1950 to 2049; GeneralizedTime is YYYYMMDDHHMMSSZ.
        param($Element)
        if ($Element.Next -gt $read) { throw 'the file ends too early' }
        $text = [Text.Encoding]::ASCII.GetString($bytes, $Element.Start, $Element.Length)
        if ($Element.Tag -eq 0x17 -and $text -match '^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$') {
            $year = [int]$Matches[1]
            if ($year -ge 50) { $year += 1900 } else { $year += 2000 }
        } elseif ($Element.Tag -eq 0x18 -and $text -match '^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$') {
            $year = [int]$Matches[1]
        } else {
            throw 'a time in the file cannot be read'
        }
        New-Object datetime($year, [int]$Matches[2], [int]$Matches[3], [int]$Matches[4], [int]$Matches[5], [int]$Matches[6], [DateTimeKind]::Utc)
    }

    $outer = Read-Element 0
    if ($outer.Tag -ne 0x30) { throw 'the file is not a revocation list in binary (DER) form' }
    $list = Read-Element $outer.Start
    if ($list.Tag -ne 0x30) { throw 'the file is not a revocation list' }
    $element = Read-Element $list.Start
    # The version, an INTEGER, is there in lists of version 2 only.
    if ($element.Tag -eq 0x02) { $element = Read-Element $element.Next }
    # The signature algorithm, then the issuer's name: two SEQUENCEs to step over.
    foreach ($skipped in 1, 2) {
        if ($element.Tag -ne 0x30) { throw 'the file is not a revocation list' }
        $element = Read-Element $element.Next
    }
    $thisUpdate = Read-Time $element
    $nextUpdate = $null
    if ($element.Next -lt $list.Next -and $element.Next + 2 -le $read) {
        $after = Read-Element $element.Next
        if ($after.Tag -eq 0x17 -or $after.Tag -eq 0x18) { $nextUpdate = Read-Time $after }
    }
    [pscustomobject]@{ ThisUpdate = $thisUpdate; NextUpdate = $nextUpdate }
}

$service = Get-Service -Name 'CertSvc' -ErrorAction SilentlyContinue
if ($null -eq $service) {
    Write-Output 'Result: this computer is not a certification authority (Active Directory Certificate Services is not installed), so there is nothing to check.'
    exit 0
}
$configuration = 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration'
$active = ''
$top = Get-ItemProperty -LiteralPath $configuration -ErrorAction SilentlyContinue
if ($null -ne $top -and $top.PSObject.Properties['Active']) { $active = "$($top.Active)".Trim() }
$authority = $null
if ($active -ne '') { $authority = Get-Item -LiteralPath (Join-Path $configuration $active) -ErrorAction SilentlyContinue }
if ($null -eq $authority) {
    Write-Output 'Result: Active Directory Certificate Services is installed, but no certification authority is set up on this computer, so there is nothing to check.'
    exit 0
}

$problems = @()
$now = Get-Date
$kinds = @{ 0 = 'enterprise root CA'; 1 = 'enterprise subordinate CA'; 3 = 'stand-alone root CA'; 4 = 'stand-alone subordinate CA' }
$kind = 'unknown kind'
$type = $authority.GetValue('CAType')
if ($null -ne $type -and $kinds.ContainsKey([int]$type)) { $kind = $kinds[[int]$type] }
$name = "$($authority.GetValue('CommonName'))"
if ($name -eq '') { $name = $active }

Write-Output '== Certification authority =='
Write-Pair 'Name' $name
Write-Pair 'Kind' $kind
$state = "$($service.Status)".ToLowerInvariant()
Write-Pair 'Service' ('{0} (CertSvc)' -f $state)
if ($service.Status -ne 'Running') { $problems += 'the service of the certification authority is {0}' -f $state }

# The authority's own certificates, the newest last, as thumbprints. Only the certificate is read, never its key.
$thumbprints = @($authority.GetValue('CACertHash') | ForEach-Object { "$_" -replace '\s', '' } | Where-Object { $_ -match '^[0-9A-Fa-f]{40}$' })
$certificate = $null
if ($thumbprints.Count -gt 0) {
    foreach ($store in 'My', 'CA', 'Root') {
        $certificate = Get-Item -LiteralPath ('Cert:\LocalMachine\{0}\{1}' -f $store, $thumbprints[$thumbprints.Count - 1]) -ErrorAction SilentlyContinue
        if ($null -ne $certificate) { break }
    }
}
$certificateText = ''
if ($null -eq $certificate) {
    Write-Pair 'Certificate' 'not found in this computer''s certificate stores, so its end could not be read'
    $certificateText = 'its certificate could not be found'
} else {
    $daysLeft = [math]::Floor(($certificate.NotAfter - $now).TotalDays)
    $certificateText = 'its certificate is valid until {0} ({1} days left)' -f (Format-When $certificate.NotAfter), $daysLeft
    if ($certificate.NotAfter -lt $now) {
        Write-Pair 'Certificate' ('EXPIRED on {0}, {1} ago; issued {2}' -f (Format-When $certificate.NotAfter), (Format-Span ($now - $certificate.NotAfter)), (Format-When $certificate.NotBefore))
        $problems += 'the authority''s certificate EXPIRED on {0}' -f (Format-When $certificate.NotAfter)
    } else {
        Write-Pair 'Certificate' ('valid until {0} ({1} days left); issued {2}' -f (Format-When $certificate.NotAfter), $daysLeft, (Format-When $certificate.NotBefore))
        if ($daysLeft -lt $MinDays) { $problems += 'the authority''s certificate expires in {0} days, on {1}' -f $daysLeft, (Format-When $certificate.NotAfter) }
    }
    if ($thumbprints.Count -gt 1) { Write-Output ('{0,-14} it is the newest of the {1} certificates this authority has had' -f '', $thumbprints.Count) }
}
Write-Output ''

# Where the authority writes its revocation lists: the entries of CRLPublicationURLs that name a folder and have
# the "publish here" flag (1). An entry is "flags:location", with %3 for the authority's name, %8 for the number of
# its key in brackets when there was more than one, and %9 for the + of a delta list.
$places = @()
foreach ($entry in @($authority.GetValue('CRLPublicationURLs'))) {
    if ("$entry" -notmatch '^(\d+):(.+)$') { continue }
    $flags = [int]$Matches[1]
    $location = $Matches[2] -replace '^file://', ''
    if (($flags -band 1) -eq 0 -or $location -notmatch '^([A-Za-z]:\\|\\\\)') { continue }
    $folder = Split-Path -Path $location -Parent
    $file = Split-Path -Path $location -Leaf
    if ($folder -match '%' -or $file -notmatch '\.crl$') { continue }
    # The file name as a pattern: the authority's name as it is, an optional key number, an optional +.
    $pattern = [regex]::Escape($file)
    $pattern = $pattern.Replace('%3', [regex]::Escape($active)).Replace('%8', '(?:\(\d+\))?').Replace('%9', '(?<delta>\+)?')
    $pattern = $pattern -replace '%\d+', '.*'
    $places += [pscustomobject]@{ Folder = $folder; Pattern = '^' + $pattern + '$' }
}
if ($places.Count -eq 0) {
    $places += [pscustomobject]@{ Folder = (Join-Path $env:SystemRoot 'System32\CertSrv\CertEnroll'); Pattern = '^' + [regex]::Escape($active) + '(?:\(\d+\))?(?<delta>\+)?\.crl$' }
}

$base = $null
$delta = $null
foreach ($place in $places) {
    if (-not (Test-Path -LiteralPath $place.Folder -PathType Container)) { continue }
    foreach ($found in @(Get-ChildItem -LiteralPath $place.Folder -Filter '*.crl' -File -ErrorAction SilentlyContinue)) {
        if ($found.Name -notmatch $place.Pattern) { continue }
        if ($Matches['delta']) {
            if ($null -eq $delta -or $found.LastWriteTime -gt $delta.LastWriteTime) { $delta = $found }
        } else {
            if ($null -eq $base -or $found.LastWriteTime -gt $base.LastWriteTime) { $base = $found }
        }
    }
}
# Delta lists are only published when their period is set; an old delta file of a time when it was says nothing.
$deltaUnits = 0
if ($null -ne $authority.GetValue('CRLDeltaPeriodUnits')) { $deltaUnits = [int]$authority.GetValue('CRLDeltaPeriodUnits') }

Write-Output '== Revocation lists =='
Write-Pair 'Published to' (($places | ForEach-Object { $_.Folder }) -join ', ')
$listText = ''
$lists = @(@{ What = 'Base list'; File = $base; Wanted = $true }, @{ What = 'Delta list'; File = $delta; Wanted = ($deltaUnits -gt 0) })
foreach ($one in $lists) {
    if (-not $one.Wanted) {
        Write-Pair $one.What 'not published (no delta lists are set up)'
        continue
    }
    if ($null -eq $one.File) {
        Write-Pair $one.What 'NO FILE FOUND, so it could not be checked'
        $listText += ' The {0} was not found, so it was not checked.' -f $one.What.ToLowerInvariant()
        continue
    }
    try {
        $dates = Read-CrlDates $one.File.FullName
    } catch {
        Write-Pair $one.What ('{0} could not be read: {1}' -f $one.File.Name, ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
        $listText += ' The {0} could not be read, so it was not checked.' -f $one.What.ToLowerInvariant()
        continue
    }
    $issued = Format-When $dates.ThisUpdate.ToLocalTime()
    if ($null -eq $dates.NextUpdate) {
        Write-Pair $one.What ('{0}, issued {1}; it names no next update, so it does not become overdue' -f $one.File.Name, $issued)
        continue
    }
    $due = $dates.NextUpdate.ToLocalTime()
    if ($due -lt $now) {
        Write-Pair $one.What ('{0}, issued {1}, next update was due {2}: OVERDUE by {3}' -f $one.File.Name, $issued, (Format-When $due), (Format-Span ($now - $due)))
        $problems += 'the {0} is overdue: its next update was due {1}' -f $one.What.ToLowerInvariant(), (Format-When $due)
    } else {
        Write-Pair $one.What ('{0}, issued {1}, next update due {2} (in {3})' -f $one.File.Name, $issued, (Format-When $due), (Format-Span ($due - $now)))
        if ($one.What -eq 'Base list') { $listText = ' Its revocation list is current: the next update is due {0}.{1}' -f (Format-When $due), $listText }
    }
}
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output ('Result: {0}: {1}.{2}' -f $name, ($problems -join '; '), $listText)
    exit 1
}
Write-Output ('Result: the certification authority {0} runs and {1}.{2}' -f $name, $certificateText, $listText)
exit 0
