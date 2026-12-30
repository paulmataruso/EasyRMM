# W3-3a: the steps of a move between two hosts (ADR-0115 sections 1.2 and 3; contract section 6.6): kind migrate_receive (folder, await, keep)
# on the destination and kind migrate_send (move) on the source. The runner imports this file by its SHA-256 and calls Invoke-Step-<kind>-<step>,
# Test-Step-..., Find-Step-..., Get-Progress-..., Undo-<rollback> and Get-Safe-<kind>. It runs as SYSTEM in the runner, which has no $p: nothing
# here reads a parameter.

# ==== migrate (W3-3a): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
function ConvertTo-MgCimText($Instance) {
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $bytes = $ser.Serialize($Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}
# The VM's computer system by its ID, or $null. The list is read whole and compared, so no text goes into a query.
function Get-MgSystem([string]$Id) {
    $want = ConvertTo-PlainGuid $Id
    if ($want -eq '') { return $null }
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_ComputerSystem -ErrorAction SilentlyContinue)) {
        if ((ConvertTo-PlainGuid (Get-Text $s 'Name')) -eq $want) { return $s }
    }
    return $null
}
function Get-MgSettings($System) {
    foreach ($s in @(Get-CimAssociatedInstance -InputObject $System -ResultClassName Msvm_VirtualSystemSettingData -ErrorAction SilentlyContinue)) {
        if ((Get-Text $s 'VirtualSystemType') -eq 'Microsoft:Hyper-V:System:Realized') { return $s }
    }
    return $null
}
# The VM's virtual hard disks as {setting, path}: the storage settings whose resource type is 31 (a logical disk, which a VHD file is).
function Get-MgDisks($Settings) {
    $rows = @()
    foreach ($d in @(Get-CimAssociatedInstance -InputObject $Settings -ResultClassName Msvm_StorageAllocationSettingData -ErrorAction SilentlyContinue)) {
        if ([int](Get-Prop $d 'ResourceType') -ne 31) { continue }
        $hr = @(Get-Prop $d 'HostResource')
        if ($hr.Count -eq 0 -or $null -eq $hr[0] -or [string]$hr[0] -eq '') { continue }
        $rows += [pscustomobject]@{ setting = $d; path = [string]$hr[0] }
    }
    return @($rows)
}
# How this host sends memory, as Hyper-V's migration setting data names it. The setting data's value wins over the host's own option (the
# spike, S2), so every move and every check sets it: SMB is TransportType 32768; TCP/IP and compression are 5, compression with
# EnableCompression on.
function Get-MgTransport {
    $opt = ConvertTo-EnumText (Hyper-V\Get-VMHost).VirtualMachineMigrationPerformanceOption
    if ($opt -eq 'smb') { return [pscustomobject]@{ option = 'smb'; transport = 32768; compression = $false } }
    if ($opt -eq 'compression') { return [pscustomobject]@{ option = 'compression'; transport = 5; compression = $true } }
    return [pscustomobject]@{ option = 'tcpip'; transport = 5; compression = $false }
}
# The arguments of MigrateVirtualSystemToHost and of CheckVirtualSystemIsMigratable, which take the same: the whole VM and its storage
# (MigrationType 32771) to the destination host, its configuration, checkpoints, paging file and guest state in $Folder, each disk in
# "<folder>\Virtual Hard Disks" under its own file name (a second disk of the same name gets "_2", and so on). Hyper-V takes no network
# settings here (an Ethernet port setting in NewResourceSettingData is refused with 32773, found on HV1): the destination connects each
# adapter to its switch of the same name.
function New-MgMigration($System, [string]$Destination, [string]$Folder) {
    $settings = Get-MgSettings $System
    if ($null -eq $settings) { Stop-With 'not_found' 'The virtual machine''s settings could not be read.' }
    $res = @()
    $used = @{}
    $into = Join-Path $Folder 'Virtual Hard Disks'
    foreach ($d in @(Get-MgDisks $settings)) {
        $leaf = [System.IO.Path]::GetFileName($d.path)
        $try = 1
        while ($used.ContainsKey($leaf.ToLowerInvariant())) {
            $try++
            $leaf = [System.IO.Path]::GetFileNameWithoutExtension($d.path) + '_' + [string]$try + [System.IO.Path]::GetExtension($d.path)
        }
        $used[$leaf.ToLowerInvariant()] = $true
        $d.setting.HostResource = @((Join-Path $into $leaf))
        $res += (ConvertTo-MgCimText $d.setting)
    }
    $settings.ConfigurationDataRoot = $Folder
    $settings.SnapshotDataRoot = $Folder
    $settings.SwapFileDataRoot = $Folder
    if ($null -ne $settings.CimInstanceProperties['GuestStateDataRoot']) { $settings.GuestStateDataRoot = $Folder }
    $ms = $null
    foreach ($i in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemMigrationSettingData)) {
        if ([int]$i.MigrationType -eq 32771) { $ms = $i }
    }
    if ($null -eq $ms) { Stop-With 'not_supported' 'This version of Hyper-V cannot move a virtual machine with its storage to another host.' }
    $t = Get-MgTransport
    $ms.TransportType = [uint16]$t.transport
    if ($null -ne $ms.CimInstanceProperties['EnableCompression']) { $ms.EnableCompression = [bool]$t.compression }
    $call = @{ ComputerSystem = $System; DestinationHost = $Destination; MigrationSettingData = (ConvertTo-MgCimText $ms); NewSystemSettingData = (ConvertTo-MgCimText $settings) }
    if ($res.Count -gt 0) { $call.NewResourceSettingData = $res }
    return $call
}
function Get-MgService { return @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemMigrationService)[0] }
# What a finished migration job lists (GetErrorEx): {id, message}, id being Hyper-V's own message number. The number decides; the message
# is only shown.
function Get-MgJobErrors($Job) {
    $items = @()
    try {
        $e = Invoke-CimMethod -InputObject $Job -MethodName GetErrorEx -ErrorAction Stop
        foreach ($t in @($e.Errors)) {
            $doc = New-Object System.Xml.XmlDocument
            $doc.XmlResolver = $null
            $doc.LoadXml([string]$t)
            $id = 0
            $text = ''
            foreach ($pr in @($doc.SelectNodes('/INSTANCE/PROPERTY'))) {
                $n = [string]$pr.GetAttribute('NAME')
                $v = ''
                $node = $pr.SelectSingleNode('VALUE')
                if ($null -ne $node) { $v = [string]$node.InnerText }
                if ($n -eq 'MessageID') { $m = 0; if ([int]::TryParse($v, [ref]$m)) { $id = $m } }
                elseif ($n -eq 'Message') { $text = $v }
            }
            if ($text.Length -gt 500) { $text = $text.Substring(0, 500) }
            $items += [pscustomobject][ordered]@{ id = $id; message = $text }
        }
    } catch { $null = $_ }
    return @($items)
}
# A switch of this host by its ID: its exact name, which Hyper-V matches an incoming adapter's switch with.
function Get-MgSwitchName([string]$Id) {
    $g = [guid]::Empty
    if (-not [guid]::TryParse($Id, [ref]$g)) { Stop-With 'switch_missing' 'A virtual switch the move names is not on this host.' }
    $found = @(Hyper-V\Get-VMSwitch -Id $g -ErrorAction SilentlyContinue)
    if ($found.Count -ne 1) { Stop-With 'switch_missing' 'A virtual switch the move names is not on this host any more. Pick the switches again.' }
    return [string]$found[0].Name
}
# ==== end of the shared block ====

