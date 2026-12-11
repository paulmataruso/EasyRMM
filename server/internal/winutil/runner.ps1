# EasyRMM's runner for the WinUtil items (ADR-0109). Windows PowerShell 5.1 or PowerShell 7, as SYSTEM.
#
# The server puts the request in front of this file as $EasyRmmRequest (base64 of JSON): an action (apply, undo, check) and
# items copied out of the pinned upstream catalog. Nothing is fetched, and nothing the request does not carry is run.
# Output is one line per step, and the last line is the result: EASYRMM-WINUTIL-RESULT-V1 followed by one line of JSON.
#
# HKCU is a user's own hive, and as SYSTEM it is the wrong one. A step that touches a user's profile is run once for each
# user on the computer: for a user who is signed in, in the hive Windows has loaded (HKEY_USERS\<SID>); for one who is not,
# in the hive of the profile, loaded for the time of the run; and for the default profile that new users are made from.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:ResultPrefix = 'EASYRMM-WINUTIL-RESULT-V1 '
$script:Targets = $null
$script:Loaded = @()
$script:ExplorerRefresh = $false
$script:ExplorerRestart = $false

# ---- Upstream's own functions that its data calls (see catalog.go: shimmed). -------------------------------------------

# Get-List is an array of what a request carries, empty when it carries nothing (@($null) has one element).
function Get-List {
    param($Value)
    if ($null -eq $Value) { return ,@() }
    return ,@($Value)
}

function Write-WinUtilLog {
    param([string]$Level, [string]$Component, [string]$Message)
    Write-Host ('[{0}] {1}' -f $Level, $Message)
}
function Invoke-WinutilThemeChange { param($theme) }
function Invoke-WinUtilExplorerUpdate {
    # Windows Explorer is told once, at the end of the run, not once for each step.
    param([string]$action = 'refresh')
    if ($action -eq 'restart') { $script:ExplorerRestart = $true } else { $script:ExplorerRefresh = $true }
}
$sync = @{ ThemeButton = @{ Content = '' } }

# ---- Registry, through .NET so that any hive can be named, and a missing value is told from a missing key. ---------------

