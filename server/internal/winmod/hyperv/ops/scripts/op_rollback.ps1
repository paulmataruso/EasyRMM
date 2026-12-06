Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($fn_ok, $fn_data, $fn_code, $fn_message) {
    $fn_r = [ordered]@{ ok = $fn_ok; version = $version; data = $fn_data; error = $null }
    if (-not $fn_ok) { $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $fn_r -Compress -Depth 8))
}
function Stop-With($fn_code, $fn_message) {
    Write-Result $false $null $fn_code $fn_message
    exit 0
}
function Test-Param($fn_name) {
    return ($null -ne $p.PSObject.Properties[$fn_name])
}
function Get-Prop($fn_o, $fn_name) {
    if ($null -ne $fn_o -and $null -ne $fn_o.PSObject.Properties[$fn_name]) { return $fn_o.$fn_name }
    return $null
}
function Get-Text($fn_o, $fn_name) {
    $fn_v = Get-Prop $fn_o $fn_name
    if ($null -eq $fn_v) { return '' }
    return [string]$fn_v
}
function Get-UtcText($fn_v) {
    if ($null -eq $fn_v) { return $null }
    return ([datetime]$fn_v).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
# An enum's name as snake_case text ("RunningCritical" is "running_critical"). States, health and statuses are read as enums and
# never as the words a cmdlet prints, which a language pack translates (ADR-0099 section 5.1).
function ConvertTo-EnumText($fn_v) {
    if ($null -eq $fn_v) { return '' }
    return ([regex]::Replace($fn_v.ToString(), '(?<=[a-z0-9])(?=[A-Z])', '_')).ToLowerInvariant()
}
function ConvertTo-GuidText($fn_v) {
    if ($null -eq $fn_v) { return '' }
    return ([string]$fn_v).ToLowerInvariant()
}
# A MAC as aa:bb:cc:dd:ee:ff, or '' for an unassigned one.
function ConvertTo-MacText($fn_v) {
    $fn_s = ([string]$fn_v).Replace('-', '').Replace(':', '').ToLowerInvariant()
    if ($fn_s.Length -ne 12 -or $fn_s -eq '000000000000') { return '' }
    return ($fn_s -replace '(..)(?!$)', '$1:')
}
# Compact JSON of a value as text, at most 3,900 characters, for a result's old and new values (the audit copies only text).
function ConvertTo-AuditText($fn_v) {
    if ($null -eq $fn_v) { return '' }
    $fn_t = ConvertTo-Json -InputObject $fn_v -Compress -Depth 6
    if ($fn_t.Length -gt 3900) { $fn_t = $fn_t.Substring(0, 3897) + '...' }
    return $fn_t
}

# A CIM method's return code: 0 is done, 4096 started a job. The others are Hyper-V's own, mapped by number, never by text.
function Stop-ForCimCode([int]$fn_Code) {
    switch ($fn_Code) {
        32768 { Stop-With 'command_failed' 'Hyper-V reported that the operation failed.' }
        32769 { Stop-With 'access_denied' 'Hyper-V refused the operation: this computer is not allowed to make it.' }
        32770 { Stop-With 'not_supported' 'This Hyper-V version does not support the operation.' }
        32773 { Stop-With 'command_failed' 'Hyper-V refused a parameter of the operation.' }
        32774 { Stop-With 'vm_busy' 'The object is in use by another Hyper-V operation.' }
        32775 { Stop-With 'vm_state' 'The virtual machine is not in a state that allows this.' }
        32778 { Stop-With 'insufficient_memory' 'The host does not have enough memory for this.' }
        32779 { Stop-With 'not_found' 'Hyper-V could not find the file.' }
    }
    Stop-With 'command_failed' ('Hyper-V returned code ' + [string]$fn_Code + '.')
}
# A caught error, mapped by the exception's type, its error category (an enum) and, where it carries one, Hyper-V's numeric
# code. The message is copied as display text only and is never read to decide anything.
function Stop-ForHyperVError($fn_err) {
    $fn_ex = $fn_err.Exception
    $fn_t = $fn_ex.GetType().Name
    $fn_cat = ''
    if ($null -ne $fn_err.CategoryInfo) { $fn_cat = $fn_err.CategoryInfo.Category.ToString() }
    if ($fn_t -eq 'UnauthorizedAccessException' -or $fn_cat -eq 'PermissionDenied') { Stop-With 'access_denied' 'Hyper-V refused the operation: this computer is not allowed to make it.' }
    if ($fn_t -eq 'FileNotFoundException' -or $fn_t -eq 'DirectoryNotFoundException' -or $fn_cat -eq 'ObjectNotFound') { Stop-With 'not_found' 'The object was not found.' }
    if ($fn_cat -eq 'ResourceExists') { Stop-With 'exists' 'An object with that name already exists.' }
    $fn_code = Get-Prop $fn_ex 'ErrorCode'
    if ($null -ne $fn_code) {
        $fn_n = 0
        if ([int]::TryParse([string]$fn_code, [ref]$fn_n) -and $fn_n -ge 32768 -and $fn_n -le 32779) { Stop-ForCimCode $fn_n }
    }
    Stop-With 'command_failed' ('The action failed: ' + $fn_t + ': ' + $fn_ex.Message)
}

# The first line of every Hyper-V script except status and tools_install: refuses, in this order, an OS older than Server 2016,
# missing PowerShell tools and a Virtual Machine Management service that does not run.
function Import-HyperV {
    $fn_build = [int](Get-CimInstance -ClassName Win32_OperatingSystem).BuildNumber
    if ($fn_build -lt 14393) { Stop-With 'os_unsupported' 'Hyper-V management needs Windows Server 2016 or later.' }
    if (-not (Get-Module -ListAvailable -Name Hyper-V)) {
        Stop-With 'module_missing' 'The Hyper-V PowerShell tools are not installed on this computer.'
    }
    $fn_svc = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if ($null -eq $fn_svc -or [int]$fn_svc.Status -ne 4) { Stop-With 'hyperv_not_running' 'The Hyper-V Virtual Machine Management service is not running.' }
    Import-Module -Name Hyper-V -ErrorAction Stop
}

# Objects are found by their ID, never by a name a cmdlet could read as a wildcard: the ID is parsed as a GUID, the cmdlet gets
# -Id, and exactly one object must come back. A name is only ever compared with -ceq.
function ConvertTo-TargetGuid([string]$fn_Id) {
    $fn_g = [guid]::Empty
    if (-not [guid]::TryParse($fn_Id, [ref]$fn_g)) { Stop-With 'not_found' 'The object was not found.' }
    return $fn_g
}
function Get-TargetVm([string]$fn_Id, [string]$fn_Name) {
    $fn_g = ConvertTo-TargetGuid $fn_Id
    $fn_found = @(Hyper-V\Get-VM -Id $fn_g -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $fn_vm = $fn_found[0]
    if ($fn_Name -ne '' -and -not ([string]$fn_vm.Name).Equals($fn_Name, [StringComparison]::Ordinal)) {
        Stop-With 'vm_renamed' 'The virtual machine has been renamed. Read the list again.'
    }
    return $fn_vm
}
function Get-TargetSwitch([string]$fn_Id) {
    $fn_g = ConvertTo-TargetGuid $fn_Id
    $fn_found = @(Hyper-V\Get-VMSwitch -Id $fn_g -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { Stop-With 'not_found' 'The virtual switch was not found.' }
    return $fn_found[0]
}
function Get-TargetCheckpoint([string]$fn_Id) {
    $fn_g = ConvertTo-TargetGuid $fn_Id
    $fn_found = @(Hyper-V\Get-VMSnapshot -Id $fn_g -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { Stop-With 'not_found' 'The checkpoint was not found.' }
    return $fn_found[0]
}
# An adapter or an integration service of one VM: matched with -eq on its ID, or on the GUID at the end of its ID.
function Get-TargetAdapter($fn_Vm, [string]$fn_Id) {
    $fn_want = (ConvertTo-TargetGuid $fn_Id).ToString()
    $fn_found = @(Hyper-V\Get-VMNetworkAdapter -VM $fn_Vm | Where-Object { ([string]$_.Id).Split('\')[-1].ToLowerInvariant() -eq $fn_want })
    if ($fn_found.Count -ne 1) { Stop-With 'not_found' 'The network adapter was not found.' }
    return $fn_found[0]
}
function Get-TargetIntegration($fn_Vm, [string]$fn_Id) {
    $fn_want = (ConvertTo-TargetGuid $fn_Id).ToString()
    $fn_found = @(Hyper-V\Get-VMIntegrationService -VM $fn_Vm | Where-Object { ([string]$_.Id).Split('\')[-1].ToLowerInvariant() -eq $fn_want })
    if ($fn_found.Count -ne 1) { Stop-With 'not_found' 'The integration service was not found.' }
    return $fn_found[0]
}

# What the server also checks on its last read of the host: a change to a clustered or shielded VM is refused here too.
function Test-VmShielded($fn_Vm) {
    try { return ((Hyper-V\Get-VMSecurity -VM $fn_Vm -ErrorAction Stop).Shielded -eq $true) } catch { return $false }
}
function Assert-VmChangeable($fn_Vm) {
    if ($fn_Vm.IsClustered -eq $true) { Stop-With 'clustered_vm' 'This virtual machine is clustered. Manage it in Failover Cluster Manager.' }
    if (Test-VmShielded $fn_Vm) { Stop-With 'shielded_vm' 'This virtual machine is shielded; EasyRMM does not change it.' }
}
function Assert-VmState($fn_Vm, [string[]]$fn_Allowed) {
    if ($fn_Allowed -notcontains (ConvertTo-EnumText $fn_Vm.State)) { Stop-With 'vm_state' 'The virtual machine is not in a state that allows this.' }
}
function Assert-VmOff($fn_Vm) {
    if ((ConvertTo-EnumText $fn_Vm.State) -ne 'off') { Stop-With 'vm_must_be_off' 'Turn the virtual machine off first; Hyper-V does not allow this change while it runs.' }
}
# VMMS may be merging, exporting or snapshotting: its secondary operational status (an enum) says so, EasyRMM's own run table does not.
function Test-VmBusy($fn_Vm) {
    foreach ($fn_s in @($fn_Vm.SecondaryOperationalStatus)) {
        if ($null -ne $fn_s -and $fn_s.ToString() -ne 'None' -and $fn_s.ToString() -ne 'Ok') { return $true }
    }
    return $false
}
function Assert-VmNotBusy($fn_Vm) {
    if (Test-VmBusy $fn_Vm) { Stop-With 'vm_busy' 'Hyper-V is still working on this virtual machine. Follow it in Tasks.' }
}
# A VM that creation left half-made carries the marker in its notes until the last step.
function Test-VmIncomplete($fn_Vm) {
    return ([string]$fn_Vm.Notes).StartsWith('EasyRMM:creating:', [StringComparison]::Ordinal)
}
# Waits at most this many seconds (60 at most) for a state; returns the VM as it is then.
function Wait-VmState($fn_Vm, [string]$fn_Want, [int]$fn_Seconds) {
    if ($fn_Seconds -gt 60) { $fn_Seconds = 60 }
    $fn_until = [datetime]::UtcNow.AddSeconds($fn_Seconds)
    $fn_cur = $fn_Vm
    while ($true) {
        $fn_cur = Hyper-V\Get-VM -Id $fn_Vm.Id -ErrorAction Stop
        if ((ConvertTo-EnumText $fn_cur.State) -eq $fn_Want -or [datetime]::UtcNow -ge $fn_until) { return $fn_cur }
        Start-Sleep -Milliseconds 500
    }
}

# A CIM method that starts a VMMS job: the return value 0 is done and 4096 is a job that Tasks follows. The result is
# {done, jobId}; any other value is a refusal.
function Get-JobResult($fn_Result) {
    $fn_rv = [int]$fn_Result.ReturnValue
    if ($fn_rv -eq 0) { return [ordered]@{ done = $true; jobId = '' } }
    if ($fn_rv -ne 4096) { Stop-ForCimCode $fn_rv }
    $fn_id = ''
    $fn_job = Get-Prop $fn_Result 'Job'
    if ($null -ne $fn_job) { $fn_id = ConvertTo-GuidText (Get-Prop $fn_job 'InstanceID') }
    return [ordered]@{ done = $false; jobId = $fn_id }
}
function Start-VmmsJob($fn_Target, [string]$fn_Method, $fn_Arguments) {
    $fn_r = Invoke-CimMethod -InputObject $fn_Target -MethodName $fn_Method -Arguments $fn_Arguments -ErrorAction Stop
    return (Get-JobResult $fn_r)
}

# Paths: a fixed volume, none of the system folders, no 8.3 short name and no reparse point, so the path means what it says.
# PowerShell 5.1 has no final-path call without Add-Type, so a short name or a link is refused, not resolved. The two default
# folders of Hyper-V under ProgramData are allowed.
function Get-PathReason([string]$fn_Path, [bool]$fn_AllowStaging = $false) {
    if ($fn_Path.Length -lt 3 -or $fn_Path -notmatch '^[A-Za-z]:\\') { return 'The path must start with a drive letter, as C:\.' }
    if ($fn_Path.IndexOfAny([char[]]@('[', ']', '`', '*', '?', '"', '<', '>', '|')) -ge 0 -or $fn_Path.IndexOf(':', 2) -ge 0) { return 'The path has a character that is not allowed.' }
    $fn_full = ''
    try { $fn_full = [System.IO.Path]::GetFullPath($fn_Path).TrimEnd('\') } catch { return 'The path is not valid.' }
    $fn_di = $null
    try { $fn_di = New-Object System.IO.DriveInfo ($fn_full.Substring(0, 1)) } catch { return 'The drive is not there.' }
    if ($fn_di.DriveType.ToString() -ne 'Fixed') { return 'Only a fixed disk of this computer can be used.' }
    $fn_segments = @()
    if ($fn_full.Length -gt 3) { $fn_segments = $fn_full.Substring(3).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries) }
    foreach ($fn_seg in $fn_segments) {
        if ($fn_seg -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
        # A folder that holds a write in progress is never a place to read from or build on (ADR-0099 section 1b.5).
        if (-not $fn_AllowStaging -and $fn_seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'This folder holds a file that is still being written, and is not used.' }
    }
    $fn_data = [Environment]::GetFolderPath('CommonApplicationData')
    $fn_own = @((Join-Path $fn_data 'Microsoft\Windows\Hyper-V'), (Join-Path $fn_data 'Microsoft\Windows\Virtual Hard Disks'))
    $fn_inOwn = $false
    foreach ($fn_o in $fn_own) { if ($fn_full.Equals($fn_o, 'OrdinalIgnoreCase') -or $fn_full.StartsWith($fn_o + '\', 'OrdinalIgnoreCase')) { $fn_inOwn = $true } }
    if (-not $fn_inOwn) {
        $fn_blocked = @([Environment]::GetFolderPath('Windows'), [Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'), (Join-Path $fn_data 'Microsoft'))
        foreach ($fn_b in $fn_blocked) {
            if ($fn_b -and ($fn_full.Equals($fn_b, 'OrdinalIgnoreCase') -or $fn_full.StartsWith($fn_b + '\', 'OrdinalIgnoreCase'))) { return 'This folder belongs to Windows or to a program and is not used for virtual machines.' }
        }
        foreach ($fn_seg in $fn_segments) {
            if ($fn_seg -match '^(EasyRMM|EasyPatch)') { return 'An EasyRMM folder is not used for virtual machines.' }
        }
    }
    $fn_walk = $fn_full.Substring(0, 2) + '\'
    foreach ($fn_seg in $fn_segments) {
        $fn_walk = Join-Path $fn_walk $fn_seg
        $fn_item = Get-Item -LiteralPath $fn_walk -Force -ErrorAction SilentlyContinue
        if ($null -eq $fn_item) { break }
        if (([int]$fn_item.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return 'The path goes through a link (a reparse point), which is not allowed.' }
    }
    return ''
}
function Assert-HostPath([string]$fn_Path) {
    $fn_why = Get-PathReason $fn_Path
    if ($fn_why -ne '') { Stop-With 'path_refused' $fn_why }
}

# Free space after a write must stay at or above the larger of 10 percent of the volume and 20 GiB: Hyper-V pauses every VM on a
# full volume. $fn_Bytes is what the change will write.
# The size and free space of the volume of a path (a seam: the harness replaces it with a fixed volume so the reserve is always checked).
function Get-VolumeSpace([string]$fn_Path) {
    $fn_di = New-Object System.IO.DriveInfo ($fn_Path.Substring(0, 1))
    return [pscustomobject]@{ total = [long]$fn_di.TotalSize; free = [long]$fn_di.AvailableFreeSpace }
}
function Get-SpaceReserve([string]$fn_Path, [long]$fn_Bytes) {
    $fn_vol = Get-VolumeSpace $fn_Path
    $fn_reserve = [long][math]::Max([double]($fn_vol.total / 10), [double](20GB))
    $fn_after = [long]$fn_vol.free - $fn_Bytes
    return [ordered]@{ ok = ($fn_after -ge $fn_reserve); freeBytes = [long]$fn_vol.free; reserveBytes = $fn_reserve; afterBytes = $fn_after }
}
function Assert-SpaceReserve([string]$fn_Path, [long]$fn_Bytes) {
    $fn_s = Get-SpaceReserve $fn_Path $fn_Bytes
    if (-not $fn_s.ok) { Stop-With 'insufficient_space' 'There is not enough free space on that disk; Hyper-V pauses every virtual machine on a full disk.' }
}

# Every file any VM or checkpoint uses, found once: each hard disk and the parents up its chain, each DVD, and the parents
# that unattached differencing disks in the usual folders name. Each file lists who uses it ({kind, id, name}: vm, checkpoint,
# dvd, parent of an owner, child disk). A disk outside the folders it scans, whose child is not attached anywhere, is not
# found, and the dialogs say so.
function Add-DiskUse($fn_Use, [string]$fn_Path, [string]$fn_Kind, [string]$fn_OwnerId, [string]$fn_OwnerName) {
    if ([string]::IsNullOrEmpty($fn_Path)) { return }
    $fn_key = $fn_Path.ToLowerInvariant()
    if (-not $fn_Use.Files.ContainsKey($fn_key)) { $fn_Use.Files[$fn_key] = @() }
    $fn_Use.Files[$fn_key] += [pscustomobject]@{ kind = $fn_Kind; id = $fn_OwnerId; name = $fn_OwnerName }
}
function Get-VhdInfo($fn_Use, [string]$fn_Path) {
    $fn_key = $fn_Path.ToLowerInvariant()
    if ($fn_Use.Vhd.ContainsKey($fn_key)) { return $fn_Use.Vhd[$fn_key] }
    $fn_info = $null
    try { $fn_info = Hyper-V\Get-VHD -Path $fn_Path -ErrorAction Stop } catch { $fn_info = $null }
    $fn_Use.Vhd[$fn_key] = $fn_info
    return $fn_info
}
function Add-DiskChain($fn_Use, [string]$fn_Path, [string]$fn_Kind, [string]$fn_OwnerId, [string]$fn_OwnerName) {
    $fn_cur = $fn_Path
    $fn_kind = $fn_Kind
    for ($fn_i = 0; $fn_i -lt 64 -and -not [string]::IsNullOrEmpty($fn_cur); $fn_i++) {
        Add-DiskUse $fn_Use $fn_cur $fn_kind $fn_OwnerId $fn_OwnerName
        $fn_kind = 'parent'
        $fn_info = Get-VhdInfo $fn_Use $fn_cur
        if ($null -eq $fn_info) { break }
        $fn_cur = [string]$fn_info.ParentPath
    }
}
function Add-DiskFolder($fn_Use, [string]$fn_Folder) {
    if ([string]::IsNullOrEmpty($fn_Folder) -or -not (Test-Path -LiteralPath $fn_Folder -PathType Container)) { return }
    $fn_files = @(Get-ChildItem -LiteralPath $fn_Folder -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -match '^\.(vhd|vhdx|avhd|avhdx)$' })
    foreach ($fn_f in $fn_files) {
        if ($fn_Use.Scanned -ge 2000) { $fn_Use.Truncated = $true; return }
        $fn_Use.Scanned++
        $fn_info = Get-VhdInfo $fn_Use $fn_f.FullName
        if ($null -ne $fn_info -and -not [string]::IsNullOrEmpty([string]$fn_info.ParentPath)) {
            Add-DiskChain $fn_Use ([string]$fn_info.ParentPath) 'child' '' $fn_f.FullName
        }
    }
}
function Get-DiskUse([string[]]$fn_Folders) {
    $fn_use = @{ Files = @{}; Vhd = @{}; Truncated = $false; Scanned = 0 }
    $fn_scan = @{}
    foreach ($fn_vm in @(Hyper-V\Get-VM)) {
        $fn_id = ConvertTo-GuidText $fn_vm.Id
        foreach ($fn_d in @($fn_vm.HardDrives)) { Add-DiskChain $fn_use ([string]$fn_d.Path) 'vm' $fn_id ([string]$fn_vm.Name) }
        foreach ($fn_d in @($fn_vm.DVDDrives)) { Add-DiskUse $fn_use ([string]$fn_d.Path) 'dvd' $fn_id ([string]$fn_vm.Name) }
        foreach ($fn_s in @(Hyper-V\Get-VMSnapshot -VM $fn_vm -ErrorAction SilentlyContinue)) {
            foreach ($fn_d in @($fn_s.HardDrives)) { Add-DiskChain $fn_use ([string]$fn_d.Path) 'checkpoint' $fn_id ([string]$fn_s.Name) }
            foreach ($fn_d in @($fn_s.DVDDrives)) { Add-DiskUse $fn_use ([string]$fn_d.Path) 'dvd' $fn_id ([string]$fn_s.Name) }
        }
        foreach ($fn_f in @([string]$fn_vm.Path, [string]$fn_vm.SnapshotFileLocation)) { if ($fn_f) { $fn_scan[$fn_f.ToLowerInvariant()] = $fn_f } }
    }
    $fn_h = Hyper-V\Get-VMHost
    foreach ($fn_f in @([string]$fn_h.VirtualHardDiskPath, [string]$fn_h.VirtualMachinePath)) { if ($fn_f) { $fn_scan[$fn_f.ToLowerInvariant()] = $fn_f } }
    foreach ($fn_f in @($fn_Folders)) { if ($fn_f) { $fn_scan[([string]$fn_f).ToLowerInvariant()] = [string]$fn_f } }
    foreach ($fn_f in $fn_scan.Values) { Add-DiskFolder $fn_use $fn_f }
    return $fn_use
}
# Who uses a file, as an array (empty when no VM, checkpoint or disk chain reaches it).
function Get-DiskUsers($fn_Use, [string]$fn_Path) {
    $fn_key = $fn_Path.ToLowerInvariant()
    if (-not $fn_Use.Files.ContainsKey($fn_key)) { return @() }
    return @($fn_Use.Files[$fn_key])
}

# A page of rows: sorted by name (ignoring case) and then ID, after the cursor "<id>|<name>" of the last row of the previous
# page, at most $fn_Size rows, and cut so that the JSON stays under $fn_MaxBytes. Returns {items, next, total}.
function Get-RowText($fn_Row, [string]$fn_Key) {
    if ($fn_Row -is [System.Collections.IDictionary]) {
        if ($fn_Row.Contains($fn_Key)) { return [string]$fn_Row[$fn_Key] }
        return ''
    }
    return Get-Text $fn_Row $fn_Key
}
function Get-RowKey([string]$fn_Name, [string]$fn_Id) { return ($fn_Name.ToLowerInvariant() + [string][char]1 + $fn_Id) }
function Get-SortedRows($fn_Rows) {
    $fn_rows = @($fn_Rows)
    if ($fn_rows.Count -lt 2) { return $fn_rows }
    $fn_keys = [string[]]@($fn_rows | ForEach-Object { Get-RowKey (Get-RowText $_ 'name') (Get-RowText $_ 'id') })
    $fn_items = [object[]]$fn_rows
    [Array]::Sort($fn_keys, $fn_items, [StringComparer]::Ordinal)
    return $fn_items
}
function Limit-Page($fn_Rows, [string]$fn_After, [int]$fn_Size, [int]$fn_MaxBytes) {
    $fn_rows = @(Get-SortedRows $fn_Rows)
    $fn_total = $fn_rows.Count
    $fn_start = 0
    if ($fn_After.Length -ge 37 -and $fn_After[36] -eq '|') {
        $fn_cursor = Get-RowKey $fn_After.Substring(37) $fn_After.Substring(0, 36).ToLowerInvariant()
        $fn_start = $fn_total
        for ($fn_i = 0; $fn_i -lt $fn_total; $fn_i++) {
            if ([string]::CompareOrdinal((Get-RowKey (Get-RowText $fn_rows[$fn_i] 'name') (Get-RowText $fn_rows[$fn_i] 'id')), $fn_cursor) -gt 0) { $fn_start = $fn_i; break }
        }
    }
    $fn_take = [math]::Min($fn_Size, $fn_total - $fn_start)
    if ($fn_take -lt 0) { $fn_take = 0 }
    $fn_page = @()
    if ($fn_take -gt 0) { $fn_page = @($fn_rows[$fn_start..($fn_start + $fn_take - 1)]) }
    while ($fn_page.Count -gt 1 -and (ConvertTo-Json -InputObject $fn_page -Compress -Depth 6).Length -gt $fn_MaxBytes) {
        $fn_page = @($fn_page[0..([int][math]::Floor($fn_page.Count * 3 / 4) - 1)])
    }
    $fn_next = $null
    if ($fn_start + $fn_page.Count -lt $fn_total) {
        $fn_last = $fn_page[$fn_page.Count - 1]
        $fn_next = ([string]$fn_last.id) + '|' + ([string]$fn_last.name)
    }
    return [ordered]@{ items = $fn_page; next = $fn_next; total = $fn_total }
}

# One read of the whole host for the lists: one Get-VM, one query for the BIOS serials of the realized settings and one
# Get-VMNetworkAdapter -All for the MACs. No per-VM call and no IP addresses (those are in vm_get).
function Get-VmIndex {
    $fn_vms = @(Hyper-V\Get-VM)
    $fn_ids = @{}
    foreach ($fn_s in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSettingData -Filter "VirtualSystemType='Microsoft:Hyper-V:System:Realized'")) {
        $fn_ids[(ConvertTo-GuidText $fn_s.VirtualSystemIdentifier)] = [pscustomobject]@{ serial = [string]$fn_s.BIOSSerialNumber; guid = ConvertTo-GuidText $fn_s.BIOSGUID }
    }
    $fn_macs = @{}
    foreach ($fn_a in @(Hyper-V\Get-VMNetworkAdapter -All)) {
        if ($fn_a.IsManagementOs -eq $true -or $null -eq $fn_a.VMId) { continue }
        $fn_k = ConvertTo-GuidText $fn_a.VMId
        $fn_m = ConvertTo-MacText $fn_a.MacAddress
        if ($fn_m -eq '') { continue }
        if (-not $fn_macs.ContainsKey($fn_k)) { $fn_macs[$fn_k] = @() }
        $fn_macs[$fn_k] += $fn_m
    }
    return @{ Vms = $fn_vms; Ids = $fn_ids; Macs = $fn_macs }
}
function ConvertTo-VmRow($fn_Vm, $fn_Index) {
    $fn_id = ConvertTo-GuidText $fn_Vm.Id
    $fn_serial = ''
    if ($fn_Index.Ids.ContainsKey($fn_id)) { $fn_serial = $fn_Index.Ids[$fn_id].serial }
    $fn_m = @()
    if ($fn_Index.Macs.ContainsKey($fn_id)) { $fn_m = @($fn_Index.Macs[$fn_id]) }
    return [ordered]@{
        id = $fn_id
        name = [string]$fn_Vm.Name
        state = ConvertTo-EnumText $fn_Vm.State
        generation = [int]$fn_Vm.Generation
        version = [string]$fn_Vm.Version
        cpuCount = [int]$fn_Vm.ProcessorCount
        cpuUsage = [int]$fn_Vm.CPUUsage
        memoryAssigned = [long]$fn_Vm.MemoryAssigned
        memoryDemand = [long]$fn_Vm.MemoryDemand
        memoryStartup = [long]$fn_Vm.MemoryStartup
        dynamicMemory = ($fn_Vm.DynamicMemoryEnabled -eq $true)
        uptimeSeconds = [long]([timespan]$fn_Vm.Uptime).TotalSeconds
        heartbeat = ConvertTo-EnumText $fn_Vm.Heartbeat
        replicationHealth = ConvertTo-EnumText $fn_Vm.ReplicationHealth
        clustered = ($fn_Vm.IsClustered -eq $true)
        incomplete = (Test-VmIncomplete $fn_Vm)
        busy = (Test-VmBusy $fn_Vm)
        biosSerial = $fn_serial
        macs = $fn_m
    }
}

# ======================================================================================================================
# Failure safety (ADR-0099 section 1b, docs/notes/hyperv-safety-contract.md): the journal, the host hold, the job readers,
# the files that must not be deleted, and the runner's files and task. The journal and the holds are in the registry under
# HKLM:\SOFTWARE\EasyRMM\HyperV, and every writer takes the machine-wide journal mutex. Call these functions with positional
# arguments only: gen.sh renames the variables of this file, parameter names included.
# ======================================================================================================================

function Get-NowText {
    return [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [System.Globalization.CultureInfo]::InvariantCulture)
}
# A time from the journal (text, or a date when PowerShell 7 already made one) as UTC, or $null for nothing.
function ConvertTo-UtcTime($fn_v) {
    if ($null -eq $fn_v -or [string]$fn_v -eq '') { return $null }
    if ($fn_v -is [datetime]) { return $fn_v.ToUniversalTime() }
    $fn_styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    return [datetime]::Parse([string]$fn_v, [System.Globalization.CultureInfo]::InvariantCulture, $fn_styles)
}
function ConvertTo-TimeText($fn_v) {
    $fn_t = ConvertTo-UtcTime $fn_v
    if ($null -eq $fn_t) { return $null }
    return $fn_t.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [System.Globalization.CultureInfo]::InvariantCulture)
}
function Get-HostBootTime {
    $fn_os = Get-CimInstance -ClassName Win32_OperatingSystem
    return ([datetime]$fn_os.LastBootUpTime).ToUniversalTime()
}
# Sets a property, adding it to an object read from JSON that does not have it yet (the schema only ever grows).
function Set-Prop($fn_o, [string]$fn_Name, $fn_Value) {
    if ($null -ne $fn_o.PSObject.Properties[$fn_Name]) { $fn_o.$fn_Name = $fn_Value } else { Add-Member -InputObject $fn_o -NotePropertyName $fn_Name -NotePropertyValue $fn_Value -Force }
}
# A field of an object or of a hashtable (Get-Prop reads an object's properties only).
function Get-Field($fn_o, [string]$fn_Name) {
    if ($fn_o -is [System.Collections.IDictionary]) {
        if ($fn_o.Contains($fn_Name)) { return $fn_o[$fn_Name] }
        return $null
    }
    return (Get-Prop $fn_o $fn_Name)
}
function ConvertTo-SecondsLimit($fn_v, [int]$fn_Default) {
    $fn_n = 0
    if ($null -ne $fn_v -and [int]::TryParse([string]$fn_v, [ref]$fn_n) -and $fn_n -gt 0) { return $fn_n }
    return $fn_Default
}

# ---- the registry: one key per operation, one JSON value in it (all or nothing) ----
function Get-OpRegistryBase {
    return [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
}
# The root key is made with an access list of SYSTEM and Administrators only, so a user cannot write a journal entry or a hold.
function Initialize-OpRegistry {
    $fn_base = Get-OpRegistryBase
    try {
        $fn_root = $fn_base.OpenSubKey('SOFTWARE\EasyRMM\HyperV', $true)
        if ($null -eq $fn_root) {
            try {
                $fn_rs = New-Object System.Security.AccessControl.RegistrySecurity
                $fn_rs.SetSecurityDescriptorSddlForm('D:PAI(A;CI;KA;;;SY)(A;CI;KA;;;BA)')
                $fn_root = $fn_base.CreateSubKey('SOFTWARE\EasyRMM\HyperV', [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $fn_rs)
            } catch {
                $fn_root = $fn_base.CreateSubKey('SOFTWARE\EasyRMM\HyperV')
            }
        }
        foreach ($fn_s in @('Ops', 'Tombstones', 'Hold')) { $fn_k = $fn_root.CreateSubKey($fn_s); $fn_k.Close() }
        $fn_root.Close()
    } finally { $fn_base.Close() }
}
function Open-OpKey([string]$fn_Sub, [bool]$fn_Write) {
    $fn_base = Get-OpRegistryBase
    try {
        $fn_path = 'SOFTWARE\EasyRMM\HyperV'
        if ($fn_Sub -ne '') { $fn_path = $fn_path + '\' + $fn_Sub }
        return $fn_base.OpenSubKey($fn_path, $fn_Write)
    } finally { $fn_base.Close() }
}
function Test-OpSubKey([string]$fn_Sub) {
    $fn_k = Open-OpKey $fn_Sub $false
    if ($null -eq $fn_k) { return $false }
    $fn_k.Close()
    return $true
}
function New-OpSubKey([string]$fn_Sub) {
    $fn_root = Open-OpKey '' $true
    if ($null -eq $fn_root) { Stop-With 'command_failed' 'The Hyper-V journal is not there.' }
    try { $fn_k = $fn_root.CreateSubKey($fn_Sub); $fn_k.Close() } finally { $fn_root.Close() }
}
function Remove-OpSubKey([string]$fn_Sub) {
    $fn_root = Open-OpKey '' $true
    if ($null -eq $fn_root) { return }
    try { $fn_root.DeleteSubKeyTree($fn_Sub, $false) } finally { $fn_root.Close() }
}
function Get-OpSubKeyNames([string]$fn_Sub) {
    $fn_k = Open-OpKey $fn_Sub $false
    if ($null -eq $fn_k) { return @() }
    try { return @($fn_k.GetSubKeyNames()) } finally { $fn_k.Close() }
}
function Get-OpValue([string]$fn_Sub, [string]$fn_Name) {
    $fn_k = Open-OpKey $fn_Sub $false
    if ($null -eq $fn_k) { return $null }
    try { return $fn_k.GetValue($fn_Name) } finally { $fn_k.Close() }
}
# A value is written and flushed to disk before anything else goes on.
function Set-OpValue([string]$fn_Sub, [string]$fn_Name, [string]$fn_Text) {
    $fn_k = Open-OpKey $fn_Sub $true
    if ($null -eq $fn_k) { Stop-With 'command_failed' 'The Hyper-V journal is not there.' }
    try {
        $fn_k.SetValue($fn_Name, $fn_Text, [Microsoft.Win32.RegistryValueKind]::String)
        $fn_k.Flush()
    } finally { $fn_k.Close() }
}
function Read-OpJson([string]$fn_Sub, [string]$fn_Name) {
    $fn_t = Get-OpValue $fn_Sub $fn_Name
    if ($null -eq $fn_t -or [string]$fn_t -eq '') { return $null }
    return (ConvertFrom-Json -InputObject ([string]$fn_t))
}

# ---- the mutexes ----
function New-NamedMutex([string]$fn_Name) {
    $fn_created = $false
    try {
        $fn_sec = New-Object System.Security.AccessControl.MutexSecurity
        foreach ($fn_sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $fn_who = New-Object System.Security.Principal.SecurityIdentifier $fn_sid
            $fn_rule = New-Object System.Security.AccessControl.MutexAccessRule ($fn_who, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)
            $fn_sec.AddAccessRule($fn_rule)
        }
        return (New-Object System.Threading.Mutex($false, $fn_Name, [ref]$fn_created, $fn_sec))
    } catch {
        return (New-Object System.Threading.Mutex($false, $fn_Name))
    }
}
# Every journal, tombstone and hold writer holds this mutex while it reads and writes. Returns the mutex; Unlock-OpJournal lets it go.
function Lock-OpJournal {
    $fn_mx = New-NamedMutex 'Global\EasyRMM-HyperV-Journal'
    $fn_got = $false
    try { $fn_got = $fn_mx.WaitOne(30000) } catch [System.Threading.AbandonedMutexException] { $fn_got = $true }
    if (-not $fn_got) {
        $fn_mx.Dispose()
        Stop-With 'command_failed' 'The Hyper-V journal on this computer is busy. Try again.'
    }
    return $fn_mx
}
function Unlock-OpJournal($fn_Mx) {
    try { $fn_Mx.ReleaseMutex() } catch { $null = $_ }
    $fn_Mx.Dispose()
}

# ---- the host hold (contract section 3): written before the journal entry, read by the host's own clock ----
function New-HostHoldObject([string]$fn_Kind, [string]$fn_Vm, $fn_Limits) {
    $fn_now = Get-NowText
    return [pscustomobject][ordered]@{
        startedAt = $fn_now
        lastProgressAt = $fn_now
        stalledLimitSeconds = (ConvertTo-SecondsLimit (Get-Field $fn_Limits 'stalledLimitSeconds') 28800)
        ceilingSeconds = (ConvertTo-SecondsLimit (Get-Field $fn_Limits 'ceilingSeconds') 604800)
        kind = $fn_Kind
        vm = $fn_Vm
    }
}
function Write-HostHold([string]$fn_OpId, $fn_Hold) {
    New-OpSubKey ('Hold\' + $fn_OpId)
    Set-OpValue ('Hold\' + $fn_OpId) 'hold' (ConvertTo-Json -InputObject $fn_Hold -Compress)
}
function Remove-HostHold([string]$fn_OpId) { Remove-OpSubKey ('Hold\' + $fn_OpId) }
# Live when both are true by the host's clock: under the ceiling since it started, and not stalled. A clock that went back is live.
# A value that cannot be read is live too: not holding is the one mistake that matters.
function Test-HoldLive($fn_Hold, [datetime]$fn_Now) {
    try {
        $fn_started = ConvertTo-UtcTime $fn_Hold.startedAt
        $fn_last = ConvertTo-UtcTime $fn_Hold.lastProgressAt
        if ($null -eq $fn_started -or $null -eq $fn_last) { return $true }
        $fn_age = ($fn_Now - $fn_started).TotalSeconds
        $fn_idle = ($fn_Now - $fn_last).TotalSeconds
        return ($fn_age -lt [double]$fn_Hold.ceilingSeconds -and $fn_idle -lt [double]$fn_Hold.stalledLimitSeconds)
    } catch { return $true }
}
# Every hold on this computer: {opId, hold, live, hasEntry}.
function Get-HostHolds {
    $fn_rows = @()
    $fn_now = [datetime]::UtcNow
    foreach ($fn_id in @(Get-OpSubKeyNames 'Hold')) {
        $fn_hold = $null
        $fn_live = $true
        try { $fn_hold = Read-OpJson ('Hold\' + $fn_id) 'hold' } catch { $fn_hold = $null }
        if ($null -ne $fn_hold) { $fn_live = Test-HoldLive $fn_hold $fn_now }
        $fn_rows += [pscustomobject][ordered]@{ opId = $fn_id; hold = $fn_hold; live = $fn_live; hasEntry = (Test-OpSubKey ('Ops\' + $fn_id)) }
    }
    return @($fn_rows)
}
function Test-HostHold {
    foreach ($fn_h in @(Get-HostHolds)) { if ($fn_h.live) { return $true } }
    return $false
}
# Changes fields of a hold. The caller holds the journal mutex.
function Set-HostHoldFields([string]$fn_OpId, $fn_Fields) {
    $fn_hold = Read-OpJson ('Hold\' + $fn_OpId) 'hold'
    if ($null -eq $fn_hold) { return }
    foreach ($fn_k in @($fn_Fields.Keys)) { Set-Prop $fn_hold ([string]$fn_k) $fn_Fields[$fn_k] }
    Write-HostHold $fn_OpId $fn_hold
}

# ---- the journal entry (contract section 1) ----
function Read-OpEntry([string]$fn_OpId) { return (Read-OpJson ('Ops\' + $fn_OpId) 'entry') }
# Writes the entry: revision plus one, the boot time and the time of the write, flushed. The caller holds the journal mutex.
function Write-OpEntry($fn_E) {
    Set-Prop $fn_E 'revision' ([int]$fn_E.revision + 1)
    Set-Prop $fn_E 'bootTime' (ConvertTo-TimeText (Get-HostBootTime))
    Set-Prop $fn_E 'updatedAt' (Get-NowText)
    $fn_text = ConvertTo-Json -InputObject $fn_E -Compress -Depth 12
    if ($fn_text.Length -gt 262144) { Stop-With 'command_failed' 'The record of this operation is too large.' }
    Set-OpValue ('Ops\' + [string]$fn_E.opId) 'entry' $fn_text
    return $fn_E
}
function New-OpStepObject([int]$fn_Index, $fn_Def) {
    $fn_onFail = 'interrupt'
    if ([string](Get-Field $fn_Def 'onFail') -eq 'end') { $fn_onFail = 'end' }
    $fn_rollback = $null
    if ([string](Get-Field $fn_Def 'rollback') -ne '') { $fn_rollback = [string](Get-Field $fn_Def 'rollback') }
    return [pscustomobject][ordered]@{
        index = $fn_Index
        name = [string](Get-Field $fn_Def 'name')
        title = [string](Get-Field $fn_Def 'title')
        state = 'pending'
        writing = ((Get-Field $fn_Def 'writing') -eq $true)
        atomic = ((Get-Field $fn_Def 'atomic') -eq $true)
        onFail = $fn_onFail
        rollback = $fn_rollback
        jobId = $null
        jobKind = $null
        startingAt = $null
        startedAt = $null
        endedAt = $null
        percent = 0
        progress = $null
        job = $null
        work = $null
        attempt = 1
        error = $null
        outputs = @()
    }
}
# Creates the hold and then the entry for one operation, under the journal mutex. {created, entry}: created is false when the
# operation ID is already there (an entry or a tombstone), and nothing is changed then. $fn_Steps is a list of
# {name, title, writing, atomic, onFail, rollback}; $fn_Limits is the server's _hold ({stalledLimitSeconds, ceilingSeconds}) or $null.
function New-OpJournal([string]$fn_OpId, [string]$fn_Kind, [string]$fn_Action, [string]$fn_VmId, [string]$fn_VmName, [string[]]$fn_Parts, $fn_Params, $fn_Steps, [string]$fn_StepsSha, [string]$fn_RunSha, $fn_Limits, [string]$fn_SafeText) {
    $fn_mx = Lock-OpJournal
    try {
        Initialize-OpRegistry
        if ((Test-OpSubKey ('Ops\' + $fn_OpId)) -or (Test-OpSubKey ('Tombstones\' + $fn_OpId))) {
            return [pscustomobject][ordered]@{ created = $false; entry = (Read-OpEntry $fn_OpId) }
        }
        $fn_hold = New-HostHoldObject $fn_Kind $fn_VmName $fn_Limits
        Write-HostHold $fn_OpId $fn_hold
        $fn_list = @()
        $fn_i = 0
        foreach ($fn_d in @($fn_Steps)) { $fn_list += (New-OpStepObject $fn_i $fn_d); $fn_i++ }
        $fn_now = Get-NowText
        $fn_e = [pscustomobject][ordered]@{
            journalVersion = 1
            runnerJournalVersion = 1
            opId = $fn_OpId
            kind = $fn_Kind
            action = $fn_Action
            vmId = $(if ($fn_VmId -eq '') { $null } else { $fn_VmId })
            vmName = $(if ($fn_VmName -eq '') { $null } else { $fn_VmName })
            hostName = [Environment]::MachineName
            parts = @($fn_Parts)
            params = $fn_Params
            state = 'starting'
            direction = 'forward'
            safeState = [pscustomobject][ordered]@{ code = ($fn_Kind + '.start'); text = $fn_SafeText }
            epoch = 1
            revision = 0
            bootTime = $null
            stepsSha = $fn_StepsSha
            hvrunSha = $fn_RunSha
            createdAt = $fn_now
            ackAt = $null
            startedAt = $null
            updatedAt = $fn_now
            lastProgressAt = $fn_hold.lastProgressAt
            endedAt = $null
            percent = 0
            steps = @($fn_list)
            outputs = @()
            closedBy = $null
            error = $null
            runner = $null
        }
        New-OpSubKey ('Ops\' + $fn_OpId)
        $null = Write-OpEntry $fn_e
        return [pscustomobject][ordered]@{ created = $true; entry = (Read-OpEntry $fn_OpId) }
    } finally { Unlock-OpJournal $fn_mx }
}
# Changes fields of one step (a hashtable of name and value). A change of percent, progress or state is progress: the entry's last
# progress time moves, and the caller then moves the hold's (Save-OpEntry does both).
function Set-OpStep($fn_E, [int]$fn_Index, $fn_Fields) {
    $fn_s = @($fn_E.steps)[$fn_Index]
    $fn_progress = $false
    foreach ($fn_k in @($fn_Fields.Keys)) {
        $fn_name = [string]$fn_k
        # A job's own percentage can fall between two reads (20, 76, 40 was seen on a save); a step's never does while it runs. A change
        # that also sets the step's state (a start, a restart of the step) may set any value.
        if ($fn_name -eq 'percent' -and @($fn_Fields.Keys) -notcontains 'state') {
            $fn_old = Get-Prop $fn_s 'percent'
            if ($null -ne $fn_old -and [int]$fn_Fields[$fn_k] -lt [int]$fn_old) { continue }
        }
        if ($fn_name -eq 'percent' -or $fn_name -eq 'progress' -or $fn_name -eq 'state') {
            if ((ConvertTo-Json -InputObject (Get-Prop $fn_s $fn_name) -Compress -Depth 4) -ne (ConvertTo-Json -InputObject $fn_Fields[$fn_k] -Compress -Depth 4)) { $fn_progress = $true }
        }
        Set-Prop $fn_s $fn_name $fn_Fields[$fn_k]
    }
    if ($fn_progress) { Set-Prop $fn_E 'lastProgressAt' (Get-NowText) }
    return $fn_progress
}
# An output is written before the step that makes it runs (state planned) and set to exists once the effect is seen.
function Add-OpOutput($fn_E, [string]$fn_Kind, [string]$fn_Value, [int]$fn_Step, [bool]$fn_Candidate, $fn_Size) {
    $fn_index = @($fn_E.outputs).Count
    $fn_o = [pscustomobject][ordered]@{ index = $fn_index; kind = $fn_Kind; value = $fn_Value; step = $fn_Step; state = 'planned'; leftoverCandidate = $fn_Candidate; size = $fn_Size }
    Set-Prop $fn_E 'outputs' @(@($fn_E.outputs) + $fn_o)
    $fn_s = @($fn_E.steps)[$fn_Step]
    Set-Prop $fn_s 'outputs' @(@($fn_s.outputs) + $fn_index)
    return $fn_index
}
# Writes the entry under the mutex and, when progress was made, moves the hold's progress time to the entry's. Returns the entry.
function Save-OpEntry($fn_E, [bool]$fn_Progress) {
    $fn_mx = Lock-OpJournal
    try {
        $null = Write-OpEntry $fn_E
        if ($fn_Progress -and (Test-OpSubKey ('Hold\' + [string]$fn_E.opId))) { Set-HostHoldFields ([string]$fn_E.opId) @{ lastProgressAt = [string]$fn_E.lastProgressAt } }
    } finally { Unlock-OpJournal $fn_mx }
    return $fn_E
}
function New-OpTombstone($fn_E) {
    return [pscustomobject][ordered]@{
        journalVersion = 1
        opId = [string]$fn_E.opId
        kind = [string]$fn_E.kind
        action = [string]$fn_E.action
        vmId = $fn_E.vmId
        state = [string]$fn_E.state
        endedAt = $fn_E.endedAt
        epoch = [int]$fn_E.epoch
        tombstonedAt = (Get-NowText)
    }
}

# ---- is a restart or shutdown counting down on this computer (event 1074 since the last boot) ----
function Test-RestartPending {
    try {
        $fn_boot = Get-HostBootTime
        $fn_ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1074; StartTime = $fn_boot } -MaxEvents 1 -ErrorAction SilentlyContinue)
        if ($fn_ev.Count -eq 0) { return $false }
        # Windows keeps no abort event that is known by number here, so a request of the last 10 minutes counts as counting down.
        return (([datetime]::UtcNow - $fn_ev[0].TimeCreated.ToUniversalTime()).TotalMinutes -lt 10)
    } catch { return $false }
}

# ---- jobs: every VMMS job class is read through CIM_ConcreteJob (Msvm_ConcreteJob, Msvm_StorageJob, Msvm_MigrationJob and the rest) ----
function ConvertTo-JobState([int]$fn_Code) {
    switch ($fn_Code) {
        2 { return 'new' }
        3 { return 'starting' }
        4 { return 'running' }
        5 { return 'suspended' }
        6 { return 'shutting_down' }
        7 { return 'completed' }
        8 { return 'terminated' }
        9 { return 'killed' }
        10 { return 'exception' }
        11 { return 'service' }
    }
    return 'unknown'
}
# Windows removes a finished job about five minutes after it ends (TimeBeforeRemoval is 00:05:00 on every job seen), so the hour
# kept here is only a ceiling: nothing older than that is ever there. A finished operation's jobs are in its journal record.
function Get-JobRows {
    $fn_cutoff = (Get-Date).AddHours(-1)
    $fn_rows = @()
    foreach ($fn_j in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName CIM_ConcreteJob -ErrorAction SilentlyContinue)) {
        $fn_state = ConvertTo-JobState ([int]$fn_j.JobState)
        $fn_changed = $fn_j.TimeOfLastStateChange
        if ($null -eq $fn_changed) { $fn_changed = $fn_j.StartTime }
        $fn_ended = ($fn_state -ne 'new' -and $fn_state -ne 'starting' -and $fn_state -ne 'running' -and $fn_state -ne 'suspended' -and $fn_state -ne 'shutting_down')
        if ($fn_ended -and ($null -eq $fn_changed -or ([datetime]$fn_changed) -lt $fn_cutoff)) { continue }
        $fn_vmId = ''
        $fn_vmName = ''
        foreach ($fn_a in @(Get-CimAssociatedInstance -InputObject $fn_j -Association Msvm_AffectedJobElement -ErrorAction SilentlyContinue)) {
            $fn_g = [guid]::Empty
            if ([string]$fn_a.CimClass.CimClassName -eq 'Msvm_ComputerSystem' -and [guid]::TryParse([string]$fn_a.Name, [ref]$fn_g)) {
                $fn_vmId = $fn_g.ToString()
                $fn_vmName = [string]$fn_a.ElementName
                break
            }
        }
        $fn_started = $fn_j.StartTime
        if ($null -eq $fn_started) { $fn_started = $fn_j.TimeSubmitted }
        $fn_rows += [ordered]@{
            id = ConvertTo-GuidText $fn_j.InstanceID
            instanceId = [string]$fn_j.InstanceID
            type = [string]$fn_j.ElementName
            typeCode = [int]$fn_j.JobType
            vmId = $fn_vmId
            vmName = $fn_vmName
            percent = [int]$fn_j.PercentComplete
            state = $fn_state
            started = Get-UtcText $fn_started
            errorCode = [int]$fn_j.ErrorCode
            message = [string]$fn_j.ErrorDescription
        }
    }
    return @($fn_rows)
}
# One job by its InstanceID (any case), through the base class; $null when there is none.
function Get-JobById([string]$fn_JobId) {
    if ($fn_JobId -eq '') { return $null }
    foreach ($fn_j in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName CIM_ConcreteJob -ErrorAction SilentlyContinue)) {
        if (([string]$fn_j.InstanceID).Equals($fn_JobId, [StringComparison]::OrdinalIgnoreCase)) { return $fn_j }
    }
    return $null
}
# What the journal keeps of a job read by ID: {found, jobState, percent, errorCode, errorDescription, readAt}.
function Read-JobInfo([string]$fn_JobId) {
    $fn_j = Get-JobById $fn_JobId
    if ($null -eq $fn_j) { return [pscustomobject][ordered]@{ found = $false; jobState = 0; percent = 0; errorCode = 0; errorDescription = ''; readAt = (Get-NowText) } }
    return [pscustomobject][ordered]@{
        found = $true
        jobState = [int]$fn_j.JobState
        percent = [int]$fn_j.PercentComplete
        errorCode = [int]$fn_j.ErrorCode
        errorDescription = [string]$fn_j.ErrorDescription
        readAt = (Get-NowText)
    }
}
# A job that is still going: new, starting, running, suspended or shutting down.
function Test-JobActive([int]$fn_State) { return ($fn_State -ge 2 -and $fn_State -le 6) }

# ---- who uses which file, and the only functions that delete one (ADR-0099 section 1b.7) ----
# True when the path, or any folder above it that exists, is a link: a mount point, a junction, a symbolic link. Every cluster shared
# volume is one (C:\ClusterStorage\VolumeN), so nothing is deleted there.
function Test-ReparseUnder([string]$fn_Path) {
    $fn_full = [System.IO.Path]::GetFullPath($fn_Path).TrimEnd('\')
    $fn_walk = $fn_full.Substring(0, 2) + '\'
    $fn_parts = @()
    if ($fn_full.Length -gt 3) { $fn_parts = $fn_full.Substring(3).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries) }
    foreach ($fn_seg in $fn_parts) {
        $fn_walk = Join-Path $fn_walk $fn_seg
        $fn_item = Get-Item -LiteralPath $fn_walk -Force -ErrorAction SilentlyContinue
        if ($null -eq $fn_item) { break }
        if (([int]$fn_item.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
    }
    return $false
}
function Add-UsedPath($fn_Fu, [string]$fn_Path, [string]$fn_Kind, [string]$fn_Owner) {
    if ([string]::IsNullOrEmpty($fn_Path)) { return }
    $fn_key = $fn_Path.TrimEnd('\').ToLowerInvariant()
    if (-not $fn_Fu.Roots.ContainsKey($fn_key)) { $fn_Fu.Roots[$fn_key] = [pscustomobject]@{ path = $fn_Path; kind = $fn_Kind; owner = $fn_Owner } }
}
# Every folder and file that a registered or planned VM, or one of its checkpoints, uses, and the IDs of those VMs and
# checkpoints: {Roots, Ids, Disk}. Disk is Get-DiskUse (every chain, DVD and the parents unattached disks name).
function Get-VmFileUse([string[]]$fn_Folders) {
    $fn_fu = @{ Roots = @{}; Ids = @{}; Disk = $null }
    foreach ($fn_vm in @(Hyper-V\Get-VM)) {
        $fn_id = ConvertTo-GuidText $fn_vm.Id
        $fn_fu.Ids[$fn_id] = $true
        foreach ($fn_n in @('Path', 'ConfigurationLocation', 'SnapshotFileLocation', 'SmartPagingFilePath')) { Add-UsedPath $fn_fu (Get-Text $fn_vm $fn_n) 'vm' $fn_id }
        foreach ($fn_s in @(Hyper-V\Get-VMSnapshot -VM $fn_vm -ErrorAction SilentlyContinue)) {
            $fn_fu.Ids[(ConvertTo-GuidText $fn_s.Id)] = $true
            foreach ($fn_n in @('Path', 'ConfigurationLocation', 'SnapshotFileLocation', 'SmartPagingFilePath')) { Add-UsedPath $fn_fu (Get-Text $fn_s $fn_n) 'checkpoint' $fn_id }
        }
    }
    foreach ($fn_pcs in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) {
        $fn_planId = ConvertTo-GuidText $fn_pcs.Name
        $fn_fu.Ids[$fn_planId] = $true
        foreach ($fn_set in @(Get-CimAssociatedInstance -InputObject $fn_pcs -Association Msvm_SettingsDefineState -ErrorAction SilentlyContinue)) {
            foreach ($fn_n in @('ConfigurationDataRoot', 'SnapshotDataRoot', 'SwapFileDataRoot', 'LogDataRoot', 'ConfigurationFile', 'RecoveryFile')) { Add-UsedPath $fn_fu (Get-Text $fn_set $fn_n) 'planned' $fn_planId }
            foreach ($fn_d in @(Get-CimAssociatedInstance -InputObject $fn_set -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData -ErrorAction SilentlyContinue)) {
                foreach ($fn_hr in @($fn_d.HostResource)) { Add-UsedPath $fn_fu ([string]$fn_hr) 'planned' $fn_planId }
            }
        }
    }
    $fn_fu.Disk = Get-DiskUse $fn_Folders
    return $fn_fu
}
# 'in_use' or 'vhd_is_parent' when a VM, checkpoint or disk chain uses the path or anything under it; '' when none does.
function Get-UseReason($fn_Fu, [string]$fn_Path) {
    $fn_c = $fn_Path.TrimEnd('\').ToLowerInvariant()
    foreach ($fn_key in @($fn_Fu.Roots.Keys)) {
        if ($fn_key -eq $fn_c -or $fn_key.StartsWith($fn_c + '\')) { return 'in_use' }
    }
    foreach ($fn_key in @($fn_Fu.Disk.Files.Keys)) {
        if ($fn_key -eq $fn_c -or $fn_key.StartsWith($fn_c + '\')) {
            foreach ($fn_u in @($fn_Fu.Disk.Files[$fn_key])) {
                if ([string]$fn_u.kind -eq 'parent' -or [string]$fn_u.kind -eq 'child') { return 'vhd_is_parent' }
            }
            return 'in_use'
        }
    }
    return ''
}
# Another host's VM could use a folder over SMB, or have one of its files open: a non-special share over or under the path, or an
# open file under it, refuses. A server that cannot be asked while it runs refuses as well.
function Get-SmbBlock([string]$fn_Path) {
    $fn_c = $fn_Path.TrimEnd('\').ToLowerInvariant()
    $fn_svc = Get-Service -Name LanmanServer -ErrorAction SilentlyContinue
    if ($null -eq $fn_svc -or [int]$fn_svc.Status -ne 4) { return '' }
    try {
        foreach ($fn_s in @(Get-SmbShare -ErrorAction Stop)) {
            if ($fn_s.Special -eq $true) { continue }
            $fn_sp = ([string]$fn_s.Path).TrimEnd('\').ToLowerInvariant()
            if ($fn_sp -eq '') { continue }
            if ($fn_c -eq $fn_sp -or $fn_c.StartsWith($fn_sp + '\') -or $fn_sp.StartsWith($fn_c + '\')) { return 'in_shared_folder' }
        }
        foreach ($fn_f in @(Get-SmbOpenFile -ErrorAction Stop)) {
            $fn_fp = ([string]$fn_f.Path).TrimEnd('\').ToLowerInvariant()
            if ($fn_fp -eq $fn_c -or $fn_fp.StartsWith($fn_c + '\')) { return 'in_use_remote' }
        }
    } catch { return 'in_use_remote' }
    return ''
}
# The server's _registeredVmIds as a set of 8-character lower-case hex prefixes of VM IDs. The server sends one text of prefixes with no
# separator (the bound on a job's parameters holds about 1,600 of them, not 400 full IDs); an array of prefixes or of full IDs is read
# the same way. A file whose name starts with a listed prefix is kept, so a collision only keeps a file that could have been deleted.
# $null stays $null (the server sent none); anything that is not hex is refused, never read as an empty list.
function ConvertTo-RegisteredSet($fn_Ids) {
    if ($null -eq $fn_Ids) { return $null }
    $fn_set = New-Object System.Collections.Generic.List[string]
    foreach ($fn_e in @($fn_Ids)) {
        $fn_t = ([string]$fn_e).Trim().ToLowerInvariant()
        if ($fn_t -eq '') { continue }
        if ($fn_t -match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { $fn_set.Add($fn_t.Substring(0, 8)); continue }
        if ($fn_t -notmatch '^[0-9a-f]+$' -or ($fn_t.Length % 8) -ne 0) { Stop-With 'invalid_params' 'The list of virtual machines the server sent is not valid, so nothing was deleted.' }
        for ($fn_i = 0; $fn_i -lt $fn_t.Length; $fn_i += 8) { $fn_set.Add($fn_t.Substring($fn_i, 8)) }
    }
    return ,($fn_set.ToArray())
}
function New-FileVerdict([bool]$fn_Ok, [string]$fn_Reason) { return [pscustomobject][ordered]@{ ok = $fn_Ok; reason = $fn_Reason } }
# Whether one file may be deleted, and why not. $fn_RegisteredIds is the server's _registeredVmIds ($null when it did not send one:
# the files named by a GUID are then refused). The use is read again here, at the moment of asking.
function Get-FileVerdict([string]$fn_Path, $fn_RegisteredIds) {
    if (Test-ReparseUnder $fn_Path) { return (New-FileVerdict $false 'csv_delete_refused') }
    if ((Get-PathReason $fn_Path $true) -ne '') { return (New-FileVerdict $false 'path_refused') }
    $fn_ext = [System.IO.Path]::GetExtension($fn_Path).ToLowerInvariant()
    $fn_byGuid = @('.vmcx', '.vmrs', '.vmgs', '.vsv', '.bin') -contains $fn_ext
    if (-not $fn_byGuid -and @('.vhd', '.vhdx', '.avhd', '.avhdx', '.iso') -notcontains $fn_ext) { return (New-FileVerdict $false 'unknown_files') }
    # the file's own folder is read too: a child disk next to its parent is the usual case, and it may be attached nowhere
    $fn_fu = Get-VmFileUse @([System.IO.Path]::GetDirectoryName($fn_Path))
    $fn_use = Get-UseReason $fn_fu $fn_Path
    if ($fn_use -ne '') { return (New-FileVerdict $false $fn_use) }
    if ($fn_byGuid) {
        $fn_g = [guid]::Empty
        if ($null -eq $fn_RegisteredIds -or -not [guid]::TryParse([System.IO.Path]::GetFileNameWithoutExtension($fn_Path), [ref]$fn_g)) { return (New-FileVerdict $false 'unknown_files') }
        $fn_id = $fn_g.ToString()
        $fn_set = ConvertTo-RegisteredSet $fn_RegisteredIds
        if ($fn_fu.Ids.ContainsKey($fn_id) -or @($fn_set) -contains $fn_id.Substring(0, 8)) { return (New-FileVerdict $false 'in_use') }
    }
    $fn_smb = Get-SmbBlock $fn_Path
    if ($fn_smb -ne '') { return (New-FileVerdict $false $fn_smb) }
    return (New-FileVerdict $true '')
}
# The one function that deletes a file of a VM, a disk or a leftover: the checks above, then the delete. {ok, reason}; a file that
# is not there is {false, missing}.
function Remove-FileSafely([string]$fn_Path, $fn_RegisteredIds) {
    $fn_v = Get-FileVerdict $fn_Path $fn_RegisteredIds
    if (-not $fn_v.ok) { return $fn_v }
    if (-not (Test-Path -LiteralPath $fn_Path -PathType Leaf)) { return (New-FileVerdict $false 'missing') }
    try { [System.IO.File]::Delete($fn_Path) } catch { return (New-FileVerdict $false 'failed') }
    return (New-FileVerdict $true '')
}
# An empty folder goes, and nothing else: not a drive root, not through a link, not one the path rules refuse.
function Remove-FolderIfEmpty([string]$fn_Folder) {
    if ([string]::IsNullOrEmpty($fn_Folder) -or $fn_Folder.TrimEnd('\').Length -le 2) { return $false }
    if ((Test-ReparseUnder $fn_Folder) -or (Get-PathReason $fn_Folder $true) -ne '') { return $false }
    if (-not (Test-Path -LiteralPath $fn_Folder -PathType Container)) { return $false }
    if (@(Get-ChildItem -LiteralPath $fn_Folder -Force -ErrorAction SilentlyContinue).Count -gt 0) { return $false }
    try { [System.IO.Directory]::Delete($fn_Folder, $false) } catch { return $false }
    return $true
}

# The other function that deletes a file: EasyRMM's own files under %ProgramFiles%\EasyRMM\HyperV and nothing else (the runner's
# files, and the folder itself once it is empty, and %ProgramFiles%\EasyRMM when that is then empty). It never follows a link.
function Remove-OwnFile([string]$fn_Path) {
    $fn_dir = (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\HyperV').TrimEnd('\')
    $fn_full = ''
    try { $fn_full = [System.IO.Path]::GetFullPath($fn_Path).TrimEnd('\') } catch { return $false }
    $fn_item = Get-Item -LiteralPath $fn_full -Force -ErrorAction SilentlyContinue
    if ($null -eq $fn_item -or ([int]$fn_item.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
    try {
        if ($fn_full.Equals($fn_dir, [StringComparison]::OrdinalIgnoreCase)) {
            if (@(Get-ChildItem -LiteralPath $fn_full -Force -ErrorAction SilentlyContinue).Count -gt 0) { return $false }
            [System.IO.Directory]::Delete($fn_full, $false)
            # the folder above it, made for the runner, goes too when nothing else (the agent's files) is in it
            $fn_up = Split-Path -Parent $fn_full
            try { if (@(Get-ChildItem -LiteralPath $fn_up -Force -ErrorAction SilentlyContinue).Count -eq 0) { [System.IO.Directory]::Delete($fn_up, $false) } } catch { $null = $_ }
            return $true
        }
        if (-not $fn_full.StartsWith($fn_dir + '\', [StringComparison]::OrdinalIgnoreCase) -or $fn_item.PSIsContainer) { return $false }
        [System.IO.File]::Delete($fn_full)
    } catch { return $false }
    return $true
}
# The whole journal key, when nothing is left to keep (the uninstall rule): never while any entry is open.
function Remove-OpRegistry {
    $fn_base = Get-OpRegistryBase
    try { $fn_base.DeleteSubKeyTree('SOFTWARE\EasyRMM\HyperV', $false) } finally { $fn_base.Close() }
}

# ---- the runner's folder, files and task (ADR-0099 section 1b.5) ----
function Get-Sha256Text([string]$fn_Text) {
    $fn_sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($fn_sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($fn_Text))).Replace('-', '').ToLowerInvariant()) } finally { $fn_sha.Dispose() }
}
function Get-RunnerFolder { return (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\HyperV') }
function Get-RunnerAclText { return 'D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)' }
function Get-RunnerTaskName { return 'EasyRMM Hyper-V runner' }
# 'ok', 'missing', or 'acl' (an owner other than SYSTEM or Administrators, or any other access list: never repaired by itself).
function Get-RunnerFolderState {
    $fn_f = Get-RunnerFolder
    if (-not (Test-Path -LiteralPath $fn_f -PathType Container)) { return 'missing' }
    $fn_acl = Get-Acl -LiteralPath $fn_f
    $fn_owner = $fn_acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($fn_owner -ne 'S-1-5-18' -and $fn_owner -ne 'S-1-5-32-544') { return 'acl' }
    # Windows adds the auto-inherited flag (AI) whenever an administrator edits a protected list; who has access does not change
    if (($fn_acl.GetSecurityDescriptorSddlForm('Access') -replace '^D:PAI', 'D:P') -ne (Get-RunnerAclText)) { return 'acl' }
    return 'ok'
}
function New-RunnerFolder {
    $fn_f = Get-RunnerFolder
    $fn_parent = Split-Path -Parent $fn_f
    if (-not (Test-Path -LiteralPath $fn_parent -PathType Container)) { $null = New-Item -ItemType Directory -Path $fn_parent }
    $fn_sec = New-Object System.Security.AccessControl.DirectorySecurity
    $fn_sec.SetSecurityDescriptorSddlForm((Get-RunnerAclText))
    $null = [System.IO.Directory]::CreateDirectory($fn_f, $fn_sec)
}
function Write-RunnerFile([string]$fn_Name, [string]$fn_Text, [string]$fn_Sha) {
    $fn_path = Join-Path (Get-RunnerFolder) $fn_Name
    if (Test-Path -LiteralPath $fn_path -PathType Leaf) {
        $fn_now = Get-Sha256Text ([System.IO.File]::ReadAllText($fn_path, (New-Object System.Text.UTF8Encoding($false))))
        if ($fn_now -eq $fn_Sha) { return }
    }
    [System.IO.File]::WriteAllText($fn_path, $fn_Text, (New-Object System.Text.UTF8Encoding($false)))
}
# The task's whole action: a fixed text, written here and nowhere else. Before it runs the file it checks the folder's owner and
# access list and the file's SHA-256, reading the bytes once and running those bytes; it ends with exit code 9 on any difference.
# Prefix is PowerShell text that sets variables for the runner first (a work task names its operation and step).
function Get-RunnerCommand([string]$fn_Folder, [string]$fn_Sha, [string]$fn_Prefix) {
    $fn_file = Join-Path $fn_Folder ('hvrun-' + $fn_Sha.Substring(0, 8) + '.ps1')
    # Written with ~ for the dollar sign: gen.sh renames every dollar-name of this file, strings included.
    $fn_t = '{PREFIX}~HvRunSha=''{SHA}'';~f=''{FILE}'';~a=Get-Acl -LiteralPath (Split-Path -LiteralPath ~f);'
    $fn_t += '~o=~a.GetOwner([Security.Principal.SecurityIdentifier]).Value;if(~o -ne ''S-1-5-18'' -and ~o -ne ''S-1-5-32-544''){exit 9};'
    $fn_t += 'if((~a.GetSecurityDescriptorSddlForm(''Access'') -replace ''^D:PAI'',''D:P'') -ne ''{ACL}''){exit 9};'
    $fn_t += '~b=[IO.File]::ReadAllBytes(~f);~h=[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash(~b)).Replace(''-'','''').ToLower();'
    $fn_t += 'if(~h -ne ''{SHA}''){exit 9};. ([scriptblock]::Create([Text.Encoding]::UTF8.GetString(~b)))'
    return $fn_t.Replace('{PREFIX}', $fn_Prefix).Replace('{SHA}', $fn_Sha).Replace('{FILE}', $fn_file).Replace('{ACL}', (Get-RunnerAclText)).Replace('~', [string][char]36)
}
function Get-TaskArguments([string]$fn_Command) {
    return ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + $fn_Command + '"')
}
function Get-OpTask([string]$fn_Name) { return (Get-ScheduledTask -TaskName $fn_Name -ErrorAction SilentlyContinue) }
# Registers the task (SYSTEM, highest rights, no time limit, one instance at a time) unless it already runs exactly this command.
function Register-OpTask([string]$fn_Name, [string]$fn_Command, [bool]$fn_AtStartup) {
    $fn_taskArgs = Get-TaskArguments $fn_Command
    $fn_task = Get-OpTask $fn_Name
    if ($null -ne $fn_task -and $fn_task.Settings.Enabled -eq $true -and @($fn_task.Actions).Count -eq 1 -and [string]$fn_task.Actions[0].Arguments -ceq $fn_taskArgs) { return }
    $fn_exe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $fn_action = New-ScheduledTaskAction -Execute $fn_exe -Argument $fn_taskArgs
    $fn_principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $fn_settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    if ($fn_AtStartup) {
        $fn_trigger = New-ScheduledTaskTrigger -AtStartup
        $null = Register-ScheduledTask -TaskName $fn_Name -Action $fn_action -Principal $fn_principal -Settings $fn_settings -Trigger $fn_trigger -Force
    } else {
        $null = Register-ScheduledTask -TaskName $fn_Name -Action $fn_action -Principal $fn_principal -Settings $fn_settings -Force
    }
}
# True when a process holds the runner's mutex: the mutex is asked for, and taken only if nobody has it.
function Test-OpRunnerRunning {
    $fn_mx = New-NamedMutex 'Global\EasyRMM-HyperV-Runner'
    $fn_got = $false
    try { $fn_got = $fn_mx.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $fn_got = $true }
    if ($fn_got) { try { $fn_mx.ReleaseMutex() } catch { $null = $_ } }
    $fn_mx.Dispose()
    return (-not $fn_got)
}
# Makes the runner ready: the folder, the pinned runner file and the steps file, and the task. Returns '' when it is, else the
# reason the runner cannot be used: all_signed, folder_acl, files_changed or not_armed. It never starts the runner.
function Install-OpRunner([string]$fn_RunText, [string]$fn_RunSha, [string]$fn_StepsPrefix, [string]$fn_StepsText, [string]$fn_StepsSha) {
    $fn_policy = ''
    try { $fn_policy = (Get-ExecutionPolicy -Scope MachinePolicy).ToString() } catch { $fn_policy = '' }
    if ($fn_policy -eq 'AllSigned') { return 'all_signed' }
    if ((Get-Sha256Text $fn_RunText) -ne $fn_RunSha -or ($fn_StepsText -ne '' -and (Get-Sha256Text $fn_StepsText) -ne $fn_StepsSha)) { return 'files_changed' }
    try {
        $fn_state = Get-RunnerFolderState
        if ($fn_state -eq 'missing') { New-RunnerFolder; $fn_state = Get-RunnerFolderState }
        if ($fn_state -ne 'ok') { return 'folder_acl' }
        Write-RunnerFile ('hvrun-' + $fn_RunSha.Substring(0, 8) + '.ps1') $fn_RunText $fn_RunSha
        if ($fn_StepsText -ne '') { Write-RunnerFile ($fn_StepsPrefix + '-steps-' + $fn_StepsSha.Substring(0, 8) + '.psm1') $fn_StepsText $fn_StepsSha }
        Register-OpTask (Get-RunnerTaskName) (Get-RunnerCommand (Get-RunnerFolder) $fn_RunSha '') $true
    } catch { return 'not_armed' }
    return ''
}
# Runs the runner task now. The runner exits at once when another process holds its mutex.
function Start-OpRunner {
    try { Start-ScheduledTask -TaskName (Get-RunnerTaskName) -ErrorAction Stop } catch { return $false }
    return $true
}
# Waits up to $fn_Seconds for the runner to acknowledge an entry (it sets ackAt); true when it did. A runner that is finishing as the entry
# is made does not see it, so while none runs the task is started again.
function Wait-OpAck([string]$fn_OpId, [int]$fn_Seconds) {
    $fn_until = [datetime]::UtcNow.AddSeconds($fn_Seconds)
    $fn_next = [datetime]::UtcNow.AddSeconds(2)
    while ($true) {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -ne $fn_e -and $null -ne $fn_e.ackAt) { return $true }
        if ([datetime]::UtcNow -ge $fn_until) { return $false }
        if ([datetime]::UtcNow -ge $fn_next) {
            if (-not (Test-OpRunnerRunning)) { $null = Start-OpRunner }
            $fn_next = [datetime]::UtcNow.AddSeconds(2)
        }
        Start-Sleep -Milliseconds 250
    }
}
# The start handshake after the journal entry exists (contract 6.4): arm the runner, start it, wait 15 seconds for its
# acknowledgement. When it never comes and the runner is not running, the script removes its own never-acknowledged entry and hold
# and says so. Returns '' when the operation is started, else the reason (nothing was started).
function Start-OpWithRunner([string]$fn_OpId, [string]$fn_RunText, [string]$fn_RunSha, [string]$fn_StepsPrefix, [string]$fn_StepsText, [string]$fn_StepsSha) {
    $fn_why = Install-OpRunner $fn_RunText $fn_RunSha $fn_StepsPrefix $fn_StepsText $fn_StepsSha
    if ($fn_why -eq '') {
        if (-not (Start-OpRunner)) { $fn_why = 'not_armed' } elseif (Wait-OpAck $fn_OpId 15) { return '' } else { $fn_why = 'no_ack' }
    }
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -ne $fn_e -and $null -ne $fn_e.ackAt) { return '' }
        if (Test-OpRunnerRunning) { return '' }
        Remove-OpSubKey ('Ops\' + $fn_OpId)
        Remove-HostHold $fn_OpId
    } finally { Unlock-OpJournal $fn_mx }
    return $fn_why
}
# What the runner looks like now, for op_status and runner_repair: {armed, folderOk, taskPresent, taskEnabled, filesOk, running, pid,
# hvrunSha, journalVersion, reason}. $fn_Open is whether an entry is waiting for the runner.
function Get-OpRunnerState([bool]$fn_Open) {
    $fn_folder = Get-RunnerFolderState
    $fn_task = Get-OpTask (Get-RunnerTaskName)
    $fn_present = ($null -ne $fn_task)
    $fn_enabled = ($fn_present -and $fn_task.Settings.Enabled -eq $true)
    $fn_sha = $null
    $fn_filesOk = $false
    if ($fn_present -and @($fn_task.Actions).Count -eq 1) {
        $fn_m = [regex]::Match([string]$fn_task.Actions[0].Arguments, "HvRunSha='([0-9a-f]{64})'")
        if ($fn_m.Success) {
            $fn_sha = $fn_m.Groups[1].Value
            $fn_file = Join-Path (Get-RunnerFolder) ('hvrun-' + $fn_sha.Substring(0, 8) + '.ps1')
            if (Test-Path -LiteralPath $fn_file -PathType Leaf) {
                $fn_filesOk = ((Get-Sha256Text ([System.IO.File]::ReadAllText($fn_file, (New-Object System.Text.UTF8Encoding($false))))) -eq $fn_sha)
            }
        }
    }
    $fn_running = Test-OpRunnerRunning
    $fn_info = $null
    try { $fn_info = Read-OpJson '' 'Runner' } catch { $fn_info = $null }
    $fn_procId = $null
    if ($fn_running -and $null -ne $fn_info) { $fn_procId = Get-Prop $fn_info 'pid' }
    $fn_reason = $null
    if ($fn_folder -eq 'acl') { $fn_reason = 'folder_acl' }
    elseif ($fn_folder -eq 'missing' -or -not $fn_present) { $fn_reason = 'not_armed' }
    elseif (-not $fn_enabled) { $fn_reason = 'task_disabled' }
    elseif (-not $fn_filesOk) { $fn_reason = 'files_changed' }
    elseif ($fn_Open -and -not $fn_running) { $fn_reason = 'runner_dead' }
    $fn_policy = ''
    try { $fn_policy = (Get-ExecutionPolicy -Scope MachinePolicy).ToString() } catch { $fn_policy = '' }
    if ($fn_policy -eq 'AllSigned') { $fn_reason = 'all_signed' }
    return [ordered]@{
        armed = ($fn_folder -ne 'missing' -and $fn_present)
        folderOk = ($fn_folder -eq 'ok')
        taskPresent = $fn_present
        taskEnabled = $fn_enabled
        filesOk = $fn_filesOk
        running = $fn_running
        pid = $fn_procId
        hvrunSha = $fn_sha
        journalVersion = 1
        reason = $fn_reason
    }
}

# The operations actions (ADR-0099 section 1b; docs/notes/hyperv-safety-contract.md section 7). They read and change the journal and the
# holds under the journal mutex, and the runner does the rest. Nothing here cancels a job unless a person asked for that job.

function Test-OpenEntries {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -ne $fn_e -and ([string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running')) { return $true }
    }
    return $false
}
function Get-RunnerReasonText([string]$fn_Reason) {
    switch ($fn_Reason) {
        'all_signed' { return 'Machine policy requires every script to be signed (AllSigned), so the Hyper-V runner cannot be started here.' }
        'folder_acl' { return 'The runner folder has an owner or access list other than SYSTEM and Administrators, so it is not used.' }
        'files_changed' { return 'The runner files are missing or do not match their pinned checksums.' }
        'task_disabled' { return 'The runner task is disabled.' }
        'no_ack' { return 'The runner did not answer within 15 seconds.' }
    }
    return 'The runner is not set up on this computer.'
}

# hold_release: the host's hold of one operation goes, under the journal mutex. The entry is not touched. False when there was none.
function Remove-HoldIfThere([string]$fn_OpId) {
    $fn_mx = Lock-OpJournal
    try {
        if (-not (Test-OpSubKey ('Hold\' + $fn_OpId))) { return $false }
        Remove-HostHold $fn_OpId
        return $true
    } finally { Unlock-OpJournal $fn_mx }
}

# ---- op_status ----
function ConvertTo-EntryView($fn_E, [bool]$fn_Full) {
    $fn_o = [ordered]@{}
    foreach ($fn_prop in $fn_E.PSObject.Properties) {
        if (-not $fn_Full -and ($fn_prop.Name -eq 'steps' -or $fn_prop.Name -eq 'outputs')) { continue }
        $fn_o[$fn_prop.Name] = $fn_prop.Value
    }
    if ($fn_Full) {
        $fn_o['detail'] = 'full'
        # Each step that names a job shows that job as it is now, read by its ID (the runner decides about it; this only reports).
        foreach ($fn_s in @($fn_E.steps)) {
            if ([string](Get-Prop $fn_s 'jobId') -ne '' -and [string](Get-Prop $fn_s 'jobKind') -ne 'bits') { Set-Prop $fn_s 'job' (Read-JobInfo ([string]$fn_s.jobId)) }
        }
    } else {
        $fn_o['detail'] = 'summary'
        $fn_o['stepCount'] = @($fn_E.steps).Count
    }
    return $fn_o
}
function Get-StatusText($fn_R) { return (ConvertTo-Json -InputObject $fn_R -Compress -Depth 14) }
function Get-OpStatus([string[]]$fn_Ids) {
    $fn_open = $false
    $fn_entries = @()
    $fn_now = [datetime]::UtcNow
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_state = [string]$fn_e.state
        $fn_isOpen = ($fn_state -eq 'starting' -or $fn_state -eq 'running' -or $fn_state -eq 'interrupted')
        if ($fn_state -eq 'starting' -or $fn_state -eq 'running') { $fn_open = $true }
        $fn_asked = (@($fn_Ids) -contains $fn_id)
        if (-not $fn_isOpen -and -not $fn_asked) {
            $fn_ended = ConvertTo-UtcTime $fn_e.endedAt
            if ($null -ne $fn_ended -and ($fn_now - $fn_ended).TotalDays -gt 30) { continue }
        }
        $fn_entries += [pscustomobject]@{ view = (ConvertTo-EntryView $fn_e ($fn_isOpen -or $fn_asked)); open = $fn_isOpen; at = [string]$fn_e.endedAt }
    }
    $fn_tombs = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone'; if ($null -ne $fn_t) { $fn_tombs += $fn_t } } catch { $null = $_ }
    }
    $fn_holds = @()
    foreach ($fn_h in @(Get-HostHolds)) {
        $fn_v = Get-Prop $fn_h 'hold'
        $fn_holds += [ordered]@{
            opId = $fn_h.opId
            startedAt = Get-Prop $fn_v 'startedAt'
            lastProgressAt = Get-Prop $fn_v 'lastProgressAt'
            stalledLimitSeconds = Get-Prop $fn_v 'stalledLimitSeconds'
            ceilingSeconds = Get-Prop $fn_v 'ceilingSeconds'
            kind = Get-Prop $fn_v 'kind'
            vm = Get-Prop $fn_v 'vm'
            live = $fn_h.live
            hasEntry = $fn_h.hasEntry
        }
    }
    $fn_runner = Get-OpRunnerState $fn_open
    $fn_cut = [ordered]@{ entries = 0; tombstones = 0 }
    # 56 KiB of the 64 KiB result: tombstones go first (oldest first), then ended summaries, then the jobs of ended entries. Never an open entry or a hold.
    $fn_tombs = @($fn_tombs | Sort-Object { [string]$_.endedAt } -Descending)
    $fn_ended = @($fn_entries | Where-Object { -not $_.open } | Sort-Object { $_.at } -Descending)
    $fn_keepOpen = @($fn_entries | Where-Object { $_.open })
    while ($true) {
        $fn_r = [ordered]@{
            schemaVersion = 1; generatedAt = (Get-NowText); hostName = [Environment]::MachineName
            bootTime = (ConvertTo-TimeText (Get-HostBootTime)); runner = $fn_runner
            entries = @(@($fn_keepOpen | ForEach-Object { $_.view }) + @($fn_ended | ForEach-Object { $_.view }))
            tombstones = @($fn_tombs); holds = @($fn_holds); truncated = $fn_cut
        }
        if ((Get-StatusText $fn_r).Length -le 57344) { return $fn_r }
        if ($fn_tombs.Count -gt 0) { $fn_n = [math]::Max(1, [int]($fn_tombs.Count / 4)); $fn_tombs = @($fn_tombs | Select-Object -First ($fn_tombs.Count - $fn_n)); $fn_cut.tombstones += $fn_n; continue }
        if ($fn_ended.Count -gt 0) { $fn_n = [math]::Max(1, [int]($fn_ended.Count / 4)); $fn_ended = @($fn_ended | Select-Object -First ($fn_ended.Count - $fn_n)); $fn_cut.entries += $fn_n; continue }
        return $fn_r
    }
}

# ---- requests that carry an epoch: found and checked under the mutex ----
function Get-RequestEntry([string]$fn_OpId, [int]$fn_Epoch) {
    $fn_e = Read-OpEntry $fn_OpId
    if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
    if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
    return $fn_e
}
# A step that was interrupted goes back to the start, unless its job still runs: then it is watched again, and the runner sees it end.
# A writing step first has its staged output deleted: a file it did not see finish is never used.
function Reset-StepForResume($fn_E, $fn_Step) {
    if ([string](Get-Prop $fn_Step 'jobId') -ne '' -and [string]$fn_Step.jobKind -ne 'bits') {
        $fn_info = Read-JobInfo ([string]$fn_Step.jobId)
        if ($fn_info.found -and (Test-JobActive ([int]$fn_info.jobState))) { Set-Prop $fn_Step 'state' 'running'; Set-Prop $fn_Step 'error' $null; return }
    }
    if ([string](Get-Prop $fn_Step 'jobId') -ne '' -and [string]$fn_Step.jobKind -eq 'bits') {
        $fn_j = Get-BitsTransfer -JobId ([string]$fn_Step.jobId) -AllUsers -ErrorAction SilentlyContinue
        if ($null -ne $fn_j -and [string]$fn_j.JobState -ne 'Error' -and [string]$fn_j.JobState -ne 'Cancelled') { Set-Prop $fn_Step 'state' 'running'; Set-Prop $fn_Step 'error' $null; return }
    }
    if ($fn_Step.writing -eq $true) {
        foreach ($fn_i in @($fn_Step.outputs)) {
            $fn_o = @($fn_E.outputs)[[int]$fn_i]
            if ([string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            if ([string]$fn_o.kind -eq 'stagedFile' -and (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf)) { $null = Remove-FileSafely ([string]$fn_o.value) $null }
            if ([string]$fn_o.kind -eq 'stagedFile') { Set-Prop $fn_o 'state' 'planned' }
        }
    }
    Set-Prop $fn_Step 'state' 'pending'
    Set-Prop $fn_Step 'attempt' ([int]$fn_Step.attempt + 1)
    Set-Prop $fn_Step 'jobId' $null
    Set-Prop $fn_Step 'jobKind' $null
    Set-Prop $fn_Step 'job' $null
    Set-Prop $fn_Step 'work' $null
    Set-Prop $fn_Step 'error' $null
}
# Resume or Roll back: the entry goes back to running with the next epoch and no acknowledgement, the runner is started, and the
# script waits for it. When no runner answers, the entry is put back as it was (interrupted) and nothing runs.
function Resume-OpEntry([string]$fn_OpId, [int]$fn_Epoch, [string]$fn_Direction, $fn_Ids, [string]$fn_RunText, [string]$fn_RunSha) {
    $fn_why = Install-OpRunner $fn_RunText $fn_RunSha '' '' ''
    if ($fn_why -ne '') { Stop-With 'runner_unavailable' (Get-RunnerReasonText $fn_why) }
    $fn_mx = Lock-OpJournal
    $fn_step = ''
    try {
        $fn_e = Get-RequestEntry $fn_OpId $fn_Epoch
        if ([string]$fn_e.state -ne 'interrupted') { Stop-With 'not_interrupted' 'This operation is not interrupted.' }
        $fn_touched = @($fn_e.steps | Where-Object { [string]$_.state -ne 'pending' -and [string]$_.state -ne 'skipped' })
        if ($fn_Direction -eq 'rollback') {
            if (@($fn_touched | Where-Object { [string](Get-Prop $_ 'rollback') -ne '' -and [string]$_.state -ne 'rolled_back' }).Count -eq 0) { Stop-With 'no_rollback' 'There is nothing to undo in this operation.' }
            Set-OpValue ('Ops\' + $fn_OpId) 'ids' (ConvertTo-Json -InputObject @($fn_Ids) -Compress)
        } else {
            $fn_todo = @($fn_e.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
            if ($fn_todo.Count -gt 0) { Reset-StepForResume $fn_e $fn_todo[0]; $fn_step = [string]$fn_todo[0].name }
        }
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        Set-Prop $fn_e 'state' 'running'
        Set-Prop $fn_e 'direction' $fn_Direction
        Set-Prop $fn_e 'ackAt' $null
        Set-Prop $fn_e 'error' $null
        Set-Prop $fn_e 'lastProgressAt' (Get-NowText)
        $null = Write-OpEntry $fn_e
        if (Test-OpSubKey ('Hold\' + $fn_OpId)) { Set-HostHoldFields $fn_OpId @{ lastProgressAt = [string]$fn_e.lastProgressAt } }
    } finally { Unlock-OpJournal $fn_mx }
    if ((Start-OpRunner) -and (Wait-OpAck $fn_OpId 15)) { return [ordered]@{ opId = $fn_OpId; epoch = ($fn_Epoch + 1); state = 'running'; step = $fn_step } }
    if (Test-OpRunnerRunning) { return [ordered]@{ opId = $fn_OpId; epoch = ($fn_Epoch + 1); state = 'running'; step = $fn_step } }
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -ne $fn_e -and $null -eq $fn_e.ackAt) { Set-Prop $fn_e 'state' 'interrupted'; $null = Write-OpEntry $fn_e }
    } finally { Unlock-OpJournal $fn_mx }
    Stop-With 'runner_unavailable' (Get-RunnerReasonText 'no_ack')
}
function Close-OpEntry([string]$fn_OpId, [int]$fn_Epoch, [bool]$fn_Housekeeping) {
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) {
            if (-not $fn_Housekeeping) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
            $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
            Remove-HostHold $fn_OpId
            return [ordered]@{ opId = $fn_OpId; epoch = $fn_Epoch; state = 'absent'; entry = 'absent'; holdDeleted = $fn_had }
        }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
        $fn_state = [string]$fn_e.state
        $fn_closable = ($fn_state -eq 'interrupted')
        if (-not $fn_closable -and ($fn_state -eq 'starting' -or $fn_state -eq 'running')) {
            $fn_last = ConvertTo-UtcTime $fn_e.lastProgressAt
            $fn_closable = ($null -eq $fn_last -or ([datetime]::UtcNow - $fn_last).TotalMinutes -ge 30)
        }
        if (-not $fn_closable) { Stop-With 'not_closable' 'This operation is still running and making progress.' }
        Set-Prop $fn_e 'state' 'abandoned'
        Set-Prop $fn_e 'endedAt' (Get-NowText)
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        Set-Prop $fn_e 'closedBy' ([pscustomobject][ordered]@{ at = (Get-NowText); housekeeping = $fn_Housekeeping })
        $null = Write-OpEntry $fn_e
        $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
        Remove-HostHold $fn_OpId
        return [ordered]@{ opId = $fn_OpId; epoch = [int]$fn_e.epoch; state = 'abandoned'; entry = 'closed'; holdDeleted = $fn_had }
    } finally { Unlock-OpJournal $fn_mx }
}

# ---- job_cancel ----
# Which jobs may be canceled. Only a job read by its ID and a class and type this table names: a merge, a Replica job, a job of a
# clustered VM and any type not named here are refused. The disk-job codes are what the real host's job types show (walking skeleton S15, S16).
function Get-JobCancelClass($fn_J) {
    $fn_class = [string]$fn_J.CimClass.CimClassName
    $fn_type = [int]$fn_J.JobType
    if ($fn_class -eq 'Msvm_StorageJob') {
        if (@(Get-CancelableStorageTypes) -contains $fn_type) { return 'allowed' }
        if (@(Get-MergeStorageTypes) -contains $fn_type) { return 'merge_job' }
        return 'not_allowed'
    }
    if ($fn_class -eq 'Msvm_MigrationJob') { return 'allowed' }
    if (@(Get-ReplicaJobTypes) -contains $fn_type) { return 'replica_job' }
    return 'not_allowed'
}
# Msvm_StorageJob.JobType values seen on a real Hyper-V host (hosted runner, proof 11): 1 is CreateVirtualHardDisk and 6 is
# ConvertVirtualHardDisk. Both write only a file that the operation staged, so canceling one is safe.
function Get-CancelableStorageTypes { return @(1, 6) }
# JobType 5 is MergeVirtualHardDisk (seen in proof 12b). A merge is never canceled: stopping it half-way can damage the disks.
function Get-MergeStorageTypes { return @(5) }
function Get-ReplicaJobTypes { return @() }
function Test-JobClustered($fn_J) {
    foreach ($fn_a in @(Get-CimAssociatedInstance -InputObject $fn_J -Association Msvm_AffectedJobElement -ErrorAction SilentlyContinue)) {
        $fn_g = [guid]::Empty
        if ([string]$fn_a.CimClass.CimClassName -eq 'Msvm_ComputerSystem' -and [guid]::TryParse([string]$fn_a.Name, [ref]$fn_g)) {
            $fn_vm = @(Hyper-V\Get-VM -Id $fn_g -ErrorAction SilentlyContinue)
            if ($fn_vm.Count -eq 1 -and $fn_vm[0].IsClustered -eq $true) { return $true }
        }
    }
    return $false
}
function Invoke-JobCancel([string]$fn_JobId, [string]$fn_OpId, [int]$fn_Epoch) {
    if ($fn_OpId -ne '') {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
    }
    $fn_j = Get-JobById $fn_JobId
    if ($null -eq $fn_j) { Stop-With 'not_found' 'The job was not found.' }
    if (-not (Test-JobActive ([int]$fn_j.JobState))) { Stop-With 'job_finished' 'The job had ended before the cancel.' }
    if (Test-JobClustered $fn_j) { Stop-With 'clustered_vm' 'This job belongs to a clustered virtual machine. Cancel it in Failover Cluster Manager.' }
    $fn_class = Get-JobCancelClass $fn_j
    if ($fn_class -ne 'allowed') {
        if ($fn_class -eq 'merge_job') { Stop-With 'merge_job' 'A merge is never canceled: stopping it half-way can damage the disks.' }
        if ($fn_class -eq 'replica_job') { Stop-With 'replica_job' 'A Replica job is not canceled here.' }
        Stop-With 'not_allowed' 'This kind of job is not canceled from here.'
    }
    if ($fn_j.Cancellable -ne $true) { Stop-With 'not_cancellable' 'Hyper-V says this job cannot be canceled now.' }
    $fn_r = Invoke-CimMethod -InputObject $fn_j -MethodName RequestStateChange -Arguments @{ RequestedState = [uint16]4 } -ErrorAction Stop
    $fn_rv = [int]$fn_r.ReturnValue
    if ($fn_rv -ne 0 -and $fn_rv -ne 4096) { Stop-With 'cancel_refused' ('Hyper-V refused the cancel with code ' + [string]$fn_rv + '.') }
    $fn_until = [datetime]::UtcNow.AddSeconds(30)
    $fn_info = $null
    while ($true) {
        $fn_info = Read-JobInfo $fn_JobId
        if (-not $fn_info.found -or -not (Test-JobActive ([int]$fn_info.jobState)) -or [datetime]::UtcNow -ge $fn_until) { break }
        Start-Sleep -Milliseconds 500
    }
    $fn_outcome = 'pending'
    if ($fn_info.found -and [int]$fn_info.jobState -eq 8) { $fn_outcome = 'canceled' }
    elseif ($fn_info.found -and [int]$fn_info.jobState -eq 7) { $fn_outcome = 'finished_first' }
    return [ordered]@{ jobId = $fn_JobId; outcome = $fn_outcome; jobState = [int]$fn_info.jobState; errorCode = [int]$fn_info.errorCode }
}

# ---- leftovers ----
function Get-TreeFiles([string]$fn_Dir, $fn_Acc, [int]$fn_Depth) {
    if ($fn_Depth -gt 8 -or $fn_Acc.Count -gt 2000) { return }
    foreach ($fn_f in [System.IO.Directory]::GetFiles($fn_Dir)) { [void]$fn_Acc.Add($fn_f) }
    foreach ($fn_d in [System.IO.Directory]::GetDirectories($fn_Dir)) { Get-TreeFiles $fn_d $fn_Acc ($fn_Depth + 1) }
}
# Why a folder may not be deleted ('' when it may): a link, a user, a share, an open file, a kind of file that is not ours.
function Get-FolderRefusal([string]$fn_Path, $fn_Fu, $fn_Ids) {
    if (Test-ReparseUnder $fn_Path) { return 'csv_delete_refused' }
    if ((Get-PathReason $fn_Path $true) -ne '') { return 'path_refused' }
    $fn_use = Get-UseReason $fn_Fu $fn_Path
    if ($fn_use -ne '') { return $fn_use }
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_v = Get-FileVerdict $fn_f $fn_Ids
        if (-not $fn_v.ok) { return [string]$fn_v.reason }
    }
    return (Get-SmbBlock $fn_Path)
}
function Get-FolderBytes([string]$fn_Path) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    $fn_sum = [long]0
    foreach ($fn_f in $fn_files) { $fn_sum += ([System.IO.FileInfo]$fn_f).Length }
    return $fn_sum
}
function Get-LeftoverList($fn_Ids) {
    $fn_fu = Get-VmFileUse @()
    $fn_planned = @{}
    foreach ($fn_s in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) { $fn_planned[(ConvertTo-GuidText $fn_s.Name)] = $true }
    $fn_items = @()
    $fn_cut = $false
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') { continue }
        foreach ($fn_o in @($fn_e.outputs)) {
            if ($fn_o.leftoverCandidate -ne $true -or [string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            $fn_row = [ordered]@{ opId = $fn_id; outputIndex = [int]$fn_o.index; kind = [string]$fn_o.kind; path = [string]$fn_o.value; sizeBytes = [long]0; reason = ''; deletable = $true; refusal = $null }
            $fn_k = [string]$fn_o.kind
            if ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf)) { continue }
                $fn_v = Get-FileVerdict ([string]$fn_o.value) $fn_Ids
                $fn_row.sizeBytes = ([System.IO.FileInfo]([string]$fn_o.value)).Length
                $fn_row.reason = 'A file of an operation that did not finish. No virtual machine uses it.'
                if (-not $fn_v.ok) { $fn_row.deletable = $false; $fn_row.refusal = [string]$fn_v.reason }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container)) { continue }
                $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                $fn_row.sizeBytes = Get-FolderBytes ([string]$fn_o.value)
                $fn_row.reason = 'A folder of an operation that did not finish. No virtual machine uses it.'
                if ($fn_why -ne '') { $fn_row.deletable = $false; $fn_row.refusal = $fn_why }
            } elseif ($fn_k -eq 'plannedVm') {
                if (-not $fn_planned.ContainsKey(([string]$fn_o.value).ToLowerInvariant())) { continue }
                $fn_row.reason = 'A planned virtual machine that an import check or an import left behind.'
            } elseif ($fn_k -eq 'bitsJob') {
                if ($null -eq (Get-BitsTransfer -JobId ([string]$fn_o.value) -AllUsers -ErrorAction SilentlyContinue)) { continue }
                $fn_row.reason = 'A download job that is still registered.'
            } else { continue }
            if ($fn_items.Count -ge 200) { $fn_cut = $true; break }
            $fn_items += $fn_row
        }
    }
    return [ordered]@{ leftovers = @($fn_items); truncated = $fn_cut }
}
function Remove-FolderTree([string]$fn_Path, $fn_Ids) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_r = Remove-FileSafely $fn_f $fn_Ids
        if (-not $fn_r.ok) { return [string]$fn_r.reason }
    }
    $fn_dirs = @([System.IO.Directory]::GetDirectories($fn_Path) | Sort-Object { $_.Length } -Descending)
    foreach ($fn_d in $fn_dirs) { [void](Remove-FolderIfEmpty $fn_d) }
    if (-not (Remove-FolderIfEmpty $fn_Path)) { return 'failed' }
    return ''
}
function Remove-Leftovers($fn_Items, $fn_Ids) {
    $fn_deleted = @()
    $fn_kept = @()
    foreach ($fn_it in @($fn_Items)) {
        $fn_opId = ([string]$fn_it.opId).ToLowerInvariant()
        $fn_idx = [int]$fn_it.outputIndex
        $fn_mx = Lock-OpJournal
        try {
            $fn_e = Read-OpEntry $fn_opId
            $fn_o = $null
            if ($null -ne $fn_e -and $fn_idx -ge 0 -and $fn_idx -lt @($fn_e.outputs).Count) { $fn_o = @($fn_e.outputs)[$fn_idx] }
            if ($null -eq $fn_o -or $fn_o.leftoverCandidate -ne $true -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = ''; reason = 'not_found' }
                continue
            }
            $fn_k = [string]$fn_o.kind
            $fn_why = ''
            if ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
                if (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf) { $fn_r = Remove-FileSafely ([string]$fn_o.value) $fn_Ids; if (-not $fn_r.ok) { $fn_why = [string]$fn_r.reason } }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container) {
                    $fn_fu = Get-VmFileUse @()
                    $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                    if ($fn_why -eq '') { $fn_why = Remove-FolderTree ([string]$fn_o.value) $fn_Ids }
                }
            } elseif ($fn_k -eq 'plannedVm') {
                $fn_svc = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService)[0]
                $fn_sys = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem | Where-Object { (ConvertTo-GuidText $_.Name) -eq ([string]$fn_o.value).ToLowerInvariant() })
                if ($fn_sys.Count -eq 1) { $fn_res = Invoke-CimMethod -InputObject $fn_svc -MethodName DestroySystem -Arguments @{ AffectedSystem = $fn_sys[0] } -ErrorAction Stop; if ([int]$fn_res.ReturnValue -ne 0 -and [int]$fn_res.ReturnValue -ne 4096) { $fn_why = 'failed' } }
            } elseif ($fn_k -eq 'bitsJob') {
                $fn_j = Get-BitsTransfer -JobId ([string]$fn_o.value) -AllUsers -ErrorAction SilentlyContinue
                if ($null -ne $fn_j) { Remove-BitsTransfer -BitsJob $fn_j -ErrorAction Stop }
            }
            if ($fn_why -eq '') {
                Set-Prop $fn_o 'state' 'gone'
                $null = Write-OpEntry $fn_e
                $fn_deleted += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_o.value }
            } else {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_o.value; reason = $fn_why }
            }
        } finally { Unlock-OpJournal $fn_mx }
    }
    return [ordered]@{ deleted = @($fn_deleted); kept = @($fn_kept) }
}

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRmbl9vaywgJGZuX2RhdGEsICRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgJGZuX3IgPSBbb3JkZXJlZF1AeyBvayA9ICRmbl9vazsgdmVyc2lvbiA9ICR2ZXJzaW9uOyBkYXRhID0gJGZuX2RhdGE7IGVycm9yID0gJG51bGwgfQogICAgaWYgKC1ub3QgJGZuX29rKSB7ICRmbl9yLmVycm9yID0gW29yZGVyZWRdQHsgY29kZSA9ICRmbl9jb2RlOyBtZXNzYWdlID0gJGZuX21lc3NhZ2UgfSB9CiAgICBbQ29uc29sZV06Ok91dC5Xcml0ZUxpbmUoJ0VBU1lSTU0tV0lOTU9ELVJFU1VMVC1WMSAnICsgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fciAtQ29tcHJlc3MgLURlcHRoIDgpKQp9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgIFdyaXRlLVJlc3VsdCAkZmFsc2UgJG51bGwgJGZuX2NvZGUgJGZuX21lc3NhZ2UKICAgIGV4aXQgMAp9CmZ1bmN0aW9uIFRlc3QtUGFyYW0oJGZuX25hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lICRwLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKQp9CmZ1bmN0aW9uIEdldC1Qcm9wKCRmbl9vLCAkZm5fbmFtZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fbyAtYW5kICRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkgeyByZXR1cm4gJGZuX28uJGZuX25hbWUgfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gR2V0LVRleHQoJGZuX28sICRmbl9uYW1lKSB7CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9vICRmbl9uYW1lCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10kZm5fdgp9CmZ1bmN0aW9uIEdldC1VdGNUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFtkYXRldGltZV0kZm5fdikuVG9Vbml2ZXJzYWxUaW1lKCkuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3NaJykKfQojIEFuIGVudW0ncyBuYW1lIGFzIHNuYWtlX2Nhc2UgdGV4dCAoIlJ1bm5pbmdDcml0aWNhbCIgaXMgInJ1bm5pbmdfY3JpdGljYWwiKS4gU3RhdGVzLCBoZWFsdGggYW5kIHN0YXR1c2VzIGFyZSByZWFkIGFzIGVudW1zIGFuZAojIG5ldmVyIGFzIHRoZSB3b3JkcyBhIGNtZGxldCBwcmludHMsIHdoaWNoIGEgbGFuZ3VhZ2UgcGFjayB0cmFuc2xhdGVzIChBRFItMDA5OSBzZWN0aW9uIDUuMSkuCmZ1bmN0aW9uIENvbnZlcnRUby1FbnVtVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbcmVnZXhdOjpSZXBsYWNlKCRmbl92LlRvU3RyaW5nKCksICcoPzw9W2EtejAtOV0pKD89W0EtWl0pJywgJ18nKSkuVG9Mb3dlckludmFyaWFudCgpCn0KZnVuY3Rpb24gQ29udmVydFRvLUd1aWRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX3YpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CiMgQSBNQUMgYXMgYWE6YmI6Y2M6ZGQ6ZWU6ZmYsIG9yICcnIGZvciBhbiB1bmFzc2lnbmVkIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLU1hY1RleHQoJGZuX3YpIHsKICAgICRmbl9zID0gKFtzdHJpbmddJGZuX3YpLlJlcGxhY2UoJy0nLCAnJykuUmVwbGFjZSgnOicsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fcy5MZW5ndGggLW5lIDEyIC1vciAkZm5fcyAtZXEgJzAwMDAwMDAwMDAwMCcpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoJGZuX3MgLXJlcGxhY2UgJyguLikoPyEkKScsICckMTonKQp9CiMgQ29tcGFjdCBKU09OIG9mIGEgdmFsdWUgYXMgdGV4dCwgYXQgbW9zdCAzLDkwMCBjaGFyYWN0ZXJzLCBmb3IgYSByZXN1bHQncyBvbGQgYW5kIG5ldyB2YWx1ZXMgKHRoZSBhdWRpdCBjb3BpZXMgb25seSB0ZXh0KS4KZnVuY3Rpb24gQ29udmVydFRvLUF1ZGl0VGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3QgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3YgLUNvbXByZXNzIC1EZXB0aCA2CiAgICBpZiAoJGZuX3QuTGVuZ3RoIC1ndCAzOTAwKSB7ICRmbl90ID0gJGZuX3QuU3Vic3RyaW5nKDAsIDM4OTcpICsgJy4uLicgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgQSBDSU0gbWV0aG9kJ3MgcmV0dXJuIGNvZGU6IDAgaXMgZG9uZSwgNDA5NiBzdGFydGVkIGEgam9iLiBUaGUgb3RoZXJzIGFyZSBIeXBlci1WJ3Mgb3duLCBtYXBwZWQgYnkgbnVtYmVyLCBuZXZlciBieSB0ZXh0LgpmdW5jdGlvbiBTdG9wLUZvckNpbUNvZGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDMyNzY4IHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVwb3J0ZWQgdGhhdCB0aGUgb3BlcmF0aW9uIGZhaWxlZC4nIH0KICAgICAgICAzMjc2OSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICAgICAgMzI3NzAgeyBTdG9wLVdpdGggJ25vdF9zdXBwb3J0ZWQnICdUaGlzIEh5cGVyLVYgdmVyc2lvbiBkb2VzIG5vdCBzdXBwb3J0IHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzMgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZWZ1c2VkIGEgcGFyYW1ldGVyIG9mIHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzQgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdUaGUgb2JqZWN0IGlzIGluIHVzZSBieSBhbm90aGVyIEh5cGVyLVYgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc1IHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KICAgICAgICAzMjc3OCB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X21lbW9yeScgJ1RoZSBob3N0IGRvZXMgbm90IGhhdmUgZW5vdWdoIG1lbW9yeSBmb3IgdGhpcy4nIH0KICAgICAgICAzMjc3OSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnSHlwZXItViBjb3VsZCBub3QgZmluZCB0aGUgZmlsZS4nIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnSHlwZXItViByZXR1cm5lZCBjb2RlICcgKyBbc3RyaW5nXSRmbl9Db2RlICsgJy4nKQp9CiMgQSBjYXVnaHQgZXJyb3IsIG1hcHBlZCBieSB0aGUgZXhjZXB0aW9uJ3MgdHlwZSwgaXRzIGVycm9yIGNhdGVnb3J5IChhbiBlbnVtKSBhbmQsIHdoZXJlIGl0IGNhcnJpZXMgb25lLCBIeXBlci1WJ3MgbnVtZXJpYwojIGNvZGUuIFRoZSBtZXNzYWdlIGlzIGNvcGllZCBhcyBkaXNwbGF5IHRleHQgb25seSBhbmQgaXMgbmV2ZXIgcmVhZCB0byBkZWNpZGUgYW55dGhpbmcuCmZ1bmN0aW9uIFN0b3AtRm9ySHlwZXJWRXJyb3IoJGZuX2VycikgewogICAgJGZuX2V4ID0gJGZuX2Vyci5FeGNlcHRpb24KICAgICRmbl90ID0gJGZuX2V4LkdldFR5cGUoKS5OYW1lCiAgICAkZm5fY2F0ID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX2Vyci5DYXRlZ29yeUluZm8pIHsgJGZuX2NhdCA9ICRmbl9lcnIuQ2F0ZWdvcnlJbmZvLkNhdGVnb3J5LlRvU3RyaW5nKCkgfQogICAgaWYgKCRmbl90IC1lcSAnVW5hdXRob3JpemVkQWNjZXNzRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ1Blcm1pc3Npb25EZW5pZWQnKSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICBpZiAoJGZuX3QgLWVxICdGaWxlTm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fdCAtZXEgJ0RpcmVjdG9yeU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ09iamVjdE5vdEZvdW5kJykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIGlmICgkZm5fY2F0IC1lcSAnUmVzb3VyY2VFeGlzdHMnKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQW4gb2JqZWN0IHdpdGggdGhhdCBuYW1lIGFscmVhZHkgZXhpc3RzLicgfQogICAgJGZuX2NvZGUgPSBHZXQtUHJvcCAkZm5fZXggJ0Vycm9yQ29kZScKICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvZGUpIHsKICAgICAgICAkZm5fbiA9IDAKICAgICAgICBpZiAoW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX2NvZGUsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWdlIDMyNzY4IC1hbmQgJGZuX24gLWxlIDMyNzc5KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fbiB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBhY3Rpb24gZmFpbGVkOiAnICsgJGZuX3QgKyAnOiAnICsgJGZuX2V4Lk1lc3NhZ2UpCn0KCiMgVGhlIGZpcnN0IGxpbmUgb2YgZXZlcnkgSHlwZXItViBzY3JpcHQgZXhjZXB0IHN0YXR1cyBhbmQgdG9vbHNfaW5zdGFsbDogcmVmdXNlcywgaW4gdGhpcyBvcmRlciwgYW4gT1Mgb2xkZXIgdGhhbiBTZXJ2ZXIgMjAxNiwKIyBtaXNzaW5nIFBvd2VyU2hlbGwgdG9vbHMgYW5kIGEgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSB0aGF0IGRvZXMgbm90IHJ1bi4KZnVuY3Rpb24gSW1wb3J0LUh5cGVyViB7CiAgICAkZm5fYnVpbGQgPSBbaW50XShHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0pLkJ1aWxkTnVtYmVyCiAgICBpZiAoJGZuX2J1aWxkIC1sdCAxNDM5MykgeyBTdG9wLVdpdGggJ29zX3Vuc3VwcG9ydGVkJyAnSHlwZXItViBtYW5hZ2VtZW50IG5lZWRzIFdpbmRvd3MgU2VydmVyIDIwMTYgb3IgbGF0ZXIuJyB9CiAgICBpZiAoLW5vdCAoR2V0LU1vZHVsZSAtTGlzdEF2YWlsYWJsZSAtTmFtZSBIeXBlci1WKSkgewogICAgICAgIFN0b3AtV2l0aCAnbW9kdWxlX21pc3NpbmcnICdUaGUgSHlwZXItViBQb3dlclNoZWxsIHRvb2xzIGFyZSBub3QgaW5zdGFsbGVkIG9uIHRoaXMgY29tcHV0ZXIuJwogICAgfQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIHZtbXMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyBTdG9wLVdpdGggJ2h5cGVydl9ub3RfcnVubmluZycgJ1RoZSBIeXBlci1WIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgaXMgbm90IHJ1bm5pbmcuJyB9CiAgICBJbXBvcnQtTW9kdWxlIC1OYW1lIEh5cGVyLVYgLUVycm9yQWN0aW9uIFN0b3AKfQoKIyBPYmplY3RzIGFyZSBmb3VuZCBieSB0aGVpciBJRCwgbmV2ZXIgYnkgYSBuYW1lIGEgY21kbGV0IGNvdWxkIHJlYWQgYXMgYSB3aWxkY2FyZDogdGhlIElEIGlzIHBhcnNlZCBhcyBhIEdVSUQsIHRoZSBjbWRsZXQgZ2V0cwojIC1JZCwgYW5kIGV4YWN0bHkgb25lIG9iamVjdCBtdXN0IGNvbWUgYmFjay4gQSBuYW1lIGlzIG9ubHkgZXZlciBjb21wYXJlZCB3aXRoIC1jZXEuCmZ1bmN0aW9uIENvbnZlcnRUby1UYXJnZXRHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZwp9CmZ1bmN0aW9uIEdldC1UYXJnZXRWbShbc3RyaW5nXSRmbl9JZCwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmbl92bSA9ICRmbl9mb3VuZFswXQogICAgaWYgKCRmbl9OYW1lIC1uZSAnJyAtYW5kIC1ub3QgKFtzdHJpbmddJGZuX3ZtLk5hbWUpLkVxdWFscygkZm5fTmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgewogICAgICAgIFN0b3AtV2l0aCAndm1fcmVuYW1lZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaGFzIGJlZW4gcmVuYW1lZC4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nCiAgICB9CiAgICByZXR1cm4gJGZuX3ZtCn0KZnVuY3Rpb24gR2V0LVRhcmdldFN3aXRjaChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIHN3aXRjaCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRDaGVja3BvaW50KFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CiMgQW4gYWRhcHRlciBvciBhbiBpbnRlZ3JhdGlvbiBzZXJ2aWNlIG9mIG9uZSBWTTogbWF0Y2hlZCB3aXRoIC1lcSBvbiBpdHMgSUQsIG9yIG9uIHRoZSBHVUlEIGF0IHRoZSBlbmQgb2YgaXRzIElELgpmdW5jdGlvbiBHZXQtVGFyZ2V0QWRhcHRlcigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgbmV0d29yayBhZGFwdGVyIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldEludGVncmF0aW9uKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgaW50ZWdyYXRpb24gc2VydmljZSB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CgojIFdoYXQgdGhlIHNlcnZlciBhbHNvIGNoZWNrcyBvbiBpdHMgbGFzdCByZWFkIG9mIHRoZSBob3N0OiBhIGNoYW5nZSB0byBhIGNsdXN0ZXJlZCBvciBzaGllbGRlZCBWTSBpcyByZWZ1c2VkIGhlcmUgdG9vLgpmdW5jdGlvbiBUZXN0LVZtU2hpZWxkZWQoJGZuX1ZtKSB7CiAgICB0cnkgeyByZXR1cm4gKChIeXBlci1WXEdldC1WTVNlY3VyaXR5IC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFN0b3ApLlNoaWVsZGVkIC1lcSAkdHJ1ZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbUNoYW5nZWFibGUoJGZuX1ZtKSB7CiAgICBpZiAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGNsdXN0ZXJlZC4gTWFuYWdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4nIH0KICAgIGlmIChUZXN0LVZtU2hpZWxkZWQgJGZuX1ZtKSB7IFN0b3AtV2l0aCAnc2hpZWxkZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBzaGllbGRlZDsgRWFzeVJNTSBkb2VzIG5vdCBjaGFuZ2UgaXQuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nW11dJGZuX0FsbG93ZWQpIHsKICAgIGlmICgkZm5fQWxsb3dlZCAtbm90Y29udGFpbnMgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpKSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtT2ZmKCRmbl9WbSkgewogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1R1cm4gdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgZmlyc3Q7IEh5cGVyLVYgZG9lcyBub3QgYWxsb3cgdGhpcyBjaGFuZ2Ugd2hpbGUgaXQgcnVucy4nIH0KfQojIFZNTVMgbWF5IGJlIG1lcmdpbmcsIGV4cG9ydGluZyBvciBzbmFwc2hvdHRpbmc6IGl0cyBzZWNvbmRhcnkgb3BlcmF0aW9uYWwgc3RhdHVzIChhbiBlbnVtKSBzYXlzIHNvLCBFYXN5Uk1NJ3Mgb3duIHJ1biB0YWJsZSBkb2VzIG5vdC4KZnVuY3Rpb24gVGVzdC1WbUJ1c3koJGZuX1ZtKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9WbS5TZWNvbmRhcnlPcGVyYXRpb25hbFN0YXR1cykpIHsKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ05vbmUnIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ09rJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFzc2VydC1WbU5vdEJ1c3koJGZuX1ZtKSB7CiAgICBpZiAoVGVzdC1WbUJ1c3kgJGZuX1ZtKSB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ0h5cGVyLVYgaXMgc3RpbGwgd29ya2luZyBvbiB0aGlzIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQp9CiMgQSBWTSB0aGF0IGNyZWF0aW9uIGxlZnQgaGFsZi1tYWRlIGNhcnJpZXMgdGhlIG1hcmtlciBpbiBpdHMgbm90ZXMgdW50aWwgdGhlIGxhc3Qgc3RlcC4KZnVuY3Rpb24gVGVzdC1WbUluY29tcGxldGUoJGZuX1ZtKSB7CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX1ZtLk5vdGVzKS5TdGFydHNXaXRoKCdFYXN5Uk1NOmNyZWF0aW5nOicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkKfQojIFdhaXRzIGF0IG1vc3QgdGhpcyBtYW55IHNlY29uZHMgKDYwIGF0IG1vc3QpIGZvciBhIHN0YXRlOyByZXR1cm5zIHRoZSBWTSBhcyBpdCBpcyB0aGVuLgpmdW5jdGlvbiBXYWl0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nXSRmbl9XYW50LCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICBpZiAoJGZuX1NlY29uZHMgLWd0IDYwKSB7ICRmbl9TZWNvbmRzID0gNjAgfQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fY3VyID0gJGZuX1ZtCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fY3VyID0gSHlwZXItVlxHZXQtVk0gLUlkICRmbl9WbS5JZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9jdXIuU3RhdGUpIC1lcSAkZm5fV2FudCAtb3IgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmbl9jdXIgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KCiMgQSBDSU0gbWV0aG9kIHRoYXQgc3RhcnRzIGEgVk1NUyBqb2I6IHRoZSByZXR1cm4gdmFsdWUgMCBpcyBkb25lIGFuZCA0MDk2IGlzIGEgam9iIHRoYXQgVGFza3MgZm9sbG93cy4gVGhlIHJlc3VsdCBpcwojIHtkb25lLCBqb2JJZH07IGFueSBvdGhlciB2YWx1ZSBpcyBhIHJlZnVzYWwuCmZ1bmN0aW9uIEdldC1Kb2JSZXN1bHQoJGZuX1Jlc3VsdCkgewogICAgJGZuX3J2ID0gW2ludF0kZm5fUmVzdWx0LlJldHVyblZhbHVlCiAgICBpZiAoJGZuX3J2IC1lcSAwKSB7IHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGpvYklkID0gJycgfSB9CiAgICBpZiAoJGZuX3J2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fcnYgfQogICAgJGZuX2lkID0gJycKICAgICRmbl9qb2IgPSBHZXQtUHJvcCAkZm5fUmVzdWx0ICdKb2InCiAgICBpZiAoJG51bGwgLW5lICRmbl9qb2IpIHsgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fam9iICdJbnN0YW5jZUlEJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkZmFsc2U7IGpvYklkID0gJGZuX2lkIH0KfQpmdW5jdGlvbiBTdGFydC1WbW1zSm9iKCRmbl9UYXJnZXQsIFtzdHJpbmddJGZuX01ldGhvZCwgJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3IgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkZm5fVGFyZ2V0IC1NZXRob2ROYW1lICRmbl9NZXRob2QgLUFyZ3VtZW50cyAkZm5fQXJndW1lbnRzIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gKEdldC1Kb2JSZXN1bHQgJGZuX3IpCn0KCiMgUGF0aHM6IGEgZml4ZWQgdm9sdW1lLCBub25lIG9mIHRoZSBzeXN0ZW0gZm9sZGVycywgbm8gOC4zIHNob3J0IG5hbWUgYW5kIG5vIHJlcGFyc2UgcG9pbnQsIHNvIHRoZSBwYXRoIG1lYW5zIHdoYXQgaXQgc2F5cy4KIyBQb3dlclNoZWxsIDUuMSBoYXMgbm8gZmluYWwtcGF0aCBjYWxsIHdpdGhvdXQgQWRkLVR5cGUsIHNvIGEgc2hvcnQgbmFtZSBvciBhIGxpbmsgaXMgcmVmdXNlZCwgbm90IHJlc29sdmVkLiBUaGUgdHdvIGRlZmF1bHQKIyBmb2xkZXJzIG9mIEh5cGVyLVYgdW5kZXIgUHJvZ3JhbURhdGEgYXJlIGFsbG93ZWQuCmZ1bmN0aW9uIEdldC1QYXRoUmVhc29uKFtzdHJpbmddJGZuX1BhdGgsIFtib29sXSRmbl9BbGxvd1N0YWdpbmcgPSAkZmFsc2UpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWx0IDMgLW9yICRmbl9QYXRoIC1ub3RtYXRjaCAnXltBLVphLXpdOlxcJykgeyByZXR1cm4gJ1RoZSBwYXRoIG11c3Qgc3RhcnQgd2l0aCBhIGRyaXZlIGxldHRlciwgYXMgQzpcLicgfQogICAgaWYgKCRmbl9QYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJGZuX1BhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAnVGhlIHBhdGggaXMgbm90IHZhbGlkLicgfQogICAgJGZuX2RpID0gJG51bGwKICAgIHRyeSB7ICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDEpKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgZHJpdmUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKCRmbl9kaS5Ecml2ZVR5cGUuVG9TdHJpbmcoKSAtbmUgJ0ZpeGVkJykgeyByZXR1cm4gJ09ubHkgYSBmaXhlZCBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIHVzZWQuJyB9CiAgICAkZm5fc2VnbWVudHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3NlZ21lbnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICAjIEEgZm9sZGVyIHRoYXQgaG9sZHMgYSB3cml0ZSBpbiBwcm9ncmVzcyBpcyBuZXZlciBhIHBsYWNlIHRvIHJlYWQgZnJvbSBvciBidWlsZCBvbiAoQURSLTAwOTkgc2VjdGlvbiAxYi41KS4KICAgICAgICBpZiAoLW5vdCAkZm5fQWxsb3dTdGFnaW5nIC1hbmQgJGZuX3NlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgJGZuX2RhdGEgPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdDb21tb25BcHBsaWNhdGlvbkRhdGEnKQogICAgJGZuX293biA9IEAoKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcSHlwZXItVicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xWaXJ0dWFsIEhhcmQgRGlza3MnKSkKICAgICRmbl9pbk93biA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX28gaW4gJGZuX293bikgeyBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9vLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fbyArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpIHsgJGZuX2luT3duID0gJHRydWUgfSB9CiAgICBpZiAoLW5vdCAkZm5faW5Pd24pIHsKICAgICAgICAkZm5fYmxvY2tlZCA9IEAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnV2luZG93cycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzWDg2JyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdCcpKQogICAgICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBiZWxvbmdzIHRvIFdpbmRvd3Mgb3IgdG8gYSBwcm9ncmFtIGFuZCBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gQXNzZXJ0LUhvc3RQYXRoKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aAogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0KfQoKIyBGcmVlIHNwYWNlIGFmdGVyIGEgd3JpdGUgbXVzdCBzdGF5IGF0IG9yIGFib3ZlIHRoZSBsYXJnZXIgb2YgMTAgcGVyY2VudCBvZiB0aGUgdm9sdW1lIGFuZCAyMCBHaUI6IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IFZNIG9uIGEKIyBmdWxsIHZvbHVtZS4gJGZuX0J5dGVzIGlzIHdoYXQgdGhlIGNoYW5nZSB3aWxsIHdyaXRlLgojIFRoZSBzaXplIGFuZCBmcmVlIHNwYWNlIG9mIHRoZSB2b2x1bWUgb2YgYSBwYXRoIChhIHNlYW06IHRoZSBoYXJuZXNzIHJlcGxhY2VzIGl0IHdpdGggYSBmaXhlZCB2b2x1bWUgc28gdGhlIHJlc2VydmUgaXMgYWx3YXlzIGNoZWNrZWQpLgpmdW5jdGlvbiBHZXQtVm9sdW1lU3BhY2UoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHRvdGFsID0gW2xvbmddJGZuX2RpLlRvdGFsU2l6ZTsgZnJlZSA9IFtsb25nXSRmbl9kaS5BdmFpbGFibGVGcmVlU3BhY2UgfQp9CmZ1bmN0aW9uIEdldC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzKSB7CiAgICAkZm5fdm9sID0gR2V0LVZvbHVtZVNwYWNlICRmbl9QYXRoCiAgICAkZm5fcmVzZXJ2ZSA9IFtsb25nXVttYXRoXTo6TWF4KFtkb3VibGVdKCRmbl92b2wudG90YWwgLyAxMCksIFtkb3VibGVdKDIwR0IpKQogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzKSB7CiAgICAkZm5fcyA9IEdldC1TcGFjZVJlc2VydmUgJGZuX1BhdGggJGZuX0J5dGVzCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCmZ1bmN0aW9uIEdldC1Ob3dUZXh0IHsKICAgIHJldHVybiBbZGF0ZXRpbWVdOjpVdGNOb3cuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3MuZmZmWicsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUpCn0KIyBBIHRpbWUgZnJvbSB0aGUgam91cm5hbCAodGV4dCwgb3IgYSBkYXRlIHdoZW4gUG93ZXJTaGVsbCA3IGFscmVhZHkgbWFkZSBvbmUpIGFzIFVUQywgb3IgJG51bGwgZm9yIG5vdGhpbmcuCmZ1bmN0aW9uIENvbnZlcnRUby1VdGNUaW1lKCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92IC1vciBbc3RyaW5nXSRmbl92IC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgaWYgKCRmbl92IC1pcyBbZGF0ZXRpbWVdKSB7IHJldHVybiAkZm5fdi5Ub1VuaXZlcnNhbFRpbWUoKSB9CiAgICAkZm5fc3R5bGVzID0gW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QWRqdXN0VG9Vbml2ZXJzYWwgLWJvciBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBc3N1bWVVbml2ZXJzYWwKICAgIHJldHVybiBbZGF0ZXRpbWVdOjpQYXJzZShbc3RyaW5nXSRmbl92LCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlLCAkZm5fc3R5bGVzKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1UaW1lVGV4dCgkZm5fdikgewogICAgJGZuX3QgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fdgogICAgaWYgKCRudWxsIC1lcSAkZm5fdCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICRmbl90LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CmZ1bmN0aW9uIEdldC1Ib3N0Qm9vdFRpbWUgewogICAgJGZuX29zID0gR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfT3BlcmF0aW5nU3lzdGVtCiAgICByZXR1cm4gKFtkYXRldGltZV0kZm5fb3MuTGFzdEJvb3RVcFRpbWUpLlRvVW5pdmVyc2FsVGltZSgpCn0KIyBTZXRzIGEgcHJvcGVydHksIGFkZGluZyBpdCB0byBhbiBvYmplY3QgcmVhZCBmcm9tIEpTT04gdGhhdCBkb2VzIG5vdCBoYXZlIGl0IHlldCAodGhlIHNjaGVtYSBvbmx5IGV2ZXIgZ3Jvd3MpLgpmdW5jdGlvbiBTZXQtUHJvcCgkZm5fbywgW3N0cmluZ10kZm5fTmFtZSwgJGZuX1ZhbHVlKSB7CiAgICBpZiAoJG51bGwgLW5lICRmbl9vLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX05hbWVdKSB7ICRmbl9vLiRmbl9OYW1lID0gJGZuX1ZhbHVlIH0gZWxzZSB7IEFkZC1NZW1iZXIgLUlucHV0T2JqZWN0ICRmbl9vIC1Ob3RlUHJvcGVydHlOYW1lICRmbl9OYW1lIC1Ob3RlUHJvcGVydHlWYWx1ZSAkZm5fVmFsdWUgLUZvcmNlIH0KfQojIEEgZmllbGQgb2YgYW4gb2JqZWN0IG9yIG9mIGEgaGFzaHRhYmxlIChHZXQtUHJvcCByZWFkcyBhbiBvYmplY3QncyBwcm9wZXJ0aWVzIG9ubHkpLgpmdW5jdGlvbiBHZXQtRmllbGQoJGZuX28sIFtzdHJpbmddJGZuX05hbWUpIHsKICAgIGlmICgkZm5fbyAtaXMgW1N5c3RlbS5Db2xsZWN0aW9ucy5JRGljdGlvbmFyeV0pIHsKICAgICAgICBpZiAoJGZuX28uQ29udGFpbnMoJGZuX05hbWUpKSB7IHJldHVybiAkZm5fb1skZm5fTmFtZV0gfQogICAgICAgIHJldHVybiAkbnVsbAogICAgfQogICAgcmV0dXJuIChHZXQtUHJvcCAkZm5fbyAkZm5fTmFtZSkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tU2Vjb25kc0xpbWl0KCRmbl92LCBbaW50XSRmbl9EZWZhdWx0KSB7CiAgICAkZm5fbiA9IDAKICAgIGlmICgkbnVsbCAtbmUgJGZuX3YgLWFuZCBbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fdiwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ3QgMCkgeyByZXR1cm4gJGZuX24gfQogICAgcmV0dXJuICRmbl9EZWZhdWx0Cn0KCiMgLS0tLSB0aGUgcmVnaXN0cnk6IG9uZSBrZXkgcGVyIG9wZXJhdGlvbiwgb25lIEpTT04gdmFsdWUgaW4gaXQgKGFsbCBvciBub3RoaW5nKSAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7CiAgICByZXR1cm4gW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleV06Ok9wZW5CYXNlS2V5KFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlIaXZlXTo6TG9jYWxNYWNoaW5lLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5Vmlld106OlJlZ2lzdHJ5NjQpCn0KIyBUaGUgcm9vdCBrZXkgaXMgbWFkZSB3aXRoIGFuIGFjY2VzcyBsaXN0IG9mIFNZU1RFTSBhbmQgQWRtaW5pc3RyYXRvcnMgb25seSwgc28gYSB1c2VyIGNhbm5vdCB3cml0ZSBhIGpvdXJuYWwgZW50cnkgb3IgYSBob2xkLgpmdW5jdGlvbiBJbml0aWFsaXplLU9wUmVnaXN0cnkgewogICAgJGZuX2Jhc2UgPSBHZXQtT3BSZWdpc3RyeUJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3Jvb3QgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCdTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyVicsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3Jvb3QpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9ycyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuUmVnaXN0cnlTZWN1cml0eQogICAgICAgICAgICAgICAgJGZuX3JzLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlBBSShBO0NJO0tBOzs7U1kpKEE7Q0k7S0E7OztCQSknKQogICAgICAgICAgICAgICAgJGZuX3Jvb3QgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJ1NPRlRXQVJFXEVhc3lSTU1cSHlwZXJWJywgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleVBlcm1pc3Npb25DaGVja106OlJlYWRXcml0ZVN1YlRyZWUsICRmbl9ycykKICAgICAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICAgICAkZm5fcm9vdCA9ICRmbl9iYXNlLkNyZWF0ZVN1YktleSgnU09GVFdBUkVcRWFzeVJNTVxIeXBlclYnKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSkgeyAkZm5fayA9ICRmbl9yb290LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9yb290LkNsb3NlKCkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsKICAgICRmbl9iYXNlID0gR2V0LU9wUmVnaXN0cnlCYXNlCiAgICB0cnkgewogICAgICAgICRmbl9wYXRoID0gJ1NPRlRXQVJFXEVhc3lSTU1cSHlwZXJWJwogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tT3BLZXkgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkZm5fay5DbG9zZSgpCiAgICByZXR1cm4gJHRydWUKfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fcm9vdCA9IE9wZW4tT3BLZXkgJycgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3Jvb3QpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBIeXBlci1WIGpvdXJuYWwgaXMgbm90IHRoZXJlLicgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fcm9vdC5DcmVhdGVTdWJLZXkoJGZuX1N1Yik7ICRmbl9rLkNsb3NlKCkgfSBmaW5hbGx5IHsgJGZuX3Jvb3QuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gUmVtb3ZlLU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX3Jvb3QgPSBPcGVuLU9wS2V5ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9yb290KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fcm9vdC5EZWxldGVTdWJLZXlUcmVlKCRmbl9TdWIsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX3Jvb3QuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LU9wU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tT3BLZXkgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuIEAoKSB9CiAgICB0cnkgeyByZXR1cm4gQCgkZm5fay5HZXRTdWJLZXlOYW1lcygpKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9rID0gT3Blbi1PcEtleSAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2sgPSBPcGVuLU9wS2V5ICRmbl9TdWIgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBIeXBlci1WIGpvdXJuYWwgaXMgbm90IHRoZXJlLicgfQogICAgdHJ5IHsKICAgICAgICAkZm5fay5TZXRWYWx1ZSgkZm5fTmFtZSwgJGZuX1RleHQsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWYWx1ZUtpbmRdOjpTdHJpbmcpCiAgICAgICAgJGZuX2suRmx1c2goKQogICAgfSBmaW5hbGx5IHsgJGZuX2suQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gUmVhZC1PcEpzb24oW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1PcFZhbHVlICRmbl9TdWIgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QgLW9yIFtzdHJpbmddJGZuX3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRmbl90KSkKfQoKIyAtLS0tIHRoZSBtdXRleGVzIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLU9wSm91cm5hbCBsZXRzIGl0IGdvLgpmdW5jdGlvbiBMb2NrLU9wSm91cm5hbCB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMzAwMDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsKICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBIeXBlci1WIGpvdXJuYWwgb24gdGhpcyBjb21wdXRlciBpcyBidXN5LiBUcnkgYWdhaW4uJwogICAgfQogICAgcmV0dXJuICRmbl9teAp9CmZ1bmN0aW9uIFVubG9jay1PcEpvdXJuYWwoJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CgojIC0tLS0gdGhlIGhvc3QgaG9sZCAoY29udHJhY3Qgc2VjdGlvbiAzKTogd3JpdHRlbiBiZWZvcmUgdGhlIGpvdXJuYWwgZW50cnksIHJlYWQgYnkgdGhlIGhvc3QncyBvd24gY2xvY2sgLS0tLQpmdW5jdGlvbiBOZXctSG9zdEhvbGRPYmplY3QoW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVm0sICRmbl9MaW1pdHMpIHsKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIHN0YXJ0ZWRBdCA9ICRmbl9ub3cKICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ub3cKICAgICAgICBzdGFsbGVkTGltaXRTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdzdGFsbGVkTGltaXRTZWNvbmRzJykgMjg4MDApCiAgICAgICAgY2VpbGluZ1NlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ2NlaWxpbmdTZWNvbmRzJykgNjA0ODAwKQogICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgIHZtID0gJGZuX1ZtCiAgICB9Cn0KZnVuY3Rpb24gV3JpdGUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0hvbGQpIHsKICAgIE5ldy1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKQogICAgU2V0LU9wVmFsdWUgKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0hvbGQgLUNvbXByZXNzKQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkKSB7IFJlbW92ZS1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKSB9CiMgTGl2ZSB3aGVuIGJvdGggYXJlIHRydWUgYnkgdGhlIGhvc3QncyBjbG9jazogdW5kZXIgdGhlIGNlaWxpbmcgc2luY2UgaXQgc3RhcnRlZCwgYW5kIG5vdCBzdGFsbGVkLiBBIGNsb2NrIHRoYXQgd2VudCBiYWNrIGlzIGxpdmUuCiMgQSB2YWx1ZSB0aGF0IGNhbm5vdCBiZSByZWFkIGlzIGxpdmUgdG9vOiBub3QgaG9sZGluZyBpcyB0aGUgb25lIG1pc3Rha2UgdGhhdCBtYXR0ZXJzLgpmdW5jdGlvbiBUZXN0LUhvbGRMaXZlKCRmbl9Ib2xkLCBbZGF0ZXRpbWVdJGZuX05vdykgewogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLnN0YXJ0ZWRBdAogICAgICAgICRmbl9sYXN0ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9zdGFydGVkIC1vciAkbnVsbCAtZXEgJGZuX2xhc3QpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICAkZm5fYWdlID0gKCRmbl9Ob3cgLSAkZm5fc3RhcnRlZCkuVG90YWxTZWNvbmRzCiAgICAgICAgJGZuX2lkbGUgPSAoJGZuX05vdyAtICRmbl9sYXN0KS5Ub3RhbFNlY29uZHMKICAgICAgICByZXR1cm4gKCRmbl9hZ2UgLWx0IFtkb3VibGVdJGZuX0hvbGQuY2VpbGluZ1NlY29uZHMgLWFuZCAkZm5faWRsZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5zdGFsbGVkTGltaXRTZWNvbmRzKQogICAgfSBjYXRjaCB7IHJldHVybiAkdHJ1ZSB9Cn0KIyBFdmVyeSBob2xkIG9uIHRoaXMgY29tcHV0ZXI6IHtvcElkLCBob2xkLCBsaXZlLCBoYXNFbnRyeX0uCmZ1bmN0aW9uIEdldC1Ib3N0SG9sZHMgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgICRmbl9ub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdIb2xkJykpIHsKICAgICAgICAkZm5faG9sZCA9ICRudWxsCiAgICAgICAgJGZuX2xpdmUgPSAkdHJ1ZQogICAgICAgIHRyeSB7ICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5faWQpICdob2xkJyB9IGNhdGNoIHsgJGZuX2hvbGQgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faG9sZCkgeyAkZm5fbGl2ZSA9IFRlc3QtSG9sZExpdmUgJGZuX2hvbGQgJGZuX25vdyB9CiAgICAgICAgJGZuX3Jvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9wSWQgPSAkZm5faWQ7IGhvbGQgPSAkZm5faG9sZDsgbGl2ZSA9ICRmbl9saXZlOyBoYXNFbnRyeSA9IChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5faWQpKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQpmdW5jdGlvbiBUZXN0LUhvc3RIb2xkIHsKICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LUhvc3RIb2xkcykpIHsgaWYgKCRmbl9oLmxpdmUpIHsgcmV0dXJuICR0cnVlIH0gfQogICAgcmV0dXJuICRmYWxzZQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2YgYSBob2xkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBTZXQtSG9zdEhvbGRGaWVsZHMoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0ZpZWxkcykgewogICAgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcKICAgIGlmICgkbnVsbCAtZXEgJGZuX2hvbGQpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgeyBTZXQtUHJvcCAkZm5faG9sZCAoW3N0cmluZ10kZm5faykgJGZuX0ZpZWxkc1skZm5fa10gfQogICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKfQoKIyAtLS0tIHRoZSBqb3VybmFsIGVudHJ5IChjb250cmFjdCBzZWN0aW9uIDEpIC0tLS0KZnVuY3Rpb24gUmVhZC1PcEVudHJ5KFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLU9wSnNvbiAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBXcml0ZXMgdGhlIGVudHJ5OiByZXZpc2lvbiBwbHVzIG9uZSwgdGhlIGJvb3QgdGltZSBhbmQgdGhlIHRpbWUgb2YgdGhlIHdyaXRlLCBmbHVzaGVkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBXcml0ZS1PcEVudHJ5KCRmbl9FKSB7CiAgICBTZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nIChbaW50XSRmbl9FLnJldmlzaW9uICsgMSkKICAgIFNldC1Qcm9wICRmbl9FICdib290VGltZScgKENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkpCiAgICBTZXQtUHJvcCAkZm5fRSAndXBkYXRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAkZm5fdGV4dCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRSAtQ29tcHJlc3MgLURlcHRoIDEyCiAgICBpZiAoJGZuX3RleHQuTGVuZ3RoIC1ndCAyNjIxNDQpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gaXMgdG9vIGxhcmdlLicgfQogICAgU2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJGZuX0Uub3BJZCkgJ2VudHJ5JyAkZm5fdGV4dAogICAgcmV0dXJuICRmbl9FCn0KZnVuY3Rpb24gTmV3LU9wU3RlcE9iamVjdChbaW50XSRmbl9JbmRleCwgJGZuX0RlZikgewogICAgJGZuX29uRmFpbCA9ICdpbnRlcnJ1cHQnCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ29uRmFpbCcpIC1lcSAnZW5kJykgeyAkZm5fb25GYWlsID0gJ2VuZCcgfQogICAgJGZuX3JvbGxiYWNrID0gJG51bGwKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSAtbmUgJycpIHsgJGZuX3JvbGxiYWNrID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGluZGV4ID0gJGZuX0luZGV4CiAgICAgICAgbmFtZSA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICduYW1lJykKICAgICAgICB0aXRsZSA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICd0aXRsZScpCiAgICAgICAgc3RhdGUgPSAncGVuZGluZycKICAgICAgICB3cml0aW5nID0gKChHZXQtRmllbGQgJGZuX0RlZiAnd3JpdGluZycpIC1lcSAkdHJ1ZSkKICAgICAgICBhdG9taWMgPSAoKEdldC1GaWVsZCAkZm5fRGVmICdhdG9taWMnKSAtZXEgJHRydWUpCiAgICAgICAgb25GYWlsID0gJGZuX29uRmFpbAogICAgICAgIHJvbGxiYWNrID0gJGZuX3JvbGxiYWNrCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIGpvYktpbmQgPSAkbnVsbAogICAgICAgIHN0YXJ0aW5nQXQgPSAkbnVsbAogICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICBwcm9ncmVzcyA9ICRudWxsCiAgICAgICAgam9iID0gJG51bGwKICAgICAgICB3b3JrID0gJG51bGwKICAgICAgICBhdHRlbXB0ID0gMQogICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICBvdXRwdXRzID0gQCgpCiAgICB9Cn0KIyBDcmVhdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSBmb3Igb25lIG9wZXJhdGlvbiwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguIHtjcmVhdGVkLCBlbnRyeX06IGNyZWF0ZWQgaXMgZmFsc2Ugd2hlbiB0aGUKIyBvcGVyYXRpb24gSUQgaXMgYWxyZWFkeSB0aGVyZSAoYW4gZW50cnkgb3IgYSB0b21ic3RvbmUpLCBhbmQgbm90aGluZyBpcyBjaGFuZ2VkIHRoZW4uICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2YKIyB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja307ICRmbl9MaW1pdHMgaXMgdGhlIHNlcnZlcidzIF9ob2xkICh7c3RhbGxlZExpbWl0U2Vjb25kcywgY2VpbGluZ1NlY29uZHN9KSBvciAkbnVsbC4KZnVuY3Rpb24gTmV3LU9wSm91cm5hbChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TdGVwc1NoYSwgW3N0cmluZ10kZm5fUnVuU2hhLCAkZm5fTGltaXRzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCkgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgaWYgKChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkpIC1vciAoVGVzdC1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRmbl9PcElkKSkpIHsKICAgICAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJGZhbHNlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgICAgICB9CiAgICAgICAgJGZuX2hvbGQgPSBOZXctSG9zdEhvbGRPYmplY3QgJGZuX0tpbmQgJGZuX1ZtTmFtZSAkZm5fTGltaXRzCiAgICAgICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKICAgICAgICAkZm5fbGlzdCA9IEAoKQogICAgICAgICRmbl9pID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX1N0ZXBzKSkgeyAkZm5fbGlzdCArPSAoTmV3LU9wU3RlcE9iamVjdCAkZm5faSAkZm5fZCk7ICRmbl9pKysgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9lID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBydW5uZXJKb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHZtSWQgPSAkKGlmICgkZm5fVm1JZCAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtSWQgfSkKICAgICAgICAgICAgdm1OYW1lID0gJChpZiAoJGZuX1ZtTmFtZSAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtTmFtZSB9KQogICAgICAgICAgICBob3N0TmFtZSA9IFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lCiAgICAgICAgICAgIHBhcnRzID0gQCgkZm5fUGFydHMpCiAgICAgICAgICAgIHBhcmFtcyA9ICRmbl9QYXJhbXMKICAgICAgICAgICAgc3RhdGUgPSAnc3RhcnRpbmcnCiAgICAgICAgICAgIGRpcmVjdGlvbiA9ICdmb3J3YXJkJwogICAgICAgICAgICBzYWZlU3RhdGUgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICgkZm5fS2luZCArICcuc3RhcnQnKTsgdGV4dCA9ICRmbl9TYWZlVGV4dCB9CiAgICAgICAgICAgIGVwb2NoID0gMQogICAgICAgICAgICByZXZpc2lvbiA9IDAKICAgICAgICAgICAgYm9vdFRpbWUgPSAkbnVsbAogICAgICAgICAgICBzdGVwc1NoYSA9ICRmbl9TdGVwc1NoYQogICAgICAgICAgICBodnJ1blNoYSA9ICRmbl9SdW5TaGEKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBhY2tBdCA9ICRudWxsCiAgICAgICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHVwZGF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5faG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICAgICAgc3RlcHMgPSBAKCRmbl9saXN0KQogICAgICAgICAgICBvdXRwdXRzID0gQCgpCiAgICAgICAgICAgIGNsb3NlZEJ5ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICBydW5uZXIgPSAkbnVsbAogICAgICAgIH0KICAgICAgICBOZXctT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fZQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICR0cnVlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KfQojIENoYW5nZXMgZmllbGRzIG9mIG9uZSBzdGVwIChhIGhhc2h0YWJsZSBvZiBuYW1lIGFuZCB2YWx1ZSkuIEEgY2hhbmdlIG9mIHBlcmNlbnQsIHByb2dyZXNzIG9yIHN0YXRlIGlzIHByb2dyZXNzOiB0aGUgZW50cnkncyBsYXN0CiMgcHJvZ3Jlc3MgdGltZSBtb3ZlcywgYW5kIHRoZSBjYWxsZXIgdGhlbiBtb3ZlcyB0aGUgaG9sZCdzIChTYXZlLU9wRW50cnkgZG9lcyBib3RoKS4KZnVuY3Rpb24gU2V0LU9wU3RlcCgkZm5fRSwgW2ludF0kZm5fSW5kZXgsICRmbl9GaWVsZHMpIHsKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX0luZGV4XQogICAgJGZuX3Byb2dyZXNzID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX2sKICAgICAgICAjIEEgam9iJ3Mgb3duIHBlcmNlbnRhZ2UgY2FuIGZhbGwgYmV0d2VlbiB0d28gcmVhZHMgKDIwLCA3NiwgNDAgd2FzIHNlZW4gb24gYSBzYXZlKTsgYSBzdGVwJ3MgbmV2ZXIgZG9lcyB3aGlsZSBpdCBydW5zLiBBIGNoYW5nZQogICAgICAgICMgdGhhdCBhbHNvIHNldHMgdGhlIHN0ZXAncyBzdGF0ZSAoYSBzdGFydCwgYSByZXN0YXJ0IG9mIHRoZSBzdGVwKSBtYXkgc2V0IGFueSB2YWx1ZS4KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtYW5kIEAoJGZuX0ZpZWxkcy5LZXlzKSAtbm90Y29udGFpbnMgJ3N0YXRlJykgewogICAgICAgICAgICAkZm5fb2xkID0gR2V0LVByb3AgJGZuX3MgJ3BlcmNlbnQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCAtYW5kIFtpbnRdJGZuX0ZpZWxkc1skZm5fa10gLWx0IFtpbnRdJGZuX29sZCkgeyBjb250aW51ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1vciAkZm5fbmFtZSAtZXEgJ3Byb2dyZXNzJyAtb3IgJGZuX25hbWUgLWVxICdzdGF0ZScpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKEdldC1Qcm9wICRmbl9zICRmbl9uYW1lKSAtQ29tcHJlc3MgLURlcHRoIDQpIC1uZSAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9GaWVsZHNbJGZuX2tdIC1Db21wcmVzcyAtRGVwdGggNCkpIHsgJGZuX3Byb2dyZXNzID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSAkZm5fRmllbGRzWyRmbl9rXQogICAgfQogICAgaWYgKCRmbl9wcm9ncmVzcykgeyBTZXQtUHJvcCAkZm5fRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkgfQogICAgcmV0dXJuICRmbl9wcm9ncmVzcwp9CiMgQW4gb3V0cHV0IGlzIHdyaXR0ZW4gYmVmb3JlIHRoZSBzdGVwIHRoYXQgbWFrZXMgaXQgcnVucyAoc3RhdGUgcGxhbm5lZCkgYW5kIHNldCB0byBleGlzdHMgb25jZSB0aGUgZWZmZWN0IGlzIHNlZW4uCmZ1bmN0aW9uIEFkZC1PcE91dHB1dCgkZm5fRSwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVmFsdWUsIFtpbnRdJGZuX1N0ZXAsIFtib29sXSRmbl9DYW5kaWRhdGUsICRmbl9TaXplKSB7CiAgICAkZm5faW5kZXggPSBAKCRmbl9FLm91dHB1dHMpLkNvdW50CiAgICAkZm5fbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBpbmRleCA9ICRmbl9pbmRleDsga2luZCA9ICRmbl9LaW5kOyB2YWx1ZSA9ICRmbl9WYWx1ZTsgc3RlcCA9ICRmbl9TdGVwOyBzdGF0ZSA9ICdwbGFubmVkJzsgbGVmdG92ZXJDYW5kaWRhdGUgPSAkZm5fQ2FuZGlkYXRlOyBzaXplID0gJGZuX1NpemUgfQogICAgU2V0LVByb3AgJGZuX0UgJ291dHB1dHMnIEAoQCgkZm5fRS5vdXRwdXRzKSArICRmbl9vKQogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fU3RlcF0KICAgIFNldC1Qcm9wICRmbl9zICdvdXRwdXRzJyBAKEAoJGZuX3Mub3V0cHV0cykgKyAkZm5faW5kZXgpCiAgICByZXR1cm4gJGZuX2luZGV4Cn0KIyBXcml0ZXMgdGhlIGVudHJ5IHVuZGVyIHRoZSBtdXRleCBhbmQsIHdoZW4gcHJvZ3Jlc3Mgd2FzIG1hZGUsIG1vdmVzIHRoZSBob2xkJ3MgcHJvZ3Jlc3MgdGltZSB0byB0aGUgZW50cnkncy4gUmV0dXJucyB0aGUgZW50cnkuCmZ1bmN0aW9uIFNhdmUtT3BFbnRyeSgkZm5fRSwgW2Jvb2xdJGZuX1Byb2dyZXNzKSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX0UKICAgICAgICBpZiAoJGZuX1Byb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJGZuX0Uub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRmbl9FLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl9FCn0KZnVuY3Rpb24gTmV3LU9wVG9tYnN0b25lKCRmbl9FKSB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgICAgIGtpbmQgPSBbc3RyaW5nXSRmbl9FLmtpbmQKICAgICAgICBhY3Rpb24gPSBbc3RyaW5nXSRmbl9FLmFjdGlvbgogICAgICAgIHZtSWQgPSAkZm5fRS52bUlkCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXSRmbl9FLnN0YXRlCiAgICAgICAgZW5kZWRBdCA9ICRmbl9FLmVuZGVkQXQKICAgICAgICBlcG9jaCA9IFtpbnRdJGZuX0UuZXBvY2gKICAgICAgICB0b21ic3RvbmVkQXQgPSAoR2V0LU5vd1RleHQpCiAgICB9Cn0KCiMgLS0tLSBpcyBhIHJlc3RhcnQgb3Igc2h1dGRvd24gY291bnRpbmcgZG93biBvbiB0aGlzIGNvbXB1dGVyIChldmVudCAxMDc0IHNpbmNlIHRoZSBsYXN0IGJvb3QpIC0tLS0KZnVuY3Rpb24gVGVzdC1SZXN0YXJ0UGVuZGluZyB7CiAgICB0cnkgewogICAgICAgICRmbl9ib290ID0gR2V0LUhvc3RCb290VGltZQogICAgICAgICRmbl9ldiA9IEAoR2V0LVdpbkV2ZW50IC1GaWx0ZXJIYXNodGFibGUgQHsgTG9nTmFtZSA9ICdTeXN0ZW0nOyBJZCA9IDEwNzQ7IFN0YXJ0VGltZSA9ICRmbl9ib290IH0gLU1heEV2ZW50cyAxIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgICAgIGlmICgkZm5fZXYuQ291bnQgLWVxIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgIyBXaW5kb3dzIGtlZXBzIG5vIGFib3J0IGV2ZW50IHRoYXQgaXMga25vd24gYnkgbnVtYmVyIGhlcmUsIHNvIGEgcmVxdWVzdCBvZiB0aGUgbGFzdCAxMCBtaW51dGVzIGNvdW50cyBhcyBjb3VudGluZyBkb3duLgogICAgICAgIHJldHVybiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9ldlswXS5UaW1lQ3JlYXRlZC5Ub1VuaXZlcnNhbFRpbWUoKSkuVG90YWxNaW51dGVzIC1sdCAxMCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQoKIyAtLS0tIGpvYnM6IGV2ZXJ5IFZNTVMgam9iIGNsYXNzIGlzIHJlYWQgdGhyb3VnaCBDSU1fQ29uY3JldGVKb2IgKE1zdm1fQ29uY3JldGVKb2IsIE1zdm1fU3RvcmFnZUpvYiwgTXN2bV9NaWdyYXRpb25Kb2IgYW5kIHRoZSByZXN0KSAtLS0tCmZ1bmN0aW9uIENvbnZlcnRUby1Kb2JTdGF0ZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMiB7IHJldHVybiAnbmV3JyB9CiAgICAgICAgMyB7IHJldHVybiAnc3RhcnRpbmcnIH0KICAgICAgICA0IHsgcmV0dXJuICdydW5uaW5nJyB9CiAgICAgICAgNSB7IHJldHVybiAnc3VzcGVuZGVkJyB9CiAgICAgICAgNiB7IHJldHVybiAnc2h1dHRpbmdfZG93bicgfQogICAgICAgIDcgeyByZXR1cm4gJ2NvbXBsZXRlZCcgfQogICAgICAgIDggeyByZXR1cm4gJ3Rlcm1pbmF0ZWQnIH0KICAgICAgICA5IHsgcmV0dXJuICdraWxsZWQnIH0KICAgICAgICAxMCB7IHJldHVybiAnZXhjZXB0aW9uJyB9CiAgICAgICAgMTEgeyByZXR1cm4gJ3NlcnZpY2UnIH0KICAgIH0KICAgIHJldHVybiAndW5rbm93bicKfQojIFdpbmRvd3MgcmVtb3ZlcyBhIGZpbmlzaGVkIGpvYiBhYm91dCBmaXZlIG1pbnV0ZXMgYWZ0ZXIgaXQgZW5kcyAoVGltZUJlZm9yZVJlbW92YWwgaXMgMDA6MDU6MDAgb24gZXZlcnkgam9iIHNlZW4pLCBzbyB0aGUgaG91cgojIGtlcHQgaGVyZSBpcyBvbmx5IGEgY2VpbGluZzogbm90aGluZyBvbGRlciB0aGFuIHRoYXQgaXMgZXZlciB0aGVyZS4gQSBmaW5pc2hlZCBvcGVyYXRpb24ncyBqb2JzIGFyZSBpbiBpdHMgam91cm5hbCByZWNvcmQuCmZ1bmN0aW9uIEdldC1Kb2JSb3dzIHsKICAgICRmbl9jdXRvZmYgPSAoR2V0LURhdGUpLkFkZEhvdXJzKC0xKQogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fc3RhdGUgPSBDb252ZXJ0VG8tSm9iU3RhdGUgKFtpbnRdJGZuX2ouSm9iU3RhdGUpCiAgICAgICAgJGZuX2NoYW5nZWQgPSAkZm5fai5UaW1lT2ZMYXN0U3RhdGVDaGFuZ2UKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9jaGFuZ2VkKSB7ICRmbl9jaGFuZ2VkID0gJGZuX2ouU3RhcnRUaW1lIH0KICAgICAgICAkZm5fZW5kZWQgPSAoJGZuX3N0YXRlIC1uZSAnbmV3JyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N0YXJ0aW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3J1bm5pbmcnIC1hbmQgJGZuX3N0YXRlIC1uZSAnc3VzcGVuZGVkJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3NodXR0aW5nX2Rvd24nKQogICAgICAgIGlmICgkZm5fZW5kZWQgLWFuZCAoJG51bGwgLWVxICRmbl9jaGFuZ2VkIC1vciAoW2RhdGV0aW1lXSRmbl9jaGFuZ2VkKSAtbHQgJGZuX2N1dG9mZikpIHsgY29udGludWUgfQogICAgICAgICRmbl92bUlkID0gJycKICAgICAgICAkZm5fdm1OYW1lID0gJycKICAgICAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9qIC1Bc3NvY2lhdGlvbiBNc3ZtX0FmZmVjdGVkSm9iRWxlbWVudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nIC1hbmQgW2d1aWRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9hLk5hbWUsIFtyZWZdJGZuX2cpKSB7CiAgICAgICAgICAgICAgICAkZm5fdm1JZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAgICAgICAgICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9hLkVsZW1lbnROYW1lCiAgICAgICAgICAgICAgICBicmVhawogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRmbl9zdGFydGVkID0gJGZuX2ouU3RhcnRUaW1lCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCkgeyAkZm5fc3RhcnRlZCA9ICRmbl9qLlRpbWVTdWJtaXR0ZWQgfQogICAgICAgICRmbl9yb3dzICs9IFtvcmRlcmVkXUB7CiAgICAgICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgaW5zdGFuY2VJZCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICAgICB0eXBlID0gW3N0cmluZ10kZm5fai5FbGVtZW50TmFtZQogICAgICAgICAgICB0eXBlQ29kZSA9IFtpbnRdJGZuX2ouSm9iVHlwZQogICAgICAgICAgICB2bUlkID0gJGZuX3ZtSWQKICAgICAgICAgICAgdm1OYW1lID0gJGZuX3ZtTmFtZQogICAgICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICAgICAgc3RhdGUgPSAkZm5fc3RhdGUKICAgICAgICAgICAgc3RhcnRlZCA9IEdldC1VdGNUZXh0ICRmbl9zdGFydGVkCiAgICAgICAgICAgIGVycm9yQ29kZSA9IFtpbnRdJGZuX2ouRXJyb3JDb2RlCiAgICAgICAgICAgIG1lc3NhZ2UgPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQojIE9uZSBqb2IgYnkgaXRzIEluc3RhbmNlSUQgKGFueSBjYXNlKSwgdGhyb3VnaCB0aGUgYmFzZSBjbGFzczsgJG51bGwgd2hlbiB0aGVyZSBpcyBub25lLgpmdW5jdGlvbiBHZXQtSm9iQnlJZChbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgaWYgKCRmbl9Kb2JJZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRCkuRXF1YWxzKCRmbl9Kb2JJZCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICRmbl9qIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgV2hhdCB0aGUgam91cm5hbCBrZWVwcyBvZiBhIGpvYiByZWFkIGJ5IElEOiB7Zm91bmQsIGpvYlN0YXRlLCBwZXJjZW50LCBlcnJvckNvZGUsIGVycm9yRGVzY3JpcHRpb24sIHJlYWRBdH0uCmZ1bmN0aW9uIFJlYWQtSm9iSW5mbyhbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgJGZuX2ogPSBHZXQtSm9iQnlJZCAkZm5fSm9iSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2opIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGZvdW5kID0gJHRydWUKICAgICAgICBqb2JTdGF0ZSA9IFtpbnRdJGZuX2ouSm9iU3RhdGUKICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgIGVycm9yRGVzY3JpcHRpb24gPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICByZWFkQXQgPSAoR2V0LU5vd1RleHQpCiAgICB9Cn0KIyBBIGpvYiB0aGF0IGlzIHN0aWxsIGdvaW5nOiBuZXcsIHN0YXJ0aW5nLCBydW5uaW5nLCBzdXNwZW5kZWQgb3Igc2h1dHRpbmcgZG93bi4KZnVuY3Rpb24gVGVzdC1Kb2JBY3RpdmUoW2ludF0kZm5fU3RhdGUpIHsgcmV0dXJuICgkZm5fU3RhdGUgLWdlIDIgLWFuZCAkZm5fU3RhdGUgLWxlIDYpIH0KCiMgLS0tLSB3aG8gdXNlcyB3aGljaCBmaWxlLCBhbmQgdGhlIG9ubHkgZnVuY3Rpb25zIHRoYXQgZGVsZXRlIG9uZSAoQURSLTAwOTkgc2VjdGlvbiAxYi43KSAtLS0tCiMgVHJ1ZSB3aGVuIHRoZSBwYXRoLCBvciBhbnkgZm9sZGVyIGFib3ZlIGl0IHRoYXQgZXhpc3RzLCBpcyBhIGxpbms6IGEgbW91bnQgcG9pbnQsIGEganVuY3Rpb24sIGEgc3ltYm9saWMgbGluay4gRXZlcnkgY2x1c3RlciBzaGFyZWQKIyB2b2x1bWUgaXMgb25lIChDOlxDbHVzdGVyU3RvcmFnZVxWb2x1bWVOKSwgc28gbm90aGluZyBpcyBkZWxldGVkIHRoZXJlLgpmdW5jdGlvbiBUZXN0LVJlcGFyc2VVbmRlcihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICAkZm5fcGFydHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3BhcnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9wYXJ0cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQWRkLVVzZWRQYXRoKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fRnUuUm9vdHMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX0Z1LlJvb3RzWyRmbl9rZXldID0gW3BzY3VzdG9tb2JqZWN0XUB7IHBhdGggPSAkZm5fUGF0aDsga2luZCA9ICRmbl9LaW5kOyBvd25lciA9ICRmbl9Pd25lciB9IH0KfQojIEV2ZXJ5IGZvbGRlciBhbmQgZmlsZSB0aGF0IGEgcmVnaXN0ZXJlZCBvciBwbGFubmVkIFZNLCBvciBvbmUgb2YgaXRzIGNoZWNrcG9pbnRzLCB1c2VzLCBhbmQgdGhlIElEcyBvZiB0aG9zZSBWTXMgYW5kCiMgY2hlY2twb2ludHM6IHtSb290cywgSWRzLCBEaXNrfS4gRGlzayBpcyBHZXQtRGlza1VzZSAoZXZlcnkgY2hhaW4sIERWRCBhbmQgdGhlIHBhcmVudHMgdW5hdHRhY2hlZCBkaXNrcyBuYW1lKS4KZnVuY3Rpb24gR2V0LVZtRmlsZVVzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl9mdSA9IEB7IFJvb3RzID0gQHt9OyBJZHMgPSBAe307IERpc2sgPSAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgJGZuX2Z1Lklkc1skZm5faWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3ZtICRmbl9uKSAndm0nICRmbl9pZCB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9mdS5JZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCldID0gJHRydWUKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zICRmbl9uKSAnY2hlY2twb2ludCcgJGZuX2lkIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fcGNzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9wbGFuSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3Bjcy5OYW1lCiAgICAgICAgJGZuX2Z1Lklkc1skZm5fcGxhbklkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX3NldCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9wY3MgLUFzc29jaWF0aW9uIE1zdm1fU2V0dGluZ3NEZWZpbmVTdGF0ZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnQ29uZmlndXJhdGlvbkRhdGFSb290JywgJ1NuYXBzaG90RGF0YVJvb3QnLCAnU3dhcEZpbGVEYXRhUm9vdCcsICdMb2dEYXRhUm9vdCcsICdDb25maWd1cmF0aW9uRmlsZScsICdSZWNvdmVyeUZpbGUnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fc2V0ICRmbl9uKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3NldCAtQXNzb2NpYXRpb24gTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGFDb21wb25lbnQgLVJlc3VsdENsYXNzTmFtZSBNc3ZtX1N0b3JhZ2VBbGxvY2F0aW9uU2V0dGluZ0RhdGEgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5faHIgaW4gQCgkZm5fZC5Ib3N0UmVzb3VyY2UpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKFtzdHJpbmddJGZuX2hyKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZnUuRGlzayA9IEdldC1EaXNrVXNlICRmbl9Gb2xkZXJzCiAgICByZXR1cm4gJGZuX2Z1Cn0KIyAnaW5fdXNlJyBvciAndmhkX2lzX3BhcmVudCcgd2hlbiBhIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gdXNlcyB0aGUgcGF0aCBvciBhbnl0aGluZyB1bmRlciBpdDsgJycgd2hlbiBub25lIGRvZXMuCmZ1bmN0aW9uIEdldC1Vc2VSZWFzb24oJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuRGlzay5GaWxlcy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fdSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzWyRmbl9rZXldKSkgewogICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ3BhcmVudCcgLW9yIFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ2NoaWxkJykgeyByZXR1cm4gJ3ZoZF9pc19wYXJlbnQnIH0KICAgICAgICAgICAgfQogICAgICAgICAgICByZXR1cm4gJ2luX3VzZScKICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIEFub3RoZXIgaG9zdCdzIFZNIGNvdWxkIHVzZSBhIGZvbGRlciBvdmVyIFNNQiwgb3IgaGF2ZSBvbmUgb2YgaXRzIGZpbGVzIG9wZW46IGEgbm9uLXNwZWNpYWwgc2hhcmUgb3ZlciBvciB1bmRlciB0aGUgcGF0aCwgb3IgYW4KIyBvcGVuIGZpbGUgdW5kZXIgaXQsIHJlZnVzZXMuIEEgc2VydmVyIHRoYXQgY2Fubm90IGJlIGFza2VkIHdoaWxlIGl0IHJ1bnMgcmVmdXNlcyBhcyB3ZWxsLgpmdW5jdGlvbiBHZXQtU21iQmxvY2soW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgTGFubWFuU2VydmVyIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgcmV0dXJuICcnIH0KICAgIHRyeSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtU21iU2hhcmUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgkZm5fcy5TcGVjaWFsIC1lcSAkdHJ1ZSkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9zcCA9IChbc3RyaW5nXSRmbl9zLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9zcCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9zcCAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fc3AgKyAnXCcpIC1vciAkZm5fc3AuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl9zaGFyZWRfZm9sZGVyJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LVNtYk9wZW5GaWxlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICAkZm5fZnAgPSAoW3N0cmluZ10kZm5fZi5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fZnAgLWVxICRmbl9jIC1vciAkZm5fZnAuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICAgICAgfQogICAgfSBjYXRjaCB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyBhcyBhIHNldCBvZiA4LWNoYXJhY3RlciBsb3dlci1jYXNlIGhleCBwcmVmaXhlcyBvZiBWTSBJRHMuIFRoZSBzZXJ2ZXIgc2VuZHMgb25lIHRleHQgb2YgcHJlZml4ZXMgd2l0aCBubwojIHNlcGFyYXRvciAodGhlIGJvdW5kIG9uIGEgam9iJ3MgcGFyYW1ldGVycyBob2xkcyBhYm91dCAxLDYwMCBvZiB0aGVtLCBub3QgNDAwIGZ1bGwgSURzKTsgYW4gYXJyYXkgb2YgcHJlZml4ZXMgb3Igb2YgZnVsbCBJRHMgaXMgcmVhZAojIHRoZSBzYW1lIHdheS4gQSBmaWxlIHdob3NlIG5hbWUgc3RhcnRzIHdpdGggYSBsaXN0ZWQgcHJlZml4IGlzIGtlcHQsIHNvIGEgY29sbGlzaW9uIG9ubHkga2VlcHMgYSBmaWxlIHRoYXQgY291bGQgaGF2ZSBiZWVuIGRlbGV0ZWQuCiMgJG51bGwgc3RheXMgJG51bGwgKHRoZSBzZXJ2ZXIgc2VudCBub25lKTsgYW55dGhpbmcgdGhhdCBpcyBub3QgaGV4IGlzIHJlZnVzZWQsIG5ldmVyIHJlYWQgYXMgYW4gZW1wdHkgbGlzdC4KZnVuY3Rpb24gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQoJGZuX0lkcykgewogICAgaWYgKCRudWxsIC1lcSAkZm5fSWRzKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2V0ID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuR2VuZXJpYy5MaXN0W3N0cmluZ10KICAgIGZvcmVhY2ggKCRmbl9lIGluIEAoJGZuX0lkcykpIHsKICAgICAgICAkZm5fdCA9IChbc3RyaW5nXSRmbl9lKS5UcmltKCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgaWYgKCRmbl90IC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1tYXRjaCAnXlswLTlhLWZdezh9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezEyfSQnKSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygwLCA4KSk7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW5vdG1hdGNoICdeWzAtOWEtZl0rJCcgLW9yICgkZm5fdC5MZW5ndGggJSA4KSAtbmUgMCkgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIGxpc3Qgb2YgdmlydHVhbCBtYWNoaW5lcyB0aGUgc2VydmVyIHNlbnQgaXMgbm90IHZhbGlkLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3QuTGVuZ3RoOyAkZm5faSArPSA4KSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygkZm5faSwgOCkpIH0KICAgIH0KICAgIHJldHVybiAsKCRmbl9zZXQuVG9BcnJheSgpKQp9CmZ1bmN0aW9uIE5ldy1GaWxlVmVyZGljdChbYm9vbF0kZm5fT2ssIFtzdHJpbmddJGZuX1JlYXNvbikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX09rOyByZWFzb24gPSAkZm5fUmVhc29uIH0gfQojIFdoZXRoZXIgb25lIGZpbGUgbWF5IGJlIGRlbGV0ZWQsIGFuZCB3aHkgbm90LiAkZm5fUmVnaXN0ZXJlZElkcyBpcyB0aGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyAoJG51bGwgd2hlbiBpdCBkaWQgbm90IHNlbmQgb25lOgojIHRoZSBmaWxlcyBuYW1lZCBieSBhIEdVSUQgYXJlIHRoZW4gcmVmdXNlZCkuIFRoZSB1c2UgaXMgcmVhZCBhZ2FpbiBoZXJlLCBhdCB0aGUgbW9tZW50IG9mIGFza2luZy4KZnVuY3Rpb24gR2V0LUZpbGVWZXJkaWN0KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX1BhdGgpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdjc3ZfZGVsZXRlX3JlZnVzZWQnKSB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmbl9QYXRoICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdwYXRoX3JlZnVzZWQnKSB9CiAgICAkZm5fZXh0ID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRmbl9QYXRoKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9ieUd1aWQgPSBAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nKSAtY29udGFpbnMgJGZuX2V4dAogICAgaWYgKC1ub3QgJGZuX2J5R3VpZCAtYW5kIEAoJy52aGQnLCAnLnZoZHgnLCAnLmF2aGQnLCAnLmF2aGR4JywgJy5pc28nKSAtbm90Y29udGFpbnMgJGZuX2V4dCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAjIHRoZSBmaWxlJ3Mgb3duIGZvbGRlciBpcyByZWFkIHRvbzogYSBjaGlsZCBkaXNrIG5leHQgdG8gaXRzIHBhcmVudCBpcyB0aGUgdXN1YWwgY2FzZSwgYW5kIGl0IG1heSBiZSBhdHRhY2hlZCBub3doZXJlCiAgICAkZm5fZnUgPSBHZXQtVm1GaWxlVXNlIEAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fUGF0aCkpCiAgICAkZm5fdXNlID0gR2V0LVVzZVJlYXNvbiAkZm5fZnUgJGZuX1BhdGgKICAgIGlmICgkZm5fdXNlIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3VzZSkgfQogICAgaWYgKCRmbl9ieUd1aWQpIHsKICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9SZWdpc3RlcmVkSWRzIC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRmbl9QYXRoKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgICAgICRmbl9pZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAkZm5fc2V0ID0gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQgJGZuX1JlZ2lzdGVyZWRJZHMKICAgICAgICBpZiAoJGZuX2Z1Lklkcy5Db250YWluc0tleSgkZm5faWQpIC1vciBAKCRmbl9zZXQpIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAodGhlIHJ1bm5lcidzCiMgZmlsZXMsIGFuZCB0aGUgZm9sZGVyIGl0c2VsZiBvbmNlIGl0IGlzIGVtcHR5LCBhbmQgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtT3duRmlsZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGlyID0gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICdFYXN5Uk1NXEh5cGVyVicpLlRyaW1FbmQoJ1wnKQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSAtb3IgKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9kaXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9mdWxsLCAkZmFsc2UpCiAgICAgICAgICAgICMgdGhlIGZvbGRlciBhYm92ZSBpdCwgbWFkZSBmb3IgdGhlIHJ1bm5lciwgZ29lcyB0b28gd2hlbiBub3RoaW5nIGVsc2UgKHRoZSBhZ2VudCdzIGZpbGVzKSBpcyBpbiBpdAogICAgICAgICAgICAkZm5fdXAgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2Z1bGwKICAgICAgICAgICAgdHJ5IHsgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3VwIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX3VwLCAkZmFsc2UpIH0gfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICByZXR1cm4gJHRydWUKICAgICAgICB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2l0ZW0uUFNJc0NvbnRhaW5lcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX2Z1bGwpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRoZSB3aG9sZSBqb3VybmFsIGtleSwgd2hlbiBub3RoaW5nIGlzIGxlZnQgdG8ga2VlcCAodGhlIHVuaW5zdGFsbCBydWxlKTogbmV2ZXIgd2hpbGUgYW55IGVudHJ5IGlzIG9wZW4uCmZ1bmN0aW9uIFJlbW92ZS1PcFJlZ2lzdHJ5IHsKICAgICRmbl9iYXNlID0gR2V0LU9wUmVnaXN0cnlCYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyVicsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KCiMgLS0tLSB0aGUgcnVubmVyJ3MgZm9sZGVyLCBmaWxlcyBhbmQgdGFzayAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSkgJ0Vhc3lSTU1cSHlwZXJWJykgfQpmdW5jdGlvbiBHZXQtUnVubmVyQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KZnVuY3Rpb24gR2V0LVJ1bm5lclRhc2tOYW1lIHsgcmV0dXJuICdFYXN5Uk1NIEh5cGVyLVYgcnVubmVyJyB9CiMgJ29rJywgJ21pc3NpbmcnLCBvciAnYWNsJyAoYW4gb3duZXIgb3RoZXIgdGhhbiBTWVNURU0gb3IgQWRtaW5pc3RyYXRvcnMsIG9yIGFueSBvdGhlciBhY2Nlc3MgbGlzdDogbmV2ZXIgcmVwYWlyZWQgYnkgaXRzZWxmKS4KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsKICAgICRmbl9mID0gR2V0LVJ1bm5lckZvbGRlcgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2YgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuICdtaXNzaW5nJyB9CiAgICAkZm5fYWNsID0gR2V0LUFjbCAtTGl0ZXJhbFBhdGggJGZuX2YKICAgICRmbl9vd25lciA9ICRmbl9hY2wuR2V0T3duZXIoW1N5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyXSkuVmFsdWUKICAgIGlmICgkZm5fb3duZXIgLW5lICdTLTEtNS0xOCcgLWFuZCAkZm5fb3duZXIgLW5lICdTLTEtNS0zMi01NDQnKSB7IHJldHVybiAnYWNsJyB9CiAgICAjIFdpbmRvd3MgYWRkcyB0aGUgYXV0by1pbmhlcml0ZWQgZmxhZyAoQUkpIHdoZW5ldmVyIGFuIGFkbWluaXN0cmF0b3IgZWRpdHMgYSBwcm90ZWN0ZWQgbGlzdDsgd2hvIGhhcyBhY2Nlc3MgZG9lcyBub3QgY2hhbmdlCiAgICBpZiAoKCRmbl9hY2wuR2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0FjY2VzcycpIC1yZXBsYWNlICdeRDpQQUknLCAnRDpQJykgLW5lIChHZXQtUnVubmVyQWNsVGV4dCkpIHsgcmV0dXJuICdhY2wnIH0KICAgIHJldHVybiAnb2snCn0KZnVuY3Rpb24gTmV3LVJ1bm5lckZvbGRlciB7CiAgICAkZm5fZiA9IEdldC1SdW5uZXJGb2xkZXIKICAgICRmbl9wYXJlbnQgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2YKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXJlbnQgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgJG51bGwgPSBOZXctSXRlbSAtSXRlbVR5cGUgRGlyZWN0b3J5IC1QYXRoICRmbl9wYXJlbnQgfQogICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuRGlyZWN0b3J5U2VjdXJpdHkKICAgICRmbl9zZWMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oKEdldC1SdW5uZXJBY2xUZXh0KSkKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2YsICRmbl9zZWMpCn0KZnVuY3Rpb24gV3JpdGUtUnVubmVyRmlsZShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fTmFtZQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhdGggLVBhdGhUeXBlIExlYWYpIHsKICAgICAgICAkZm5fbm93ID0gR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9wYXRoLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKQogICAgICAgIGlmICgkZm5fbm93IC1lcSAkZm5fU2hhKSB7IHJldHVybiB9CiAgICB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpXcml0ZUFsbFRleHQoJGZuX3BhdGgsICRmbl9UZXh0LCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCn0KIyBUaGUgdGFzaydzIHdob2xlIGFjdGlvbjogYSBmaXhlZCB0ZXh0LCB3cml0dGVuIGhlcmUgYW5kIG5vd2hlcmUgZWxzZS4gQmVmb3JlIGl0IHJ1bnMgdGhlIGZpbGUgaXQgY2hlY2tzIHRoZSBmb2xkZXIncyBvd25lciBhbmQKIyBhY2Nlc3MgbGlzdCBhbmQgdGhlIGZpbGUncyBTSEEtMjU2LCByZWFkaW5nIHRoZSBieXRlcyBvbmNlIGFuZCBydW5uaW5nIHRob3NlIGJ5dGVzOyBpdCBlbmRzIHdpdGggZXhpdCBjb2RlIDkgb24gYW55IGRpZmZlcmVuY2UuCiMgUHJlZml4IGlzIFBvd2VyU2hlbGwgdGV4dCB0aGF0IHNldHMgdmFyaWFibGVzIGZvciB0aGUgcnVubmVyIGZpcnN0IChhIHdvcmsgdGFzayBuYW1lcyBpdHMgb3BlcmF0aW9uIGFuZCBzdGVwKS4KZnVuY3Rpb24gR2V0LVJ1bm5lckNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCkgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggJGZuX0ZvbGRlciAoJ2h2cnVuLScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykKICAgICMgV3JpdHRlbiB3aXRoIH4gZm9yIHRoZSBkb2xsYXIgc2lnbjogZ2VuLnNoIHJlbmFtZXMgZXZlcnkgZG9sbGFyLW5hbWUgb2YgdGhpcyBmaWxlLCBzdHJpbmdzIGluY2x1ZGVkLgogICAgJGZuX3QgPSAne1BSRUZJWH1+SHZSdW5TaGE9Jyd7U0hBfScnO35mPScne0ZJTEV9Jyc7fmE9R2V0LUFjbCAtTGl0ZXJhbFBhdGggKFNwbGl0LVBhdGggLUxpdGVyYWxQYXRoIH5mKTsnCiAgICAkZm5fdCArPSAnfm89fmEuR2V0T3duZXIoW1NlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZTtpZih+byAtbmUgJydTLTEtNS0xOCcnIC1hbmQgfm8gLW5lICcnUy0xLTUtMzItNTQ0Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ2lmKCh+YS5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnJ0FjY2VzcycnKSAtcmVwbGFjZSAnJ15EOlBBSScnLCcnRDpQJycpIC1uZSAnJ3tBQ0x9Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ35iPVtJTy5GaWxlXTo6UmVhZEFsbEJ5dGVzKH5mKTt+aD1bQml0Q29udmVydGVyXTo6VG9TdHJpbmcoW1NlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKS5Db21wdXRlSGFzaCh+YikpLlJlcGxhY2UoJyctJycsJycnJykuVG9Mb3dlcigpOycKICAgICRmbl90ICs9ICdpZih+aCAtbmUgJyd7U0hBfScnKXtleGl0IDl9Oy4gKFtzY3JpcHRibG9ja106OkNyZWF0ZShbVGV4dC5FbmNvZGluZ106OlVURjguR2V0U3RyaW5nKH5iKSkpJwogICAgcmV0dXJuICRmbl90LlJlcGxhY2UoJ3tQUkVGSVh9JywgJGZuX1ByZWZpeCkuUmVwbGFjZSgne1NIQX0nLCAkZm5fU2hhKS5SZXBsYWNlKCd7RklMRX0nLCAkZm5fZmlsZSkuUmVwbGFjZSgne0FDTH0nLCAoR2V0LVJ1bm5lckFjbFRleHQpKS5SZXBsYWNlKCd+JywgW3N0cmluZ11bY2hhcl0zNikKfQpmdW5jdGlvbiBHZXQtVGFza0FyZ3VtZW50cyhbc3RyaW5nXSRmbl9Db21tYW5kKSB7CiAgICByZXR1cm4gKCctTm9Qcm9maWxlIC1Ob25JbnRlcmFjdGl2ZSAtRXhlY3V0aW9uUG9saWN5IEJ5cGFzcyAtQ29tbWFuZCAiJyArICRmbl9Db21tYW5kICsgJyInKQp9CmZ1bmN0aW9uIEdldC1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcwogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsKICAgICAgICAkZm5fdHJpZ2dlciA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwCiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLVRyaWdnZXIgJGZuX3RyaWdnZXIgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXg6IHRoZSBtdXRleCBpcyBhc2tlZCBmb3IsIGFuZCB0YWtlbiBvbmx5IGlmIG5vYm9keSBoYXMgaXQuCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4ICdHbG9iYWxcRWFzeVJNTS1IeXBlclYtUnVubmVyJwogICAgJGZuX2dvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGZuX2dvdCA9ICRmbl9teC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgkZm5fZ290KSB7IHRyeSB7ICRmbl9teC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9IH0KICAgICRmbl9teC5EaXNwb3NlKCkKICAgIHJldHVybiAoLW5vdCAkZm5fZ290KQp9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIGEgam9iIHRoYXQgbG9zdCBpdHMgSUQsIG9yICRudWxsLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KCmZ1bmN0aW9uIEdldC1SdW5uZXJTZWNvbmRzIHsgcmV0dXJuIDUgfQoKIyAtLS0tIGNhbGxpbmcgYSBmdW5jdGlvbiBvZiBhIHN0ZXBzIGZpbGUgYnkgbmFtZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGVwRnVuY3Rpb24oW3N0cmluZ10kTmFtZSwgJEUsICRTdGVwLCAkRXh0cmEpIHsKICAgICRjbWQgPSBHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGNtZCkgeyByZXR1cm4gJG51bGwgfQogICAgJG91dCA9IEAoJGNtZC5TY3JpcHRCbG9jay5JbnZva2UoJEUsICRTdGVwLCAkRXh0cmEpKQogICAgaWYgKCRvdXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgICRsYXN0ID0gJG91dFskb3V0LkNvdW50IC0gMV0KICAgICMgYSBoYXNodGFibGUgb3IgYSBzdHJpbmcgY29tZXMgYmFjayB3cmFwcGVkOyBhIFtwc2N1c3RvbW9iamVjdF0gbXVzdCBzdGF5IGFzIGl0IGlzIChpdHMgQmFzZU9iamVjdCBoYXMgbm8gcHJvcGVydGllcykKICAgIGlmICgkbGFzdCAtaXMgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNPYmplY3RdKSB7CiAgICAgICAgJGJhc2UgPSAkbGFzdC5wc29iamVjdC5CYXNlT2JqZWN0CiAgICAgICAgaWYgKCRiYXNlIC1pc25vdCBbU3lzdGVtLk1hbmFnZW1lbnQuQXV0b21hdGlvbi5QU0N1c3RvbU9iamVjdF0pIHsgcmV0dXJuICRiYXNlIH0KICAgIH0KICAgIHJldHVybiAkbGFzdAp9CmZ1bmN0aW9uIFRlc3QtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKQp9CiMge2NvZGUsIG1lc3NhZ2V9IG9mIGFuIGV4Y2VwdGlvbiByYWlzZWQgYnkgU3RvcC1XaXRoIChpdCB3cmFwcyB0aHJvdWdoIEludm9rZSBpbnRvIG90aGVyIGV4Y2VwdGlvbnMpLCBvciBhIGdlbmVyaWMgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RvcEVycm9yKCRFcnIpIHsKICAgICR0ZXh0ID0gJycKICAgICRleCA9ICRFcnIuRXhjZXB0aW9uCiAgICB3aGlsZSAoJG51bGwgLW5lICRleCkgeyAkdGV4dCArPSAnICcgKyAkZXguTWVzc2FnZTsgJGV4ID0gJGV4LklubmVyRXhjZXB0aW9uIH0KICAgICRtID0gW3JlZ2V4XTo6TWF0Y2goJHRleHQsICdFQVNZUk1NLVNUT1A6KFthLXpdW2EtejAtOV9dezAsMzl9KTooW14iXSopJykKICAgIGlmICgkbS5TdWNjZXNzKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICRtLkdyb3Vwc1sxXS5WYWx1ZTsgbWVzc2FnZSA9ICRtLkdyb3Vwc1syXS5WYWx1ZS5UcmltKCkgfSB9CiAgICAkbXNnID0gW3N0cmluZ10kRXJyLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICBpZiAoJG1zZy5MZW5ndGggLWd0IDQwMCkgeyAkbXNnID0gJG1zZy5TdWJzdHJpbmcoMCwgNDAwKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnY29tbWFuZF9mYWlsZWQnOyBtZXNzYWdlID0gJG1zZyB9Cn0KZnVuY3Rpb24gR2V0LVN0ZXBzTW9kdWxlUGF0aCgkRSkgewogICAgJHNoYSA9IFtzdHJpbmddJEUuc3RlcHNTaGEKICAgIGlmICgkc2hhLkxlbmd0aCAtbHQgOCkgeyByZXR1cm4gJG51bGwgfQogICAgJHRhaWwgPSAnLXN0ZXBzLScgKyAkc2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lLkVuZHNXaXRoKCR0YWlsLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZi5GdWxsTmFtZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIExvYWRzIHRoZSBzdGVwcyBmaWxlIGFuIGVudHJ5IHJ1bnMgb24sIGFmdGVyIGl0cyBTSEEtMjU2IG1hdGNoZWQgdGhlIGVudHJ5J3MuICRmYWxzZSB3aGVuIGl0IGlzIG5vdCB0aGVyZSBvciB3YXMgY2hhbmdlZC4KZnVuY3Rpb24gSW1wb3J0LVN0ZXBzRm9yKCRFKSB7CiAgICAkcGF0aCA9IEdldC1TdGVwc01vZHVsZVBhdGggJEUKICAgIGlmICgkbnVsbCAtZXEgJHBhdGgpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkdGV4dCA9IFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRwYXRoLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICR0ZXh0KSAtbmUgW3N0cmluZ10kRS5zdGVwc1NoYSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgJHBhdGggLUZvcmNlIC1HbG9iYWwgLURpc2FibGVOYW1lQ2hlY2tpbmcKICAgIHJldHVybiAkdHJ1ZQp9CgojIC0tLS0gZW50cnkgY2hhbmdlcyAoZXZlcnkgb25lIGlzIHJlYWQgYWdhaW4gdW5kZXIgdGhlIG11dGV4LCBzbyBhIHJlcXVlc3QgdGhhdCBjYW1lIGluIG1lYW53aGlsZSBpcyBuZXZlciBvdmVyd3JpdHRlbikgLS0tLQpmdW5jdGlvbiBHZXQtRW50cnlPcGVuKCRFKSB7IHJldHVybiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB9CmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVBlcmNlbnQoJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICBpZiAoJHN0ZXBzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICAkc3VtID0gMAogICAgZm9yZWFjaCAoJHMgaW4gJHN0ZXBzKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdkb25lJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3NraXBwZWQnKSB7ICRzdW0gKz0gMTAwIH0gZWxzZWlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsgJHN1bSArPSBbaW50XSRzLnBlcmNlbnQgfQogICAgfQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnIChbaW50XVttYXRoXTo6Rmxvb3IoJHN1bSAvICRzdGVwcy5Db3VudCkpCn0KZnVuY3Rpb24gU2V0LUVudHJ5U2FmZSgkRSwgJFNhZmUpIHsKICAgIGlmICgkbnVsbCAtZXEgJFNhZmUpIHsgcmV0dXJuIH0KICAgIFNldC1Qcm9wICRFICdzYWZlU3RhdGUnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IFtzdHJpbmddJFNhZmUuY29kZTsgdGV4dCA9IFtzdHJpbmddJFNhZmUudGV4dCB9KQp9CmZ1bmN0aW9uIEdldC1EZWZhdWx0U2FmZSgkRSwgJFN0ZXApIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsKICAgICAgICBjb2RlID0gKFtzdHJpbmddJEUua2luZCArICcuJyArIFtzdHJpbmddJFN0ZXAubmFtZSkKICAgICAgICB0ZXh0ID0gKCdUaGUgb3BlcmF0aW9uIGlzIHBhdXNlZCBhdCB0aGUgc3RlcCAiJyArIFtzdHJpbmddJFN0ZXAudGl0bGUgKyAnIi4gUmVzdW1lIGNvbnRpbnVlcyBpdDsgUm9sbCBiYWNrIHVuZG9lcyB3aGF0IGl0IGRpZC4nKQogICAgfQp9CiMgVGhlIHBsYWNlIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCBub3csIGZyb20gdGhlIHN0ZXBzIGZpbGUgd2hlbiBpdCBzYXlzLCBlbHNlIGdlbmVyaWMuCmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVNhZmUoJEUsICRTdGVwKSB7CiAgICAkc2FmZSA9ICRudWxsCiAgICAkbmFtZSA9ICdHZXQtU2FmZS0nICsgW3N0cmluZ10kRS5raW5kCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpIHsKICAgICAgICB0cnkgeyAkc2FmZSA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7ICRzYWZlID0gJG51bGwgfQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkc2FmZSkgeyAkc2FmZSA9IEdldC1EZWZhdWx0U2FmZSAkRSAkU3RlcCB9CiAgICBTZXQtRW50cnlTYWZlICRFICRzYWZlCn0KIyBTYXZlcyB0aGUgZW50cnkgb25seSBpZiBpdCBpcyBzdGlsbCB0aGUgb25lIHRoaXMgcGFzcyByZWFkOiBhIHJlcXVlc3QgKFJlc3VtZSwgQ2xvc2UpIHRoYXQgY2hhbmdlZCBpdCBtZWFud2hpbGUgd2lucy4gJHRydWUgd2hlbiBzYXZlZC4KZnVuY3Rpb24gU2F2ZS1SdW5uZXJFbnRyeSgkRSwgW2Jvb2xdJFByb2dyZXNzKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93IC1vciBbaW50XSRub3cucmV2aXNpb24gLW5lIFtpbnRdJEUucmV2aXNpb24gLW9yIFtpbnRdJG5vdy5lcG9jaCAtbmUgW2ludF0kRS5lcG9jaCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBTZXQtUHJvcCAkRSAncnVubmVyJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBpZCA9ICRQSUQ7IHN0YXJ0ZWRBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgKFtTeXN0ZW0uRGlhZ25vc3RpY3MuUHJvY2Vzc106OkdldEN1cnJlbnRQcm9jZXNzKCkuU3RhcnRUaW1lKSkgfSkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICBpZiAoJFByb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRFLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJEUub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQogICAgcmV0dXJuICR0cnVlCn0KIyBBbiBvcGVuIGVudHJ5IGVuZGVkIChzdWNjZWVkZWQsIGZhaWxlZCwgY2FuY2VsZWQsIHJvbGxlZF9iYWNrKTogaXRzIGVuZCB0aW1lLCBhbmQgaXRzIGhvbGQgZ29lcy4KZnVuY3Rpb24gU2V0LUVudHJ5RW5kZWQoJEUsIFtzdHJpbmddJFN0YXRlKSB7CiAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICRTdGF0ZQogICAgU2V0LVByb3AgJEUgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgIFNldC1Qcm9wICRFICdwZXJjZW50JyAkKGlmICgkU3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IDEwMCB9IGVsc2UgeyBbaW50XSRFLnBlcmNlbnQgfSkKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRub3cgLWFuZCBbaW50XSRub3cuZXBvY2ggLWVxIFtpbnRdJEUuZXBvY2ggLWFuZCBbaW50XSRub3cucmV2aXNpb24gLWVxIFtpbnRdJEUucmV2aXNpb24pIHsKICAgICAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICAgICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFRoZSBlbnRyeSBpcyBpbnRlcnJ1cHRlZDogdGhlIHJ1bm5lciBzdGFydHMgbm90aGluZyBtb3JlIGZvciBpdC4gSXRzIGhvbGQgbGFzdHMgdG8gdGhlIGNlaWxpbmcsIG5vdCB0byBhIHN0YWxsIChjb250cmFjdCAzLjMpLiBUaGUKIyBzdGVwcyB0aGF0IHdlcmUgc3RhcnRpbmcgb3IgcnVubmluZyBhcmUgaW50ZXJydXB0ZWQgdG9vLiBJdCByZWFkcyB0aGUgZW50cnkgYWdhaW4gZmlyc3QsIGFuZCBsZWF2ZXMgb25lIGEgcmVxdWVzdCBoYXMgdGFrZW4uCmZ1bmN0aW9uIFNldC1FbnRyeUludGVycnVwdGVkKFtzdHJpbmddJE9wSWQsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRFID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkRSkpIHsgcmV0dXJuIH0KICAgICAgICAjIFRoZSBzdGVwcyBmaWxlIHNheXMgd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkOyB3aXRob3V0IGl0IHRoZSB0ZXh0IGlzIGdlbmVyaWMuCiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbXBvcnQtU3RlcHNGb3IgJEUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgU2V0LVByb3AgJEUgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkczsgYnJlYWsgfSB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICAgICAgaWYgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyAkT3BJZCkpIHsKICAgICAgICAgICAgJGggPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRPcElkKSAnaG9sZCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkaCkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgJE9wSWQgQHsgc3RhbGxlZExpbWl0U2Vjb25kcyA9ICRoLmNlaWxpbmdTZWNvbmRzOyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gYSBwcm9jZXNzIHRoZSBlbnRyeSBuYW1lcyBpcyBzdGlsbCB0aGUgb25lIHRoYXQgd3JvdGUgaXQgKGFuIGlubGluZSBvcGVyYXRpb24sIHN1Y2ggYXMgdm1fZGVsZXRlLCBoYXMgbm8gcnVubmVyKSAtLS0tCmZ1bmN0aW9uIFRlc3QtT3duZXJBbGl2ZSgkRSkgewogICAgJHIgPSBHZXQtUHJvcCAkRSAncnVubmVyJwogICAgaWYgKCRudWxsIC1lcSAkcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICRwcm9jSWQgPSBbaW50XShHZXQtUHJvcCAkciAncGlkJykKICAgICRwID0gR2V0LVByb2Nlc3MgLUlkICRwcm9jSWQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJHApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkciAnc3RhcnRlZEF0JykKICAgIGlmICgkbnVsbCAtZXEgJHN0YXJ0ZWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIHJldHVybiAoW21hdGhdOjpBYnMoKCRwLlN0YXJ0VGltZS5Ub1VuaXZlcnNhbFRpbWUoKSAtICRzdGFydGVkKS5Ub3RhbFNlY29uZHMpIC1sdCA1KQp9CgojIC0tLS0gYXQgc3RhcnQ6IGEgYm9vdCwgb3IgYSBydW5uZXIgdGhhdCBzdG9wcGVkLCBpbnRlcnJ1cHRzIGV2ZXJ5IG9wZW4gZW50cnk7IG5vdGhpbmcgaXMgc3RhcnRlZCAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGFydHVwU2NhbiB7CiAgICAkYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkd3JpdHRlbiA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZSAnYm9vdFRpbWUnKQogICAgICAgICRyZWJvb3RlZCA9ICgkbnVsbCAtbmUgJHdyaXR0ZW4gLWFuZCAkYm9vdCAtZ3QgJHdyaXR0ZW4uQWRkU2Vjb25kcygzMCkpCiAgICAgICAgaWYgKCRyZWJvb3RlZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2hvc3RfcmVzdGFydGVkJyAnVGhlIGhvc3QgcmVzdGFydGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLic7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZSAnaW5saW5lJykpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3duZXJBbGl2ZSAkZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBzY3JpcHQgdGhhdCByYW4gdGhpcyBvcGVyYXRpb24gc3RvcHBlZCBiZWZvcmUgaXQgZW5kZWQuJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUuYWNrQXQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBydW5uZXIgc3RvcHBlZCB3aGlsZSB0aGlzIG9wZXJhdGlvbiB3YXMgYmV0d2VlbiBzdGVwcy4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyBVcCB0byA1IG1pbnV0ZXMgZm9yIHRoZSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIChhbmQgdGhlIGNsdXN0ZXIgc2VydmljZSBvbiBhIG5vZGUpIHRvIHJ1bjogbm8gY2hlY2sgaXMgbWFkZSBiZWZvcmUuCmZ1bmN0aW9uIFdhaXQtSHlwZXJWU2VydmljZXMgewogICAgJHVudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZE1pbnV0ZXMoNSkKICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICR1bnRpbCkgewogICAgICAgICRvayA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJG4gaW4gQCgndm1tcycsICdDbHVzU3ZjJykpIHsKICAgICAgICAgICAgJHMgPSBHZXQtU2VydmljZSAtTmFtZSAkbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRzIC1hbmQgW3N0cmluZ10kcy5TdGFydFR5cGUgLW5lICdEaXNhYmxlZCcgLWFuZCBbaW50XSRzLlN0YXR1cyAtbmUgNCkgeyAkb2sgPSAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICBpZiAoJG9rKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIC0tLS0gYSBzdGVwIC0tLS0KZnVuY3Rpb24gQ29tcGxldGUtU3RlcCgkRSwgJFN0ZXApIHsKICAgIGZvcmVhY2ggKCRpIGluIEAoJFN0ZXAub3V0cHV0cykpIHsKICAgICAgICAkbyA9IEAoJEUub3V0cHV0cylbW2ludF0kaV0KICAgICAgICBpZiAoW3N0cmluZ10kby5zdGF0ZSAtZXEgJ3BsYW5uZWQnKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2V4aXN0cycgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdkb25lJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IHBlcmNlbnQgPSAxMDAgfQogICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgJG5leHQgPSBAKCRFLnN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ2RvbmUnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIH0pCiAgICBpZiAoJG5leHQuQ291bnQgLWd0IDApIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkbmV4dFswXSB9Cn0KZnVuY3Rpb24gU3RvcC1TdGVwRmFpbGVkKCRFLCAkU3RlcCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJGVyciA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2ZhaWxlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRlcnIgfQogICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAkZXJyCiAgICBpZiAoW3N0cmluZ10kU3RlcC5vbkZhaWwgLWVxICdlbmQnKSB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICBpZiAoJENvZGUgLWVxICdjYW5jZWxlZCcpIHsgJHN0YXRlID0gJ2NhbmNlbGVkJyB9CiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgU2V0LUVudHJ5RW5kZWQgJEUgJHN0YXRlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIFRoZSBlbnRyeSBzdGF5cyBvcGVuIGFuZCBpbnRlcnJ1cHRlZDogUmVzdW1lIG9yIFJvbGwgYmFjayBkZWNpZGUsIGFuZCB0aGUgaG9sZCBsYXN0cyB0byBpdHMgY2VpbGluZy4KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJENvZGUgJE1lc3NhZ2UKfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUuCiAgICBpZiAoW2ludF0kU3RlcC5hdHRlbXB0IC1ndCAxIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkpKSB7CiAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkgJEUgJFN0ZXAgJG51bGwKICAgICAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBzdGFydGluZ0F0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgJHIgPSAkbnVsbAogICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnc2tpcCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc2tpcHBlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAkam9iSWQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkam9iSWQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgfQogICAgJHdvcmsgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkd29yayA9IEdldC1GaWVsZCAkciAnd29yaycgfQogICAgaWYgKCRqb2JJZCAtbmUgJycpIHsKICAgICAgICAjIFRoZSBqb2IncyBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcuCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBqb2JJZCA9ICRqb2JJZDsgam9iS2luZCA9ICQoaWYgKChHZXQtRmllbGQgJHIgJ2pvYktpbmQnKSAtZXEgJ2JpdHMnKSB7ICdiaXRzJyB9IGVsc2UgeyAndm1tcycgfSkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncnVubmluZyc7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgaWYgKCRudWxsIC1uZSAkd29yaykgeyBTdGFydC1Xb3JrVGFzayAkRSAkU3RlcCB9CiAgICBpZiAoJGpvYklkIC1lcSAnJyAtYW5kICRudWxsIC1lcSAkd29yayAtYW5kICRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ2RvbmUnKSAtZXEgJHRydWUpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcCB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIHdvcmsgdGFza3M6IHRoZSBsb25nIHBhcnQgb2YgYSBzdGVwIChhIGhhc2gsIGEgbGlzdCBjaGVjaykgcnVucyBpbiBhIHRhc2sgb2YgaXRzIG93biwgYW5kIHRoZSBsb29wIG9ubHkgd2F0Y2hlcyBpdCAtLS0tCmZ1bmN0aW9uIEdldC1Xb3JrVGFza05hbWUoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsgcmV0dXJuICgnRWFzeVJNTSBIeXBlci1WIHdvcmsgJyArICRPcElkICsgJyAnICsgW3N0cmluZ10kSW5kZXgpIH0KZnVuY3Rpb24gU3RhcnQtV29ya1Rhc2soJEUsICRTdGVwKSB7CiAgICAkbmFtZSA9IEdldC1Xb3JrVGFza05hbWUgKFtzdHJpbmddJEUub3BJZCkgKFtpbnRdJFN0ZXAuaW5kZXgpCiAgICAkcHJlZml4ID0gImAkSHZNb2RlPSd3b3JrJztgJEh2T3A9JyIgKyBbc3RyaW5nXSRFLm9wSWQgKyAiJztgJEh2U3RlcD0iICsgW3N0cmluZ10kU3RlcC5pbmRleCArICc7JwogICAgUmVnaXN0ZXItT3BUYXNrICRuYW1lIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJEh2UnVuU2hhICRwcmVmaXgpICRmYWxzZQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyB3b3JrID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHRhc2sgPSAkbmFtZTsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgc3RhdGUgPSAncnVubmluZycgfSB9CiAgICBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZQp9CmZ1bmN0aW9uIFJlbW92ZS1Xb3JrVGFzayhbc3RyaW5nXSROYW1lKSB7CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICROYW1lIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBSdW5zIGluIHRoZSB3b3JrIHRhc2s6IHRoZSBzdGVwcyBmaWxlJ3MgV29yay1LLU4gZnVuY3Rpb24sIHRoZW4gdGhlIHJlc3VsdCBpbnRvIHRoZSBzdGVwLCB1bmRlciB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gSW52b2tlLU9wV29yayhbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgewogICAgJGUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkZSkpIHsgcmV0dXJuIH0KICAgICRzdGVwID0gQCgkZS5zdGVwcylbJEluZGV4XQogICAgJHN0YXRlID0gJ2RvbmUnCiAgICAkcmVzdWx0ID0gJG51bGwKICAgICRlcnIgPSAkbnVsbAogICAgdHJ5IHsgJHJlc3VsdCA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdXb3JrLScgKyBbc3RyaW5nXSRlLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRzdGVwLm5hbWUpICRlICRzdGVwICRudWxsIH0gY2F0Y2ggewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgJGVyciA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgIH0KICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cpIHsgcmV0dXJuIH0KICAgICAgICAkcyA9IEAoJG5vdy5zdGVwcylbJEluZGV4XQogICAgICAgICR3ID0gR2V0LVByb3AgJHMgJ3dvcmsnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkdykgeyByZXR1cm4gfQogICAgICAgIFNldC1Qcm9wICR3ICdzdGF0ZScgJHN0YXRlCiAgICAgICAgU2V0LVByb3AgJHMgJ3dvcmtSZXN1bHQnICRyZXN1bHQKICAgICAgICBpZiAoJG51bGwgLW5lICRlcnIpIHsgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkZXJyLmNvZGU7IG1lc3NhZ2UgPSAkZXJyLm1lc3NhZ2UgfSkgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkbm93CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSB3YXRjaGluZyBhIHJ1bm5pbmcgc3RlcCAtLS0tCmZ1bmN0aW9uIFJlYWQtU3RlcEpvYigkU3RlcCkgewogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2JpdHMnKSB7CiAgICAgICAgJGogPSBHZXQtQml0c1RyYW5zZmVyIC1Kb2JJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBqb2JTdGF0ZSA9IDA7IHBlcmNlbnQgPSAwOyBlcnJvckNvZGUgPSAwOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfSB9CiAgICAgICAgIyBCSVRTIHN0YXRlcyBtYXBwZWQgdG8gdGhlIENJTSBqb2Igc3RhdGVzIHRoZSBqb3VybmFsIGtlZXBzOiB0cmFuc2ZlcnJlZCBpcyA3LCBhbiBlcnJvciBpcyAxMCwgY2FuY2VsbGVkIGlzIDguCiAgICAgICAgJHN0YXRlID0gNAogICAgICAgICRuYW1lID0gW3N0cmluZ10kai5Kb2JTdGF0ZQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zZmVycmVkJykgeyAkc3RhdGUgPSA3IH0gZWxzZWlmICgkbmFtZSAtZXEgJ0Vycm9yJykgeyAkc3RhdGUgPSAxMCB9IGVsc2VpZiAoJG5hbWUgLWVxICdDYW5jZWxsZWQnKSB7ICRzdGF0ZSA9IDggfQogICAgICAgICRwY3QgPSAwCiAgICAgICAgaWYgKFtsb25nXSRqLkJ5dGVzVG90YWwgLWd0IDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpGbG9vcigxMDAgKiBbbG9uZ10kai5CeXRlc1RyYW5zZmVycmVkIC8gW2xvbmddJGouQnl0ZXNUb3RhbCkgfQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkdHJ1ZTsgam9iU3RhdGUgPSAkc3RhdGU7IHBlcmNlbnQgPSAkcGN0OyBlcnJvckNvZGUgPSAkKGlmICgkc3RhdGUgLWVxIDEwKSB7IDEgfSBlbHNlIHsgMCB9KTsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIH0KICAgIHJldHVybiAoUmVhZC1Kb2JJbmZvIChbc3RyaW5nXSRTdGVwLmpvYklkKSkKfQpmdW5jdGlvbiBXYXRjaC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGlkeCA9IFtpbnRdJFN0ZXAuaW5kZXgKICAgICRraW5kID0gW3N0cmluZ10kRS5raW5kCiAgICAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHcgPSBHZXQtUHJvcCAkU3RlcCAnd29yaycKICAgIGlmICgkbnVsbCAtbmUgJHcpIHsKICAgICAgICAkd3N0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJHcgJ3N0YXRlJykKICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2RvbmUnKSB7IFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKTsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZmFpbGVkJykgewogICAgICAgICAgICBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzaykKICAgICAgICAgICAgJHdoeSA9IEdldC1Qcm9wICRTdGVwICdlcnJvcicKICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdjb2RlJykpIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdtZXNzYWdlJykpCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICAkdCA9IEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoW3N0cmluZ10kdy50YXNrKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICR5b3VuZyA9ICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gKENvbnZlcnRUby1VdGNUaW1lICR3LnN0YXJ0ZWRBdCkpLlRvdGFsU2Vjb25kcyAtbHQgMzApCiAgICAgICAgaWYgKC1ub3QgJHlvdW5nIC1hbmQgKCRudWxsIC1lcSAkdCAtb3IgW3N0cmluZ10kdC5TdGF0ZSAtbmUgJ1J1bm5pbmcnKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnd29ya19zdG9wcGVkJyAnVGhlIHdvcmsgdGFzayBzdG9wcGVkIGJlZm9yZSBpdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYklkIC1uZSAnJykgewogICAgICAgICRpbmZvID0gUmVhZC1TdGVwSm9iICRTdGVwCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgam9iID0gJGluZm8gfQogICAgICAgIGlmICgtbm90ICRpbmZvLmZvdW5kKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdqb2JfdmFuaXNoZWQnICdUaGUgam9iIGNhbm5vdCBiZSBmb3VuZCBhbnkgbW9yZSwgYW5kIHdhcyBub3Qgc2VlbiB0byBmaW5pc2guJzsgcmV0dXJuIH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRpbmZvLmpvYlN0YXRlCiAgICAgICAgaWYgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgewogICAgICAgICAgICAkcHJvZ3Jlc3MgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgcGVyY2VudCA9IFtpbnRdJGluZm8ucGVyY2VudCB9CiAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICRwcm9ncmVzcwogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgNyAtYW5kIFtpbnRdJGluZm8uZXJyb3JDb2RlIC1lcSAwKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA4KSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY2FuY2VsZWQnICdUaGUgam9iIHdhcyBjYW5jZWxlZC4nOyByZXR1cm4gfQogICAgICAgICR0ZXh0ID0gW3N0cmluZ10kaW5mby5lcnJvckRlc2NyaXB0aW9uCiAgICAgICAgaWYgKCR0ZXh0IC1lcSAnJykgeyAkdGV4dCA9ICdUaGUgam9iIGVuZGVkIHdpdGggSHlwZXItViBlcnJvciBjb2RlICcgKyBbc3RyaW5nXSRpbmZvLmVycm9yQ29kZSArICcuJyB9CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJHRleHQKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgQSBzdGVwIHdpdGggbm8gam9iOiBhc2sgZm9yIGl0cyBlZmZlY3QuCiAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdUZXN0LVN0ZXAtJyArICRraW5kICsgJy0nICsgJG5hbWUpICRFICRTdGVwICRudWxsCiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZmFpbGVkJykgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHN0ZXAgZGlkIG5vdCBoYXZlIHRoZSBlZmZlY3QgaXQgc2hvdWxkLic7IHJldHVybiB9Cn0KCiMgLS0tLSByb2xsaW5nIGJhY2s6IGVhY2ggdG91Y2hlZCBzdGVwJ3Mgcm9sbGJhY2ssIG5ld2VzdCBmaXJzdCwgZnJvbSB0aGUgc2FmZSBzdGF0ZTsgbm90aGluZyBpcyBkZWxldGVkIGJ1dCB0aHJvdWdoIFJlbW92ZS1GaWxlU2FmZWx5IC0tLS0KZnVuY3Rpb24gU3RlcC1Sb2xsYmFjaygkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgICRwZW5kaW5nID0gQCgkc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncGVuZGluZycgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncm9sbGVkX2JhY2snIH0pCiAgICBpZiAoJHBlbmRpbmcuQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3JvbGxlZF9iYWNrJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHBlbmRpbmdbJHBlbmRpbmcuQ291bnQgLSAxXQogICAgJHJiID0gR2V0LVByb3AgJHN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycpIHsKICAgICAgICAkaWRzID0gJG51bGwKICAgICAgICAkcmF3ID0gR2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJEUub3BJZCkgJ2lkcycKICAgICAgICBpZiAoJG51bGwgLW5lICRyYXcgLWFuZCBbc3RyaW5nXSRyYXcgLW5lICcnKSB7ICRpZHMgPSBAKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRyYXcpKSB9CiAgICAgICAgJG5hbWUgPSAnVW5kby0nICsgW3N0cmluZ10kcmIKICAgICAgICBpZiAoLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdub3Rfc3VwcG9ydGVkJyAnVGhpcyB2ZXJzaW9uIG9mIHRoZSBydW5uZXIgY2Fubm90IHVuZG8gdGhhdCBzdGVwLic7IHJldHVybiB9CiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRuYW1lICRFICRzdGVwICRpZHMgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICR3aHkuY29kZSAkd2h5Lm1lc3NhZ2UKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRzdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdyb2xsZWRfYmFjayc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gb25lIHBhc3Mgb3ZlciBvbmUgZW50cnkgLS0tLQpmdW5jdGlvbiBTdGVwLU9wRW50cnkoJEUpIHsKICAgIGlmIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1hbmQgJG51bGwgLWVxICRFLmFja0F0KSB7CiAgICAgICAgU2V0LVByb3AgJEUgJ2Fja0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAncnVubmluZycKICAgICAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgIH0gZWxzZWlmIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAncnVubmluZycgLWFuZCAkbnVsbCAtZXEgJEUuYWNrQXQpIHsKICAgICAgICAjIEEgUmVzdW1lIG9yIFJvbGwgYmFjayBzZXQgdGhlIHN0YXRlIGFuZCBjbGVhcmVkIHRoZSBhY2tub3dsZWRnZW1lbnQuCiAgICAgICAgU2V0LVByb3AgJEUgJ2Fja0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgICAgICRFID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRFIC1vciBbc3RyaW5nXSRFLnN0YXRlIC1uZSAncnVubmluZycpIHsgcmV0dXJuIH0KICAgIGlmICgtbm90IChJbXBvcnQtU3RlcHNGb3IgJEUpKSB7CiAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ2ZpbGVzX2NoYW5nZWQnICdUaGUgc3RlcHMgZmlsZSBvZiB0aGlzIG9wZXJhdGlvbiBpcyBtaXNzaW5nIG9yIHdhcyBjaGFuZ2VkLiBOb3RoaW5nIHdhcyBzdGFydGVkLicKICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmIChbc3RyaW5nXSRFLmRpcmVjdGlvbiAtZXEgJ3JvbGxiYWNrJykgeyBTdGVwLVJvbGxiYWNrICRFOyByZXR1cm4gfQogICAgJHRvZG8gPSBAKCRFLnN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ2RvbmUnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIH0pCiAgICBpZiAoJHRvZG8uQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3N1Y2NlZWRlZCc7IHJldHVybiB9CiAgICAkc3RlcCA9ICR0b2RvWzBdCiAgICBzd2l0Y2ggKFtzdHJpbmddJHN0ZXAuc3RhdGUpIHsKICAgICAgICAncGVuZGluZycgeyBTdGFydC1TdGVwICRFICRzdGVwIH0KICAgICAgICAncnVubmluZycgeyBXYXRjaC1TdGVwICRFICRzdGVwIH0KICAgICAgICBkZWZhdWx0IHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ3J1bm5lcl9zdG9wcGVkJyAnQSBzdGVwIHdhcyBsZWZ0IGluIGFuIHVuY2xlYXIgc3RhdGUuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICB9Cn0KCiMgLS0tLSBob3VzZWtlZXBpbmc6IHRvbWJzdG9uZXMsIG9sZCBmaWxlcywgYSBob2xkIHdob3NlIGVudHJ5IGlzIGdvbmUgLS0tLQpmdW5jdGlvbiBJbnZva2UtUHJ1bmluZyB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGVuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgJGUuZW5kZWRBdAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlbmRlZCAtYW5kICgkbm93IC0gJGVuZGVkKS5Ub3RhbERheXMgLWdlIDMwKSB7CiAgICAgICAgICAgICAgICBOZXctT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkaWQpCiAgICAgICAgICAgICAgICBTZXQtT3BWYWx1ZSAoJ1RvbWJzdG9uZXNcJyArICRpZCkgJ3RvbWJzdG9uZScgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAoTmV3LU9wVG9tYnN0b25lICRlKSAtQ29tcHJlc3MpCiAgICAgICAgICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRpZCkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVG9tYnN0b25lcycpKSB7CiAgICAgICAgICAgICR0ID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJHQgPSBSZWFkLU9wSnNvbiAoJ1RvbWJzdG9uZXNcJyArICRpZCkgJ3RvbWJzdG9uZScgfSBjYXRjaCB7ICR0ID0gJG51bGwgfQogICAgICAgICAgICAkZW5kZWQgPSAkbnVsbAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICR0KSB7ICRlbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkdCAnZW5kZWRBdCcpIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZW5kZWQgLWFuZCAoJG5vdyAtICRlbmRlZCkuVG90YWxEYXlzIC1nZSAzNjUpIHsgUmVtb3ZlLU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGlkKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdIb2xkJykpIHsKICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAoLW5vdCAoR2V0LUVudHJ5T3BlbiAkZSkgLWFuZCBbc3RyaW5nXSRlLnN0YXRlIC1uZSAnaW50ZXJydXB0ZWQnKSkgeyBSZW1vdmUtSG9zdEhvbGQgJGlkIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyBTdGVwcyBmaWxlcyBhbmQgb2xkZXIgcnVubmVyIGZpbGVzIHRoYXQgbm8gb3BlbiBlbnRyeSBhbmQgbm8gdGFzayBuYW1lcyBhcmUgcmVtb3ZlZCAob25seSB0aHJvdWdoIFJlbW92ZS1Pd25GaWxlKS4KZnVuY3Rpb24gUmVtb3ZlLVN0YWxlUnVubmVyRmlsZXMoW3N0cmluZ1tdXSRLZWVwU3RlcHMpIHsKICAgICRkaXIgPSBHZXQtUnVubmVyRm9sZGVyCiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRkaXIgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmLk5hbWUgLW1hdGNoICdeaHZydW4tKFswLTlhLWZdezh9KVwucHMxJCcpIHsKICAgICAgICAgICAgaWYgKCRmLk5hbWUgLW5lICgnaHZydW4tJyArIChbc3RyaW5nXSRIdlJ1blNoYSkuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICAgICB9IGVsc2VpZiAoJGYuTmFtZSAtbWF0Y2ggJy1zdGVwcy0oWzAtOWEtZl17OH0pXC5wc20xJCcpIHsKICAgICAgICAgICAgaWYgKEAoJEtlZXBTdGVwcykgLW5vdGNvbnRhaW5zICRNYXRjaGVzWzFdKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgICAgIH0KICAgIH0KfQojIE5vdGhpbmcgb2Ygb3VycyBpcyBrZXB0IG9uY2UgdGhlIGFnZW50IGlzIGdvbmUgYW5kIG5vdGhpbmcgaXMgb3BlbjogdGhlIHRhc2tzLCB0aGUgZmlsZXMsIHRoZSBqb3VybmFsLCB0aGUgaG9sZHMuCmZ1bmN0aW9uIEludm9rZS1TZWxmQ2xlYW4gewogICAgaWYgKCRudWxsIC1uZSAoR2V0LVNlcnZpY2UgLU5hbWUgRWFzeVJNTUFnZW50IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUgLWFuZCAoKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIH0KICAgIGZvcmVhY2ggKCR0IGluIEAoR2V0LVNjaGVkdWxlZFRhc2sgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5UYXNrTmFtZS5TdGFydHNXaXRoKCdFYXN5Uk1NIEh5cGVyLVYgJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSB9KSkgeyBSZW1vdmUtV29ya1Rhc2sgJHQuVGFza05hbWUgfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAoR2V0LVJ1bm5lckZvbGRlcikKICAgIFJlbW92ZS1PcFJlZ2lzdHJ5CiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIHRoZSBsb29wIC0tLS0KZnVuY3Rpb24gV3JpdGUtUnVubmVySW5mbyB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgICAgICAkaW5mbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwaWQgPSAkUElEOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBodnJ1blNoYSA9IFtzdHJpbmddJEh2UnVuU2hhOyBqb3VybmFsVmVyc2lvbiA9IDEgfQogICAgICAgIFNldC1PcFZhbHVlICcnICdSdW5uZXInIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGluZm8gLUNvbXByZXNzKQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgT25lIHBhc3M6IGV2ZXJ5IG9wZW4gZW50cnkgZ2V0cyBvbmUgc3RlcCBvZiB3b3JrLiBSZXR1cm5zIGhvdyBtYW55IGVudHJpZXMgYXJlIG9wZW4gKHJ1bm5pbmcsIG9yIHdhaXRpbmcgdG8gYmUgYWNrbm93bGVkZ2VkKS4KZnVuY3Rpb24gSW52b2tlLVJ1bm5lclBhc3MoJFNlZW4pIHsKICAgICRvcGVuID0gMAogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUpIHsgY29udGludWUgfQogICAgICAgIGlmICgkU2Vlbi5Db250YWluc0tleSgkaWQpIC1hbmQgW2ludF0kZS5yZXZpc2lvbiAtbHQgW2ludF0kU2VlblskaWRdKSB7CiAgICAgICAgICAgIGlmIChHZXQtRW50cnlPcGVuICRlKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnam91cm5hbF9yb2xsZWRfYmFjaycgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gd2VudCBiYWNrIHRvIGFuIGVhcmxpZXIgc3RhdGUuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgICRTZWVuWyRpZF0gPSBbaW50XSRlLnJldmlzaW9uCiAgICAgICAgaWYgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb3BlbisrCiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICB0cnkgeyBTdGVwLU9wRW50cnkgJGUgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkICRpZCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRvcGVuCn0KZnVuY3Rpb24gSW52b2tlLVJ1bm5lckJvZHkgewogICAgV3JpdGUtUnVubmVySW5mbwogICAgSW52b2tlLVN0YXJ0dXBTY2FuCiAgICAkbnVsbCA9IFdhaXQtSHlwZXJWU2VydmljZXMKICAgICRzZWVuID0gQHt9CiAgICAkaWRsZSA9IDAKICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJG9wZW4gPSBJbnZva2UtUnVubmVyUGFzcyAkc2VlbgogICAgICAgIGlmICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGxhc3RQcnVuZSkuVG90YWxNaW51dGVzIC1nZSA2MCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICAka2VlcCA9IEAoKQogICAgICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgJGtlZXAgKz0gKFtzdHJpbmddJGUuc3RlcHNTaGEpLlN1YnN0cmluZygwLCBbbWF0aF06Ok1pbig4LCAoW3N0cmluZ10kZS5zdGVwc1NoYSkuTGVuZ3RoKSkgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzICRrZWVwCiAgICAgICAgICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICB9CiAgICAgICAgaWYgKCRvcGVuIC1ndCAwKSB7ICRpZGxlID0gMCB9IGVsc2UgeyAkaWRsZSArPSAoR2V0LVJ1bm5lclNlY29uZHMpIH0KICAgICAgICBpZiAoJGlkbGUgLWdlIDMwKSB7CiAgICAgICAgICAgIEludm9rZS1QcnVuaW5nCiAgICAgICAgICAgIGlmIChJbnZva2UtU2VsZkNsZWFuKSB7IHJldHVybiB9CiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyAoR2V0LVJ1bm5lclNlY29uZHMpCiAgICB9Cn0KZnVuY3Rpb24gSW52b2tlLU9wUnVubmVyIHsKICAgICRteCA9IE5ldy1OYW1lZE11dGV4ICdHbG9iYWxcRWFzeVJNTS1IeXBlclYtUnVubmVyJwogICAgJGdvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGdvdCA9ICRteC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGdvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRnb3QpIHsgJG14LkRpc3Bvc2UoKTsgcmV0dXJuIH0KICAgIHRyeSB7CiAgICAgICAgdHJ5IHsgSW52b2tlLVJ1bm5lckJvZHkgfSBjYXRjaCB7CiAgICAgICAgICAgICMgVGhlIGxvb3AncyBvd24gZmFpbHVyZSBpcyBrZXB0IGZvciB3aG9ldmVyIGxvb2tzLCBhbmQgdGhlIG5leHQgc3RhcnQgb2YgdGhlIHJ1bm5lciBiZWdpbnMgd2l0aCB0aGUgc3RhcnR1cCBzY2FuLgogICAgICAgICAgICB0cnkgeyBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyRXJyb3InICgoR2V0LU5vd1RleHQpICsgJyAnICsgW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7CiAgICAgICAgdHJ5IHsgJG14LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkbXguRGlzcG9zZSgpCiAgICB9Cn0KIyBXaGF0IHRoZSB0YXNrJ3MgY29tbWFuZCBzZXQgKEh2IHZhcmlhYmxlcykgc2F5cyB0byBkbzogdGhlIHJ1bm5lciwgb3Igb25lIHdvcmsgdGFzay4KZnVuY3Rpb24gU3RhcnQtSHZFbnRyeSB7CiAgICAkbW9kZSA9IEdldC1WYXJpYWJsZSAtTmFtZSBIdk1vZGUgLVZhbHVlT25seSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKFtzdHJpbmddJG1vZGUgLWVxICd3b3JrJykgewogICAgICAgIEludm9rZS1PcFdvcmsgKFtzdHJpbmddKEdldC1WYXJpYWJsZSAtTmFtZSBIdk9wIC1WYWx1ZU9ubHkpKSAoW2ludF0oR2V0LVZhcmlhYmxlIC1OYW1lIEh2U3RlcCAtVmFsdWVPbmx5KSkKICAgICAgICByZXR1cm4KICAgIH0KICAgIEludm9rZS1PcFJ1bm5lcgp9CgpTdGFydC1IdkVudHJ5Cg=='))
$HvRunSha = '6fa5f82637cefb2b21609739acb84f4e5fcc965c0b37e98fe30b6ec8140dd9a9'
$HvStepsPrefix = 'ops'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''))
$HvStepsSha = ''

# @runner
try {
    Import-HyperV
    if (-not (Test-Param 'opId') -or -not (Test-Param 'epoch')) { Stop-With 'invalid_params' 'The request does not name the operation and its epoch.' }
    # The server sends the IDs of every VM it knows. Without them nothing is undone: not deleting is always safe.
    if (-not (Test-Param '_registeredVmIds')) { Stop-With 'command_failed' 'The server did not send the list of virtual machines, so nothing was undone.' }
    $r = Resume-OpEntry (Get-Text $p 'opId') ([int]$p.epoch) 'rollback' (ConvertTo-RegisteredSet $p._registeredVmIds) $HvRunText $HvRunSha
    Write-Result $true ([ordered]@{ opId = $r.opId; epoch = $r.epoch; state = 'running'; direction = 'rollback' }) $null $null
} catch {
    Stop-ForHyperVError $_
}
