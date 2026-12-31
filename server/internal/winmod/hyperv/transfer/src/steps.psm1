# WP-T: the steps of the transfer package's operations (ADR-0099 section 1b.5; contract section 6.6). The runner imports this file by its SHA-256 and calls
# Invoke-Step-<kind>-<step>, Test-Step-..., Undo-<rollback> and Get-Safe-<kind>. It runs as SYSTEM in the runner, which has no $p: nothing here reads a parameter.

# ==== planned virtual machines (WP-T): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
function ConvertTo-TxCimText($Instance) {
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $bytes = $ser.Serialize($Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}
function Get-TxService {
    return @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemManagementService)[0]
}
# The system of a class (Msvm_ComputerSystem, or Msvm_PlannedComputerSystem for a planned VM) whose name is this ID, or $null.
function Get-TxSystem([string]$Id, [string]$Class) {
    $want = $Id.ToLowerInvariant()
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName $Class)) {
        if (([string]$s.Name).ToLowerInvariant() -eq $want) { return $s }
    }
    return $null
}
function Get-TxJobId($Result) {
    $job = Get-Prop $Result 'Job'
    if ($null -eq $job) { return '' }
    return [string](Get-Prop $job 'InstanceID')
}
# The errors a failed or warned job lists (GetErrorEx): {code, message, source}. code is Hyper-V's own message number.
function Get-TxJobItems($Job) {
    $items = @()
    try {
        $e = Invoke-CimMethod -InputObject $Job -MethodName GetErrorEx -ErrorAction Stop
        foreach ($t in @($e.Errors)) {
            $x = [xml]([string]$t)
            $code = 0
            $msg = ''
            $src = ''
            foreach ($pr in @($x.INSTANCE.PROPERTY)) {
                $v = ''
                if ($null -ne $pr.PSObject.Properties['VALUE']) { $v = [string]$pr.VALUE }
                $n = [string]$pr.NAME
                if ($n -eq 'MessageID') { $m = 0; if ([int]::TryParse($v, [ref]$m)) { $code = $m } }
                elseif ($n -eq 'Message') { $msg = $v }
                elseif ($n -eq 'ErrorSource') { $src = $v }
            }
            $items += [pscustomobject][ordered]@{ code = $code; message = $msg; source = $src }
        }
    } catch { $null = $_ }
    return @($items)
}
# Waits at most $Seconds for a job that a CIM method started, read by its ID. It only watches: nothing here cancels a job.
# {done, state, errorCode, text, items}: done is false when the job is still going or can no longer be found.
function Wait-TxJob([string]$JobId, [int]$Seconds) {
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        $j = Get-JobById $JobId
        if ($null -eq $j) { return [pscustomobject]@{ done = $false; state = 0; errorCode = 0; text = ''; items = @() } }
        $state = [int]$j.JobState
        if (-not (Test-JobActive $state)) {
            $items = @()
            if ($state -ne 7) { $items = @(Get-TxJobItems $j) }
            return [pscustomobject]@{ done = $true; state = $state; errorCode = [int]$j.ErrorCode; text = [string]$j.ErrorDescription; items = $items }
        }
        if ([datetime]::UtcNow -ge $until) { return [pscustomobject]@{ done = $false; state = $state; errorCode = 0; text = ''; items = @() } }
        Start-Sleep -Milliseconds 500
    }
}
# The answer of a CIM method that must finish within $Seconds: 0 or a job that ended well is $null; anything else is the wait's result.
function Complete-TxCall($Result, [int]$Seconds) {
    $rv = [int]$Result.ReturnValue
    if ($rv -eq 0) { return $null }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    $w = Wait-TxJob (Get-TxJobId $Result) $Seconds
    if ($w.done -and $w.state -eq 7) { return $null }
    return $w
}
function Get-TxSettings($Planned) {
    foreach ($s in @(Get-CimAssociatedInstance -InputObject $Planned -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)) { return $s }
    return $null
}
function Get-TxParts($Settings, [string]$Class) {
    return @(Get-CimAssociatedInstance -InputObject $Settings -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName $Class)
}
# Changes one resource setting of a planned VM (a disk's file, an adapter's switch) and waits for Hyper-V to finish.
function Set-TxResource($Instance) {
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-TxCimText $Instance) } -ErrorAction Stop
    $w = Complete-TxCall $r 60
    if ($null -ne $w) { Stop-With 'command_failed' 'Hyper-V could not change the planned virtual machine.' }
}
# Destroys a planned VM by its ID: only a Msvm_PlannedComputerSystem is ever looked at, never a registered VM. True when it is gone.
function Remove-TxPlanned([string]$Id) {
    $sys = Get-TxSystem $Id 'Msvm_PlannedComputerSystem'
    if ($null -eq $sys) { return $true }
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName DestroySystem -Arguments @{ AffectedSystem = $sys } -ErrorAction Stop
    $w = Complete-TxCall $r 60
    return ($null -eq $w)
}
function Test-TxInside([string]$Path, [string]$Root) {
    if ([string]::IsNullOrEmpty($Path) -or [string]::IsNullOrEmpty($Root)) { return $false }
    $full = ''
    $base = ''
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        $base = [System.IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    } catch { return $false }
    return $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)
}
# Why a folder on a cluster shared volume cannot be used ('' when it can). Every such volume is a mount point, so Get-PathReason refuses
# its paths: these are the same rules for what is below the volume's own folder, which Test-CsvPath (cluster package) has named.
function Get-CsvPathReason([string]$Path, [string]$Volume) {
    $root = $Volume.TrimEnd('\')
    if (-not (Test-TxInside $root (Join-Path ([System.IO.Path]::GetPathRoot([Environment]::SystemDirectory)) 'ClusterStorage'))) { return 'That is not a cluster shared volume.' }
    if (-not (Test-TxInside $Path $root)) { return 'Pick a folder below the cluster shared volume, not the volume itself.' }
    if ($Path.IndexOfAny([char[]]@('[', ']', '`', '*', '?', '"', '<', '>', '|')) -ge 0 -or $Path.IndexOf(':', 2) -ge 0) { return 'The path has a character that is not allowed.' }
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $walk = $root
    foreach ($seg in $full.Substring($root.Length).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($seg -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
        if ($seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'This folder holds a file that is still being written, and is not used.' }
        if ($seg -match '^(EasyRMM|EasyPatch)') { return 'An EasyRMM folder is not used for virtual machines.' }
        $walk = Join-Path $walk $seg
        $item = Get-Item -LiteralPath $walk -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and ([int]$item.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return 'The path goes through a link (a reparse point), which is not allowed.' }
    }
    return ''
}
# What a planned VM attaches: {setting, kind, path}. kind is disk (a virtual hard disk), passthrough (a physical disk) or removable (a DVD or floppy image).
function Get-TxDisks($Settings) {
    $rows = @()
    foreach ($d in @(Get-TxParts $Settings 'Msvm_StorageAllocationSettingData')) {
        $sub = [string]$d.ResourceSubType
        $path = ''
        $hr = @($d.HostResource)
        if ($hr.Count -gt 0 -and $null -ne $hr[0]) { $path = [string]$hr[0] }
        $kind = 'removable'
        if ($sub.IndexOf('Virtual Hard Disk', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $kind = 'disk' }
        elseif ($sub.IndexOf('Physical Disk', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $kind = 'passthrough' }
        $rows += [pscustomobject]@{ setting = $d; kind = $kind; path = $path }
    }
    return @($rows)
}
# A disk file an export made: in the folder's "Virtual Hard Disks", or the one file of that name anywhere under the folder.
function Find-TxDiskFile([string]$Root, [string]$Name) {
    if ([string]::IsNullOrEmpty($Name)) { return '' }
    $direct = Join-Path (Join-Path $Root 'Virtual Hard Disks') $Name
    if (Test-Path -LiteralPath $direct -PathType Leaf) { return $direct }
    $found = @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name.Equals($Name, [StringComparison]::OrdinalIgnoreCase) })
    if ($found.Count -eq 1) { return [string]$found[0].FullName }
    return ''
}
# Another VM, checkpoint or disk chain that uses the file ('in_use'), not counting the planned VM itself; '' when none does.
function Get-TxOtherUse($Fu, [string]$Path, [string]$PlannedId) {
    $c = $Path.TrimEnd('\').ToLowerInvariant()
    foreach ($key in @($Fu.Roots.Keys)) {
        $r = $Fu.Roots[$key]
        if ([string]$r.kind -eq 'planned' -and [string]$r.owner -eq $PlannedId) { continue }
        if ($key -eq $c) { return 'in_use' }
    }
    if ($Fu.Disk.Files.ContainsKey($c)) { return 'in_use' }
    return ''
}
# Where each file the planned VM names really is. An export keeps the disks' old, absolute paths in its configuration, so a disk is
# taken from the import folder (the copy the export made), never from where the old VM kept it. Every disk must end up inside the
# folder, be a virtual hard disk file, pass the path rules and be no other VM's. A DVD or floppy image outside the folder is ejected.
# Returns rows {kind, name, path, state}; state is ok, repointed, ejected, missing, outside, in_use, not_a_disk or passthrough.
# $Apply writes the repoints and ejects (ModifyResourceSettings on the planned VM); nothing else changes.
function Resolve-TxDisks($Settings, [string]$Root, $Fu, [string]$PlannedId, [bool]$Apply) {
    $out = @()
    foreach ($d in @(Get-TxDisks $Settings)) {
        $name = ''
        if ($d.path -ne '') { $name = [System.IO.Path]::GetFileName($d.path) }
        $state = 'ok'
        $want = $d.path
        if ($d.kind -eq 'passthrough') {
            $state = 'passthrough'
        } elseif ($d.kind -eq 'removable') {
            if ($d.path -ne '' -and -not ((Test-TxInside $d.path $Root) -and (Test-Path -LiteralPath $d.path -PathType Leaf))) {
                $state = 'ejected'
                if ($Apply) { $d.setting.HostResource = @(); Set-TxResource $d.setting }
            }
        } else {
            $want = ''
            if ($d.path -ne '' -and (Test-TxInside $d.path $Root) -and (Test-Path -LiteralPath $d.path -PathType Leaf)) { $want = $d.path } else { $want = Find-TxDiskFile $Root $name }
            if ($want -eq '') {
                $state = 'outside'
                if ($d.path -ne '' -and (Test-TxInside $d.path $Root)) { $state = 'missing' }
            } elseif ([System.IO.Path]::GetExtension($want).ToLowerInvariant() -notmatch '^\.(vhd|vhdx|avhd|avhdx)$') {
                $state = 'not_a_disk'
            } elseif ((Get-PathReason $want) -ne '') {
                $state = 'outside'
            } elseif ((Get-TxOtherUse $Fu $want $PlannedId) -ne '') {
                $state = 'in_use'
            } elseif (-not $want.Equals($d.path, [StringComparison]::OrdinalIgnoreCase)) {
                $state = 'repointed'
                if ($Apply) { $d.setting.HostResource = @($want); Set-TxResource $d.setting }
            }
        }
        $out += [pscustomobject][ordered]@{ kind = $d.kind; name = $name; path = $want; state = $state }
    }
    return @($out)
}
# The adapters of a planned VM: {setting, name, switchId}; switchId is the GUID of the switch the adapter was connected to, or ''.
function Get-TxAdapters($Settings) {
    $rows = @()
    foreach ($n in @(Get-TxParts $Settings 'Msvm_EthernetPortAllocationSettingData')) {
        $hr = @($n.HostResource)
        $ref = ''
        if ($hr.Count -gt 0 -and $null -ne $hr[0]) { $ref = [string]$hr[0] }
        $sid = ''
        $m = [regex]::Match($ref, 'Name="([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})"')
        if ($m.Success) { $sid = $m.Groups[1].Value.ToLowerInvariant() }
        $rows += [pscustomobject]@{ setting = $n; name = [string]$n.ElementName; switchId = $sid }
    }
    return @($rows)
}
function Get-TxSwitchIds {
    $set = @{}
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualEthernetSwitch)) { $set[([string]$s.Name).ToLowerInvariant()] = $true }
    return $set
}
function Get-TxSwitchRef([string]$SwitchId) {
    return ('\\' + [Environment]::MachineName + '\root\virtualization\v2:Msvm_VirtualEthernetSwitch.CreationClassName="Msvm_VirtualEthernetSwitch",Name="' + $SwitchId.ToUpperInvariant() + '"')
}
# An adapter whose switch is not on this host is connected to $SwitchId, or left disconnected when that is ''. Returns rows {name, switchId, switchMissing}.
function Set-TxAdapters($Settings, [string]$SwitchId, [bool]$Apply) {
    $known = Get-TxSwitchIds
    $rows = @()
    foreach ($a in @(Get-TxAdapters $Settings)) {
        $missing = ($a.switchId -ne '' -and -not $known.ContainsKey($a.switchId))
        if ($missing -and $Apply) {
            # Left with no switch, the connection is turned off too (EnabledState 3, as Disconnect-VMNetworkAdapter leaves it): an
            # enabled connection to no switch is one Hyper-V refuses to register on a host that has no switch at all.
            if ($SwitchId -ne '') { $a.setting.HostResource = @(Get-TxSwitchRef $SwitchId); $a.setting.EnabledState = [uint16]2 } else { $a.setting.HostResource = @(); $a.setting.EnabledState = [uint16]3 }
            Set-TxResource $a.setting
        }
        $rows += [pscustomobject][ordered]@{ name = $a.name; switchId = $a.switchId; switchMissing = $missing }
    }
    return @($rows)
}
# Imports a configuration file as a planned VM (nothing is registered). $NewId asks Hyper-V for a new identifier. Returns the planned
# system, or stops with the refusal; a planned VM that Hyper-V made and this cannot name is never left unknown: the caller journals first.
function Import-TxPlanned([string]$Vmcx, [string]$Snapshots, [bool]$NewId) {
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $Vmcx; SnapshotFolder = $Snapshots; GenerateNewSystemIdentifier = $NewId } -ErrorAction Stop
    $w = Complete-TxCall $r 120
    if ($null -ne $w) {
        $why = [string]$w.text
        foreach ($i in @($w.items)) {
            $first = [string]$i.message
            if ($first -ne '') { $why = $first; break }
        }
        if ($why -eq '') { $why = 'Hyper-V could not read that virtual machine.' }
        Stop-With 'command_failed' $why
    }
    $planned = Get-Prop $r 'ImportedSystem'
    if ($null -eq $planned -or [string](Get-Prop $planned 'Name') -eq '') { Stop-With 'command_failed' 'Hyper-V did not say which planned virtual machine it made.' }
    $found = Get-TxSystem ([string]$planned.Name) 'Msvm_PlannedComputerSystem'
    if ($null -eq $found) { Stop-With 'command_failed' 'The planned virtual machine is not there.' }
    return $found
}
# Hyper-V's own check of a planned VM: the problems it lists, as {code, message, source}; none means it can be registered.
function Test-TxPlanned($Planned) {
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $Planned } -ErrorAction Stop
    $rv = [int]$r.ReturnValue
    if ($rv -eq 0) { return @() }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    $w = Wait-TxJob (Get-TxJobId $r) 120
    if (-not $w.done) { Stop-With 'command_failed' 'Hyper-V did not finish checking the virtual machine. Follow it in Tasks.' }
    if ($w.state -eq 7) { return @() }
    $items = @($w.items)
    if ($items.Count -eq 0) { $items = @([pscustomobject][ordered]@{ code = 0; message = [string]$w.text; source = '' }) }
    return $items
}
# The refusals of an import, in one place so the scripts and the steps say the same words.
function Get-TxBadDisk($Rows) {
    foreach ($row in @($Rows)) {
        if (@('missing', 'outside', 'in_use', 'not_a_disk', 'passthrough') -contains [string]$row.state) { return $row }
    }
    return $null
}
function Stop-TxDiskOutside($Row) {
    $what = [string]$Row.name
    if ($what -eq '') { $what = 'a disk' }
    Stop-With 'import_disk_outside' ('The configuration names a disk that is not in the folder you chose, or that another virtual machine uses (' + $what + '). Nothing was registered.')
}
function Stop-TxIncompatible([string]$Message) {
    if ($Message -eq '') { $Message = 'Hyper-V reports a problem with the configuration.' }
    Stop-With 'import_incompatible' $Message
}
function Stop-TxChanged {
    Stop-With 'import_changed' 'The virtual machine in that folder is not the one that was checked. Check it again.'
}
# ==== end of the shared block ====
# ==== share export and import with copy (W3-5): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# A share is reached as this computer's own account. Nothing here reads a parameter: every value comes in as an argument. Call these with
# positional arguments only. Get-PathReason and Remove-FileSafely are for local disks only; a path on a share has its own rules below.
# \\server\share\folder...: {server, share, segments}, or $null when the text is not such a path.
function Get-ShareParts([string]$Path) {
    $m = [regex]::Match($Path, '^\\\\([A-Za-z0-9][A-Za-z0-9._-]*)\\([^\\]+)((?:\\[^\\]+)*)\\?$')
    if (-not $m.Success) { return $null }
    $segments = @($m.Groups[3].Value.Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries))
    return [pscustomobject]@{ server = $m.Groups[1].Value; share = $m.Groups[2].Value; segments = $segments }
}
# Why one name of a path cannot be used, or ''.
function Get-ShareNameReason([string]$Name) {
    if ($Name -eq '' -or $Name -eq '.' -or $Name -eq '..' -or $Name.EndsWith('.') -or $Name.EndsWith(' ')) { return 'The path has a part that is not a plain name.' }
    if ($Name.IndexOfAny([char[]]@('[', ']', '`', '*', '?', '"', '<', '>', '|', ':', '/', '\')) -ge 0) { return 'The path has a character that is not allowed.' }
    foreach ($c in $Name.ToCharArray()) { if ([char]::IsControl($c)) { return 'The path has a character that is not allowed.' } }
    if ($Name -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
    return ''
}
# A folder on a share: a server name, a share that is not an administrative one, and at least one folder under it.
function Get-SharePathReason([string]$Path, [bool]$AllowStaging) {
    if ($Path.Length -gt 260) { return 'The path is too long.' }
    $parts = Get-ShareParts $Path
    if ($null -eq $parts) { return 'Use a folder on a share, as \\server\share\folder.' }
    if ($parts.share -match '^([A-Za-z]|ADMIN|IPC|PRINT|FAX)\$$') { return 'An administrative share is not used.' }
    if ((Get-ShareNameReason $parts.share) -ne '') { return 'The share name is not valid.' }
    if ($parts.segments.Count -lt 1) { return 'Choose a folder inside the share, not the share itself.' }
    foreach ($seg in $parts.segments) {
        $why = Get-ShareNameReason $seg
        if ($why -ne '') { return $why }
        if (-not $AllowStaging -and $seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'This folder holds a file that is still being written, and is not used.' }
    }
    return ''
}
# Whether a folder of a share can be read; a share this computer's account may not open answers as one that is not there.
function Test-ShareFolder([string]$Path) {
    try { return (Test-Path -LiteralPath $Path -PathType Container -ErrorAction Stop) } catch { return $false }
}
# Whether the share a path is on can be read, whatever the folders under it.
function Test-ShareRoot([string]$Path) {
    $parts = Get-ShareParts $Path
    return (Test-ShareFolder ('\\' + $parts.server + '\' + $parts.share))
}
function Open-ShareFolder([string]$Path) {
    if (Test-ShareFolder $Path) { return }
    $parts = Get-ShareParts $Path
    if (Test-ShareFolder ('\\' + $parts.server + '\' + $parts.share)) { Stop-With 'not_found' 'That folder is not on the share. Create it first, or check the name.' }
    Stop-With 'share_unreachable' 'The share could not be opened. This computer''s own account (the computer name followed by $) needs rights on the share and on its folder, and the computer that serves it must accept file sharing.'
}
# What the connection to the share's server is, as this computer's own SMB client reports it after the share was opened: encrypted, plain or
# unknown (no connection is listed, so nothing can be said).
function Get-ShareEncryption([string]$Path) {
    $parts = Get-ShareParts $Path
    $found = @()
    try { $found = @(Get-SmbConnection -ErrorAction Stop | Where-Object { ([string]$_.ServerName).Equals($parts.server, [StringComparison]::OrdinalIgnoreCase) -and ([string]$_.ShareName).Equals($parts.share, [StringComparison]::OrdinalIgnoreCase) }) } catch { return 'unknown' }
    if ($found.Count -eq 0) { return 'unknown' }
    foreach ($c in $found) { if ($c.Encrypted -ne $true) { return 'plain' } }
    return 'encrypted'
}
function Assert-ShareEncryption([string]$Path, [bool]$Require) {
    if (-not $Require) { return }
    $state = Get-ShareEncryption $Path
    if ($state -eq 'encrypted') { return }
    Stop-With 'share_unencrypted' 'This organization does not allow unencrypted Hyper-V traffic, and the connection to the share is not encrypted. Turn on encryption for the share on the computer that serves it, then try again.'
}
function Test-LinkItem([string]$Path) {
    try { return (([int][System.IO.File]::GetAttributes($Path) -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) } catch { return $false }
}
# Whether any folder of a share path, below the share itself, is a link. The server follows a link, so a path through one is not what it says.
function Test-ShareLinkUnder([string]$Path) {
    $parts = Get-ShareParts $Path
    if ($null -eq $parts) { return $true }
    $walk = '\\' + $parts.server + '\' + $parts.share
    foreach ($seg in $parts.segments) {
        $walk = $walk + '\' + $seg
        if (Test-LinkItem $walk) { return $true }
    }
    return $false
}
# The files and folders under a folder of a share, never going into a link: {files, folders, links}. At most 8 levels and 2,000 files.
function Add-ShareTree([string]$Dir, $Acc, [int]$Depth) {
    if ($Depth -gt 8 -or $Acc.files.Count -gt 2000) { $Acc.links.Add($Dir) | Out-Null; return }
    foreach ($f in [System.IO.Directory]::GetFiles($Dir)) {
        if (Test-LinkItem $f) { [void]$Acc.links.Add($f) } else { [void]$Acc.files.Add($f) }
    }
    foreach ($d in [System.IO.Directory]::GetDirectories($Dir)) {
        if (Test-LinkItem $d) { [void]$Acc.links.Add($d); continue }
        [void]$Acc.folders.Add($d)
        Add-ShareTree $d $Acc ($Depth + 1)
    }
}
function Get-ShareTree([string]$Root) {
    $acc = [pscustomobject]@{ files = (New-Object System.Collections.ArrayList); folders = (New-Object System.Collections.ArrayList); links = (New-Object System.Collections.ArrayList) }
    Add-ShareTree $Root $acc 0
    return $acc
}
# The only kinds of file an export holds, and so the only ones copied or deleted.
function Test-ExportFileKind([string]$Path) {
    return (@('.vmcx', '.vmrs', '.vmgs', '.vsv', '.bin', '.vhd', '.vhdx', '.avhd', '.avhdx', '.iso') -contains [System.IO.Path]::GetExtension($Path).ToLowerInvariant())
}
# A file of a manifest, relative to the export's folder.
function Get-ShareRelativeReason([string]$Rel) {
    if ($Rel -eq '' -or $Rel.Length -gt 200 -or $Rel.StartsWith('\') -or $Rel.EndsWith('\')) { return 'The list of files names a file that cannot be used.' }
    $parts = $Rel.Split([char[]]@('\'))
    if ($parts.Count -gt 4) { return 'The list of files names a file that cannot be used.' }
    foreach ($seg in $parts) { if ((Get-ShareNameReason $seg) -ne '' -or $seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'The list of files names a file that cannot be used.' } }
    if (-not (Test-ExportFileKind $Rel)) { return 'The list of files names a kind of file that an export does not hold.' }
    return ''
}
function Stop-ShareManifest([string]$Why) {
    Stop-With 'share_manifest_invalid' ('The list of files in that folder (easyrmm-export.json) is not valid: ' + $Why + ' Nothing was copied.')
}
# The list of files that an export to a share writes beside itself: {vmId, vmName, generation, files: [{path, size, sha256}], totalBytes}.
# It is data from a share, so every value is checked before anything is done with it.
function Read-ShareManifest([string]$Folder) {
    $file = $Folder.TrimEnd('\') + '\easyrmm-export.json'
    $there = $false
    try { $there = Test-Path -LiteralPath $file -PathType Leaf -ErrorAction Stop } catch { $there = $false }
    if (-not $there) { Stop-With 'import_no_manifest' 'That folder has no list of files (easyrmm-export.json). Only an export that EasyRMM made to a share can be copied from it. Copy the folder to this computer yourself, then import it from there.' }
    if ((Test-LinkItem $file) -or ([System.IO.FileInfo]$file).Length -gt 1048576) { Stop-ShareManifest 'it is a link or too large.' }
    $m = $null
    try { $m = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file)) } catch { $m = $null }
    if ($null -eq $m -or [string](Get-Prop $m 'version') -ne '1') { Stop-ShareManifest 'it cannot be read.' }
    $id = ConvertTo-GuidText ([string](Get-Prop $m 'vmId'))
    $name = [string](Get-Prop $m 'vmName')
    if ($id -eq '' -or $name -eq '' -or $name.Length -gt 100 -or (Get-ShareNameReason $name) -ne '') { Stop-ShareManifest 'the virtual machine''s ID or name is not valid.' }
    $files = @()
    $seen = @{}
    $total = [long]0
    $configs = 0
    foreach ($f in @(Get-Prop $m 'files')) {
        $rel = [string](Get-Prop $f 'path')
        if ((Get-ShareRelativeReason $rel) -ne '') { Stop-ShareManifest (Get-ShareRelativeReason $rel) }
        if ($seen.ContainsKey($rel.ToLowerInvariant())) { Stop-ShareManifest 'it names a file twice.' }
        $seen[$rel.ToLowerInvariant()] = $true
        $size = [long]-1
        try { $size = [long](Get-Prop $f 'size') } catch { $size = -1 }
        $hash = ([string](Get-Prop $f 'sha256')).ToLowerInvariant()
        if ($size -lt 0 -or $hash -notmatch '^[0-9a-f]{64}$') { Stop-ShareManifest 'a file has no size or checksum.' }
        $total += $size
        if ($rel -match '^Virtual Machines\\[^\\]+\.vmcx$') { $configs++ }
        $files += [pscustomobject][ordered]@{ path = $rel; size = $size; sha256 = $hash }
    }
    if ($files.Count -lt 1 -or $files.Count -gt 500 -or $configs -ne 1) { Stop-ShareManifest 'it does not hold exactly one virtual machine.' }
    $gen = 0
    try { $gen = [int](Get-Prop $m 'generation') } catch { $gen = 0 }
    return [pscustomobject]@{ vmId = $id; vmName = $name; generation = $gen; files = @($files); totalBytes = $total }
}
# The files of a manifest that are not there, or not of the size the manifest says: their relative paths.
function Get-ShareMissing([string]$Folder, $Files) {
    $bad = @()
    foreach ($f in @($Files)) {
        $p1 = $Folder.TrimEnd('\') + '\' + [string]$f.path
        $item = $null
        try { $item = Get-Item -LiteralPath $p1 -Force -ErrorAction Stop } catch { $item = $null }
        if ($null -eq $item -or $item.PSIsContainer -or [long]$item.Length -ne [long]$f.size) { $bad += [string]$f.path }
    }
    return ,($bad)
}
# The only two places this feature deletes: a file strictly inside the operation's own folder (never through a link), and a folder that is
# empty. Roll back of an export to a share and of an import with copy, and nothing else, call them.
function Remove-TxOwnedFile([string]$Path, [string]$Folder) {
    $full = [System.IO.Path]::GetFullPath($Path)
    if (-not $full.StartsWith($Folder.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'share_path_refused' 'A file is not inside the operation''s own folder, so it was not deleted.' }
    if (Test-LinkItem $full) { Stop-With 'share_path_refused' 'A file of the operation''s own folder is a link, so it was not deleted.' }
    [System.IO.File]::Delete($full)
}
function Remove-TxEmptyFolder([string]$Folder) {
    if ((Test-LinkItem $Folder) -or -not (Test-ShareFolder $Folder)) { return }
    try { [System.IO.Directory]::Delete($Folder, $false) } catch { $null = $_ }
}
function Stop-ImportHashMismatch([string]$Text) { Stop-With 'import_hash_mismatch' $Text }
function Stop-VhdInvalid([string]$Text) { Stop-With 'vhd_invalid' $Text }
# Get-ShareNameRefusal and Get-ShareMissingRefusal: refusal texts that name a value from the request or the share. They are
# built here, not in a catalogue script, where the AST check's string-build rule allows no "+" on a parameter's value.
function Get-ShareNameRefusal([string]$Why) {
    return 'The virtual machine''s name cannot be used as a folder name on a share. ' + $Why
}

function Get-ShareMissingRefusal([string]$File) {
    return 'A file of the export is missing or not the size the list says: ' + $File + '.'
}

# ==== end of the share block ====
# ==== image downloads (WP-I): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The rules of an address a download may come from, the names of the partial files, and the records of the images EasyRMM fetched. The steps file runs in
# the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument. Call these with positional arguments only.
function Get-IsoLimits {
    return [pscustomobject]@{ maxBytes = [long]17179869184; maxRedirects = 3; maxUrl = 2048 }
}
# The two refusals only the steps of a download print: a file that is not the one asked for, and a job that cannot be found or has not finished. Each is one
# code with one text in the console's table (a function, so a code is written down once, where the checks of the scripts can read it).
function Stop-IsoHashMismatch([string]$Text) { Stop-With 'iso_hash_mismatch' $Text }
function Stop-IsoJobUnknown([string]$Text) { Stop-With 'job_unknown' $Text }
# Why an IPv4 address (its four bytes) is not a place a download may come from, or '' for a public one.
function Get-IsoV4Reason([byte[]]$Bytes) {
    $a = [int]$Bytes[0]
    $b = [int]$Bytes[1]
    $c = [int]$Bytes[2]
    if ($a -eq 0 -or $a -eq 10 -or $a -eq 127 -or $a -ge 224) { return 'a private, loopback, multicast or reserved address' }
    if ($a -eq 100 -and $b -ge 64 -and $b -le 127) { return 'a carrier-grade NAT address' }
    if ($a -eq 169 -and $b -eq 254) { return 'a link-local address' }
    if ($a -eq 172 -and $b -ge 16 -and $b -le 31) { return 'a private address' }
    if ($a -eq 192 -and $b -eq 168) { return 'a private address' }
    if ($a -eq 192 -and $b -eq 0 -and ($c -eq 0 -or $c -eq 2)) { return 'a reserved address' }
    if ($a -eq 192 -and $b -eq 88 -and $c -eq 99) { return 'a reserved address' }
    if ($a -eq 198 -and ($b -eq 18 -or $b -eq 19)) { return 'a benchmarking address' }
    if ($a -eq 198 -and $b -eq 51 -and $c -eq 100) { return 'a documentation address' }
    if ($a -eq 203 -and $b -eq 0 -and $c -eq 113) { return 'a documentation address' }
    return ''
}
# Why an address is not a place a download may come from (the SSRF guard), or ''. Only a global unicast address passes: a name that resolves to the
# computer itself, to a private network, to a link-local, carrier-grade NAT, documentation, multicast or reserved range, or to a tunnelling or
# translation range is refused, so a download can never be made to read something inside the network.
function Get-IsoAddressReason([System.Net.IPAddress]$Ip) {
    $bytes = $Ip.GetAddressBytes()
    if ($Ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { return (Get-IsoV4Reason $bytes) }
    if ($Ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetworkV6) { return 'an address of a kind that is not allowed' }
    $mapped = $true
    for ($i = 0; $i -lt 10; $i++) { if ($bytes[$i] -ne 0) { $mapped = $false } }
    if ($mapped -and $bytes[10] -eq 255 -and $bytes[11] -eq 255) { return (Get-IsoV4Reason ([byte[]]@($bytes[12], $bytes[13], $bytes[14], $bytes[15]))) }
    if (($bytes[0] -band 224) -ne 32) { return 'an address that is not a global internet address' }
    if ($bytes[0] -eq 32 -and $bytes[1] -eq 1 -and $bytes[2] -eq 0 -and $bytes[3] -eq 0) { return 'a tunnelling address' }
    if ($bytes[0] -eq 32 -and $bytes[1] -eq 1 -and $bytes[2] -eq 13 -and $bytes[3] -eq 184) { return 'a documentation address' }
    if ($bytes[0] -eq 32 -and $bytes[1] -eq 2) { return 'a tunnelling address' }
    if ($bytes[0] -eq 63 -and $bytes[1] -eq 255 -and ($bytes[2] -band 240) -eq 0) { return 'a documentation address' }
    return ''
}
# Why a text is not an address a download may use, from the text alone: https only, no user name or password, port 443 only, a name in DNS and not a
# number, no name that is only valid inside a network. '' when it passes (the name is resolved apart, by Get-IsoHostReason).
function Get-IsoUrlReason([string]$Url) {
    $lim = Get-IsoLimits
    if ($Url.Length -gt $lim.maxUrl) { return 'The address is too long.' }
    $u = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return 'This is not an address.' }
    if ($u.Scheme -ne 'https') { return 'Only https addresses are allowed.' }
    if ($u.UserInfo -ne '') { return 'The address must not carry a user name or a password.' }
    if ($u.Port -ne 443) { return 'Only the standard https port (443) is allowed.' }
    if ($u.HostNameType -ne [System.UriHostNameType]::Dns) { return 'Give the address with a name, not a number.' }
    $name = $u.IdnHost.ToLowerInvariant().TrimEnd('.')
    if ($name -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') { return 'The address must name a host on the internet.' }
    if ($name -match '\.([0-9]+|0x[0-9a-f]*)$') { return 'Give the address with a name, not a number.' }
    foreach ($suffix in @('.localhost', '.local', '.localdomain', '.internal', '.intranet', '.lan', '.home', '.corp', '.private', '.home.arpa', '.test', '.invalid', '.example')) {
        if ($name.EndsWith($suffix, [StringComparison]::Ordinal)) { return 'The address names a host inside a network, not on the internet.' }
    }
    return ''
}
# Why a host name is not one a download may come from: it must resolve, and every address it resolves to must pass Get-IsoAddressReason. '' when it does.
function Get-IsoHostReason([string]$HostName) {
    $found = @()
    try { $found = @([System.Net.Dns]::GetHostAddresses($HostName)) } catch { return 'The name of the host does not resolve.' }
    if ($found.Count -eq 0) { return 'The name of the host does not resolve.' }
    foreach ($ip in $found) {
        $why = Get-IsoAddressReason $ip
        if ($why -ne '') { return ('The name of the host resolves to ' + $why + '.') }
    }
    return ''
}
# Both: the text, then the name.
function Get-IsoTargetReason([string]$Url) {
    $why = Get-IsoUrlReason $Url
    if ($why -ne '') { return $why }
    return (Get-IsoHostReason ([Uri]$Url).IdnHost)
}
# Why a file name may not be the name of a downloaded image, or ''.
function Get-IsoNameReason([string]$Name) {
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,95}\.iso$') { return 'Use a plain file name ending in .iso.' }
    if ($Name.EndsWith('.part.iso', [StringComparison]::OrdinalIgnoreCase)) { return 'A name ending in .part.iso is the name of a download that is not finished.' }
    if ($Name.Contains('..') -or $Name.TrimEnd().Length -ne $Name.Length) { return 'The name must not contain .. or end with a space.' }
    return ''
}
# Where a download is written until it is checked: a staging folder of its own beside the final file (every other action refuses such a folder), and in it
# the name with .part before .iso. The final name is only ever made by a rename of this file.
function Get-IsoStage([string]$FinalPath, [string]$OpId) {
    return (Join-Path ([System.IO.Path]::GetDirectoryName($FinalPath)) ('.easyrmm-partial-' + $OpId.Substring(0, 8)))
}
function Get-IsoPartPath([string]$FinalPath, [string]$OpId) {
    return (Join-Path (Get-IsoStage $FinalPath $OpId) ([System.IO.Path]::GetFileNameWithoutExtension($FinalPath) + '.part.iso'))
}
# The record of a checked image: kept in the journal key under Iso\<first 24 hex of the SHA-256 of the lower-case path>, and used only while the file still has the
# size and time it had when it was checked.
function Get-IsoRecordKey([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hex = ''
    try { $hex = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Path.ToLowerInvariant()))).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
    return ('Iso\' + $hex.Substring(0, 24))
}
function Read-IsoRecord([string]$Path) {
    if (-not (Test-OpSubKey (Get-IsoRecordKey $Path))) { return $null }
    return (Read-OpJson (Get-IsoRecordKey $Path) 'record')
}
function Write-IsoRecord([string]$Path, $Record) {
    $mx = Lock-OpJournal
    try {
        New-OpSubKey (Get-IsoRecordKey $Path)
        Set-OpValue (Get-IsoRecordKey $Path) 'record' (ConvertTo-Json -InputObject $Record -Compress -Depth 4)
    } finally { Unlock-OpJournal $mx }
}
function Remove-IsoRecord([string]$Path) {
    $mx = Lock-OpJournal
    try { Remove-OpSubKey (Get-IsoRecordKey $Path) } finally { Unlock-OpJournal $mx }
}
# ==== end of the image block ====

# ---- helpers of the steps ----
function Get-TxOutputValue($E, [string]$Kind) {
    $value = ''
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq $Kind -and [string]$o.state -ne 'gone') { $value = [string]$o.value }
    }
    return $value
}
function Set-TxOutputsGone($E, [string]$Kind) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq $Kind) { Set-Prop $o 'state' 'gone' }
    }
}
function Get-TxParam($E, [string]$Name) {
    return [string](Get-Prop $E.params $Name)
}

# ======================================================================================================================
# kind write: vm_export and checkpoint_export. Steps job (writes into a staging folder), promote (moves the finished export to its name).
# Hyper-V's ExportSystemDefinition job writes the export; this file starts it and the runner watches it. Nothing cancels it.
# ======================================================================================================================
function Get-TxStage($E) {
    return (Join-Path (Get-TxParam $E 'path') ('.easyrmm-partial-' + ([string]$E.opId).Substring(0, 8)))
}
function Get-TxCheckpointSetting([string]$Id) {
    $want = ('Microsoft:' + $Id).ToLowerInvariant()
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemSettingData)) {
        if (([string]$s.InstanceID).ToLowerInvariant() -eq $want) { return $s }
    }
    return $null
}
function Invoke-Step-write-job($E, $Step, $X) {
    if ([string]$E.action -eq 'vm_export_share') { return (Invoke-TxShareExport $E $Step) }
    $folder = Get-TxParam $E 'path'
    if ((Get-PathReason $folder) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    if ((Get-Prop $E.params 'createFolder') -eq $true) { New-RequestedFolder $E $folder ([int]$Step.index) }
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { Stop-With 'not_found' 'The export folder is not there any more.' }
    $stage = Get-TxStage $E
    # A step started again writes into a folder of its own: what an earlier try left is a leftover, never reused.
    $into = Join-Path $stage ('a' + [string]$Step.attempt)
    $null = Add-OpOutput $E 'stagingFolder' $stage 0 $true $null
    $null = Save-OpEntry $E $false
    $null = [System.IO.Directory]::CreateDirectory($into)
    return (Start-TxExport $E $into)
}
# Starts Hyper-V's export job of the virtual machine (or of one of its checkpoints) into a folder.
function Start-TxExport($E, [string]$Into) {
    $vmId = ConvertTo-GuidText (Get-TxParam $E 'vmId')
    $sys = Get-TxSystem $vmId 'Msvm_ComputerSystem'
    if ($null -eq $sys) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $props = @{ CopySnapshotConfiguration = [byte]1; CopyVmRuntimeInformation = $true; CopyVmStorage = $true; CreateVmExportSubdirectory = $true; CaptureLiveState = [byte]0 }
    if ([string]$E.action -eq 'checkpoint_export') {
        $ck = Get-TxCheckpointSetting (Get-TxParam $E 'checkpointId')
        if ($null -eq $ck) { Stop-With 'not_found' 'The checkpoint was not found.' }
        $props.CopySnapshotConfiguration = [byte]2
        $props.SnapshotVirtualSystem = ('Msvm_VirtualSystemSettingData.InstanceID="' + [string]$ck.InstanceID + '"')
    } else {
        # A running or paused VM is exported with its state captured while it keeps running (CaptureLiveState 1; 0 fails for a running VM).
        $vm = Hyper-V\Get-VM -Id ([guid]$vmId) -ErrorAction SilentlyContinue
        if ($null -ne $vm) {
            $state = ConvertTo-EnumText $vm.State
            if ($state -eq 'running' -or $state -eq 'paused') { $props.CaptureLiveState = [byte]1 }
        }
    }
    $sd = New-CimInstance -ClientOnly -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemExportSettingData -Property $props
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ExportSystemDefinition -Arguments @{ ComputerSystem = $sys; ExportDirectory = $Into; ExportSettingData = (ConvertTo-TxCimText $sd) } -ErrorAction Stop
    if ([int]$r.ReturnValue -ne 4096) { Stop-ForCimCode ([int]$r.ReturnValue) }
    return @{ jobId = (Get-TxJobId $r); jobKind = 'vmms' }
}
# The folder Hyper-V made inside the staging try that holds the finished export.
function Get-TxExported($E) {
    $job = @($E.steps)[0]
    $into = Join-Path (Get-TxStage $E) ('a' + [string]$job.attempt)
    $subs = @(Get-ChildItem -LiteralPath $into -Directory -ErrorAction SilentlyContinue)
    if ($subs.Count -eq 1) { return $subs[0] }
    return $null
}
function Test-Step-write-promote($E, $Step, $X) {
    $final = Get-TxOutputValue $E 'folder'
    if ($final -ne '' -and (Test-Path -LiteralPath $final -PathType Container) -and $null -eq (Get-TxExported $E)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-write-promote($E, $Step, $X) {
    $made = Get-TxExported $E
    if ($null -eq $made) { Stop-With 'command_failed' 'The finished export is not in the staging folder.' }
    $final = Join-Path (Get-TxParam $E 'path') ([string]$made.Name)
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A folder of that name appeared in the export folder, so nothing was moved. The finished export stays in the staging folder.' }
    # Journaled before it is written (it is the final name of the export).
    $i = Add-OpOutput $E 'folder' $final ([int]$Step.index) $false $null
    # What the export wrote is kept with it: Leftovers deletes a finished export only while its folder holds these files, unchanged.
    if ([string]$E.action -ne 'vm_export_share') { Set-Prop @($E.outputs)[$i] 'files' @(Get-ExportFileList ([string]$made.FullName)) }
    $null = Save-OpEntry $E $false
    [System.IO.Directory]::Move([string]$made.FullName, $final)
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'stagingFolder') { Set-Prop $o 'state' 'promoted' } }
    $stage = Get-TxStage $E
    $job = @($E.steps)[0]
    if ([string]$E.action -eq 'vm_export_share') {
        Remove-TxEmptyFolder (Join-Path $stage ('a' + [string]$job.attempt))
        Remove-TxEmptyFolder $stage
    } else {
        $null = Remove-FolderIfEmpty (Join-Path $stage ('a' + [string]$job.attempt))
        $null = Remove-FolderIfEmpty $stage
    }
    return @{ done = $true }
}
# Roll back: the staging folder and what a try wrote into it, through Remove-FileSafely only. The export that was moved to its name stays.
function Undo-delete_staged($E, $Step, $Ids) {
    $stage = Get-TxStage $E
    if (-not (Test-Path -LiteralPath $stage -PathType Container)) { return }
    if ((Get-PathReason $stage $true) -ne '') { return }
    foreach ($f in @(Get-ChildItem -LiteralPath $stage -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $r = Remove-FileSafely ([string]$f.FullName) $Ids
        if (-not $r.ok -and [string]$r.reason -ne 'missing') { Stop-With 'command_failed' ('A file of the staging folder was kept: ' + [string]$r.reason + '.') }
    }
    foreach ($d in @(Get-ChildItem -LiteralPath $stage -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
        $null = Remove-FolderIfEmpty ([string]$d.FullName)
    }
    $null = Remove-FolderIfEmpty $stage
}
function Get-Safe-write($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    if ([string]$E.action -eq 'vm_export_share') {
        if ($name -eq 'promote') { return [pscustomobject]@{ code = 'write.share.promote'; text = 'The export is complete, with its list of files, in the staging folder on the share, and is given its final name next. Resume finishes that; Roll back deletes the staging folder.' } }
        if ($name -eq 'manifest') { return [pscustomobject]@{ code = 'write.share.manifest'; text = 'The export is on the share, in its staging folder, and its files are being listed and checksummed. Resume does that again; Roll back deletes the staging folder.' } }
        return [pscustomobject]@{ code = 'write.share.staged'; text = 'The export may be partly written in a staging folder on the share. Resume writes it again; Roll back deletes that staging folder and nothing else on the share.' }
    }
    if ($name -eq 'promote') {
        return [pscustomobject]@{ code = 'write.promote'; text = 'The export is complete, in the staging folder, and is moved to its final name next. Resume finishes the move; Roll back deletes the staged export.' }
    }
    return [pscustomobject]@{ code = 'write.staged'; text = 'The export may be partly written in the staging folder. Resume writes it again; Roll back deletes the partial export.' }
}

# ======================================================================================================================
# vm_export_share (W3-5), kind write: job (as above, into a staging folder on the share), manifest (a work task: the size and SHA-256 of every
# file, written as easyrmm-export.json inside the export), promote (as above). The only thing EasyRMM ever deletes on a share is inside the
# staging folder of the same operation (Undo-delete_share_staged).
# ======================================================================================================================
function Test-TxShareRequired($E) { return ((Get-Prop $E.params 'requireEncryption') -eq $true) }
function Invoke-TxShareExport($E, $Step) {
    $folder = Get-TxParam $E 'path'
    $why = Get-SharePathReason $folder $false
    if ($why -ne '') { Stop-With 'share_path_refused' $why }
    if ((Get-Prop $E.params 'createFolder') -eq $true -and -not (Test-ShareFolder $folder)) {
        $parts = Get-ShareParts $folder
        Open-ShareFolder ('\\' + $parts.server + '\' + $parts.share)
        Assert-ShareEncryption $folder (Test-TxShareRequired $E)
        if (Test-ShareLinkUnder $folder) { Stop-With 'share_path_refused' 'The path on the share goes through a link, which is not allowed.' }
        try { New-RequestedFolder $E $folder ([int]$Step.index) } catch {
            Stop-With 'share_unreachable' 'The folder could not be made on the share. This computer''s own account (the computer name followed by $) needs the right to write on the share and on the folder.'
        }
    }
    Open-ShareFolder $folder
    Assert-ShareEncryption $folder (Test-TxShareRequired $E)
    $stage = Get-TxStage $E
    if ((Test-ShareLinkUnder $folder) -or (Test-LinkItem $stage)) { Stop-With 'share_path_refused' 'The path on the share goes through a link, which is not allowed.' }
    $into = $stage + '\a' + [string]$Step.attempt
    $null = Add-OpOutput $E 'stagingFolder' $stage 0 $true $null
    $null = Save-OpEntry $E $false
    try { $null = [System.IO.Directory]::CreateDirectory($into) } catch {
        Stop-With 'share_unreachable' 'Nothing could be written on the share. This computer''s own account (the computer name followed by $) needs the right to write on the share and on the folder.'
    }
    return (Start-TxExport $E $into)
}
function Invoke-Step-write-manifest($E, $Step, $X) { return @{ work = @{ name = 'manifest' } } }
# Runs in a work task: every file of the finished export is read back from the share, and its size and SHA-256 written beside it. An import
# with copy compares its copy with these.
function Work-write-manifest($E, $Step, $X) {
    $made = Get-TxExported $E
    if ($null -eq $made) { Stop-With 'command_failed' 'The finished export is not in the staging folder.' }
    $root = [string]$made.FullName
    $tree = Get-ShareTree $root
    if ($tree.links.Count -gt 0) { Stop-With 'share_path_refused' 'The export folder on the share holds a link, so it is not used.' }
    $rows = @()
    $bytes = [long]0
    foreach ($f in @($tree.files | Sort-Object)) {
        $rel = ([string]$f).Substring($root.TrimEnd('\').Length + 1)
        if ($rel -eq 'easyrmm-export.json') { continue }
        if ((Get-ShareRelativeReason $rel) -ne '') { Stop-With 'command_failed' ('The export holds a file that is not expected: ' + $rel + '.') }
        $size = [long](Get-Item -LiteralPath $f -Force).Length
        $hash = Get-TxSha256 ([string]$f)
        $bytes += $size
        $rows += [pscustomobject][ordered]@{ path = $rel; size = $size; sha256 = $hash }
    }
    $manifest = [pscustomobject][ordered]@{ version = 1; opId = [string]$E.opId; vmId = (Get-TxParam $E 'vmId'); vmName = (Get-TxParam $E 'vmName'); generation = [int](Get-Prop $E.params 'generation'); createdAt = (Get-NowText); files = @($rows) }
    [System.IO.File]::WriteAllText($root.TrimEnd('\') + '\easyrmm-export.json', (ConvertTo-Json -InputObject $manifest -Depth 5))
    return @{ files = $rows.Count; bytes = $bytes }
}
# Roll back of an export to a share. The staging folder is the one this operation's ID names, under the folder of the request, and nothing outside
# it is looked at. A link anywhere in it, or on the way to it, refuses the whole roll back before anything is deleted; so does a file of a kind
# an export does not hold, or one named by the ID of another virtual machine the server lists.
function Undo-delete_share_staged($E, $Step, $Ids) {
    $folder = Get-TxParam $E 'path'
    $why = Get-SharePathReason $folder $false
    if ($why -ne '') { Stop-With 'share_path_refused' $why }
    $stage = Get-TxStage $E
    if ($stage -notmatch '\\\.easyrmm-partial-[0-9a-f]{8}$') { Stop-With 'share_path_refused' 'The staging folder of this operation is not the one expected, so nothing was deleted.' }
    if (-not (Test-ShareFolder $folder)) { Stop-With 'share_unreachable' 'The share cannot be read, so nothing is known about the staging folder. Nothing was deleted; Roll back again when the share answers.' }
    if (-not (Test-ShareFolder $stage)) { return }
    if ((Test-ShareLinkUnder $folder) -or (Test-LinkItem $stage)) { Stop-With 'share_path_refused' 'The staging folder on the share, or a folder on the way to it, is a link, so nothing was deleted. Remove the link on the computer that serves the share, then Roll back again.' }
    $tree = Get-ShareTree $stage
    if ($tree.links.Count -gt 0) { Stop-With 'share_path_refused' 'The staging folder on the share holds a link, so nothing was deleted. Remove the link on the computer that serves the share, then Roll back again.' }
    $own = ConvertTo-GuidText (Get-TxParam $E 'vmId')
    $listed = $null
    if ($null -ne $Ids) { $listed = ConvertTo-RegisteredSet $Ids }
    $inside = $stage + '\'
    foreach ($f in @($tree.files)) {
        $full = [System.IO.Path]::GetFullPath([string]$f)
        if (-not $full.StartsWith($inside, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'share_path_refused' 'A file is not inside the staging folder, so nothing was deleted.' }
        $leaf = [System.IO.Path]::GetFileName($full)
        if ($leaf -ne 'easyrmm-export.json' -and -not (Test-ExportFileKind $leaf)) { Stop-With 'share_path_refused' ('The staging folder holds a file that an export does not (' + $leaf + '), so nothing was deleted.') }
        $g = [guid]::Empty
        if (@('.vmcx', '.vmrs', '.vmgs', '.vsv', '.bin') -contains [System.IO.Path]::GetExtension($leaf).ToLowerInvariant() -and [guid]::TryParse([System.IO.Path]::GetFileNameWithoutExtension($leaf), [ref]$g) -and $g.ToString() -ne $own) {
            if ($null -eq $listed -or $listed -contains $g.ToString().Substring(0, 8)) { Stop-With 'vhd_in_use' ('A file in the staging folder is named by another virtual machine''s ID (' + $leaf + '), so nothing was deleted.') }
        }
    }
    foreach ($f in @($tree.files)) { Remove-TxOwnedFile ([string]$f) $stage }
    foreach ($d in @($tree.folders | Sort-Object { ([string]$_).Length } -Descending)) { Remove-TxEmptyFolder ([string]$d) }
    Remove-TxEmptyFolder $stage
}

# ======================================================================================================================
# kind import_copy (vm_import mode copy, W3-5): copy (one BITS job, this computer's own account reading the share), complete, verify (a work
# task: size, SHA-256 and Test-VHD of every file), promote (the staging folder is given the machine's name), then the import of kind import on
# the local copy. The staging folder is <destination>\.easyrmm-partial-<opId8>.
# ======================================================================================================================
function Get-TxCopyStage($E) {
    return (Join-Path (Get-TxParam $E 'destination') ('.easyrmm-partial-' + ([string]$E.opId).Substring(0, 8)))
}
function Get-TxCopyFiles($E) { return @(Get-Prop $E.params 'files') }
# Takes the BITS jobs written down for this operation away, by their IDs.
function Remove-TxCopyJobs($E) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne 'bitsJob' -or [string]$o.state -eq 'gone') { continue }
        $job = Get-BitsJobById ([string]$o.value)
        if ($null -ne $job) { Remove-BitsTransfer -BitsJob $job -ErrorAction Stop }
        Set-Prop $o 'state' 'gone'
    }
}
function Invoke-Step-import_copy-copy($E, $Step, $X) {
    $source = Get-TxParam $E 'path'
    $dest = Get-TxParam $E 'destination'
    $why = Get-SharePathReason $source $false
    if ($why -ne '') { Stop-With 'share_path_refused' $why }
    Open-ShareFolder $source
    Assert-ShareEncryption $source (Test-TxShareRequired $E)
    if ((Get-PathReason $dest) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    # A folder the request asked for is made here, before the step looks for it.
    if ((Get-Prop $E.params 'createFolder') -eq $true) { New-RequestedFolder $E (Get-TxParam $E 'destination') ([int]$Step.index) }
    if (-not (Test-Path -LiteralPath $dest -PathType Container)) { Stop-With 'not_found' 'The destination folder is not there any more.' }
    if (Test-Path -LiteralPath (Get-TxParam $E 'final')) { Stop-With 'exists' 'A folder of the machine''s name appeared in the destination, so nothing was copied.' }
    $files = Get-TxCopyFiles $E
    $bad = Get-ShareMissing $source $files
    if ($bad.Count -gt 0) { Stop-With 'import_size_mismatch' (Get-ShareMissingRefusal ([string]$bad[0])) }
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne 'bitsJob' -or [string]$o.state -eq 'gone') { continue }
        $old = Get-BitsJobById ([string]$o.value)
        if ($null -ne $old -and [string]$old.JobState -ne 'Error' -and [string]$old.JobState -ne 'Cancelled') { Stop-With 'job_unknown' 'A copy job of this operation is still there and is not finished. It is watched, not replaced.' }
    }
    Remove-TxCopyJobs $E
    $stage = Get-TxCopyStage $E
    if (Test-ReparseUnder $stage) { Stop-With 'path_refused' 'The staging folder is a link, so nothing was copied.' }
    $null = Add-OpOutput $E 'stagingFolder' $stage 0 $true $null
    $null = Save-OpEntry $E $false
    $sources = @()
    $targets = @()
    foreach ($f in $files) {
        $target = Join-Path $stage ([string]$f.path)
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
        # What an earlier try left in its own staging folder is replaced.
        if (Test-Path -LiteralPath $target -PathType Leaf) { Remove-TxOwnedFile $target $stage }
        $sources += ($source.TrimEnd('\') + '\' + [string]$f.path)
        $targets += $target
    }
    $job = $null
    $kind = ''
    try {
        $job = Start-BitsTransfer -Source $sources -Destination $targets -Asynchronous -TransferType Download -Priority Foreground -RetryInterval 60 -DisplayName ('EasyRMM import ' + ([string]$E.opId).Substring(0, 8)) -ErrorAction Stop
    } catch { $kind = $_.Exception.GetType().Name }
    if ($null -eq $job) { Stop-With 'command_failed' ('The copy job could not be started (' + $kind + ').') }
    $id = ([guid]$job.JobId).ToString()
    $null = Add-OpOutput $E 'bitsJob' $id 0 $true $null
    $null = Save-OpEntry $E $false
    return @{ jobId = $id; jobKind = 'bits' }
}
function Invoke-Step-import_copy-complete($E, $Step, $X) {
    $stage = Get-TxCopyStage $E
    $id = [string](Get-Prop (@($E.steps)[0]) 'jobId')
    if ($id -eq '') { Stop-With 'job_unknown' 'The ID of the copy job was not written down, so the job cannot be found. Nothing is assumed: Roll back, or start the import again.' }
    $job = Get-BitsJobById $id
    if ($null -ne $job) {
        if ([string]$job.JobState -ne 'Transferred') { Stop-With 'job_unknown' 'The copy job has not finished. Nothing was changed.' }
        try { Complete-BitsTransfer -BitsJob $job -ErrorAction Stop } catch { Stop-With 'command_failed' 'The copy job could not be finished.' }
    }
    foreach ($f in @(Get-TxCopyFiles $E)) {
        if (-not (Test-Path -LiteralPath (Join-Path $stage ([string]$f.path)) -PathType Leaf)) { Stop-With 'command_failed' 'The copy job finished, but a file is not in the staging folder.' }
    }
    return @{ done = $true }
}
function Invoke-Step-import_copy-verify($E, $Step, $X) { return @{ work = @{ name = 'verify' } } }
# Runs in a work task: every copied file has the size and SHA-256 the export listed, and every disk is a sound virtual hard disk.
function Work-import_copy-verify($E, $Step, $X) {
    $stage = Get-TxCopyStage $E
    $count = 0
    foreach ($f in @(Get-TxCopyFiles $E)) {
        $rel = [string]$f.path
        $local = Join-Path $stage $rel
        $item = Get-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue
        if ($null -eq $item -or [long]$item.Length -ne [long]$f.size) { Stop-With 'import_size_mismatch' ('A copied file is not the size the export listed: ' + $rel + '. Nothing was registered.') }
        if ((Get-TxSha256 $local) -ne [string]$f.sha256) { Stop-ImportHashMismatch ('A copied file is not the file that was exported (its checksum differs): ' + $rel + '. Nothing was registered.') }
        $count++
    }
    # After every file is in place: a differencing disk is tested with its parents.
    foreach ($f in @(Get-TxCopyFiles $E)) {
        $rel = [string]$f.path
        if (@('.vhd', '.vhdx', '.avhd', '.avhdx') -notcontains [System.IO.Path]::GetExtension($rel).ToLowerInvariant()) { continue }
        $sound = $false
        try { $sound = [bool](Hyper-V\Test-VHD -Path (Join-Path $stage $rel) -ErrorAction Stop) } catch { $sound = $false }
        if (-not $sound) { Stop-VhdInvalid ('A copied disk is not a sound virtual hard disk: ' + $rel + '. Nothing was registered.') }
    }
    return @{ files = $count }
}
function Test-Step-import_copy-promote($E, $Step, $X) {
    $final = Get-TxParam $E 'final'
    if ((Get-TxOutputValue $E 'folder') -eq $final -and (Test-Path -LiteralPath $final -PathType Container) -and -not (Test-Path -LiteralPath (Get-TxCopyStage $E))) { return 'done' }
    return 'notdone'
}
function Invoke-Step-import_copy-promote($E, $Step, $X) {
    $stage = Get-TxCopyStage $E
    $final = Get-TxParam $E 'final'
    if ($null -eq (Get-Prop (@($E.steps)[2]) 'workResult')) { Stop-ImportHashMismatch 'The copy was not checked, so it is not used.' }
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A folder of the machine''s name appeared in the destination, so nothing was moved. The checked copy stays in its staging folder.' }
    if ((Get-PathReason $final) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    $null = Add-OpOutput $E 'folder' $final ([int]$Step.index) $false $null
    $null = Save-OpEntry $E $false
    [System.IO.Directory]::Move($stage, $final)
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'stagingFolder') { Set-Prop $o 'state' 'promoted' } }
    return @{ done = $true }
}
function Invoke-Step-import_copy-define($E, $Step, $X) { return (Invoke-Step-import-define $E $Step $X) }
function Test-Step-import_copy-define($E, $Step, $X) { return (Test-Step-import-define $E $Step $X) }
function Invoke-Step-import_copy-check_disks($E, $Step, $X) { return (Invoke-Step-import-check_disks $E $Step $X) }
function Invoke-Step-import_copy-adapters($E, $Step, $X) { return (Invoke-Step-import-adapters $E $Step $X) }
function Invoke-Step-import_copy-realize($E, $Step, $X) { return (Invoke-Step-import-realize $E $Step $X) }
function Test-Step-import_copy-realize($E, $Step, $X) { return (Test-Step-import-realize $E $Step $X) }
# tidy (a new ID only): the machine has its own configuration now, so what was copied under the exported machine's ID goes. It never fails
# the import; a file that stays is listed in Leftovers once the import is finished.
function Invoke-Step-import_copy-tidy($E, $Step, $X) {
    try { $copy = Get-ImportedCopy $E; if ($null -ne $copy) { $null = @(Remove-ImportStrays $copy) } } catch { $null = $_ }
    return @{ done = $true }
}
function Test-Step-import_copy-tidy($E, $Step, $X) {
    $copy = Get-ImportedCopy $E
    if ($null -eq $copy -or @(Get-ImportStrays $copy).Count -eq 0) { return 'done' }
    return 'notdone'
}
# Roll back of the copy: the BITS job, then the files of the export that this operation put into its own folder (the staging folder, or the
# folder it gave the machine's name), and the folders they leave empty. They are copies of an export named by the exporting machine's own ID,
# which the server lists, so the list of registered IDs is no guide here: a file is kept, and nothing at all is deleted, when a virtual machine,
# planned machine or checkpoint of this computer, or a disk outside the folder, uses any of them.
function Undo-delete_copy($E, $Step, $Ids) {
    Remove-TxCopyJobs $E
    $stage = Get-TxCopyStage $E
    $final = Get-TxParam $E 'final'
    $folders = @()
    if (Test-Path -LiteralPath $stage -PathType Container) { $folders += $stage }
    elseif ((Get-TxOutputValue $E 'folder') -eq $final -and (Test-Path -LiteralPath $final -PathType Container)) { $folders += $final }
    foreach ($folder in $folders) {
        if ((Get-PathReason $folder $true) -ne '' -or (Test-ReparseUnder $folder)) { Stop-With 'path_refused' 'The folder of the copy cannot be used, so nothing was deleted.' }
        $fu = Get-VmFileUse @($folder)
        $inside = $folder.TrimEnd('\').ToLowerInvariant() + '\'
        foreach ($key in @($fu.Roots.Keys)) {
            if ($key -eq $folder.ToLowerInvariant() -or $key.StartsWith($inside)) { Stop-With 'vhd_in_use' 'A virtual machine of this computer uses the copied folder, so nothing was deleted.' }
        }
        $mine = @()
        foreach ($f in @(Get-TxCopyFiles $E)) {
            $path = Join-Path $folder ([string]$f.path)
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
            if (Test-ReparseUnder $path) { Stop-With 'path_refused' 'The copy goes through a link, so nothing was deleted.' }
            foreach ($u in @(Get-DiskUsers $fu.Disk $path)) {
                if ([string]$u.id -ne '' -or -not ([string]$u.name).ToLowerInvariant().StartsWith($inside)) { Stop-With 'vhd_in_use' 'A virtual machine or a disk of this computer uses a copied file, so nothing was deleted.' }
            }
            $mine += $path
        }
        foreach ($path in $mine) { Remove-TxOwnedFile $path $folder }
        foreach ($d in @(Get-ChildItem -LiteralPath $folder -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
            $null = Remove-FolderIfEmpty ([string]$d.FullName)
        }
        $null = Remove-FolderIfEmpty $folder
    }
}
function Get-Safe-import_copy($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    $text = 'The export is being copied from the share into a staging folder. Nothing is registered. Resume watches the same copy job, or starts it again; Roll back removes the job and what was copied.'
    if ($name -eq 'complete' -or $name -eq 'verify') { $text = 'The copy is in its staging folder and is being checked. Nothing is registered. Resume checks it again; Roll back deletes the copy.' }
    if ($name -eq 'promote') { $text = 'The copy was checked and is given the machine''s name next. Nothing is registered. Resume goes on; Roll back deletes the copy.' }
    if ($name -eq 'tidy') { $text = 'The virtual machine is registered with its new ID. Resume takes away the copied files of the exported machine''s ID that are left.' }
    if (@('define', 'check_disks', 'adapters', 'realize') -contains $name) { $text = 'The copy is in its folder and is being imported. Resume goes on; Roll back removes the planned virtual machine and the copy. If the machine is already registered, nothing of it is deleted.' }
    return [pscustomobject]@{ code = 'import_copy.' + $name; text = $text }
}

# ======================================================================================================================
# kind storage_move: vm_move_storage and vhd_move. Step move: Hyper-V's storage migration to this host, started and then watched.
# The virtual machine is not changed until Hyper-V says the move is done. Both ends are recorded before anything is written: folders for
# a move of the machine's files, the two disk files (never their folders, which may hold other disks) for a move of one disk.
# ======================================================================================================================
function Get-TxMigrationSettings([int]$Type) {
    foreach ($i in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemMigrationSettingData)) {
        if ([int]$i.MigrationType -eq $Type) { return $i }
    }
    return $null
}
# Where the one disk of vhd_move is to be.
function Get-TxDiskTarget($E) {
    return (Join-Path (Get-TxParam $E 'path') ([System.IO.Path]::GetFileName((Get-TxParam $E 'diskPath'))))
}
# Whether the VM already is where the move was to put it: the configuration root and, unless only the configuration moves, every disk
# under the destination; for one disk, that disk attached from the destination.
function Test-TxMoved([string]$VmId, [string]$Dest, [string]$Scope = 'all', [string]$Disk = '') {
    $sys = Get-TxSystem $VmId 'Msvm_ComputerSystem'
    if ($null -eq $sys) { return $false }
    $settings = Get-TxSettings $sys
    if ($null -eq $settings) { return $false }
    if ($Disk -ne '') { return (@(Get-TxDisks $settings | Where-Object { $_.path.Equals($Disk, [StringComparison]::OrdinalIgnoreCase) }).Count -eq 1) }
    if (-not ([string]$settings.ConfigurationDataRoot).TrimEnd('\').Equals($Dest.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if ($Scope -eq 'config') { return $true }
    foreach ($d in @(Get-TxDisks $settings)) {
        if ($d.kind -eq 'disk' -and -not (Test-TxInside $d.path $Dest)) { return $false }
    }
    return $true
}
# Starts Hyper-V's storage migration with the settings as they are to be ($Disks: the disk settings that change, none when no disk moves).
function Start-TxStorageMove($System, $Settings, [string[]]$Disks) {
    $ms = Get-TxMigrationSettings 32769
    if ($null -eq $ms) { Stop-With 'not_supported' 'This version of Hyper-V cannot move a virtual machine''s storage this way.' }
    $mig = @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemMigrationService)[0]
    $call = @{ ComputerSystem = $System; MigrationSettingData = (ConvertTo-TxCimText $ms); NewSystemSettingData = (ConvertTo-TxCimText $Settings) }
    if ($Disks.Count -gt 0) { $call.NewResourceSettingData = $Disks }
    $r = Invoke-CimMethod -InputObject $mig -MethodName MigrateVirtualSystemToHost -Arguments $call -ErrorAction Stop
    if ([int]$r.ReturnValue -ne 4096) { Stop-ForCimCode ([int]$r.ReturnValue) }
    return @{ jobId = (Get-TxJobId $r); jobKind = 'vmms' }
}
function Invoke-Step-storage_move-move($E, $Step, $X) {
    $dest = Get-TxParam $E 'path'
    # A clustered machine's storage goes to a cluster shared volume (cluster_vm_move_storage), which has rules of its own.
    $csv = Get-TxParam $E 'csvVolume'
    if ($csv -ne '') { if ((Get-CsvPathReason $dest $csv) -ne '') { Stop-With 'csv_path_refused' 'That folder cannot be used.' } }
    elseif ((Get-PathReason $dest) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    $vmId = ConvertTo-GuidText (Get-TxParam $E 'vmId')
    $sys = Get-TxSystem $vmId 'Msvm_ComputerSystem'
    if ($null -eq $sys) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $settings = Get-TxSettings $sys
    $disk = Get-TxParam $E 'diskPath'
    if ($disk -ne '') {
        $found = @(Get-TxDisks $settings | Where-Object { $_.kind -eq 'disk' -and $_.path.Equals($disk, [StringComparison]::OrdinalIgnoreCase) })
        if ($found.Count -ne 1) { Stop-With 'disk_changed' 'The virtual machine no longer uses that disk.' }
        $target = Get-TxDiskTarget $E
        if (Test-Path -LiteralPath $target) { Stop-With 'exists' 'That folder already has a file of the disk''s name.' }
        $null = Add-OpOutput $E 'file' $disk 0 $true $null
        $null = Add-OpOutput $E 'file' $target 0 $true $null
        # A folder this move makes for the disk is the machine's own: a delete of the machine takes it once it is empty.
        if (-not (Test-Path -LiteralPath $dest)) { $null = Add-OpOutput $E 'madeFolder' $dest 0 $false $null }
        $null = Save-OpEntry $E $false
        $null = [System.IO.Directory]::CreateDirectory($dest)
        $found[0].setting.HostResource = @($target)
        return (Start-TxStorageMove $sys $settings @((ConvertTo-TxCimText $found[0].setting)))
    }
    $configOnly = ((Get-TxParam $E 'scope') -eq 'config')
    $source = [string]$settings.ConfigurationDataRoot
    # Both folders are leftover candidates (the source keeps what the move did not take; the target holds a half move). The host's two
    # default folders are never offered, and neither is a source that keeps disks of the machine.
    $defaults = @()
    $h = Hyper-V\Get-VMHost
    foreach ($f in @([string]$h.VirtualMachinePath, [string]$h.VirtualHardDiskPath)) { if ($f -ne '') { $defaults += $f.TrimEnd('\').ToLowerInvariant() } }
    $keepsDisks = $configOnly -and @(Get-TxDisks $settings | Where-Object { Test-TxInside $_.path $source }).Count -gt 0
    if ($source -ne '' -and -not $keepsDisks -and $defaults -notcontains $source.TrimEnd('\').ToLowerInvariant()) { $null = Add-OpOutput $E 'folder' $source 0 $true $null }
    $null = Add-OpOutput $E 'folder' $dest 0 $true $null
    $null = Save-OpEntry $E $false
    $res = @()
    if ($configOnly) {
        $null = [System.IO.Directory]::CreateDirectory($dest)
    } else {
        $disks = Join-Path $dest 'Virtual Hard Disks'
        $null = [System.IO.Directory]::CreateDirectory($disks)
        $used = @{}
        foreach ($a in @(Get-TxDisks $settings)) {
            if ($a.kind -ne 'disk') { continue }
            $leaf = [System.IO.Path]::GetFileName($a.path)
            $try = 1
            while ($used.ContainsKey($leaf.ToLowerInvariant())) {
                $try++
                $leaf = [System.IO.Path]::GetFileNameWithoutExtension($a.path) + '_' + [string]$try + [System.IO.Path]::GetExtension($a.path)
            }
            $used[$leaf.ToLowerInvariant()] = $true
            $a.setting.HostResource = @((Join-Path $disks $leaf))
            $res += (ConvertTo-TxCimText $a.setting)
        }
    }
    $settings.ConfigurationDataRoot = $dest
    $settings.SnapshotDataRoot = $dest
    $settings.SwapFileDataRoot = $dest
    $settings.GuestStateDataRoot = $dest
    return (Start-TxStorageMove $sys $settings $res)
}
function Test-Step-storage_move-move($E, $Step, $X) {
    $disk = ''
    if ((Get-TxParam $E 'diskPath') -ne '') { $disk = Get-TxDiskTarget $E }
    if (Test-TxMoved (ConvertTo-GuidText (Get-TxParam $E 'vmId')) (Get-TxParam $E 'path') (Get-TxParam $E 'scope') $disk) { return 'done' }
    return 'notdone'
}
# vhd_move only: the disk at its new place is the machine's, not a leftover. (Until the move succeeded it is one, so this is a step of its own.)
function Invoke-Step-storage_move-keep($E, $Step, $X) {
    $target = Get-TxDiskTarget $E
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'file' -and [string]$o.value -eq $target) { Set-Prop $o 'state' 'promoted' } }
    return @{ done = $true }
}
function Test-Step-storage_move-keep($E, $Step, $X) {
    $target = Get-TxDiskTarget $E
    if (@($E.outputs | Where-Object { [string]$_.value -eq $target -and [string]$_.state -eq 'promoted' }).Count -gt 0) { return 'done' }
    return 'notdone'
}
# cluster_vm_move_storage only: the cluster's configuration resource reads where the machine's files are now.
function Invoke-Step-storage_move-cluster_refresh($E, $Step, $X) {
    $null = Update-ClusterVirtualMachineConfiguration -VMId ([guid](Get-TxParam $E 'vmId')) -ErrorAction Stop
    return @{ done = $true }
}
function Test-Step-storage_move-cluster_refresh($E, $Step, $X) { return 'notdone' }
function Get-Safe-storage_move($E, $Step = $null, $X = $null) {
    return [pscustomobject]@{ code = 'storage_move.move'; text = 'The virtual machine is not changed until Hyper-V reports the move done: its files are in the old folder or in the new one. Resume looks at which, and finishes the move if it is not yet done.' }
}

# ======================================================================================================================
# kind import: vm_import. Steps define (a planned VM from the configuration), check_disks, adapters, realize.
# ======================================================================================================================
function Get-TxPlannedOf($E) {
    $id = Get-TxOutputValue $E 'plannedVm'
    if ($id -eq '') { Stop-With 'not_found' 'There is no planned virtual machine for this import.' }
    $planned = Get-TxSystem $id 'Msvm_PlannedComputerSystem'
    if ($null -eq $planned) { Stop-With 'not_found' 'The planned virtual machine is not there any more.' }
    return $planned
}
# Gives a planned VM the folder it was imported from (or copied into) for its configuration, checkpoints and paging file, as Import-VM
# -Register does. Hyper-V puts them in the computer's default folder otherwise, and keeps the source computer's paths for the last two.
function Set-TxRoots($Planned, [string]$Root) {
    $settings = Get-TxSettings $Planned
    $settings.ConfigurationDataRoot = $Root
    $settings.SnapshotDataRoot = $Root
    $settings.SwapFileDataRoot = $Root
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ModifySystemSettings -Arguments @{ SystemSettings = (ConvertTo-TxCimText $settings) } -ErrorAction Stop
    $w = Complete-TxCall $r 60
    if ($null -ne $w) { Stop-With 'command_failed' 'Hyper-V could not give the planned virtual machine its folder.' }
}
function Test-Step-import-define($E, $Step, $X) {
    $id = Get-TxOutputValue $E 'plannedVm'
    if ($id -ne '' -and $null -ne (Get-TxSystem $id 'Msvm_PlannedComputerSystem')) { return 'done' }
    return 'notdone'
}
function Invoke-Step-import-define($E, $Step, $X) {
    $vmcx = Get-TxParam $E 'vmcx'
    $root = Get-TxParam $E 'root'
    if ((Get-PathReason $vmcx) -ne '' -or (Get-PathReason $root) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    if (-not (Test-Path -LiteralPath $vmcx -PathType Leaf)) { Stop-With 'not_found' 'The configuration file is not there any more.' }
    $newId = ((Get-TxParam $E 'mode') -eq 'newId')
    # A kept ID is the configuration file's name, so the planned VM is journaled before it exists. A new ID is known only once it does.
    $expect = ''
    if (-not $newId) {
        $g = [guid]::Empty
        if ([guid]::TryParse([System.IO.Path]::GetFileNameWithoutExtension($vmcx), [ref]$g)) { $expect = $g.ToString() }
    }
    if ($expect -ne '') {
        $null = Add-OpOutput $E 'plannedVm' $expect ([int]$Step.index) $true $null
        $null = Save-OpEntry $E $false
    }
    $planned = Import-TxPlanned $vmcx (Join-Path $root 'Snapshots') $newId
    $id = ConvertTo-GuidText ([string]$planned.Name)
    if ($id -ne $expect) {
        $null = Add-OpOutput $E 'plannedVm' $id ([int]$Step.index) $true $null
        $null = Save-OpEntry $E $false
    }
    if (-not ([string]$planned.ElementName).Equals((Get-TxParam $E 'vmName'), [StringComparison]::Ordinal)) {
        if (Remove-TxPlanned $id) { Set-TxOutputsGone $E 'plannedVm' }
        Stop-TxChanged
    }
    return @{ done = $true }
}
function Invoke-Step-import-check_disks($E, $Step, $X) {
    $planned = Get-TxPlannedOf $E
    $id = ConvertTo-GuidText ([string]$planned.Name)
    $root = Get-TxParam $E 'root'
    $settings = Get-TxSettings $planned
    $fu = Get-VmFileUse @($root)
    $bad = Get-TxBadDisk (Resolve-TxDisks $settings $root $fu $id $false)
    if ($null -ne $bad) {
        # A configuration that names a disk outside the folder is never used: the planned VM is destroyed, nothing is registered.
        if (Remove-TxPlanned $id) { Set-TxOutputsGone $E 'plannedVm' }
        Stop-TxDiskOutside $bad
    }
    $null = Resolve-TxDisks $settings $root $fu $id $true
    return @{ done = $true }
}
function Invoke-Step-import-adapters($E, $Step, $X) {
    $planned = Get-TxPlannedOf $E
    $settings = Get-TxSettings $planned
    $null = Set-TxAdapters $settings (Get-TxParam $E 'switchId') $true
    return @{ done = $true }
}
function Test-Step-import-realize($E, $Step, $X) {
    $id = Get-TxOutputValue $E 'plannedVm'
    if ($id -ne '' -and $null -ne (Get-TxSystem $id 'Msvm_ComputerSystem') -and $null -eq (Get-TxSystem $id 'Msvm_PlannedComputerSystem')) { return 'done' }
    return 'notdone'
}
function Invoke-Step-import-realize($E, $Step, $X) {
    $planned = Get-TxPlannedOf $E
    $id = ConvertTo-GuidText ([string]$planned.Name)
    $items = @(Test-TxPlanned $planned)
    if ($items.Count -gt 0) { Stop-TxIncompatible ([string]$items[0].message) }
    # Last, so that the folder of the export is written to by the registration only: an import that is stopped before this leaves it as it was.
    Set-TxRoots $planned (Get-TxParam $E 'root')
    $null = Add-OpOutput $E 'vm' $id ([int]$Step.index) $false $null
    $null = Save-OpEntry $E $false
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName RealizePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    if ([int]$r.ReturnValue -eq 0) { return @{ done = $true } }
    if ([int]$r.ReturnValue -ne 4096) { Stop-ForCimCode ([int]$r.ReturnValue) }
    return @{ jobId = (Get-TxJobId $r); jobKind = 'vmms' }
}
# Roll back: the planned VM is destroyed (only a planned VM, by its ID). A virtual machine that was realized is never touched.
function Undo-destroy_planned($E, $Step, $Ids) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne 'plannedVm' -or [string]$o.state -eq 'gone') { continue }
        if (Remove-TxPlanned ([string]$o.value)) { Set-Prop $o 'state' 'gone' } else { Stop-With 'command_failed' 'Hyper-V could not remove the planned virtual machine.' }
    }
}
function Get-Safe-import($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    $text = 'Nothing is registered. A planned (unregistered) virtual machine may exist: Resume makes it again, Roll back removes it.'
    if ($name -eq 'check_disks') { $text = 'Nothing is registered. A planned virtual machine exists, and its disks are being checked. Resume goes on; Roll back removes it.' }
    if ($name -eq 'adapters') { $text = 'Nothing is registered. A planned virtual machine exists with its disks checked, and its network adapters are being set. Resume goes on; Roll back removes it.' }
    if ($name -eq 'realize') { $text = 'The virtual machine is being registered. Resume checks whether it is and finishes; Roll back removes the planned virtual machine if it is not registered yet.' }
    return [pscustomobject]@{ code = 'import.' + $name; text = $text }
}

# ======================================================================================================================
# kind iso_fetch: iso_fetch (WP-I). Steps: download (a BITS job writes the image into a partial file in a staging folder of its own), complete
# (the job is finished, by its ID), hash (the SHA-256 of the partial file, in a work task), promote (the checked file is renamed to its name).
# The ID of the BITS job is written down, flushed, before the step is called running, and it is the only way the job is found again: never by
# name or by position. A job that cannot be found is not "failed" and not "done": the step is interrupted and a person decides. The image has
# its name only after its SHA-256 matched the one the request carried; the state of a job alone never makes it ready.
# ======================================================================================================================
function Get-IsoFinal($E) { return (Get-TxParam $E 'path') }
function Get-IsoPartOf($E) { return (Get-IsoPartPath (Get-IsoFinal $E) ([string]$E.opId)) }
function Add-IsoOutputOnce($E, [string]$Kind, [string]$Value, [int]$Step) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq $Kind -and [string]$o.value -eq $Value -and [string]$o.state -ne 'gone') { return }
    }
    $null = Add-OpOutput $E $Kind $Value $Step $true $null
}
# BITS says a size it does not know as UInt64.MaxValue; that is -1 here, and never an overflow of a [long].
function ConvertTo-IsoBytes($Value) {
    $u = [uint64]0
    try { $u = [uint64]$Value } catch { return [long]-1 }
    if ($u -gt [uint64][long]::MaxValue) { return [long]-1 }
    return [long]$u
}
# Takes away what an image download made, by the ID written down for it: the job and the partial file and its folder (the rollback of the download step, with
# the IDs the journal kept). A failure of it is not hidden by a refusal that follows: the refusal is the answer, Roll back finishes the rest.
function Remove-IsoPartial($E) {
    $ids = $null
    $raw = Get-OpValue ('Ops\' + [string]$E.opId) 'ids'
    if ($null -ne $raw -and [string]$raw -ne '') { $ids = @(ConvertFrom-Json -InputObject ([string]$raw)) }
    try { Undo-delete_iso_part $E $null $ids } catch { $null = $_ }
}
# The size cap of the download step, read by the runner while the job goes (opt-in: only a step with a Get-Cap-<kind>-<step> function has one). Above it the
# job is cancelled and the partial file removed at once, not at the end; a job that sends bytes and never says how many there will be is stopped the same way.
function Get-Cap-iso_fetch-download($E, $Step, $X) {
    $lim = Get-IsoLimits
    return [pscustomobject][ordered]@{
        max = [long]$lim.maxBytes
        code = 'iso_too_large'
        text = 'The download is larger than the size allowed, so it was stopped. The job and the partial file were removed.'
        unknownCode = 'iso_size_unknown'
        unknownText = 'The server did not say how large the file is, so the download was stopped. The job and the partial file were removed.'
    }
}
# Tells a BITS job (by its ID) to refuse every redirect: IBackgroundCopyJobHttpOptions::SetSecurityFlags with BG_HTTP_REDIRECT_POLICY_DISALLOW (0x200 of
# the redirect mask 0x700), then reads the flags back. $true only when the read-back says it is set. BITS has no cmdlet for this; the interface is not
# IDispatch, so it is declared below (the order of the methods is the order of the interface's table, and the ones before SetSecurityFlags are placeholders).
# A failure of any call is an exception, which the download step treats as "not set". NOT proven on a real host yet (the stand-ins replace this function).
function Set-IsoBitsNoRedirect([string]$JobId) {
    if (-not ('EasyRmm.BitsHttp' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace EasyRmm {
    [ComImport, Guid("5CE34C0D-0DC9-4C1F-897C-DAA1B78CEE7C"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IBackgroundCopyManager {
        void CreateJob([MarshalAs(UnmanagedType.LPWStr)] string displayName, int type, out Guid jobId, [MarshalAs(UnmanagedType.IUnknown)] out object job);
        void GetJob(ref Guid jobId, [MarshalAs(UnmanagedType.IUnknown)] out object job);
        void EnumJobs(int flags, [MarshalAs(UnmanagedType.IUnknown)] out object jobs);
        void GetErrorDescription(int hresult, int languageId, [MarshalAs(UnmanagedType.LPWStr)] out string text);
    }
    [ComImport, Guid("F1BD1079-9F01-4BDC-8036-F09B70095066"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IBackgroundCopyJobHttpOptions {
        void SetClientCertificateByID();
        void SetClientCertificateByName();
        void RemoveClientCertificate();
        void GetClientCertificate();
        void SetCustomHeaders();
        void GetCustomHeaders();
        void SetSecurityFlags(uint flags);
        void GetSecurityFlags(out uint flags);
    }
    public static class BitsHttp {
        public static uint DisallowRedirects(string jobId) {
            Type t = Type.GetTypeFromCLSID(new Guid("4991D34B-80A1-4291-83B6-3328366B9097"));
            IBackgroundCopyManager mgr = (IBackgroundCopyManager)Activator.CreateInstance(t);
            Guid id = new Guid(jobId);
            object job;
            mgr.GetJob(ref id, out job);
            IBackgroundCopyJobHttpOptions http = (IBackgroundCopyJobHttpOptions)job;
            uint flags;
            http.GetSecurityFlags(out flags);
            flags = (flags & ~0x0700u) | 0x0200u;
            http.SetSecurityFlags(flags);
            uint now;
            http.GetSecurityFlags(out now);
            return now;
        }
    }
}
'@
    }
    $flags = [uint32][EasyRmm.BitsHttp]::DisallowRedirects($JobId)
    return (($flags -band 0x0700) -eq 0x0200)
}
function Invoke-Step-iso_fetch-download($E, $Step, $X) {
    $final = Get-IsoFinal $E
    $why = Get-IsoTargetReason (Get-TxParam $E 'finalUrl')
    if ($why -ne '') { Stop-With 'url_refused' $why }
    $why = Get-IsoNameReason ([System.IO.Path]::GetFileName($final))
    if ($why -ne '') { Stop-With 'invalid_params' $why }
    $folder = [System.IO.Path]::GetDirectoryName($final)
    if ((Get-PathReason $folder) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { Stop-With 'not_found' 'The folder for the image is not there any more.' }
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A file of that name is there already, so nothing was downloaded.' }
    $stage = Get-IsoStage $final ([string]$E.opId)
    $part = Get-IsoPartOf $E
    if (Test-Path -LiteralPath $part) { Stop-With 'staging_path' 'A partial file of this download is still there. Roll back removes it.' }
    # A job of an earlier try that ended in an error is removed, by the ID written down for it, before another is made. One that still goes is never
    # replaced: a resume watches it (Reset-StepForResume), and reaching this point with it there is a refusal.
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne 'bitsJob' -or [string]$o.state -eq 'gone') { continue }
        $old = Get-BitsJobById ([string]$o.value)
        if ($null -eq $old) { Set-Prop $o 'state' 'gone'; continue }
        if ([string]$old.JobState -eq 'Error' -or [string]$old.JobState -eq 'Cancelled') {
            Remove-BitsTransfer -BitsJob $old -ErrorAction Stop
            Set-Prop $o 'state' 'gone'
            continue
        }
        Stop-IsoJobUnknown 'A download job of this operation is still there and is not finished. It is watched, not replaced.'
    }
    # Written down, and saved, before anything is made.
    Add-IsoOutputOnce $E 'stagingFolder' $stage 0
    Add-IsoOutputOnce $E 'stagedFile' $part 0
    $null = Save-OpEntry $E $false
    $null = [System.IO.Directory]::CreateDirectory($stage)
    # An error of the cmdlet is never copied: its text may hold the address (which is shown nowhere), so only the kind of the error is said.
    $job = $null
    $kind = ''
    try {
        $job = Start-BitsTransfer -Source (Get-TxParam $E 'finalUrl') -Destination $part -Asynchronous -TransferType Download -Priority Foreground -RetryInterval 60 -RetryTimeout 3600 -ProxyUsage SystemDefault -DisplayName ('EasyRMM image ' + ([string]$E.opId).Substring(0, 8)) -ErrorAction Stop
    } catch { $kind = $_.Exception.GetType().Name }
    if ($null -eq $job) { Stop-With 'command_failed' ('The download job could not be started (' + $kind + ').') }
    $id = ([guid]$job.JobId).ToString()
    $null = Add-OpOutput $E 'bitsJob' $id 0 $true $null
    $null = Save-OpEntry $E $false
    # BITS makes its own request and follows its own redirects, outside the checks of this script. The address it was given was read and passed those checks;
    # now the job is told to refuse every redirect, so it cannot be sent anywhere else. The job is held (suspended) while that is set and read back, and goes
    # on only when it is. A job that cannot be set is removed and nothing is downloaded: the download never runs with redirects allowed.
    $set = $false
    $why = 'the flag was not set'
    try {
        $held = Get-BitsJobById $id
        if ($null -eq $held) { throw 'The download job was not found.' }
        $null = Suspend-BitsTransfer -BitsJob $held -ErrorAction Stop
        $set = (Set-IsoBitsNoRedirect $id) -eq $true
        if ($set) {
            $again = Get-BitsJobById $id
            if ($null -eq $again) { throw 'The download job was not found.' }
            $null = Resume-BitsTransfer -BitsJob $again -Asynchronous -ErrorAction Stop
        }
    } catch { $set = $false; $why = $_.Exception.GetType().Name }
    if (-not $set) {
        $gone = $false
        try {
            $bad = Get-BitsJobById $id
            if ($null -ne $bad) { Remove-BitsTransfer -BitsJob $bad -ErrorAction Stop }
            foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'bitsJob' -and [string]$o.value -eq $id) { Set-Prop $o 'state' 'gone' } }
            $gone = $true
        } catch { $gone = $false }
        if ($gone) { Stop-With 'command_failed' ('The download job could not be told to refuse redirects, so it was removed and nothing was downloaded (' + $why + ').') }
        Stop-With 'command_failed' ('The download job could not be told to refuse redirects and could not be removed (' + $why + '). It is held; Roll back removes it.')
    }
    # The runner writes this ID into the step, flushed, before it calls the step running.
    return @{ jobId = $id; jobKind = 'bits' }
}
function Invoke-Step-iso_fetch-complete($E, $Step, $X) {
    $lim = Get-IsoLimits
    $part = Get-IsoPartOf $E
    $id = [string](Get-Prop (@($E.steps)[0]) 'jobId')
    if ($id -eq '') { Stop-IsoJobUnknown 'The ID of the download job was not written down, so the job cannot be found. Nothing is assumed: Roll back, or start the download again.' }
    $job = Get-BitsJobById $id
    if ($null -eq $job) {
        # The job may have been finished by an earlier try of this step before the record of it was saved: the file is then there, and the next step still checks it.
        if (Test-Path -LiteralPath $part -PathType Leaf) { return @{ done = $true } }
        Stop-IsoJobUnknown 'The download job cannot be found, and the partial file is not there. Nothing is assumed: Roll back, or start the download again.'
    }
    if ([string]$job.JobState -ne 'Transferred') { Stop-IsoJobUnknown 'The download job has not finished. Nothing was changed.' }
    # BITS says a size it does not know as UInt64.MaxValue, which does not fit a [long]: it is -1 here (never an exception), and a size that was never said is
    # not a size that can be checked against the cap, so the job and the partial file are removed.
    $total = ConvertTo-IsoBytes $job.BytesTotal
    $got = ConvertTo-IsoBytes $job.BytesTransferred
    if ($total -lt 0 -or $got -lt 0) {
        Remove-IsoPartial $E
        Stop-With 'iso_size_unknown' 'The size of the download was never said, so it cannot be checked against the size allowed. The job and the partial file were removed.'
    }
    if ($total -gt $lim.maxBytes -or $got -gt $lim.maxBytes) {
        Remove-IsoPartial $E
        Stop-With 'iso_too_large' 'The download is larger than the size allowed, so it was not finished. The job and the partial file were removed.'
    }
    # The text of an error of this cmdlet is not copied either (the job knows the address).
    $kind = ''
    try { Complete-BitsTransfer -BitsJob $job -ErrorAction Stop } catch { $kind = $_.Exception.GetType().Name }
    if ($kind -ne '') { Stop-With 'command_failed' ('The download job could not be finished (' + $kind + ').') }
    if (-not (Test-Path -LiteralPath $part -PathType Leaf)) { Stop-With 'command_failed' 'The download job finished, but the partial file is not there.' }
    return @{ done = $true }
}
function Invoke-Step-iso_fetch-hash($E, $Step, $X) {
    return @{ work = @{ name = 'hash' } }
}
# Runs in a work task: the SHA-256 of the whole partial file, compared with the one the request carried. A file that is not the one asked for is of no use
# to anyone and is deleted at once, through the module's one deleting helper; the step then ends the operation (onFail end).
function Work-iso_fetch-hash($E, $Step, $X) {
    $lim = Get-IsoLimits
    $part = Get-IsoPartOf $E
    if (-not (Test-Path -LiteralPath $part -PathType Leaf)) { Stop-IsoJobUnknown 'The partial file is not there to be checked.' }
    $item = Get-Item -LiteralPath $part -Force
    if ([long]$item.Length -le 0) { Stop-IsoHashMismatch 'The downloaded file is empty.' }
    if ([long]$item.Length -gt $lim.maxBytes) { Stop-With 'iso_too_large' 'The downloaded file is larger than the size allowed.' }
    $want = (Get-TxParam $E 'sha256').ToLowerInvariant()
    $got = Get-TxSha256 $part
    if ($got -ne $want) {
        $gone = Remove-FileSafely $part $null
        $null = Remove-FolderIfEmpty (Get-IsoStage (Get-IsoFinal $E) ([string]$E.opId))
        if ($gone.ok) { Stop-IsoHashMismatch 'The downloaded file is not the one that was asked for: its SHA-256 is different. The file was deleted.' }
        Stop-IsoHashMismatch 'The downloaded file is not the one that was asked for: its SHA-256 is different. The file is kept in its partial folder; it is never used.'
    }
    return @{ sha256 = $got; sizeBytes = [long]$item.Length; lastWriteTicks = [long]$item.LastWriteTimeUtc.Ticks }
}
function Test-Step-iso_fetch-promote($E, $Step, $X) {
    $final = Get-IsoFinal $E
    if ((Get-TxOutputValue $E 'file') -eq $final -and (Test-Path -LiteralPath $final -PathType Leaf) -and -not (Test-Path -LiteralPath (Get-IsoPartOf $E))) { return 'done' }
    return 'notdone'
}
function Invoke-Step-iso_fetch-promote($E, $Step, $X) {
    $final = Get-IsoFinal $E
    $part = Get-IsoPartOf $E
    $want = (Get-TxParam $E 'sha256').ToLowerInvariant()
    # Never ready from the job's state: only a hash that was computed, and that matched, and a file that is the one it was computed on.
    $checked = Get-Prop (@($E.steps)[2]) 'workResult'
    if ($null -eq $checked -or [string](Get-Prop $checked 'sha256') -ne $want) { Stop-IsoHashMismatch 'The download was not checked, so it is not used.' }
    $item = Get-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { Stop-IsoJobUnknown 'The checked partial file is not there.' }
    if ([long]$item.Length -ne [long](Get-Prop $checked 'sizeBytes') -or [long]$item.LastWriteTimeUtc.Ticks -ne [long](Get-Prop $checked 'lastWriteTicks')) {
        Stop-IsoHashMismatch 'The partial file changed after it was checked, so it is not used.'
    }
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A file of that name appeared, so nothing was moved. The checked download stays in its partial folder.' }
    # Journaled before it is made (it is the final name), and the record of the check is kept for the list. A record that cannot be written costs only the shown hash.
    $null = Add-OpOutput $E 'file' $final 3 $false ([long]$item.Length)
    $null = Save-OpEntry $E $false
    try {
        Write-IsoRecord $final ([pscustomobject][ordered]@{ path = $final; sha256 = $want; sizeBytes = [long]$item.Length; lastWriteUtc = $item.LastWriteTimeUtc.ToString('o'); fetchedAt = (Get-NowText); host = ([Uri](Get-TxParam $E 'finalUrl')).IdnHost })
    } catch { $null = $_ }
    [System.IO.File]::Move($part, $final)
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'stagedFile') { Set-Prop $o 'state' 'promoted' } }
    $null = Remove-FolderIfEmpty (Get-IsoStage $final ([string]$E.opId))
    return @{ done = $true }
}
# Roll back: the BITS job, by the ID written down for it, and the partial file and its folder. Nothing else is touched; a finished image is never here.
function Undo-delete_iso_part($E, $Step, $Ids) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne 'bitsJob' -or [string]$o.state -eq 'gone') { continue }
        $job = Get-BitsJobById ([string]$o.value)
        if ($null -ne $job) { Remove-BitsTransfer -BitsJob $job -ErrorAction Stop }
        Set-Prop $o 'state' 'gone'
    }
    $part = Get-IsoPartOf $E
    if (Test-Path -LiteralPath $part -PathType Leaf) {
        $r = Remove-FileSafely $part $Ids
        if (-not $r.ok -and [string]$r.reason -ne 'missing') { Stop-With 'command_failed' ('The partial file was kept: ' + [string]$r.reason + '.') }
    }
    $null = Remove-FolderIfEmpty (Get-IsoStage (Get-IsoFinal $E) ([string]$E.opId))
}
function Get-Safe-iso_fetch($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    if ($name -eq 'promote') {
        return [pscustomobject]@{ code = 'iso_fetch.promote'; text = 'The image is complete and its SHA-256 matched. It is in its partial folder and is renamed to its name next. Resume finishes that; Roll back deletes it.' }
    }
    if ($name -eq 'hash') {
        return [pscustomobject]@{ code = 'iso_fetch.hash'; text = 'The image is downloaded and is being checked. It does not have its name yet and nothing can use it. Resume checks it again; Roll back deletes it.' }
    }
    return [pscustomobject]@{ code = 'iso_fetch.download'; text = 'The image is being downloaded into a partial file in a folder of its own, and has no name yet. Resume watches the same download job by its ID, or downloads again if it failed; Roll back removes the job and the partial file.' }
}