function Get-RegBase {
    param([string]$Root)
    switch ($Root) {
        'HKEY_LOCAL_MACHINE' { return [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64') }
        'HKEY_USERS' { return [Microsoft.Win32.RegistryKey]::OpenBaseKey('Users', 'Registry64') }
        default { throw "Unknown registry root $Root" }
    }
}

function Split-KeyName {
    param([string]$KeyName)
    $i = $KeyName.IndexOf('\')
    if ($i -lt 0) { return @($KeyName, '') }
    return @($KeyName.Substring(0, $i), $KeyName.Substring($i + 1))
}

# ConvertTo-KeyName maps one of upstream's paths to a registry key name. A path in HKCU: goes to the hive named by $UserRoot
# (HKEY_USERS\<SID>); a path in HKU: or HKLM: keeps its own hive.
function ConvertTo-KeyName {
    param([string]$Path, [string]$UserRoot)
    if ($Path -match '^(?i)HKLM:\\?(.*)$') { return 'HKEY_LOCAL_MACHINE\' + $Matches[1] }
    if ($Path -match '^(?i)HKU:\\?(.*)$') { return 'HKEY_USERS\' + $Matches[1] }
    if ($Path -match '^(?i)HKCU:\\?(.*)$') {
        if (-not $UserRoot) { throw "$Path needs a user" }
        return $UserRoot + '\' + $Matches[1]
    }
    throw "Unsupported registry path $Path"
}

# Get-KeyTail is the part of a key name that belongs to the key itself. A user's hive is named by SID when Windows has it
# loaded, and by a new random name each time this script loads it from the profile's file, so the name of the hive cannot be
# what an undo matches the saved value on: only the scope and what follows the hive.
function Get-KeyTail {
    param([string]$KeyName, [string]$Scope)
    if ($Scope -eq 'M') { return $KeyName.ToLowerInvariant() }
    $parts = $KeyName -split '\\', 3
    if ($parts.Count -lt 3) { return '' }
    return $parts[2].ToLowerInvariant()
}

function Test-UserPath { param([string]$Path) return ($Path -match '^(?i)HKCU:') }

function Format-RegValue {
    param($Value, [string]$Kind)
    if ($null -eq $Value) { return $null }
    if ($Kind -eq 'DWord') { return ([BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$Value), 0)).ToString() }
    if ($Kind -eq 'QWord') { return ([BitConverter]::ToUInt64([BitConverter]::GetBytes([int64]$Value), 0)).ToString() }
    if ($Kind -eq 'Binary') { return (($Value | ForEach-Object { $_.ToString('x2') }) -join '') }
    if ($Kind -eq 'MultiString') { return ($Value -join "`n") }
    return [string]$Value
}

function Get-RegValue {
    param([string]$KeyName, [string]$Name)
    $parts = Split-KeyName $KeyName
    $base = Get-RegBase $parts[0]
    try {
        $key = $base.OpenSubKey($parts[1])
        if ($null -eq $key) { return @{ Exists = $false } }
        try {
            if (@($key.GetValueNames()) -notcontains $Name) { return @{ Exists = $false } }
            $kind = $key.GetValueKind($Name).ToString()
            $raw = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            return @{ Exists = $true; Type = $kind; Value = (Format-RegValue $raw $kind) }
        } finally { $key.Close() }
    } finally { $base.Close() }
}

function Set-RegValue {
    param([string]$KeyName, [string]$Name, [string]$Type, [string]$Value)
    $parts = Split-KeyName $KeyName
    $base = Get-RegBase $parts[0]
    try {
        $key = $base.CreateSubKey($parts[1])
        try {
            switch ($Type) {
                'DWord' { $key.SetValue($Name, [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Value), 0), 'DWord') }
                'QWord' { $key.SetValue($Name, [BitConverter]::ToInt64([BitConverter]::GetBytes([uint64]$Value), 0), 'QWord') }
                'ExpandString' { $key.SetValue($Name, $Value, 'ExpandString') }
                'MultiString' { $key.SetValue($Name, [string[]]($Value -split "`n"), 'MultiString') }
                'Binary' { $key.SetValue($Name, [byte[]]($Value -split '(?<=\G..)(?=.)' | Where-Object { $_ } | ForEach-Object { [Convert]::ToByte($_, 16) }), 'Binary') }
                default { $key.SetValue($Name, $Value, 'String') }
            }
        } finally { $key.Close() }
    } finally { $base.Close() }
}

function Remove-RegValue {
    param([string]$KeyName, [string]$Name)
    $parts = Split-KeyName $KeyName
    $base = Get-RegBase $parts[0]
    try {
        $key = $base.OpenSubKey($parts[1], $true)
        if ($null -eq $key) { return }
        try { if (@($key.GetValueNames()) -contains $Name) { $key.DeleteValue($Name) } } finally { $key.Close() }
    } finally { $base.Close() }
}

# ---- Users: every profile on the computer. ------------------------------------------------------------------------------

function Get-UserTargets {
    param([bool]$IncludeDefault)
    $targets = @()
    $listKey = 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    $base = Get-RegBase 'HKEY_LOCAL_MACHINE'
    $users = Get-RegBase 'HKEY_USERS'
    try {
        $loadedNames = @($users.GetSubKeyNames())
        $list = $base.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList')
        if ($null -eq $list) { return @() }
        try {
            foreach ($sid in $list.GetSubKeyNames()) {
                if ($sid -notmatch '^S-1-(5-21|12-1)-[\d-]+$') { continue }
                $sub = $list.OpenSubKey($sid)
                try { $dir = [string]$sub.GetValue('ProfileImagePath') } finally { $sub.Close() }
                if (-not $dir) { continue }
                $dir = [Environment]::ExpandEnvironmentVariables($dir)
                if ($loadedNames -contains $sid) {
                    $targets += @{ Scope = $sid; Root = 'HKEY_USERS\' + $sid; Dir = $dir; Kind = 'loaded' }
                } elseif (Test-Path -LiteralPath (Join-Path $dir 'NTUSER.DAT')) {
                    $targets += @{ Scope = $sid; Root = $null; Dir = $dir; Kind = 'offline'; Hive = (Join-Path $dir 'NTUSER.DAT') }
                }
            }
            if ($IncludeDefault) {
                $d = [string]$list.GetValue('Default')
                $d = [Environment]::ExpandEnvironmentVariables($d)
                if ($d -and (Test-Path -LiteralPath (Join-Path $d 'NTUSER.DAT'))) {
                    $targets += @{ Scope = 'default'; Root = $null; Dir = $d; Kind = 'default'; Hive = (Join-Path $d 'NTUSER.DAT') }
                }
            }
        } finally { $list.Close() }
    } finally { $users.Close(); $base.Close() }
    return $targets
}

function Mount-UserHive {
    param($Target)
    if ($Target.Root) { return $true }
    $name = 'EasyRMM_' + ([guid]::NewGuid().ToString('N').Substring(0, 12))
    $out = & reg.exe load ('HKU\' + $name) $Target.Hive 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host ("  The profile of {0} could not be opened ({1}); it is left as it is." -f $Target.Scope, (($out | Out-String).Trim()))
        return $false
    }
    $Target.Root = 'HKEY_USERS\' + $name
    $script:Loaded += $name
    return $true
}

function Dismount-UserHives {
    if ($script:Loaded.Count -eq 0) { return }
    [gc]::Collect(); [gc]::WaitForPendingFinalizers()
    foreach ($name in $script:Loaded) {
        for ($i = 0; $i -lt 5; $i++) {
            $null = & reg.exe unload ('HKU\' + $name) 2>&1
            if ($LASTEXITCODE -eq 0) { break }
            Start-Sleep -Milliseconds 400
            [gc]::Collect()
        }
        if ($LASTEXITCODE -ne 0) { Write-Host "  A profile's hive ($name) could not be unloaded; Windows unloads it when this process ends." }
    }
    $script:Loaded = @()
}

function Get-WuTargets {
    param([bool]$IncludeDefault)
    if ($null -eq $script:Targets) {
        $script:Targets = @(Get-UserTargets $IncludeDefault)
        $ready = @()
        foreach ($t in $script:Targets) { if (Mount-UserHive $t) { $ready += $t } }
        $script:Targets = $ready
    }
    return $script:Targets
}

# ---- Services, optional features, packaged apps. -------------------------------------------------------------------------

function Get-SvcStart {
    param([string]$Name)
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $s) { return $null }
    return $s.StartType.ToString()
}

function Set-SvcStart {
    param([string]$Name, [string]$Start)
    Set-Service -Name $Name -StartupType $Start
    if ($Start -eq 'Disabled') {
        $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($s -and $s.Status -eq 'Running') { Stop-Service -Name $Name -Force -ErrorAction SilentlyContinue }
    }
}

function Get-FeatureState {
    param([string]$Name)
    $f = Get-WindowsOptionalFeature -Online -FeatureName $Name -ErrorAction SilentlyContinue
    if ($null -eq $f) { return $null }
    return $f.State.ToString()
}

function Set-FeatureState {
    param([string]$Name, [bool]$Enable)
    # True when Windows needs a restart to finish enabling it: its programs are not on the computer until then.
    if ($Enable) { $r = Enable-WindowsOptionalFeature -Online -FeatureName $Name -All -NoRestart; return [bool]($r -and $r.RestartNeeded) }
    else { $null = Disable-WindowsOptionalFeature -Online -FeatureName $Name -NoRestart }
}

function Test-AppxPresent {
    param([string]$Id)
    return [bool](@(Get-AppxPackage -AllUsers -Name $Id -ErrorAction SilentlyContinue).Count -gt 0 -or
        @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq $Id }).Count -gt 0)
}

function Remove-AppxById {
    param([string]$Id)
    Get-AppxPackage -AllUsers -Name $Id -ErrorAction SilentlyContinue | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
    Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq $Id } |
        Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Out-Null
}

# ---- DNS. ----------------------------------------------------------------------------------------------------------------

function Get-DnsAdapters {
    return @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.InterfaceType -ne 24 -and $_.InterfaceType -ne 131 })
}

