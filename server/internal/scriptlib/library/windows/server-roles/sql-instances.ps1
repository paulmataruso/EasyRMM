<#
.SYNOPSIS
Lists the SQL Server instances on this computer with their edition, version, patch level, services and TCP port, without signing in to SQL Server.

.DESCRIPTION
EasyRMM built-in script win.server.sql-instances. Read-only. It reads the registry and the services only.
Exit code 0 always: a computer without SQL Server is an answer, not a failure.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Value {
    # One value of a registry key as text; '' when the key or the value is not there.
    param([string]$Key, [string]$Name)
    $item = Get-Item -LiteralPath $Key -ErrorAction SilentlyContinue
    if ($null -eq $item) { return '' }
    "$($item.GetValue($Name))".Trim()
}

function Get-Product {
    # The product a version number belongs to: 15.0.2000.5 is SQL Server 2019.
    param([string]$Version)
    $parsed = $null
    if (-not [version]::TryParse($Version, [ref]$parsed)) { return '' }
    switch ($parsed.Major) {
        9 { 'SQL Server 2005' }
        10 { if ($parsed.Minor -ge 50) { 'SQL Server 2008 R2' } else { 'SQL Server 2008' } }
        11 { 'SQL Server 2012' }
        12 { 'SQL Server 2014' }
        13 { 'SQL Server 2016' }
        14 { 'SQL Server 2017' }
        15 { 'SQL Server 2019' }
        16 { 'SQL Server 2022' }
        17 { 'SQL Server 2025' }
        default { 'SQL Server (version {0})' -f $parsed.Major }
    }
}

function Get-ServiceFacts {
    # What the service manager and the registry say of a service; nothing when it is not installed. The name is
    # looked up as it is, never as a pattern. WMI is not asked: it may not answer on a computer in trouble.
    param([string]$Name)
    $service = Get-Service -Name ([WildcardPattern]::Escape($Name)) -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $service) { return $null }
    $settings = Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\{0}' -f $Name) -ErrorAction SilentlyContinue
    $delayed = ($null -ne $settings -and $settings.PSObject.Properties['DelayedAutostart'] -and $settings.DelayedAutostart -eq 1)
    $startup = switch ("$($service.StartType)") {
        'Automatic' { if ($delayed) { 'automatic (delayed)' } else { 'automatic' } }
        'Manual' { 'manual' }
        'Disabled' { 'disabled' }
        default { "$($service.StartType)".ToLowerInvariant() }
    }
    $account = ''
    if ($null -ne $settings -and $settings.PSObject.Properties['ObjectName']) { $account = "$($settings.ObjectName)" }
    [pscustomobject]@{
        State   = "$($service.Status)".ToLowerInvariant()
        Startup = $startup
        Account = $account
        # Set to start by itself, and not running: an instance that should be up and is not.
        Down    = ("$($service.StartType)" -eq 'Automatic' -and "$($service.Status)" -ne 'Running')
    }
}

# Setup lists the database engine's instances by name, with the folder name ("instance ID") of each. A 64-bit
# Windows keeps the 32-bit instances apart.
$roots = @(
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'; Bits = '' }
    @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Microsoft SQL Server'; Bits = '32-bit' }
)
$instances = @()
foreach ($root in $roots) {
    $list = Get-Item -LiteralPath (Join-Path $root.Path 'Instance Names\SQL') -ErrorAction SilentlyContinue
    if ($null -eq $list) { continue }
    foreach ($name in @($list.GetValueNames() | Sort-Object)) {
        $id = "$($list.GetValue($name))".Trim()
        if ($name -eq '' -or $id -eq '') { continue }
        $instances += [pscustomobject]@{ Name = $name; Id = $id; Root = $root.Path; Bits = $root.Bits }
    }
}
if ($instances.Count -eq 0) {
    Write-Output 'Result: no SQL Server instance is installed on this computer, so there is nothing to list.'
    exit 0
}

