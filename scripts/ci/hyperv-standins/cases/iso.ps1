# Cases for the Hyper-V image scripts (ADR-0117, WP-I): the generated files in server/internal/winmod/hyperv/transfer/scripts (iso_*), the library
# functions in transfer/src/lib.txt, and the steps of iso_fetch in transfer/src/steps.psm1. Dot-sourced by scripts/ci/test-hyperv-helpers.ps1.
#
#   pure     the rules of an address, of a name and of the partial file (strings and addresses only)
#   standin  the steps of a download on the stand-in model of BITS (standins.d/iso.ps1): the job's ID is written down, a resume resolves the job by that ID
#            only, a job that cannot be found is unknown, a hash that does not match is never a name, the rename is last
#   real     the scripts on a hosted runner's Hyper-V: the refusals before anything is written, and attach, eject, list and delete on a real machine
#            (a machine of generation 2 with no disk) and an image file of zeros; a move that is open in the journal
#
# A download over the internet through the lab NAT is not here: it is proven on the test host, with a real address.

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'transfer'
$isoRepo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$isoSteps = Join-Path $isoRepo 'server/internal/winmod/hyperv/transfer/src/steps.psm1'
$isoHash = '9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08'

# ---- pure ----
Case 'iso: an address that is not https, has a user name, another port, a number or an internal name is refused; a plain address is not' 'pure' {
    foreach ($u in @('http://downloads.example.org/x.iso', 'ftp://downloads.example.org/x.iso', 'https://user:pass@downloads.example.org/x.iso', 'https://downloads.example.org:8443/x.iso',
            'https://127.0.0.1/x.iso', 'https://93.184.216.34/x.iso', 'https://2130706433/x.iso', 'https://[::1]/x.iso', 'https://localhost/x.iso', 'https://fileserver/x.iso',
            'https://nas.local/x.iso', 'https://mirror.internal/x.iso', 'not an address', ('https://downloads.example.org/' + ('a' * 2100)))) {
        Check-True ('refused: ' + $u.Substring(0, [math]::Min(40, $u.Length))) ((Get-IsoUrlReason $u) -ne '')
    }
    foreach ($u in @('https://downloads.example.org/x.iso', 'https://cafe.be/a.iso', 'https://dl.fedoraproject.org:443/a.iso?x=1')) { Check ('accepted: ' + $u) (Get-IsoUrlReason $u) '' }
}
Case 'iso: only a global unicast address is a place a download may come from (the SSRF table)' 'pure' {
    foreach ($a in @('0.0.0.0', '127.0.0.1', '10.1.2.3', '172.16.0.1', '172.31.255.255', '192.168.1.1', '169.254.169.254', '100.64.0.1', '100.127.255.255', '192.0.2.5', '198.18.0.1',
            '198.51.100.7', '203.0.113.9', '224.0.0.1', '240.0.0.1', '255.255.255.255', '::1', 'fe80::1', 'fc00::1', 'fd12:3456::1', 'ff02::1', '::ffff:127.0.0.1', '::ffff:10.0.0.1',
            '64:ff9b::7f00:1', '2001:db8::1', '2002:7f00:1::1', '2001::1', '3fff::1')) {
        Check-True ('refused: ' + $a) ((Get-IsoAddressReason ([System.Net.IPAddress]::Parse($a))) -ne '')
    }
    foreach ($a in @('8.8.8.8', '93.184.216.34', '172.15.255.255', '172.32.0.1', '100.63.255.255', '100.128.0.1', '198.20.0.1', '2606:4700:4700::1111', '2a00:1450:4001::200e', '::ffff:8.8.8.8')) {
        Check ('accepted: ' + $a) (Get-IsoAddressReason ([System.Net.IPAddress]::Parse($a))) ''
    }
    Check-True 'a name that resolves to the machine itself is refused' ((Get-IsoHostReason 'localhost') -ne '')
}
Case 'iso: the name of an image, and the partial file that is never an image' 'pure' {
    foreach ($n in @('win11.iso', 'Windows Server 2025 (x64).iso', 'ubuntu-24.04.1_amd64.iso')) { Check ('accepted: ' + $n) (Get-IsoNameReason $n) '' }
    foreach ($n in @('', 'a.vhdx', 'a.iso.exe', 'win.part.iso', 'WIN.PART.ISO', 'a..b.iso', '-a.iso', 'a/b.iso', 'a\b.iso', 'a*.iso', 'a:b.iso', (('a' * 100) + '.iso'))) {
        Check-True ('refused: ' + $n) ((Get-IsoNameReason $n) -ne '')
    }
    $op = '3f2a9c1e-0000-4000-8000-000000000001'
    $d = New-HvFolder 'iso-name'
    $final = Join-Path $d 'win.iso'
    Check 'the staging folder' (Get-IsoStage $final $op) (Join-Path $d '.easyrmm-partial-3f2a9c1e')
    Check 'the partial file' (Get-IsoPartPath $final $op) (Join-Path (Join-Path $d '.easyrmm-partial-3f2a9c1e') 'win.part.iso')
    Check-True 'every other action refuses the partial file' ((Get-PathReason (Get-IsoPartPath $final $op)) -like '*still being written*')
    Check 'a cleaner may name it' (Get-PathReason (Get-IsoPartPath $final $op) $true) ''
    Check 'a move of any kind is a move' @((Test-IsoMoveKind 'storage_move'), (Test-IsoMoveKind 'live_migrate'), (Test-IsoMoveKind 'write'), (Test-IsoMoveKind 'iso_fetch')) @($true, $true, $false, $false)
}

