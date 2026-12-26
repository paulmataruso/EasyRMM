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

# Registered means the computer is in the "RAS and IAS Servers" group (RID 553) of a domain, which lets NPS read the
# dial-in settings of accounts. It is asked of the directory as the computer's own account.
function Get-Registration {
    if (-not [bool](Get-CimInstance Win32_ComputerSystem).PartOfDomain) { return @{ domain = $false; registered = $null } }
    try {
        $find = New-Object System.DirectoryServices.DirectorySearcher
        $find.Filter = '(&(objectCategory=computer)(sAMAccountName=' + [Environment]::MachineName + '$))'
        $me = $find.FindOne()
        if ($null -eq $me) { return @{ domain = $true; registered = $null } }
        $dn = [string]$me.Properties['distinguishedname'][0]
        $safe = $dn.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29')
        $find.Filter = '(&(objectCategory=group)(member=' + $safe + '))'
        $find.PageSize = 200
        foreach ($g in $find.FindAll()) {
            $sid = New-Object System.Security.Principal.SecurityIdentifier(($g.Properties['objectsid'][0]), 0)
            if ($sid.Value.EndsWith('-553')) { return @{ domain = $true; registered = $true } }
        }
        return @{ domain = $true; registered = $false }
    } catch {
        return @{ domain = $true; registered = $null }
    }
}
# Whether SQL logging has a connection string; the string itself can hold a password and is never read out. Only the
# first "name = value" line of netsh is looked at (Connection), whatever the language.
function Test-SqlLogging {
    try {
        $lines = @(& netsh.exe nps show sqllog | Where-Object { $_ -match '=' })
        if ($lines.Count -eq 0) { return $null }
        return (($lines[0].Substring($lines[0].IndexOf('=') + 1)).Trim() -ne '')
    } catch {
        return $null
    }
}

try {
    $state = Get-NpsServiceState
    $reg = Get-Registration
    $audit = Get-NpsAudit
    $root = Get-NpsConfig
    $log = $root.SelectSingleNode('RequestHandlers/Children/Microsoft_Accounting')
    $fileLogging = $false
    $folder = ''
    $newFile = ''
    $discard = $false
    if ($null -ne $log) {
        foreach ($n in @('Log_Accounting_Packets', 'Log_Authentication_Packets', 'Log_Interim_Accounting_Packets', 'Log_Interim_Authentication_Packets')) {
            if (Test-Flag $log $n $false) { $fileLogging = $true }
        }
        $folder = Get-Value $log 'Log_File_Directory'
        if ($folder -eq '') { $folder = '%SystemRoot%\System32\LogFiles' }
        $newFile = switch (Get-Number $log 'New_Log_Frequency') { 1 { 'daily' } 2 { 'weekly' } 3 { 'monthly' } 4 { 'by size' } default { 'never' } }
        $discard = Test-Flag $log 'Discard_On_Failure' $false
    }
    Write-Result $true ([ordered]@{
            serviceState = $state
            domainJoined = $reg.domain
            registered = $reg.registered
            auditSuccess = $audit.success
            auditFailure = $audit.failure
            fileLogging = $fileLogging
            logFolder = (Get-Cut $folder 260)
            logNewFile = $newFile
            discardOnLogFailure = $discard
            sqlLogging = (Test-SqlLogging)
        }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the Network Policy Server state failed: ' + $_.Exception.GetType().Name)
}