function Get-MgParam($E, [string]$Name) {
    $v = Get-Prop $E.params $Name
    if ($null -eq $v) { return '' }
    return [string]$v
}
function Get-MgOutput($E, [string]$Kind) {
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq $Kind) { return $o } }
    return $null
}

# ======================================================================================================================
# kind migrate_receive, on the destination.
# ======================================================================================================================
# folder: the folder the VM goes into, written down (a leftover until the VM is in it) before it is made, and each switch the adapters are to
# meet here, by the name Hyper-V will match. The server copies those names to the send (_receive), so the source never looks a switch up.
function Invoke-Step-migrate_receive-folder($E, $Step, $X) {
    $folder = Get-MgParam $E 'folder'
    if ((Get-PathReason $folder) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    if (Test-Path -LiteralPath $folder) {
        if (-not (Test-Path -LiteralPath $folder -PathType Container) -or @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue).Count -gt 0) {
            Stop-With 'exists' 'The folder for this virtual machine on this host is not empty.'
        }
    }
    $names = @()
    foreach ($n in @(Get-Prop $E.params 'networks')) { $names += [pscustomobject]@{ adapterId = [string]$n.adapterId; name = (Get-MgSwitchName ([string]$n.switchId)) } }
    $null = Add-OpOutput $E 'folder' $folder ([int]$Step.index) $true $null
    foreach ($n in $names) { $null = Add-OpOutput $E 'switch' ($n.adapterId + '=' + $n.name) ([int]$Step.index) $false $null }
    # Every level that is missing is this receive's own, so that a receive that ends without the machine takes it away again.
    Add-MadeFolderRecords $E @(Get-MissingLevels $folder) ([int]$Step.index)
    $null = Save-OpEntry $E $false
    $null = [System.IO.Directory]::CreateDirectory($folder)
    return @{ done = $true }
}
function Test-Step-migrate_receive-folder($E, $Step, $X) {
    if ($null -ne (Get-MgOutput $E 'folder') -and (Test-Path -LiteralPath (Get-MgParam $E 'folder') -PathType Container)) { return 'done' }
    return 'notdone'
}
# Roll back takes away the folders the receive made, each only while it is empty: anything Hyper-V copied into one stays a leftover, deleted
# only from Leftovers. A folder that was there before stays.
function Undo-remove_folder($E, $Step, $Ids) { Remove-MadeFolders $E }
# await: done when the VM, by its ID, is registered here, settled, its configuration in the folder (Test-VmRegisteredHere).
function Test-Step-migrate_receive-await($E, $Step, $X) { return (Test-VmRegisteredHere (Get-MgParam $E 'vmId') (Get-MgParam $E 'folder')) }
# The bytes in the folder are progress while the disks are copied. They do not change at all while the memory is copied (90 seconds for
# 2 GB in the spike, S10), so a planned VM with this ID (what Hyper-V makes here the moment a move begins) also counts as alive.
function Get-Progress-migrate_receive-await($E, $Step, $X) {
    $folder = Get-MgParam $E 'folder'
    $bytes = [long]0
    if (Test-Path -LiteralPath $folder -PathType Container) { $bytes = Get-FolderBytes $folder }
    return @{ bytes = $bytes; total = [long](Get-Prop $E.params 'sizeBytes'); alive = (Test-VmHereOrPlanned (Get-MgParam $E 'vmId')) }
}
# keep: the VM is in the folder now, so the folder is no longer a leftover.
function Invoke-Step-migrate_receive-keep($E, $Step, $X) {
    $o = Get-MgOutput $E 'folder'
    if ($null -ne $o) { Set-Prop $o 'state' 'promoted' }
    return @{ done = $true }
}
function Test-Step-migrate_receive-keep($E, $Step, $X) {
    $o = Get-MgOutput $E 'folder'
    if ($null -eq $o -or [string]$o.state -eq 'promoted') { return 'done' }
    return 'notdone'
}
function Get-Safe-migrate_receive($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    if ($name -eq 'await') { return [pscustomobject]@{ code = 'migrate_receive.await'; text = 'This host is ready to receive the virtual machine and holds restarts. The virtual machine is still on the other host. If the move does not happen, the files copied here are leftovers.' } }
    if ($name -eq 'keep') { return [pscustomobject]@{ code = 'migrate_receive.keep'; text = 'The virtual machine is on this host now. Resume finishes the record.' } }
    return [pscustomobject]@{ code = 'migrate_receive.folder'; text = 'Nothing of the virtual machine is on this host. The move has not started.' }
}

