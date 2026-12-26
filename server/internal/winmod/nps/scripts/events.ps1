Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Get-NpsServiceState {
    $s = Get-Service -Name 'IAS' -ErrorAction SilentlyContinue
    if ($null -eq $s) {
        Write-Result $false $null 'module_missing' 'Network Policy Server is not installed on this computer.'
        exit 0
    }
    return ([string]$s.Status).ToLowerInvariant()
}
function Get-Cut($text, $max) {
    $t = [string]$text
    if ($t.Length -gt $max) { return $t.Substring(0, $max) }
    return $t
}
# NPS keeps its configuration in one XML file that also holds the RADIUS shared secrets in clear text, and its export
# commands cannot leave them out. So the file is read here, in memory, only the values named below are taken from it,
# and no node, element text or parser message ever reaches the output.
function Get-NpsConfig {
    $x = New-Object System.Xml.XmlDocument
    $x.XmlResolver = $null
    $x.Load((Join-Path ([Environment]::SystemDirectory) 'ias\ias.xml'))
    $root = $x.SelectSingleNode('/Root/Children/Microsoft_Internet_Authentication_Service/Children')
    if ($null -eq $root) { throw 'no configuration' }
    return $root
}
function Get-Items($node, $path) {
    return @($node.SelectNodes($path + '/Children/*'))
}
function Get-Values($item, $name) {
    return @($item.SelectNodes('Properties/' + $name) | ForEach-Object { [string]$_.InnerText })
}
function Get-Value($item, $name) {
    $v = @(Get-Values $item $name)
    if ($v.Count -eq 0) { return '' }
    return $v[0]
}
function Get-Number($item, $name) {
    $n = 0
    if ([int]::TryParse((Get-Value $item $name), [ref]$n)) { return $n }
    return 0
}
function Test-Flag($item, $name, $default) {
    $v = Get-Value $item $name
    if ($v -eq '') { return $default }
    return ($v -eq '1')
}
# Whether the security log records NPS decisions (events 6272 and 6273). The subcategory is named by its GUID so that
# the language of the computer does not matter for finding it; a setting worded in another language reads as unknown.
function Get-NpsAudit {
    $unknown = @{ success = $null; failure = $null }
    try {
        $lines = @(& auditpol.exe /get '/subcategory:{0CCE9243-69AE-11D9-BED3-505054503030}' /r)
        $line = @($lines | Where-Object { $_ -match '0CCE9243-69AE-11D9-BED3-505054503030' })
        if ($line.Count -eq 0) { return $unknown }
        switch (($line[0] -split ',')[4]) {
            'Success and Failure' { return @{ success = $true; failure = $true } }
            'Success' { return @{ success = $true; failure = $false } }
            'Failure' { return @{ success = $false; failure = $true } }
            'No Auditing' { return @{ success = $false; failure = $false } }
        }
        return $unknown
    } catch {
        return $unknown
    }
}

# The last decisions NPS wrote to the Security log: 6272 access granted, 6273 access denied.
function Get-Field($fields, $name) {
    $v = [string]$fields[$name]
    if ($v -eq '-') { return '' }
    return (Get-Cut $v 200)
}

try {
    $null = Get-NpsServiceState
    $audit = Get-NpsAudit
    $found = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = @(6272, 6273) } -MaxEvents 50)
    } catch {
        if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') { throw }
    }
    $events = @($found | ForEach-Object {
            $xml = [xml]$_.ToXml()
            $f = @{}
            foreach ($d in $xml.Event.EventData.ChildNodes) { $f[[string]$d.GetAttribute('Name')] = [string]$d.InnerText }
            $user = Get-Field $f 'FullyQualifiedSubjectUserName'
            if ($user -eq '') { $user = Get-Field $f 'SubjectUserName' }
            if ($user -eq '') { $user = Get-Field $f 'SubjectMachineName' }
            $code = $null
            $n = 0
            if ([int]::TryParse((Get-Field $f 'ReasonCode'), [ref]$n)) { $code = $n }
            [ordered]@{
                time = $_.TimeCreated.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                granted = ($_.Id -eq 6272)
                user = $user
                client = (Get-Field $f 'ClientName')
                clientAddress = (Get-Field $f 'ClientIPAddress')
                portType = (Get-Field $f 'NASPortType')
                callingStation = (Get-Field $f 'CallingStationID')
                requestPolicy = (Get-Field $f 'ProxyPolicyName')
                policy = (Get-Field $f 'NetworkPolicyName')
                authType = (Get-Field $f 'AuthenticationType')
                reasonCode = $code
                reason = (Get-Field $f 'Reason')
            }
        })
    Write-Result $true ([ordered]@{ auditSuccess = $audit.success; auditFailure = $audit.failure; events = $events }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the NPS security events failed: ' + $_.Exception.GetType().Name)
}
