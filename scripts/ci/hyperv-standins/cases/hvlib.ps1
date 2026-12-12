# Cases for the helpers every Hyper-V script shares (server/internal/winmod/hyperv/hvlib/src/lib.txt). Dot-sourced by
# scripts/ci/test-hyperv-helpers.ps1 after the backend and the helpers are loaded; see hyperv-standins/harness.ps1 for the
# case kinds (pure, hyperv, standin, real). Later packages add their own cases/<area>.ps1 and touch nothing here.

$ErrorActionPreference = 'Stop'
$guid0 = '11111111-2222-3333-4444-555555555555'

# --- text, enums and the error maps (no Hyper-V call)
Case 'ConvertTo-EnumText turns the module enums into snake_case, whatever the backend declares' 'hyperv' {
    Check 'RunningCritical' (ConvertTo-EnumText ([Microsoft.HyperV.PowerShell.VMState]::RunningCritical)) 'running_critical'
    Check 'Off' (ConvertTo-EnumText ([Microsoft.HyperV.PowerShell.VMState]::Off)) 'off'
    Check 'OkApplicationsHealthy' (ConvertTo-EnumText ([Microsoft.HyperV.PowerShell.VMHeartbeatStatus]::OkApplicationsHealthy)) 'ok_applications_healthy'
    Check 'MergingDisks' (ConvertTo-EnumText ([Microsoft.HyperV.PowerShell.VMOperationalStatus]::MergingDisks)) 'merging_disks'
    Check 'External' (ConvertTo-EnumText ([Microsoft.HyperV.PowerShell.VMSwitchType]::External)) 'external'
    Check 'Differencing' (ConvertTo-EnumText ([Microsoft.Vhd.PowerShell.VhdType]::Differencing)) 'differencing'
    Check 'null' (ConvertTo-EnumText $null) ''
    # every member of the enums the scripts read keeps its letters: no word is lost, none is made up
    foreach ($t in 'VMState', 'VMHeartbeatStatus', 'VMOperationalStatus', 'VMReplicationHealthState', 'VMReplicationState', 'VMSwitchType') {
        foreach ($n in [Enum]::GetNames([type]"Microsoft.HyperV.PowerShell.$t")) {
            $text = ConvertTo-EnumText ([Enum]::Parse([type]"Microsoft.HyperV.PowerShell.$t", $n))
            if ($text -cnotmatch '^[a-z0-9_]+$' -or $text.Replace('_', '') -cne $n.ToLowerInvariant()) { throw "$t.$n became '$text'" }
        }
    }
}
Case 'text helpers: GUID, MAC, UTC and audit text' 'pure' {
    Check 'guid' (ConvertTo-GuidText ([guid]'AABBCCDD-0000-0000-0000-000000000001')) 'aabbccdd-0000-0000-0000-000000000001'
    Check 'guid null' (ConvertTo-GuidText $null) ''
    Check 'mac dashes' (ConvertTo-MacText '00-15-5D-01-02-03') '00:15:5d:01:02:03'
    Check 'mac plain' (ConvertTo-MacText '00155D010203') '00:15:5d:01:02:03'
    Check 'mac unassigned' (ConvertTo-MacText '000000000000') ''
    Check 'mac short' (ConvertTo-MacText 'abc') ''
    Check 'utc' (Get-UtcText ([datetime]'2026-01-02T03:04:05Z')) '2026-01-02T03:04:05Z'
    Check 'utc null' (Get-UtcText $null) $null
    Check 'audit null' (ConvertTo-AuditText $null) ''
    Check 'audit short' (ConvertTo-AuditText @{ a = 1 }) '{"a":1}'
    $long = ConvertTo-AuditText @{ a = ('x' * 5000) }
    Check 'audit cut' $long.Length 3900
    Check-True 'audit cut ends' $long.EndsWith('...')
}
Case 'Test-VmIncomplete reads the creation marker in the notes' 'pure' {
    Check-True 'marked' (Test-VmIncomplete ([pscustomobject]@{ Notes = 'EasyRMM:creating:abc' }))
    Check 'plain' (Test-VmIncomplete ([pscustomobject]@{ Notes = 'my notes' })) $false
    Check 'marker not at the start' (Test-VmIncomplete ([pscustomobject]@{ Notes = 'x EasyRMM:creating:abc' })) $false
    Check 'marker is case sensitive' (Test-VmIncomplete ([pscustomobject]@{ Notes = 'easyrmm:creating:abc' })) $false
}
Case 'Stop-ForCimCode maps each Hyper-V return code by its number' 'pure' {
    $want = @{ 32768 = 'command_failed'; 32769 = 'access_denied'; 32770 = 'not_supported'; 32773 = 'command_failed'; 32774 = 'vm_busy'; 32775 = 'vm_state'; 32778 = 'insufficient_memory'; 32779 = 'not_found'; 12345 = 'command_failed' }
    foreach ($k in $want.Keys) {
        $s = Get-Stop { Stop-ForCimCode ([int]$k) }
        Check "code $k" $s.code $want[$k]
    }
    Check-True 'an unknown code is named in the message' ((Get-Stop { Stop-ForCimCode 12345 }).message -like '*12345*')
}
Case 'Get-JobResult: done, a job to follow, or a refusal' 'pure' {
    $r = Get-JobResult ([pscustomobject]@{ ReturnValue = 0 })
    Check 'done' @($r.done, $r.jobId) @($true, '')
    $r = Get-JobResult ([pscustomobject]@{ ReturnValue = 4096; Job = [pscustomobject]@{ InstanceID = 'AABBCCDD-0000-0000-0000-000000000009' } })
    Check 'job' @($r.done, $r.jobId) @($false, 'aabbccdd-0000-0000-0000-000000000009')
    $r = Get-JobResult ([pscustomobject]@{ ReturnValue = 4096 })
    Check 'job without an instance' @($r.done, $r.jobId) @($false, '')
    Check 'refusal' (Get-Stop { Get-JobResult ([pscustomobject]@{ ReturnValue = 32774 }) }).code 'vm_busy'
}
Case 'Stop-ForHyperVError maps by exception type, category and code, never by the message' 'pure' {
    function New-Err($Ex, $Category = 'NotSpecified') { New-Object System.Management.Automation.ErrorRecord($Ex, 'id', [System.Management.Automation.ErrorCategory]$Category, $null) }
    Check 'access (type)' (Get-Stop { Stop-ForHyperVError (New-Err (New-Object UnauthorizedAccessException 'x')) }).code 'access_denied'
    Check 'access (category)' (Get-Stop { Stop-ForHyperVError (New-Err (New-Object InvalidOperationException 'x') 'PermissionDenied') }).code 'access_denied'
    Check 'file' (Get-Stop { Stop-ForHyperVError (New-Err (New-Object System.IO.FileNotFoundException 'x')) }).code 'not_found'
    Check 'folder' (Get-Stop { Stop-ForHyperVError (New-Err (New-Object System.IO.DirectoryNotFoundException 'x')) }).code 'not_found'
    Check 'not found (category)' (Get-Stop { Stop-ForHyperVError (New-Err (New-Object InvalidOperationException 'x') 'ObjectNotFound') }).code 'not_found'
    Check 'exists (category)' (Get-Stop { Stop-ForHyperVError (New-Err (New-Object InvalidOperationException 'x') 'ResourceExists') }).code 'exists'
    $ex = New-Object InvalidOperationException 'busy'
    Add-Member -InputObject $ex -NotePropertyName ErrorCode -NotePropertyValue 32775
    Check 'numeric code' (Get-Stop { Stop-ForHyperVError (New-Err $ex) }).code 'vm_state'
    $ex = New-Object InvalidOperationException 'x'
    Add-Member -InputObject $ex -NotePropertyName ErrorCode -NotePropertyValue 5
    Check 'a code outside Hyper-V''s range' (Get-Stop { Stop-ForHyperVError (New-Err $ex) }).code 'command_failed'
    # words in a message (and its language) decide nothing
    $s = Get-Stop { Stop-ForHyperVError (New-Err (New-Object InvalidOperationException 'The object was not found. Access is denied. Already exists.')) }
    Check 'message words' $s.code 'command_failed'
    Check-True 'the message is kept as display text' ($s.message -like 'The action failed: InvalidOperationException: The object was not found*')
}
Case 'Stop-ForHyperVError on the backend''s own error for a missing disk' 'hyperv' {
    $err = $null
    try { $null = Hyper-V\Get-VHD -Path (Join-Path $script:HvWork 'no-such-disk.vhdx') -ErrorAction Stop } catch { $err = $_ }
    if ($null -eq $err) { throw 'Get-VHD of a missing file did not fail' }
    $s = Get-Stop { Stop-ForHyperVError $err }
    Write-Host "     the missing disk's error: $($err.Exception.GetType().FullName), category $($err.CategoryInfo.Category) -> $($s.code)"
    Check-True 'a refusal, not a crash' ($s.code -in @('not_found', 'command_failed'))
}