$softwareRows = @()
$serviceRows = @()
$summary = @()
$down = @()
foreach ($instance in $instances) {
    $base = Join-Path $instance.Root $instance.Id
    $setup = Join-Path $base 'Setup'
    $edition = Get-Value $setup 'Edition'
    $version = Get-Value $setup 'Version'
    # The version is that of the release or service pack; the patch level is what the updates since made of it.
    $patchLevel = Get-Value $setup 'PatchLevel'
    $product = Get-Product $(if ($version -ne '') { $version } else { $patchLevel })
    $clustered = (Get-Value $setup 'SqlCluster') -eq '1'

    $tcp = Join-Path $base 'MSSQLServer\SuperSocketNetLib\Tcp'
    $port = ''
    if ((Get-Value $tcp 'Enabled') -eq '0') {
        $port = 'TCP is off'
    } else {
        $fixed = Get-Value (Join-Path $tcp 'IPAll') 'TcpPort'
        $dynamic = Get-Value (Join-Path $tcp 'IPAll') 'TcpDynamicPorts'
        if ($fixed -ne '') {
            $port = $fixed
        } elseif ($dynamic -ne '' -and $dynamic -ne '0') {
            $port = '{0} (dynamic)' -f $dynamic
        } elseif ($dynamic -eq '0') {
            $port = 'dynamic, not yet chosen'
        }
    }
    $softwareRows += [pscustomobject]@{
        Instance      = $instance.Name
        Product       = $product
        Edition       = $edition
        Version       = $version
        'Patch level' = $patchLevel
        'TCP port'    = $port
        Notes         = (@($instance.Bits, $(if ($clustered) { 'clustered' })) | Where-Object { $_ }) -join ', '
    }

    # The default instance's services have fixed names; a named instance's carry its name.
    if ($instance.Name -eq 'MSSQLSERVER') {
        $engineName = 'MSSQLSERVER'
        $agentName = 'SQLSERVERAGENT'
    } else {
        $engineName = 'MSSQL$' + $instance.Name
        $agentName = 'SQLAgent$' + $instance.Name
    }
    $engine = Get-ServiceFacts $engineName
    $agent = Get-ServiceFacts $agentName
    $engineState = 'not installed'
    if ($null -ne $engine) {
        $engineState = $engine.State
        if ($engine.Down) { $down += $instance.Name }
    }
    $serviceRows += [pscustomobject]@{
        Instance        = $instance.Name
        Service         = $engineName
        State           = $engineState
        Startup         = if ($null -ne $engine) { $engine.Startup } else { '' }
        Account         = if ($null -ne $engine) { $engine.Account } else { '' }
        'Agent service' = $agentName
        'Agent state'   = if ($null -ne $agent) { $agent.State } else { 'not installed' }
        'Agent startup' = if ($null -ne $agent) { $agent.Startup } else { '' }
    }
    $level = $patchLevel
    if ($level -eq '') { $level = $version }
    $facts = @(("$product $edition").Trim(), $level, ('service ' + $engineState) | Where-Object { $_ })
    $summary += '{0} ({1})' -f $instance.Name, ($facts -join ', ')
}

Write-Output '== Instances =='
Write-Table $softwareRows
Write-Output ''
Write-Output '== Services =='
Write-Table $serviceRows
$browser = Get-ServiceFacts 'SQLBrowser'
if ($null -eq $browser) {
    Write-Output 'SQL Server Browser: not installed.'
} else {
    Write-Output ('SQL Server Browser: {0}, {1}.' -f $browser.State, $browser.Startup)
}
Write-Output ''

$result = 'Result: {0} SQL Server instances: {1}.' -f $instances.Count, ($summary -join '; ')
if ($down.Count -gt 0) { $result += ' ATTENTION: set to start automatically and not running: {0}.' -f ($down -join ', ') }
Write-Output $result
exit 0
