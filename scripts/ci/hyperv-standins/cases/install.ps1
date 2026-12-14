# Cases for the agent install (ADR-0104, plan section 7; server/internal/winmod/hyperv/install/src/lib.txt and its generated scripts).
# Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# There is no guest here: the three functions that run inside a guest run in this process, as the fake PowerShell Direct session of a case
# runs them, against a folder of the case's own and a registry key of the case's own (the options a host's script never sends). What a
# case proves:
#   * the six steps of the install, each cut after it (the block stops as if its process had died): no token file exists after a cut
#     before the token is written, the cleanup timer exists from the second step on, and the token is in no file but t.dat, no task and
#     no progress value;
#   * run.ps1: the token file is deleted before the installer runs, the installer gets the token only in its environment, and a failed
#     installer leaves no token file, no folder and no task;
#   * the clean-up removes one install's leftovers and nobody else's;
#   * the preflight names the step that is red;
#   * the host's call: one session by VM ID, the block as the function's own text, the password only as a credential, the token only as
#     bytes, and no secret in the journal entry;
#   * what a guest writes is cut and stripped, and a session's failure is told apart by the pre-checks and the error's number;
#   * on the runner's real Hyper-V, a VM with no operating system: the probe, the status and the refusals before anything is written.

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'install'
$inRepo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))

$inTokenText = 'ert_TESTTOKEN-' + [guid]::NewGuid().ToString('N')
$inPasswordText = 'P@ss-' + [guid]::NewGuid().ToString('N')
$inRoot = New-HvFolder 'install'

function New-InGuest([string]$Label) {
    $id = [guid]::NewGuid().ToString()
    $key = 'HKLM:\SOFTWARE\EasyRMM-CI-' + $Label + '-' + $id.Substring(0, 8)
    $null = New-Item -Path $key -Force
    $temp = Join-Path $inRoot ($Label + '-' + $id.Substring(0, 8))
    $null = New-Item -ItemType Directory -Force -Path $temp
    return [pscustomobject]@{ Id = $id; Short = $id.Substring(0, 8); Key = $key; Temp = $temp; Dir = (Join-Path $temp ('EasyRMM-install-' + $id.Substring(0, 8))) }
}
function Remove-InGuest($G) {
    foreach ($n in @(('EasyRMM-Install-' + $G.Short), ('EasyRMM-InstallClean-' + $G.Short))) {
        Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $G.Key -Recurse -Force -ErrorAction SilentlyContinue
}
function Get-InTask($G, [string]$Which) {
    $name = 'EasyRMM-Install-' + $G.Short
    if ($Which -eq 'clean') { $name = 'EasyRMM-InstallClean-' + $G.Short }
    return @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -ceq $name })
}
function Get-InProgress($G) {
    $v = Get-ItemProperty -LiteralPath $G.Key -Name 'EasyRMMInstall' -ErrorAction SilentlyContinue
    if ($null -eq $v) { return $null }
    return ([string]$v.EasyRMMInstall | ConvertFrom-Json)
}
function Invoke-InBlock($G, [string]$Cut, [byte[]]$Bytes) {
    $opt = @{ TempRoot = $G.Temp; KvpKey = $G.Key; DryRun = $true }
    return (Invoke-GuestInstallBlock $G.Id 'https://rmm.example.test:8443' ('AB' * 32) $Bytes $Cut $opt)
}
# Where does the token's text appear? The files of the install folder, the progress value and every task of the install, as text.
function Find-InToken($G, [string]$Text) {
    $where = @()
    if (Test-Path -LiteralPath $G.Dir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $G.Dir -File -Force)) {
            if ([System.IO.File]::ReadAllText($f.FullName).Contains($Text)) { $where += $f.Name }
        }
    }
    $v = Get-ItemProperty -LiteralPath $G.Key -Name 'EasyRMMInstall' -ErrorAction SilentlyContinue
    if ($null -ne $v -and ([string]$v.EasyRMMInstall).Contains($Text)) { $where += 'progress' }
    foreach ($w in @('install', 'clean')) {
        foreach ($t in @(Get-InTask $G $w)) {
            if ((Export-ScheduledTask -TaskName $t.TaskName).Contains($Text)) { $where += ('task ' + $w) }
        }
    }
    return @($where)
}

