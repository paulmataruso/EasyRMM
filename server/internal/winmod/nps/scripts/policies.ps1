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

$names = @{}
# A group condition holds SIDs; each is shown by name where the computer can look it up.
function Get-AccountName($sid) {
    if (-not $names.ContainsKey($sid)) {
        try {
            $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
            $names[$sid] = $id.Translate([System.Security.Principal.NTAccount]).Value
        } catch {
            $names[$sid] = $sid
        }
    }
    return $names[$sid]
}
function Get-Conditions($item) {
    return @(@(Get-Values $item 'msNPConstraint') | Select-Object -First 12 | ForEach-Object {
            $text = $_
            foreach ($m in [regex]::Matches($text, 'S-1-[0-9-]+')) { $text = $text.Replace($m.Value, (Get-AccountName $m.Value)) }
            Get-Cut $text 300
        })
}
# A policy's settings are a profile of the same name, kept beside the policies.
function Get-ProfileOf($policy, $profiles) {
    $want = Get-Value $policy 'msNPAction'
    foreach ($candidate in $profiles) { if ($candidate.GetAttribute('name') -ceq $want) { return $candidate } }
    return $policy
}

try {
    $null = Get-NpsServiceState
    $root = Get-NpsConfig
    $netProfiles = @(Get-Items $root 'RadiusProfiles')
    $net = @(Get-Items $root 'NetworkPolicy' | Sort-Object { Get-Number $_ 'msNPSequence' })
    $network = @($net | Select-Object -First 60 | ForEach-Object {
            $settings = Get-ProfileOf $_ $netProfiles
            $access = switch (Get-Value $settings 'msNPAllowDialin') { '1' { 'grant' } '0' { 'deny' } default { '' } }
            [ordered]@{
                name = (Get-Cut $_.GetAttribute('name') 128)
                order = (Get-Number $_ 'msNPSequence')
                enabled = (Test-Flag $_ 'Policy_Enabled' $true)
                access = $access
                conditions = @(Get-Conditions $_)
            }
        })
    $proxyProfiles = @(Get-Items $root 'Proxy_Profiles')
    $proxy = @(Get-Items $root 'Proxy_Policies' | Sort-Object { Get-Number $_ 'msNPSequence' })
    $requests = @($proxy | Select-Object -First 30 | ForEach-Object {
            $settings = Get-ProfileOf $_ $proxyProfiles
            $processing = switch (Get-Value $settings 'msAuthProviderType') { '0' { 'accept' } '1' { 'windows' } '2' { 'forward' } default { '' } }
            $group = ''
            if ($processing -eq 'forward') { $group = Get-Value $settings 'msAuthProviderName' }
            [ordered]@{
                name = (Get-Cut $_.GetAttribute('name') 128)
                order = (Get-Number $_ 'msNPSequence')
                enabled = (Test-Flag $_ 'Policy_Enabled' $true)
                processing = $processing
                serverGroup = (Get-Cut $group 128)
                conditions = @(Get-Conditions $_)
            }
        })
    $allGroups = @(Get-Items $root 'RADIUS_Server_Groups')
    $groups = @($allGroups | Select-Object -First 20 | ForEach-Object {
            [ordered]@{
                name = (Get-Cut $_.GetAttribute('name') 128)
                servers = @(@($_.SelectNodes('Children/*')) | Select-Object -First 10 | ForEach-Object {
                        [ordered]@{
                            address = (Get-Cut (Get-Value $_ 'Address') 128)
                            authPort = (Get-Number $_ 'Server_Authentication_Port')
                            accountingPort = (Get-Number $_ 'Server_Accounting_Port')
                            priority = (Get-Number $_ 'Priority')
                            weight = (Get-Number $_ 'Weight')
                        }
                    })
            }
        })
    $truncated = ($net.Count -gt 60 -or $proxy.Count -gt 30 -or $allGroups.Count -gt 20)
    Write-Result $true ([ordered]@{ networkPolicies = $network; requestPolicies = $requests; serverGroups = $groups; truncated = $truncated }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the NPS policies failed: ' + $_.Exception.GetType().Name)
}