# --- paging and trimming
Case 'Limit-Page sorts by name ignoring case, then ID, and pages by cursor' 'pure' {
    $rows = @(
        [ordered]@{ id = '00000000-0000-0000-0000-000000000003'; name = 'b' }
        [ordered]@{ id = '00000000-0000-0000-0000-000000000002'; name = 'a' }
        [ordered]@{ id = '00000000-0000-0000-0000-000000000001'; name = 'A' }
        [pscustomobject]@{ id = '00000000-0000-0000-0000-000000000004'; name = 'C' }
        [ordered]@{ id = '00000000-0000-0000-0000-000000000005'; name = 'd' }
    )
    $names = { param($page) @($page.items | ForEach-Object { $_.id.Substring(35) }) }
    $page1 = Limit-Page $rows '' 2 100000
    Check 'page 1' (& $names $page1) @('1', '2')
    Check 'total' $page1.total 5
    Check 'cursor' $page1.next '00000000-0000-0000-0000-000000000002|a'
    $page2 = Limit-Page $rows $page1.next 2 100000
    Check 'page 2' (& $names $page2) @('3', '4')
    $page3 = Limit-Page $rows $page2.next 2 100000
    Check 'page 3' (& $names $page3) @('5')
    Check 'the end has no cursor' $page3.next $null
    Check 'a cursor past the end' @((Limit-Page $rows '00000000-0000-0000-0000-000000000099|zzz' 2 100000).items).Count 0
    Check 'a cursor that is not one starts at the top' (& $names (Limit-Page $rows 'garbage' 10 100000)) @('1', '2', '3', '4', '5')
    $empty = Limit-Page @() '' 5 1000
    Check 'no rows' @($empty.items).Count 0
    Check 'no rows, no cursor' $empty.next $null
}
Case 'Limit-Page trims a page to the byte limit and keeps at least one row' 'pure' {
    $rows = @(1..40 | ForEach-Object { [ordered]@{ id = ('00000000-0000-0000-0000-{0:D12}' -f $_); name = ('vm{0:D2}-' -f $_) + ('x' * 100) } })
    $page = Limit-Page $rows '' 40 1500
    $json = ConvertTo-Json -InputObject @($page.items) -Compress -Depth 6
    Check-True 'under the limit' ($json.Length -le 1500)
    Check-True 'fewer than asked' (@($page.items).Count -lt 40 -and @($page.items).Count -ge 1)
    Check-True 'a cursor to the rest' ($null -ne $page.next)
    $rest = Limit-Page $rows $page.next 40 1500
    Check 'the next page continues at the next row' @($rest.items)[0].name.Substring(0, 4) ('vm{0:D2}' -f (@($page.items).Count + 1))
    $one = Limit-Page $rows '' 40 10
    Check 'one row even when it alone is over the limit' @($one.items).Count 1
}