function Get-DnsFacts {
    # Each adapter's IPv4 servers and whether they came from DHCP (no NameServer of the adapter's own).
    $out = @()
    foreach ($a in Get-DnsAdapters) {
        $servers = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
        $own = [string](Get-ItemProperty -LiteralPath ('Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $a.InterfaceGuid) -Name NameServer -ErrorAction SilentlyContinue).NameServer
        $out += @{ Name = $a.Name; Index = $a.ifIndex; Servers = $servers; Dhcp = [string]::IsNullOrEmpty($own) }
    }
    return $out
}

function Test-DnsState {
    param($Dns)
    $facts = @(Get-DnsFacts)
    if ($facts.Count -eq 0) { return 'unknown' }
    $ok = 0
    foreach ($f in $facts) {
        if ($Dns.reset) { if ($f.Dhcp) { $ok++ } }
        elseif ($f.Servers.Count -ge 2 -and $f.Servers[0] -eq $Dns.primary -and $f.Servers[1] -eq $Dns.secondary) { $ok++ }
    }
    if ($ok -eq $facts.Count) { return 'on' }
    return 'off'
}

function Set-DnsState {
    param($Dns)
    foreach ($a in Get-DnsAdapters) {
        if ($Dns.reset) { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses }
        else {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses @($Dns.primary, $Dns.secondary)
            Write-Host ("  {0}: {1}, {2}" -f $a.Name, $Dns.primary, $Dns.secondary)
        }
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
}

# ---- Steps that upstream keeps in its compiled code: short ones of our own. ----------------------------------------------

function Invoke-WuFix {
    param([string]$Key, [bool]$Undo)
    switch ($Key) {
        'WPFFixesUpdate' {
            $svcs = 'wuauserv', 'cryptSvc', 'bits', 'msiserver'
            foreach ($s in $svcs) { Stop-Service -Name $s -Force -ErrorAction SilentlyContinue }
            $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
            foreach ($p in @("$env:SystemRoot\SoftwareDistribution", "$env:SystemRoot\System32\catroot2")) {
                if (Test-Path -LiteralPath $p) { Rename-Item -LiteralPath $p -NewName ((Split-Path $p -Leaf) + ".bak-$stamp") -ErrorAction Stop; Write-Host "  Renamed $p" }
            }
            foreach ($s in $svcs) { Start-Service -Name $s -ErrorAction SilentlyContinue }
        }
        'WPFFixesNetwork' {
            & ipconfig.exe /flushdns | Out-Host
            & netsh.exe winsock reset | Out-Host
            & netsh.exe int ip reset | Out-Host
        }
        'WPFFixesNTPPool' {
            if ($Undo) {
                & w32tm.exe /config /manualpeerlist:'time.windows.com' /syncfromflags:manual /update | Out-Host
            } else {
                & w32tm.exe /config /manualpeerlist:'0.pool.ntp.org 1.pool.ntp.org 2.pool.ntp.org 3.pool.ntp.org' /syncfromflags:manual /update | Out-Host
            }
            Restart-Service -Name w32time -ErrorAction SilentlyContinue
            & w32tm.exe /resync /force 2>&1 | Out-Host
        }
        'WPFPanelDISM' {
            & sfc.exe /scannow | Out-Host
            & DISM.exe /Online /Cleanup-Image /RestoreHealth | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "DISM ended with exit code $LASTEXITCODE" }
        }
        'WPFWinUtilSSHServer' {
            if ($Undo) {
                Stop-Service -Name sshd -Force -ErrorAction SilentlyContinue
                Set-Service -Name sshd -StartupType Disabled -ErrorAction SilentlyContinue
            } else {
                $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
                if ($null -eq $cap) { throw 'The OpenSSH server capability is not offered on this Windows.' }
                if ($cap.State -ne 'Installed') { $null = Add-WindowsCapability -Online -Name $cap.Name }
                Set-Service -Name sshd -StartupType Automatic
                Start-Service -Name sshd
            }
        }
        'WPFAddUltPerf' {
            if ($Undo) {
                & powercfg.exe /setactive SCHEME_BALANCED | Out-Host
                $plans = & powercfg.exe /list
                foreach ($line in $plans) { if ($line -match 'Ultimate Performance' -and $line -match '([0-9a-f]{8}-[0-9a-f-]{27})') { & powercfg.exe /delete $Matches[1] | Out-Host } }
            } else {
                $dup = & powercfg.exe /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61
                if ($dup -match '([0-9a-f]{8}-[0-9a-f-]{27})') { & powercfg.exe /setactive $Matches[1] | Out-Host } else { throw 'powercfg did not make the plan.' }
            }
        }
        'WPFRemoveUltPerf' {
            & powercfg.exe /setactive SCHEME_BALANCED | Out-Host
            $plans = & powercfg.exe /list
            foreach ($line in $plans) { if ($line -match 'Ultimate Performance' -and $line -match '([0-9a-f]{8}-[0-9a-f-]{27})') { & powercfg.exe /delete $Matches[1] | Out-Host } }
        }
        default { throw "There is no step named $Key." }
    }
}

# ---- Running one upstream script step, as one user or as the computer. ---------------------------------------------------

function Invoke-WuScript {
    param([string]$Text, $Target)
    $saved = @{}
    $restoreDrive = $false
    try {
        if ($Target) {
            foreach ($n in 'LocalAppData', 'AppData', 'UserProfile', 'UserName', 'OneDrive') { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
            $env:UserProfile = $Target.Dir
            $env:AppData = Join-Path $Target.Dir 'AppData\Roaming'
            $env:LocalAppData = Join-Path $Target.Dir 'AppData\Local'
            $env:UserName = Split-Path $Target.Dir -Leaf
            $env:OneDrive = Join-Path $Target.Dir 'OneDrive'
            Remove-PSDrive -Name HKCU -Scope Global -Force -ErrorAction SilentlyContinue
            $null = New-PSDrive -Name HKCU -PSProvider Registry -Root $Target.Root -Scope Global
            $restoreDrive = $true
        }
        $sb = [scriptblock]::Create($Text)
        $ErrorActionPreference = 'Continue'
        & $sb 2>&1 | Out-Host
    } finally {
        $ErrorActionPreference = 'Stop'
        if ($restoreDrive) {
            Remove-PSDrive -Name HKCU -Scope Global -Force -ErrorAction SilentlyContinue
            $null = New-PSDrive -Name HKCU -PSProvider Registry -Root 'HKEY_CURRENT_USER' -Scope Global
            foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
        }
    }
}

# ---- Items. --------------------------------------------------------------------------------------------------------------

# Get-Verdict is the state of an item from how many of its parts are as the item sets them.
function Get-Verdict {
    param([int]$Total, [int]$Matching)
    if ($Total -eq 0) { return 'unknown' }
    if ($Matching -eq $Total) { return 'on' }
    if ($Matching -eq 0) { return 'off' }
    return 'mixed'
}

function Get-RegTargets {
    # The (scope, key name) pairs a registry step covers: one for the computer, one per user for HKCU.
    param($Step, [bool]$IncludeDefault)
    if (Test-UserPath $Step.path) {
        $r = @()
        foreach ($t in (Get-WuTargets $IncludeDefault)) {
            if ($t.Kind -eq 'default' -and -not $IncludeDefault) { continue }
            $r += @{ Scope = $t.Scope; Key = (ConvertTo-KeyName $Step.path $t.Root) }
        }
        return $r
    }
    return @(@{ Scope = 'M'; Key = (ConvertTo-KeyName $Step.path $null) })
}

function Test-WuItem {
    param($Item)
    $total = 0; $match = 0
    foreach ($s in (Get-List $Item.registry)) {
        foreach ($t in (Get-RegTargets $s $false)) {
            $total++
            $v = Get-RegValue $t.Key $s.name
            if ($null -eq $s.want) { if (-not $v.Exists) { $match++ } }
            elseif ($v.Exists -and $v.Value -eq [string]$s.want) { $match++ }
        }
    }
    foreach ($s in (Get-List $Item.services)) {
        $cur = Get-SvcStart $s.name
        if ($null -eq $cur) { continue }
        $total++
        if ($cur -eq $s.want) { $match++ }
    }
    foreach ($f in (Get-List $Item.features)) {
        $st = Get-FeatureState $f
        if ($null -eq $st) { continue }
        $total++
        if ($st -eq 'Enabled') { $match++ }
    }
    foreach ($a in (Get-List $Item.appx)) {
        $total++
        if (-not (Test-AppxPresent $a)) { $match++ }
    }
    if ($Item.dns) { return (Test-DnsState $Item.dns) }
    return (Get-Verdict $total $match)
}

function Add-Saved {
    param($List, [string]$Kind, [string]$Scope, [string]$Key, [string]$Name, $Cur)
    $e = @{ k = $Kind; s = $Scope; p = $Key; n = $Name }
    if ($Cur.Exists) { $e.x = $true; $e.t = $Cur.Type; $e.v = $Cur.Value } else { $e.x = $false }
    $null = $List.Add($e)
}

function Invoke-WuItem {
    param($Item, [string]$Action)
    $undo = ($Action -eq 'undo')
    $saved = New-Object System.Collections.ArrayList
    $script:CurrentSaved = $saved
    $savedIn = (Get-List $Item.saved)
    $notes = @()
    $name = if ($Item.probe) { $Item.probe } else { $Item.key }
    foreach ($s in (Get-List $Item.services)) {
        $cur = Get-SvcStart $s.name
        if ($null -eq $cur) { continue }
        if ($undo) {
            $back = $s.orig
            foreach ($e in $savedIn) { if ($e.k -eq 's' -and $e.n -eq $s.name) { $back = $e.v } }
            if ($back) { Set-SvcStart $s.name $back; Write-Host ("  Service {0}: {1}" -f $s.name, $back) }
        } else {
            $null = $saved.Add(@{ k = 's'; n = $s.name; v = $cur })
            if ($cur -ne $s.want) { Set-SvcStart $s.name $s.want; Write-Host ("  Service {0}: {1}" -f $s.name, $s.want) }
        }
    }
    $restartFor = @()
    foreach ($f in (Get-List $Item.features)) {
        $cur = Get-FeatureState $f
        if ($null -eq $cur) { Write-Host "  The feature $f is not on this Windows."; continue }
        if ($undo) { if ($cur -eq 'Enabled') { Set-FeatureState $f $false; Write-Host "  Feature ${f}: disabled" } }
        elseif ($cur -ne 'Enabled') {
            if (Set-FeatureState $f $true) { $restartFor += $f; Write-Host "  Feature ${f}: enabled; it needs a restart of Windows to finish" }
            else { Write-Host "  Feature ${f}: enabled" }
        }
    }
    foreach ($s in (Get-List $Item.registry)) {
        foreach ($t in (Get-RegTargets $s $true)) {
            $cur = Get-RegValue $t.Key $s.name
            if ($undo) {
                $sv = $null
                $tail = Get-KeyTail $t.Key $t.Scope
                foreach ($e in $savedIn) { if ($e.k -eq 'r' -and $e.s -eq $t.Scope -and $e.n -eq $s.name -and (Get-KeyTail ([string]$e.p) $t.Scope) -eq $tail) { $sv = $e } }
                if ($sv) {
                    if ($sv.x) { Set-RegValue $t.Key $s.name $sv.t ([string]$sv.v) } else { Remove-RegValue $t.Key $s.name }
                } elseif ($s.hasOrig) {
                    if ($null -eq $s.orig) { Remove-RegValue $t.Key $s.name } else { Set-RegValue $t.Key $s.name $s.type ([string]$s.orig) }
                } else { $notes += "$($s.name) has no value to go back to" }
            } else {
                Add-Saved $saved 'r' $t.Scope $t.Key $s.name $cur
                if ($null -eq $s.want) { Remove-RegValue $t.Key $s.name } else { Set-RegValue $t.Key $s.name $s.type ([string]$s.want) }
            }
        }
    }
    $steps = if ($undo) { (Get-List $Item.undo) } else { (Get-List $Item.invoke) }
    if ($restartFor.Count -gt 0 -and $steps.Count -gt 0) {
        # The programs a feature brings (such as nfsadmin) are not there until Windows restarts, so the steps that use them
        # would only fail; say so instead and leave them for the apply that follows the restart.
        $notes += ("Windows must restart to finish enabling {0}; the steps that follow need it and were not run. Restart the computer and apply again." -f ($restartFor -join ', '))
        $steps = @()
    }
    foreach ($st in $steps) {
        if ($null -eq $st -or -not $st.text) { continue }
        if ($st.perUser) {
            foreach ($t in (Get-WuTargets $true)) { Invoke-WuScript $st.text $t }
        } else { Invoke-WuScript $st.text $null }
    }
    if ($Item.fix) { Invoke-WuFix $Item.fix $undo }
    if ($Item.dns) { Set-DnsState $Item.dns }
    foreach ($a in (Get-List $Item.appx)) {
        if (-not $undo) { Remove-AppxById $a; Write-Host "  Removed $a" }
    }
    if ($Item.explorer) { $script:ExplorerRefresh = $true }
    return @{ Saved = $saved; Notes = $notes }
}

function Complete-Explorer {
    # Tell the people signed in that settings changed; restart Explorer for the ones that need it. Windows starts it again.
    if (-not ($script:ExplorerRefresh -or $script:ExplorerRestart)) { return }
    if (@(Get-Process -Name explorer -ErrorAction SilentlyContinue).Count -eq 0) { return }
    try {
        Add-Type -Namespace EasyRmm -Name Broadcast -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Auto)] public static extern System.IntPtr SendMessageTimeout(System.IntPtr hWnd, uint Msg, System.UIntPtr wParam, string lParam, uint flags, uint timeout, out System.UIntPtr result);' -ErrorAction SilentlyContinue
        $r = [UIntPtr]::Zero
        $null = [EasyRmm.Broadcast]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'ImmersiveColorSet', 2, 3000, [ref]$r)
        Write-Host 'Told the signed-in users that settings changed.'
    } catch { Write-Host "Could not broadcast the change: $($_.Exception.Message)" }
    if ($script:ExplorerRestart) {
        Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
        Write-Host 'Restarted Windows Explorer; Windows starts it again.'
    }
}