# ---- standin: the steps of iso_fetch on the model of BITS ----
function New-IsoEntry([string]$Dir, [string]$Sha) {
    $steps = @()
    $i = 0
    foreach ($d in @(@{ name = 'download'; writing = $true; rollback = 'delete_iso_part' }, @{ name = 'complete' }, @{ name = 'hash'; onFail = 'end' }, @{ name = 'promote'; atomic = $true })) { $steps += (New-OpStepObject $i $d); $i++ }
    $op = [guid]::NewGuid().ToString()
    return [pscustomobject][ordered]@{
        opId = $op; kind = 'iso_fetch'; action = 'iso_fetch'; steps = @($steps); outputs = @()
        params = [pscustomobject][ordered]@{ finalUrl = 'https://downloads.example.org/a.iso'; sha256 = $Sha; path = (Join-Path $Dir 'a.iso'); sizeBytes = 8 }
    }
}
# What the steps need that is not in a case: the steps themselves, no registry write, and a name that resolves (the lab's NAT is not here). Put back after.
function Use-IsoStepStubs([scriptblock]$Body) {
    $saved = @{}
    foreach ($n in @('Save-OpEntry', 'Get-IsoHostReason', 'Write-IsoRecord')) { $saved[$n] = (Get-Item -LiteralPath ('function:global:' + $n)).ScriptBlock }
    try {
        $null = Import-HvFunctions $isoSteps
        function global:Save-OpEntry($E, [bool]$Progress) { return $E }
        function global:Get-IsoHostReason([string]$HostName) { return '' }
        function global:Write-IsoRecord([string]$Path, $Record) { $global:IsoRecordWritten = $Record }
        & $Body
    } finally {
        foreach ($n in $saved.Keys) { Set-Item -LiteralPath ('function:global:' + $n) -Value $saved[$n] }
    }
}
Case 'iso steps: the download makes one job, writes down its ID, the partial file and its folder first, and gives the runner the ID' 'standin' {
    $dir = New-HvFolder 'iso-dl'
    Use-IsoStepStubs {
        $e = New-IsoEntry $dir $isoHash
        $r = Invoke-Step-iso_fetch-download $e $e.steps[0] $null
        Check 'the runner is given a BITS job ID' $r.jobKind 'bits'
        Check-True 'the ID is a GUID' ([guid]::Empty -ne [guid]$r.jobId)
        $job = Get-BitsTransfer -JobId ([guid]$r.jobId) -AllUsers
        Check 'the job downloads from the address that was read' $job.Source 'https://downloads.example.org/a.iso'
        Check 'into a partial file in a staging folder of its own' $job.Destination (Get-IsoPartPath $e.params.path $e.opId)
        Check 'the outputs are written down' @($e.outputs | ForEach-Object { $_.kind }) @('stagingFolder', 'stagedFile', 'bitsJob')
        Check 'the job ID is an output too' $e.outputs[2].value $r.jobId
        Check 'the file under its name is not there' (Test-Path -LiteralPath $e.params.path) $false
    }
}
Case 'iso steps: a resume watches the same job by its ID while it goes; a job that is gone, or ended in an error, starts the step again; nothing is done for it' 'standin' {
    $dir = New-HvFolder 'iso-resume'
    Use-IsoStepStubs {
        $null = Use-HvLib 'ops'
        $e = New-IsoEntry $dir $isoHash
        $r = Invoke-Step-iso_fetch-download $e $e.steps[0] $null
        $step = $e.steps[0]
        Set-Prop $step 'jobId' $r.jobId
        Set-Prop $step 'jobKind' 'bits'
        Set-Prop $step 'state' 'interrupted'
        Reset-StepForResume $e $step
        Check 'a job that still goes is watched again' $step.state 'running'
        Check 'by the same ID' $step.jobId $r.jobId
        Check 'the attempt is the same' $step.attempt 1
        # the transfer was killed with the agent: the job ended in an error
        Set-StandInBitsJob $r.jobId 'Error'
        Set-Prop $step 'state' 'interrupted'
        Reset-StepForResume $e $step
        Check 'a job in an error is not resumed' $step.state 'pending'
        Check 'the step goes round again' $step.attempt 2
        Check 'and has no job ID' $step.jobId $null
        # the job cannot be found at all: not done and not failed, the step is started again and the person decides on the record
        Set-StandInBitsJob $r.jobId 'Gone'
        Set-Prop $step 'jobId' $r.jobId
        Set-Prop $step 'jobKind' 'bits'
        Set-Prop $step 'state' 'interrupted'
        Reset-StepForResume $e $step
        Check 'a job that is not found is not running' $step.state 'pending'
        # and the next try removes the errored job by the ID written down for it and makes a new one
        $r2 = Invoke-Step-iso_fetch-download $e $step $null
        Check-True 'a new job' ($r2.jobId -ne $r.jobId)
    }
}
Case 'iso steps: complete finds the job by the ID in the step; a job that cannot be found, or has not finished, is job_unknown and never done' 'standin' {
    $dir = New-HvFolder 'iso-complete'
    Use-IsoStepStubs {
        $e = New-IsoEntry $dir $isoHash
        $r = Invoke-Step-iso_fetch-download $e $e.steps[0] $null
        Set-Prop $e.steps[0] 'jobId' $r.jobId
        Check 'a job that is running' (Get-Stop { Invoke-Step-iso_fetch-complete $e $e.steps[1] $null }).code 'job_unknown'
        Set-StandInBitsJob $r.jobId 'Gone'
        Check 'a job that is gone, and no file' (Get-Stop { Invoke-Step-iso_fetch-complete $e $e.steps[1] $null }).code 'job_unknown'
        $e2 = New-IsoEntry $dir $isoHash
        Check 'no ID was written down' (Get-Stop { Invoke-Step-iso_fetch-complete $e2 $e2.steps[1] $null }).code 'job_unknown'
        $r3 = Invoke-Step-iso_fetch-download $e2 $e2.steps[0] $null
        Set-Prop $e2.steps[0] 'jobId' $r3.jobId
        Set-StandInBitsJob $r3.jobId 'Transferred' ([System.Text.Encoding]::ASCII.GetBytes('isobytes'))
        $done = Invoke-Step-iso_fetch-complete $e2 $e2.steps[1] $null
        Check 'a finished job is completed' $done.done $true
        Check 'and the partial file is there' (Test-Path -LiteralPath (Get-IsoPartPath $e2.params.path $e2.opId) -PathType Leaf) $true
        Check 'the file under its name is still not' (Test-Path -LiteralPath $e2.params.path) $false
        Check 'a second try finds the file and no job, and is done' (Invoke-Step-iso_fetch-complete $e2 $e2.steps[1] $null).done $true
    }
}
Case 'iso steps: a hash that does not match deletes the file and is never a name; a hash that does is renamed, once, with the file that was hashed' 'standin' {
    $dir = New-HvFolder 'iso-hash'
    Use-IsoStepStubs {
        $bytes = [System.Text.Encoding]::ASCII.GetBytes('isobytes')
        $sha = [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
        # a different file
        $bad = New-IsoEntry $dir $isoHash
        $part = Get-IsoPartPath $bad.params.path $bad.opId
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $part)
        [IO.File]::WriteAllBytes($part, $bytes)
        Check 'a mismatch is refused' (Get-Stop { Work-iso_fetch-hash $bad $bad.steps[2] $null }).code 'iso_hash_mismatch'
        Check 'the file is gone' (Test-Path -LiteralPath $part) $false
        Check 'and no name was made' (Test-Path -LiteralPath $bad.params.path) $false
        Check 'promote does not take what was not checked' (Get-Stop { Invoke-Step-iso_fetch-promote $bad $bad.steps[3] $null }).code 'iso_hash_mismatch'
        # the right file
        $ok = New-IsoEntry $dir $sha
        $part = Get-IsoPartPath $ok.params.path $ok.opId
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $part)
        [IO.File]::WriteAllBytes($part, $bytes)
        $w = Work-iso_fetch-hash $ok $ok.steps[2] $null
        Check 'the hash is the file''s' $w.sha256 $sha
        Set-Prop $ok.steps[2] 'workResult' $w
        # a file that changed after it was hashed is not used
        (Get-Item -LiteralPath $part).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-1)
        Check 'a file that changed is refused' (Get-Stop { Invoke-Step-iso_fetch-promote $ok $ok.steps[3] $null }).code 'iso_hash_mismatch'
        Check 'and is not renamed' (Test-Path -LiteralPath $ok.params.path) $false
        $w = Work-iso_fetch-hash $ok $ok.steps[2] $null
        Set-Prop $ok.steps[2] 'workResult' $w
        Check 'not done before it is promoted' (Test-Step-iso_fetch-promote $ok $ok.steps[3] $null) 'notdone'
        $p = Invoke-Step-iso_fetch-promote $ok $ok.steps[3] $null
        Check 'promoted' $p.done $true
        Check 'the image has its name' ([IO.File]::ReadAllBytes($ok.params.path)) $bytes
        Check 'the partial file is gone' (Test-Path -LiteralPath $part) $false
        Check 'the record of the check was made' $global:IsoRecordWritten.sha256 $sha
        Check 'a later look finds it done' (Test-Step-iso_fetch-promote $ok $ok.steps[3] $null) 'done'
    }
}
Case 'iso steps: Roll back removes the job by its ID and the partial file, and nothing else' 'standin' {
    $dir = New-HvFolder 'iso-undo'
    Use-IsoStepStubs {
        $e = New-IsoEntry $dir $isoHash
        $r = Invoke-Step-iso_fetch-download $e $e.steps[0] $null
        $part = Get-IsoPartPath $e.params.path $e.opId
        [IO.File]::WriteAllBytes($part, [byte[]](1, 2, 3))
        $other = Join-Path $dir 'other.iso'
        [IO.File]::WriteAllBytes($other, [byte[]](1, 2, 3))
        Undo-delete_iso_part $e $e.steps[0] @()
        Check 'the job is gone' ($null -eq (Get-BitsTransfer -JobId ([guid]$r.jobId) -AllUsers -ErrorAction SilentlyContinue)) $true
        Check 'the partial file is gone' (Test-Path -LiteralPath $part) $false
        Check 'its folder is gone' (Test-Path -LiteralPath (Get-IsoStage $e.params.path $e.opId)) $false
        Check 'another image is not touched' (Test-Path -LiteralPath $other) $true
    }
}