# --- paths and space
Case 'Get-PathReason refuses what the plan says and allows a folder of ours' 'pure' {
    $win = [Environment]::GetFolderPath('Windows')
    $pf = [Environment]::GetFolderPath('ProgramFiles')
    $data = [Environment]::GetFolderPath('CommonApplicationData')
    $okFolder = New-HvFolder 'paths'
    Check 'a folder of ours' (Get-PathReason (Join-Path $okFolder 'a.vhdx')) ''
    Check 'a new folder below it' (Get-PathReason (Join-Path $okFolder 'new\deeper\a.vhdx')) ''
    Check-True 'relative' ((Get-PathReason 'a\b.vhdx') -like 'The path must start with a drive letter*')
    Check-True 'a share' ((Get-PathReason '\\srv\share\x.vhdx') -like 'The path must start with a drive letter*')
    foreach ($bad in 'C:\a[1]\x', 'C:\a]\x', 'C:\a`b', 'C:\a*b', 'C:\a?b', 'C:\a"b', 'C:\a<b', 'C:\a|b', 'C:\a:b') {
        Check-True "character in $bad" ((Get-PathReason $bad) -like '*character that is not allowed*')
    }
    Check-True 'a drive that is not a fixed disk' ((Get-PathReason 'Z:\vm\a.vhdx') -ne '')
    Check-True 'Windows' ((Get-PathReason (Join-Path $win 'System32\a.vhdx')) -like '*belongs to Windows*')
    Check-True 'Program Files' ((Get-PathReason (Join-Path $pf 'x\a.vhdx')) -like '*belongs to Windows*')
    Check-True 'ProgramData\Microsoft' ((Get-PathReason (Join-Path $data 'Microsoft\x\a.vhdx')) -like '*belongs to Windows*')
    Check 'Hyper-V''s own default folder' (Get-PathReason (Join-Path $data 'Microsoft\Windows\Hyper-V\Virtual Machines')) ''
    Check 'Hyper-V''s default disk folder' (Get-PathReason (Join-Path $data 'Microsoft\Windows\Virtual Hard Disks\a.vhdx')) ''
    Check-True 'an EasyRMM folder' ((Get-PathReason (Join-Path $okFolder 'EasyRMM\a.vhdx')) -like 'An EasyRMM folder*')
    Check-True 'an EasyPatch folder' ((Get-PathReason (Join-Path $okFolder 'EasyPatch2\a.vhdx')) -like 'An EasyRMM folder*')
    Check-True 'an 8.3 short name' ((Get-PathReason (Join-Path $okFolder 'PROGRA~1\a.vhdx')) -like '*short (8.3) name*')
    # a link (junction) in the path is refused, never followed
    $target = New-HvFolder 'target'
    $link = Join-Path $okFolder 'link'
    $null = cmd.exe /c mklink /J "`"$link`"" "`"$target`""
    Check-True 'a reparse point' ((Get-PathReason (Join-Path $link 'a.vhdx')) -like '*reparse point*')
    Assert-HostPath (Join-Path $okFolder 'ok.vhdx')
    Check 'Assert-HostPath refuses with path_refused' (Get-Stop { Assert-HostPath 'a\b' }).code 'path_refused'
}
Case 'Get-SpaceReserve keeps the larger of 10 percent and 20 GiB free' 'pure' {
    $di = New-Object System.IO.DriveInfo ($script:HvWork.Substring(0, 1))
    $s = Get-SpaceReserve $script:HvWork 0
    Check 'the reserve' $s.reserveBytes ([long][math]::Max([double]($di.TotalSize / 10), [double](20GB)))
    Check-True 'the free space is the volume''s, within what changed while this ran' ([math]::Abs($s.freeBytes - $di.AvailableFreeSpace) -lt 512MB)
    Check 'after a change of nothing' $s.afterBytes $s.freeBytes
    Check 'ok follows the reserve' $s.ok ($s.afterBytes -ge $s.reserveBytes)
    $big = Get-SpaceReserve $script:HvWork 4PB
    Check 'a change too large' $big.ok $false
    Check 'after' $big.afterBytes ($big.freeBytes - 4PB)
    Check 'Assert-SpaceReserve refuses' (Get-Stop { Assert-SpaceReserve $script:HvWork 4PB }).code 'insufficient_space'
    $exact = Get-SpaceReserve $script:HvWork ([long]($s.freeBytes - $s.reserveBytes - 2GB))
    Check 'leaving more than the reserve is fine' $exact.ok $true
}

