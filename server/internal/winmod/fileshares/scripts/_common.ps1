function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Stop-Result($code, $message) {
    Write-Result $false $null $code $message
    exit 0
}
function Get-Prop($o, $name) {
    if ($null -ne $o -and $null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}
function Get-Number($v) {
    if ($null -eq $v) { return $null }
    try { return [int64]$v } catch { return $null }
}
function Assert-Smb {
    if (-not (Get-Command -Name Get-SmbShare -ErrorAction SilentlyContinue)) {
        Stop-Result 'module_missing' 'The SMB share cmdlets are not available on this computer.'
    }
    $svc = Get-Service -Name LanmanServer -ErrorAction SilentlyContinue
    if ($null -eq $svc) { Stop-Result 'module_missing' 'The Server service is not installed on this computer.' }
    if ($svc.Status -ne 'Running') { Stop-Result 'service_stopped' 'The Server service is not running.' }
}
# ADR-0076 "Protected shares": SYSVOL, NETLOGON, print$, IPC$, ADMIN$ and every share whose name ends in $.
function Test-ProtectedShare([string]$Name) {
    if ($Name.EndsWith('$')) { return $true }
    return (@('SYSVOL', 'NETLOGON') -contains $Name.ToUpperInvariant())
}
function Assert-Unprotected([string]$Name) {
    if (Test-ProtectedShare $Name) { Stop-Result 'protected_share' 'This share is protected: the console shows it and does not change it.' }
}
function Get-ShareOrStop([string]$Name) {
    $s = Get-SmbShare -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $s) { Stop-Result 'not_found' 'There is no share of this name.' }
    return $s
}
function Resolve-AccountSid([string]$Account) {
    try {
        if ($Account -match '^S-1-') { return (New-Object System.Security.Principal.SecurityIdentifier($Account)) }
        return ((New-Object System.Security.Principal.NTAccount($Account)).Translate([System.Security.Principal.SecurityIdentifier]))
    } catch {
        Stop-Result 'account_not_found' 'That account or group was not found.'
    }
}
function Get-AccountName($Sid) {
    try { return $Sid.Translate([System.Security.Principal.NTAccount]).Value } catch { return $Sid.Value }
}
# The accounts a share must never be opened to with write rights (ADR-0076): Everyone, Anonymous Logon,
# Authenticated Users; and Users for Full.
function Test-WeakGrant($Sid, [string]$Right) {
    $v = $Sid.Value
    if (@('S-1-1-0', 'S-1-5-7', 'S-1-5-11') -contains $v) { return ($Right -eq 'Full' -or $Right -eq 'Change') }
    if ($v -eq 'S-1-5-32-545') { return ($Right -eq 'Full') }
    return $false
}
function Test-CoreAccount($Sid) {
    return (@('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-32-544', 'S-1-5-18') -contains $Sid.Value)
}
function Test-PathUnder([string]$Child, [string]$Parent) {
    $c = $Child.TrimEnd('\')
    $q = $Parent.TrimEnd('\')
    return ($c.Equals($q, [System.StringComparison]::OrdinalIgnoreCase) -or $c.StartsWith($q + '\', [System.StringComparison]::OrdinalIgnoreCase))
}
function Get-SystemRoot { return [string]$env:SystemRoot }
# A path a share may be made on: a folder on a local fixed volume that is not a drive root, not the Windows folder
# or below, and not SYSVOL. It must exist, unless the request asks for it to be made ($Make).
function Assert-ShareablePath([string]$Path, [bool]$Make) {
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full.Length -le 2) { Stop-Result 'protected_path' 'A drive root cannot be shared.' }
    $root = Get-SystemRoot
    if ($root -and (Test-PathUnder $full $root)) { Stop-Result 'protected_path' 'The Windows folder cannot be shared.' }
    foreach ($seg in $full.Split('\')) {
        if ($seg -ieq 'SYSVOL') { Stop-Result 'protected_path' 'SYSVOL cannot be shared again.' }
    }
    if (-not $Make -and -not (Test-Path -LiteralPath $full -PathType Container)) { Stop-Result 'path_not_found' 'That folder does not exist on this computer.' }
    $letter = $full.Substring(0, 2)
    $disk = Get-CimInstance -ClassName Win32_LogicalDisk | Where-Object { $_.DeviceID -eq $letter }
    if ($null -eq $disk -or [int]$disk.DriveType -ne 3) { Stop-Result 'protected_path' 'Only a folder on a local fixed disk can be shared.' }
    return $full
}
# createFolder: the levels of the folder that are missing, the highest first. Nothing is made in a system folder, through a
# link (a reparse point) or over a file.
function Get-MissingShareLevels([string]$Full) {
    foreach ($seg in $Full.Split('\')) {
        if ($seg -match '~[0-9]' -or $seg.EndsWith('.') -or $seg.EndsWith(' ')) { Stop-Result 'protected_path' 'The path has a part that is not a plain name.' }
    }
    $missing = @()
    $walk = $Full
    while (-not [string]::IsNullOrEmpty($walk) -and $walk.Length -gt 2 -and -not (Test-Path -LiteralPath $walk -PathType Container)) {
        if (Test-Path -LiteralPath $walk) { Stop-Result 'protected_path' 'A file has the name of one of the folders, so it cannot be made.' }
        $missing = @($walk) + $missing
        $walk = [System.IO.Path]::GetDirectoryName($walk)
    }
    if ($missing.Count -eq 0) { return }
    $drive = $Full.Substring(0, 2) + '\'
    foreach ($fixed in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, ($drive + 'Windows'), ($drive + 'Program Files'), ($drive + 'Program Files (x86)'), ($drive + 'ProgramData'))) {
        if ($fixed -and (Test-PathUnder $Full $fixed)) { Stop-Result 'protected_path' 'A folder is not made in Windows, Program Files or ProgramData.' }
    }
    while (-not [string]::IsNullOrEmpty($walk) -and $walk.Length -gt 2) {
        if (Test-LinkFolder $walk) { Stop-Result 'protected_path' 'The path goes through a link (a reparse point), so no folder is made there.' }
        $walk = [System.IO.Path]::GetDirectoryName($walk)
    }
    return $missing
}
function Test-LinkFolder([string]$Path) {
    return (([int][System.IO.File]::GetAttributes($Path) -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0)
}
# Takes away the folders this request made, deepest first, each only while it holds nothing.
function Remove-MadeShareFolders([string[]]$Made) {
    for ($i = $Made.Count - 1; $i -ge 0; $i--) {
        try { [System.IO.Directory]::Delete($Made[$i], $false) } catch { Write-Verbose 'a folder that is not empty stays' }
    }
}
# Quotas need the File Server Resource Manager role service (ADR-0076): without its cmdlets the tab says so.
function Assert-Fsrm {
    Assert-Smb
    if (-not (Get-Command -Name Get-FsrmQuota -ErrorAction SilentlyContinue)) {
        Stop-Result 'module_missing' 'Quotas need the File Server Resource Manager role service, which is not installed on this computer.'
    }
}
# ---- NTFS (ADR-0076 "What the tools allow, and the risk of NTFS changes") ----
# The share whose path holds the folder: a share that is not special or protected, so that only shared files are edited.
function Get-ShareHolding([string]$Full) {
    $best = $null
    foreach ($s in @(Get-SmbShare -ErrorAction SilentlyContinue)) {
        if ($s.Special -or (Test-ProtectedShare ([string]$s.Name))) { continue }
        $root = [string]$s.Path
        if ($root -eq '' -or -not (Test-PathUnder $Full $root)) { continue }
        if ($null -eq $best -or $root.Length -gt ([string]$best.Path).Length) { $best = $s }
    }
    return $best
}
# A folder an NTFS read or edit may name: inside a share's path, and not a drive root, the Windows folder, Program Files,
# ProgramData, the Users folder itself, System Volume Information or an EasyRMM or EasyPatch folder. Returns the
# full path and the share that holds it.
function Resolve-NtfsPath([string]$Path) {
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full.Length -le 2) { Stop-Result 'protected_path' 'A drive root is not changed here.' }
    $drive = $full.Substring(0, 2) + '\'
    foreach ($fixed in @($env:SystemRoot, ($drive + 'Program Files'), ($drive + 'Program Files (x86)'), ($drive + 'ProgramData'))) {
        if ($fixed -and (Test-PathUnder $full $fixed)) { Stop-Result 'protected_path' 'This is a system folder; it is not changed here.' }
    }
    if ($full.Equals(($drive + 'Users'), [System.StringComparison]::OrdinalIgnoreCase)) { Stop-Result 'protected_path' 'The Users folder itself is not changed here.' }
    foreach ($seg in $full.Split('\')) {
        if ($seg -ieq 'System Volume Information' -or $seg -ieq 'SYSVOL' -or $seg -like 'EasyRMM*' -or $seg -like 'EasyPatch*') {
            Stop-Result 'protected_path' 'This folder is protected; it is not changed here.'
        }
    }
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { Stop-Result 'path_not_found' 'That folder does not exist on this computer.' }
    $holder = Get-ShareHolding $full
    if ($null -eq $holder) { Stop-Result 'not_in_share' 'This folder is not inside a share. Only shared folders are changed here.' }
    return [ordered]@{ path = $full; share = [string]$holder.Name }
}
function Convert-AceRow($Rule) {
    $sid = $null
    try { $sid = $Rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { $sid = $null }
    return [ordered]@{
        account     = [string]$Rule.IdentityReference.Value
        sid         = $sid
        right       = [string]$Rule.FileSystemRights
        type        = [string]$Rule.AccessControlType
        inherited   = [bool]$Rule.IsInherited
        inheritance = [string]$Rule.InheritanceFlags
        propagation = [string]$Rule.PropagationFlags
    }
}
# True when SYSTEM and the local Administrators still hold Full Control on the folder in this ACL: each has an allow
# entry with FullControl and no deny entry names it, Everyone or Authenticated Users.
function Test-KeepsCoreAccess($Acl) {
    $rules = @($Acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    foreach ($core in @('S-1-5-18', 'S-1-5-32-544')) {
        $allowed = $false
        foreach ($r in $rules) {
            $v = [string]$r.IdentityReference.Value
            if ($r.AccessControlType -eq 'Deny' -and @($core, 'S-1-1-0', 'S-1-5-11') -contains $v) { return $false }
            $appliesHere = (([int]$r.PropagationFlags -band 2) -eq 0)
            if ($r.AccessControlType -eq 'Allow' -and $v -eq $core -and $appliesHere -and (([int]$r.FileSystemRights -band 2032127) -eq 2032127)) { $allowed = $true }
        }
        if (-not $allowed) { return $false }
    }
    return $true
}
# Items under a folder, stopping at $Limit items or $Seconds seconds. Returns the count and whether it stopped early.
function Measure-Tree([string]$Root, [int]$Limit, [int]$Seconds) {
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $count = 0
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            foreach ($entry in [System.IO.Directory]::EnumerateFileSystemEntries($dir)) {
                $count++
                if ($count -ge $Limit -or $clock.Elapsed.TotalSeconds -ge $Seconds) { return [ordered]@{ items = $count; atLeast = $true } }
                $attr = [System.IO.File]::GetAttributes($entry)
                if (($attr -band [System.IO.FileAttributes]::Directory) -and -not ($attr -band [System.IO.FileAttributes]::ReparsePoint)) { $stack.Push($entry) }
            }
        } catch { Write-Verbose 'a folder that could not be read was skipped' }
    }
    return [ordered]@{ items = $count; atLeast = $false }
}