# ---- real: the scripts ----
$isoRoot = Join-Path ([Environment]::GetEnvironmentVariable('SystemDrive') + '\') ('hvci-iso-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
if ($script:HvBackend -eq 'real') { $null = New-Item -ItemType Directory -Force -Path $isoRoot }
function Invoke-Iso([string]$Action, [hashtable]$Q) { return (Invoke-HvScript 'transfer' $Action $Q) }
function Assert-IsoCode([string]$What, $R, [string]$Code) { Check $What (Get-HvCode $R) $Code }
function Assert-IsoOk([string]$What, $R) { if ($R.ok -ne $true) { throw "$What refused: $($R.error.code): $($R.error.message)" } }
function New-IsoVm { return (Hyper-V\New-VM -Name (New-HvName 'iso') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'iso-vm')) }

Case 'iso_fetch: every refusal comes before anything is written or any operation exists' 'real' {
    $q = @{ url = 'https://downloads.example.org/a.iso'; sha256 = $isoHash; path = (Join-Path $isoRoot 'a.iso'); opId = [guid]::NewGuid().ToString() }
    Assert-IsoCode 'http' (Invoke-Iso 'iso_fetch' ($q + @{ url = 'http://downloads.example.org/a.iso' })) 'url_refused'
    Assert-IsoCode 'another port' (Invoke-Iso 'iso_fetch' ($q + @{ url = 'https://downloads.example.org:8443/a.iso' })) 'url_refused'
    Assert-IsoCode 'a user name' (Invoke-Iso 'iso_fetch' ($q + @{ url = 'https://u:p@downloads.example.org/a.iso' })) 'url_refused'
    Assert-IsoCode 'an address of numbers' (Invoke-Iso 'iso_fetch' ($q + @{ url = 'https://127.0.0.1/a.iso' })) 'url_refused'
    Assert-IsoCode 'a name of this machine' (Invoke-Iso 'iso_fetch' ($q + @{ url = 'https://localhost/a.iso' })) 'url_refused'
    Assert-IsoCode 'a hash that is not 64 digits' (Invoke-Iso 'iso_fetch' ($q + @{ sha256 = 'abc' })) 'invalid_params'
    Assert-IsoCode 'a partial name' (Invoke-Iso 'iso_fetch' ($q + @{ path = (Join-Path $isoRoot 'a.part.iso') })) 'invalid_params'
    Assert-IsoCode 'a folder that is not there' (Invoke-Iso 'iso_fetch' ($q + @{ path = (Join-Path (Join-Path $isoRoot 'nowhere') 'a.iso') })) 'not_found'
    Assert-IsoCode 'no operation ID' (Invoke-Iso 'iso_fetch' @{ url = $q.url; sha256 = $isoHash; path = $q.path }) 'invalid_params'
    [IO.File]::WriteAllBytes((Join-Path $isoRoot 'there.iso'), (New-Object byte[] 16))
    Assert-IsoCode 'a name that is there' (Invoke-Iso 'iso_fetch' ($q + @{ path = (Join-Path $isoRoot 'there.iso') })) 'exists'
    Check 'nothing was made' @(Get-ChildItem -LiteralPath $isoRoot -Force | Where-Object { $_.Name.StartsWith('.easyrmm-partial-') }).Count 0
    Check 'no operation was made' (Test-IsoOpKnown $q.opId) $false
}
Case 'iso: attach, list, eject and delete on a real machine; the refusals are before any change' 'real' {
    $vm = New-IsoVm
    $vm2 = New-IsoVm
    $iso = Join-Path $isoRoot 'dvd.iso'
    $part = Join-Path $isoRoot 'dvd.part.iso'
    [IO.File]::WriteAllBytes($iso, (New-Object byte[] 4096))
    [IO.File]::WriteAllBytes($part, (New-Object byte[] 4096))
    $a = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; path = $iso }
    Assert-IsoCode 'an image that is not there' (Invoke-Iso 'iso_attach' ($a + @{ path = (Join-Path $isoRoot 'none.iso') })) 'iso_missing'
    Assert-IsoCode 'a partial download' (Invoke-Iso 'iso_attach' ($a + @{ path = $part })) 'file_type'
    Assert-IsoCode 'a machine by a wrong name' (Invoke-Iso 'iso_attach' ($a + @{ vmName = 'nope' })) 'vm_renamed'
    Assert-IsoCode 'a machine that is not there' (Invoke-Iso 'iso_attach' ($a + @{ vmId = [guid]::NewGuid().ToString() })) 'not_found'
    Assert-IsoCode 'eject with no image' (Invoke-Iso 'iso_eject' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }) 'not_found'
    # a move that is open on the machine
    $moveId = [guid]::NewGuid().ToString()
    $null = New-OpJournal $moveId 'storage_move' 'vm_move_storage' ([string]$vm.Id) ([string]$vm.Name) @('vm') ([pscustomobject]@{ path = 'D:\x' }) @() '' '' $null 'test'
    try {
        Assert-IsoCode 'attach while a move is open' (Invoke-Iso 'iso_attach' $a) 'iso_move_open'
        Check 'nothing was put in a drive' @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives).Count 0
        Assert-IsoOk 'another machine is not blocked by it' (Invoke-Iso 'iso_attach' ($a + @{ vmId = ([string]$vm2.Id); vmName = [string]$vm2.Name }))
        Assert-IsoOk 'eject there' (Invoke-Iso 'iso_eject' @{ vmId = ([string]$vm2.Id); vmName = [string]$vm2.Name })
    } finally {
        Remove-OpSubKey ('Ops\' + $moveId)
        Remove-HostHold $moveId
    }
    Assert-IsoOk 'attach' (Invoke-Iso 'iso_attach' $a)
    Check 'the image is in a drive' @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives | ForEach-Object { [string]$_.Path }) @($iso)
    Assert-IsoOk 'the same request again changes nothing' (Invoke-Iso 'iso_attach' $a)
    Check 'still one drive' @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives).Count 1
    Assert-IsoCode 'an image that is in another machine' (Invoke-Iso 'iso_attach' ($a + @{ vmId = ([string]$vm2.Id); vmName = [string]$vm2.Name })) 'iso_mounted'
    Assert-IsoCode 'delete while a machine has it' (Invoke-Iso 'iso_delete' @{ path = $iso; _registeredVmIds = '' }) 'iso_mounted'
    Check 'the file is there' (Test-Path -LiteralPath $iso) $true
    $l = Invoke-Iso 'iso_list' @{ path = $isoRoot }
    Assert-IsoOk 'list' $l
    $row = @($l.data.items | Where-Object { $_.name -eq 'dvd.iso' })[0]
    Check 'the list names the machine by its ID' @($row.mountedOn | ForEach-Object { $_.vmId }) @(([string]$vm.Id).ToLowerInvariant())
    Check 'a partial download is not listed' @($l.data.items | Where-Object { $_.name -like '*.part.iso' }).Count 0
    Check 'its hash is not claimed' $row.verified $false
    Assert-IsoOk 'eject' (Invoke-Iso 'iso_eject' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name })
    Check 'the drive is empty' @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives | ForEach-Object { [string]$_.Path }) @('')
    Assert-IsoCode 'a partial download is not deleted here' (Invoke-Iso 'iso_delete' @{ path = $part; _registeredVmIds = '' }) 'file_type'
    Assert-IsoCode 'no list of machines, no delete' (Invoke-Iso 'iso_delete' @{ path = $iso }) 'command_failed'
    Assert-IsoOk 'delete' (Invoke-Iso 'iso_delete' @{ path = $iso; _registeredVmIds = '' })
    Check 'the file is gone' (Test-Path -LiteralPath $iso) $false
    Assert-IsoCode 'a file that is gone' (Invoke-Iso 'iso_delete' @{ path = $iso; _registeredVmIds = '' }) 'not_found'
}