# --- the six steps, each cut
Case 'a cut after each of the six steps leaves nothing live: no token file before step e, a timer from step b, the token only in t.dat' 'pure' {
    $steps = @(
        @{ cut = 'a'; folder = $true; clean = $false; script = $false; run = $false; token = $false; progress = 'folder' }
        @{ cut = 'b'; folder = $true; clean = $true; script = $false; run = $false; token = $false; progress = 'cleanup_task' }
        @{ cut = 'c'; folder = $true; clean = $true; script = $true; run = $false; token = $false; progress = 'script' }
        @{ cut = 'd'; folder = $true; clean = $true; script = $true; run = $true; token = $false; progress = 'install_task' }
        @{ cut = 'e'; folder = $true; clean = $true; script = $true; run = $true; token = $true; progress = 'token' }
        @{ cut = 'f'; folder = $true; clean = $true; script = $true; run = $true; token = $true; progress = 'start' }
    )
    foreach ($s in $steps) {
        $g = New-InGuest ('cut' + $s.cut)
        try {
            $threw = $false
            try { $null = Invoke-InBlock $g $s.cut ([System.Text.Encoding]::UTF8.GetBytes($inTokenText)) } catch [System.OperationCanceledException] { $threw = $true }
            Check-True "cut $($s.cut): the block stopped" $threw
            Check "cut $($s.cut): folder" (Test-Path -LiteralPath $g.Dir) $s.folder
            Check "cut $($s.cut): cleanup task" (@(Get-InTask $g 'clean').Count -eq 1) $s.clean
            Check "cut $($s.cut): run.ps1 and c.json" ((Test-Path -LiteralPath (Join-Path $g.Dir 'run.ps1')) -and (Test-Path -LiteralPath (Join-Path $g.Dir 'c.json'))) $s.script
            Check "cut $($s.cut): install task" (@(Get-InTask $g 'install').Count -eq 1) $s.run
            Check "cut $($s.cut): token file" (Test-Path -LiteralPath (Join-Path $g.Dir 't.dat')) $s.token
            Check "cut $($s.cut): last progress" (Get-InProgress $g).step $s.progress
            $where = @(Find-InToken $g $inTokenText)
            if ($s.token) { Check "cut $($s.cut): the token is in t.dat and nowhere else" $where @('t.dat') } else { Check "cut $($s.cut): the token is nowhere" $where @() }
            if ($s.token) { Check "cut $($s.cut): t.dat holds the token" ([System.IO.File]::ReadAllText((Join-Path $g.Dir 't.dat'))) $inTokenText }
        } finally { Remove-InGuest $g }
    }
}
Case 'the cleanup timer is a SYSTEM task two hours on, and its command holds only this install''s names' 'pure' {
    $g = New-InGuest 'timer'
    try {
        $null = Invoke-InBlock $g 'b' ([System.Text.Encoding]::UTF8.GetBytes($inTokenText)) 2>$null
    } catch [System.OperationCanceledException] { $null = $_ } finally {
        try {
            $t = @(Get-InTask $g 'clean')
            Check 'one task' $t.Count 1
            $xml = Export-ScheduledTask -TaskName $t[0].TaskName
            Check-True 'runs as SYSTEM' ($xml -match 'S-1-5-18' -or $xml -match '<UserId>SYSTEM</UserId>')
            Check-True 'starts when available' ($xml -match '<StartWhenAvailable>true</StartWhenAvailable>')
            Check-True 'names the install task' ($xml.Contains('EasyRMM-Install-' + $g.Short))
            Check-True 'names the folder' ($xml.Contains($g.Dir))
            $at = [datetime]($t[0].Triggers[0].StartBoundary)
            Check-True 'about two hours on' (($at - [datetime]::Now).TotalMinutes -gt 110 -and ($at - [datetime]::Now).TotalMinutes -lt 125)
        } finally { Remove-InGuest $g }
    }
}
Case 'a whole run: progress names every step, the files are in place, an ACL of SYSTEM and Administrators only, a second run is the same' 'pure' {
    $g = New-InGuest 'full'
    try {
        $r = Invoke-InBlock $g '' ([System.Text.Encoding]::UTF8.GetBytes($inTokenText))
        Check 'result' @($r.ok, $r.step, $r.code) @($true, 'start', '')
        Check 'progress' (Get-InProgress $g).step 'start'
        Check 'progress id' (Get-InProgress $g).id $g.Id
        $c = ([System.IO.File]::ReadAllText((Join-Path $g.Dir 'c.json')) | ConvertFrom-Json)
        Check 'c.json' @($c.id, $c.serverUrl, $c.keyPin) @($g.Id, 'https://rmm.example.test:8443', ('AB' * 32))
        $run = [System.IO.File]::ReadAllText((Join-Path $g.Dir 'run.ps1'))
        Check-True 'run.ps1 holds no token and no server value' (-not $run.Contains($inTokenText) -and -not $run.Contains('rmm.example.test'))
        $acl = Get-Acl -LiteralPath $g.Dir
        Check-True 'access is not inherited' $acl.AreAccessRulesProtected
        $who = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
        Check 'only SYSTEM and Administrators' $who @('S-1-5-18', 'S-1-5-32-544')
        # a second run of the same install is the same install
        $r2 = Invoke-InBlock $g '' ([System.Text.Encoding]::UTF8.GetBytes($inTokenText))
        Check 'second run' @($r2.ok, $r2.step) @($true, 'start')
        Check 'one task of each' @(@(Get-InTask $g 'install').Count, @(Get-InTask $g 'clean').Count) @(1, 1)
    } finally { Remove-InGuest $g }
}
Case 'a failure after the token is written takes the token file away again; a cut cannot, and the timer does' 'pure' {
    $g = New-InGuest 'fail'
    try {
        $threw = $false
        # no bytes: writing the token file fails after the folder and the tasks exist
        try { $null = Invoke-InBlock $g '' $null } catch { $threw = $true }
        Check-True 'the block failed' $threw
        Check 'no token file' (Test-Path -LiteralPath (Join-Path $g.Dir 't.dat')) $false
        Check 'the timer is there' @(Get-InTask $g 'clean').Count 1
    } finally { Remove-InGuest $g }
}
Case 'the token reaches the block as bytes and is cleared in the caller''s array' 'pure' {
    $g = New-InGuest 'clear'
    try {
        $b = [System.Text.Encoding]::UTF8.GetBytes($inTokenText)
        $null = Invoke-InBlock $g '' $b
        Check 'cleared' (@($b | Where-Object { $_ -ne 0 }).Count) 0
        Check 'but the file holds it' ([System.IO.File]::ReadAllText((Join-Path $g.Dir 't.dat'))) $inTokenText
    } finally { Remove-InGuest $g }
}