# ======================================================================================================================
# kind migrate_send, on the source. One step, move: Hyper-V's job, started once and watched by its ID.
# ======================================================================================================================
# A Resume never starts a second migration (ADR-0115 section 3): the runner first asks Test (the VM is gone from here: done) and then
# Find (the job of this VM submitted since the step's start: attached). Only when both find nothing does it call this again, which refuses.
function Invoke-Step-migrate_send-move($E, $Step, $X) {
    if ([int]$Step.attempt -gt 1) { Stop-With 'move_not_resumable' 'The move was interrupted and its job is gone, with the virtual machine still on this host. Nothing was started again: start a new move, which checks both hosts again.' }
    $sys = Get-MgSystem (Get-MgParam $E 'vmId')
    if ($null -eq $sys) { Stop-With 'not_found' 'The virtual machine was not found.' }
    # The state the VM starts in: the console offers Cancel only while the VM is still here in it (2 running, 3 off, 6 saved; S2).
    $null = Set-OpStep $E ([int]$Step.index) @{ startState = [int]$sys.EnabledState }
    $null = Save-OpEntry $E $false
    $call = New-MgMigration $sys (Get-MgParam $E 'destination') (Get-MgParam $E 'folder')
    $r = Invoke-CimMethod -InputObject (Get-MgService) -MethodName MigrateVirtualSystemToHost -Arguments $call -ErrorAction Stop
    $rv = [int]$r.ReturnValue
    if ($rv -eq 32770) { Stop-With 'migration_disabled' 'Live migration is off on this host.' }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    $job = Get-Prop $r 'Job'
    if ($null -eq $job) { Stop-With 'command_failed' 'Hyper-V did not name the job of the move.' }
    return @{ jobId = [string](Get-Prop $job 'InstanceID'); jobKind = 'vmms' }
}
function Test-Step-migrate_send-move($E, $Step, $X) {
    if ($null -eq (Get-MgSystem (Get-MgParam $E 'vmId'))) { return 'done' }
    return 'notdone'
}
function Find-Step-migrate_send-move($E, $Step, $X) { return (Find-MigrationJob (Get-MgParam $E 'vmId') $Step.startingAt) }
# note_folder: only after the move, the folder the VM was in here is written down as a leftover (Hyper-V leaves its empty folders, S11). A
# move that failed or was canceled leaves the VM in it, so it is never listed then.
function Invoke-Step-migrate_send-note_folder($E, $Step, $X) {
    $src = Get-MgParam $E 'sourceFolder'
    if ($src -ne '' -and $null -eq (Get-MgOutput $E 'folder')) { $null = Add-OpOutput $E 'folder' $src ([int]$Step.index) $true $null }
    return @{ done = $true }
}
function Test-Step-migrate_send-note_folder($E, $Step, $X) {
    if ((Get-MgParam $E 'sourceFolder') -eq '' -or $null -ne (Get-MgOutput $E 'folder')) { return 'done' }
    return 'notdone'
}
function Get-Safe-migrate_send($E, $Step = $null, $X = $null) {
    if ($null -ne $Step -and [string]$Step.name -eq 'note_folder') { return [pscustomobject]@{ code = 'migrate_send.note_folder'; text = 'The virtual machine is on the other host now. Resume finishes the record.' } }
    return [pscustomobject]@{ code = 'migrate_send.move'; text = 'The virtual machine runs on this host while its disks and memory are copied to the other host. Until Hyper-V hands it over, a failure or a Cancel leaves it on this host as before.' }
}