function Invoke-WinUtilRunner {
    param([string]$Encoded)
    $req = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Encoded)) | ConvertFrom-Json
    $action = [string]$req.action
    Write-Host ("WinUtil {0}, catalog {1}" -f $action, $req.catalog)
    $results = @()
    $failed = 0; $worked = 0
    try {
        if ($req.restorePoint -and $action -eq 'apply') {
            Write-Host 'Restore point'
            try { $null = Invoke-WuItem $req.restorePoint 'apply' }
            catch { Write-Host "  The restore point could not be made: $($_.Exception.Message). Nothing was changed."; throw }
        }
        foreach ($item in @($req.items)) {
            $name = if ($item.probe) { $item.probe } else { $item.key }
            $r = @{ key = $name; state = 'unknown' }
            $script:CurrentSaved = $null
            if ($item.choice) { $r.choice = [string]$item.choice }
            try {
                if ($action -eq 'check') {
                    $r.state = Test-WuItem $item
                } else {
                    Write-Host ("{0} {1}" -f $action, $name)
                    $o = Invoke-WuItem $item $action
                    $r.state = Test-WuItem $item
                    if ($action -eq 'apply') { $r.saved = @($o.Saved) }
                    if ($o.Notes.Count -gt 0) { $r.message = ($o.Notes -join '; ') }
                    if ($r.state -eq 'unknown' -and -not $r.message) { $r.message = 'done; this item has nothing to read back' }
                }
                $worked++
            } catch {
                $failed++
                $r.state = 'failed'
                # What was changed before the failure is kept, so that an undo can put it back.
                if ($action -eq 'apply' -and $script:CurrentSaved -and $script:CurrentSaved.Count -gt 0) { $r.saved = @($script:CurrentSaved) }
                $r.message = [string]$_.Exception.Message
                Write-Host ("  FAILED: {0}" -f $r.message)
            }
            $results += $r
        }
        if ($action -ne 'check') { Complete-Explorer }
    } finally {
        Dismount-UserHives
    }
    $out = @{ ok = ($failed -eq 0); action = $action; catalog = [string]$req.catalog; items = @($results) }
    Write-Output ($script:ResultPrefix + (ConvertTo-Json -InputObject $out -Depth 8 -Compress))
    if ($failed -gt 0 -and $worked -eq 0) { exit 1 }
}

if ($null -ne (Get-Variable -Name EasyRmmRequest -ValueOnly -ErrorAction SilentlyContinue)) {
    Invoke-WinUtilRunner $EasyRmmRequest
}