# --- run.ps1
function Initialize-InRun($G, [string]$InstallerText) {
    $web = Join-Path $G.Temp 'server'
    $api = Join-Path $web 'api/agent/v1'
    $null = New-Item -ItemType Directory -Force -Path $api
    [System.IO.File]::WriteAllText((Join-Path $api 'install.ps1'), $InstallerText)
    # The block with a server address that is a folder: run.ps1 downloads from it with the same WebClient call.
    $url = ([Uri]$web).AbsoluteUri.TrimEnd('/')
    $opt = @{ TempRoot = $G.Temp; KvpKey = $G.Key; DryRun = $true }
    $null = Invoke-GuestInstallBlock $G.Id $url '' ([System.Text.Encoding]::UTF8.GetBytes($inTokenText)) '' $opt
}
function Invoke-InRunFile($G) {
    $exe = (Get-Process -Id $PID).Path
    $out = @(& $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $G.Dir 'run.ps1') 2>&1 | ForEach-Object { [string]$_ })
    return @{ code = $LASTEXITCODE; out = ($out -join "`n") }
}
Case 'run.ps1: the token file is deleted before the installer runs, the installer gets the token in its environment only, the folder goes' 'pure' {
    $g = New-InGuest 'run'
    try {
        $mark = Join-Path $g.Temp 'seen.txt'
        $stub = '[System.IO.File]::WriteAllText(''' + $mark + ''', ($env:EASYRMM_TOKEN + ''|'' + (Test-Path -LiteralPath (Join-Path ''' + $g.Dir + ''' ''t.dat''))))'
        Initialize-InRun $g $stub
        $r = Invoke-InRunFile $g
        Check 'exit code' $r.code 0
        $seen = [System.IO.File]::ReadAllText($mark).Split('|')
        Check 'the installer saw the token' $seen[0] $inTokenText
        Check 'the token file was already gone' $seen[1] 'False'
        Check 'no folder left' (Test-Path -LiteralPath $g.Dir) $false
        Check 'no install task left' @(Get-InTask $g 'install').Count 0
        Check 'the clean-up timer is removed with the install task: its work is done' @(Get-InTask $g 'clean').Count 0
        Check 'progress ends installed' @((Get-InProgress $g).step, (Get-InProgress $g).ok) @('installed', $true)
        Check-True 'the token is in no output' (-not $r.out.Contains($inTokenText))
        Check 'the token is in no value of the progress item' (@(Find-InToken $g $inTokenText).Count) 0
    } finally { Remove-InGuest $g }
}
Case 'run.ps1: an installer that fails leaves no token file, no folder and no install task, and says install_failed' 'pure' {
    $g = New-InGuest 'runfail'
    try {
        Initialize-InRun $g 'throw ''boom'''
        $r = Invoke-InRunFile $g
        Check 'exit code' $r.code 1
        Check 'no token file' (Test-Path -LiteralPath (Join-Path $g.Dir 't.dat')) $false
        Check 'no folder left' (Test-Path -LiteralPath $g.Dir) $false
        Check 'no install task left' @(Get-InTask $g 'install').Count 0
        Check 'progress' @((Get-InProgress $g).step, (Get-InProgress $g).ok, (Get-InProgress $g).code) @('failed', $false, 'install_failed')
        Check-True 'the token is in no output' (-not $r.out.Contains($inTokenText))
    } finally { Remove-InGuest $g }
}