Case 'Get-SpaceReserve on a fixed volume: 10 percent of a large one, 20 GiB of a small one, whatever the runner has' 'pure' {
    # The volume is replaced by a fixed one, so the answer never depends on the computer's disk (a changed divisor is always caught).
    $origVolume = (Get-Item -Path Function:\Get-VolumeSpace).ScriptBlock
    $global:HvFixedVolume = @{ total = 1TB; free = 500GB }
    function global:Get-VolumeSpace([string]$Path) { return [pscustomobject]@{ total = [long]$global:HvFixedVolume.total; free = [long]$global:HvFixedVolume.free } }
    try {
        $s = Get-SpaceReserve 'C:\x' 0
        Check 'a 1 TiB volume keeps 10 percent' $s.reserveBytes ([long](1TB / 10))
        Check 'free' $s.freeBytes ([long]500GB)
        Check 'a change that leaves the reserve' (Get-SpaceReserve 'C:\x' ([long]390GB)).ok $true
        Check 'a change that eats the reserve' (Get-SpaceReserve 'C:\x' ([long]450GB)).ok $false
        $global:HvFixedVolume = @{ total = 100GB; free = 50GB }
        Check 'a 100 GiB volume keeps 20 GiB' (Get-SpaceReserve 'C:\x' 0).reserveBytes ([long]20GB)
    } finally {
        Set-Item -Path Function:\global:Get-VolumeSpace -Value $origVolume
    }
}

Case 'Get-SpaceReserve takes off what other operations reserved on the same drive letter, and nothing for another letter, a missing key or a bad value' 'pure' {
    $origVolume = (Get-Item -Path Function:\Get-VolumeSpace).ScriptBlock
    $global:HvFixedVolume = @{ total = 1TB; free = 500GB }
    function global:Get-VolumeSpace([string]$Path) { return [pscustomobject]@{ total = [long]$global:HvFixedVolume.total; free = [long]$global:HvFixedVolume.free } }
    $keepP = $global:p
    try {
        $global:p = [pscustomobject]@{}
        Check 'no _reserved parameter is none' (Get-ReservedBytes 'C:\x') ([long]0)
        $global:p = [pscustomobject]@{ _reserved = [pscustomobject]@{} }
        Check 'an empty _reserved is none' (Get-ReservedBytes 'C:\x') ([long]0)
        $global:p = [pscustomobject]@{ _reserved = [pscustomobject]@{ c = [long]100GB; d = [long]50GB; e = 'many'; f = -5 } }
        Check 'the key is the lower-case drive letter' (Get-ReservedBytes 'C:\x') ([long]100GB)
        Check 'a path with an upper-case letter and a deep name' (Get-ReservedBytes 'c:\VMs\a\b.vhdx') ([long]100GB)
        Check 'another drive' (Get-ReservedBytes 'D:\x') ([long]50GB)
        Check 'a drive with no key' (Get-ReservedBytes 'G:\x') ([long]0)
        Check 'a value that is no number' (Get-ReservedBytes 'E:\x') ([long]0)
        Check 'a negative value' (Get-ReservedBytes 'F:\x') ([long]0)
        Check 'an empty path' (Get-ReservedBytes '') ([long]0)
        $s = Get-SpaceReserve 'C:\x' ([long]200GB)
        Check 'the reserved bytes are reported' $s.reservedBytes ([long]100GB)
        Check 'after = free - reserved - own' $s.afterBytes ([long]200GB)
        Check 'this leaves the reserve' $s.ok $true
        # 320 GiB fits the volume alone, but not beside the 100 GiB another operation reserved
        Check 'refused beside the reservation' (Get-SpaceReserve 'C:\x' ([long]320GB)).ok $false
        Check 'the same write on a drive with no reservation' (Get-SpaceReserve 'G:\x' ([long]320GB)).ok $true
        Check 'Assert-SpaceReserve refuses with insufficient_space' (Get-Stop { Assert-SpaceReserve 'C:\x' ([long]320GB) }).code 'insufficient_space'
    } finally {
        $global:p = $keepP
        Set-Item -Path Function:\global:Get-VolumeSpace -Value $origVolume
    }
}