# --- clean-up
Case 'the clean-up removes one install''s tasks, folder and progress value, and another install''s are left alone' 'pure' {
    $a = New-InGuest 'cla'
    $b = New-InGuest 'clb'
    try {
        $null = Invoke-InBlock $a '' ([System.Text.Encoding]::UTF8.GetBytes($inTokenText))
        $null = Invoke-InBlock $b '' ([System.Text.Encoding]::UTF8.GetBytes($inTokenText))
        $r = Invoke-GuestCleanupBlock $a.Id @{ TempRoot = $a.Temp; KvpKey = $a.Key }
        Check 'ok' $r.ok $true
        Check-True 'it removed something' ($r.removed -ge 4)
        Check 'a: nothing left' @((Test-Path -LiteralPath $a.Dir), @(Get-InTask $a 'install').Count, @(Get-InTask $a 'clean').Count, ($null -eq (Get-InProgress $a))) @($false, 0, 0, $true)
        # b's cleanup run against a's folder and key leaves b's tasks, because they carry another ID
        $r2 = Invoke-GuestCleanupBlock $a.Id @{ TempRoot = $b.Temp; KvpKey = $b.Key }
        Check 'nothing to do' $r2.removed 0
        Check 'b is whole' @((Test-Path -LiteralPath $b.Dir), @(Get-InTask $b 'install').Count, @(Get-InTask $b 'clean').Count, (Get-InProgress $b).id) @($true, 1, 1, $b.Id)
        # and a run of the clean-up with nothing there is harmless
        Check 'again' (Invoke-GuestCleanupBlock $a.Id @{ TempRoot = $a.Temp; KvpKey = $a.Key }).ok $true
    } finally { Remove-InGuest $a; Remove-InGuest $b }
}
Case 'the clean-up never touches an agent: its names are only this install''s' 'pure' {
    $text = [System.IO.File]::ReadAllText((Join-Path $inRepo 'server/internal/winmod/hyperv/install/src/lib.txt'))
    $at = $text.IndexOf('function Invoke-GuestCleanupBlock', [StringComparison]::Ordinal)
    $block = $text.Substring($at)
    Check-True 'no service is stopped or removed' (-not ($block -match 'Stop-Service|Remove-Service|sc\.exe|Uninstall|EasyRMMAgent|Program Files'))
}

# --- the preflight, one red step at a time
Case 'preflight: an agent already there, no name, no route and an address that is not TLS' 'pure' {
    $pf = Join-Path $inRoot 'pf'
    $pd = Join-Path $inRoot 'pd'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $pf 'EasyRMM\Agent')
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $pd 'EasyRMM\Agent')
    $opt = @{ ProgramFiles = $pf; ProgramData = $pd }
    # A folder alone is not an agent (a removal leaves one until a restart): the check goes on, here to the route.
    $r = Invoke-GuestPreflightBlock 'https://localhost:9' '' $opt
    Check 'a folder alone is not an agent' @($r.ok, $r.step, $r.code) @($false, 'checking_route', 'guest_no_route')
    # An EasyRMM service that is running with an identity is already_installed; a stopped one, or the patch agent alone, is not.
    $global:InSvc = @([pscustomobject]@{ Name = 'EasyRMMAgent'; Status = 'Running' })
    function global:Get-Service { param($ErrorAction) return $global:InSvc }
    try {
        Set-Content -LiteralPath (Join-Path $pd 'EasyRMM\Agent\agent.json') -Value '{}'
        $r = Invoke-GuestPreflightBlock 'https://localhost:9' '' $opt
        Check 'already there' @($r.ok, $r.step, $r.code) @($false, 'checking_agent', 'already_installed')
        $global:InSvc = @([pscustomobject]@{ Name = 'EasyRMMAgent'; Status = 'Stopped' })
        $r = Invoke-GuestPreflightBlock 'https://localhost:9' '' $opt
        Check 'a stopped service is a partial install, not already_installed' @($r.ok, $r.step, $r.code) @($false, 'checking_route', 'guest_no_route')
        $global:InSvc = @([pscustomobject]@{ Name = 'EasyPatchAgent'; Status = 'Stopped' })
        Remove-Item -LiteralPath (Join-Path $pd 'EasyRMM\Agent\agent.json')
        $r = Invoke-GuestPreflightBlock 'https://localhost:9' '' $opt
        Check 'the patch agent alone is a partial install, not already_installed' @($r.ok, $r.step, $r.code) @($false, 'checking_route', 'guest_no_route')
    } finally { Remove-Item function:\Get-Service -ErrorAction SilentlyContinue }
    $none = Join-Path $inRoot 'pf-none'
    $null = New-Item -ItemType Directory -Force -Path $none
    $r = Invoke-GuestPreflightBlock 'https://no-such-host.invalid:8443' '' @{ ProgramFiles = $none; ProgramData = $none }
    Check 'no name' @($r.ok, $r.step, $r.code, $r.address) @($false, 'checking_dns', 'guest_no_dns', 'no-such-host.invalid')
    # a port nothing listens on
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start()
    $port = $l.LocalEndpoint.Port
    $l.Stop()
    $r = Invoke-GuestPreflightBlock ('https://127.0.0.1:' + $port) '' @{ ProgramFiles = $none; ProgramData = $none }
    Check 'no route' @($r.ok, $r.step, $r.code, $r.address) @($false, 'checking_route', 'guest_no_route', ('127.0.0.1:' + $port))
    # a listener that is not TLS: it accepts and closes
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start()
    try {
        $port = $l.LocalEndpoint.Port
        $job = [powershell]::Create().AddScript({ param($lis) for ($i = 0; $i -lt 2; $i++) { try { $c = $lis.AcceptTcpClient(); $c.Close() } catch { break } } }).AddArgument($l)
        $handle = $job.BeginInvoke()
        $r = Invoke-GuestPreflightBlock ('https://127.0.0.1:' + $port) '' @{ ProgramFiles = $none; ProgramData = $none }
        Check 'TLS refused' @($r.ok, $r.step, $r.code, $r.address) @($false, 'checking_tls', 'guest_tls_refused', ('127.0.0.1:' + $port))
    } finally { $l.Stop() }
}