# --- finding an object by ID (needs a Hyper-V backend)
Case 'a name that is a wildcard pattern never finds the wrong VM: lookups go by ID' 'hyperv' {
    $dir = New-HvFolder 'wild'
    $base = New-HvName 'wc'
    $a = Hyper-V\New-VM -Name "$base-a" -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    $b = Hyper-V\New-VM -Name "$base-[ab]" -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    $c = Hyper-V\New-VM -Name "$base-b" -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    # the hazard this guards against: asking for B by its name gives A and C
    $byName = @(Hyper-V\Get-VM -Name "$base-[ab]" | ForEach-Object { $_.Name } | Sort-Object)
    Check 'the cmdlet reads a name as a pattern' $byName @("$base-a", "$base-b")
    $got = Get-TargetVm ([string]$b.Id) ''
    Check 'by ID the right one' $got.Id $b.Id
    Check 'the name is compared exactly' (Get-TargetVm ([string]$b.Id) "$base-[ab]").Name "$base-[ab]"
    Check 'a pattern is not the name of A' (Get-Stop { Get-TargetVm ([string]$a.Id) "$base-[ab]" }).code 'vm_renamed'
    Check 'a different case is a different name' (Get-Stop { Get-TargetVm ([string]$a.Id) "$base-A" }).code 'vm_renamed'
    Check 'an unknown ID' (Get-Stop { Get-TargetVm $guid0 '' }).code 'not_found'
    Check 'a name instead of an ID' (Get-Stop { Get-TargetVm '*' '' }).code 'not_found'
    Check 'a pattern instead of an ID' (Get-Stop { Get-TargetVm "$base-[ab]" '' }).code 'not_found'
    Check 'an empty ID' (Get-Stop { Get-TargetVm '' '' }).code 'not_found'
}
Case 'a virtual switch is found by ID, not by a pattern name' 'hyperv' {
    $base = New-HvName 'sw'
    $a = Hyper-V\New-VMSwitch -Name "$base-a" -SwitchType Private
    $b = Hyper-V\New-VMSwitch -Name "$base-[ab]" -SwitchType Private
    $byName = @(Hyper-V\Get-VMSwitch -Name "$base-[ab]" | ForEach-Object { $_.Name })
    Check 'the cmdlet reads a name as a pattern' $byName @("$base-a")
    Check 'by ID the right one' (Get-TargetSwitch ([string]$b.Id)).Name "$base-[ab]"
    Check 'unknown' (Get-Stop { Get-TargetSwitch $guid0 }).code 'not_found'
    Check 'not an ID' (Get-Stop { Get-TargetSwitch "$base-a" }).code 'not_found'
}
Case 'checkpoints with the same name are told apart by ID' 'hyperv' {
    $dir = New-HvFolder 'cp'
    $vm = Hyper-V\New-VM -Name (New-HvName 'cp') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'same'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'same'
    $snaps = @(Hyper-V\Get-VMSnapshot -VM $vm)
    Check 'two checkpoints' $snaps.Count 2
    Check 'one name' @($snaps | ForEach-Object { $_.Name } | Sort-Object -Unique) @('same')
    Check 'by name the cmdlet cannot tell them apart' @(Hyper-V\Get-VMSnapshot -VM $vm -Name 'same').Count 2
    $first = $snaps | Where-Object { [string]::IsNullOrEmpty([string]$_.ParentSnapshotName) }
    $second = $snaps | Where-Object { -not [string]::IsNullOrEmpty([string]$_.ParentSnapshotName) }
    Check 'the chain' @($first).Count 1
    Check 'the second one''s parent is the first one''s name' ([string]@($second)[0].ParentSnapshotName) 'same'
    Check 'by ID: the first' (Get-TargetCheckpoint ([string]@($first)[0].Id)).Id @($first)[0].Id
    Check 'by ID: the second' (Get-TargetCheckpoint ([string]@($second)[0].Id)).Id @($second)[0].Id
    Check 'unknown' (Get-Stop { Get-TargetCheckpoint $guid0 }).code 'not_found'
    Check 'a name instead of an ID' (Get-Stop { Get-TargetCheckpoint 'same' }).code 'not_found'
}
Case 'an adapter and an integration service are found by the GUID at the end of their ID' 'hyperv' {
    $dir = New-HvFolder 'ad'
    $vm = Hyper-V\New-VM -Name (New-HvName 'ad') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    Hyper-V\Add-VMNetworkAdapter -VM $vm -Name 'nic2'
    $ad = @(Hyper-V\Get-VMNetworkAdapter -VM $vm | Where-Object { $_.Name -ceq 'nic2' })
    Check 'one adapter' $ad.Count 1
    $guid = ([string]$ad[0].Id).Split('\')[-1]
    Check 'adapter by GUID' (Get-TargetAdapter $vm $guid).Name 'nic2'
    Check 'adapter by GUID in lower case' (Get-TargetAdapter $vm $guid.ToLowerInvariant()).Name 'nic2'
    Check 'unknown adapter' (Get-Stop { Get-TargetAdapter $vm $guid0 }).code 'not_found'
    Check 'the adapter name is not an ID' (Get-Stop { Get-TargetAdapter $vm 'nic2' }).code 'not_found'
    $svc = @(Hyper-V\Get-VMIntegrationService -VM $vm)[0]
    $sg = ([string]$svc.Id).Split('\')[-1]
    Check 'service by GUID' (Get-TargetIntegration $vm $sg).Name $svc.Name
    Check 'unknown service' (Get-Stop { Get-TargetIntegration $vm $guid0 }).code 'not_found'
}

# --- states and rows
Case 'a stopped VM, then a started one: guards, waits and the list row' 'hyperv' {
    $dir = New-HvFolder 'row'
    $sw = Hyper-V\New-VMSwitch -Name (New-HvName 'row') -SwitchType Private
    $vm = Hyper-V\New-VM -Name (New-HvName 'row') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir -SwitchName $sw.Name
    Hyper-V\Set-VM -VM $vm -Notes 'EasyRMM:creating:abc'
    $vm = Hyper-V\Get-VM -Id $vm.Id
    Assert-VmOff $vm
    Assert-VmState $vm @('off', 'saved')
    Check 'a state that is not allowed' (Get-Stop { Assert-VmState $vm @('running') }).code 'vm_state'
    Assert-VmChangeable $vm
    Assert-VmNotBusy $vm
    $idx = Get-VmIndex
    $mine = @($idx.Vms | Where-Object { $_.Id -eq $vm.Id })
    Check 'the index has the VM once' $mine.Count 1
    $row = ConvertTo-VmRow $mine[0] $idx
    Check 'id' $row.id ([string]$vm.Id).ToLowerInvariant()
    Check 'name' $row.name $vm.Name
    Check 'state' $row.state 'off'
    Check 'generation' $row.generation 2
    Check 'cpu' $row.cpuCount 1
    Check 'memory' $row.memoryStartup 64MB
    Check 'dynamic memory' $row.dynamicMemory $false
    Check 'clustered' $row.clustered $false
    Check 'incomplete (the creation marker)' $row.incomplete $true
    Check 'busy' $row.busy $false
    Check-True 'a BIOS serial from the provider' ($row.biosSerial -is [string] -and $row.biosSerial -ne '')
    Check-True 'macs is a list' ($row.macs -is [array])
    # run it
    Hyper-V\Start-VM -VM $vm
    $now = Wait-VmState $vm 'running' 30
    Check 'waited until running' (ConvertTo-EnumText $now.State) 'running'
    Check 'Assert-VmOff refuses a running VM' (Get-Stop { Assert-VmOff $now }).code 'vm_must_be_off'
    Assert-VmState $now @('running')
    $t0 = Get-Date
    $still = Wait-VmState $now 'saved' 1
    Check 'a wait gives up at its limit and returns the VM as it is' (ConvertTo-EnumText $still.State) 'running'
    Check-True 'after about a second' (((Get-Date) - $t0).TotalSeconds -ge 0.9 -and ((Get-Date) - $t0).TotalSeconds -lt 20)
    # a dynamic MAC is given when the VM starts; give the provider a few seconds to show it
    $row = $null
    for ($i = 0; $i -lt 20; $i++) {
        $idx = Get-VmIndex
        $row = ConvertTo-VmRow (@($idx.Vms | Where-Object { $_.Id -eq $vm.Id })[0]) $idx
        if (@($row.macs).Count -gt 0) { break }
        Start-Sleep -Seconds 1
    }
    Check 'state' $row.state 'running'
    Check-True 'the heartbeat is snake_case text' ($row.heartbeat -cmatch '^[a-z_]*$')
    foreach ($a in @(Hyper-V\Get-VMNetworkAdapter -VM $vm)) { Write-Host "     the started VM's adapter: MacAddress=$($a.MacAddress) dynamic=$($a.DynamicMacAddressEnabled) heartbeat=$($row.heartbeat)" }
    Check 'a started VM has a MAC' @($row.macs).Count 1
    Check-True 'in the aa:bb form' (@($row.macs)[0] -cmatch '^([0-9a-f]{2}:){5}[0-9a-f]{2}$')
    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
    Check 'off again' (ConvertTo-EnumText (Wait-VmState $vm 'off' 30).State) 'off'
}
Case 'a provider call that returns 0 is done' 'hyperv' {
    $svc = Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName 'Msvm_VirtualSystemManagementService'
    $r = Start-VmmsJob $svc 'GetSummaryInformation' @{ RequestedInformation = [uint32[]](0, 1); SettingData = [ciminstance[]]@() }
    Check 'done at once' @($r.done, $r.jobId) @($true, '')
}

# --- disks
Case 'Get-DiskUse: a template parent in another folder, a checkpoint chain and a DVD ISO' 'hyperv' {
    $tpl = New-HvFolder 'templates'
    $vmDir = New-HvFolder 'vm'
    $loose = New-HvFolder 'loose'
    $isoDir = New-HvFolder 'iso'
    $base = Join-Path $tpl 'base.vhdx'
    $disk = Join-Path $vmDir 'disk.vhdx'
    $orphan = Join-Path $vmDir 'orphan.vhdx'
    $lost = Join-Path $loose 'lost.vhdx'
    $iso = Join-Path $isoDir 'boot.iso'
    $null = Hyper-V\New-VHD -Path $base -SizeBytes 64MB -Dynamic
    $null = Hyper-V\New-VHD -Path $disk -ParentPath $base -Differencing
    $null = Hyper-V\New-VHD -Path $orphan -ParentPath $base -Differencing
    $null = Hyper-V\New-VHD -Path $lost -ParentPath $base -Differencing
    [IO.File]::WriteAllBytes($iso, (New-Object byte[] (1MB)))
    $vm = Hyper-V\New-VM -Name (New-HvName 'du') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $vmDir
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $disk
    Hyper-V\Add-VMDvdDrive -VM $vm -Path $iso
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'before'
    $vm = Hyper-V\Get-VM -Id $vm.Id
    $live = [string]@($vm.HardDrives)[0].Path
    Check-True 'the VM now reads through a differencing disk of the checkpoint' ($live -like '*.avhdx' -and $live -ne $disk)
    $id = ([string]$vm.Id).ToLowerInvariant()
    $kinds = { param($use, $path) @(Get-DiskUsers $use $path | ForEach-Object { $_.kind } | Sort-Object -Unique) }

    $use = Get-DiskUse @($vmDir)
    Check 'the live disk belongs to the VM' (& $kinds $use $live) @('vm')
    Check 'the live disk names the VM''s ID' @(Get-DiskUsers $use $live)[0].id $id
    Check 'the disk under it is its parent, the checkpoint''s disk, and the parent of the live one' (& $kinds $use $disk) @('checkpoint', 'child', 'parent')
    Check 'the checkpoint is named' @(Get-DiskUsers $use $disk | Where-Object { $_.kind -eq 'checkpoint' })[0].name 'before'
    Check 'the template in the other folder is reached through the chain, and by the unattached disk of a scanned folder' (& $kinds $use $base) @('child', 'parent')
    Check 'the DVD ISO is the VM''s' (& $kinds $use $iso) @('dvd')
    Check 'an unattached disk is no one''s' @(Get-DiskUsers $use $orphan).Count 0
    Check 'nothing was cut off' $use.Truncated $false
    # a disk in a folder nobody scans is not found, and says so by being absent
    $kindsOfBase = & $kinds $use $base
    Check-True 'the disk in the unscanned folder is not named as a child' (@(Get-DiskUsers $use $base | Where-Object { $_.name -eq $lost }).Count -eq 0)
    $use2 = Get-DiskUse @($vmDir, $loose)
    Check-True 'scanning its folder finds it' (@(Get-DiskUsers $use2 $base | Where-Object { $_.name -eq $lost }).Count -eq 1)
    Check 'a path nobody uses' @(Get-DiskUsers $use (Join-Path $vmDir 'nothing.vhdx')).Count 0
    Check 'lookup ignores case' @(Get-DiskUsers $use $base.ToUpperInvariant()).Count @(Get-DiskUsers $use $base).Count
}

# --- what only the stand-in can show
Case 'Get-VM, Get-VMSwitch and the CIM calls reach the stand-ins (the real ones are never called)' 'standin' {
    Check 'Get-VM' (Get-HvCommandSource 'Get-VM') 'stand-in'
    Check 'New-VMSwitch' (Get-HvCommandSource 'New-VMSwitch') 'stand-in'
    Check 'Get-CimInstance proxy' (Get-Command Get-CimInstance).Source 'Hyper-V'
    $vm = Hyper-V\New-VM -Name (New-HvName 'si') -Generation 2 -MemoryStartupBytes 64MB -NoVHD
    Check-True 'the object is a stand-in' (@($vm.PSObject.TypeNames) -contains 'EasyRMM.StandIn.VirtualMachine')
    Check 'a CIM query outside the provider goes to the real cmdlet' ([int](Get-CimInstance -ClassName Win32_OperatingSystem).BuildNumber -gt 0) $true
}
Case 'Assert-VmChangeable refuses a clustered or a shielded VM' 'standin' {
    $vm = Hyper-V\New-VM -Name (New-HvName 'cl') -Generation 2 -MemoryStartupBytes 64MB -NoVHD
    Assert-VmChangeable $vm
    $vm.IsClustered = $true
    Check 'clustered' (Get-Stop { Assert-VmChangeable $vm }).code 'clustered_vm'
    $vm.IsClustered = $false
    $vm.Shielded = $true
    Check 'shielded' (Get-Stop { Assert-VmChangeable $vm }).code 'shielded_vm'
}
Case 'Test-VmBusy follows the secondary operational status, as an enum' 'standin' {
    $vm = Hyper-V\New-VM -Name (New-HvName 'busy') -Generation 2 -MemoryStartupBytes 64MB -NoVHD
    Check 'idle' (Test-VmBusy $vm) $false
    $vm.SecondaryOperationalStatus = @([Microsoft.HyperV.PowerShell.VMOperationalStatus]::Ok)
    Check 'Ok is idle' (Test-VmBusy $vm) $false
    $vm.SecondaryOperationalStatus = @([Microsoft.HyperV.PowerShell.VMOperationalStatus]::MergingDisks)
    Check 'merging' (Test-VmBusy $vm) $true
    Check 'Assert-VmNotBusy' (Get-Stop { Assert-VmNotBusy $vm }).code 'vm_busy'
}
Case 'Start-VmmsJob: a job to follow, and each refusal the provider gives' 'standin' {
    $svc = Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName 'Msvm_VirtualSystemManagementService'
    Set-StandInCimResult 'DestroySystem' 4096 'AABBCCDD-0000-0000-0000-00000000000A'
    $r = Start-VmmsJob $svc 'DestroySystem' @{}
    Check 'a job' @($r.done, $r.jobId) @($false, 'aabbccdd-0000-0000-0000-00000000000a')
    Set-StandInCimResult 'DestroySystem' 32775
    Check 'a refusal' (Get-Stop { Start-VmmsJob $svc 'DestroySystem' @{} }).code 'vm_state'
    Set-StandInCimResult 'DestroySystem' 32769
    Check 'access' (Get-Stop { Start-VmmsJob $svc 'DestroySystem' @{} }).code 'access_denied'
}
Case 'an external switch and its adapter, which a runner must not create' 'standin' {
    $sw = Hyper-V\New-VMSwitch -Name (New-HvName 'ext') -NetAdapterName 'Ethernet'
    Check 'type' (ConvertTo-EnumText $sw.SwitchType) 'external'
    Check 'found by ID' (Get-TargetSwitch ([string]$sw.Id)).Name $sw.Name
}
Case 'the model gives a MAC only to a started VM, and the index reads it' 'standin' {
    $sw = Hyper-V\New-VMSwitch -Name (New-HvName 'mac') -SwitchType Private
    $vm = Hyper-V\New-VM -Name (New-HvName 'mac') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -SwitchName $sw.Name
    $idx = Get-VmIndex
    Check 'no MAC before start' @((ConvertTo-VmRow (@($idx.Vms | Where-Object { $_.Id -eq $vm.Id })[0]) $idx).macs).Count 0
}

# --- what only the real module can show
Case 'the stand-ins'' enum list is the real module''s, name for name and value for value, for every enum they or the cases use' 'real' {
    # every enum the stand-ins and the cases name, found in their own text
    $used = @{}
    foreach ($t in 'VMState', 'VMHeartbeatStatus', 'VMOperationalStatus', 'VMReplicationHealthState', 'VMReplicationState', 'VMSwitchType') { $used["Microsoft.HyperV.PowerShell.$t"] = $true }
    foreach ($f in @((Join-Path $PSScriptRoot '..\standins.ps1'), $PSCommandPath)) {
        foreach ($m in [regex]::Matches((Get-Content -LiteralPath $f -Raw), '\[(Microsoft\.(?:HyperV|Vhd)\.PowerShell\.\w+)\]::')) { $used[$m.Groups[1].Value] = $true }
    }
    # the real types, by reflection (some are not public, so a type name alone does not find them)
    $real = @{}
    foreach ($a in [AppDomain]::CurrentDomain.GetAssemblies()) {
        if ($a.GetName().Name -notmatch '^Microsoft\.(HyperV|Vhd)\.PowerShell') { continue }
        $types = @()
        try { $types = $a.GetTypes() } catch [System.Reflection.ReflectionTypeLoadException] { $types = @($_.Exception.Types | Where-Object { $_ }) }
        foreach ($t in $types) { if ($t.IsEnum) { $real[$t.FullName] = $t } }
    }
    $bad = @()
    $info = @()
    foreach ($line in (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\enums.txt'))) {
        if (-not $line.Trim()) { continue }
        $f = $line.Split('|')
        $type = $real[$f[0]]
        if ($null -eq $type) { $msg = "$($f[0]) is not a type of this runner's module"; if ($used.ContainsKey($f[0])) { $bad += $msg } else { $info += $msg }; continue }
        $want = @($f[3].Split(',') | Sort-Object)
        $got = @([Enum]::GetNames($type) | ForEach-Object { "$_=$([Convert]::ToInt64([Enum]::Parse($type, $_)))" } | Sort-Object)
        if (($want -join ',') -ne ($got -join ',')) {
            $msg = "$($f[0]) differs: only in the capture [$((@($want | Where-Object { $got -notcontains $_ })) -join ',')], only here [$((@($got | Where-Object { $want -notcontains $_ })) -join ',')]"
            if ($used.ContainsKey($f[0])) { $bad += $msg } else { $info += $msg }
        }
    }
    Write-Host "     compared $($used.Count) used enums strictly; $($info.Count) others differ or are internal"
    foreach ($m in $info) { Write-Host "     (not used, not compared) $m" }
    foreach ($u in $used.Keys) { if (-not $real.ContainsKey($u)) { $bad += "$u (used) is not in the runner's module" } }
    if ($bad.Count -gt 0) { throw ($bad -join "`n    ") }
}