# --- the host's call into the guest, with a fake PowerShell Direct session
$global:InSeen = $null
function global:Invoke-Command {
    param($VMId, $Credential, $ScriptBlock, $ArgumentList, $ErrorAction)
    $global:InSeen = @{ VMId = $VMId; Credential = $Credential; Block = $ScriptBlock.ToString(); Args = $ArgumentList }
    if ($global:InFail) { throw $global:InFail }
    return [pscustomobject]@{ ok = $true; step = 'start'; code = ''; address = ''; removed = 1 }
}
$inVm = [pscustomobject]@{ Id = [guid]'aabbccdd-0000-0000-0000-000000000001'; Name = 'in-vm'; State = 'Running'; Heartbeat = 'OkApplicationsHealthy' }
Case 'the host starts one session by VM ID with the block as the function''s own text; the password is only a credential and the token only bytes' 'pure' {
    $global:InFail = $null
    $cred = New-GuestCredential '.\hvtest' $inPasswordText
    Check 'user' $cred.UserName '.\hvtest'
    Check-True 'a SecureString' ($cred.Password -is [System.Security.SecureString])
    Check 'it is the password' ([System.Net.NetworkCredential]::new('', $cred.Password).Password) $inPasswordText
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($inTokenText)
    $r = Invoke-InGuestInstall $inVm $cred 'aabbccdd-1111-2222-3333-444455556666' 'https://rmm.example.test' ('CD' * 32) $bytes
    Check 'ok' $r.ok $true
    Check 'by ID' ([string]$global:InSeen.VMId) 'aabbccdd-0000-0000-0000-000000000001'
    Check 'the block is the function''s text' $global:InSeen.Block ${function:Invoke-GuestInstallBlock}.ToString()
    $a = @($global:InSeen.Args)
    Check 'six arguments' $a.Count 6
    Check 'install id' $a[0] 'aabbccdd-1111-2222-3333-444455556666'
    Check 'the token is bytes' (($a[3] -is [byte[]]) -and ([System.Text.Encoding]::UTF8.GetString($a[3]) -ceq $inTokenText)) $true
    Check 'the cut is empty in production' $a[4] ''
    Check 'the options are empty in production' (($a[5] -is [hashtable]) -and $a[5].Count -eq 0) $true
    Check-True 'the block text holds neither secret' (-not $global:InSeen.Block.Contains($inTokenText) -and -not $global:InSeen.Block.Contains($inPasswordText))
    foreach ($i in 0, 1, 2, 4) { Check-True "argument $i holds neither secret" (-not ([string]$a[$i]).Contains($inTokenText) -and -not ([string]$a[$i]).Contains($inPasswordText)) }
}
Case 'a session that cannot be made is told apart by the error''s number, how long it took and the pre-checks, never by its words' 'pure' {
    function New-InErr([string]$Id, $Ex) { return (New-Object System.Management.Automation.ErrorRecord($Ex, $Id, [System.Management.Automation.ErrorCategory]::OpenError, $null)) }
    $transport = New-Object System.Management.Automation.Remoting.PSRemotingTransportException('x')
    Check 'a quick failure is a wrong account' (Get-GuestErrorCode (New-InErr 'CreateRemoteRunspaceFailed' $transport) 3) 'guest_auth_failed'
    Check 'a slow failure is a guest that is not ready' (Get-GuestErrorCode (New-InErr 'CreateRemoteRunspaceFailed' $transport) 31) 'guest_not_ready'
    Check 'an unknown VM' (Get-GuestErrorCode (New-InErr 'InvalidVMIdNotSingle,Microsoft.PowerShell.Commands.NewPSSessionCommand' $transport) 31) 'not_found'
    $remote = New-Object System.Management.Automation.RemoteException('boom')
    Check 'an error raised by the code in the guest' (Get-GuestErrorCode (New-InErr 'x' $remote) 3) 'install_failed'
    # the message plays no part: the same slow error with any words is the same answer
    $words = New-Object System.Management.Automation.Remoting.PSRemotingTransportException('The credential is invalid.')
    Check 'words do not decide' (Get-GuestErrorCode (New-InErr 'CreateRemoteRunspaceFailed' $words) 31) 'guest_not_ready'
    # through the host's call
    $global:InFail = $transport
    $cred = New-GuestCredential 'u' 'p'
    $r = Invoke-InGuestInstall $inVm $cred 'aabbccdd-1111-2222-3333-444455556666' 'https://x' '' ([byte[]](1, 2))
    Check 'the host call reports it' @($r.ok, $r.step, $r.code) @($false, 'connecting', 'guest_auth_failed')
    $global:InFail = $null
}
Case 'the pre-checks: shielded, not running, no heartbeat, and an OS name that is not Windows' 'pure' {
    function global:Test-VmShielded($Vm) { return ($Vm.Shielded -eq $true) }
    $kvp = @{ Contact = $true; Intrinsic = @{ OSName = 'Windows Server 2025 Datacenter' }; Guest = @{} }
    $vm = [pscustomobject]@{ Id = [guid]::NewGuid(); State = 'Running'; Heartbeat = 'OkApplicationsHealthy'; Shielded = $false }
    Check 'ready' (Get-GuestPrecheck $vm $kvp) ''
    Check 'critical is running' (Get-GuestPrecheck ([pscustomobject]@{ Id = $vm.Id; State = 'RunningCritical'; Heartbeat = 'OkApplicationsUnknown'; Shielded = $false }) $kvp) ''
    Check 'shielded' (Get-GuestPrecheck ([pscustomobject]@{ Id = $vm.Id; State = 'Running'; Heartbeat = 'OkApplicationsHealthy'; Shielded = $true }) $kvp) 'shielded_vm'
    Check 'off' (Get-GuestPrecheck ([pscustomobject]@{ Id = $vm.Id; State = 'Off'; Heartbeat = 'Paused'; Shielded = $false }) $kvp) 'vm_not_running'
    Check 'paused' (Get-GuestPrecheck ([pscustomobject]@{ Id = $vm.Id; State = 'Paused'; Heartbeat = 'Paused'; Shielded = $false }) $kvp) 'vm_not_running'
    Check 'no heartbeat' (Get-GuestPrecheck ([pscustomobject]@{ Id = $vm.Id; State = 'Running'; Heartbeat = 'NoContact'; Shielded = $false }) $kvp) 'guest_not_ready'
    Check 'a Linux name' (Get-GuestPrecheck $vm @{ Contact = $true; Intrinsic = @{ OSName = 'Ubuntu' }; Guest = @{} }) 'guest_not_supported'
    Check 'out of contact the name is junk, so no refusal on it' (Get-GuestPrecheck $vm @{ Contact = $false; Intrinsic = @{ OSName = '128' }; Guest = @{} }) ''
    Check 'hint windows' (Get-GuestOsHint $kvp) 'windows'
    Check 'hint by product type' (Get-GuestOsHint @{ Contact = $true; Intrinsic = @{ ProductType = '3' }; Guest = @{} }) 'windows'
    Check 'hint unknown out of contact' (Get-GuestOsHint @{ Contact = $false; Intrinsic = @{ OSName = 'Windows' }; Guest = @{} }) 'unknown'
}

# --- untrusted text
Case 'text from a guest is cut, and has no control character; markup stays text' 'pure' {
    $hostile = ("<img src=x onerror=alert(1)>" + [char]13 + [char]10 + "line2" + [char]0 + [char]27 + '[31m' + ('x' * 500))
    $t = ConvertTo-GuestText $hostile 100
    Check 'cut' $t.Length 100
    Check-True 'no control character' (-not ($t.ToCharArray() | Where-Object { [char]::IsControl($_) }))
    Check-True 'markup is kept as text, for the page to escape' $t.StartsWith('<img src=x onerror=alert(1)>line2')
    Check 'nothing' (ConvertTo-GuestText $null 10) ''
    Check 'a short one is unchanged' (ConvertTo-GuestText ' ok ' 10) 'ok'
}

# --- the journal entry: written before the session, with no secret, and holding no restart
Case 'the install''s journal entry is the script''s own, holds no restart and no secret, and ends with the result' 'pure' {
    $opId = [guid]::NewGuid().ToString()
    $installId = [guid]::NewGuid().ToString()
    try {
        $vm = [pscustomobject]@{ Id = [guid]::NewGuid(); Name = 'journal-vm' }
        $e = New-InstallJournal $vm $opId $installId ([pscustomobject]@{ stalledLimitSeconds = 3600; ceilingSeconds = 86400 })
        Check 'kind' @($e.kind, $e.action, $e.state, $e.inline) @('agent_install', 'vm_agent_install_start', 'running', $true)
        Check 'the steps' @($e.steps | ForEach-Object { $_.name }) @('checks', 'guest')
        Check 'no hold' (Test-OpSubKey ('Hold\' + $opId)) $false
        Set-InstallStep $e 0 'done' 'x'
        Set-InstallStep $e 1 'running' 'y'
        Set-InstallEnded $e 'failed' 'guest_auth_failed' 'z'
        $raw = (Read-OpEntry $opId | ConvertTo-Json -Depth 8 -Compress)
        Check-True 'no password or token in the entry' (-not $raw.Contains($inTokenText) -and -not $raw.Contains($inPasswordText))
        $back = Read-OpEntry $opId
        Check 'ended' @($back.state, $back.error.code) @('failed', 'guest_auth_failed')
        $again = Get-Stop { $null = New-InstallJournal $vm $opId $installId $null }
        Check 'the same opId never starts twice' $again.code 'already_started'
    } finally { Remove-OpSubKey ('Ops\' + $opId); Remove-OpSubKey ('Hold\' + $opId) }
}

# --- the generated scripts on the runner's real Hyper-V: a VM with no operating system
function New-InVm([string]$Label) {
    $dir = New-HvFolder $Label
    return (Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir)
}
Case 'a VM with no operating system: the probe says nothing is known, the status has no progress, and nothing is written for a refused install' 'real' {
    Remove-Item function:\Invoke-Command -ErrorAction SilentlyContinue
    $vm = New-InVm 'install'
    Hyper-V\Start-VM -VM $vm -ErrorAction Stop
    $opId = [guid]::NewGuid().ToString()
    try {
        $r = Invoke-HvScript 'install' 'vm_agent_probe' @{ vmId = ([string]$vm.Id) }
        Check 'probe ok' $r.ok $true
        Check 'nothing known' @($r.data.osHint, $r.data.contact, $r.data.vmState, $r.data.hostPath) @('unknown', $false, 'running', $false)
        Check 'no addresses' @(@($r.data.addresses).Count, @($r.data.verifiedAddresses).Count) @(0, 0)
        $installId = [guid]::NewGuid().ToString()
        $s = Invoke-HvScript 'install' 'vm_agent_install_status' @{ vmId = ([string]$vm.Id); installId = $installId }
        Check 'status ok' $s.ok $true
        Check 'progress is unknown' $s.data.known $false
        $pre = Invoke-HvScript 'install' 'vm_agent_preflight' @{ vmId = ([string]$vm.Id); os = 'windows'; serverUrl = 'https://rmm.example.test'; guestUser = 'x'; guestPassword = $inPasswordText }
        Check 'preflight refuses on the pre-checks, before a session' @($pre.ok, $pre.data.ok, $pre.data.code, $pre.data.step) @($true, $false, 'guest_not_ready', 'checking_vm')
        Check 'preflight names the VM' $pre.data.vmId ([string]$vm.Id)
        $st = Invoke-HvScript 'install' 'vm_agent_install_start' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; installId = $installId; opId = $opId; serverUrl = 'https://rmm.example.test'; guestUser = 'x'; guestPassword = $inPasswordText; token = $inTokenText }
        Check 'start refuses' @($st.ok, $st.error.code) @($false, 'guest_not_ready')
        Check 'no journal entry was written' (Test-OpSubKey ('Ops\' + $opId)) $false
        Check-True 'neither secret is in a result' (-not ((ConvertTo-Json -InputObject @($r, $s, $pre, $st) -Depth 8 -Compress).Contains($inPasswordText)) -and -not ((ConvertTo-Json -InputObject @($r, $s, $pre, $st) -Depth 8 -Compress).Contains($inTokenText)))
        # a VM that is off
        Hyper-V\Stop-VM -VM $vm -TurnOff -Force
        $off = Invoke-HvScript 'install' 'vm_agent_preflight' @{ vmId = ([string]$vm.Id); os = 'windows'; serverUrl = 'https://rmm.example.test'; guestUser = 'x'; guestPassword = 'y' }
        Check 'off' @($off.data.ok, $off.data.code) @($false, 'vm_not_running')
        $stOff = Invoke-HvScript 'install' 'vm_agent_install_start' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; installId = $installId; opId = $opId; serverUrl = 'https://rmm.example.test'; guestUser = 'x'; guestPassword = 'y'; token = $inTokenText }
        Check 'start on an off VM' @($stOff.ok, $stOff.error.code) @($false, 'vm_not_running')
        # a request that names nothing
        $bad = Invoke-HvScript 'install' 'vm_agent_install_start' @{}
        Check 'an empty request' @($bad.ok, $bad.error.code) @($false, 'invalid_params')
    } finally {
        Remove-OpSubKey ('Ops\' + $opId); Remove-OpSubKey ('Hold\' + $opId)
        Hyper-V\Stop-VM -VM $vm -TurnOff -Force -ErrorAction SilentlyContinue
        Hyper-V\Remove-VM -VM $vm -Force -ErrorAction SilentlyContinue
    }
}
Remove-Item function:\Invoke-Command -ErrorAction SilentlyContinue
