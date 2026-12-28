Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

# ======================================================================================================================
# hostrun (ADR-0101, docs/notes/feat-hostrun.md): what a module needs to run something on a computer that survives the agent, the
# server and a restart. A journal in the registry (one JSON value per entry, written and flushed under a machine-wide mutex), a
# protected folder for the files a SYSTEM scheduled task runs, and that task. Each helper takes a ROOT name: HyperV (the Hyper-V
# runner), Change (keep-or-revert of a change, change.txt) or CA (an AD CS restore). The root names the registry key
# HKLM:\SOFTWARE\EasyRMM\<Root> and the folder %ProgramFiles%\EasyRMM\<Root>.
#
# The module that includes this file provides Stop-With (it ends the script with a refusal). Call these functions with positional
# arguments only: gen.sh renames the variables of this file, parameter names included (hostrun/prefix.py).
# ======================================================================================================================

function Get-Prop($fn_o, $fn_name) {
    if ($null -ne $fn_o -and $null -ne $fn_o.PSObject.Properties[$fn_name]) { return $fn_o.$fn_name }
    return $null
}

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
# The words a refusal uses for a root.
function Get-HostRunLabel([string]$fn_Root) {
    if ($fn_Root -eq 'HyperV') { return 'Hyper-V' }
    if ($fn_Root -eq 'Change') { return 'change' }
    return $fn_Root
}
function Get-HostRunBase {
    return [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
}
# The root key is made with an access list of SYSTEM and Administrators only, so a user cannot write a journal entry or a hold.
function Initialize-HostRunRegistry([string]$fn_Root, [string[]]$fn_Subs) {
    $fn_path = 'SOFTWARE\EasyRMM\' + $fn_Root
    $fn_base = Get-HostRunBase
    try {
        $fn_key = $fn_base.OpenSubKey($fn_path, $true)
        if ($null -eq $fn_key) {
            try {
                $fn_rs = New-Object System.Security.AccessControl.RegistrySecurity
                $fn_rs.SetSecurityDescriptorSddlForm('D:PAI(A;CI;KA;;;SY)(A;CI;KA;;;BA)')
                $fn_key = $fn_base.CreateSubKey($fn_path, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $fn_rs)
            } catch {
                $fn_key = $fn_base.CreateSubKey($fn_path)
            }
        }
        foreach ($fn_s in @($fn_Subs)) { $fn_k = $fn_key.CreateSubKey($fn_s); $fn_k.Close() }
        $fn_key.Close()
    } finally { $fn_base.Close() }
}
function Open-HostRunKey([string]$fn_Root, [string]$fn_Sub, [bool]$fn_Write) {
    $fn_base = Get-HostRunBase
    try {
        $fn_path = 'SOFTWARE\EasyRMM\' + $fn_Root
        if ($fn_Sub -ne '') { $fn_path = $fn_path + '\' + $fn_Sub }
        return $fn_base.OpenSubKey($fn_path, $fn_Write)
    } finally { $fn_base.Close() }
}
function Test-HostRunSubKey([string]$fn_Root, [string]$fn_Sub) {
    $fn_k = Open-HostRunKey $fn_Root $fn_Sub $false
    if ($null -eq $fn_k) { return $false }
    $fn_k.Close()
    return $true
}
function New-HostRunSubKey([string]$fn_Root, [string]$fn_Sub) {
    $fn_key = Open-HostRunKey $fn_Root '' $true
    if ($null -eq $fn_key) { Stop-With 'command_failed' ('The ' + (Get-HostRunLabel $fn_Root) + ' journal is not there.') }
    try { $fn_k = $fn_key.CreateSubKey($fn_Sub); $fn_k.Close() } finally { $fn_key.Close() }
}
function Remove-HostRunSubKey([string]$fn_Root, [string]$fn_Sub) {
    $fn_key = Open-HostRunKey $fn_Root '' $true
    if ($null -eq $fn_key) { return }
    try { $fn_key.DeleteSubKeyTree($fn_Sub, $false) } finally { $fn_key.Close() }
}
function Get-HostRunSubKeyNames([string]$fn_Root, [string]$fn_Sub) {
    $fn_k = Open-HostRunKey $fn_Root $fn_Sub $false
    if ($null -eq $fn_k) { return @() }
    try { return @($fn_k.GetSubKeyNames()) } finally { $fn_k.Close() }
}
function Get-HostRunValue([string]$fn_Root, [string]$fn_Sub, [string]$fn_Name) {
    $fn_k = Open-HostRunKey $fn_Root $fn_Sub $false
    if ($null -eq $fn_k) { return $null }
    try { return $fn_k.GetValue($fn_Name) } finally { $fn_k.Close() }
}
# A value is written and flushed to disk before anything else goes on.
function Set-HostRunValue([string]$fn_Root, [string]$fn_Sub, [string]$fn_Name, [string]$fn_Text) {
    $fn_k = Open-HostRunKey $fn_Root $fn_Sub $true
    if ($null -eq $fn_k) { Stop-With 'command_failed' ('The ' + (Get-HostRunLabel $fn_Root) + ' journal is not there.') }
    try {
        $fn_k.SetValue($fn_Name, $fn_Text, [Microsoft.Win32.RegistryValueKind]::String)
        $fn_k.Flush()
    } finally { $fn_k.Close() }
}
function Read-HostRunJson([string]$fn_Root, [string]$fn_Sub, [string]$fn_Name) {
    $fn_t = Get-HostRunValue $fn_Root $fn_Sub $fn_Name
    if ($null -eq $fn_t -or [string]$fn_t -eq '') { return $null }
    return (ConvertFrom-Json -InputObject ([string]$fn_t))
}
# The whole key of a root, when nothing is left to keep (the uninstall rule): never while any entry is open.
function Remove-HostRunRegistry([string]$fn_Root) {
    $fn_base = Get-HostRunBase
    try { $fn_base.DeleteSubKeyTree('SOFTWARE\EasyRMM\' + $fn_Root, $false) } finally { $fn_base.Close() }
}

# ---- the mutexes (SYSTEM and Administrators only) ----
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
# The journal's mutex: Global\EasyRMM-HyperV-Journal, Global\EasyRMM-Change, Global\EasyRMM-CA.
function Get-HostRunMutexName([string]$fn_Root) {
    if ($fn_Root -eq 'HyperV') { return 'Global\EasyRMM-HyperV-Journal' }
    return ('Global\EasyRMM-' + $fn_Root)
}
# Every journal, tombstone and hold writer holds this mutex while it reads and writes. Returns the mutex; Unlock-HostRun lets it go.
function Lock-HostRun([string]$fn_Root) {
    $fn_mx = New-NamedMutex (Get-HostRunMutexName $fn_Root)
    $fn_got = $false
    try { $fn_got = $fn_mx.WaitOne(30000) } catch [System.Threading.AbandonedMutexException] { $fn_got = $true }
    if (-not $fn_got) {
        $fn_mx.Dispose()
        Stop-With 'command_failed' ('The ' + (Get-HostRunLabel $fn_Root) + ' journal on this computer is busy. Try again.')
    }
    return $fn_mx
}
function Unlock-HostRun($fn_Mx) {
    try { $fn_Mx.ReleaseMutex() } catch { $null = $_ }
    $fn_Mx.Dispose()
}
# True when a process holds the root's runner mutex: the mutex is asked for, and taken only if nobody has it.
function Test-HostRunRunning([string]$fn_Root) {
    $fn_mx = New-NamedMutex ('Global\EasyRMM-' + $fn_Root + '-Runner')
    $fn_got = $false
    try { $fn_got = $fn_mx.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $fn_got = $true }
    if ($fn_got) { try { $fn_mx.ReleaseMutex() } catch { $null = $_ } }
    $fn_mx.Dispose()
    return (-not $fn_got)
}

# ---- the folder and files of a root, and the scheduled task that runs them (ADR-0099 section 1b.5) ----
function Get-Sha256Text([string]$fn_Text) {
    $fn_sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($fn_sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($fn_Text))).Replace('-', '').ToLowerInvariant()) } finally { $fn_sha.Dispose() }
}
function Get-HostRunFolder([string]$fn_Root) { return (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) ('EasyRMM\' + $fn_Root)) }
function Get-HostRunAclText { return 'D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)' }
# 'ok', 'missing', or 'acl' (an owner other than SYSTEM or Administrators, or any other access list: never repaired by itself).
function Get-HostRunFolderState([string]$fn_Root) {
    $fn_f = Get-HostRunFolder $fn_Root
    if (-not (Test-Path -LiteralPath $fn_f -PathType Container)) { return 'missing' }
    $fn_acl = Get-Acl -LiteralPath $fn_f
    $fn_owner = $fn_acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if ($fn_owner -ne 'S-1-5-18' -and $fn_owner -ne 'S-1-5-32-544') { return 'acl' }
    # Windows adds the auto-inherited flag (AI) whenever an administrator edits a protected list; who has access does not change
    if (($fn_acl.GetSecurityDescriptorSddlForm('Access') -replace '^D:PAI', 'D:P') -ne (Get-HostRunAclText)) { return 'acl' }
    return 'ok'
}
function New-HostRunFolder([string]$fn_Root) {
    $fn_f = Get-HostRunFolder $fn_Root
    $fn_parent = Split-Path -Parent $fn_f
    if (-not (Test-Path -LiteralPath $fn_parent -PathType Container)) { $null = New-Item -ItemType Directory -Path $fn_parent }
    $fn_sec = New-Object System.Security.AccessControl.DirectorySecurity
    $fn_sec.SetSecurityDescriptorSddlForm((Get-HostRunAclText))
    $null = [System.IO.Directory]::CreateDirectory($fn_f, $fn_sec)
}
function Write-HostRunFile([string]$fn_Root, [string]$fn_Name, [string]$fn_Text, [string]$fn_Sha) {
    $fn_path = Join-Path (Get-HostRunFolder $fn_Root) $fn_Name
    if (Test-Path -LiteralPath $fn_path -PathType Leaf) {
        $fn_now = Get-Sha256Text ([System.IO.File]::ReadAllText($fn_path, (New-Object System.Text.UTF8Encoding($false))))
        if ($fn_now -eq $fn_Sha) { return }
    }
    [System.IO.File]::WriteAllText($fn_path, $fn_Text, (New-Object System.Text.UTF8Encoding($false)))
}
# EasyRMM's own files under the root's folder and nothing else (a runner's files, and the folder itself once it is empty, and
# %ProgramFiles%\EasyRMM when that is then empty). It never follows a link.
function Remove-HostRunFile([string]$fn_Root, [string]$fn_Path) {
    $fn_dir = (Get-HostRunFolder $fn_Root).TrimEnd('\')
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
# The task's whole action: a fixed text, written here and nowhere else. Before it runs the file it checks the folder's owner and
# access list and the file's SHA-256, reading the bytes once and running those bytes; it ends with exit code 9 on any difference.
# Prefix is PowerShell text that sets variables for the runner first (a work task names its operation and step); ShaVar is the name
# of the variable the command sets to the runner's SHA-256 (HvRunSha for Hyper-V).
function Get-HostRunCommand([string]$fn_Folder, [string]$fn_FileName, [string]$fn_Sha, [string]$fn_Prefix, [string]$fn_ShaVar) {
    $fn_file = Join-Path $fn_Folder $fn_FileName
    # Written with ~ for the dollar sign: gen.sh renames every dollar-name of this file, strings included.
    $fn_t = '{PREFIX}~{VAR}=''{SHA}'';~f=''{FILE}'';~a=Get-Acl -LiteralPath (Split-Path -LiteralPath ~f);'
    $fn_t += '~o=~a.GetOwner([Security.Principal.SecurityIdentifier]).Value;if(~o -ne ''S-1-5-18'' -and ~o -ne ''S-1-5-32-544''){exit 9};'
    $fn_t += 'if((~a.GetSecurityDescriptorSddlForm(''Access'') -replace ''^D:PAI'',''D:P'') -ne ''{ACL}''){exit 9};'
    $fn_t += '~b=[IO.File]::ReadAllBytes(~f);~h=[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash(~b)).Replace(''-'','''').ToLower();'
    $fn_t += 'if(~h -ne ''{SHA}''){exit 9};. ([scriptblock]::Create([Text.Encoding]::UTF8.GetString(~b)))'
    return $fn_t.Replace('{PREFIX}', $fn_Prefix).Replace('{VAR}', $fn_ShaVar).Replace('{SHA}', $fn_Sha).Replace('{FILE}', $fn_file).Replace('{ACL}', (Get-HostRunAclText)).Replace('~', [string][char]36)
}
function Get-TaskArguments([string]$fn_Command) {
    return ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + $fn_Command + '"')
}
function Get-OpTask([string]$fn_Name) { return (Get-ScheduledTask -TaskName $fn_Name -ErrorAction SilentlyContinue) }
# Registers the task (SYSTEM, highest rights, no time limit, one instance at a time) unless it already runs exactly this command.
# Priority 4: Task Scheduler's default, 7, gives the process below-normal CPU, low disk and low memory priority, and a large file then
# takes about three times as long to read and check.
# $fn_Triggers is a list of triggers (none: the task runs only when started); $fn_WhenAvailable runs a missed start as soon as it can.
function Register-HostRunTask([string]$fn_Name, [string]$fn_Command, $fn_Triggers, [bool]$fn_WhenAvailable) {
    $fn_taskArgs = Get-TaskArguments $fn_Command
    $fn_task = Get-OpTask $fn_Name
    if ($null -ne $fn_task -and $fn_task.Settings.Enabled -eq $true -and @($fn_task.Actions).Count -eq 1 -and [string]$fn_task.Actions[0].Arguments -ceq $fn_taskArgs) { return }
    $fn_exe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $fn_action = New-ScheduledTaskAction -Execute $fn_exe -Argument $fn_taskArgs
    $fn_principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $fn_settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 4
    if ($fn_WhenAvailable) { $fn_settings.StartWhenAvailable = $true }
    if ($null -ne $fn_Triggers -and @($fn_Triggers).Count -gt 0) {
        $null = Register-ScheduledTask -TaskName $fn_Name -Action $fn_action -Principal $fn_principal -Settings $fn_settings -Trigger @($fn_Triggers) -Force
    } else {
        $null = Register-ScheduledTask -TaskName $fn_Name -Action $fn_action -Principal $fn_principal -Settings $fn_settings -Force
    }
}

# ======================================================================================================================
# hostrun, keep or revert (OWNER1205 plan section 2.1 and 2.3, docs/notes/feat-hostrun.md). A change to a computer is armed on the
# computer before anything is altered: what to put back is saved, a runner file is pinned in %ProgramFiles%\EasyRMM\Change, and a
# SYSTEM scheduled task puts the change back unless somebody keeps it. The task does not depend on the agent, the server or the
# network: it survives the agent dying, a restart and a power-off across the deadline.
#
# One open change per computer: the root key HKLM:\SOFTWARE\EasyRMM\Change has a value "current" that names the armed change, and
# every write goes under Global\EasyRMM-Change. The record is HKLM:\SOFTWARE\EasyRMM\Change\Ops\<opId>, value "entry", one JSON
# document in the journal's envelope (journalVersion, opId, kind, action, state, revision, bootTime, createdAt, updatedAt, endedAt,
# error) and a "revert" object: module, deadlineUtc, windowSeconds, tickAtArm, tickFrequency, bootAtArm, saved, waitServices, runnerFile,
# runnerSha, probeRequested, probedAt, keptAt, forceAt, dueBy, result. States: arming, armed, kept, reverting, reverted,
# revert_failed.
#
# A module includes this file after lib.txt and writes, in its runner file, the functions
#   Restore-ChangeState($fn_E)   puts the change back, reads it back, returns { ok = $fn_bool; errors = @('text') }
#   Test-ChangeProbe($fn_E)      (optional) the dry run: $true when the restore could run now
# and ends the runner with: Invoke-ChangeRunner $fn_ChangeOpId   ($fn_ChangeOpId is set by the task's command).
# ======================================================================================================================

# True while any change is open on this computer: armed, reverting, or arming for less than two minutes (a crash while arming
# cannot block a computer for good). It is self-contained, takes no lock, and a copy of it is in the hardening script (a test
# compares them): a record that cannot be read counts as open, so nothing is written on a doubt.
function Test-ChangeBusy {
    try {
        $fn_base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $fn_root = $fn_base.OpenSubKey('SOFTWARE\EasyRMM\Change')
            if ($null -eq $fn_root) { return $false }
            try {
                $fn_id = [string]$fn_root.GetValue('current')
                if ($fn_id -eq '') { return $false }
                $fn_ops = $fn_root.OpenSubKey('Ops\' + $fn_id)
                if ($null -eq $fn_ops) { return $false }
                try { $fn_text = [string]$fn_ops.GetValue('entry') } finally { $fn_ops.Close() }
            } finally { $fn_root.Close() }
        } finally { $fn_base.Close() }
        $fn_e = ConvertFrom-Json -InputObject $fn_text
        if ($fn_e.state -eq 'armed' -or $fn_e.state -eq 'reverting') { return $true }
        if ($fn_e.state -eq 'arming') {
            $fn_at = $fn_e.createdAt
            if ($fn_at -isnot [datetime]) { $fn_at = [datetime]::Parse([string]$fn_at, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)) }
            return (([datetime]::UtcNow - $fn_at.ToUniversalTime()).TotalSeconds -lt 120)
        }
        return $false
    } catch { return $true }
}

function Get-ChangeTaskName([string]$fn_OpId) { return ('EasyRMM change revert ' + $fn_OpId.Substring(0, 8)) }
function Get-ChangeRunnerFile([string]$fn_Module, [string]$fn_Sha) { return ($fn_Module + '-revert-' + $fn_Sha.Substring(0, 8) + '.ps1') }
function Initialize-ChangeRegistry { Initialize-HostRunRegistry 'Change' @('Ops') }
function Lock-Change { return (Lock-HostRun 'Change') }
function Unlock-Change($fn_Mx) { Unlock-HostRun $fn_Mx }
function Read-Change([string]$fn_OpId) { return (Read-HostRunJson 'Change' ('Ops\' + $fn_OpId) 'entry') }
# Writes a record. The caller holds the change lock. Every write raises the revision and sets the host's boot time and the time.
function Write-Change($fn_E) {
    Set-Prop $fn_E 'revision' ([int](Get-Prop $fn_E 'revision') + 1)
    try { Set-Prop $fn_E 'bootTime' (ConvertTo-TimeText (Get-HostBootTime)) } catch { $null = $_ }
    Set-Prop $fn_E 'updatedAt' (Get-NowText)
    $fn_sub = 'Ops\' + [string]$fn_E.opId
    New-HostRunSubKey 'Change' $fn_sub
    Set-HostRunValue 'Change' $fn_sub 'entry' (ConvertTo-Json -InputObject $fn_E -Compress -Depth 10)
}
function Set-ChangeCurrent([string]$fn_OpId) { Set-HostRunValue 'Change' '' 'current' $fn_OpId }
# Clears "current" when it still names this change.
function Clear-ChangeCurrent([string]$fn_OpId) {
    if ([string](Get-HostRunValue 'Change' '' 'current') -eq $fn_OpId) { Set-HostRunValue 'Change' '' 'current' '' }
}
# The open change, or $null. The caller may hold the lock or not (a read).
function Get-ChangeOpen {
    $fn_id = [string](Get-HostRunValue 'Change' '' 'current')
    if ($fn_id -eq '') { return $null }
    $fn_e = Read-Change $fn_id
    if ($null -eq $fn_e) { return $null }
    $fn_s = [string](Get-Prop $fn_e 'state')
    if ($fn_s -eq 'armed' -or $fn_s -eq 'reverting') { return $fn_e }
    if ($fn_s -eq 'arming') {
        $fn_at = ConvertTo-UtcTime (Get-Prop $fn_e 'createdAt')
        if ($null -ne $fn_at -and ([datetime]::UtcNow - $fn_at).TotalSeconds -lt 120) { return $fn_e }
    }
    return $null
}
function New-ChangeResult([bool]$fn_Ok, [string]$fn_Code, [string]$fn_Reason) {
    return [pscustomobject][ordered]@{ ok = $fn_Ok; code = $fn_Code; reason = $fn_Reason; detail = ''; state = $null; deadlineUtc = $null }
}

# ---- time: two clocks, and whichever comes first ----
# The monotonic clock: Stopwatch.GetTimestamp is an Int64 count of ticks of a fixed frequency, not changed by setting the clock, and
# present on .NET Framework (Windows PowerShell 5.1). Environment.TickCount is not used: it is an Int32 that goes negative after 24.9
# days and wraps after 49.7.
function Get-ChangeTick { return [System.Diagnostics.Stopwatch]::GetTimestamp() }
# Milliseconds since arming on the monotonic clock, or -1 when it cannot be told (another start of the computer, which restarts the
# count). $fn_Now is a timestamp, or -1 for the clock's own.
function Get-ChangeElapsedMs($fn_E, [int64]$fn_Now) {
    $fn_r = Get-Prop $fn_E 'revert'
    $fn_at = Get-Prop $fn_r 'tickAtArm'
    $fn_freq = Get-Prop $fn_r 'tickFrequency'
    $fn_bootAtArm = ConvertTo-UtcTime (Get-Prop $fn_r 'bootAtArm')
    if ($null -eq $fn_at -or $null -eq $fn_freq -or $null -eq $fn_bootAtArm) { return -1 }
    if ($fn_Now -lt 0) { $fn_Now = Get-ChangeTick }
    if ($fn_Now -lt [int64]$fn_at -or [int64]$fn_freq -le 0) { return -1 }
    # the boot time moves with the clock, so a step of the clock is allowed for; a restart is not
    try { if ([math]::Abs(((Get-HostBootTime) - $fn_bootAtArm).TotalMinutes) -gt 60) { return -1 } } catch { return -1 }
    return [int64]([double]($fn_Now - [int64]$fn_at) * 1000.0 / [double][int64]$fn_freq)
}
# '' when the change is not due; else why it is: forced (Revert now), deadline (UTC clock) or elapsed (monotonic clock).
function Get-ChangeDue($fn_E) {
    $fn_r = Get-Prop $fn_E 'revert'
    if ($null -ne (Get-Prop $fn_r 'forceAt')) { return 'forced' }
    $fn_deadline = ConvertTo-UtcTime (Get-Prop $fn_r 'deadlineUtc')
    if ($null -ne $fn_deadline -and [datetime]::UtcNow -ge $fn_deadline) { return 'deadline' }
    $fn_window = [int](Get-Prop $fn_r 'windowSeconds')
    if ($fn_window -gt 0) {
        $fn_ms = Get-ChangeElapsedMs $fn_E (-1)
        if ($fn_ms -ge 0 -and $fn_ms -ge ([int64]$fn_window * 1000)) { return 'elapsed' }
    }
    return ''
}

# ---- the task and the runner file ----
# Removes the task. $fn_Stop ends its running instance first, which is the watch: every caller but the watch itself passes $true (the
# watch removes the task as its last act and then ends, so it must not stop itself).
function Remove-ChangeTask([string]$fn_OpId, [bool]$fn_Stop) {
    if ($fn_Stop) { try { Stop-ScheduledTask -TaskName (Get-ChangeTaskName $fn_OpId) -ErrorAction SilentlyContinue } catch { $null = $_ } }
    try { Unregister-ScheduledTask -TaskName (Get-ChangeTaskName $fn_OpId) -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
}
# The runner file goes when no other record that is not over names it, and the folder when it is then empty.
function Remove-ChangeRunnerFile([string]$fn_OpId) {
    $fn_e = Read-Change $fn_OpId
    $fn_name = [string](Get-Prop (Get-Prop $fn_e 'revert') 'runnerFile')
    if ($fn_name -eq '') { return }
    foreach ($fn_id in @(Get-HostRunSubKeyNames 'Change' 'Ops')) {
        if ($fn_id -eq $fn_OpId) { continue }
        $fn_o = Read-Change $fn_id
        $fn_s = [string](Get-Prop $fn_o 'state')
        if (($fn_s -eq 'armed' -or $fn_s -eq 'arming' -or $fn_s -eq 'reverting') -and [string](Get-Prop (Get-Prop $fn_o 'revert') 'runnerFile') -eq $fn_name) { return }
    }
    $fn_folder = Get-HostRunFolder 'Change'
    $null = Remove-HostRunFile 'Change' (Join-Path $fn_folder $fn_name)
    $null = Remove-HostRunFile 'Change' $fn_folder
}
# Records that are over for seven days go, and so do the ones the server names as settled ($fn_Settled: operation IDs of changes it has
# closed and read the last word of). A named record goes only when it is kept or reverted (never one that is open, being made or being put
# back, never a failed revert) and is not the current one. The caller holds the lock.
function Clear-ChangeRecords([string[]]$fn_Settled = @()) {
    $fn_named = @{}
    foreach ($fn_s in @($fn_Settled)) {
        $fn_g = [guid]::Empty
        if ([guid]::TryParseExact([string]$fn_s, 'D', [ref]$fn_g)) { $fn_named[$fn_g.ToString()] = $true }
    }
    $fn_current = Get-HostRunValue 'Change' '' 'current'
    foreach ($fn_id in @(Get-HostRunSubKeyNames 'Change' 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-Change $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_ended = ConvertTo-UtcTime (Get-Prop $fn_e 'endedAt')
        $fn_state = [string](Get-Prop $fn_e 'state')
        $fn_old = ($null -ne $fn_ended -and ([datetime]::UtcNow - $fn_ended).TotalDays -gt 7)
        $fn_drop = ($fn_named.ContainsKey($fn_id.ToLowerInvariant()) -and ($fn_state -eq 'kept' -or $fn_state -eq 'reverted') -and $fn_id -ne $fn_current)
        if ($fn_old -or $fn_drop) { Remove-HostRunSubKey 'Change' ('Ops\' + $fn_id) }
    }
}
function Register-ChangeTask([string]$fn_OpId, [string]$fn_FileName, [string]$fn_Sha, [int]$fn_Window) {
    $fn_cmd = Get-HostRunCommand (Get-HostRunFolder 'Change') $fn_FileName $fn_Sha ('~ChangeOpId=''' + $fn_OpId + ''';') 'ChangeRunSha'
    $fn_atStart = New-ScheduledTaskTrigger -AtStartup
    $fn_every = New-ScheduledTaskTrigger -Once -At ([datetime]::Now.AddMinutes(1)) -RepetitionInterval ([TimeSpan]::FromMinutes(1)) -RepetitionDuration ([TimeSpan]::FromSeconds($fn_Window + 900))
    $fn_late = New-ScheduledTaskTrigger -Once -At ([datetime]::Now.AddSeconds($fn_Window + 60))
    Register-HostRunTask (Get-ChangeTaskName $fn_OpId) $fn_cmd @($fn_atStart, $fn_every, $fn_late) $true
}
function Start-ChangeTask([string]$fn_OpId) {
    try { Start-ScheduledTask -TaskName (Get-ChangeTaskName $fn_OpId) -ErrorAction Stop } catch { return $false }
    return $true
}
# Takes everything of an arm that did not finish away again: nothing has been changed by then.
function Remove-ChangeArm([string]$fn_OpId) {
    $fn_mx = Lock-Change
    try {
        Remove-ChangeTask $fn_OpId $true
        Remove-ChangeRunnerFile $fn_OpId
        Clear-ChangeCurrent $fn_OpId
        Remove-HostRunSubKey 'Change' ('Ops\' + $fn_OpId)
    } finally { Unlock-Change $fn_mx }
}

# ---- arming ----
# Arms a change before anything is altered. $fn_Saved is what the module's restore needs (any JSON-able object; it must be small, and a
# module keeps big files in the folder). $fn_WaitServices are services the restore waits for after a start-up. The runner is the
# module's runner file: its text and SHA-256 (the function checks the SHA-256, writes the file with the folder's access list, and
# registers the task with its inline check). Returns { ok, code, reason, state, deadlineUtc }:
#   ok true:  armed; the probe ran under SYSTEM and the task is running its watch.
#   revert_pending:     another change is open (reason names its opId).
#   revert_unavailable: nothing was changed; reason is all_signed, files_changed, folder_acl, not_armed or probe_failed.
#   already_started:    this opId has a record.
function Install-ChangeRevert([string]$fn_OpId, [string]$fn_Module, [string]$fn_Action, [int]$fn_Window, $fn_Saved, [string[]]$fn_WaitServices, [string]$fn_RunText, [string]$fn_RunSha, [string[]]$fn_Settled = @()) {
    $fn_policy = ''
    try { $fn_policy = (Get-ExecutionPolicy -Scope MachinePolicy).ToString() } catch { $fn_policy = '' }
    if ($fn_policy -eq 'AllSigned') { return (New-ChangeResult $false 'revert_unavailable' 'all_signed') }
    if ((Get-Sha256Text $fn_RunText) -ne $fn_RunSha) { return (New-ChangeResult $false 'revert_unavailable' 'files_changed') }
    $fn_name = Get-ChangeRunnerFile $fn_Module $fn_RunSha
    $fn_mx = Lock-Change
    try {
        Initialize-ChangeRegistry
        $fn_old = Read-Change $fn_OpId
        if ($null -ne $fn_old) {
            $fn_r = New-ChangeResult $false 'already_started' ''
            $fn_r.state = [string](Get-Prop $fn_old 'state')
            return $fn_r
        }
        $fn_open = Get-ChangeOpen
        if ($null -ne $fn_open) { return (New-ChangeResult $false 'revert_pending' ([string]$fn_open.opId)) }
        # housekeeping: a record that cannot be cleaned must never stop a change from being armed
        try { Clear-ChangeRecords $fn_Settled } catch { $null = $_ }
        try {
            $fn_state = Get-HostRunFolderState 'Change'
            if ($fn_state -eq 'missing') { New-HostRunFolder 'Change'; $fn_state = Get-HostRunFolderState 'Change' }
            if ($fn_state -ne 'ok') { return (New-ChangeResult $false 'revert_unavailable' 'folder_acl') }
            Write-HostRunFile 'Change' $fn_name $fn_RunText $fn_RunSha
        } catch {
            $fn_r = New-ChangeResult $false 'revert_unavailable' 'not_armed'
            $fn_r.detail = 'the runner file could not be written: ' + $_.Exception.Message
            return $fn_r
        }
        $fn_now = Get-NowText
        $fn_boot = $null
        try { $fn_boot = ConvertTo-TimeText (Get-HostBootTime) } catch { $fn_boot = $null }
        $fn_deadline = ConvertTo-TimeText ([datetime]::UtcNow.AddSeconds($fn_Window))
        $fn_e = [pscustomobject][ordered]@{
            journalVersion = 1
            opId = $fn_OpId
            kind = 'change'
            action = $fn_Action
            state = 'arming'
            revision = 0
            bootTime = $fn_boot
            createdAt = $fn_now
            updatedAt = $fn_now
            endedAt = $null
            error = $null
            revert = [pscustomobject][ordered]@{
                module = $fn_Module
                deadlineUtc = $fn_deadline
                windowSeconds = $fn_Window
                tickAtArm = (Get-ChangeTick)
                tickFrequency = [System.Diagnostics.Stopwatch]::Frequency
                bootAtArm = $fn_boot
                saved = $fn_Saved
                waitServices = @($fn_WaitServices)
                runnerFile = $fn_name
                runnerSha = $fn_RunSha
                probeRequested = $true
                probedAt = $null
                keptAt = $null
                forceAt = $null
                dueBy = $null
                result = $null
            }
        }
        try {
            Write-Change $fn_e
            Set-ChangeCurrent $fn_OpId
            Register-ChangeTask $fn_OpId $fn_name $fn_RunSha $fn_Window
        } catch {
            $fn_why = $_.Exception.Message
            Remove-ChangeTask $fn_OpId $true
            Clear-ChangeCurrent $fn_OpId
            Remove-HostRunSubKey 'Change' ('Ops\' + $fn_OpId)
            $fn_r = New-ChangeResult $false 'revert_unavailable' 'not_armed'
            $fn_r.detail = 'the record or the task could not be made: ' + $fn_why
            return $fn_r
        }
    } finally { Unlock-Change $fn_mx }
    # The dry run: the task is started once and must record that it ran as SYSTEM, read the record and could restore.
    $fn_probed = $false
    if (Start-ChangeTask $fn_OpId) {
        $fn_until = [datetime]::UtcNow.AddSeconds(30)
        while ([datetime]::UtcNow -lt $fn_until) {
            $fn_x = $null
            try { $fn_x = Read-Change $fn_OpId } catch { $fn_x = $null }
            if ($null -ne $fn_x -and $null -ne (Get-Prop (Get-Prop $fn_x 'revert') 'probedAt')) { $fn_probed = $true; break }
            Start-Sleep -Milliseconds 500
        }
    }
    if (-not $fn_probed) {
        Remove-ChangeArm $fn_OpId
        return (New-ChangeResult $false 'revert_unavailable' 'probe_failed')
    }
    $fn_mx = Lock-Change
    try {
        $fn_e = Read-Change $fn_OpId
        if ($null -eq $fn_e -or [string]$fn_e.state -ne 'arming') {
            $fn_r = New-ChangeResult $false 'revert_unavailable' 'not_armed'
            $fn_r.detail = 'the record is ' + $(if ($null -eq $fn_e) { 'gone' } else { [string]$fn_e.state })
            return $fn_r
        }
        Set-Prop $fn_e 'state' 'armed'
        Write-Change $fn_e
    } finally { Unlock-Change $fn_mx }
    # The watch: a run of the task that stays until the change is over, on the computer's own clock of elapsed time.
    $null = Start-ChangeTask $fn_OpId
    $fn_r = New-ChangeResult $true '' ''
    $fn_r.state = 'armed'
    $fn_r.deadlineUtc = $fn_deadline
    return $fn_r
}

# ---- keep, revert now, status ----
# What a request for a change that is not armed answers.
function Get-ChangeAnswer($fn_E) {
    $fn_s = [string](Get-Prop $fn_E 'state')
    $fn_code = $fn_s
    if ($fn_s -eq 'reverted') { $fn_code = 'already_reverted' }
    $fn_r = New-ChangeResult $false $fn_code ''
    $fn_r.state = $fn_s
    return $fn_r
}
# Keeps a change: under the lock, only when it is armed and not yet due. Sets kept, removes the task and the runner file, then clears
# "current" and lets go of the lock. Returns { ok, code }: kept, already_reverted (the host put
# it back), reverting, revert_failed, revert_due (the time was up first: the revert is started now), unknown (no record).
function Invoke-ChangeKeep([string]$fn_OpId) {
    $fn_mx = Lock-Change
    try {
        $fn_e = Read-Change $fn_OpId
        if ($null -eq $fn_e) { return (New-ChangeResult $false 'unknown' '') }
        $fn_s = [string](Get-Prop $fn_e 'state')
        if ($fn_s -eq 'kept') { $fn_r = New-ChangeResult $true 'kept' ''; $fn_r.state = 'kept'; return $fn_r }
        if ($fn_s -ne 'armed') { return (Get-ChangeAnswer $fn_e) }
        if ((Get-ChangeDue $fn_e) -ne '') {
            $null = Start-ChangeTask $fn_OpId
            $fn_r = New-ChangeResult $false 'revert_due' ''
            $fn_r.state = $fn_s
            return $fn_r
        }
        Set-Prop $fn_e.revert 'keptAt' (Get-NowText)
        Set-Prop $fn_e 'state' 'kept'
        Set-Prop $fn_e 'endedAt' (Get-NowText)
        Write-Change $fn_e
        Remove-ChangeTask $fn_OpId $true
        Remove-ChangeRunnerFile $fn_OpId
        Clear-ChangeCurrent $fn_OpId
        $fn_r = New-ChangeResult $true 'kept' ''
        $fn_r.state = 'kept'
        return $fn_r
    } finally { Unlock-Change $fn_mx }
}
# Asks for the revert now: the record is marked and the task started, so the revert is the task's and does not depend on the
# caller. Returns { ok, code }: reverting, or what Invoke-ChangeKeep answers for a change that is not armed.
function Invoke-ChangeRevertNow([string]$fn_OpId) {
    $fn_mx = Lock-Change
    try {
        $fn_e = Read-Change $fn_OpId
        if ($null -eq $fn_e) { return (New-ChangeResult $false 'unknown' '') }
        $fn_s = [string](Get-Prop $fn_e 'state')
        if ($fn_s -eq 'reverting') { $fn_r = New-ChangeResult $true 'reverting' ''; $fn_r.state = $fn_s; return $fn_r }
        if ($fn_s -ne 'armed') { return (Get-ChangeAnswer $fn_e) }
        Set-Prop $fn_e.revert 'forceAt' (Get-NowText)
        Write-Change $fn_e
    } finally { Unlock-Change $fn_mx }
    $null = Start-ChangeTask $fn_OpId
    $fn_r = New-ChangeResult $true 'reverting' ''
    $fn_r.state = 'reverting'
    return $fn_r
}
# What the server settles a change from (a read: it changes nothing and takes no lock). state is armed, kept, reverting, reverted,
# revert_failed or unknown (no record, or still arming). The rest is the record's own facts, with the host's time and boot time.
function Get-ChangeStatus([string]$fn_OpId) {
    $fn_e = Read-Change $fn_OpId
    $fn_now = Get-NowText
    if ($null -eq $fn_e) { return [pscustomobject][ordered]@{ found = $false; opId = $fn_OpId; state = 'unknown'; nowUtc = $fn_now } }
    $fn_r = Get-Prop $fn_e 'revert'
    $fn_s = [string](Get-Prop $fn_e 'state')
    if ($fn_s -eq 'arming') { $fn_s = 'unknown' }
    $fn_task = Get-OpTask (Get-ChangeTaskName $fn_OpId)
    return [pscustomobject][ordered]@{
        found = $true
        opId = $fn_OpId
        state = $fn_s
        module = [string](Get-Prop $fn_r 'module')
        action = [string](Get-Prop $fn_e 'action')
        deadlineUtc = (Get-Prop $fn_r 'deadlineUtc')
        windowSeconds = (Get-Prop $fn_r 'windowSeconds')
        probedAt = (Get-Prop $fn_r 'probedAt')
        keptAt = (Get-Prop $fn_r 'keptAt')
        dueBy = (Get-Prop $fn_r 'dueBy')
        result = (Get-Prop $fn_r 'result')
        revision = (Get-Prop $fn_e 'revision')
        createdAt = (Get-Prop $fn_e 'createdAt')
        endedAt = (Get-Prop $fn_e 'endedAt')
        bootTime = (Get-Prop $fn_e 'bootTime')
        nowUtc = $fn_now
        taskPresent = ($null -ne $fn_task)
        taskEnabled = ($null -ne $fn_task -and $fn_task.Settings.Enabled -eq $true)
    }
}

# ---- the runner (the module's runner file calls this last) ----
function Wait-ChangeServices($fn_Names, [int]$fn_Seconds) {
    $fn_until = [datetime]::UtcNow.AddSeconds($fn_Seconds)
    while ([datetime]::UtcNow -lt $fn_until) {
        $fn_all = $true
        foreach ($fn_n in @($fn_Names)) {
            if ([string]$fn_n -eq '') { continue }
            $fn_svc = Get-Service -Name ([string]$fn_n) -ErrorAction SilentlyContinue
            if ($null -ne $fn_svc -and [string]$fn_svc.Status -ne 'Running') { $fn_all = $false }
        }
        if ($fn_all) { return }
        Start-Sleep -Seconds 5
    }
}
# One look at the record, under the lock. Returns 'stay' (armed, not due), 'done' (nothing left for this run) or
# 'finished' (a due change was put back here).
function Invoke-ChangeStep([string]$fn_OpId) {
    $fn_mx = Lock-Change
    try {
        $fn_e = Read-Change $fn_OpId
        if ($null -eq $fn_e) { return 'done' }
        $fn_s = [string](Get-Prop $fn_e 'state')
        $fn_r = Get-Prop $fn_e 'revert'
        if ($fn_s -eq 'arming') {
            if ($null -ne (Get-Prop $fn_r 'probeRequested') -and $null -eq (Get-Prop $fn_r 'probedAt')) {
                $fn_ok = $true
                if ($null -ne (Get-Command -Name 'Restore-ChangeState' -CommandType Function -ErrorAction SilentlyContinue)) {
                    if ($null -ne (Get-Command -Name 'Test-ChangeProbe' -CommandType Function -ErrorAction SilentlyContinue)) { $fn_ok = [bool](Test-ChangeProbe $fn_e) }
                } else { $fn_ok = $false }
                if ($fn_ok) { Set-Prop $fn_r 'probedAt' (Get-NowText); Write-Change $fn_e }
                return 'done'
            }
            # An arm that never finished: the caller died before anything was changed.
            $fn_at = ConvertTo-UtcTime (Get-Prop $fn_e 'createdAt')
            if ($null -ne $fn_at -and ([datetime]::UtcNow - $fn_at).TotalSeconds -gt 120) {
                Set-Prop $fn_e 'state' 'reverted'
                Set-Prop $fn_e 'endedAt' (Get-NowText)
                Set-Prop $fn_r 'result' ([pscustomobject][ordered]@{ ok = $true; errors = @(); note = 'arm_abandoned'; at = (Get-NowText) })
                Write-Change $fn_e
                Clear-ChangeCurrent $fn_OpId
                Remove-ChangeRunnerFile $fn_OpId
                Remove-ChangeTask $fn_OpId $false
            }
            return 'done'
        }
        if ($fn_s -ne 'armed' -and $fn_s -ne 'reverting') {
            # over already (a keep that removed the task before this run began, or a revert that was interrupted at its end)
            Remove-ChangeTask $fn_OpId $false
            return 'done'
        }
        $fn_due = ''
        if ($fn_s -eq 'reverting') { $fn_due = 'resumed' } else { $fn_due = Get-ChangeDue $fn_e }
        if ($fn_due -eq '') { return 'stay' }
        Wait-ChangeServices @(Get-Prop $fn_r 'waitServices') 300
        Set-Prop $fn_e 'state' 'reverting'
        Set-Prop $fn_r 'dueBy' $fn_due
        Write-Change $fn_e
        $fn_res = $null
        try { $fn_res = Restore-ChangeState $fn_e } catch { $fn_res = [pscustomobject]@{ ok = $false; errors = @([string]$_.Exception.Message) } }
        $fn_good = ($null -ne $fn_res -and [bool](Get-Prop $fn_res 'ok'))
        $fn_errs = @()
        if ($null -ne $fn_res) { $fn_errs = @(Get-Prop $fn_res 'errors') }
        $fn_e = Read-Change $fn_OpId
        $fn_r = Get-Prop $fn_e 'revert'
        if ($fn_good) { Set-Prop $fn_e 'state' 'reverted' } else { Set-Prop $fn_e 'state' 'revert_failed' }
        Set-Prop $fn_e 'endedAt' (Get-NowText)
        Set-Prop $fn_r 'result' ([pscustomobject][ordered]@{ ok = $fn_good; errors = $fn_errs; at = (Get-NowText) })
        if (-not $fn_good) { Set-Prop $fn_e 'error' ([pscustomobject][ordered]@{ code = 'revert_failed'; message = 'The change could not be put back completely.' }) }
        Write-Change $fn_e
        Clear-ChangeCurrent $fn_OpId
        Remove-ChangeRunnerFile $fn_OpId
        return 'finished'
    } finally { Unlock-Change $fn_mx }
}
# The whole run: look, and while the change is armed and not due, look again every 5 seconds on the computer's own clocks. A due
# change is put back; the task is then removed (the last thing, since it may end this process).
function Invoke-ChangeRunner([string]$fn_OpId) {
    while ($true) {
        $fn_what = Invoke-ChangeStep $fn_OpId
        if ($fn_what -eq 'finished') {
            Remove-ChangeTask $fn_OpId $false
            return
        }
        if ($fn_what -eq 'done') { return }
        Start-Sleep -Seconds 5
    }
}

# A BITS job by its ID, across every user and session (the runner is SYSTEM, and a resume may come from another session). Get-BitsTransfer cannot take -JobId
# with -AllUsers on Windows PowerShell 5.1 (the parameter set cannot be resolved), so the list is filtered; not found is $null, never an error.
function Get-BitsJobById($fn_Id) {
    $fn_want = ([string]$fn_Id).ToLowerInvariant()
    $fn_hit = @(Get-BitsTransfer -AllUsers -ErrorAction Stop | Where-Object { ([string]$_.JobId).ToLowerInvariant() -eq $fn_want })
    if ($fn_hit.Count -eq 0) { return $null }
    return $fn_hit[0]
}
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
# The checkpoint the machine is at now ("Now": the parent of its realized settings), as a GUID text, or '' for none. Never read it from
# Get-VM's ParentCheckpointId: that can stay at the old value for a long time after a checkpoint was applied (seen 15 seconds and more,
# until something lists the checkpoints), where the settings object shows the new one at once.
function Get-VmNowCheckpoint($fn_Vm) {
    $fn_id = ConvertTo-GuidText $fn_Vm.Id
    $fn_found = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSettingData -Filter "VirtualSystemType='Microsoft:Hyper-V:System:Realized'" | Where-Object { [string]$_.ConfigurationID -eq $fn_id })
    if ($fn_found.Count -ne 1 -or $null -eq $fn_found[0].Parent) { return '' }
    $fn_parentRef = $fn_found[0].Parent
    $fn_parentText = [string]$fn_parentRef
    if ($fn_parentRef -is [Microsoft.Management.Infrastructure.CimInstance]) { $fn_parentText = [string]$fn_parentRef.InstanceID }
    $fn_idMatch = [regex]::Match($fn_parentText, 'Microsoft:([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})')
    if (-not $fn_idMatch.Success) { return '' }
    return (ConvertTo-GuidText $fn_idMatch.Groups[1].Value)
}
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
# What the other open operations have reserved on the volume of a path: the server sends _reserved as {"<lower-case drive letter>": bytes}
# (contract section 4); the body passes it in as $fn_Reserved (Get-Prop $p '_reserved'), because a library never reads $p itself (the AST check
# follows a value made from $p by variable name through the whole script). A $null, a missing key or a value that is no number is none.
function Get-ReservedBytes([string]$fn_Path, $fn_Reserved) {
    if ([string]::IsNullOrEmpty($fn_Path) -or $null -eq $fn_Reserved) { return [long]0 }
    $fn_v = Get-Prop $fn_Reserved $fn_Path.Substring(0, 1).ToLowerInvariant()
    if ($null -eq $fn_v) { return [long]0 }
    $fn_n = [long]0
    if (-not [long]::TryParse(([string]$fn_v), [ref]$fn_n) -or $fn_n -lt 0) { return [long]0 }
    return $fn_n
}
function Get-SpaceReserve([string]$fn_Path, [long]$fn_Bytes, $fn_Reserved) {
    $fn_vol = Get-VolumeSpace $fn_Path
    $fn_reserve = [long][math]::Max([double]($fn_vol.total / 10), [double](20GB))
    $fn_other = Get-ReservedBytes $fn_Path $fn_Reserved
    $fn_after = [long]$fn_vol.free - $fn_other - $fn_Bytes
    return [ordered]@{ ok = ($fn_after -ge $fn_reserve); freeBytes = [long]$fn_vol.free; reserveBytes = $fn_reserve; reservedBytes = $fn_other; afterBytes = $fn_after }
}
function Assert-SpaceReserve([string]$fn_Path, [long]$fn_Bytes, $fn_Reserved) {
    $fn_s = Get-SpaceReserve $fn_Path $fn_Bytes $fn_Reserved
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

# ---- the registry and the mutex: hostrun's helpers (winmod/hostrun/src/lib.txt) with this module's root, under today's names ----
function Get-OpRegistryBase { return (Get-HostRunBase) }
function Initialize-OpRegistry { Initialize-HostRunRegistry 'HyperV' @('Ops', 'Tombstones', 'Hold') }
function Open-OpKey([string]$fn_Sub, [bool]$fn_Write) { return (Open-HostRunKey 'HyperV' $fn_Sub $fn_Write) }
function Test-OpSubKey([string]$fn_Sub) { return (Test-HostRunSubKey 'HyperV' $fn_Sub) }
function New-OpSubKey([string]$fn_Sub) { New-HostRunSubKey 'HyperV' $fn_Sub }
function Remove-OpSubKey([string]$fn_Sub) { Remove-HostRunSubKey 'HyperV' $fn_Sub }
function Get-OpSubKeyNames([string]$fn_Sub) { return (Get-HostRunSubKeyNames 'HyperV' $fn_Sub) }
function Get-OpValue([string]$fn_Sub, [string]$fn_Name) { return (Get-HostRunValue 'HyperV' $fn_Sub $fn_Name) }
function Set-OpValue([string]$fn_Sub, [string]$fn_Name, [string]$fn_Text) { Set-HostRunValue 'HyperV' $fn_Sub $fn_Name $fn_Text }
function Read-OpJson([string]$fn_Sub, [string]$fn_Name) { return (Read-HostRunJson 'HyperV' $fn_Sub $fn_Name) }
# Every journal, tombstone and hold writer holds this mutex while it reads and writes. Returns the mutex; Unlock-OpJournal lets it go.
function Lock-OpJournal { return (Lock-HostRun 'HyperV') }
function Unlock-OpJournal($fn_Mx) { Unlock-HostRun $fn_Mx }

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
        await = ((Get-Field $fn_Def 'await') -eq $true)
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
# ---- the folders a machine leaves empty (only Remove-FolderIfEmpty removes one, and it never takes a folder that holds anything) ----
# The folders Hyper-V makes inside a machine's folder. A move leaves "UndoLog Configuration" behind, empty.
function Get-VmSubFolderNames { return @('Virtual Machines', 'Snapshots', 'Virtual Hard Disks', 'UndoLog Configuration', 'Planned Virtual Machines') }

# A folder goes only when it is empty, is not a drive root or a default folder of the host, and passes the path rules.
function Remove-EmptyFolder([string]$fn_Folder, [string[]]$fn_Defaults) {
    if ([string]::IsNullOrEmpty($fn_Folder) -or $fn_Folder.TrimEnd('\').Length -le 2) { return $false }
    foreach ($fn_d in $fn_Defaults) { if ($fn_d -and $fn_Folder.TrimEnd('\').Equals($fn_d.TrimEnd('\'), 'OrdinalIgnoreCase')) { return $false } }
    return (Remove-FolderIfEmpty $fn_Folder)
}

# A folder and the folders in it, deepest first, each only when it holds nothing. Never through a link.
function Remove-EmptyTree([string]$fn_Folder, [int]$fn_Depth) {
    if ($fn_Depth -gt 4 -or -not (Test-Path -LiteralPath $fn_Folder -PathType Container) -or (Test-ReparseUnder $fn_Folder)) { return }
    foreach ($fn_d in [System.IO.Directory]::GetDirectories($fn_Folder)) { Remove-EmptyTree $fn_d ($fn_Depth + 1) }
    [void](Remove-FolderIfEmpty $fn_Folder)
}

# The folders this host's records, and the tombstones of its old ones, know as this virtual machine's own (Get-OpFolders).
function Get-VmKnownFolders([string]$fn_VmId) {
    $fn_found = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -ne $fn_e -and ([string]$fn_e.vmId -eq $fn_VmId -or (Get-ImportedVmId $fn_e) -eq $fn_VmId)) { $fn_found += @(Get-OpFolders $fn_e) }
    }
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        $fn_t = $null
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone' } catch { $fn_t = $null }
        if ($null -ne $fn_t -and ([string](Get-Prop $fn_t 'vmId') -eq $fn_VmId -or [string](Get-Prop $fn_t 'importedVmId') -eq $fn_VmId)) { $fn_found += @(Get-Prop $fn_t 'folders') }
    }
    return @($fn_found | Where-Object { $null -ne $_ })
}

# Whether an empty folder the machine's files were in may go: only one EasyRMM made for it (a move's new folder) or one with
# the machine's name, and never a drive root, a default folder of the host or a folder above one. A folder someone chose
# that held this machine's files and now holds nothing stays: it may be where others go next.
function Test-VmOwnFolder([string]$fn_Folder, [string]$fn_VmName, [bool]$fn_Made, [string[]]$fn_Defaults) {
    $fn_dir = $fn_Folder.TrimEnd('\')
    if ($fn_dir.Length -le 2) { return $false }
    foreach ($fn_d in $fn_Defaults) { if ($fn_d -and ($fn_d.TrimEnd('\') + '\').StartsWith($fn_dir + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false } }
    return ($fn_Made -or ($fn_VmName -ne '' -and [System.IO.Path]::GetFileName($fn_dir) -eq $fn_VmName))
}

# Removes the folders of a machine that are left empty once it, or its files, are gone. Two kinds, both the machine's own:
#   * the folders named by its ID that Hyper-V makes (a replica's "Hyper-V Replica\Virtual hard disks\<ID>" and its like),
#     below the machine's own folders, the host's default folders and the folders its files were in;
#   * the folders its files were in: one a move made or a record names, or one with the machine's name.
# $fn_Files are files of the machine that were deleted or left behind, $fn_Roots its folders as Hyper-V had them.
function Remove-VmEmptyFolders([string]$fn_VmName, [string]$fn_VmId, $fn_Files, [string[]]$fn_Roots, [string[]]$fn_Defaults) {
    $fn_byId = New-Object System.Collections.ArrayList
    if ($fn_VmId -ne '') {
        # A folder named by the ID sits in one of those Hyper-V makes: the one above that is where its others are.
        $fn_bases = @(@($fn_Roots) + @($fn_Defaults))
        foreach ($fn_at in @(@($fn_Roots) + @($fn_Files | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetDirectoryName([string]$_) }) | Where-Object { $_ })) {
            $fn_dir = ([string]$fn_at).TrimEnd('\')
            if ([System.IO.Path]::GetFileName($fn_dir) -ne $fn_VmId) { continue }
            [void]$fn_byId.Add($fn_dir)
            $fn_bases += [string][System.IO.Path]::GetDirectoryName([string][System.IO.Path]::GetDirectoryName($fn_dir))
        }
        foreach ($fn_base in @($fn_bases | Where-Object { $_ } | Select-Object -Unique)) {
            foreach ($fn_root in @($fn_base, (Join-Path $fn_base 'Hyper-V Replica'))) {
                foreach ($fn_sub in (Get-VmSubFolderNames)) { [void]$fn_byId.Add((Join-Path (Join-Path $fn_root $fn_sub) $fn_VmId)) }
            }
        }
    }
    $fn_found = @{}
    foreach ($fn_k in @(Get-VmKnownFolders $fn_VmId)) {
        $fn_dir = ([string]$fn_k.path).TrimEnd('\')
        if ($fn_dir -ne '') { $fn_found[$fn_dir] = ($fn_found[$fn_dir] -eq $true -or $fn_k.made -eq $true) }
    }
    foreach ($fn_f in @($fn_Files | Where-Object { $_ })) {
        $fn_dir = [string][System.IO.Path]::GetDirectoryName([string]$fn_f)
        if ($fn_VmId -ne '' -and [System.IO.Path]::GetFileName($fn_dir) -eq $fn_VmId) { continue }
        if ([System.IO.Path]::GetFileName($fn_dir) -eq 'Virtual Hard Disks') { $fn_dir = [string][System.IO.Path]::GetDirectoryName($fn_dir) }
        if ($fn_VmName -ne '' -and $fn_dir -ne '' -and [System.IO.Path]::GetFileName($fn_dir) -eq $fn_VmName -and -not $fn_found.ContainsKey($fn_dir)) { $fn_found[$fn_dir] = $false }
    }
    foreach ($fn_dir in $fn_byId) { Remove-EmptyTree $fn_dir 0 }
    foreach ($fn_dir in @($fn_found.Keys | Sort-Object -Property Length -Descending)) {
        if (-not (Test-VmOwnFolder $fn_dir $fn_VmName $fn_found[$fn_dir] $fn_Defaults)) { continue }
        foreach ($fn_sub in (Get-VmSubFolderNames)) { [void](Remove-EmptyFolder (Join-Path $fn_dir $fn_sub) $fn_Defaults) }
        [void](Remove-EmptyFolder $fn_dir $fn_Defaults)
    }
}

# The folders a record knows as its virtual machine's own: one it made for the machine's files (made), and the ones the
# machine was moved or copied from or to.
function Get-OpFolders($fn_E) {
    $fn_found = @()
    $fn_moves = @('storage_move', 'migrate_send', 'migrate_receive', 'import_copy')
    foreach ($fn_o in @(Get-Prop $fn_E 'outputs')) {
        $fn_k = [string](Get-Prop $fn_o 'kind')
        # A folder made on a share is not a folder of this computer: no later clean-up here goes to it.
        if ($fn_k -eq 'madeFolder') { if (-not ([string]$fn_o.value).StartsWith('\\')) { $fn_found += [pscustomobject][ordered]@{ path = [string]$fn_o.value; made = $true } } }
        elseif ($fn_k -eq 'folder' -and $fn_moves -contains [string]$fn_E.kind) { $fn_found += [pscustomobject][ordered]@{ path = [string]$fn_o.value; made = $false } }
    }
    return $fn_found
}
function New-OpTombstone($fn_E) {
    $fn_t = [pscustomobject][ordered]@{
        journalVersion = 1
        opId = [string]$fn_E.opId
        kind = [string]$fn_E.kind
        action = [string]$fn_E.action
        vmId = $fn_E.vmId
        state = [string]$fn_E.state
        endedAt = $fn_E.endedAt
        epoch = [int]$fn_E.epoch
        tombstonedAt = (Get-NowText)
        folders = @(Get-OpFolders $fn_E)
    }
    # An import keeps the ID of the machine it registered, and what it copied under another ID, so both are known after the record goes.
    $fn_id = Get-ImportedVmId $fn_E
    if ($fn_id -ne '') { Set-Prop $fn_t 'importedVmId' $fn_id }
    $fn_copy = Get-ImportedCopy $fn_E
    if ($null -ne $fn_copy -and [string]$fn_E.state -eq 'succeeded') { Set-Prop $fn_t 'imported' $fn_copy }
    return $fn_t
}

# ---- a folder a request asks to have made (createFolder): only the levels that are missing, never in a system folder or through a link ----
# Why a folder of this computer may not be made ('' when it may).
function Get-NewFolderReason([string]$fn_Path) {
    if ($fn_Path.Length -gt 248 -or $fn_Path -notmatch '^[A-Za-z]:\\') { return 'A new folder must be on a disk of this computer, as D:\Exports, and not longer than 248 characters.' }
    if ($fn_Path.IndexOfAny([char[]]@('[', ']', '`', '*', '?', '"', '<', '>', '|')) -ge 0 -or $fn_Path.IndexOf(':', 2) -ge 0) { return 'The path has a character that is not allowed.' }
    foreach ($fn_seg in $fn_Path.Substring(3).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($fn_seg -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
        if ($fn_seg.EndsWith('.') -or $fn_seg.EndsWith(' ')) { return 'The path has a part that is not a plain name.' }
    }
    $fn_full = [System.IO.Path]::GetFullPath($fn_Path).TrimEnd('\')
    if ($fn_full.Length -le 2) { return 'A drive root is not made.' }
    $fn_drive = $fn_full.Substring(0, 2) + '\'
    $fn_blocked = @(($fn_drive + 'Windows'), ($fn_drive + 'Program Files'), ($fn_drive + 'Program Files (x86)'), ($fn_drive + 'ProgramData'))
    foreach ($fn_n in @('Windows', 'ProgramFiles', 'ProgramFilesX86', 'CommonApplicationData')) { $fn_blocked += [Environment]::GetFolderPath($fn_n) }
    foreach ($fn_b in $fn_blocked) {
        if ($fn_b -and ($fn_full.Equals($fn_b, [StringComparison]::OrdinalIgnoreCase) -or $fn_full.StartsWith($fn_b + '\', [StringComparison]::OrdinalIgnoreCase))) { return 'A folder is not made in Windows, Program Files or ProgramData.' }
    }
    if (Test-ReparseUnder $fn_full) { return 'The path goes through a link (a reparse point), which is not allowed.' }
    return ''
}
# The levels of a folder that are not there, the highest first. A level that is a file refuses.
function Get-MissingLevels([string]$fn_Path) {
    $fn_walk = $fn_Path.TrimEnd('\')
    $fn_missing = @()
    while (-not [string]::IsNullOrEmpty($fn_walk) -and $fn_walk.Length -gt 2 -and -not (Test-Path -LiteralPath $fn_walk -PathType Container)) {
        if (Test-Path -LiteralPath $fn_walk) { Stop-With 'path_refused' 'A file has the name of one of the folders, so it cannot be made.' }
        $fn_missing = @($fn_walk) + $fn_missing
        $fn_walk = [System.IO.Path]::GetDirectoryName($fn_walk)
    }
    return $fn_missing
}
# What a script asks before it starts: a missing folder of this computer can be made. Nothing is made here.
function Assert-NewFolder([string]$fn_Path) {
    $fn_why = Get-NewFolderReason $fn_Path
    if ($fn_why -ne '') { Stop-With 'path_refused' $fn_why }
    $null = @(Get-MissingLevels $fn_Path)
}
# Makes a requested folder level by level. Every level is written down (madeFolder) before it is made, so that a Roll back and a later
# clean-up can take it away again while it is empty. A share's folder is checked by its caller, which opened the share.
function New-RequestedFolder($fn_E, [string]$fn_Path, [int]$fn_Step) {
    $fn_local = -not $fn_Path.StartsWith('\\')
    if ($fn_local) { $fn_why = Get-NewFolderReason $fn_Path; if ($fn_why -ne '') { Stop-With 'path_refused' $fn_why } }
    $fn_levels = @(Get-MissingLevels $fn_Path)
    if ($fn_levels.Count -eq 0) { return }
    foreach ($fn_level in $fn_levels) {
        if (@($fn_E.outputs | Where-Object { [string]$_.kind -eq 'madeFolder' -and [string]$_.value -eq $fn_level -and [string]$_.state -ne 'gone' }).Count -eq 0) { $null = Add-OpOutput $fn_E 'madeFolder' $fn_level $fn_Step $false $null }
    }
    $null = Save-OpEntry $fn_E $false
    foreach ($fn_level in $fn_levels) {
        $null = [System.IO.Directory]::CreateDirectory($fn_level)
        if ($fn_local -and (Test-ReparseUnder $fn_level)) { Stop-With 'path_refused' 'The path goes through a link (a reparse point), which is not allowed.' }
    }
}
# The folders an operation made go when it did not succeed, each only while it holds nothing, deepest first.
function Remove-MadeFolders($fn_E) {
    $fn_made = @(@($fn_E.outputs) | Where-Object { $null -ne $_ -and [string]$_.kind -eq 'madeFolder' -and [string]$_.state -ne 'gone' })
    foreach ($fn_o in @($fn_made | Sort-Object -Property { ([string]$_.value).Length } -Descending)) {
        $fn_dir = [string]$fn_o.value
        if ($fn_dir.StartsWith('\\')) {
            # A share's folder is taken away by the transfer package, whose steps file is loaded for the operations that make one.
            if ($null -ne (Get-Command -Name Remove-TxEmptyFolder -ErrorAction SilentlyContinue)) { Remove-TxEmptyFolder $fn_dir }
        } else {
            $null = Remove-FolderIfEmpty $fn_dir
        }
    }
}

# ---- what an import with a new ID leaves of the export it copied ----
# The SHA-256 of a file, read in large blocks: Get-FileHash reads 4 KB at a time, and in a runner task took over 16 minutes for a 4 GB disk
# on the lab host; this took under 2 (2026-12-26).
function Get-TxSha256([string]$fn_Path) {
    $fn_stream = New-Object System.IO.FileStream($fn_Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 4194304, [System.IO.FileOptions]::SequentialScan)
    try {
        $fn_sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $fn_block = New-Object byte[] 4194304
            while (($fn_n = $fn_stream.Read($fn_block, 0, $fn_block.Length)) -gt 0) { $null = $fn_sha.TransformBlock($fn_block, 0, $fn_n, $null, 0) }
            $null = $fn_sha.TransformFinalBlock($fn_block, 0, 0)
            return ([System.BitConverter]::ToString($fn_sha.Hash) -replace '-', '').ToLowerInvariant()
        } finally { $fn_sha.Dispose() }
    } finally { $fn_stream.Dispose() }
}
# The ID of the virtual machine an import record registered, or ''.
function Get-ImportedVmId($fn_E) {
    if (@('import', 'import_copy') -notcontains [string]$fn_E.kind) { return '' }
    foreach ($fn_o in @(Get-Prop $fn_E 'outputs')) { if ([string](Get-Prop $fn_o 'kind') -eq 'vm') { return [string]$fn_o.value } }
    return ''
}
# What an import with a copy and a new ID copied under the exported machine's ID, as its record keeps it: {vmId (the new one), name, root,
# files}; $null for anything else. Only configuration, guest state and runtime state files of the export's manifest are in it.
function Get-ImportedCopy($fn_E) {
    if ([string]$fn_E.kind -ne 'import_copy' -or [string](Get-Prop (Get-Prop $fn_E 'params') 'mode') -ne 'newId') { return $null }
    $fn_id = Get-ImportedVmId $fn_E
    $fn_root = [string](Get-Prop $fn_E.params 'final')
    if ($fn_id -eq '' -or $fn_root -eq '') { return $null }
    $fn_files = @(Get-Prop $fn_E.params 'files' | Where-Object { [string](Get-Prop $_ 'path') -match '^(Virtual Machines|Snapshots)\\[^\\]+\.(vmcx|vmrs|vmgs|vsv|bin)$' })
    if ($fn_files.Count -eq 0) { return $null }
    return [pscustomobject][ordered]@{ vmId = $fn_id; name = [string](Get-Prop $fn_E.params 'vmName'); root = $fn_root; files = $fn_files }
}
# The finished imports this host remembers, from its records and from the tombstones of old ones: {opId, copy}.
function Get-ImportedCopies {
    $fn_found = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e -or [string]$fn_e.state -ne 'succeeded') { continue }
        $fn_copy = Get-ImportedCopy $fn_e
        if ($null -ne $fn_copy) { $fn_found += [pscustomobject]@{ opId = $fn_id; copy = $fn_copy } }
    }
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        $fn_t = $null
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone' } catch { $fn_t = $null }
        if ($null -ne $fn_t -and $null -ne (Get-Prop $fn_t 'imported')) { $fn_found += [pscustomobject]@{ opId = $fn_id; copy = $fn_t.imported } }
    }
    return $fn_found
}
# Which of those copied files are still there and are nobody's: {index, path, size}. A file is one only when it is still what was copied
# (size and SHA-256), in the folder the import made, named by an ID that is neither the new machine's nor one of its checkpoints', and not
# named by any of its settings. Nothing is one while another machine uses the folder, or while Hyper-V cannot be read.
function Get-ImportStrays($fn_Copy) {
    $fn_root = ([string]$fn_Copy.root).TrimEnd('\')
    if ($fn_root -eq '' -or -not (Test-Path -LiteralPath $fn_root -PathType Container)) { return @() }
    $fn_id = ([string]$fn_Copy.vmId).ToLowerInvariant()
    $fn_keep = @{ $fn_id = $true }
    $fn_named = @{}
    try {
        $fn_fu = Get-VmFileUse @()
        $fn_top = $fn_root.ToLowerInvariant()
        foreach ($fn_key in @($fn_fu.Roots.Keys)) {
            if (($fn_key -eq $fn_top -or $fn_key.StartsWith($fn_top + '\')) -and [string]$fn_fu.Roots[$fn_key].owner -ne $fn_id) { return @() }
        }
        foreach ($fn_vm in @(Hyper-V\Get-VM -ErrorAction Stop | Where-Object { (ConvertTo-GuidText $_.Id) -eq $fn_id })) {
            foreach ($fn_s in @(Hyper-V\Get-VMSnapshot -VM $fn_vm -ErrorAction Stop)) { $fn_keep[(ConvertTo-GuidText $fn_s.Id)] = $true }
        }
        foreach ($fn_set in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSettingData -ErrorAction Stop)) {
            if (([string](Get-Prop $fn_set 'VirtualSystemIdentifier')).ToLowerInvariant() -ne $fn_id) { continue }
            foreach ($fn_prop in $fn_set.PSObject.Properties) {
                $fn_text = [string]$fn_prop.Value
                if ($fn_text -match '\.(vmcx|vmrs|vmgs|vsv|bin)$') { $fn_named[($fn_text -split '\\')[-1].ToLowerInvariant()] = $true }
            }
        }
    } catch { return @() }
    $fn_found = @()
    $fn_index = -1
    foreach ($fn_f in @($fn_Copy.files)) {
        $fn_index++
        $fn_parts = ([string]$fn_f.path).Split([char[]]@('\'))
        $fn_leaf = [string]$fn_parts[$fn_parts.Count - 1]
        $fn_g = [guid]::Empty
        if (-not [guid]::TryParse(($fn_leaf -replace '\.[^.]*$', ''), [ref]$fn_g)) { continue }
        if ($fn_keep.ContainsKey($fn_g.ToString()) -or $fn_named.ContainsKey($fn_leaf.ToLowerInvariant())) { continue }
        $fn_path = Join-Path $fn_root ([string]$fn_f.path)
        if (-not (Test-Path -LiteralPath $fn_path -PathType Leaf) -or (Test-ReparseUnder $fn_path) -or (Get-PathReason $fn_path $true) -ne '') { continue }
        try {
            $fn_size = [long]([System.IO.FileInfo]$fn_path).Length
            if ($fn_size -ne [long]$fn_f.size -or (Get-TxSha256 $fn_path) -ne [string]$fn_f.sha256) { continue }
        } catch { continue }
        $fn_found += [pscustomobject]@{ index = $fn_index; path = $fn_path; size = $fn_size }
    }
    return $fn_found
}
# Deletes what Get-ImportStrays names (all of it, or the one at $fn_Only) and returns the paths that went. A file Hyper-V holds open stays.
# They carry the exported machine's ID, which the server may list as registered elsewhere, so Remove-FileSafely would keep every one.
function Remove-ImportStrays($fn_Copy, [int]$fn_Only = -1) {
    $fn_gone = @()
    foreach ($fn_s in @(Get-ImportStrays $fn_Copy)) {
        if ($fn_Only -ge 0 -and [int]$fn_s.index -ne $fn_Only) { continue }
        try { [System.IO.File]::Delete([string]$fn_s.path); $fn_gone += [string]$fn_s.path } catch { $null = $_ }
    }
    return $fn_gone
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

# ---- the two hosts of a pair (ADR-0115 section 1.2): what a receive waits for, and a send's migration job found again ----
# A GUID in its canonical lower-case form without braces, or '' when it is none.
function ConvertTo-PlainGuid($fn_v) {
    $fn_g = [guid]::Empty
    if ($null -eq $fn_v -or -not [guid]::TryParse(([string]$fn_v).Trim('{', '}'), [ref]$fn_g)) { return '' }
    return $fn_g.ToString()
}
# True when the path is the folder or anything under it (both made full first; a path that cannot be made full is not inside).
function Test-PathInside([string]$fn_Path, [string]$fn_Folder) {
    if ([string]::IsNullOrEmpty($fn_Path) -or [string]::IsNullOrEmpty($fn_Folder)) { return $false }
    try {
        $fn_full = [System.IO.Path]::GetFullPath($fn_Path).TrimEnd('\')
        $fn_base = [System.IO.Path]::GetFullPath($fn_Folder).TrimEnd('\')
    } catch { return $false }
    return ($fn_full.Equals($fn_base, [StringComparison]::OrdinalIgnoreCase) -or $fn_full.StartsWith($fn_base + '\', [StringComparison]::OrdinalIgnoreCase))
}
# A VM by its ID as Hyper-V's WMI shows it at this moment: {statuses (OperationalStatus), enabledState, root (where its configuration is)},
# or $null when this host has no such VM. Never from Get-VM: in a process that lives on (the runner), Get-VM hands back the object it made
# before, and a VM that arrived during a move kept "migrating" there for good (seen on the lab, W3-3); Msvm_ComputerSystem is read anew.
function Get-VmCimNow([string]$fn_VmId) {
    $fn_id = ConvertTo-PlainGuid $fn_VmId
    if ($fn_id -eq '') { return $null }
    $fn_cs = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -ErrorAction SilentlyContinue | Where-Object { (ConvertTo-PlainGuid (Get-Text $_ 'Name')) -eq $fn_id })
    if ($fn_cs.Count -ne 1) { return $null }
    $fn_root = ''
    foreach ($fn_set in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSettingData -Filter "VirtualSystemType='Microsoft:Hyper-V:System:Realized'" -ErrorAction SilentlyContinue)) {
        if ((ConvertTo-PlainGuid (Get-Text $fn_set 'VirtualSystemIdentifier')) -eq $fn_id) { $fn_root = Get-Text $fn_set 'ConfigurationDataRoot' }
    }
    $fn_statuses = @()
    foreach ($fn_v in @(Get-Prop $fn_cs[0] 'OperationalStatus')) { if ($null -ne $fn_v) { $fn_statuses += [int]$fn_v } }
    return [pscustomobject]@{ statuses = $fn_statuses; enabledState = [int](Get-Prop $fn_cs[0] 'EnabledState'); root = $fn_root }
}
# The await step of a receive: 'done' when a VM with this ID is registered on this host and settled (no secondary status: Hyper-V is not
# working on it), and its configuration is in the folder the receive made; 'notdone' otherwise: not there yet, still arriving, or somewhere
# else. It only reads.
function Test-VmRegisteredHere([string]$fn_VmId, [string]$fn_Folder) {
    $fn_now = Get-VmCimNow $fn_VmId
    if ($null -eq $fn_now) { return 'notdone' }
    foreach ($fn_s in @($fn_now.statuses)) { if ($fn_s -ge 32768) { return 'notdone' } }
    if (-not (Test-PathInside ([string]$fn_now.root) $fn_Folder)) { return 'notdone' }
    return 'done'
}
# True when this host has the VM, registered or planned (a VM Hyper-V is still bringing in is planned first): a receive is then never
# released (vm_arrived).
function Test-VmHereOrPlanned([string]$fn_VmId) {
    $fn_id = ConvertTo-PlainGuid $fn_VmId
    if ($fn_id -eq '') { return $false }
    if ($null -ne (Get-VmCimNow $fn_id)) { return $true }
    foreach ($fn_pcs in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) {
        if ((ConvertTo-PlainGuid (Get-Text $fn_pcs 'Name')) -eq $fn_id) { return $true }
    }
    return $false
}
# The VM a migration job moves: its VirtualSystemName, else the computer system the job names as affected; '' when neither says.
function Get-MigrationJobVm($fn_J) {
    $fn_id = ConvertTo-PlainGuid (Get-Text $fn_J 'VirtualSystemName')
    if ($fn_id -ne '') { return $fn_id }
    foreach ($fn_a in @(Get-CimAssociatedInstance -InputObject $fn_J -Association Msvm_AffectedJobElement -ErrorAction SilentlyContinue)) {
        if ([string]$fn_a.CimClass.CimClassName -eq 'Msvm_ComputerSystem') { return (ConvertTo-PlainGuid (Get-Text $fn_a 'Name')) }
    }
    return ''
}
# The InstanceID of the newest migration job (Msvm_MigrationJob) of this VM submitted at or after $fn_After, or $null. $fn_After is the step's
# startingAt, which the journal flushed before anything was started, so a job found here is the step's own (the contract's lost-ID rule).
# Hyper-V gives TimeSubmitted in whole seconds (a job submitted 0.4 s after startingAt shows the second before it), so the two are
# compared to the second. A step uses it in its Find-Step function; the runner then watches the job by that ID and never starts a second one.
function Find-MigrationJob([string]$fn_VmId, $fn_After) {
    $fn_since = ConvertTo-UtcTime $fn_After
    $fn_want = ConvertTo-PlainGuid $fn_VmId
    if ($null -eq $fn_since -or $fn_want -eq '') { return $null }
    $fn_since = $fn_since.AddTicks(-($fn_since.Ticks % [TimeSpan]::TicksPerSecond))
    $fn_best = $null
    $fn_bestAt = [datetime]::MinValue
    foreach ($fn_j in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_MigrationJob -ErrorAction SilentlyContinue)) {
        $fn_at = Get-Prop $fn_j 'TimeSubmitted'
        if ($null -eq $fn_at) { continue }
        $fn_at = ([datetime]$fn_at).ToUniversalTime()
        if ($fn_at -lt $fn_since -or $fn_at -le $fn_bestAt) { continue }
        if ((Get-MigrationJobVm $fn_j) -ne $fn_want) { continue }
        $fn_best = [string]$fn_j.InstanceID
        $fn_bestAt = $fn_at
    }
    return $fn_best
}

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
# Whether a file lies under a configuration, snapshot, smart paging or checkpoint location that Hyper-V reports for the VM $fn_Id (the VM's own roots,
# and its checkpoints', which are recorded under the VM's ID). For the ID of a checkpoint or a planned VM, which no root names as its owner,
# any reported location counts: that only keeps more.
function Test-LiveVmFile($fn_Fu, [string]$fn_Path, [string]$fn_Id) {
    $fn_c = $fn_Path.ToLowerInvariant()
    $fn_owned = $false
    foreach ($fn_r in @($fn_Fu.Roots.Values)) { if ([string]$fn_r.owner -eq $fn_Id) { $fn_owned = $true } }
    foreach ($fn_key in @($fn_Fu.Roots.Keys)) {
        if ($fn_owned -and [string]$fn_Fu.Roots[$fn_key].owner -ne $fn_Id) { continue }
        if ($fn_c -eq $fn_key -or $fn_c.StartsWith($fn_key + '\')) { return $true }
    }
    return $false
}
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
        $fn_prefixes = ConvertTo-RegisteredSet $fn_RegisteredIds
        if ($fn_fu.Ids.ContainsKey($fn_id)) {
            # A VM or checkpoint this host knows: only its own live files are kept, those under a location Hyper-V reports for it. A copy with
            # its ID in a name elsewhere (a staged export) is not the VM's file.
            if (Test-LiveVmFile $fn_fu $fn_Path $fn_id) { return (New-FileVerdict $false 'in_use') }
        } elseif ($fn_prefixes -contains $fn_id.Substring(0, 8)) { return (New-FileVerdict $false 'in_use') }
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

# The other function that deletes a file: EasyRMM's own files under %ProgramFiles%\EasyRMM\HyperV and nothing else (hostrun's
# Remove-HostRunFile): the runner's files, and the folder itself once it is empty. It never follows a link.
function Remove-OwnFile([string]$fn_Path) { return (Remove-HostRunFile 'HyperV' $fn_Path) }
# Every file under a folder, at most eight levels and 2,000 files deep (a leftover's or an arriving VM's folder, never a whole volume).
function Get-TreeFiles([string]$fn_Dir, $fn_Acc, [int]$fn_Depth) {
    if ($fn_Depth -gt 8 -or $fn_Acc.Count -gt 2000) { return }
    foreach ($fn_f in [System.IO.Directory]::GetFiles($fn_Dir)) { [void]$fn_Acc.Add($fn_f) }
    foreach ($fn_d in [System.IO.Directory]::GetDirectories($fn_Dir)) { Get-TreeFiles $fn_d $fn_Acc ($fn_Depth + 1) }
}
# The bytes of the files under a folder (Get-TreeFiles' bounds).
function Get-FolderBytes([string]$fn_Path) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    $fn_sum = [long]0
    foreach ($fn_f in $fn_files) { $fn_sum += ([System.IO.FileInfo]$fn_f).Length }
    return $fn_sum
}
# The whole journal key, when nothing is left to keep (the uninstall rule): never while any entry is open.
function Remove-OpRegistry { Remove-HostRunRegistry 'HyperV' }

# ---- the runner's folder, files and task (ADR-0099 section 1b.5) ----
function Get-RunnerFolder { return (Get-HostRunFolder 'HyperV') }
function Get-RunnerAclText { return (Get-HostRunAclText) }
function Get-RunnerTaskName { return 'EasyRMM Hyper-V runner' }
function Get-RunnerFolderState { return (Get-HostRunFolderState 'HyperV') }
function New-RunnerFolder { New-HostRunFolder 'HyperV' }
function Write-RunnerFile([string]$fn_Name, [string]$fn_Text, [string]$fn_Sha) { Write-HostRunFile 'HyperV' $fn_Name $fn_Text $fn_Sha }
# The task's whole action (hostrun's Get-HostRunCommand): the runner file hvrun-<sha8>.ps1, checked inline.
function Get-RunnerCommand([string]$fn_Folder, [string]$fn_Sha, [string]$fn_Prefix) {
    return (Get-HostRunCommand $fn_Folder ('hvrun-' + $fn_Sha.Substring(0, 8) + '.ps1') $fn_Sha $fn_Prefix 'HvRunSha')
}
# Registers the task (SYSTEM, highest rights, no time limit, one instance at a time) unless it already runs exactly this command.
function Register-OpTask([string]$fn_Name, [string]$fn_Command, [bool]$fn_AtStartup) {
    $fn_triggers = @()
    if ($fn_AtStartup) { $fn_triggers = @(New-ScheduledTaskTrigger -AtStartup) }
    Register-HostRunTask $fn_Name $fn_Command $fn_triggers $false
}
# True when a process holds the runner's mutex.
function Test-OpRunnerRunning { return (Test-HostRunRunning 'HyperV') }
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
# The start body of every operation-starting action (contract 6.4 and 7.1), so no package copies it. Call it with positional arguments:
#   Write-Result $true (Start-HvOperation 'create' 'vm_create' (Get-Text $p 'opId') (Get-Prop $p '_hold') $null @('disk', 'vm') $fn_params $fn_steps 'Nothing has been created yet.' $fn_HvRunText $fn_HvRunSha $fn_HvStepsPrefix $fn_HvStepsText $fn_HvStepsSha) $null $null
# $fn_Vm is the VM object the operation names, or $null. $fn_Steps is a list of {name, title, writing, atomic, onFail, rollback}. The body has
# done its checks (space, names, busy) before this call and refuses with a code of the contract's 7.1 list, so the record settles "not
# started". The body passes the request's opId and _hold (a library never reads $p). This function writes the hold and then the entry, arms and starts the runner and waits for its
# acknowledgement. The same opId a second time changes nothing and answers alreadyStarted. It returns the start result
# {opId, jobId, state, revision, epoch, alreadyStarted}; the runner starts the VMMS job, so jobId is null here.
function Start-HvOperation([string]$fn_Kind, [string]$fn_Action, [string]$fn_OpIdText, $fn_Limits, $fn_Vm, [string[]]$fn_Parts, $fn_Params, $fn_Steps, [string]$fn_SafeText, [string]$fn_RunText, [string]$fn_RunSha, [string]$fn_StepsPrefix, [string]$fn_StepsText, [string]$fn_StepsSha) {
    $fn_opId = ConvertTo-GuidText $fn_OpIdText
    if ($fn_opId -eq '') { Stop-With 'invalid_params' 'The request does not carry the operation''s ID.' }
    $fn_vmId = ''
    $fn_vmName = ''
    if ($null -ne $fn_Vm) { $fn_vmId = ConvertTo-GuidText $fn_Vm.Id; $fn_vmName = [string]$fn_Vm.Name }
    $fn_made = New-OpJournal $fn_opId $fn_Kind $fn_Action $fn_vmId $fn_vmName $fn_Parts $fn_Params $fn_Steps $fn_StepsSha $fn_RunSha $fn_Limits $fn_SafeText
    $fn_again = (-not $fn_made.created)
    if (-not $fn_again) {
        $fn_why = Start-OpWithRunner $fn_opId $fn_RunText $fn_RunSha $fn_StepsPrefix $fn_StepsText $fn_StepsSha
        if ($fn_why -ne '') { Stop-With 'runner_unavailable' ('The Hyper-V runner could not be started on this computer (' + $fn_why + '), so nothing was started.') }
    }
    $fn_e = Read-OpEntry $fn_opId
    if ($null -eq $fn_e) { $fn_e = $fn_made.entry }
    return [ordered]@{
        opId = $fn_opId
        jobId = $null
        state = [string](Get-Prop $fn_e 'state')
        revision = [int](Get-Prop $fn_e 'revision')
        epoch = [int](Get-Prop $fn_e 'epoch')
        alreadyStarted = $fn_again
    }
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

# What a guest writes is untrusted (ADR-0104): text from a guest is cut and stripped, and the OS hint is a hint only.
# Text that came from a guest or from Hyper-V's own words: at most $fn_Max characters, no control characters.
function ConvertTo-GuestText($fn_v, [int]$fn_Max) {
    if ($null -eq $fn_v) { return '' }
    $fn_sb = New-Object System.Text.StringBuilder
    foreach ($fn_ch in ([string]$fn_v).ToCharArray()) {
        if ([char]::IsControl($fn_ch) -or [char]::IsSurrogate($fn_ch)) { continue }
        if ($fn_sb.Length -ge $fn_Max) { break }
        [void]$fn_sb.Append($fn_ch)
    }
    return $fn_sb.ToString().Trim()
}

# The guest's key-value items as {Contact, Intrinsic, Guest}: names to data, at most 64 items each, each value cut at 256
# characters. Contact is true only when the Key-Value Pair Exchange integration service is OK; otherwise both lists are empty.
function Get-GuestKvp($fn_Vm) {
    $fn_out = @{ Contact = $false; Intrinsic = @{}; Guest = @{} }
    $fn_svc = @(Hyper-V\Get-VMIntegrationService -VM $fn_Vm -ErrorAction SilentlyContinue | Where-Object { ([string]$_.Name) -ceq 'Key-Value Pair Exchange' })
    if ($fn_svc.Count -ne 1 -or (ConvertTo-EnumText $fn_svc[0].PrimaryOperationalStatus) -ne 'ok') { return $fn_out }
    $fn_ns = 'root\virtualization\v2'
    $fn_want = (ConvertTo-GuidText $fn_Vm.Id)
    $fn_cs = @(Get-CimInstance -Namespace $fn_ns -ClassName Msvm_ComputerSystem | Where-Object { ([string]$_.Name).ToLowerInvariant() -ceq $fn_want })
    if ($fn_cs.Count -ne 1) { return $fn_out }
    $fn_kvp = @(Get-CimAssociatedInstance -InputObject $fn_cs[0] -ResultClassName Msvm_KvpExchangeComponent)
    if ($fn_kvp.Count -lt 1) { return $fn_out }
    $fn_out.Contact = $true
    foreach ($fn_pair in @(@('GuestIntrinsicExchangeItems', 'Intrinsic'), @('GuestExchangeItems', 'Guest'))) {
        $fn_count = 0
        foreach ($fn_xml in @($fn_kvp[0].($fn_pair[0]))) {
            if ($null -eq $fn_xml -or $fn_count -ge 64) { continue }
            $fn_count++
            try {
                $fn_d = [xml]([string]$fn_xml)
                $fn_n = ''
                $fn_v = ''
                foreach ($fn_prop in @($fn_d.INSTANCE.PROPERTY)) {
                    if ([string]$fn_prop.NAME -ceq 'Name') { $fn_n = [string]$fn_prop.InnerText }
                    if ([string]$fn_prop.NAME -ceq 'Data') { $fn_v = [string]$fn_prop.InnerText }
                }
                if ($fn_n -ne '' -and $fn_n.Length -le 255) { $fn_out[$fn_pair[1]][$fn_n] = (ConvertTo-GuestText $fn_v 256) }
            } catch { $null = $_ }
        }
    }
    return $fn_out
}

# windows, linux or unknown: a hint from the guest's own OS name, nothing more. Out of contact, it is unknown.
function Get-GuestOsHint($fn_Kvp) {
    if (-not $fn_Kvp.Contact) { return 'unknown' }
    $fn_name = ''
    if ($fn_Kvp.Intrinsic.ContainsKey('OSName')) { $fn_name = [string]$fn_Kvp.Intrinsic['OSName'] }
    if ($fn_name.StartsWith('Windows', [StringComparison]::OrdinalIgnoreCase) -or $fn_Kvp.Intrinsic.ContainsKey('ProductType')) { return 'windows' }
    if ($fn_name -ne '') { return 'linux' }
    return 'unknown'
}

# The helpers of the switch and adapter scripts (WP-N). Variables here get an fn_ prefix from gen.sh; call these with positional arguments.

# A host that runs the Cluster service is a failover cluster node: a switch must have the same name on every node, so one is not
# renamed or removed here, and a create says to make the same one on the other nodes. A service that exists but does not run (the
# feature is installed, no cluster is joined) is not a node.
function Test-ClusterNode {
    $fn_svc = Get-Service -Name ClusSvc -ErrorAction SilentlyContinue
    return ($null -ne $fn_svc -and [int]$fn_svc.Status -eq 4)
}

# A name that a cmdlet could read as a pattern never reaches one. The server refuses these too; this is the second check.
function Assert-PlainName([string]$fn_Name) {
    if ($fn_Name.Length -lt 1 -or $fn_Name.Length -gt 100 -or $fn_Name -ne $fn_Name.Trim() -or $fn_Name.IndexOfAny([char[]]'*?[]`\/:"<>|') -ge 0) {
        Stop-With 'invalid_params' 'The name is not one a switch or adapter can have.'
    }
}

# The switch with this name, other than the one with $fn_ExceptId, compared as text (a switch name is not case sensitive).
function Test-SwitchNameTaken([string]$fn_Name, [string]$fn_ExceptId) {
    foreach ($fn_s in @(Hyper-V\Get-VMSwitch)) {
        if ((ConvertTo-GuidText $fn_s.Id) -eq $fn_ExceptId) { continue }
        if (([string]$fn_s.Name).Equals($fn_Name, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# The switch an adapter is to be connected to: by ID, and its absence is its own refusal (not the generic not_found).
function Get-SwitchOrRefuse([string]$fn_Id) {
    $fn_g = [guid]::Empty
    if (-not [guid]::TryParse($fn_Id, [ref]$fn_g)) { Stop-With 'switch_missing' 'The virtual switch is not there any more. Read the list again.' }
    $fn_found = @(Hyper-V\Get-VMSwitch -Id $fn_g -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { Stop-With 'switch_missing' 'The virtual switch is not there any more. Read the list again.' }
    return $fn_found[0]
}

# Which VMs have an adapter on which switch. The key is the switch's ID in lower case; an adapter that reports no switch ID is counted
# under "name:<lower-case switch name>". The host's own adapters (management OS) are not VMs.
function Get-SwitchUse {
    $fn_use = @{}
    foreach ($fn_a in @(Hyper-V\Get-VMNetworkAdapter -All)) {
        if ((Get-Prop $fn_a 'IsManagementOs') -eq $true) { continue }
        $fn_vmId = ConvertTo-GuidText (Get-Prop $fn_a 'VMId')
        $fn_sid = ConvertTo-GuidText (Get-Prop $fn_a 'SwitchId')
        $fn_key = ''
        if ($fn_sid -ne '' -and $fn_sid -ne '00000000-0000-0000-0000-000000000000') { $fn_key = $fn_sid }
        elseif (([string](Get-Prop $fn_a 'SwitchName')) -ne '') { $fn_key = 'name:' + ([string](Get-Prop $fn_a 'SwitchName')).ToLowerInvariant() }
        if ($fn_key -eq '') { continue }
        if (-not $fn_use.ContainsKey($fn_key)) { $fn_use[$fn_key] = @{} }
        $fn_use[$fn_key][$fn_vmId] = $true
    }
    return $fn_use
}
function Get-SwitchVmCount($fn_Use, $fn_Sw) {
    $fn_ids = @{}
    foreach ($fn_k in @((ConvertTo-GuidText $fn_Sw.Id), ('name:' + ([string]$fn_Sw.Name).ToLowerInvariant()))) {
        if ($fn_Use.ContainsKey($fn_k)) { foreach ($fn_v in @($fn_Use[$fn_k].Keys)) { $fn_ids[$fn_v] = $true } }
    }
    return [int]$fn_ids.Count
}

function ConvertTo-SwitchRow($fn_Sw, $fn_Use) {
    $fn_notes = [string](Get-Prop $fn_Sw 'Notes')
    if ($fn_notes.Length -gt 256) { $fn_notes = $fn_notes.Substring(0, 256) }
    return [ordered]@{
        id = ConvertTo-GuidText $fn_Sw.Id
        name = [string]$fn_Sw.Name
        type = ConvertTo-EnumText $fn_Sw.SwitchType
        boundAdapter = [string](Get-Prop $fn_Sw 'NetAdapterInterfaceDescription')
        allowManagementOS = ((Get-Prop $fn_Sw 'AllowManagementOS') -eq $true)
        vmCount = Get-SwitchVmCount $fn_Use $fn_Sw
        notes = $fn_notes
        embeddedTeaming = ((Get-Prop $fn_Sw 'EmbeddedTeamingEnabled') -eq $true)
    }
}
# What the audit keeps of a switch: its name, kind and notes.
function ConvertTo-SwitchAudit($fn_Sw) {
    return (ConvertTo-AuditText ([ordered]@{ name = [string]$fn_Sw.Name; type = (ConvertTo-EnumText $fn_Sw.SwitchType); notes = [string](Get-Prop $fn_Sw 'Notes') }))
}

# A VM's adapter as the console reads it. The VLAN comes from its own cmdlet; the guards are OnOffState enums read by name.
function ConvertTo-NicRow($fn_Adapter) {
    $fn_vlan = $null
    try { $fn_vlan = Hyper-V\Get-VMNetworkAdapterVlan -VMNetworkAdapter $fn_Adapter -ErrorAction Stop } catch { $fn_vlan = $null }
    $fn_sid = ConvertTo-GuidText (Get-Prop $fn_Adapter 'SwitchId')
    if ($fn_sid -eq '00000000-0000-0000-0000-000000000000') { $fn_sid = '' }
    $fn_switchName = [string](Get-Prop $fn_Adapter 'SwitchName')
    $fn_mode = ''
    $fn_vlanId = 0
    if ($null -ne $fn_vlan) { $fn_mode = ConvertTo-EnumText $fn_vlan.OperationMode; $fn_vlanId = [int](Get-Prop $fn_vlan 'AccessVlanId') }
    return [ordered]@{
        id = ConvertTo-GuidText (([string]$fn_Adapter.Id).Split('\')[-1])
        name = [string]$fn_Adapter.Name
        switchId = $fn_sid
        switchName = $fn_switchName
        connected = ($fn_switchName -ne '')
        mac = ConvertTo-MacText $fn_Adapter.MacAddress
        dynamicMac = ((Get-Prop $fn_Adapter 'DynamicMacAddressEnabled') -eq $true)
        vlanMode = $fn_mode
        vlanId = $fn_vlanId
        macSpoofing = ((ConvertTo-EnumText (Get-Prop $fn_Adapter 'MacAddressSpoofing')) -eq 'on')
        dhcpGuard = ((ConvertTo-EnumText (Get-Prop $fn_Adapter 'DhcpGuard')) -eq 'on')
        routerGuard = ((ConvertTo-EnumText (Get-Prop $fn_Adapter 'RouterGuard')) -eq 'on')
    }
}
function ConvertTo-NicAudit($fn_Row) {
    return (ConvertTo-AuditText $fn_Row)
}

# A static address in the form the cmdlet takes: twelve hex digits. The multicast bit and all zeros are refused here as the server does.
function ConvertTo-StaticMac([string]$fn_Text) {
    $fn_d = $fn_Text.Replace('-', '').Replace(':', '').ToUpperInvariant()
    if ($fn_d -notmatch '^[0-9A-F]{12}$' -or $fn_d -eq '000000000000' -or (([Convert]::ToInt32($fn_d.Substring(0, 2), 16) -band 1) -eq 1)) {
        Stop-With 'invalid_params' 'The address is not one a virtual machine can have.'
    }
    return $fn_d
}

# Gen 1 VMs take an adapter only while off; a Gen 2 VM takes one while off or running (not saved or paused, which Hyper-V refuses).
function Assert-NicAddRemove($fn_Vm) {
    if ([int]$fn_Vm.Generation -eq 2) { Assert-VmState $fn_Vm @('off', 'running') } else { Assert-VmOff $fn_Vm }
}

# External virtual switches (WP-X). An external switch binds a physical adapter and shares it with the host, so a change of one can cut the
# host off its own network. Every script that touches one is a hostrun change client (hostrun/src/change.txt): the way back is armed
# first, on the computer, and a SYSTEM task puts the switch back unless somebody keeps the change. This file is carried only by the scripts
# whose body starts with "# @fn_change", and by the runner file that task runs. It defines Restore-ChangeState and Test-ChangeProbe, which
# the runner calls, and the refusals that are made before anything is armed or changed.
#
# Variables here get an fn_ prefix from gen.sh; call these with positional arguments.

# ---- the request ----
# The window the host waits for the keep: 180 to 300 seconds, held on the host. The server's own bounds are the same; this is the second check.
function Get-ExternalWindow($fn_Value) {
    $fn_n = 0
    if (-not [int]::TryParse([string]$fn_Value, [ref]$fn_n) -or $fn_n -lt 180 -or $fn_n -gt 300) { Stop-With 'invalid_params' 'The window is 180 to 300 seconds.' }
    return $fn_n
}

# ---- what is on the computer ----
# A physical adapter by its interface GUID, never by its name or a pattern. The braces of the GUID are not part of it.
function Get-ExternalNic([string]$fn_Id) {
    $fn_g = [guid]::Empty
    if (-not [guid]::TryParse($fn_Id.Trim('{', '}'), [ref]$fn_g)) { Stop-With 'adapter_missing' 'The network adapter is not there any more. Read the list again.' }
    $fn_found = @()
    try {
        $fn_found = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { ([string](Get-Prop $_ 'InterfaceGuid')).Trim('{', '}').ToLowerInvariant() -eq $fn_g.ToString() })
    } catch { $fn_found = @() }
    if ($fn_found.Count -ne 1) { Stop-With 'adapter_missing' 'The network adapter is not there any more. Read the list again.' }
    return $fn_found[0]
}
function Find-NicByGuid([string]$fn_Id) {
    $fn_g = [guid]::Empty
    if (-not [guid]::TryParse($fn_Id.Trim('{', '}'), [ref]$fn_g)) { return $null }
    foreach ($fn_n in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
        if (([string](Get-Prop $fn_n 'InterfaceGuid')).Trim('{', '}').ToLowerInvariant() -eq $fn_g.ToString()) { return $fn_n }
    }
    return $null
}
function Find-NicByDescription([string]$fn_Desc) {
    if ($fn_Desc -eq '') { return $null }
    foreach ($fn_n in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
        if (([string](Get-Prop $fn_n 'InterfaceDescription')).Equals($fn_Desc, [StringComparison]::Ordinal)) { return $fn_n }
    }
    return $null
}

# Whether a switch holds the adapter (by what Hyper-V calls it), alone or as one of several.
function Test-SwitchOnNic($fn_Sw, [string]$fn_Desc) {
    if ($fn_Desc -eq '') { return $false }
    if (([string](Get-Prop $fn_Sw 'NetAdapterInterfaceDescription')).Equals($fn_Desc, [StringComparison]::Ordinal)) { return $true }
    foreach ($fn_d in @(Get-Prop $fn_Sw 'NetAdapterInterfaceDescriptions')) {
        if (([string]$fn_d).Equals($fn_Desc, [StringComparison]::Ordinal)) { return $true }
    }
    return $false
}
function Get-SwitchesOnNic([string]$fn_Desc) {
    $fn_out = @()
    foreach ($fn_s in @(Hyper-V\Get-VMSwitch)) {
        if (Test-SwitchOnNic $fn_s $fn_Desc) { $fn_out += $fn_s }
    }
    return $fn_out
}

# A switch the way the revert needs to read it back: by what it is, not by what it was called.
function Get-ExternalSwitchState($fn_Sw) {
    if ($null -eq $fn_Sw) { return $null }
    return [ordered]@{
        id = ConvertTo-GuidText $fn_Sw.Id
        name = [string]$fn_Sw.Name
        type = ConvertTo-EnumText $fn_Sw.SwitchType
        nicDesc = [string](Get-Prop $fn_Sw 'NetAdapterInterfaceDescription')
        allowManagementOS = ((Get-Prop $fn_Sw 'AllowManagementOS') -eq $true)
        notes = [string](Get-Prop $fn_Sw 'Notes')
    }
}

# The server the agents are connected to now: address and port of each established connection of their processes.
function Get-HostPeers {
    $fn_peers = @()
    $fn_ids = @(Get-Process -Name 'easyrmm-agent', 'meshagent', 'EasyPatch.Agent' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    if ($fn_ids.Count -eq 0) { return $fn_peers }
    foreach ($fn_c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
        if ($fn_ids -contains [int]$fn_c.OwningProcess -and $fn_c.RemoteAddress -notin @('127.0.0.1', '::1')) {
            $fn_key = [string]$fn_c.RemoteAddress + ':' + [string]$fn_c.RemotePort
            if ($fn_peers -notcontains $fn_key) { $fn_peers += $fn_key }
        }
    }
    return $fn_peers
}
function Test-PeerReach([string]$fn_Peer) {
    $fn_i = $fn_Peer.LastIndexOf(':')
    $fn_client = New-Object System.Net.Sockets.TcpClient
    try {
        $fn_task = $fn_client.ConnectAsync($fn_Peer.Substring(0, $fn_i), [int]$fn_Peer.Substring($fn_i + 1))
        return ($fn_task.Wait(5000) -and $fn_client.Connected)
    } catch {
        return $false
    } finally {
        $fn_client.Dispose()
    }
}
# True when the computer reaches at least one of its server's addresses now. $fn_Tries is how many times it looks, three seconds apart: right
# after a switch is made or moved the adapter takes a few seconds to come back, and a look that fails at once is not the end of it.
function Test-HostReaches($fn_Peers, [int]$fn_Tries = 1) {
    for ($fn_i = 0; $fn_i -lt $fn_Tries; $fn_i++) {
        foreach ($fn_peer in @($fn_Peers)) {
            if (Test-PeerReach ([string]$fn_peer)) { return $true }
        }
        if ($fn_i -lt $fn_Tries - 1) { Start-Sleep -Seconds 3 }
    }
    return $false
}
# The interfaces the computer's own connections to its server leave by.
function Get-ReachInterfaces($fn_Peers) {
    $fn_out = @()
    foreach ($fn_peer in @($fn_Peers)) {
        $fn_text = [string]$fn_peer
        $fn_address = $fn_text.Substring(0, $fn_text.LastIndexOf(':'))
        foreach ($fn_r in @(Find-NetRoute -RemoteIPAddress $fn_address -ErrorAction SilentlyContinue)) {
            $fn_ix = Get-Prop $fn_r 'InterfaceIndex'
            if ($null -ne $fn_ix -and $fn_out -notcontains [int]$fn_ix) { $fn_out += [int]$fn_ix }
        }
    }
    return $fn_out
}

# An address given by a DHCP server on the interface.
function Test-InterfaceDhcp([int]$fn_IfIndex) {
    foreach ($fn_a in @(Get-NetIPAddress -InterfaceIndex $fn_IfIndex -ErrorAction SilentlyContinue)) {
        if ((ConvertTo-EnumText (Get-Prop $fn_a 'PrefixOrigin')) -eq 'dhcp' -or (ConvertTo-EnumText (Get-Prop $fn_a 'SuffixOrigin')) -eq 'dhcp') { return $true }
    }
    return $false
}
# The addresses, the default gateway and the name servers an interface was set up with by hand (IPv4), so that they can be put back.
function Get-ExternalIpConfig([int]$fn_IfIndex) {
    $fn_addresses = @()
    foreach ($fn_a in @(Get-NetIPAddress -InterfaceIndex $fn_IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        if ((ConvertTo-EnumText (Get-Prop $fn_a 'PrefixOrigin')) -ne 'manual') { continue }
        $fn_addresses += ,([ordered]@{ address = [string]$fn_a.IPAddress; prefix = [int]$fn_a.PrefixLength })
    }
    $fn_gateway = ''
    foreach ($fn_r in @(Get-NetRoute -InterfaceIndex $fn_IfIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)) {
        if ([string]$fn_r.NextHop -ne '0.0.0.0') { $fn_gateway = [string]$fn_r.NextHop }
    }
    $fn_dns = @()
    foreach ($fn_d in @(Get-DnsClientServerAddress -InterfaceIndex $fn_IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        foreach ($fn_s in @(Get-Prop $fn_d 'ServerAddresses')) { $fn_dns += [string]$fn_s }
    }
    return [ordered]@{ addresses = @($fn_addresses); gateway = $fn_gateway; dns = @($fn_dns) }
}

# The Windows adapter of a host adapter of a switch, found by what it IS: the device GUID Hyper-V gives the host adapter is the interface
# GUID of its virtual Ethernet adapter. The name "vEthernet (<name>)" is the second look only, for an adapter that carries no GUID; a
# renamed vEthernet adapter is found by its GUID and never lost. $null when neither finds it.
function Find-HostNic($fn_Adapter) {
    $fn_all = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue)
    $fn_dev = ([string](Get-Prop $fn_Adapter 'DeviceId')).Trim('{', '}').ToLowerInvariant()
    if ($fn_dev -ne '') {
        foreach ($fn_n in $fn_all) {
            if (([string](Get-Prop $fn_n 'InterfaceGuid')).Trim('{', '}').ToLowerInvariant() -eq $fn_dev) { return $fn_n }
        }
    }
    $fn_want = 'vEthernet (' + [string]$fn_Adapter.Name + ')'
    foreach ($fn_n in $fn_all) {
        if (([string]$fn_n.Name).Equals($fn_want, [StringComparison]::Ordinal)) { return $fn_n }
    }
    return $null
}

# The host's own adapters on a switch (the virtual Ethernet adapters the host has on it): the interface each is, its VLAN and its DHCP.
# resolved is false for an adapter whose interface could not be found: it is never left out, the refusals ask for it.
function Get-SwitchHostAdapters($fn_Sw) {
    $fn_rows = @()
    if ($null -eq $fn_Sw) { return $fn_rows }
    $fn_sid = ConvertTo-GuidText $fn_Sw.Id
    foreach ($fn_a in @(Hyper-V\Get-VMNetworkAdapter -ManagementOS)) {
        if ((ConvertTo-GuidText (Get-Prop $fn_a 'SwitchId')) -ne $fn_sid) { continue }
        $fn_mode = ''
        try {
            $fn_vlan = Hyper-V\Get-VMNetworkAdapterVlan -VMNetworkAdapter $fn_a -ErrorAction Stop
            if ($null -ne $fn_vlan) { $fn_mode = ConvertTo-EnumText $fn_vlan.OperationMode }
        } catch { $fn_mode = 'unknown' }
        $fn_idx = 0
        $fn_hn = Find-HostNic $fn_a
        if ($null -ne $fn_hn) { $fn_idx = [int]$fn_hn.ifIndex }
        $fn_rows += ,([ordered]@{ name = [string]$fn_a.Name; deviceId = ([string](Get-Prop $fn_a 'DeviceId')).Trim('{', '}').ToLowerInvariant(); ifIndex = $fn_idx; resolved = ($fn_idx -gt 0); vlan = ($fn_mode -ne '' -and $fn_mode -ne 'untagged'); dhcp = ($fn_idx -gt 0 -and (Test-InterfaceDhcp $fn_idx)) })
    }
    return $fn_rows
}

# Whether the adapter is part of a team, or the switch is teamed (a switch-embedded team, or more than one adapter).
function Test-NicTeamed($fn_Nic, $fn_Sw) {
    if ($null -ne $fn_Nic) {
        $fn_desc = [string](Get-Prop $fn_Nic 'InterfaceDescription')
        $fn_members = @()
        try { $fn_members = @(Get-NetLbfoTeamMember -ErrorAction Stop) } catch { $fn_members = @() }
        foreach ($fn_m in $fn_members) {
            if (([string](Get-Prop $fn_m 'InterfaceDescription')).Equals($fn_desc, [StringComparison]::Ordinal)) { return $true }
        }
    }
    if ($null -ne $fn_Sw) {
        if ((Get-Prop $fn_Sw 'EmbeddedTeamingEnabled') -eq $true) { return $true }
        if (@(Get-Prop $fn_Sw 'NetAdapterInterfaceDescriptions').Count -gt 1) { return $true }
    }
    return $false
}

# What decides whether the change may be made. $fn_Nic is the adapter that will be bound (or $null), $fn_Sw the switch that is changed (or
# $null on a creation). The interfaces a change "affects" are the adapter's and the host's own adapters on the switch.
function Get-ExternalFacts($fn_Nic, $fn_Sw) {
    $fn_affected = @()
    $fn_unresolved = 0
    $fn_dhcp = $false
    $fn_vlan = $false
    if ($null -ne $fn_Nic) {
        $fn_affected += [int]$fn_Nic.ifIndex
        if ([int](Get-Prop $fn_Nic 'VlanID') -gt 0) { $fn_vlan = $true }
        if (Test-InterfaceDhcp ([int]$fn_Nic.ifIndex)) { $fn_dhcp = $true }
    }
    foreach ($fn_h in @(Get-SwitchHostAdapters $fn_Sw)) {
        if ([int]$fn_h.ifIndex -gt 0) { $fn_affected += [int]$fn_h.ifIndex } else { $fn_unresolved++ }
        if ($fn_h.vlan) { $fn_vlan = $true }
        if ($fn_h.dhcp) { $fn_dhcp = $true }
    }
    $fn_peers = @(Get-HostPeers)
    return [ordered]@{
        cluster = (Test-ClusterNode)
        teamed = (Test-NicTeamed $fn_Nic $fn_Sw)
        vlan = $fn_vlan
        dhcp = $fn_dhcp
        managementOs = ($null -eq $fn_Sw -or (Get-Prop $fn_Sw 'AllowManagementOS') -eq $true)
        peers = @($fn_peers)
        reach = @(Get-ReachInterfaces $fn_peers)
        affected = @($fn_affected)
        unresolved = $fn_unresolved
    }
}

# The refusals, in this order, each made before anything is armed or changed. A change of a name or notes only ($fn_Network false) cannot
# move the host's address or its route, so it is refused only on a cluster node or a teamed switch.
function Assert-ExternalSafe($fn_Facts, [bool]$fn_Network) {
    if ($fn_Facts.cluster) { Stop-With 'clustered_host' 'This computer is a cluster node, where a switch must be the same on every node. Change it in Failover Cluster Manager. Nothing was changed.' }
    if ($fn_Facts.teamed) { Stop-With 'nic_teamed' 'The network adapter is part of a team, or the switch is teamed. A team is not changed here. Nothing was changed.' }
    if (-not $fn_Network) { return }
    if ($fn_Facts.vlan) { Stop-With 'management_vlan' 'The host''s own address is on a VLAN. A switch that takes that adapter can cut the host off its network, so it is not changed here. Nothing was changed.' }
    if ($fn_Facts.dhcp) { Stop-With 'management_dhcp' 'The host''s own address comes from a DHCP server. A switch that takes that adapter can change the address, so it is not changed here. Give the adapter a fixed address, or use another adapter. Nothing was changed.' }
    if (-not $fn_Facts.managementOs) { Stop-With 'management_os_off' 'The switch is not shared with the host. A switch of that kind is not changed here. Nothing was changed.' }
    if (@($fn_Facts.peers).Count -eq 0) { Stop-With 'reach_unknown' 'The computer cannot say which network adapter reaches the EasyRMM server, so it cannot tell whether the change would cut it off. Nothing was changed.' }
    # a route that cannot be read, or a host adapter whose interface cannot be found, is not "safe": the change is not made on a guess
    if (@($fn_Facts.reach).Count -eq 0) { Stop-With 'reach_unknown' 'The computer knows its connections to the EasyRMM server but cannot read which network adapter they leave by, so it cannot tell whether the change would cut it off. Nothing was changed.' }
    if ([int]$fn_Facts.unresolved -gt 0) { Stop-With 'reach_unknown' 'The computer cannot tell which network interface one of the switch''s own adapters is, so it cannot tell whether the change would cut it off. Nothing was changed.' }
    foreach ($fn_i in @($fn_Facts.reach)) {
        if (@($fn_Facts.affected) -contains [int]$fn_i) { Stop-With 'reached_over_nic' 'This computer reaches EasyRMM over the network adapter that the change moves. Use another adapter, or change it from the computer itself. Nothing was changed.' }
    }
}

# ---- what is saved before the change, and what the change needs to be put back ----
# One adapter's record: the adapter by its GUID and its name to Hyper-V, whether a switch holds it now, and the addresses it was set up with.
function New-ExternalNicRecord($fn_Nic) {
    $fn_desc = [string](Get-Prop $fn_Nic 'InterfaceDescription')
    return [ordered]@{
        guid = ([string](Get-Prop $fn_Nic 'InterfaceGuid')).Trim('{', '}').ToLowerInvariant()
        desc = $fn_desc
        free = (@(Get-SwitchesOnNic $fn_desc).Count -eq 0)
        ip = (Get-ExternalIpConfig ([int]$fn_Nic.ifIndex))
    }
}
# $fn_Sw is the switch as it is before (or $null), $fn_Nic the adapter that will be bound (or $null). Small and plain: it is kept in the record.
function New-ExternalSaved([string]$fn_Action, $fn_Sw, $fn_Nic, $fn_Facts, [string]$fn_NewName) {
    $fn_ids = @()
    foreach ($fn_s in @(Hyper-V\Get-VMSwitch)) { $fn_ids += (ConvertTo-GuidText $fn_s.Id) }
    $fn_nics = @()
    if ($null -ne $fn_Nic) { $fn_nics += ,(New-ExternalNicRecord $fn_Nic) }
    $fn_hostIps = @()
    if ($null -ne $fn_Sw) {
        $fn_old = Find-NicByDescription ([string](Get-Prop $fn_Sw 'NetAdapterInterfaceDescription'))
        if ($null -ne $fn_old -and ($null -eq $fn_Nic -or ([string]$fn_old.InterfaceDescription) -ne ([string]$fn_Nic.InterfaceDescription))) { $fn_nics += ,(New-ExternalNicRecord $fn_old) }
        foreach ($fn_h in @(Get-SwitchHostAdapters $fn_Sw)) {
            if ([int]$fn_h.ifIndex -le 0) { continue }
            $fn_hostIps += ,([ordered]@{ name = [string]$fn_h.name; deviceId = [string]$fn_h.deviceId; ip = (Get-ExternalIpConfig ([int]$fn_h.ifIndex)) })
        }
    }
    return [ordered]@{
        kind = 'external_switch'
        action = $fn_Action
        existingIds = @($fn_ids)
        switch = (Get-ExternalSwitchState $fn_Sw)
        newName = $fn_NewName
        createdId = ''
        nics = @($fn_nics)
        hostIps = @($fn_hostIps)
        peers = @($fn_Facts.peers)
    }
}

# Writes one more value into the saved state of the open change, under the change lock, while the change is armed.
function Set-ChangeSavedValue([string]$fn_OpId, [string]$fn_Name, $fn_Value) {
    $fn_mx = Lock-Change
    try {
        $fn_e = Read-Change $fn_OpId
        if ($null -eq $fn_e -or [string](Get-Prop $fn_e 'state') -ne 'armed') { return $false }
        Set-Prop $fn_e.revert.saved $fn_Name $fn_Value
        Write-Change $fn_e
        return $true
    } finally { Unlock-Change $fn_mx }
}

# Arms the way back before anything is altered (hostrun Install-ChangeRevert): the saved state is written, a SYSTEM task is set to put
# it back at the deadline, and the dry run proves the task can. Any refusal leaves the computer as it was. The runner's text and
# SHA-256 come from the script that calls (they are its constants).
function Open-ExternalChange([string]$fn_OpId, [string]$fn_Action, [int]$fn_Window, $fn_Saved, [string[]]$fn_Settled, [string]$fn_RunText, [string]$fn_RunSha) {
    $fn_r = Install-ChangeRevert $fn_OpId 'hyperv' $fn_Action $fn_Window $fn_Saved @('vmms') $fn_RunText $fn_RunSha $fn_Settled
    if (-not $fn_r.ok) {
        if ($fn_r.code -eq 'revert_pending') { Stop-With 'revert_pending' 'This computer has a change that is not yet kept. Keep it or put it back first. Nothing was changed.' }
        if ($fn_r.code -eq 'already_started') { Stop-With 'already_started' 'This change was started already. Nothing was changed.' }
        $fn_why = [string]$fn_r.reason
        if ([string]$fn_r.detail -ne '') { $fn_why = $fn_why + ': ' + [string]$fn_r.detail }
        Stop-With 'revert_unavailable' ('The change cannot be made safe on this computer (' + $fn_why + '), so it was not made. Nothing was changed.')
    }
    return [ordered]@{ opId = $fn_OpId; state = 'armed'; deadlineUtc = [string]$fn_r.deadlineUtc; windowSeconds = $fn_Window }
}
# A change that failed after it was armed is put back at once, without waiting for the deadline.
function Stop-ExternalFailed([string]$fn_OpId, [string]$fn_Message) {
    try { $null = Invoke-ChangeRevertNow $fn_OpId } catch { $null = $_ }
    Stop-With 'change_failed' ('The change failed and is being put back: ' + $fn_Message)
}
# A switch as the change left it, read by its ID: its type, its adapter and its sharing with the host.
function Assert-ExternalApplied($fn_Sw, [string]$fn_Type, [string]$fn_Desc) {
    if ((ConvertTo-EnumText $fn_Sw.SwitchType) -ne $fn_Type) { throw 'Hyper-V did not change the type of the switch.' }
    if ($fn_Type -eq 'external') {
        if (-not ([string](Get-Prop $fn_Sw 'NetAdapterInterfaceDescription')).Equals($fn_Desc, [StringComparison]::Ordinal)) { throw 'Hyper-V did not bind the switch to the adapter.' }
        if ((Get-Prop $fn_Sw 'AllowManagementOS') -ne $true) { throw 'The switch is not shared with the host.' }
    }
}
# A switch by its ID for the code that runs after the change is armed (and for the way back): a switch that is not there THROWS, so that the
# caller's catch puts the change back at once. Get-TargetSwitch ends the script with a refusal and exit code 0, which would skip that.
function Get-ArmedSwitch([string]$fn_Id) {
    $fn_g = [guid]::Empty
    if (-not [guid]::TryParse($fn_Id, [ref]$fn_g)) { throw 'The virtual switch is not there.' }
    $fn_found = @(Hyper-V\Get-VMSwitch -Id $fn_g -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { throw 'The virtual switch is not there.' }
    return $fn_found[0]
}
# Waits for the switch to show a type (Hyper-V answers before it has finished), then returns it. A switch that never shows up throws.
function Get-SettledSwitch([string]$fn_Id, [string]$fn_Type, [string]$fn_Desc) {
    $fn_sw = $null
    for ($fn_i = 0; $fn_i -lt 20; $fn_i++) {
        $fn_sw = $null
        try { $fn_sw = Get-ArmedSwitch $fn_Id } catch { $fn_sw = $null }
        if ($null -eq $fn_sw) { Start-Sleep -Milliseconds 500; continue }
        $fn_good = ((ConvertTo-EnumText $fn_sw.SwitchType) -eq $fn_Type)
        if ($fn_good -and $fn_Type -eq 'external') { $fn_good = ([string](Get-Prop $fn_sw 'NetAdapterInterfaceDescription')).Equals($fn_Desc, [StringComparison]::Ordinal) }
        if ($fn_good) { break }
        Start-Sleep -Milliseconds 500
    }
    if ($null -eq $fn_sw) { throw 'The virtual switch is not there.' }
    return $fn_sw
}

# ---- the way back (what the SYSTEM task runs) ----
# Puts an adapter's or a host adapter's hand-made addresses back where they are missing. Returns the errors.
function Restore-IpConfig([int]$fn_IfIndex, $fn_Ip) {
    $fn_errors = @()
    if ($fn_IfIndex -le 0 -or $null -eq $fn_Ip) { return $fn_errors }
    $fn_have = @{}
    foreach ($fn_a in @(Get-NetIPAddress -InterfaceIndex $fn_IfIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)) { $fn_have[[string]$fn_a.IPAddress] = $true }
    foreach ($fn_a in @($fn_Ip.addresses)) {
        if ($fn_have.ContainsKey([string]$fn_a.address)) { continue }
        try { $null = New-NetIPAddress -InterfaceIndex $fn_IfIndex -IPAddress ([string]$fn_a.address) -PrefixLength ([int]$fn_a.prefix) -ErrorAction Stop } catch { $fn_errors += ('address ' + [string]$fn_a.address + ' not put back: ' + $_.Exception.Message) }
    }
    if ([string]$fn_Ip.gateway -ne '') {
        $fn_haveGateway = @(Get-NetRoute -InterfaceIndex $fn_IfIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Where-Object { [string]$_.NextHop -eq [string]$fn_Ip.gateway }).Count -gt 0
        if (-not $fn_haveGateway) {
            try { $null = New-NetRoute -InterfaceIndex $fn_IfIndex -DestinationPrefix '0.0.0.0/0' -NextHop ([string]$fn_Ip.gateway) -ErrorAction Stop } catch { $fn_errors += ('gateway ' + [string]$fn_Ip.gateway + ' not put back: ' + $_.Exception.Message) }
        }
    }
    if (@($fn_Ip.dns).Count -gt 0) {
        try { Set-DnsClientServerAddress -InterfaceIndex $fn_IfIndex -ServerAddresses @($fn_Ip.dns | ForEach-Object { [string]$_ }) -ErrorAction Stop } catch { $fn_errors += ('name servers not put back: ' + $_.Exception.Message) }
    }
    foreach ($fn_a in @($fn_Ip.addresses)) {
        if (@(Get-NetIPAddress -InterfaceIndex $fn_IfIndex -IPAddress ([string]$fn_a.address) -ErrorAction SilentlyContinue).Count -eq 0) { $fn_errors += ('address ' + [string]$fn_a.address + ' is not there after the restore') }
    }
    return $fn_errors
}

# A creation is undone by removing what it made: the switch found by the ID the script recorded, and also any switch that did not exist
# at arming and holds the adapter or has the new name (the script may have been cut before it recorded the ID).
function Restore-ExternalCreate($fn_Saved) {
    $fn_errors = @()
    $fn_existing = @(Get-Prop $fn_Saved 'existingIds' | ForEach-Object { [string]$_ })
    $fn_createdId = [string](Get-Prop $fn_Saved 'createdId')
    $fn_newName = [string](Get-Prop $fn_Saved 'newName')
    $fn_descs = @()
    foreach ($fn_n in @(Get-Prop $fn_Saved 'nics')) { $fn_descs += [string]$fn_n.desc }
    $fn_made = @{}
    foreach ($fn_sw in @(Hyper-V\Get-VMSwitch)) {
        $fn_id = ConvertTo-GuidText $fn_sw.Id
        if ($fn_existing -contains $fn_id) { continue }
        # the ID the script recorded is the one switch this undoes; only when the script was cut before it recorded the ID is a switch that
        # is new since arming and has the new name, or holds the adapter, taken for it
        $fn_hit = ($fn_createdId -ne '' -and $fn_id -eq $fn_createdId)
        if ($fn_createdId -eq '') {
            if ($fn_newName -ne '' -and ([string]$fn_sw.Name).Equals($fn_newName, [StringComparison]::Ordinal)) { $fn_hit = $true }
            foreach ($fn_d in $fn_descs) { if (Test-SwitchOnNic $fn_sw $fn_d) { $fn_hit = $true } }
        }
        if ($fn_hit) { $fn_made[$fn_id] = $fn_sw }
    }
    foreach ($fn_id in @($fn_made.Keys)) {
        try { Hyper-V\Remove-VMSwitch -VMSwitch $fn_made[$fn_id] -Force -ErrorAction Stop } catch { $fn_errors += ('switch ' + $fn_id + ' was not removed: ' + $_.Exception.Message) }
    }
    foreach ($fn_id in @($fn_made.Keys)) {
        if (@(Hyper-V\Get-VMSwitch -Id ([guid]$fn_id) -ErrorAction SilentlyContinue).Count -gt 0) { $fn_errors += ('switch ' + $fn_id + ' is still there after the restore') }
    }
    foreach ($fn_d in $fn_descs) {
        if (@(Get-SwitchesOnNic $fn_d).Count -gt 0) { $fn_errors += ('adapter ' + $fn_d + ' is still held by a switch after the restore') }
    }
    return $fn_errors
}

# A change or a removal of a switch that existed is undone by making that switch as it was: read back by its ID, and by the adapter it held
# (a switch that was removed has a new ID when it is made again, and a switch changed half way may hold the adapter without being external).
function Restore-ExternalExisting($fn_Saved) {
    $fn_errors = @()
    $fn_before = Get-Prop $fn_Saved 'switch'
    if ($null -eq $fn_before) { return @('the saved state has no switch') }
    $fn_id = [string]$fn_before.id
    $fn_type = [string]$fn_before.type
    $fn_desc = [string]$fn_before.nicDesc
    $fn_sw = $null
    $fn_byId = @(Hyper-V\Get-VMSwitch -Id ([guid]$fn_id) -ErrorAction SilentlyContinue)
    if ($fn_byId.Count -eq 1) { $fn_sw = $fn_byId[0] }
    if ($null -eq $fn_sw) {
        if ($fn_type -ne 'external' -or $fn_desc -eq '') { return @('switch ' + $fn_id + ' is gone and was not an external switch, so it is not made again') }
        # A switch already on the adapter is this restore's own work from an earlier pass or run when it is external and carries the recorded
        # name: the switch that was made again has a fresh ID, so it is not found by the recorded one, and the way back must be idempotent (its
        # own retry, and the task running once more, both run it twice). Such a switch is adopted and read back below. A switch with any other
        # name is somebody else's and is never taken over (it is not renamed or removed).
        foreach ($fn_other in @(Get-SwitchesOnNic $fn_desc)) {
            if ((ConvertTo-EnumText $fn_other.SwitchType) -eq 'external' -and ([string]$fn_other.Name).Equals([string]$fn_before.name, [StringComparison]::Ordinal)) { $fn_sw = $fn_other; break }
            return @('adapter ' + $fn_desc + ' is held by switch ' + [string]$fn_other.Name + ', which is not the switch that was changed, so switch ' + [string]$fn_before.name + ' was not made again')
        }
        if ($null -eq $fn_sw) {
            try {
                $fn_sw = Hyper-V\New-VMSwitch -Name ([string]$fn_before.name) -NetAdapterInterfaceDescription $fn_desc -AllowManagementOS $true -ErrorAction Stop
            } catch { return @('switch ' + [string]$fn_before.name + ' was not made again: ' + $_.Exception.Message) }
        }
    }
    $fn_nowId = ConvertTo-GuidText $fn_sw.Id
    try {
        if ($fn_type -eq 'external') {
            if ((ConvertTo-EnumText $fn_sw.SwitchType) -ne 'external' -or -not ([string](Get-Prop $fn_sw 'NetAdapterInterfaceDescription')).Equals($fn_desc, [StringComparison]::Ordinal) -or (Get-Prop $fn_sw 'AllowManagementOS') -ne ([bool]$fn_before.allowManagementOS)) {
                Hyper-V\Set-VMSwitch -VMSwitch $fn_sw -NetAdapterInterfaceDescription $fn_desc -AllowManagementOS ([bool]$fn_before.allowManagementOS) -ErrorAction Stop
            }
        } elseif ((ConvertTo-EnumText $fn_sw.SwitchType) -ne $fn_type) {
            $fn_want = 'Private'
            if ($fn_type -eq 'internal') { $fn_want = 'Internal' }
            Hyper-V\Set-VMSwitch -VMSwitch $fn_sw -SwitchType $fn_want -ErrorAction Stop
        }
    } catch { $fn_errors += ('the switch type was not put back: ' + $_.Exception.Message) }
    $fn_sw = Get-SettledSwitch $fn_nowId $fn_type $fn_desc
    try {
        if (-not ([string]$fn_sw.Name).Equals([string]$fn_before.name, [StringComparison]::Ordinal)) { Hyper-V\Rename-VMSwitch -VMSwitch $fn_sw -NewName ([string]$fn_before.name) -ErrorAction Stop }
        if (([string](Get-Prop $fn_sw 'Notes')) -ne [string]$fn_before.notes) { Hyper-V\Set-VMSwitch -VMSwitch $fn_sw -Notes ([string]$fn_before.notes) -ErrorAction Stop }
    } catch { $fn_errors += ('the name or the notes were not put back: ' + $_.Exception.Message) }
    # read it back: by ID, and by the adapter
    $fn_sw = Get-SettledSwitch $fn_nowId $fn_type $fn_desc
    $fn_r = Get-ExternalSwitchState $fn_sw
    if ($fn_r.type -ne $fn_type) { $fn_errors += ('the switch is ' + [string]$fn_r.type + ', it was ' + $fn_type) }
    if ($fn_r.name -cne [string]$fn_before.name) { $fn_errors += ('the switch is called ' + [string]$fn_r.name + ', it was called ' + [string]$fn_before.name) }
    if ($fn_r.notes -cne [string]$fn_before.notes) { $fn_errors += 'the notes are not as they were' }
    if ($fn_type -eq 'external') {
        if ($fn_r.nicDesc -cne $fn_desc) { $fn_errors += ('the switch holds adapter ' + [string]$fn_r.nicDesc + ', it held ' + $fn_desc) }
        if ($fn_r.allowManagementOS -ne [bool]$fn_before.allowManagementOS) { $fn_errors += 'the sharing with the host is not as it was' }
        foreach ($fn_other in @(Get-SwitchesOnNic $fn_desc)) {
            if ((ConvertTo-GuidText $fn_other.Id) -ne $fn_nowId) { $fn_errors += ('adapter ' + $fn_desc + ' is also held by switch ' + [string]$fn_other.Name) }
        }
    }
    foreach ($fn_n in @(Get-Prop $fn_Saved 'nics')) {
        # an adapter that was free before and is bound to this switch after a conversion must be free again
        if ($fn_type -ne 'external' -and [bool]$fn_n.free) {
            foreach ($fn_other in @(Get-SwitchesOnNic ([string]$fn_n.desc))) { $fn_errors += ('adapter ' + [string]$fn_n.desc + ' is still held by switch ' + [string]$fn_other.Name) }
        }
    }
    return $fn_errors
}

# The adapters' addresses: an adapter that was free is set up as it was; the host's adapter on a restored external switch too.
function Restore-ExternalAddresses($fn_Saved) {
    $fn_errors = @()
    foreach ($fn_n in @(Get-Prop $fn_Saved 'nics')) {
        if (-not [bool]$fn_n.free) { continue }
        if (@(Get-SwitchesOnNic ([string]$fn_n.desc)).Count -gt 0) { continue }
        $fn_nic = Find-NicByGuid ([string]$fn_n.guid)
        if ($null -eq $fn_nic) { $fn_errors += ('adapter ' + [string]$fn_n.desc + ' is not there'); continue }
        $fn_errors += @(Restore-IpConfig ([int]$fn_nic.ifIndex) $fn_n.ip)
    }
    $fn_before = Get-Prop $fn_Saved 'switch'
    if ($null -ne $fn_before -and [string]$fn_before.type -eq 'external') {
        foreach ($fn_h in @(Get-Prop $fn_Saved 'hostIps')) {
            if ($null -eq $fn_h) { continue }
            $fn_nic = Find-HostNic ([pscustomobject]@{ Name = [string]$fn_h.name; DeviceId = [string]$fn_h.deviceId })
            if ($null -ne $fn_nic) { $fn_errors += @(Restore-IpConfig ([int]$fn_nic.ifIndex) $fn_h.ip) } else { $fn_errors += ('the host adapter ' + [string]$fn_h.name + ' is not there') }
        }
    }
    return $fn_errors
}

# The runner's two functions (hostrun change.txt). The restore reads everything back and says what differs. The runner makes it ONCE and
# then gives up (a result of "revert_failed" is final: the task does not come back for it), so this one does not give up on the first miss:
# it looks again every few seconds, for about a minute and a half, until its own read-back is clean. An adapter still binding, an address
# that cannot be set yet on an interface that was just let go, or a Hyper-V service that is starting again are all gone within that time.
# Every pass looks at what is there first, so a pass that finds all right changes nothing.
function Restore-ChangeState($fn_E) {
    return (Invoke-ExternalRestore $fn_E 90 5)
}
function Invoke-ExternalRestore($fn_E, [int]$fn_Seconds, [int]$fn_Pause) {
    $fn_until = [datetime]::UtcNow.AddSeconds($fn_Seconds)
    $fn_res = $null
    while ($true) {
        $fn_res = Restore-ExternalOnce $fn_E
        if ($fn_res.ok -or [datetime]::UtcNow.AddSeconds($fn_Pause) -ge $fn_until) { break }
        Start-Sleep -Seconds $fn_Pause
    }
    return $fn_res
}
function Restore-ExternalOnce($fn_E) {
    $fn_errors = @()
    try {
        Import-HyperV
        $fn_saved = $fn_E.revert.saved
        if ([string](Get-Prop $fn_saved 'action') -eq 'create') { $fn_errors += @(Restore-ExternalCreate $fn_saved) } else { $fn_errors += @(Restore-ExternalExisting $fn_saved) }
        $fn_errors += @(Restore-ExternalAddresses $fn_saved)
    } catch {
        $fn_errors += ('the restore stopped: ' + $_.Exception.Message)
    }
    return [pscustomobject]@{ ok = (@($fn_errors).Count -eq 0); errors = @($fn_errors) }
}
# The dry run, before anything is changed: the task runs as SYSTEM, reads the record, finds the switch and the adapters the restore needs,
# and the computer reaches its server now. A computer that cannot reach it now has no baseline to come back to.
function Test-ChangeProbe($fn_E) {
    try {
        $fn_saved = $fn_E.revert.saved
        if ([string](Get-Prop $fn_saved 'kind') -ne 'external_switch') { return $false }
        Import-HyperV
        $fn_before = Get-Prop $fn_saved 'switch'
        if ($null -ne $fn_before -and @(Hyper-V\Get-VMSwitch -Id ([guid][string]$fn_before.id) -ErrorAction SilentlyContinue).Count -ne 1) { return $false }
        foreach ($fn_n in @(Get-Prop $fn_saved 'nics')) {
            if ($null -eq (Find-NicByGuid ([string]$fn_n.guid))) { return $false }
        }
        return (Test-HostReaches @(Get-Prop $fn_saved 'peers'))
    } catch {
        return $false
    }
}

$ChangeRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojIFByaW9yaXR5IDQ6IFRhc2sgU2NoZWR1bGVyJ3MgZGVmYXVsdCwgNywgZ2l2ZXMgdGhlIHByb2Nlc3MgYmVsb3ctbm9ybWFsIENQVSwgbG93IGRpc2sgYW5kIGxvdyBtZW1vcnkgcHJpb3JpdHksIGFuZCBhIGxhcmdlIGZpbGUgdGhlbgojIHRha2VzIGFib3V0IHRocmVlIHRpbWVzIGFzIGxvbmcgdG8gcmVhZCBhbmQgY2hlY2suCiMgJGZuX1RyaWdnZXJzIGlzIGEgbGlzdCBvZiB0cmlnZ2VycyAobm9uZTogdGhlIHRhc2sgcnVucyBvbmx5IHdoZW4gc3RhcnRlZCk7ICRmbl9XaGVuQXZhaWxhYmxlIHJ1bnMgYSBtaXNzZWQgc3RhcnQgYXMgc29vbiBhcyBpdCBjYW4uCmZ1bmN0aW9uIFJlZ2lzdGVyLUhvc3RSdW5UYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsICRmbl9UcmlnZ2VycywgW2Jvb2xdJGZuX1doZW5BdmFpbGFibGUpIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtUHJpb3JpdHkgNAogICAgaWYgKCRmbl9XaGVuQXZhaWxhYmxlKSB7ICRmbl9zZXR0aW5ncy5TdGFydFdoZW5BdmFpbGFibGUgPSAkdHJ1ZSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9UcmlnZ2VycyAtYW5kIEAoJGZuX1RyaWdnZXJzKS5Db3VudCAtZ3QgMCkgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX1RyaWdnZXJzKSAtRm9yY2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLUZvcmNlCiAgICB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4sIGtlZXAgb3IgcmV2ZXJ0IChPV05FUjEyMDUgcGxhbiBzZWN0aW9uIDIuMSBhbmQgMi4zLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCkuIEEgY2hhbmdlIHRvIGEgY29tcHV0ZXIgaXMgYXJtZWQgb24gdGhlCiMgY29tcHV0ZXIgYmVmb3JlIGFueXRoaW5nIGlzIGFsdGVyZWQ6IHdoYXQgdG8gcHV0IGJhY2sgaXMgc2F2ZWQsIGEgcnVubmVyIGZpbGUgaXMgcGlubmVkIGluICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cQ2hhbmdlLCBhbmQgYQojIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBwdXRzIHRoZSBjaGFuZ2UgYmFjayB1bmxlc3Mgc29tZWJvZHkga2VlcHMgaXQuIFRoZSB0YXNrIGRvZXMgbm90IGRlcGVuZCBvbiB0aGUgYWdlbnQsIHRoZSBzZXJ2ZXIgb3IgdGhlCiMgbmV0d29yazogaXQgc3Vydml2ZXMgdGhlIGFnZW50IGR5aW5nLCBhIHJlc3RhcnQgYW5kIGEgcG93ZXItb2ZmIGFjcm9zcyB0aGUgZGVhZGxpbmUuCiMKIyBPbmUgb3BlbiBjaGFuZ2UgcGVyIGNvbXB1dGVyOiB0aGUgcm9vdCBrZXkgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxDaGFuZ2UgaGFzIGEgdmFsdWUgImN1cnJlbnQiIHRoYXQgbmFtZXMgdGhlIGFybWVkIGNoYW5nZSwgYW5kCiMgZXZlcnkgd3JpdGUgZ29lcyB1bmRlciBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UuIFRoZSByZWNvcmQgaXMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxDaGFuZ2VcT3BzXDxvcElkPiwgdmFsdWUgImVudHJ5Iiwgb25lIEpTT04KIyBkb2N1bWVudCBpbiB0aGUgam91cm5hbCdzIGVudmVsb3BlIChqb3VybmFsVmVyc2lvbiwgb3BJZCwga2luZCwgYWN0aW9uLCBzdGF0ZSwgcmV2aXNpb24sIGJvb3RUaW1lLCBjcmVhdGVkQXQsIHVwZGF0ZWRBdCwgZW5kZWRBdCwKIyBlcnJvcikgYW5kIGEgInJldmVydCIgb2JqZWN0OiBtb2R1bGUsIGRlYWRsaW5lVXRjLCB3aW5kb3dTZWNvbmRzLCB0aWNrQXRBcm0sIHRpY2tGcmVxdWVuY3ksIGJvb3RBdEFybSwgc2F2ZWQsIHdhaXRTZXJ2aWNlcywgcnVubmVyRmlsZSwKIyBydW5uZXJTaGEsIHByb2JlUmVxdWVzdGVkLCBwcm9iZWRBdCwga2VwdEF0LCBmb3JjZUF0LCBkdWVCeSwgcmVzdWx0LiBTdGF0ZXM6IGFybWluZywgYXJtZWQsIGtlcHQsIHJldmVydGluZywgcmV2ZXJ0ZWQsCiMgcmV2ZXJ0X2ZhaWxlZC4KIwojIEEgbW9kdWxlIGluY2x1ZGVzIHRoaXMgZmlsZSBhZnRlciBsaWIudHh0IGFuZCB3cml0ZXMsIGluIGl0cyBydW5uZXIgZmlsZSwgdGhlIGZ1bmN0aW9ucwojICAgUmVzdG9yZS1DaGFuZ2VTdGF0ZSgkZm5fRSkgICBwdXRzIHRoZSBjaGFuZ2UgYmFjaywgcmVhZHMgaXQgYmFjaywgcmV0dXJucyB7IG9rID0gJGZuX2Jvb2w7IGVycm9ycyA9IEAoJ3RleHQnKSB9CiMgICBUZXN0LUNoYW5nZVByb2JlKCRmbl9FKSAgICAgIChvcHRpb25hbCkgdGhlIGRyeSBydW46ICR0cnVlIHdoZW4gdGhlIHJlc3RvcmUgY291bGQgcnVuIG5vdwojIGFuZCBlbmRzIHRoZSBydW5uZXIgd2l0aDogSW52b2tlLUNoYW5nZVJ1bm5lciAkZm5fQ2hhbmdlT3BJZCAgICgkZm5fQ2hhbmdlT3BJZCBpcyBzZXQgYnkgdGhlIHRhc2sncyBjb21tYW5kKS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgojIFRydWUgd2hpbGUgYW55IGNoYW5nZSBpcyBvcGVuIG9uIHRoaXMgY29tcHV0ZXI6IGFybWVkLCByZXZlcnRpbmcsIG9yIGFybWluZyBmb3IgbGVzcyB0aGFuIHR3byBtaW51dGVzIChhIGNyYXNoIHdoaWxlIGFybWluZwojIGNhbm5vdCBibG9jayBhIGNvbXB1dGVyIGZvciBnb29kKS4gSXQgaXMgc2VsZi1jb250YWluZWQsIHRha2VzIG5vIGxvY2ssIGFuZCBhIGNvcHkgb2YgaXQgaXMgaW4gdGhlIGhhcmRlbmluZyBzY3JpcHQgKGEgdGVzdAojIGNvbXBhcmVzIHRoZW0pOiBhIHJlY29yZCB0aGF0IGNhbm5vdCBiZSByZWFkIGNvdW50cyBhcyBvcGVuLCBzbyBub3RoaW5nIGlzIHdyaXR0ZW4gb24gYSBkb3VidC4KZnVuY3Rpb24gVGVzdC1DaGFuZ2VCdXN5IHsKICAgIHRyeSB7CiAgICAgICAgJGZuX2Jhc2UgPSBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fcm9vdCA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJ1NPRlRXQVJFXEVhc3lSTU1cQ2hhbmdlJykKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fcm9vdCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9pZCA9IFtzdHJpbmddJGZuX3Jvb3QuR2V0VmFsdWUoJ2N1cnJlbnQnKQogICAgICAgICAgICAgICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgICAgICAkZm5fb3BzID0gJGZuX3Jvb3QuT3BlblN1YktleSgnT3BzXCcgKyAkZm5faWQpCiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9vcHMpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgICAgICB0cnkgeyAkZm5fdGV4dCA9IFtzdHJpbmddJGZuX29wcy5HZXRWYWx1ZSgnZW50cnknKSB9IGZpbmFsbHkgeyAkZm5fb3BzLkNsb3NlKCkgfQogICAgICAgICAgICB9IGZpbmFsbHkgeyAkZm5fcm9vdC5DbG9zZSgpIH0KICAgICAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KICAgICAgICAkZm5fZSA9IENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0ICRmbl90ZXh0CiAgICAgICAgaWYgKCRmbl9lLnN0YXRlIC1lcSAnYXJtZWQnIC1vciAkZm5fZS5zdGF0ZSAtZXEgJ3JldmVydGluZycpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBpZiAoJGZuX2Uuc3RhdGUgLWVxICdhcm1pbmcnKSB7CiAgICAgICAgICAgICRmbl9hdCA9ICRmbl9lLmNyZWF0ZWRBdAogICAgICAgICAgICBpZiAoJGZuX2F0IC1pc25vdCBbZGF0ZXRpbWVdKSB7ICRmbl9hdCA9IFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX2F0LCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlLCAoW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QWRqdXN0VG9Vbml2ZXJzYWwgLWJvciBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBc3N1bWVVbml2ZXJzYWwpKSB9CiAgICAgICAgICAgIHJldHVybiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9hdC5Ub1VuaXZlcnNhbFRpbWUoKSkuVG90YWxTZWNvbmRzIC1sdCAxMjApCiAgICAgICAgfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CgpmdW5jdGlvbiBHZXQtQ2hhbmdlVGFza05hbWUoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKCdFYXN5Uk1NIGNoYW5nZSByZXZlcnQgJyArICRmbl9PcElkLlN1YnN0cmluZygwLCA4KSkgfQpmdW5jdGlvbiBHZXQtQ2hhbmdlUnVubmVyRmlsZShbc3RyaW5nXSRmbl9Nb2R1bGUsIFtzdHJpbmddJGZuX1NoYSkgeyByZXR1cm4gKCRmbl9Nb2R1bGUgKyAnLXJldmVydC0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpIH0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1DaGFuZ2VSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdDaGFuZ2UnIEAoJ09wcycpIH0KZnVuY3Rpb24gTG9jay1DaGFuZ2UgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnQ2hhbmdlJykgfQpmdW5jdGlvbiBVbmxvY2stQ2hhbmdlKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQpmdW5jdGlvbiBSZWFkLUNoYW5nZShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBXcml0ZXMgYSByZWNvcmQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGNoYW5nZSBsb2NrLiBFdmVyeSB3cml0ZSByYWlzZXMgdGhlIHJldmlzaW9uIGFuZCBzZXRzIHRoZSBob3N0J3MgYm9vdCB0aW1lIGFuZCB0aGUgdGltZS4KZnVuY3Rpb24gV3JpdGUtQ2hhbmdlKCRmbl9FKSB7CiAgICBTZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nIChbaW50XShHZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nKSArIDEpCiAgICB0cnkgeyBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBTZXQtUHJvcCAkZm5fRSAndXBkYXRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAkZm5fc3ViID0gJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkCiAgICBOZXctSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAkZm5fc3ViCiAgICBTZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICRmbl9zdWIgJ2VudHJ5JyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTApCn0KZnVuY3Rpb24gU2V0LUNoYW5nZUN1cnJlbnQoW3N0cmluZ10kZm5fT3BJZCkgeyBTZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JyAkZm5fT3BJZCB9CiMgQ2xlYXJzICJjdXJyZW50IiB3aGVuIGl0IHN0aWxsIG5hbWVzIHRoaXMgY2hhbmdlLgpmdW5jdGlvbiBDbGVhci1DaGFuZ2VDdXJyZW50KFtzdHJpbmddJGZuX09wSWQpIHsKICAgIGlmIChbc3RyaW5nXShHZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JykgLWVxICRmbl9PcElkKSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnICcnIH0KfQojIFRoZSBvcGVuIGNoYW5nZSwgb3IgJG51bGwuIFRoZSBjYWxsZXIgbWF5IGhvbGQgdGhlIGxvY2sgb3Igbm90IChhIHJlYWQpLgpmdW5jdGlvbiBHZXQtQ2hhbmdlT3BlbiB7CiAgICAkZm5faWQgPSBbc3RyaW5nXShHZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JykKICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9pZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKCRmbl9zIC1lcSAnYXJtZWQnIC1vciAkZm5fcyAtZXEgJ3JldmVydGluZycpIHsgcmV0dXJuICRmbl9lIH0KICAgIGlmICgkZm5fcyAtZXEgJ2FybWluZycpIHsKICAgICAgICAkZm5fYXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX2UgJ2NyZWF0ZWRBdCcpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0KS5Ub3RhbFNlY29uZHMgLWx0IDEyMCkgeyByZXR1cm4gJGZuX2UgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gTmV3LUNoYW5nZVJlc3VsdChbYm9vbF0kZm5fT2ssIFtzdHJpbmddJGZuX0NvZGUsIFtzdHJpbmddJGZuX1JlYXNvbikgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgY29kZSA9ICRmbl9Db2RlOyByZWFzb24gPSAkZm5fUmVhc29uOyBkZXRhaWwgPSAnJzsgc3RhdGUgPSAkbnVsbDsgZGVhZGxpbmVVdGMgPSAkbnVsbCB9Cn0KCiMgLS0tLSB0aW1lOiB0d28gY2xvY2tzLCBhbmQgd2hpY2hldmVyIGNvbWVzIGZpcnN0IC0tLS0KIyBUaGUgbW9ub3RvbmljIGNsb2NrOiBTdG9wd2F0Y2guR2V0VGltZXN0YW1wIGlzIGFuIEludDY0IGNvdW50IG9mIHRpY2tzIG9mIGEgZml4ZWQgZnJlcXVlbmN5LCBub3QgY2hhbmdlZCBieSBzZXR0aW5nIHRoZSBjbG9jaywgYW5kCiMgcHJlc2VudCBvbiAuTkVUIEZyYW1ld29yayAoV2luZG93cyBQb3dlclNoZWxsIDUuMSkuIEVudmlyb25tZW50LlRpY2tDb3VudCBpcyBub3QgdXNlZDogaXQgaXMgYW4gSW50MzIgdGhhdCBnb2VzIG5lZ2F0aXZlIGFmdGVyIDI0LjkKIyBkYXlzIGFuZCB3cmFwcyBhZnRlciA0OS43LgpmdW5jdGlvbiBHZXQtQ2hhbmdlVGljayB7IHJldHVybiBbU3lzdGVtLkRpYWdub3N0aWNzLlN0b3B3YXRjaF06OkdldFRpbWVzdGFtcCgpIH0KIyBNaWxsaXNlY29uZHMgc2luY2UgYXJtaW5nIG9uIHRoZSBtb25vdG9uaWMgY2xvY2ssIG9yIC0xIHdoZW4gaXQgY2Fubm90IGJlIHRvbGQgKGFub3RoZXIgc3RhcnQgb2YgdGhlIGNvbXB1dGVyLCB3aGljaCByZXN0YXJ0cyB0aGUKIyBjb3VudCkuICRmbl9Ob3cgaXMgYSB0aW1lc3RhbXAsIG9yIC0xIGZvciB0aGUgY2xvY2sncyBvd24uCmZ1bmN0aW9uIEdldC1DaGFuZ2VFbGFwc2VkTXMoJGZuX0UsIFtpbnQ2NF0kZm5fTm93KSB7CiAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9FICdyZXZlcnQnCiAgICAkZm5fYXQgPSBHZXQtUHJvcCAkZm5fciAndGlja0F0QXJtJwogICAgJGZuX2ZyZXEgPSBHZXQtUHJvcCAkZm5fciAndGlja0ZyZXF1ZW5jeScKICAgICRmbl9ib290QXRBcm0gPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX3IgJ2Jvb3RBdEFybScpCiAgICBpZiAoJG51bGwgLWVxICRmbl9hdCAtb3IgJG51bGwgLWVxICRmbl9mcmVxIC1vciAkbnVsbCAtZXEgJGZuX2Jvb3RBdEFybSkgeyByZXR1cm4gLTEgfQogICAgaWYgKCRmbl9Ob3cgLWx0IDApIHsgJGZuX05vdyA9IEdldC1DaGFuZ2VUaWNrIH0KICAgIGlmICgkZm5fTm93IC1sdCBbaW50NjRdJGZuX2F0IC1vciBbaW50NjRdJGZuX2ZyZXEgLWxlIDApIHsgcmV0dXJuIC0xIH0KICAgICMgdGhlIGJvb3QgdGltZSBtb3ZlcyB3aXRoIHRoZSBjbG9jaywgc28gYSBzdGVwIG9mIHRoZSBjbG9jayBpcyBhbGxvd2VkIGZvcjsgYSByZXN0YXJ0IGlzIG5vdAogICAgdHJ5IHsgaWYgKFttYXRoXTo6QWJzKCgoR2V0LUhvc3RCb290VGltZSkgLSAkZm5fYm9vdEF0QXJtKS5Ub3RhbE1pbnV0ZXMpIC1ndCA2MCkgeyByZXR1cm4gLTEgfSB9IGNhdGNoIHsgcmV0dXJuIC0xIH0KICAgIHJldHVybiBbaW50NjRdKFtkb3VibGVdKCRmbl9Ob3cgLSBbaW50NjRdJGZuX2F0KSAqIDEwMDAuMCAvIFtkb3VibGVdW2ludDY0XSRmbl9mcmVxKQp9CiMgJycgd2hlbiB0aGUgY2hhbmdlIGlzIG5vdCBkdWU7IGVsc2Ugd2h5IGl0IGlzOiBmb3JjZWQgKFJldmVydCBub3cpLCBkZWFkbGluZSAoVVRDIGNsb2NrKSBvciBlbGFwc2VkIChtb25vdG9uaWMgY2xvY2spLgpmdW5jdGlvbiBHZXQtQ2hhbmdlRHVlKCRmbl9FKSB7CiAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9FICdyZXZlcnQnCiAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZm5fciAnZm9yY2VBdCcpKSB7IHJldHVybiAnZm9yY2VkJyB9CiAgICAkZm5fZGVhZGxpbmUgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX3IgJ2RlYWRsaW5lVXRjJykKICAgIGlmICgkbnVsbCAtbmUgJGZuX2RlYWRsaW5lIC1hbmQgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fZGVhZGxpbmUpIHsgcmV0dXJuICdkZWFkbGluZScgfQogICAgJGZuX3dpbmRvdyA9IFtpbnRdKEdldC1Qcm9wICRmbl9yICd3aW5kb3dTZWNvbmRzJykKICAgIGlmICgkZm5fd2luZG93IC1ndCAwKSB7CiAgICAgICAgJGZuX21zID0gR2V0LUNoYW5nZUVsYXBzZWRNcyAkZm5fRSAoLTEpCiAgICAgICAgaWYgKCRmbl9tcyAtZ2UgMCAtYW5kICRmbl9tcyAtZ2UgKFtpbnQ2NF0kZm5fd2luZG93ICogMTAwMCkpIHsgcmV0dXJuICdlbGFwc2VkJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQoKIyAtLS0tIHRoZSB0YXNrIGFuZCB0aGUgcnVubmVyIGZpbGUgLS0tLQojIFJlbW92ZXMgdGhlIHRhc2suICRmbl9TdG9wIGVuZHMgaXRzIHJ1bm5pbmcgaW5zdGFuY2UgZmlyc3QsIHdoaWNoIGlzIHRoZSB3YXRjaDogZXZlcnkgY2FsbGVyIGJ1dCB0aGUgd2F0Y2ggaXRzZWxmIHBhc3NlcyAkdHJ1ZSAodGhlCiMgd2F0Y2ggcmVtb3ZlcyB0aGUgdGFzayBhcyBpdHMgbGFzdCBhY3QgYW5kIHRoZW4gZW5kcywgc28gaXQgbXVzdCBub3Qgc3RvcCBpdHNlbGYpLgpmdW5jdGlvbiBSZW1vdmUtQ2hhbmdlVGFzayhbc3RyaW5nXSRmbl9PcElkLCBbYm9vbF0kZm5fU3RvcCkgewogICAgaWYgKCRmbl9TdG9wKSB7IHRyeSB7IFN0b3AtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBUaGUgcnVubmVyIGZpbGUgZ29lcyB3aGVuIG5vIG90aGVyIHJlY29yZCB0aGF0IGlzIG5vdCBvdmVyIG5hbWVzIGl0LCBhbmQgdGhlIGZvbGRlciB3aGVuIGl0IGlzIHRoZW4gZW1wdHkuCmZ1bmN0aW9uIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICRmbl9uYW1lID0gW3N0cmluZ10oR2V0LVByb3AgKEdldC1Qcm9wICRmbl9lICdyZXZlcnQnKSAncnVubmVyRmlsZScpCiAgICBpZiAoJGZuX25hbWUgLWVxICcnKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdDaGFuZ2UnICdPcHMnKSkgewogICAgICAgIGlmICgkZm5faWQgLWVxICRmbl9PcElkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fbyA9IFJlYWQtQ2hhbmdlICRmbl9pZAogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX28gJ3N0YXRlJykKICAgICAgICBpZiAoKCRmbl9zIC1lcSAnYXJtZWQnIC1vciAkZm5fcyAtZXEgJ2FybWluZycgLW9yICRmbl9zIC1lcSAncmV2ZXJ0aW5nJykgLWFuZCBbc3RyaW5nXShHZXQtUHJvcCAoR2V0LVByb3AgJGZuX28gJ3JldmVydCcpICdydW5uZXJGaWxlJykgLWVxICRmbl9uYW1lKSB7IHJldHVybiB9CiAgICB9CiAgICAkZm5fZm9sZGVyID0gR2V0LUhvc3RSdW5Gb2xkZXIgJ0NoYW5nZScKICAgICRudWxsID0gUmVtb3ZlLUhvc3RSdW5GaWxlICdDaGFuZ2UnIChKb2luLVBhdGggJGZuX2ZvbGRlciAkZm5fbmFtZSkKICAgICRudWxsID0gUmVtb3ZlLUhvc3RSdW5GaWxlICdDaGFuZ2UnICRmbl9mb2xkZXIKfQojIFJlY29yZHMgdGhhdCBhcmUgb3ZlciBmb3Igc2V2ZW4gZGF5cyBnbywgYW5kIHNvIGRvIHRoZSBvbmVzIHRoZSBzZXJ2ZXIgbmFtZXMgYXMgc2V0dGxlZCAoJGZuX1NldHRsZWQ6IG9wZXJhdGlvbiBJRHMgb2YgY2hhbmdlcyBpdCBoYXMKIyBjbG9zZWQgYW5kIHJlYWQgdGhlIGxhc3Qgd29yZCBvZikuIEEgbmFtZWQgcmVjb3JkIGdvZXMgb25seSB3aGVuIGl0IGlzIGtlcHQgb3IgcmV2ZXJ0ZWQgKG5ldmVyIG9uZSB0aGF0IGlzIG9wZW4sIGJlaW5nIG1hZGUgb3IgYmVpbmcgcHV0CiMgYmFjaywgbmV2ZXIgYSBmYWlsZWQgcmV2ZXJ0KSBhbmQgaXMgbm90IHRoZSBjdXJyZW50IG9uZS4gVGhlIGNhbGxlciBob2xkcyB0aGUgbG9jay4KZnVuY3Rpb24gQ2xlYXItQ2hhbmdlUmVjb3Jkcyhbc3RyaW5nW11dJGZuX1NldHRsZWQgPSBAKCkpIHsKICAgICRmbl9uYW1lZCA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU2V0dGxlZCkpIHsKICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoW2d1aWRdOjpUcnlQYXJzZUV4YWN0KFtzdHJpbmddJGZuX3MsICdEJywgW3JlZl0kZm5fZykpIHsgJGZuX25hbWVkWyRmbl9nLlRvU3RyaW5nKCldID0gJHRydWUgfQogICAgfQogICAgJGZuX2N1cnJlbnQgPSBHZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JwogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnQ2hhbmdlJyAnT3BzJykpIHsKICAgICAgICAkZm5fZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5faWQgfSBjYXRjaCB7ICRmbl9lID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgY29udGludWUgfQogICAgICAgICRmbl9lbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcpCiAgICAgICAgJGZuX3N0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICAkZm5fb2xkID0gKCRudWxsIC1uZSAkZm5fZW5kZWQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2VuZGVkKS5Ub3RhbERheXMgLWd0IDcpCiAgICAgICAgJGZuX2Ryb3AgPSAoJGZuX25hbWVkLkNvbnRhaW5zS2V5KCRmbl9pZC5Ub0xvd2VySW52YXJpYW50KCkpIC1hbmQgKCRmbl9zdGF0ZSAtZXEgJ2tlcHQnIC1vciAkZm5fc3RhdGUgLWVxICdyZXZlcnRlZCcpIC1hbmQgJGZuX2lkIC1uZSAkZm5fY3VycmVudCkKICAgICAgICBpZiAoJGZuX29sZCAtb3IgJGZuX2Ryb3ApIHsgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0NoYW5nZScgKCdPcHNcJyArICRmbl9pZCkgfQogICAgfQp9CmZ1bmN0aW9uIFJlZ2lzdGVyLUNoYW5nZVRhc2soW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fRmlsZU5hbWUsIFtzdHJpbmddJGZuX1NoYSwgW2ludF0kZm5fV2luZG93KSB7CiAgICAkZm5fY21kID0gR2V0LUhvc3RSdW5Db21tYW5kIChHZXQtSG9zdFJ1bkZvbGRlciAnQ2hhbmdlJykgJGZuX0ZpbGVOYW1lICRmbl9TaGEgKCd+Q2hhbmdlT3BJZD0nJycgKyAkZm5fT3BJZCArICcnJzsnKSAnQ2hhbmdlUnVuU2hhJwogICAgJGZuX2F0U3RhcnQgPSBOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cAogICAgJGZuX2V2ZXJ5ID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1PbmNlIC1BdCAoW2RhdGV0aW1lXTo6Tm93LkFkZE1pbnV0ZXMoMSkpIC1SZXBldGl0aW9uSW50ZXJ2YWwgKFtUaW1lU3Bhbl06OkZyb21NaW51dGVzKDEpKSAtUmVwZXRpdGlvbkR1cmF0aW9uIChbVGltZVNwYW5dOjpGcm9tU2Vjb25kcygkZm5fV2luZG93ICsgOTAwKSkKICAgICRmbl9sYXRlID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1PbmNlIC1BdCAoW2RhdGV0aW1lXTo6Tm93LkFkZFNlY29uZHMoJGZuX1dpbmRvdyArIDYwKSkKICAgIFJlZ2lzdGVyLUhvc3RSdW5UYXNrIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpICRmbl9jbWQgQCgkZm5fYXRTdGFydCwgJGZuX2V2ZXJ5LCAkZm5fbGF0ZSkgJHRydWUKfQpmdW5jdGlvbiBTdGFydC1DaGFuZ2VUYXNrKFtzdHJpbmddJGZuX09wSWQpIHsKICAgIHRyeSB7IFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGFrZXMgZXZlcnl0aGluZyBvZiBhbiBhcm0gdGhhdCBkaWQgbm90IGZpbmlzaCBhd2F5IGFnYWluOiBub3RoaW5nIGhhcyBiZWVuIGNoYW5nZWQgYnkgdGhlbi4KZnVuY3Rpb24gUmVtb3ZlLUNoYW5nZUFybShbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkdHJ1ZQogICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgIFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KfQoKIyAtLS0tIGFybWluZyAtLS0tCiMgQXJtcyBhIGNoYW5nZSBiZWZvcmUgYW55dGhpbmcgaXMgYWx0ZXJlZC4gJGZuX1NhdmVkIGlzIHdoYXQgdGhlIG1vZHVsZSdzIHJlc3RvcmUgbmVlZHMgKGFueSBKU09OLWFibGUgb2JqZWN0OyBpdCBtdXN0IGJlIHNtYWxsLCBhbmQgYQojIG1vZHVsZSBrZWVwcyBiaWcgZmlsZXMgaW4gdGhlIGZvbGRlcikuICRmbl9XYWl0U2VydmljZXMgYXJlIHNlcnZpY2VzIHRoZSByZXN0b3JlIHdhaXRzIGZvciBhZnRlciBhIHN0YXJ0LXVwLiBUaGUgcnVubmVyIGlzIHRoZQojIG1vZHVsZSdzIHJ1bm5lciBmaWxlOiBpdHMgdGV4dCBhbmQgU0hBLTI1NiAodGhlIGZ1bmN0aW9uIGNoZWNrcyB0aGUgU0hBLTI1Niwgd3JpdGVzIHRoZSBmaWxlIHdpdGggdGhlIGZvbGRlcidzIGFjY2VzcyBsaXN0LCBhbmQKIyByZWdpc3RlcnMgdGhlIHRhc2sgd2l0aCBpdHMgaW5saW5lIGNoZWNrKS4gUmV0dXJucyB7IG9rLCBjb2RlLCByZWFzb24sIHN0YXRlLCBkZWFkbGluZVV0YyB9OgojICAgb2sgdHJ1ZTogIGFybWVkOyB0aGUgcHJvYmUgcmFuIHVuZGVyIFNZU1RFTSBhbmQgdGhlIHRhc2sgaXMgcnVubmluZyBpdHMgd2F0Y2guCiMgICByZXZlcnRfcGVuZGluZzogICAgIGFub3RoZXIgY2hhbmdlIGlzIG9wZW4gKHJlYXNvbiBuYW1lcyBpdHMgb3BJZCkuCiMgICByZXZlcnRfdW5hdmFpbGFibGU6IG5vdGhpbmcgd2FzIGNoYW5nZWQ7IHJlYXNvbiBpcyBhbGxfc2lnbmVkLCBmaWxlc19jaGFuZ2VkLCBmb2xkZXJfYWNsLCBub3RfYXJtZWQgb3IgcHJvYmVfZmFpbGVkLgojICAgYWxyZWFkeV9zdGFydGVkOiAgICB0aGlzIG9wSWQgaGFzIGEgcmVjb3JkLgpmdW5jdGlvbiBJbnN0YWxsLUNoYW5nZVJldmVydChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9Nb2R1bGUsIFtzdHJpbmddJGZuX0FjdGlvbiwgW2ludF0kZm5fV2luZG93LCAkZm5fU2F2ZWQsIFtzdHJpbmdbXV0kZm5fV2FpdFNlcnZpY2VzLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmdbXV0kZm5fU2V0dGxlZCA9IEAoKSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnYWxsX3NpZ25lZCcpIH0KICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJGZuX1J1blRleHQpIC1uZSAkZm5fUnVuU2hhKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ2ZpbGVzX2NoYW5nZWQnKSB9CiAgICAkZm5fbmFtZSA9IEdldC1DaGFuZ2VSdW5uZXJGaWxlICRmbl9Nb2R1bGUgJGZuX1J1blNoYQogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1DaGFuZ2VSZWdpc3RyeQogICAgICAgICRmbl9vbGQgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCkgewogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdhbHJlYWR5X3N0YXJ0ZWQnICcnCiAgICAgICAgICAgICRmbl9yLnN0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX29sZCAnc3RhdGUnKQogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICAgICAgJGZuX29wZW4gPSBHZXQtQ2hhbmdlT3BlbgogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29wZW4pIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3BlbmRpbmcnIChbc3RyaW5nXSRmbl9vcGVuLm9wSWQpKSB9CiAgICAgICAgIyBob3VzZWtlZXBpbmc6IGEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIGNsZWFuZWQgbXVzdCBuZXZlciBzdG9wIGEgY2hhbmdlIGZyb20gYmVpbmcgYXJtZWQKICAgICAgICB0cnkgeyBDbGVhci1DaGFuZ2VSZWNvcmRzICRmbl9TZXR0bGVkIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fc3RhdGUgPSBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdDaGFuZ2UnCiAgICAgICAgICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctSG9zdFJ1bkZvbGRlciAnQ2hhbmdlJzsgJGZuX3N0YXRlID0gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnQ2hhbmdlJyB9CiAgICAgICAgICAgIGlmICgkZm5fc3RhdGUgLW5lICdvaycpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnZm9sZGVyX2FjbCcpIH0KICAgICAgICAgICAgV3JpdGUtSG9zdFJ1bkZpbGUgJ0NoYW5nZScgJGZuX25hbWUgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdub3RfYXJtZWQnCiAgICAgICAgICAgICRmbl9yLmRldGFpbCA9ICd0aGUgcnVubmVyIGZpbGUgY291bGQgbm90IGJlIHdyaXR0ZW46ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZQogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICAgICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICAgICAgJGZuX2Jvb3QgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9ib290ID0gQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSB9IGNhdGNoIHsgJGZuX2Jvb3QgPSAkbnVsbCB9CiAgICAgICAgJGZuX2RlYWRsaW5lID0gQ29udmVydFRvLVRpbWVUZXh0IChbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fV2luZG93KSkKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAnY2hhbmdlJwogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHN0YXRlID0gJ2FybWluZycKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJGZuX2Jvb3QKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgICAgIHJldmVydCA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICAgICAgbW9kdWxlID0gJGZuX01vZHVsZQogICAgICAgICAgICAgICAgZGVhZGxpbmVVdGMgPSAkZm5fZGVhZGxpbmUKICAgICAgICAgICAgICAgIHdpbmRvd1NlY29uZHMgPSAkZm5fV2luZG93CiAgICAgICAgICAgICAgICB0aWNrQXRBcm0gPSAoR2V0LUNoYW5nZVRpY2spCiAgICAgICAgICAgICAgICB0aWNrRnJlcXVlbmN5ID0gW1N5c3RlbS5EaWFnbm9zdGljcy5TdG9wd2F0Y2hdOjpGcmVxdWVuY3kKICAgICAgICAgICAgICAgIGJvb3RBdEFybSA9ICRmbl9ib290CiAgICAgICAgICAgICAgICBzYXZlZCA9ICRmbl9TYXZlZAogICAgICAgICAgICAgICAgd2FpdFNlcnZpY2VzID0gQCgkZm5fV2FpdFNlcnZpY2VzKQogICAgICAgICAgICAgICAgcnVubmVyRmlsZSA9ICRmbl9uYW1lCiAgICAgICAgICAgICAgICBydW5uZXJTaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgICAgICBwcm9iZVJlcXVlc3RlZCA9ICR0cnVlCiAgICAgICAgICAgICAgICBwcm9iZWRBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBrZXB0QXQgPSAkbnVsbAogICAgICAgICAgICAgICAgZm9yY2VBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBkdWVCeSA9ICRudWxsCiAgICAgICAgICAgICAgICByZXN1bHQgPSAkbnVsbAogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIHRyeSB7CiAgICAgICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgICAgICBTZXQtQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgICAgICBSZWdpc3Rlci1DaGFuZ2VUYXNrICRmbl9PcElkICRmbl9uYW1lICRmbl9SdW5TaGEgJGZuX1dpbmRvdwogICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAkZm5fd2h5ID0gJF8uRXhjZXB0aW9uLk1lc3NhZ2UKICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJHRydWUKICAgICAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgICAgICBSZW1vdmUtSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ25vdF9hcm1lZCcKICAgICAgICAgICAgJGZuX3IuZGV0YWlsID0gJ3RoZSByZWNvcmQgb3IgdGhlIHRhc2sgY291bGQgbm90IGJlIG1hZGU6ICcgKyAkZm5fd2h5CiAgICAgICAgICAgIHJldHVybiAkZm5fcgogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KICAgICMgVGhlIGRyeSBydW46IHRoZSB0YXNrIGlzIHN0YXJ0ZWQgb25jZSBhbmQgbXVzdCByZWNvcmQgdGhhdCBpdCByYW4gYXMgU1lTVEVNLCByZWFkIHRoZSByZWNvcmQgYW5kIGNvdWxkIHJlc3RvcmUuCiAgICAkZm5fcHJvYmVkID0gJGZhbHNlCiAgICBpZiAoU3RhcnQtQ2hhbmdlVGFzayAkZm5fT3BJZCkgewogICAgICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDMwKQogICAgICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICRmbl91bnRpbCkgewogICAgICAgICAgICAkZm5feCA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRmbl94ID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQgfSBjYXRjaCB7ICRmbl94ID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl94IC1hbmQgJG51bGwgLW5lIChHZXQtUHJvcCAoR2V0LVByb3AgJGZuX3ggJ3JldmVydCcpICdwcm9iZWRBdCcpKSB7ICRmbl9wcm9iZWQgPSAkdHJ1ZTsgYnJlYWsgfQogICAgICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgICAgIH0KICAgIH0KICAgIGlmICgtbm90ICRmbl9wcm9iZWQpIHsKICAgICAgICBSZW1vdmUtQ2hhbmdlQXJtICRmbl9PcElkCiAgICAgICAgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAncHJvYmVfZmFpbGVkJykKICAgIH0KICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lIC1vciBbc3RyaW5nXSRmbl9lLnN0YXRlIC1uZSAnYXJtaW5nJykgewogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdub3RfYXJtZWQnCiAgICAgICAgICAgICRmbl9yLmRldGFpbCA9ICd0aGUgcmVjb3JkIGlzICcgKyAkKGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJ2dvbmUnIH0gZWxzZSB7IFtzdHJpbmddJGZuX2Uuc3RhdGUgfSkKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ2FybWVkJwogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQogICAgIyBUaGUgd2F0Y2g6IGEgcnVuIG9mIHRoZSB0YXNrIHRoYXQgc3RheXMgdW50aWwgdGhlIGNoYW5nZSBpcyBvdmVyLCBvbiB0aGUgY29tcHV0ZXIncyBvd24gY2xvY2sgb2YgZWxhcHNlZCB0aW1lLgogICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJycgJycKICAgICRmbl9yLnN0YXRlID0gJ2FybWVkJwogICAgJGZuX3IuZGVhZGxpbmVVdGMgPSAkZm5fZGVhZGxpbmUKICAgIHJldHVybiAkZm5fcgp9CgojIC0tLS0ga2VlcCwgcmV2ZXJ0IG5vdywgc3RhdHVzIC0tLS0KIyBXaGF0IGEgcmVxdWVzdCBmb3IgYSBjaGFuZ2UgdGhhdCBpcyBub3QgYXJtZWQgYW5zd2Vycy4KZnVuY3Rpb24gR2V0LUNoYW5nZUFuc3dlcigkZm5fRSkgewogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRSAnc3RhdGUnKQogICAgJGZuX2NvZGUgPSAkZm5fcwogICAgaWYgKCRmbl9zIC1lcSAncmV2ZXJ0ZWQnKSB7ICRmbl9jb2RlID0gJ2FscmVhZHlfcmV2ZXJ0ZWQnIH0KICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJGZuX2NvZGUgJycKICAgICRmbl9yLnN0YXRlID0gJGZuX3MKICAgIHJldHVybiAkZm5fcgp9CiMgS2VlcHMgYSBjaGFuZ2U6IHVuZGVyIHRoZSBsb2NrLCBvbmx5IHdoZW4gaXQgaXMgYXJtZWQgYW5kIG5vdCB5ZXQgZHVlLiBTZXRzIGtlcHQsIHJlbW92ZXMgdGhlIHRhc2sgYW5kIHRoZSBydW5uZXIgZmlsZSwgdGhlbiBjbGVhcnMKIyAiY3VycmVudCIgYW5kIGxldHMgZ28gb2YgdGhlIGxvY2suIFJldHVybnMgeyBvaywgY29kZSB9OiBrZXB0LCBhbHJlYWR5X3JldmVydGVkICh0aGUgaG9zdCBwdXQKIyBpdCBiYWNrKSwgcmV2ZXJ0aW5nLCByZXZlcnRfZmFpbGVkLCByZXZlcnRfZHVlICh0aGUgdGltZSB3YXMgdXAgZmlyc3Q6IHRoZSByZXZlcnQgaXMgc3RhcnRlZCBub3cpLCB1bmtub3duIChubyByZWNvcmQpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlS2VlcChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICd1bmtub3duJyAnJykgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICBpZiAoJGZuX3MgLWVxICdrZXB0JykgeyAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJ2tlcHQnICcnOyAkZm5fci5zdGF0ZSA9ICdrZXB0JzsgcmV0dXJuICRmbl9yIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcpIHsgcmV0dXJuIChHZXQtQ2hhbmdlQW5zd2VyICRmbl9lKSB9CiAgICAgICAgaWYgKChHZXQtQ2hhbmdlRHVlICRmbl9lKSAtbmUgJycpIHsKICAgICAgICAgICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF9kdWUnICcnCiAgICAgICAgICAgICRmbl9yLnN0YXRlID0gJGZuX3MKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9lLnJldmVydCAna2VwdEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAna2VwdCcKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICR0cnVlCiAgICAgICAgUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUgJGZuX09wSWQKICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICdrZXB0JyAnJwogICAgICAgICRmbl9yLnN0YXRlID0gJ2tlcHQnCiAgICAgICAgcmV0dXJuICRmbl9yCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KIyBBc2tzIGZvciB0aGUgcmV2ZXJ0IG5vdzogdGhlIHJlY29yZCBpcyBtYXJrZWQgYW5kIHRoZSB0YXNrIHN0YXJ0ZWQsIHNvIHRoZSByZXZlcnQgaXMgdGhlIHRhc2sncyBhbmQgZG9lcyBub3QgZGVwZW5kIG9uIHRoZQojIGNhbGxlci4gUmV0dXJucyB7IG9rLCBjb2RlIH06IHJldmVydGluZywgb3Igd2hhdCBJbnZva2UtQ2hhbmdlS2VlcCBhbnN3ZXJzIGZvciBhIGNoYW5nZSB0aGF0IGlzIG5vdCBhcm1lZC4KZnVuY3Rpb24gSW52b2tlLUNoYW5nZVJldmVydE5vdyhbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICd1bmtub3duJyAnJykgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7ICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAncmV2ZXJ0aW5nJyAnJzsgJGZuX3Iuc3RhdGUgPSAkZm5fczsgcmV0dXJuICRmbl9yIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcpIHsgcmV0dXJuIChHZXQtQ2hhbmdlQW5zd2VyICRmbl9lKSB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UucmV2ZXJ0ICdmb3JjZUF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9CiAgICAkbnVsbCA9IFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQKICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAncmV2ZXJ0aW5nJyAnJwogICAgJGZuX3Iuc3RhdGUgPSAncmV2ZXJ0aW5nJwogICAgcmV0dXJuICRmbl9yCn0KIyBXaGF0IHRoZSBzZXJ2ZXIgc2V0dGxlcyBhIGNoYW5nZSBmcm9tIChhIHJlYWQ6IGl0IGNoYW5nZXMgbm90aGluZyBhbmQgdGFrZXMgbm8gbG9jaykuIHN0YXRlIGlzIGFybWVkLCBrZXB0LCByZXZlcnRpbmcsIHJldmVydGVkLAojIHJldmVydF9mYWlsZWQgb3IgdW5rbm93biAobm8gcmVjb3JkLCBvciBzdGlsbCBhcm1pbmcpLiBUaGUgcmVzdCBpcyB0aGUgcmVjb3JkJ3Mgb3duIGZhY3RzLCB3aXRoIHRoZSBob3N0J3MgdGltZSBhbmQgYm9vdCB0aW1lLgpmdW5jdGlvbiBHZXQtQ2hhbmdlU3RhdHVzKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBvcElkID0gJGZuX09wSWQ7IHN0YXRlID0gJ3Vua25vd24nOyBub3dVdGMgPSAkZm5fbm93IH0gfQogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKCRmbl9zIC1lcSAnYXJtaW5nJykgeyAkZm5fcyA9ICd1bmtub3duJyB9CiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgc3RhdGUgPSAkZm5fcwogICAgICAgIG1vZHVsZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9yICdtb2R1bGUnKQogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdhY3Rpb24nKQogICAgICAgIGRlYWRsaW5lVXRjID0gKEdldC1Qcm9wICRmbl9yICdkZWFkbGluZVV0YycpCiAgICAgICAgd2luZG93U2Vjb25kcyA9IChHZXQtUHJvcCAkZm5fciAnd2luZG93U2Vjb25kcycpCiAgICAgICAgcHJvYmVkQXQgPSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JykKICAgICAgICBrZXB0QXQgPSAoR2V0LVByb3AgJGZuX3IgJ2tlcHRBdCcpCiAgICAgICAgZHVlQnkgPSAoR2V0LVByb3AgJGZuX3IgJ2R1ZUJ5JykKICAgICAgICByZXN1bHQgPSAoR2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcpCiAgICAgICAgcmV2aXNpb24gPSAoR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBjcmVhdGVkQXQgPSAoR2V0LVByb3AgJGZuX2UgJ2NyZWF0ZWRBdCcpCiAgICAgICAgZW5kZWRBdCA9IChHZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcpCiAgICAgICAgYm9vdFRpbWUgPSAoR2V0LVByb3AgJGZuX2UgJ2Jvb3RUaW1lJykKICAgICAgICBub3dVdGMgPSAkZm5fbm93CiAgICAgICAgdGFza1ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgICAgIHRhc2tFbmFibGVkID0gKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlKQogICAgfQp9CgojIC0tLS0gdGhlIHJ1bm5lciAodGhlIG1vZHVsZSdzIHJ1bm5lciBmaWxlIGNhbGxzIHRoaXMgbGFzdCkgLS0tLQpmdW5jdGlvbiBXYWl0LUNoYW5nZVNlcnZpY2VzKCRmbl9OYW1lcywgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkZm5fdW50aWwpIHsKICAgICAgICAkZm5fYWxsID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCRmbl9OYW1lcykpIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX24gLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIChbc3RyaW5nXSRmbl9uKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zdmMgLWFuZCBbc3RyaW5nXSRmbl9zdmMuU3RhdHVzIC1uZSAnUnVubmluZycpIHsgJGZuX2FsbCA9ICRmYWxzZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fYWxsKSB7IHJldHVybiB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQp9CiMgT25lIGxvb2sgYXQgdGhlIHJlY29yZCwgdW5kZXIgdGhlIGxvY2suIFJldHVybnMgJ3N0YXknIChhcm1lZCwgbm90IGR1ZSksICdkb25lJyAobm90aGluZyBsZWZ0IGZvciB0aGlzIHJ1bikgb3IKIyAnZmluaXNoZWQnIChhIGR1ZSBjaGFuZ2Ugd2FzIHB1dCBiYWNrIGhlcmUpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlU3RlcChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgICAgIGlmICgkZm5fcyAtZXEgJ2FybWluZycpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlUmVxdWVzdGVkJykgLWFuZCAkbnVsbCAtZXEgKEdldC1Qcm9wICRmbl9yICdwcm9iZWRBdCcpKSB7CiAgICAgICAgICAgICAgICAkZm5fb2sgPSAkdHJ1ZQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJ1Jlc3RvcmUtQ2hhbmdlU3RhdGUnIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAnVGVzdC1DaGFuZ2VQcm9iZScgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkZm5fb2sgPSBbYm9vbF0oVGVzdC1DaGFuZ2VQcm9iZSAkZm5fZSkgfQogICAgICAgICAgICAgICAgfSBlbHNlIHsgJGZuX29rID0gJGZhbHNlIH0KICAgICAgICAgICAgICAgIGlmICgkZm5fb2spIHsgU2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JyAoR2V0LU5vd1RleHQpOyBXcml0ZS1DaGFuZ2UgJGZuX2UgfQogICAgICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgICAgICB9CiAgICAgICAgICAgICMgQW4gYXJtIHRoYXQgbmV2ZXIgZmluaXNoZWQ6IHRoZSBjYWxsZXIgZGllZCBiZWZvcmUgYW55dGhpbmcgd2FzIGNoYW5nZWQuCiAgICAgICAgICAgICRmbl9hdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnY3JlYXRlZEF0JykKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0KS5Ub3RhbFNlY29uZHMgLWd0IDEyMCkgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0ZWQnCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICR0cnVlOyBlcnJvcnMgPSBAKCk7IG5vdGUgPSAnYXJtX2FiYW5kb25lZCc7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgICAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcgLWFuZCAkZm5fcyAtbmUgJ3JldmVydGluZycpIHsKICAgICAgICAgICAgIyBvdmVyIGFscmVhZHkgKGEga2VlcCB0aGF0IHJlbW92ZWQgdGhlIHRhc2sgYmVmb3JlIHRoaXMgcnVuIGJlZ2FuLCBvciBhIHJldmVydCB0aGF0IHdhcyBpbnRlcnJ1cHRlZCBhdCBpdHMgZW5kKQogICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkZmFsc2UKICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgIH0KICAgICAgICAkZm5fZHVlID0gJycKICAgICAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7ICRmbl9kdWUgPSAncmVzdW1lZCcgfSBlbHNlIHsgJGZuX2R1ZSA9IEdldC1DaGFuZ2VEdWUgJGZuX2UgfQogICAgICAgIGlmICgkZm5fZHVlIC1lcSAnJykgeyByZXR1cm4gJ3N0YXknIH0KICAgICAgICBXYWl0LUNoYW5nZVNlcnZpY2VzIEAoR2V0LVByb3AgJGZuX3IgJ3dhaXRTZXJ2aWNlcycpIDMwMAogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydGluZycKICAgICAgICBTZXQtUHJvcCAkZm5fciAnZHVlQnknICRmbl9kdWUKICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICAkZm5fcmVzID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fcmVzID0gUmVzdG9yZS1DaGFuZ2VTdGF0ZSAkZm5fZSB9IGNhdGNoIHsgJGZuX3JlcyA9IFtwc2N1c3RvbW9iamVjdF1AeyBvayA9ICRmYWxzZTsgZXJyb3JzID0gQChbc3RyaW5nXSRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9IH0KICAgICAgICAkZm5fZ29vZCA9ICgkbnVsbCAtbmUgJGZuX3JlcyAtYW5kIFtib29sXShHZXQtUHJvcCAkZm5fcmVzICdvaycpKQogICAgICAgICRmbl9lcnJzID0gQCgpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fcmVzKSB7ICRmbl9lcnJzID0gQChHZXQtUHJvcCAkZm5fcmVzICdlcnJvcnMnKSB9CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgICRmbl9yID0gR2V0LVByb3AgJGZuX2UgJ3JldmVydCcKICAgICAgICBpZiAoJGZuX2dvb2QpIHsgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0ZWQnIH0gZWxzZSB7IFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydF9mYWlsZWQnIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRmbl9yICdyZXN1bHQnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fZ29vZDsgZXJyb3JzID0gJGZuX2VycnM7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgIGlmICgtbm90ICRmbl9nb29kKSB7IFNldC1Qcm9wICRmbl9lICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJ3JldmVydF9mYWlsZWQnOyBtZXNzYWdlID0gJ1RoZSBjaGFuZ2UgY291bGQgbm90IGJlIHB1dCBiYWNrIGNvbXBsZXRlbHkuJyB9KSB9CiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgcmV0dXJuICdmaW5pc2hlZCcKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KfQojIFRoZSB3aG9sZSBydW46IGxvb2ssIGFuZCB3aGlsZSB0aGUgY2hhbmdlIGlzIGFybWVkIGFuZCBub3QgZHVlLCBsb29rIGFnYWluIGV2ZXJ5IDUgc2Vjb25kcyBvbiB0aGUgY29tcHV0ZXIncyBvd24gY2xvY2tzLiBBIGR1ZQojIGNoYW5nZSBpcyBwdXQgYmFjazsgdGhlIHRhc2sgaXMgdGhlbiByZW1vdmVkICh0aGUgbGFzdCB0aGluZywgc2luY2UgaXQgbWF5IGVuZCB0aGlzIHByb2Nlc3MpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlUnVubmVyKFtzdHJpbmddJGZuX09wSWQpIHsKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl93aGF0ID0gSW52b2tlLUNoYW5nZVN0ZXAgJGZuX09wSWQKICAgICAgICBpZiAoJGZuX3doYXQgLWVxICdmaW5pc2hlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBpZiAoJGZuX3doYXQgLWVxICdkb25lJykgeyByZXR1cm4gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KfQoKIyBBIEJJVFMgam9iIGJ5IGl0cyBJRCwgYWNyb3NzIGV2ZXJ5IHVzZXIgYW5kIHNlc3Npb24gKHRoZSBydW5uZXIgaXMgU1lTVEVNLCBhbmQgYSByZXN1bWUgbWF5IGNvbWUgZnJvbSBhbm90aGVyIHNlc3Npb24pLiBHZXQtQml0c1RyYW5zZmVyIGNhbm5vdCB0YWtlIC1Kb2JJZAojIHdpdGggLUFsbFVzZXJzIG9uIFdpbmRvd3MgUG93ZXJTaGVsbCA1LjEgKHRoZSBwYXJhbWV0ZXIgc2V0IGNhbm5vdCBiZSByZXNvbHZlZCksIHNvIHRoZSBsaXN0IGlzIGZpbHRlcmVkOyBub3QgZm91bmQgaXMgJG51bGwsIG5ldmVyIGFuIGVycm9yLgpmdW5jdGlvbiBHZXQtQml0c0pvYkJ5SWQoJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChbc3RyaW5nXSRmbl9JZCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5faGl0ID0gQChHZXQtQml0c1RyYW5zZmVyIC1BbGxVc2VycyAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLkpvYklkKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2hpdC5Db3VudCAtZXEgMCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICRmbl9oaXRbMF0KfQpmdW5jdGlvbiBXcml0ZS1SZXN1bHQoJGZuX29rLCAkZm5fZGF0YSwgJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICAkZm5fciA9IFtvcmRlcmVkXUB7IG9rID0gJGZuX29rOyB2ZXJzaW9uID0gJHZlcnNpb247IGRhdGEgPSAkZm5fZGF0YTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoLW5vdCAkZm5fb2spIHsgJGZuX3IuZXJyb3IgPSBbb3JkZXJlZF1AeyBjb2RlID0gJGZuX2NvZGU7IG1lc3NhZ2UgPSAkZm5fbWVzc2FnZSB9IH0KICAgIFtDb25zb2xlXTo6T3V0LldyaXRlTGluZSgnRUFTWVJNTS1XSU5NT0QtUkVTVUxULVYxICcgKyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9yIC1Db21wcmVzcyAtRGVwdGggOCkpCn0KZnVuY3Rpb24gU3RvcC1XaXRoKCRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgV3JpdGUtUmVzdWx0ICRmYWxzZSAkbnVsbCAkZm5fY29kZSAkZm5fbWVzc2FnZQogICAgZXhpdCAwCn0KZnVuY3Rpb24gVGVzdC1QYXJhbSgkZm5fbmFtZSkgewogICAgcmV0dXJuICgkbnVsbCAtbmUgJHAuUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pCn0KZnVuY3Rpb24gR2V0LVRleHQoJGZuX28sICRmbl9uYW1lKSB7CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9vICRmbl9uYW1lCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10kZm5fdgp9CmZ1bmN0aW9uIEdldC1VdGNUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFtkYXRldGltZV0kZm5fdikuVG9Vbml2ZXJzYWxUaW1lKCkuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3NaJykKfQojIEFuIGVudW0ncyBuYW1lIGFzIHNuYWtlX2Nhc2UgdGV4dCAoIlJ1bm5pbmdDcml0aWNhbCIgaXMgInJ1bm5pbmdfY3JpdGljYWwiKS4gU3RhdGVzLCBoZWFsdGggYW5kIHN0YXR1c2VzIGFyZSByZWFkIGFzIGVudW1zIGFuZAojIG5ldmVyIGFzIHRoZSB3b3JkcyBhIGNtZGxldCBwcmludHMsIHdoaWNoIGEgbGFuZ3VhZ2UgcGFjayB0cmFuc2xhdGVzIChBRFItMDA5OSBzZWN0aW9uIDUuMSkuCmZ1bmN0aW9uIENvbnZlcnRUby1FbnVtVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbcmVnZXhdOjpSZXBsYWNlKCRmbl92LlRvU3RyaW5nKCksICcoPzw9W2EtejAtOV0pKD89W0EtWl0pJywgJ18nKSkuVG9Mb3dlckludmFyaWFudCgpCn0KZnVuY3Rpb24gQ29udmVydFRvLUd1aWRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX3YpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CiMgQSBNQUMgYXMgYWE6YmI6Y2M6ZGQ6ZWU6ZmYsIG9yICcnIGZvciBhbiB1bmFzc2lnbmVkIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLU1hY1RleHQoJGZuX3YpIHsKICAgICRmbl9zID0gKFtzdHJpbmddJGZuX3YpLlJlcGxhY2UoJy0nLCAnJykuUmVwbGFjZSgnOicsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fcy5MZW5ndGggLW5lIDEyIC1vciAkZm5fcyAtZXEgJzAwMDAwMDAwMDAwMCcpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoJGZuX3MgLXJlcGxhY2UgJyguLikoPyEkKScsICckMTonKQp9CiMgQ29tcGFjdCBKU09OIG9mIGEgdmFsdWUgYXMgdGV4dCwgYXQgbW9zdCAzLDkwMCBjaGFyYWN0ZXJzLCBmb3IgYSByZXN1bHQncyBvbGQgYW5kIG5ldyB2YWx1ZXMgKHRoZSBhdWRpdCBjb3BpZXMgb25seSB0ZXh0KS4KZnVuY3Rpb24gQ29udmVydFRvLUF1ZGl0VGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3QgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3YgLUNvbXByZXNzIC1EZXB0aCA2CiAgICBpZiAoJGZuX3QuTGVuZ3RoIC1ndCAzOTAwKSB7ICRmbl90ID0gJGZuX3QuU3Vic3RyaW5nKDAsIDM4OTcpICsgJy4uLicgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgQSBDSU0gbWV0aG9kJ3MgcmV0dXJuIGNvZGU6IDAgaXMgZG9uZSwgNDA5NiBzdGFydGVkIGEgam9iLiBUaGUgb3RoZXJzIGFyZSBIeXBlci1WJ3Mgb3duLCBtYXBwZWQgYnkgbnVtYmVyLCBuZXZlciBieSB0ZXh0LgpmdW5jdGlvbiBTdG9wLUZvckNpbUNvZGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDMyNzY4IHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVwb3J0ZWQgdGhhdCB0aGUgb3BlcmF0aW9uIGZhaWxlZC4nIH0KICAgICAgICAzMjc2OSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICAgICAgMzI3NzAgeyBTdG9wLVdpdGggJ25vdF9zdXBwb3J0ZWQnICdUaGlzIEh5cGVyLVYgdmVyc2lvbiBkb2VzIG5vdCBzdXBwb3J0IHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzMgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZWZ1c2VkIGEgcGFyYW1ldGVyIG9mIHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzQgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdUaGUgb2JqZWN0IGlzIGluIHVzZSBieSBhbm90aGVyIEh5cGVyLVYgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc1IHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KICAgICAgICAzMjc3OCB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X21lbW9yeScgJ1RoZSBob3N0IGRvZXMgbm90IGhhdmUgZW5vdWdoIG1lbW9yeSBmb3IgdGhpcy4nIH0KICAgICAgICAzMjc3OSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnSHlwZXItViBjb3VsZCBub3QgZmluZCB0aGUgZmlsZS4nIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnSHlwZXItViByZXR1cm5lZCBjb2RlICcgKyBbc3RyaW5nXSRmbl9Db2RlICsgJy4nKQp9CiMgQSBjYXVnaHQgZXJyb3IsIG1hcHBlZCBieSB0aGUgZXhjZXB0aW9uJ3MgdHlwZSwgaXRzIGVycm9yIGNhdGVnb3J5IChhbiBlbnVtKSBhbmQsIHdoZXJlIGl0IGNhcnJpZXMgb25lLCBIeXBlci1WJ3MgbnVtZXJpYwojIGNvZGUuIFRoZSBtZXNzYWdlIGlzIGNvcGllZCBhcyBkaXNwbGF5IHRleHQgb25seSBhbmQgaXMgbmV2ZXIgcmVhZCB0byBkZWNpZGUgYW55dGhpbmcuCmZ1bmN0aW9uIFN0b3AtRm9ySHlwZXJWRXJyb3IoJGZuX2VycikgewogICAgJGZuX2V4ID0gJGZuX2Vyci5FeGNlcHRpb24KICAgICRmbl90ID0gJGZuX2V4LkdldFR5cGUoKS5OYW1lCiAgICAkZm5fY2F0ID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX2Vyci5DYXRlZ29yeUluZm8pIHsgJGZuX2NhdCA9ICRmbl9lcnIuQ2F0ZWdvcnlJbmZvLkNhdGVnb3J5LlRvU3RyaW5nKCkgfQogICAgaWYgKCRmbl90IC1lcSAnVW5hdXRob3JpemVkQWNjZXNzRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ1Blcm1pc3Npb25EZW5pZWQnKSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICBpZiAoJGZuX3QgLWVxICdGaWxlTm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fdCAtZXEgJ0RpcmVjdG9yeU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ09iamVjdE5vdEZvdW5kJykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIGlmICgkZm5fY2F0IC1lcSAnUmVzb3VyY2VFeGlzdHMnKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQW4gb2JqZWN0IHdpdGggdGhhdCBuYW1lIGFscmVhZHkgZXhpc3RzLicgfQogICAgJGZuX2NvZGUgPSBHZXQtUHJvcCAkZm5fZXggJ0Vycm9yQ29kZScKICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvZGUpIHsKICAgICAgICAkZm5fbiA9IDAKICAgICAgICBpZiAoW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX2NvZGUsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWdlIDMyNzY4IC1hbmQgJGZuX24gLWxlIDMyNzc5KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fbiB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBhY3Rpb24gZmFpbGVkOiAnICsgJGZuX3QgKyAnOiAnICsgJGZuX2V4Lk1lc3NhZ2UpCn0KCiMgVGhlIGZpcnN0IGxpbmUgb2YgZXZlcnkgSHlwZXItViBzY3JpcHQgZXhjZXB0IHN0YXR1cyBhbmQgdG9vbHNfaW5zdGFsbDogcmVmdXNlcywgaW4gdGhpcyBvcmRlciwgYW4gT1Mgb2xkZXIgdGhhbiBTZXJ2ZXIgMjAxNiwKIyBtaXNzaW5nIFBvd2VyU2hlbGwgdG9vbHMgYW5kIGEgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSB0aGF0IGRvZXMgbm90IHJ1bi4KZnVuY3Rpb24gSW1wb3J0LUh5cGVyViB7CiAgICAkZm5fYnVpbGQgPSBbaW50XShHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0pLkJ1aWxkTnVtYmVyCiAgICBpZiAoJGZuX2J1aWxkIC1sdCAxNDM5MykgeyBTdG9wLVdpdGggJ29zX3Vuc3VwcG9ydGVkJyAnSHlwZXItViBtYW5hZ2VtZW50IG5lZWRzIFdpbmRvd3MgU2VydmVyIDIwMTYgb3IgbGF0ZXIuJyB9CiAgICBpZiAoLW5vdCAoR2V0LU1vZHVsZSAtTGlzdEF2YWlsYWJsZSAtTmFtZSBIeXBlci1WKSkgewogICAgICAgIFN0b3AtV2l0aCAnbW9kdWxlX21pc3NpbmcnICdUaGUgSHlwZXItViBQb3dlclNoZWxsIHRvb2xzIGFyZSBub3QgaW5zdGFsbGVkIG9uIHRoaXMgY29tcHV0ZXIuJwogICAgfQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIHZtbXMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyBTdG9wLVdpdGggJ2h5cGVydl9ub3RfcnVubmluZycgJ1RoZSBIeXBlci1WIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgaXMgbm90IHJ1bm5pbmcuJyB9CiAgICBJbXBvcnQtTW9kdWxlIC1OYW1lIEh5cGVyLVYgLUVycm9yQWN0aW9uIFN0b3AKfQoKIyBPYmplY3RzIGFyZSBmb3VuZCBieSB0aGVpciBJRCwgbmV2ZXIgYnkgYSBuYW1lIGEgY21kbGV0IGNvdWxkIHJlYWQgYXMgYSB3aWxkY2FyZDogdGhlIElEIGlzIHBhcnNlZCBhcyBhIEdVSUQsIHRoZSBjbWRsZXQgZ2V0cwojIC1JZCwgYW5kIGV4YWN0bHkgb25lIG9iamVjdCBtdXN0IGNvbWUgYmFjay4gQSBuYW1lIGlzIG9ubHkgZXZlciBjb21wYXJlZCB3aXRoIC1jZXEuCmZ1bmN0aW9uIENvbnZlcnRUby1UYXJnZXRHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZwp9CmZ1bmN0aW9uIEdldC1UYXJnZXRWbShbc3RyaW5nXSRmbl9JZCwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmbl92bSA9ICRmbl9mb3VuZFswXQogICAgaWYgKCRmbl9OYW1lIC1uZSAnJyAtYW5kIC1ub3QgKFtzdHJpbmddJGZuX3ZtLk5hbWUpLkVxdWFscygkZm5fTmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgewogICAgICAgIFN0b3AtV2l0aCAndm1fcmVuYW1lZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaGFzIGJlZW4gcmVuYW1lZC4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nCiAgICB9CiAgICByZXR1cm4gJGZuX3ZtCn0KZnVuY3Rpb24gR2V0LVRhcmdldFN3aXRjaChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIHN3aXRjaCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRDaGVja3BvaW50KFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CiMgQW4gYWRhcHRlciBvciBhbiBpbnRlZ3JhdGlvbiBzZXJ2aWNlIG9mIG9uZSBWTTogbWF0Y2hlZCB3aXRoIC1lcSBvbiBpdHMgSUQsIG9yIG9uIHRoZSBHVUlEIGF0IHRoZSBlbmQgb2YgaXRzIElELgpmdW5jdGlvbiBHZXQtVGFyZ2V0QWRhcHRlcigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgbmV0d29yayBhZGFwdGVyIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldEludGVncmF0aW9uKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgaW50ZWdyYXRpb24gc2VydmljZSB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CgojIFdoYXQgdGhlIHNlcnZlciBhbHNvIGNoZWNrcyBvbiBpdHMgbGFzdCByZWFkIG9mIHRoZSBob3N0OiBhIGNoYW5nZSB0byBhIGNsdXN0ZXJlZCBvciBzaGllbGRlZCBWTSBpcyByZWZ1c2VkIGhlcmUgdG9vLgojIFRoZSBjaGVja3BvaW50IHRoZSBtYWNoaW5lIGlzIGF0IG5vdyAoIk5vdyI6IHRoZSBwYXJlbnQgb2YgaXRzIHJlYWxpemVkIHNldHRpbmdzKSwgYXMgYSBHVUlEIHRleHQsIG9yICcnIGZvciBub25lLiBOZXZlciByZWFkIGl0IGZyb20KIyBHZXQtVk0ncyBQYXJlbnRDaGVja3BvaW50SWQ6IHRoYXQgY2FuIHN0YXkgYXQgdGhlIG9sZCB2YWx1ZSBmb3IgYSBsb25nIHRpbWUgYWZ0ZXIgYSBjaGVja3BvaW50IHdhcyBhcHBsaWVkIChzZWVuIDE1IHNlY29uZHMgYW5kIG1vcmUsCiMgdW50aWwgc29tZXRoaW5nIGxpc3RzIHRoZSBjaGVja3BvaW50cyksIHdoZXJlIHRoZSBzZXR0aW5ncyBvYmplY3Qgc2hvd3MgdGhlIG5ldyBvbmUgYXQgb25jZS4KZnVuY3Rpb24gR2V0LVZtTm93Q2hlY2twb2ludCgkZm5fVm0pIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9mb3VuZCA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uQ29uZmlndXJhdGlvbklEIC1lcSAkZm5faWQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEgLW9yICRudWxsIC1lcSAkZm5fZm91bmRbMF0uUGFyZW50KSB7IHJldHVybiAnJyB9CiAgICAkZm5fcGFyZW50UmVmID0gJGZuX2ZvdW5kWzBdLlBhcmVudAogICAgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYKICAgIGlmICgkZm5fcGFyZW50UmVmIC1pcyBbTWljcm9zb2Z0Lk1hbmFnZW1lbnQuSW5mcmFzdHJ1Y3R1cmUuQ2ltSW5zdGFuY2VdKSB7ICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmLkluc3RhbmNlSUQgfQogICAgJGZuX2lkTWF0Y2ggPSBbcmVnZXhdOjpNYXRjaCgkZm5fcGFyZW50VGV4dCwgJ01pY3Jvc29mdDooWzAtOUEtRmEtZl17OH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17MTJ9KScpCiAgICBpZiAoLW5vdCAkZm5faWRNYXRjaC5TdWNjZXNzKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5faWRNYXRjaC5Hcm91cHNbMV0uVmFsdWUpCn0KZnVuY3Rpb24gVGVzdC1WbVNoaWVsZGVkKCRmbl9WbSkgewogICAgdHJ5IHsgcmV0dXJuICgoSHlwZXItVlxHZXQtVk1TZWN1cml0eSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTdG9wKS5TaGllbGRlZCAtZXEgJHRydWUpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1DaGFuZ2VhYmxlKCRmbl9WbSkgewogICAgaWYgKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpIHsgU3RvcC1XaXRoICdjbHVzdGVyZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBjbHVzdGVyZWQuIE1hbmFnZSBpdCBpbiBGYWlsb3ZlciBDbHVzdGVyIE1hbmFnZXIuJyB9CiAgICBpZiAoVGVzdC1WbVNoaWVsZGVkICRmbl9WbSkgeyBTdG9wLVdpdGggJ3NoaWVsZGVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgc2hpZWxkZWQ7IEVhc3lSTU0gZG9lcyBub3QgY2hhbmdlIGl0LicgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbVN0YXRlKCRmbl9WbSwgW3N0cmluZ1tdXSRmbl9BbGxvd2VkKSB7CiAgICBpZiAoJGZuX0FsbG93ZWQgLW5vdGNvbnRhaW5zIChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSkgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbU9mZigkZm5fVm0pIHsKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkgLW5lICdvZmYnKSB7IFN0b3AtV2l0aCAndm1fbXVzdF9iZV9vZmYnICdUdXJuIHRoZSB2aXJ0dWFsIG1hY2hpbmUgb2ZmIGZpcnN0OyBIeXBlci1WIGRvZXMgbm90IGFsbG93IHRoaXMgY2hhbmdlIHdoaWxlIGl0IHJ1bnMuJyB9Cn0KIyBWTU1TIG1heSBiZSBtZXJnaW5nLCBleHBvcnRpbmcgb3Igc25hcHNob3R0aW5nOiBpdHMgc2Vjb25kYXJ5IG9wZXJhdGlvbmFsIHN0YXR1cyAoYW4gZW51bSkgc2F5cyBzbywgRWFzeVJNTSdzIG93biBydW4gdGFibGUgZG9lcyBub3QuCmZ1bmN0aW9uIFRlc3QtVm1CdXN5KCRmbl9WbSkgewogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fVm0uU2Vjb25kYXJ5T3BlcmF0aW9uYWxTdGF0dXMpKSB7CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fcyAtYW5kICRmbl9zLlRvU3RyaW5nKCkgLW5lICdOb25lJyAtYW5kICRmbl9zLlRvU3RyaW5nKCkgLW5lICdPaycpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBBc3NlcnQtVm1Ob3RCdXN5KCRmbl9WbSkgewogICAgaWYgKFRlc3QtVm1CdXN5ICRmbl9WbSkgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdIeXBlci1WIGlzIHN0aWxsIHdvcmtpbmcgb24gdGhpcyB2aXJ0dWFsIG1hY2hpbmUuIEZvbGxvdyBpdCBpbiBUYXNrcy4nIH0KfQojIEEgVk0gdGhhdCBjcmVhdGlvbiBsZWZ0IGhhbGYtbWFkZSBjYXJyaWVzIHRoZSBtYXJrZXIgaW4gaXRzIG5vdGVzIHVudGlsIHRoZSBsYXN0IHN0ZXAuCmZ1bmN0aW9uIFRlc3QtVm1JbmNvbXBsZXRlKCRmbl9WbSkgewogICAgcmV0dXJuIChbc3RyaW5nXSRmbl9WbS5Ob3RlcykuU3RhcnRzV2l0aCgnRWFzeVJNTTpjcmVhdGluZzonLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpCn0KIyBXYWl0cyBhdCBtb3N0IHRoaXMgbWFueSBzZWNvbmRzICg2MCBhdCBtb3N0KSBmb3IgYSBzdGF0ZTsgcmV0dXJucyB0aGUgVk0gYXMgaXQgaXMgdGhlbi4KZnVuY3Rpb24gV2FpdC1WbVN0YXRlKCRmbl9WbSwgW3N0cmluZ10kZm5fV2FudCwgW2ludF0kZm5fU2Vjb25kcykgewogICAgaWYgKCRmbl9TZWNvbmRzIC1ndCA2MCkgeyAkZm5fU2Vjb25kcyA9IDYwIH0KICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX2N1ciA9ICRmbl9WbQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2N1ciA9IEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fVm0uSWQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fY3VyLlN0YXRlKSAtZXEgJGZuX1dhbnQgLW9yIFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZm5fY3VyIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgfQp9CgojIEEgQ0lNIG1ldGhvZCB0aGF0IHN0YXJ0cyBhIFZNTVMgam9iOiB0aGUgcmV0dXJuIHZhbHVlIDAgaXMgZG9uZSBhbmQgNDA5NiBpcyBhIGpvYiB0aGF0IFRhc2tzIGZvbGxvd3MuIFRoZSByZXN1bHQgaXMKIyB7ZG9uZSwgam9iSWR9OyBhbnkgb3RoZXIgdmFsdWUgaXMgYSByZWZ1c2FsLgpmdW5jdGlvbiBHZXQtSm9iUmVzdWx0KCRmbl9SZXN1bHQpIHsKICAgICRmbl9ydiA9IFtpbnRdJGZuX1Jlc3VsdC5SZXR1cm5WYWx1ZQogICAgaWYgKCRmbl9ydiAtZXEgMCkgeyByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICR0cnVlOyBqb2JJZCA9ICcnIH0gfQogICAgaWYgKCRmbl9ydiAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgJGZuX3J2IH0KICAgICRmbl9pZCA9ICcnCiAgICAkZm5fam9iID0gR2V0LVByb3AgJGZuX1Jlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1uZSAkZm5fam9iKSB7ICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX2pvYiAnSW5zdGFuY2VJRCcpIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJGZhbHNlOyBqb2JJZCA9ICRmbl9pZCB9Cn0KZnVuY3Rpb24gU3RhcnQtVm1tc0pvYigkZm5fVGFyZ2V0LCBbc3RyaW5nXSRmbl9NZXRob2QsICRmbl9Bcmd1bWVudHMpIHsKICAgICRmbl9yID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgJGZuX1RhcmdldCAtTWV0aG9kTmFtZSAkZm5fTWV0aG9kIC1Bcmd1bWVudHMgJGZuX0FyZ3VtZW50cyAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIChHZXQtSm9iUmVzdWx0ICRmbl9yKQp9CgojIFBhdGhzOiBhIGZpeGVkIHZvbHVtZSwgbm9uZSBvZiB0aGUgc3lzdGVtIGZvbGRlcnMsIG5vIDguMyBzaG9ydCBuYW1lIGFuZCBubyByZXBhcnNlIHBvaW50LCBzbyB0aGUgcGF0aCBtZWFucyB3aGF0IGl0IHNheXMuCiMgUG93ZXJTaGVsbCA1LjEgaGFzIG5vIGZpbmFsLXBhdGggY2FsbCB3aXRob3V0IEFkZC1UeXBlLCBzbyBhIHNob3J0IG5hbWUgb3IgYSBsaW5rIGlzIHJlZnVzZWQsIG5vdCByZXNvbHZlZC4gVGhlIHR3byBkZWZhdWx0CiMgZm9sZGVycyBvZiBIeXBlci1WIHVuZGVyIFByb2dyYW1EYXRhIGFyZSBhbGxvd2VkLgpmdW5jdGlvbiBHZXQtUGF0aFJlYXNvbihbc3RyaW5nXSRmbl9QYXRoLCBbYm9vbF0kZm5fQWxsb3dTdGFnaW5nID0gJGZhbHNlKSB7CiAgICBpZiAoJGZuX1BhdGguTGVuZ3RoIC1sdCAzIC1vciAkZm5fUGF0aCAtbm90bWF0Y2ggJ15bQS1aYS16XTpcXCcpIHsgcmV0dXJuICdUaGUgcGF0aCBtdXN0IHN0YXJ0IHdpdGggYSBkcml2ZSBsZXR0ZXIsIGFzIEM6XC4nIH0KICAgIGlmICgkZm5fUGF0aC5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnKSkgLWdlIDAgLW9yICRmbl9QYXRoLkluZGV4T2YoJzonLCAyKSAtZ2UgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBwYXRoIGlzIG5vdCB2YWxpZC4nIH0KICAgICRmbl9kaSA9ICRudWxsCiAgICB0cnkgeyAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9mdWxsLlN1YnN0cmluZygwLCAxKSkgfSBjYXRjaCB7IHJldHVybiAnVGhlIGRyaXZlIGlzIG5vdCB0aGVyZS4nIH0KICAgIGlmICgkZm5fZGkuRHJpdmVUeXBlLlRvU3RyaW5nKCkgLW5lICdGaXhlZCcpIHsgcmV0dXJuICdPbmx5IGEgZml4ZWQgZGlzayBvZiB0aGlzIGNvbXB1dGVyIGNhbiBiZSB1c2VkLicgfQogICAgJGZuX3NlZ21lbnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9zZWdtZW50cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ35bMC05XScpIHsgcmV0dXJuICdBIHNob3J0ICg4LjMpIG5hbWUgaXMgbm90IGFsbG93ZWQgaW4gdGhlIHBhdGguJyB9CiAgICAgICAgIyBBIGZvbGRlciB0aGF0IGhvbGRzIGEgd3JpdGUgaW4gcHJvZ3Jlc3MgaXMgbmV2ZXIgYSBwbGFjZSB0byByZWFkIGZyb20gb3IgYnVpbGQgb24gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkuCiAgICAgICAgaWYgKC1ub3QgJGZuX0FsbG93U3RhZ2luZyAtYW5kICRmbl9zZWcuU3RhcnRzV2l0aCgnLmVhc3lybW0tcGFydGlhbC0nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGhvbGRzIGEgZmlsZSB0aGF0IGlzIHN0aWxsIGJlaW5nIHdyaXR0ZW4sIGFuZCBpcyBub3QgdXNlZC4nIH0KICAgIH0KICAgICRmbl9kYXRhID0gW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnQ29tbW9uQXBwbGljYXRpb25EYXRhJykKICAgICRmbl9vd24gPSBAKChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXEh5cGVyLVYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcVmlydHVhbCBIYXJkIERpc2tzJykpCiAgICAkZm5faW5Pd24gPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9vIGluICRmbl9vd24pIHsgaWYgKCRmbl9mdWxsLkVxdWFscygkZm5fbywgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX28gKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSB7ICRmbl9pbk93biA9ICR0cnVlIH0gfQogICAgaWYgKC1ub3QgJGZuX2luT3duKSB7CiAgICAgICAgJGZuX2Jsb2NrZWQgPSBAKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1dpbmRvd3MnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlc1g4NicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnQnKSkKICAgICAgICBmb3JlYWNoICgkZm5fYiBpbiAkZm5fYmxvY2tlZCkgewogICAgICAgICAgICBpZiAoJGZuX2IgLWFuZCAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9iLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fYiArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgYmVsb25ncyB0byBXaW5kb3dzIG9yIHRvIGEgcHJvZ3JhbSBhbmQgaXMgbm90IHVzZWQgZm9yIHZpcnR1YWwgbWFjaGluZXMuJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnXihFYXN5Uk1NfEVhc3lQYXRjaCknKSB7IHJldHVybiAnQW4gRWFzeVJNTSBmb2xkZXIgaXMgbm90IHVzZWQgZm9yIHZpcnR1YWwgbWFjaGluZXMuJyB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3dhbGsgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMikgKyAnXCcKICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgJGZuX3dhbGsgPSBKb2luLVBhdGggJGZuX3dhbGsgJGZuX3NlZwogICAgICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl93YWxrIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2l0ZW0pIHsgYnJlYWsgfQogICAgICAgIGlmICgoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICdUaGUgcGF0aCBnb2VzIHRocm91Z2ggYSBsaW5rIChhIHJlcGFyc2UgcG9pbnQpLCB3aGljaCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIH0KICAgIHJldHVybiAnJwp9CmZ1bmN0aW9uIEFzc2VydC1Ib3N0UGF0aChbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fd2h5ID0gR2V0LVBhdGhSZWFzb24gJGZuX1BhdGgKICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJGZuX3doeSB9Cn0KCiMgRnJlZSBzcGFjZSBhZnRlciBhIHdyaXRlIG11c3Qgc3RheSBhdCBvciBhYm92ZSB0aGUgbGFyZ2VyIG9mIDEwIHBlcmNlbnQgb2YgdGhlIHZvbHVtZSBhbmQgMjAgR2lCOiBIeXBlci1WIHBhdXNlcyBldmVyeSBWTSBvbiBhCiMgZnVsbCB2b2x1bWUuICRmbl9CeXRlcyBpcyB3aGF0IHRoZSBjaGFuZ2Ugd2lsbCB3cml0ZS4KIyBUaGUgc2l6ZSBhbmQgZnJlZSBzcGFjZSBvZiB0aGUgdm9sdW1lIG9mIGEgcGF0aCAoYSBzZWFtOiB0aGUgaGFybmVzcyByZXBsYWNlcyBpdCB3aXRoIGEgZml4ZWQgdm9sdW1lIHNvIHRoZSByZXNlcnZlIGlzIGFsd2F5cyBjaGVja2VkKS4KZnVuY3Rpb24gR2V0LVZvbHVtZVNwYWNlKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpKQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyB0b3RhbCA9IFtsb25nXSRmbl9kaS5Ub3RhbFNpemU7IGZyZWUgPSBbbG9uZ10kZm5fZGkuQXZhaWxhYmxlRnJlZVNwYWNlIH0KfQojIFdoYXQgdGhlIG90aGVyIG9wZW4gb3BlcmF0aW9ucyBoYXZlIHJlc2VydmVkIG9uIHRoZSB2b2x1bWUgb2YgYSBwYXRoOiB0aGUgc2VydmVyIHNlbmRzIF9yZXNlcnZlZCBhcyB7Ijxsb3dlci1jYXNlIGRyaXZlIGxldHRlcj4iOiBieXRlc30KIyAoY29udHJhY3Qgc2VjdGlvbiA0KTsgdGhlIGJvZHkgcGFzc2VzIGl0IGluIGFzICRmbl9SZXNlcnZlZCAoR2V0LVByb3AgJHAgJ19yZXNlcnZlZCcpLCBiZWNhdXNlIGEgbGlicmFyeSBuZXZlciByZWFkcyAkcCBpdHNlbGYgKHRoZSBBU1QgY2hlY2sKIyBmb2xsb3dzIGEgdmFsdWUgbWFkZSBmcm9tICRwIGJ5IHZhcmlhYmxlIG5hbWUgdGhyb3VnaCB0aGUgd2hvbGUgc2NyaXB0KS4gQSAkbnVsbCwgYSBtaXNzaW5nIGtleSBvciBhIHZhbHVlIHRoYXQgaXMgbm8gbnVtYmVyIGlzIG5vbmUuCmZ1bmN0aW9uIEdldC1SZXNlcnZlZEJ5dGVzKFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZXNlcnZlZCkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSAtb3IgJG51bGwgLWVxICRmbl9SZXNlcnZlZCkgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9SZXNlcnZlZCAkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl9uID0gW2xvbmddMAogICAgaWYgKC1ub3QgW2xvbmddOjpUcnlQYXJzZSgoW3N0cmluZ10kZm5fdiksIFtyZWZdJGZuX24pIC1vciAkZm5fbiAtbHQgMCkgeyByZXR1cm4gW2xvbmddMCB9CiAgICByZXR1cm4gJGZuX24KfQpmdW5jdGlvbiBHZXQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fdm9sID0gR2V0LVZvbHVtZVNwYWNlICRmbl9QYXRoCiAgICAkZm5fcmVzZXJ2ZSA9IFtsb25nXVttYXRoXTo6TWF4KFtkb3VibGVdKCRmbl92b2wudG90YWwgLyAxMCksIFtkb3VibGVdKDIwR0IpKQogICAgJGZuX290aGVyID0gR2V0LVJlc2VydmVkQnl0ZXMgJGZuX1BhdGggJGZuX1Jlc2VydmVkCiAgICAkZm5fYWZ0ZXIgPSBbbG9uZ10kZm5fdm9sLmZyZWUgLSAkZm5fb3RoZXIgLSAkZm5fQnl0ZXMKICAgIHJldHVybiBbb3JkZXJlZF1AeyBvayA9ICgkZm5fYWZ0ZXIgLWdlICRmbl9yZXNlcnZlKTsgZnJlZUJ5dGVzID0gW2xvbmddJGZuX3ZvbC5mcmVlOyByZXNlcnZlQnl0ZXMgPSAkZm5fcmVzZXJ2ZTsgcmVzZXJ2ZWRCeXRlcyA9ICRmbl9vdGhlcjsgYWZ0ZXJCeXRlcyA9ICRmbl9hZnRlciB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3MgPSBHZXQtU3BhY2VSZXNlcnZlICRmbl9QYXRoICRmbl9CeXRlcyAkZm5fUmVzZXJ2ZWQKICAgIGlmICgtbm90ICRmbl9zLm9rKSB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X3NwYWNlJyAnVGhlcmUgaXMgbm90IGVub3VnaCBmcmVlIHNwYWNlIG9uIHRoYXQgZGlzazsgSHlwZXItViBwYXVzZXMgZXZlcnkgdmlydHVhbCBtYWNoaW5lIG9uIGEgZnVsbCBkaXNrLicgfQp9CgojIEV2ZXJ5IGZpbGUgYW55IFZNIG9yIGNoZWNrcG9pbnQgdXNlcywgZm91bmQgb25jZTogZWFjaCBoYXJkIGRpc2sgYW5kIHRoZSBwYXJlbnRzIHVwIGl0cyBjaGFpbiwgZWFjaCBEVkQsIGFuZCB0aGUgcGFyZW50cwojIHRoYXQgdW5hdHRhY2hlZCBkaWZmZXJlbmNpbmcgZGlza3MgaW4gdGhlIHVzdWFsIGZvbGRlcnMgbmFtZS4gRWFjaCBmaWxlIGxpc3RzIHdobyB1c2VzIGl0ICh7a2luZCwgaWQsIG5hbWV9OiB2bSwgY2hlY2twb2ludCwKIyBkdmQsIHBhcmVudCBvZiBhbiBvd25lciwgY2hpbGQgZGlzaykuIEEgZGlzayBvdXRzaWRlIHRoZSBmb2xkZXJzIGl0IHNjYW5zLCB3aG9zZSBjaGlsZCBpcyBub3QgYXR0YWNoZWQgYW55d2hlcmUsIGlzIG5vdAojIGZvdW5kLCBhbmQgdGhlIGRpYWxvZ3Mgc2F5IHNvLgpmdW5jdGlvbiBBZGQtRGlza1VzZSgkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSA9IEAoKSB9CiAgICAkZm5fVXNlLkZpbGVzWyRmbl9rZXldICs9IFtwc2N1c3RvbW9iamVjdF1AeyBraW5kID0gJGZuX0tpbmQ7IGlkID0gJGZuX093bmVySWQ7IG5hbWUgPSAkZm5fT3duZXJOYW1lIH0KfQpmdW5jdGlvbiBHZXQtVmhkSW5mbygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX1VzZS5WaGQuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuICRmbl9Vc2UuVmhkWyRmbl9rZXldIH0KICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gSHlwZXItVlxHZXQtVkhEIC1QYXRoICRmbl9QYXRoIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9Vc2UuVmhkWyRmbl9rZXldID0gJGZuX2luZm8KICAgIHJldHVybiAkZm5faW5mbwp9CmZ1bmN0aW9uIEFkZC1EaXNrQ2hhaW4oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICAkZm5fY3VyID0gJGZuX1BhdGgKICAgICRmbl9raW5kID0gJGZuX0tpbmQKICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgNjQgLWFuZCAtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9jdXIpOyAkZm5faSsrKSB7CiAgICAgICAgQWRkLURpc2tVc2UgJGZuX1VzZSAkZm5fY3VyICRmbl9raW5kICRmbl9Pd25lcklkICRmbl9Pd25lck5hbWUKICAgICAgICAkZm5fa2luZCA9ICdwYXJlbnQnCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9jdXIKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pbmZvKSB7IGJyZWFrIH0KICAgICAgICAkZm5fY3VyID0gW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoCiAgICB9Cn0KZnVuY3Rpb24gQWRkLURpc2tGb2xkZXIoJGZuX1VzZSwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gfQogICAgJGZuX2ZpbGVzID0gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uRXh0ZW5zaW9uIC1tYXRjaCAnXlwuKHZoZHx2aGR4fGF2aGR8YXZoZHgpJCcgfSkKICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9maWxlcykgewogICAgICAgIGlmICgkZm5fVXNlLlNjYW5uZWQgLWdlIDIwMDApIHsgJGZuX1VzZS5UcnVuY2F0ZWQgPSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICAkZm5fVXNlLlNjYW5uZWQrKwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fZi5GdWxsTmFtZQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2luZm8gLWFuZCAtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkpIHsKICAgICAgICAgICAgQWRkLURpc2tDaGFpbiAkZm5fVXNlIChbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpICdjaGlsZCcgJycgJGZuX2YuRnVsbE5hbWUKICAgICAgICB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LURpc2tVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fdXNlID0gQHsgRmlsZXMgPSBAe307IFZoZCA9IEB7fTsgVHJ1bmNhdGVkID0gJGZhbHNlOyBTY2FubmVkID0gMCB9CiAgICAkZm5fc2NhbiA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3ZtLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAndm0nICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3ZtLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2NoZWNrcG9pbnQnICRmbl9pZCAoW3N0cmluZ10kZm5fcy5OYW1lKSB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fcy5OYW1lKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5fdm0uUGF0aCwgW3N0cmluZ10kZm5fdm0uU25hcHNob3RGaWxlTG9jYXRpb24pKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICB9CiAgICAkZm5faCA9IEh5cGVyLVZcR2V0LVZNSG9zdAogICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl9oLlZpcnR1YWxIYXJkRGlza1BhdGgsIFtzdHJpbmddJGZuX2guVmlydHVhbE1hY2hpbmVQYXRoKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgkZm5fRm9sZGVycykpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyhbc3RyaW5nXSRmbl9mKS5Ub0xvd2VySW52YXJpYW50KCldID0gW3N0cmluZ10kZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9zY2FuLlZhbHVlcykgeyBBZGQtRGlza0ZvbGRlciAkZm5fdXNlICRmbl9mIH0KICAgIHJldHVybiAkZm5fdXNlCn0KIyBXaG8gdXNlcyBhIGZpbGUsIGFzIGFuIGFycmF5IChlbXB0eSB3aGVuIG5vIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gcmVhY2hlcyBpdCkuCmZ1bmN0aW9uIEdldC1EaXNrVXNlcnMoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gQCgpIH0KICAgIHJldHVybiBAKCRmbl9Vc2UuRmlsZXNbJGZuX2tleV0pCn0KCiMgQSBwYWdlIG9mIHJvd3M6IHNvcnRlZCBieSBuYW1lIChpZ25vcmluZyBjYXNlKSBhbmQgdGhlbiBJRCwgYWZ0ZXIgdGhlIGN1cnNvciAiPGlkPnw8bmFtZT4iIG9mIHRoZSBsYXN0IHJvdyBvZiB0aGUgcHJldmlvdXMKIyBwYWdlLCBhdCBtb3N0ICRmbl9TaXplIHJvd3MsIGFuZCBjdXQgc28gdGhhdCB0aGUgSlNPTiBzdGF5cyB1bmRlciAkZm5fTWF4Qnl0ZXMuIFJldHVybnMge2l0ZW1zLCBuZXh0LCB0b3RhbH0uCmZ1bmN0aW9uIEdldC1Sb3dUZXh0KCRmbl9Sb3csIFtzdHJpbmddJGZuX0tleSkgewogICAgaWYgKCRmbl9Sb3cgLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9Sb3cuQ29udGFpbnMoJGZuX0tleSkpIHsgcmV0dXJuIFtzdHJpbmddJGZuX1Jvd1skZm5fS2V5XSB9CiAgICAgICAgcmV0dXJuICcnCiAgICB9CiAgICByZXR1cm4gR2V0LVRleHQgJGZuX1JvdyAkZm5fS2V5Cn0KZnVuY3Rpb24gR2V0LVJvd0tleShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9JZCkgeyByZXR1cm4gKCRmbl9OYW1lLlRvTG93ZXJJbnZhcmlhbnQoKSArIFtzdHJpbmddW2NoYXJdMSArICRmbl9JZCkgfQpmdW5jdGlvbiBHZXQtU29ydGVkUm93cygkZm5fUm93cykgewogICAgJGZuX3Jvd3MgPSBAKCRmbl9Sb3dzKQogICAgaWYgKCRmbl9yb3dzLkNvdW50IC1sdCAyKSB7IHJldHVybiAkZm5fcm93cyB9CiAgICAkZm5fa2V5cyA9IFtzdHJpbmdbXV1AKCRmbl9yb3dzIHwgRm9yRWFjaC1PYmplY3QgeyBHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkXyAnbmFtZScpIChHZXQtUm93VGV4dCAkXyAnaWQnKSB9KQogICAgJGZuX2l0ZW1zID0gW29iamVjdFtdXSRmbl9yb3dzCiAgICBbQXJyYXldOjpTb3J0KCRmbl9rZXlzLCAkZm5faXRlbXMsIFtTdHJpbmdDb21wYXJlcl06Ok9yZGluYWwpCiAgICByZXR1cm4gJGZuX2l0ZW1zCn0KZnVuY3Rpb24gTGltaXQtUGFnZSgkZm5fUm93cywgW3N0cmluZ10kZm5fQWZ0ZXIsIFtpbnRdJGZuX1NpemUsIFtpbnRdJGZuX01heEJ5dGVzKSB7CiAgICAkZm5fcm93cyA9IEAoR2V0LVNvcnRlZFJvd3MgJGZuX1Jvd3MpCiAgICAkZm5fdG90YWwgPSAkZm5fcm93cy5Db3VudAogICAgJGZuX3N0YXJ0ID0gMAogICAgaWYgKCRmbl9BZnRlci5MZW5ndGggLWdlIDM3IC1hbmQgJGZuX0FmdGVyWzM2XSAtZXEgJ3wnKSB7CiAgICAgICAgJGZuX2N1cnNvciA9IEdldC1Sb3dLZXkgJGZuX0FmdGVyLlN1YnN0cmluZygzNykgJGZuX0FmdGVyLlN1YnN0cmluZygwLCAzNikuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgJGZuX3N0YXJ0ID0gJGZuX3RvdGFsCiAgICAgICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAkZm5fdG90YWw7ICRmbl9pKyspIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddOjpDb21wYXJlT3JkaW5hbCgoR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICduYW1lJykgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnaWQnKSksICRmbl9jdXJzb3IpIC1ndCAwKSB7ICRmbl9zdGFydCA9ICRmbl9pOyBicmVhayB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3Rha2UgPSBbbWF0aF06Ok1pbigkZm5fU2l6ZSwgJGZuX3RvdGFsIC0gJGZuX3N0YXJ0KQogICAgaWYgKCRmbl90YWtlIC1sdCAwKSB7ICRmbl90YWtlID0gMCB9CiAgICAkZm5fcGFnZSA9IEAoKQogICAgaWYgKCRmbl90YWtlIC1ndCAwKSB7ICRmbl9wYWdlID0gQCgkZm5fcm93c1skZm5fc3RhcnQuLigkZm5fc3RhcnQgKyAkZm5fdGFrZSAtIDEpXSkgfQogICAgd2hpbGUgKCRmbl9wYWdlLkNvdW50IC1ndCAxIC1hbmQgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fcGFnZSAtQ29tcHJlc3MgLURlcHRoIDYpLkxlbmd0aCAtZ3QgJGZuX01heEJ5dGVzKSB7CiAgICAgICAgJGZuX3BhZ2UgPSBAKCRmbl9wYWdlWzAuLihbaW50XVttYXRoXTo6Rmxvb3IoJGZuX3BhZ2UuQ291bnQgKiAzIC8gNCkgLSAxKV0pCiAgICB9CiAgICAkZm5fbmV4dCA9ICRudWxsCiAgICBpZiAoJGZuX3N0YXJ0ICsgJGZuX3BhZ2UuQ291bnQgLWx0ICRmbl90b3RhbCkgewogICAgICAgICRmbl9sYXN0ID0gJGZuX3BhZ2VbJGZuX3BhZ2UuQ291bnQgLSAxXQogICAgICAgICRmbl9uZXh0ID0gKFtzdHJpbmddJGZuX2xhc3QuaWQpICsgJ3wnICsgKFtzdHJpbmddJGZuX2xhc3QubmFtZSkKICAgIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBpdGVtcyA9ICRmbl9wYWdlOyBuZXh0ID0gJGZuX25leHQ7IHRvdGFsID0gJGZuX3RvdGFsIH0KfQoKIyBPbmUgcmVhZCBvZiB0aGUgd2hvbGUgaG9zdCBmb3IgdGhlIGxpc3RzOiBvbmUgR2V0LVZNLCBvbmUgcXVlcnkgZm9yIHRoZSBCSU9TIHNlcmlhbHMgb2YgdGhlIHJlYWxpemVkIHNldHRpbmdzIGFuZCBvbmUKIyBHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsIGZvciB0aGUgTUFDcy4gTm8gcGVyLVZNIGNhbGwgYW5kIG5vIElQIGFkZHJlc3NlcyAodGhvc2UgYXJlIGluIHZtX2dldCkuCmZ1bmN0aW9uIEdldC1WbUluZGV4IHsKICAgICRmbl92bXMgPSBAKEh5cGVyLVZcR2V0LVZNKQogICAgJGZuX2lkcyA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciKSkgewogICAgICAgICRmbl9pZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5WaXJ0dWFsU3lzdGVtSWRlbnRpZmllcildID0gW3BzY3VzdG9tb2JqZWN0XUB7IHNlcmlhbCA9IFtzdHJpbmddJGZuX3MuQklPU1NlcmlhbE51bWJlcjsgZ3VpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5CSU9TR1VJRCB9CiAgICB9CiAgICAkZm5fbWFjcyA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwpKSB7CiAgICAgICAgaWYgKCRmbl9hLklzTWFuYWdlbWVudE9zIC1lcSAkdHJ1ZSAtb3IgJG51bGwgLWVxICRmbl9hLlZNSWQpIHsgY29udGludWUgfQogICAgICAgICRmbl9rID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9hLlZNSWQKICAgICAgICAkZm5fbSA9IENvbnZlcnRUby1NYWNUZXh0ICRmbl9hLk1hY0FkZHJlc3MKICAgICAgICBpZiAoJGZuX20gLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoLW5vdCAkZm5fbWFjcy5Db250YWluc0tleSgkZm5faykpIHsgJGZuX21hY3NbJGZuX2tdID0gQCgpIH0KICAgICAgICAkZm5fbWFjc1skZm5fa10gKz0gJGZuX20KICAgIH0KICAgIHJldHVybiBAeyBWbXMgPSAkZm5fdm1zOyBJZHMgPSAkZm5faWRzOyBNYWNzID0gJGZuX21hY3MgfQp9CmZ1bmN0aW9uIENvbnZlcnRUby1WbVJvdygkZm5fVm0sICRmbl9JbmRleCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX3NlcmlhbCA9ICcnCiAgICBpZiAoJGZuX0luZGV4Lklkcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9zZXJpYWwgPSAkZm5fSW5kZXguSWRzWyRmbl9pZF0uc2VyaWFsIH0KICAgICRmbl9tID0gQCgpCiAgICBpZiAoJGZuX0luZGV4Lk1hY3MuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fbSA9IEAoJGZuX0luZGV4Lk1hY3NbJGZuX2lkXSkgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgaWQgPSAkZm5faWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZQogICAgICAgIHN0YXRlID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZQogICAgICAgIGdlbmVyYXRpb24gPSBbaW50XSRmbl9WbS5HZW5lcmF0aW9uCiAgICAgICAgdmVyc2lvbiA9IFtzdHJpbmddJGZuX1ZtLlZlcnNpb24KICAgICAgICBjcHVDb3VudCA9IFtpbnRdJGZuX1ZtLlByb2Nlc3NvckNvdW50CiAgICAgICAgY3B1VXNhZ2UgPSBbaW50XSRmbl9WbS5DUFVVc2FnZQogICAgICAgIG1lbW9yeUFzc2lnbmVkID0gW2xvbmddJGZuX1ZtLk1lbW9yeUFzc2lnbmVkCiAgICAgICAgbWVtb3J5RGVtYW5kID0gW2xvbmddJGZuX1ZtLk1lbW9yeURlbWFuZAogICAgICAgIG1lbW9yeVN0YXJ0dXAgPSBbbG9uZ10kZm5fVm0uTWVtb3J5U3RhcnR1cAogICAgICAgIGR5bmFtaWNNZW1vcnkgPSAoJGZuX1ZtLkR5bmFtaWNNZW1vcnlFbmFibGVkIC1lcSAkdHJ1ZSkKICAgICAgICB1cHRpbWVTZWNvbmRzID0gW2xvbmddKFt0aW1lc3Bhbl0kZm5fVm0uVXB0aW1lKS5Ub3RhbFNlY29uZHMKICAgICAgICBoZWFydGJlYXQgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLkhlYXJ0YmVhdAogICAgICAgIHJlcGxpY2F0aW9uSGVhbHRoID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5SZXBsaWNhdGlvbkhlYWx0aAogICAgICAgIGNsdXN0ZXJlZCA9ICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKQogICAgICAgIGluY29tcGxldGUgPSAoVGVzdC1WbUluY29tcGxldGUgJGZuX1ZtKQogICAgICAgIGJ1c3kgPSAoVGVzdC1WbUJ1c3kgJGZuX1ZtKQogICAgICAgIGJpb3NTZXJpYWwgPSAkZm5fc2VyaWFsCiAgICAgICAgbWFjcyA9ICRmbl9tCiAgICB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIEZhaWx1cmUgc2FmZXR5IChBRFItMDA5OSBzZWN0aW9uIDFiLCBkb2NzL25vdGVzL2h5cGVydi1zYWZldHktY29udHJhY3QubWQpOiB0aGUgam91cm5hbCwgdGhlIGhvc3QgaG9sZCwgdGhlIGpvYiByZWFkZXJzLAojIHRoZSBmaWxlcyB0aGF0IG11c3Qgbm90IGJlIGRlbGV0ZWQsIGFuZCB0aGUgcnVubmVyJ3MgZmlsZXMgYW5kIHRhc2suIFRoZSBqb3VybmFsIGFuZCB0aGUgaG9sZHMgYXJlIGluIHRoZSByZWdpc3RyeSB1bmRlcgojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cSHlwZXJWLCBhbmQgZXZlcnkgd3JpdGVyIHRha2VzIHRoZSBtYWNoaW5lLXdpZGUgam91cm5hbCBtdXRleC4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKIyAtLS0tIHRoZSByZWdpc3RyeSBhbmQgdGhlIG11dGV4OiBob3N0cnVuJ3MgaGVscGVycyAod2lubW9kL2hvc3RydW4vc3JjL2xpYi50eHQpIHdpdGggdGhpcyBtb2R1bGUncyByb290LCB1bmRlciB0b2RheSdzIG5hbWVzIC0tLS0KZnVuY3Rpb24gR2V0LU9wUmVnaXN0cnlCYXNlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkJhc2UpIH0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5IHsgSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgQCgnT3BzJywgJ1RvbWJzdG9uZXMnLCAnSG9sZCcpIH0KZnVuY3Rpb24gT3Blbi1PcEtleShbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgeyByZXR1cm4gKE9wZW4tSG9zdFJ1bktleSAnSHlwZXJWJyAkZm5fU3ViICRmbl9Xcml0ZSkgfQpmdW5jdGlvbiBUZXN0LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIE5ldy1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgTmV3LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YiB9CmZ1bmN0aW9uIFJlbW92ZS1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YiB9CmZ1bmN0aW9uIEdldC1PcFN1YktleU5hbWVzKFtzdHJpbmddJGZuX1N1YikgeyByZXR1cm4gKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBHZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KZnVuY3Rpb24gU2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSAkZm5fVGV4dCB9CmZ1bmN0aW9uIFJlYWQtT3BKc29uKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKFJlYWQtSG9zdFJ1bkpzb24gJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLU9wSm91cm5hbCBsZXRzIGl0IGdvLgpmdW5jdGlvbiBMb2NrLU9wSm91cm5hbCB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdIeXBlclYnKSB9CmZ1bmN0aW9uIFVubG9jay1PcEpvdXJuYWwoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CgojIC0tLS0gdGhlIGhvc3QgaG9sZCAoY29udHJhY3Qgc2VjdGlvbiAzKTogd3JpdHRlbiBiZWZvcmUgdGhlIGpvdXJuYWwgZW50cnksIHJlYWQgYnkgdGhlIGhvc3QncyBvd24gY2xvY2sgLS0tLQpmdW5jdGlvbiBOZXctSG9zdEhvbGRPYmplY3QoW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVm0sICRmbl9MaW1pdHMpIHsKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIHN0YXJ0ZWRBdCA9ICRmbl9ub3cKICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ub3cKICAgICAgICBzdGFsbGVkTGltaXRTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdzdGFsbGVkTGltaXRTZWNvbmRzJykgMjg4MDApCiAgICAgICAgY2VpbGluZ1NlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ2NlaWxpbmdTZWNvbmRzJykgNjA0ODAwKQogICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgIHZtID0gJGZuX1ZtCiAgICB9Cn0KZnVuY3Rpb24gV3JpdGUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0hvbGQpIHsKICAgIE5ldy1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKQogICAgU2V0LU9wVmFsdWUgKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0hvbGQgLUNvbXByZXNzKQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkKSB7IFJlbW92ZS1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKSB9CiMgTGl2ZSB3aGVuIGJvdGggYXJlIHRydWUgYnkgdGhlIGhvc3QncyBjbG9jazogdW5kZXIgdGhlIGNlaWxpbmcgc2luY2UgaXQgc3RhcnRlZCwgYW5kIG5vdCBzdGFsbGVkLiBBIGNsb2NrIHRoYXQgd2VudCBiYWNrIGlzIGxpdmUuCiMgQSB2YWx1ZSB0aGF0IGNhbm5vdCBiZSByZWFkIGlzIGxpdmUgdG9vOiBub3QgaG9sZGluZyBpcyB0aGUgb25lIG1pc3Rha2UgdGhhdCBtYXR0ZXJzLgpmdW5jdGlvbiBUZXN0LUhvbGRMaXZlKCRmbl9Ib2xkLCBbZGF0ZXRpbWVdJGZuX05vdykgewogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLnN0YXJ0ZWRBdAogICAgICAgICRmbl9sYXN0ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9zdGFydGVkIC1vciAkbnVsbCAtZXEgJGZuX2xhc3QpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICAkZm5fYWdlID0gKCRmbl9Ob3cgLSAkZm5fc3RhcnRlZCkuVG90YWxTZWNvbmRzCiAgICAgICAgJGZuX2lkbGUgPSAoJGZuX05vdyAtICRmbl9sYXN0KS5Ub3RhbFNlY29uZHMKICAgICAgICByZXR1cm4gKCRmbl9hZ2UgLWx0IFtkb3VibGVdJGZuX0hvbGQuY2VpbGluZ1NlY29uZHMgLWFuZCAkZm5faWRsZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5zdGFsbGVkTGltaXRTZWNvbmRzKQogICAgfSBjYXRjaCB7IHJldHVybiAkdHJ1ZSB9Cn0KIyBFdmVyeSBob2xkIG9uIHRoaXMgY29tcHV0ZXI6IHtvcElkLCBob2xkLCBsaXZlLCBoYXNFbnRyeX0uCmZ1bmN0aW9uIEdldC1Ib3N0SG9sZHMgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgICRmbl9ub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdIb2xkJykpIHsKICAgICAgICAkZm5faG9sZCA9ICRudWxsCiAgICAgICAgJGZuX2xpdmUgPSAkdHJ1ZQogICAgICAgIHRyeSB7ICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5faWQpICdob2xkJyB9IGNhdGNoIHsgJGZuX2hvbGQgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faG9sZCkgeyAkZm5fbGl2ZSA9IFRlc3QtSG9sZExpdmUgJGZuX2hvbGQgJGZuX25vdyB9CiAgICAgICAgJGZuX3Jvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9wSWQgPSAkZm5faWQ7IGhvbGQgPSAkZm5faG9sZDsgbGl2ZSA9ICRmbl9saXZlOyBoYXNFbnRyeSA9IChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5faWQpKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQpmdW5jdGlvbiBUZXN0LUhvc3RIb2xkIHsKICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LUhvc3RIb2xkcykpIHsgaWYgKCRmbl9oLmxpdmUpIHsgcmV0dXJuICR0cnVlIH0gfQogICAgcmV0dXJuICRmYWxzZQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2YgYSBob2xkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBTZXQtSG9zdEhvbGRGaWVsZHMoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0ZpZWxkcykgewogICAgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcKICAgIGlmICgkbnVsbCAtZXEgJGZuX2hvbGQpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgeyBTZXQtUHJvcCAkZm5faG9sZCAoW3N0cmluZ10kZm5faykgJGZuX0ZpZWxkc1skZm5fa10gfQogICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKfQoKIyAtLS0tIHRoZSBqb3VybmFsIGVudHJ5IChjb250cmFjdCBzZWN0aW9uIDEpIC0tLS0KZnVuY3Rpb24gUmVhZC1PcEVudHJ5KFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLU9wSnNvbiAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBXcml0ZXMgdGhlIGVudHJ5OiByZXZpc2lvbiBwbHVzIG9uZSwgdGhlIGJvb3QgdGltZSBhbmQgdGhlIHRpbWUgb2YgdGhlIHdyaXRlLCBmbHVzaGVkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBXcml0ZS1PcEVudHJ5KCRmbl9FKSB7CiAgICBTZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nIChbaW50XSRmbl9FLnJldmlzaW9uICsgMSkKICAgIFNldC1Qcm9wICRmbl9FICdib290VGltZScgKENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkpCiAgICBTZXQtUHJvcCAkZm5fRSAndXBkYXRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAkZm5fdGV4dCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRSAtQ29tcHJlc3MgLURlcHRoIDEyCiAgICBpZiAoJGZuX3RleHQuTGVuZ3RoIC1ndCAyNjIxNDQpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gaXMgdG9vIGxhcmdlLicgfQogICAgU2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJGZuX0Uub3BJZCkgJ2VudHJ5JyAkZm5fdGV4dAogICAgcmV0dXJuICRmbl9FCn0KZnVuY3Rpb24gTmV3LU9wU3RlcE9iamVjdChbaW50XSRmbl9JbmRleCwgJGZuX0RlZikgewogICAgJGZuX29uRmFpbCA9ICdpbnRlcnJ1cHQnCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ29uRmFpbCcpIC1lcSAnZW5kJykgeyAkZm5fb25GYWlsID0gJ2VuZCcgfQogICAgJGZuX3JvbGxiYWNrID0gJG51bGwKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSAtbmUgJycpIHsgJGZuX3JvbGxiYWNrID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGluZGV4ID0gJGZuX0luZGV4CiAgICAgICAgbmFtZSA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICduYW1lJykKICAgICAgICB0aXRsZSA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICd0aXRsZScpCiAgICAgICAgc3RhdGUgPSAncGVuZGluZycKICAgICAgICB3cml0aW5nID0gKChHZXQtRmllbGQgJGZuX0RlZiAnd3JpdGluZycpIC1lcSAkdHJ1ZSkKICAgICAgICBhdG9taWMgPSAoKEdldC1GaWVsZCAkZm5fRGVmICdhdG9taWMnKSAtZXEgJHRydWUpCiAgICAgICAgYXdhaXQgPSAoKEdldC1GaWVsZCAkZm5fRGVmICdhd2FpdCcpIC1lcSAkdHJ1ZSkKICAgICAgICBvbkZhaWwgPSAkZm5fb25GYWlsCiAgICAgICAgcm9sbGJhY2sgPSAkZm5fcm9sbGJhY2sKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgam9iS2luZCA9ICRudWxsCiAgICAgICAgc3RhcnRpbmdBdCA9ICRudWxsCiAgICAgICAgc3RhcnRlZEF0ID0gJG51bGwKICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICBwZXJjZW50ID0gMAogICAgICAgIHByb2dyZXNzID0gJG51bGwKICAgICAgICBqb2IgPSAkbnVsbAogICAgICAgIHdvcmsgPSAkbnVsbAogICAgICAgIGF0dGVtcHQgPSAxCiAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgIG91dHB1dHMgPSBAKCkKICAgIH0KfQojIENyZWF0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5IGZvciBvbmUgb3BlcmF0aW9uLCB1bmRlciB0aGUgam91cm5hbCBtdXRleC4ge2NyZWF0ZWQsIGVudHJ5fTogY3JlYXRlZCBpcyBmYWxzZSB3aGVuIHRoZQojIG9wZXJhdGlvbiBJRCBpcyBhbHJlYWR5IHRoZXJlIChhbiBlbnRyeSBvciBhIHRvbWJzdG9uZSksIGFuZCBub3RoaW5nIGlzIGNoYW5nZWQgdGhlbi4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZgojIHtuYW1lLCB0aXRsZSwgd3JpdGluZywgYXRvbWljLCBvbkZhaWwsIHJvbGxiYWNrfTsgJGZuX0xpbWl0cyBpcyB0aGUgc2VydmVyJ3MgX2hvbGQgKHtzdGFsbGVkTGltaXRTZWNvbmRzLCBjZWlsaW5nU2Vjb25kc30pIG9yICRudWxsLgpmdW5jdGlvbiBOZXctT3BKb3VybmFsKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX0FjdGlvbiwgW3N0cmluZ10kZm5fVm1JZCwgW3N0cmluZ10kZm5fVm1OYW1lLCBbc3RyaW5nW11dJGZuX1BhcnRzLCAkZm5fUGFyYW1zLCAkZm5fU3RlcHMsIFtzdHJpbmddJGZuX1N0ZXBzU2hhLCBbc3RyaW5nXSRmbl9SdW5TaGEsICRmbl9MaW1pdHMsIFtzdHJpbmddJGZuX1NhZmVUZXh0KSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgICAgICBpZiAoKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKSkgLW9yIChUZXN0LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGZuX09wSWQpKSkgewogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkZmFsc2U7IGVudHJ5ID0gKFJlYWQtT3BFbnRyeSAkZm5fT3BJZCkgfQogICAgICAgIH0KICAgICAgICAkZm5faG9sZCA9IE5ldy1Ib3N0SG9sZE9iamVjdCAkZm5fS2luZCAkZm5fVm1OYW1lICRmbl9MaW1pdHMKICAgICAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAogICAgICAgICRmbl9saXN0ID0gQCgpCiAgICAgICAgJGZuX2kgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fU3RlcHMpKSB7ICRmbl9saXN0ICs9IChOZXctT3BTdGVwT2JqZWN0ICRmbl9pICRmbl9kKTsgJGZuX2krKyB9CiAgICAgICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICAgICAgJGZuX2UgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIHJ1bm5lckpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBvcElkID0gJGZuX09wSWQKICAgICAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgICAgIGFjdGlvbiA9ICRmbl9BY3Rpb24KICAgICAgICAgICAgdm1JZCA9ICQoaWYgKCRmbl9WbUlkIC1lcSAnJykgeyAkbnVsbCB9IGVsc2UgeyAkZm5fVm1JZCB9KQogICAgICAgICAgICB2bU5hbWUgPSAkKGlmICgkZm5fVm1OYW1lIC1lcSAnJykgeyAkbnVsbCB9IGVsc2UgeyAkZm5fVm1OYW1lIH0pCiAgICAgICAgICAgIGhvc3ROYW1lID0gW0Vudmlyb25tZW50XTo6TWFjaGluZU5hbWUKICAgICAgICAgICAgcGFydHMgPSBAKCRmbl9QYXJ0cykKICAgICAgICAgICAgcGFyYW1zID0gJGZuX1BhcmFtcwogICAgICAgICAgICBzdGF0ZSA9ICdzdGFydGluZycKICAgICAgICAgICAgZGlyZWN0aW9uID0gJ2ZvcndhcmQnCiAgICAgICAgICAgIHNhZmVTdGF0ZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gKCRmbl9LaW5kICsgJy5zdGFydCcpOyB0ZXh0ID0gJGZuX1NhZmVUZXh0IH0KICAgICAgICAgICAgZXBvY2ggPSAxCiAgICAgICAgICAgIHJldmlzaW9uID0gMAogICAgICAgICAgICBib290VGltZSA9ICRudWxsCiAgICAgICAgICAgIHN0ZXBzU2hhID0gJGZuX1N0ZXBzU2hhCiAgICAgICAgICAgIGh2cnVuU2hhID0gJGZuX1J1blNoYQogICAgICAgICAgICBjcmVhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGFja0F0ID0gJG51bGwKICAgICAgICAgICAgc3RhcnRlZEF0ID0gJG51bGwKICAgICAgICAgICAgdXBkYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ob2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgICAgICBwZXJjZW50ID0gMAogICAgICAgICAgICBzdGVwcyA9IEAoJGZuX2xpc3QpCiAgICAgICAgICAgIG91dHB1dHMgPSBAKCkKICAgICAgICAgICAgY2xvc2VkQnkgPSAkbnVsbAogICAgICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgICAgIHJ1bm5lciA9ICRudWxsCiAgICAgICAgfQogICAgICAgIE5ldy1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9lCiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJHRydWU7IGVudHJ5ID0gKFJlYWQtT3BFbnRyeSAkZm5fT3BJZCkgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2Ygb25lIHN0ZXAgKGEgaGFzaHRhYmxlIG9mIG5hbWUgYW5kIHZhbHVlKS4gQSBjaGFuZ2Ugb2YgcGVyY2VudCwgcHJvZ3Jlc3Mgb3Igc3RhdGUgaXMgcHJvZ3Jlc3M6IHRoZSBlbnRyeSdzIGxhc3QKIyBwcm9ncmVzcyB0aW1lIG1vdmVzLCBhbmQgdGhlIGNhbGxlciB0aGVuIG1vdmVzIHRoZSBob2xkJ3MgKFNhdmUtT3BFbnRyeSBkb2VzIGJvdGgpLgpmdW5jdGlvbiBTZXQtT3BTdGVwKCRmbl9FLCBbaW50XSRmbl9JbmRleCwgJGZuX0ZpZWxkcykgewogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fSW5kZXhdCiAgICAkZm5fcHJvZ3Jlc3MgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgewogICAgICAgICRmbl9uYW1lID0gW3N0cmluZ10kZm5fawogICAgICAgICMgQSBqb2IncyBvd24gcGVyY2VudGFnZSBjYW4gZmFsbCBiZXR3ZWVuIHR3byByZWFkcyAoMjAsIDc2LCA0MCB3YXMgc2VlbiBvbiBhIHNhdmUpOyBhIHN0ZXAncyBuZXZlciBkb2VzIHdoaWxlIGl0IHJ1bnMuIEEgY2hhbmdlCiAgICAgICAgIyB0aGF0IGFsc28gc2V0cyB0aGUgc3RlcCdzIHN0YXRlIChhIHN0YXJ0LCBhIHJlc3RhcnQgb2YgdGhlIHN0ZXApIG1heSBzZXQgYW55IHZhbHVlLgogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1hbmQgQCgkZm5fRmllbGRzLktleXMpIC1ub3Rjb250YWlucyAnc3RhdGUnKSB7CiAgICAgICAgICAgICRmbl9vbGQgPSBHZXQtUHJvcCAkZm5fcyAncGVyY2VudCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fb2xkIC1hbmQgW2ludF0kZm5fRmllbGRzWyRmbl9rXSAtbHQgW2ludF0kZm5fb2xkKSB7IGNvbnRpbnVlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLW9yICRmbl9uYW1lIC1lcSAncHJvZ3Jlc3MnIC1vciAkZm5fbmFtZSAtZXEgJ3N0YXRlJykgewogICAgICAgICAgICBpZiAoKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAoR2V0LVByb3AgJGZuX3MgJGZuX25hbWUpIC1Db21wcmVzcyAtRGVwdGggNCkgLW5lIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0ZpZWxkc1skZm5fa10gLUNvbXByZXNzIC1EZXB0aCA0KSkgeyAkZm5fcHJvZ3Jlc3MgPSAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9zICRmbl9uYW1lICRmbl9GaWVsZHNbJGZuX2tdCiAgICB9CiAgICBpZiAoJGZuX3Byb2dyZXNzKSB7IFNldC1Qcm9wICRmbl9FICdsYXN0UHJvZ3Jlc3NBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICByZXR1cm4gJGZuX3Byb2dyZXNzCn0KIyBBbiBvdXRwdXQgaXMgd3JpdHRlbiBiZWZvcmUgdGhlIHN0ZXAgdGhhdCBtYWtlcyBpdCBydW5zIChzdGF0ZSBwbGFubmVkKSBhbmQgc2V0IHRvIGV4aXN0cyBvbmNlIHRoZSBlZmZlY3QgaXMgc2Vlbi4KZnVuY3Rpb24gQWRkLU9wT3V0cHV0KCRmbl9FLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WYWx1ZSwgW2ludF0kZm5fU3RlcCwgW2Jvb2xdJGZuX0NhbmRpZGF0ZSwgJGZuX1NpemUpIHsKICAgICRmbl9pbmRleCA9IEAoJGZuX0Uub3V0cHV0cykuQ291bnQKICAgICRmbl9vID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGluZGV4ID0gJGZuX2luZGV4OyBraW5kID0gJGZuX0tpbmQ7IHZhbHVlID0gJGZuX1ZhbHVlOyBzdGVwID0gJGZuX1N0ZXA7IHN0YXRlID0gJ3BsYW5uZWQnOyBsZWZ0b3ZlckNhbmRpZGF0ZSA9ICRmbl9DYW5kaWRhdGU7IHNpemUgPSAkZm5fU2l6ZSB9CiAgICBTZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycgQChAKCRmbl9FLm91dHB1dHMpICsgJGZuX28pCiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9TdGVwXQogICAgU2V0LVByb3AgJGZuX3MgJ291dHB1dHMnIEAoQCgkZm5fcy5vdXRwdXRzKSArICRmbl9pbmRleCkKICAgIHJldHVybiAkZm5faW5kZXgKfQojIFdyaXRlcyB0aGUgZW50cnkgdW5kZXIgdGhlIG11dGV4IGFuZCwgd2hlbiBwcm9ncmVzcyB3YXMgbWFkZSwgbW92ZXMgdGhlIGhvbGQncyBwcm9ncmVzcyB0aW1lIHRvIHRoZSBlbnRyeSdzLiBSZXR1cm5zIHRoZSBlbnRyeS4KZnVuY3Rpb24gU2F2ZS1PcEVudHJ5KCRmbl9FLCBbYm9vbF0kZm5fUHJvZ3Jlc3MpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fRQogICAgICAgIGlmICgkZm5fUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJGZuX0Uub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kZm5fRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJGZuX0UubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX0UKfQojIC0tLS0gdGhlIGZvbGRlcnMgYSBtYWNoaW5lIGxlYXZlcyBlbXB0eSAob25seSBSZW1vdmUtRm9sZGVySWZFbXB0eSByZW1vdmVzIG9uZSwgYW5kIGl0IG5ldmVyIHRha2VzIGEgZm9sZGVyIHRoYXQgaG9sZHMgYW55dGhpbmcpIC0tLS0KIyBUaGUgZm9sZGVycyBIeXBlci1WIG1ha2VzIGluc2lkZSBhIG1hY2hpbmUncyBmb2xkZXIuIEEgbW92ZSBsZWF2ZXMgIlVuZG9Mb2cgQ29uZmlndXJhdGlvbiIgYmVoaW5kLCBlbXB0eS4KZnVuY3Rpb24gR2V0LVZtU3ViRm9sZGVyTmFtZXMgeyByZXR1cm4gQCgnVmlydHVhbCBNYWNoaW5lcycsICdTbmFwc2hvdHMnLCAnVmlydHVhbCBIYXJkIERpc2tzJywgJ1VuZG9Mb2cgQ29uZmlndXJhdGlvbicsICdQbGFubmVkIFZpcnR1YWwgTWFjaGluZXMnKSB9CgojIEEgZm9sZGVyIGdvZXMgb25seSB3aGVuIGl0IGlzIGVtcHR5LCBpcyBub3QgYSBkcml2ZSByb290IG9yIGEgZGVmYXVsdCBmb2xkZXIgb2YgdGhlIGhvc3QsIGFuZCBwYXNzZXMgdGhlIHBhdGggcnVsZXMuCmZ1bmN0aW9uIFJlbW92ZS1FbXB0eUZvbGRlcihbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgJGZuX0ZvbGRlci5UcmltRW5kKCdcJykuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX0RlZmF1bHRzKSB7IGlmICgkZm5fZCAtYW5kICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkVxdWFscygkZm5fZC5UcmltRW5kKCdcJyksICdPcmRpbmFsSWdub3JlQ2FzZScpKSB7IHJldHVybiAkZmFsc2UgfSB9CiAgICByZXR1cm4gKFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9Gb2xkZXIpCn0KCiMgQSBmb2xkZXIgYW5kIHRoZSBmb2xkZXJzIGluIGl0LCBkZWVwZXN0IGZpcnN0LCBlYWNoIG9ubHkgd2hlbiBpdCBob2xkcyBub3RoaW5nLiBOZXZlciB0aHJvdWdoIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUVtcHR5VHJlZShbc3RyaW5nXSRmbl9Gb2xkZXIsIFtpbnRdJGZuX0RlcHRoKSB7CiAgICBpZiAoJGZuX0RlcHRoIC1ndCA0IC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikgLW9yIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fRm9sZGVyKSkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRm9sZGVyKSkgeyBSZW1vdmUtRW1wdHlUcmVlICRmbl9kICgkZm5fRGVwdGggKyAxKSB9CiAgICBbdm9pZF0oUmVtb3ZlLUZvbGRlcklmRW1wdHkgJGZuX0ZvbGRlcikKfQoKIyBUaGUgZm9sZGVycyB0aGlzIGhvc3QncyByZWNvcmRzLCBhbmQgdGhlIHRvbWJzdG9uZXMgb2YgaXRzIG9sZCBvbmVzLCBrbm93IGFzIHRoaXMgdmlydHVhbCBtYWNoaW5lJ3Mgb3duIChHZXQtT3BGb2xkZXJzKS4KZnVuY3Rpb24gR2V0LVZtS25vd25Gb2xkZXJzKFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9pZCB9IGNhdGNoIHsgJGZuX2UgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kIChbc3RyaW5nXSRmbl9lLnZtSWQgLWVxICRmbl9WbUlkIC1vciAoR2V0LUltcG9ydGVkVm1JZCAkZm5fZSkgLWVxICRmbl9WbUlkKSkgeyAkZm5fZm91bmQgKz0gQChHZXQtT3BGb2xkZXJzICRmbl9lKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVG9tYnN0b25lcycpKSB7CiAgICAgICAgJGZuX3QgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl90ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkZm5faWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkZm5fdCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl90IC1hbmQgKFtzdHJpbmddKEdldC1Qcm9wICRmbl90ICd2bUlkJykgLWVxICRmbl9WbUlkIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkZm5fdCAnaW1wb3J0ZWRWbUlkJykgLWVxICRmbl9WbUlkKSkgeyAkZm5fZm91bmQgKz0gQChHZXQtUHJvcCAkZm5fdCAnZm9sZGVycycpIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9mb3VuZCB8IFdoZXJlLU9iamVjdCB7ICRudWxsIC1uZSAkXyB9KQp9CgojIFdoZXRoZXIgYW4gZW1wdHkgZm9sZGVyIHRoZSBtYWNoaW5lJ3MgZmlsZXMgd2VyZSBpbiBtYXkgZ286IG9ubHkgb25lIEVhc3lSTU0gbWFkZSBmb3IgaXQgKGEgbW92ZSdzIG5ldyBmb2xkZXIpIG9yIG9uZSB3aXRoCiMgdGhlIG1hY2hpbmUncyBuYW1lLCBhbmQgbmV2ZXIgYSBkcml2ZSByb290LCBhIGRlZmF1bHQgZm9sZGVyIG9mIHRoZSBob3N0IG9yIGEgZm9sZGVyIGFib3ZlIG9uZS4gQSBmb2xkZXIgc29tZW9uZSBjaG9zZQojIHRoYXQgaGVsZCB0aGlzIG1hY2hpbmUncyBmaWxlcyBhbmQgbm93IGhvbGRzIG5vdGhpbmcgc3RheXM6IGl0IG1heSBiZSB3aGVyZSBvdGhlcnMgZ28gbmV4dC4KZnVuY3Rpb24gVGVzdC1WbU93bkZvbGRlcihbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW2Jvb2xdJGZuX01hZGUsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgICRmbl9kaXIgPSAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKQogICAgaWYgKCRmbl9kaXIuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX0RlZmF1bHRzKSB7IGlmICgkZm5fZCAtYW5kICgkZm5fZC5UcmltRW5kKCdcJykgKyAnXCcpLlN0YXJ0c1dpdGgoJGZuX2RpciArICdcJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICRmYWxzZSB9IH0KICAgIHJldHVybiAoJGZuX01hZGUgLW9yICgkZm5fVm1OYW1lIC1uZSAnJyAtYW5kIFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAkZm5fVm1OYW1lKSkKfQoKIyBSZW1vdmVzIHRoZSBmb2xkZXJzIG9mIGEgbWFjaGluZSB0aGF0IGFyZSBsZWZ0IGVtcHR5IG9uY2UgaXQsIG9yIGl0cyBmaWxlcywgYXJlIGdvbmUuIFR3byBraW5kcywgYm90aCB0aGUgbWFjaGluZSdzIG93bjoKIyAgICogdGhlIGZvbGRlcnMgbmFtZWQgYnkgaXRzIElEIHRoYXQgSHlwZXItViBtYWtlcyAoYSByZXBsaWNhJ3MgIkh5cGVyLVYgUmVwbGljYVxWaXJ0dWFsIGhhcmQgZGlza3NcPElEPiIgYW5kIGl0cyBsaWtlKSwKIyAgICAgYmVsb3cgdGhlIG1hY2hpbmUncyBvd24gZm9sZGVycywgdGhlIGhvc3QncyBkZWZhdWx0IGZvbGRlcnMgYW5kIHRoZSBmb2xkZXJzIGl0cyBmaWxlcyB3ZXJlIGluOwojICAgKiB0aGUgZm9sZGVycyBpdHMgZmlsZXMgd2VyZSBpbjogb25lIGEgbW92ZSBtYWRlIG9yIGEgcmVjb3JkIG5hbWVzLCBvciBvbmUgd2l0aCB0aGUgbWFjaGluZSdzIG5hbWUuCiMgJGZuX0ZpbGVzIGFyZSBmaWxlcyBvZiB0aGUgbWFjaGluZSB0aGF0IHdlcmUgZGVsZXRlZCBvciBsZWZ0IGJlaGluZCwgJGZuX1Jvb3RzIGl0cyBmb2xkZXJzIGFzIEh5cGVyLVYgaGFkIHRoZW0uCmZ1bmN0aW9uIFJlbW92ZS1WbUVtcHR5Rm9sZGVycyhbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmddJGZuX1ZtSWQsICRmbl9GaWxlcywgW3N0cmluZ1tdXSRmbl9Sb290cywgW3N0cmluZ1tdXSRmbl9EZWZhdWx0cykgewogICAgJGZuX2J5SWQgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIGlmICgkZm5fVm1JZCAtbmUgJycpIHsKICAgICAgICAjIEEgZm9sZGVyIG5hbWVkIGJ5IHRoZSBJRCBzaXRzIGluIG9uZSBvZiB0aG9zZSBIeXBlci1WIG1ha2VzOiB0aGUgb25lIGFib3ZlIHRoYXQgaXMgd2hlcmUgaXRzIG90aGVycyBhcmUuCiAgICAgICAgJGZuX2Jhc2VzID0gQChAKCRmbl9Sb290cykgKyBAKCRmbl9EZWZhdWx0cykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2F0IGluIEAoQCgkZm5fUm9vdHMpICsgQCgkZm5fRmlsZXMgfCBXaGVyZS1PYmplY3QgeyAkXyB9IHwgRm9yRWFjaC1PYmplY3QgeyBbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKFtzdHJpbmddJF8pIH0pIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSkpIHsKICAgICAgICAgICAgJGZuX2RpciA9IChbc3RyaW5nXSRmbl9hdCkuVHJpbUVuZCgnXCcpCiAgICAgICAgICAgIGlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtbmUgJGZuX1ZtSWQpIHsgY29udGludWUgfQogICAgICAgICAgICBbdm9pZF0kZm5fYnlJZC5BZGQoJGZuX2RpcikKICAgICAgICAgICAgJGZuX2Jhc2VzICs9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX2RpcikpCiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9iYXNlIGluIEAoJGZuX2Jhc2VzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSB8IFNlbGVjdC1PYmplY3QgLVVuaXF1ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Jvb3QgaW4gQCgkZm5fYmFzZSwgKEpvaW4tUGF0aCAkZm5fYmFzZSAnSHlwZXItViBSZXBsaWNhJykpKSB7CiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5fc3ViIGluIChHZXQtVm1TdWJGb2xkZXJOYW1lcykpIHsgW3ZvaWRdJGZuX2J5SWQuQWRkKChKb2luLVBhdGggKEpvaW4tUGF0aCAkZm5fcm9vdCAkZm5fc3ViKSAkZm5fVm1JZCkpIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9mb3VuZCA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQChHZXQtVm1Lbm93bkZvbGRlcnMgJGZuX1ZtSWQpKSB7CiAgICAgICAgJGZuX2RpciA9IChbc3RyaW5nXSRmbl9rLnBhdGgpLlRyaW1FbmQoJ1wnKQogICAgICAgIGlmICgkZm5fZGlyIC1uZSAnJykgeyAkZm5fZm91bmRbJGZuX2Rpcl0gPSAoJGZuX2ZvdW5kWyRmbl9kaXJdIC1lcSAkdHJ1ZSAtb3IgJGZuX2subWFkZSAtZXEgJHRydWUpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZpbGVzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSkpIHsKICAgICAgICAkZm5fZGlyID0gW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKFtzdHJpbmddJGZuX2YpCiAgICAgICAgaWYgKCRmbl9WbUlkIC1uZSAnJyAtYW5kIFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAkZm5fVm1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAnVmlydHVhbCBIYXJkIERpc2tzJykgeyAkZm5fZGlyID0gW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9kaXIpIH0KICAgICAgICBpZiAoJGZuX1ZtTmFtZSAtbmUgJycgLWFuZCAkZm5fZGlyIC1uZSAnJyAtYW5kIFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAkZm5fVm1OYW1lIC1hbmQgLW5vdCAkZm5fZm91bmQuQ29udGFpbnNLZXkoJGZuX2RpcikpIHsgJGZuX2ZvdW5kWyRmbl9kaXJdID0gJGZhbHNlIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9kaXIgaW4gJGZuX2J5SWQpIHsgUmVtb3ZlLUVtcHR5VHJlZSAkZm5fZGlyIDAgfQogICAgZm9yZWFjaCAoJGZuX2RpciBpbiBAKCRmbl9mb3VuZC5LZXlzIHwgU29ydC1PYmplY3QgLVByb3BlcnR5IExlbmd0aCAtRGVzY2VuZGluZykpIHsKICAgICAgICBpZiAoLW5vdCAoVGVzdC1WbU93bkZvbGRlciAkZm5fZGlyICRmbl9WbU5hbWUgJGZuX2ZvdW5kWyRmbl9kaXJdICRmbl9EZWZhdWx0cykpIHsgY29udGludWUgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zdWIgaW4gKEdldC1WbVN1YkZvbGRlck5hbWVzKSkgeyBbdm9pZF0oUmVtb3ZlLUVtcHR5Rm9sZGVyIChKb2luLVBhdGggJGZuX2RpciAkZm5fc3ViKSAkZm5fRGVmYXVsdHMpIH0KICAgICAgICBbdm9pZF0oUmVtb3ZlLUVtcHR5Rm9sZGVyICRmbl9kaXIgJGZuX0RlZmF1bHRzKQogICAgfQp9CgojIFRoZSBmb2xkZXJzIGEgcmVjb3JkIGtub3dzIGFzIGl0cyB2aXJ0dWFsIG1hY2hpbmUncyBvd246IG9uZSBpdCBtYWRlIGZvciB0aGUgbWFjaGluZSdzIGZpbGVzIChtYWRlKSwgYW5kIHRoZSBvbmVzIHRoZQojIG1hY2hpbmUgd2FzIG1vdmVkIG9yIGNvcGllZCBmcm9tIG9yIHRvLgpmdW5jdGlvbiBHZXQtT3BGb2xkZXJzKCRmbl9FKSB7CiAgICAkZm5fZm91bmQgPSBAKCkKICAgICRmbl9tb3ZlcyA9IEAoJ3N0b3JhZ2VfbW92ZScsICdtaWdyYXRlX3NlbmQnLCAnbWlncmF0ZV9yZWNlaXZlJywgJ2ltcG9ydF9jb3B5JykKICAgIGZvcmVhY2ggKCRmbl9vIGluIEAoR2V0LVByb3AgJGZuX0UgJ291dHB1dHMnKSkgewogICAgICAgICRmbl9rID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX28gJ2tpbmQnKQogICAgICAgICMgQSBmb2xkZXIgbWFkZSBvbiBhIHNoYXJlIGlzIG5vdCBhIGZvbGRlciBvZiB0aGlzIGNvbXB1dGVyOiBubyBsYXRlciBjbGVhbi11cCBoZXJlIGdvZXMgdG8gaXQuCiAgICAgICAgaWYgKCRmbl9rIC1lcSAnbWFkZUZvbGRlcicpIHsgaWYgKC1ub3QgKFtzdHJpbmddJGZuX28udmFsdWUpLlN0YXJ0c1dpdGgoJ1xcJykpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICR0cnVlIH0gfSB9CiAgICAgICAgZWxzZWlmICgkZm5fayAtZXEgJ2ZvbGRlcicgLWFuZCAkZm5fbW92ZXMgLWNvbnRhaW5zIFtzdHJpbmddJGZuX0Uua2luZCkgeyAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBhdGggPSBbc3RyaW5nXSRmbl9vLnZhbHVlOyBtYWRlID0gJGZhbHNlIH0gfQogICAgfQogICAgcmV0dXJuICRmbl9mb3VuZAp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgJGZuX3QgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICBvcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAgICAga2luZCA9IFtzdHJpbmddJGZuX0Uua2luZAogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddJGZuX0UuYWN0aW9uCiAgICAgICAgdm1JZCA9ICRmbl9FLnZtSWQKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddJGZuX0Uuc3RhdGUKICAgICAgICBlbmRlZEF0ID0gJGZuX0UuZW5kZWRBdAogICAgICAgIGVwb2NoID0gW2ludF0kZm5fRS5lcG9jaAogICAgICAgIHRvbWJzdG9uZWRBdCA9IChHZXQtTm93VGV4dCkKICAgICAgICBmb2xkZXJzID0gQChHZXQtT3BGb2xkZXJzICRmbl9FKQogICAgfQogICAgIyBBbiBpbXBvcnQga2VlcHMgdGhlIElEIG9mIHRoZSBtYWNoaW5lIGl0IHJlZ2lzdGVyZWQsIGFuZCB3aGF0IGl0IGNvcGllZCB1bmRlciBhbm90aGVyIElELCBzbyBib3RoIGFyZSBrbm93biBhZnRlciB0aGUgcmVjb3JkIGdvZXMuCiAgICAkZm5faWQgPSBHZXQtSW1wb3J0ZWRWbUlkICRmbl9FCiAgICBpZiAoJGZuX2lkIC1uZSAnJykgeyBTZXQtUHJvcCAkZm5fdCAnaW1wb3J0ZWRWbUlkJyAkZm5faWQgfQogICAgJGZuX2NvcHkgPSBHZXQtSW1wb3J0ZWRDb3B5ICRmbl9FCiAgICBpZiAoJG51bGwgLW5lICRmbl9jb3B5IC1hbmQgW3N0cmluZ10kZm5fRS5zdGF0ZSAtZXEgJ3N1Y2NlZWRlZCcpIHsgU2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkJyAkZm5fY29weSB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyAtLS0tIGEgZm9sZGVyIGEgcmVxdWVzdCBhc2tzIHRvIGhhdmUgbWFkZSAoY3JlYXRlRm9sZGVyKTogb25seSB0aGUgbGV2ZWxzIHRoYXQgYXJlIG1pc3NpbmcsIG5ldmVyIGluIGEgc3lzdGVtIGZvbGRlciBvciB0aHJvdWdoIGEgbGluayAtLS0tCiMgV2h5IGEgZm9sZGVyIG9mIHRoaXMgY29tcHV0ZXIgbWF5IG5vdCBiZSBtYWRlICgnJyB3aGVuIGl0IG1heSkuCmZ1bmN0aW9uIEdldC1OZXdGb2xkZXJSZWFzb24oW3N0cmluZ10kZm5fUGF0aCkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtZ3QgMjQ4IC1vciAkZm5fUGF0aCAtbm90bWF0Y2ggJ15bQS1aYS16XTpcXCcpIHsgcmV0dXJuICdBIG5ldyBmb2xkZXIgbXVzdCBiZSBvbiBhIGRpc2sgb2YgdGhpcyBjb21wdXRlciwgYXMgRDpcRXhwb3J0cywgYW5kIG5vdCBsb25nZXIgdGhhbiAyNDggY2hhcmFjdGVycy4nIH0KICAgIGlmICgkZm5fUGF0aC5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnKSkgLWdlIDAgLW9yICRmbl9QYXRoLkluZGV4T2YoJzonLCAyKSAtZ2UgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fUGF0aC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgIGlmICgkZm5fc2VnLkVuZHNXaXRoKCcuJykgLW9yICRmbl9zZWcuRW5kc1dpdGgoJyAnKSkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIHBhcnQgdGhhdCBpcyBub3QgYSBwbGFpbiBuYW1lLicgfQogICAgfQogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAnQSBkcml2ZSByb290IGlzIG5vdCBtYWRlLicgfQogICAgJGZuX2RyaXZlID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICAkZm5fYmxvY2tlZCA9IEAoKCRmbl9kcml2ZSArICdXaW5kb3dzJyksICgkZm5fZHJpdmUgKyAnUHJvZ3JhbSBGaWxlcycpLCAoJGZuX2RyaXZlICsgJ1Byb2dyYW0gRmlsZXMgKHg4NiknKSwgKCRmbl9kcml2ZSArICdQcm9ncmFtRGF0YScpKQogICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnV2luZG93cycsICdQcm9ncmFtRmlsZXMnLCAnUHJvZ3JhbUZpbGVzWDg2JywgJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpKSB7ICRmbl9ibG9ja2VkICs9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJGZuX24pIH0KICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSkgeyByZXR1cm4gJ0EgZm9sZGVyIGlzIG5vdCBtYWRlIGluIFdpbmRvd3MsIFByb2dyYW0gRmlsZXMgb3IgUHJvZ3JhbURhdGEuJyB9CiAgICB9CiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX2Z1bGwpIHsgcmV0dXJuICdUaGUgcGF0aCBnb2VzIHRocm91Z2ggYSBsaW5rIChhIHJlcGFyc2UgcG9pbnQpLCB3aGljaCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIGxldmVscyBvZiBhIGZvbGRlciB0aGF0IGFyZSBub3QgdGhlcmUsIHRoZSBoaWdoZXN0IGZpcnN0LiBBIGxldmVsIHRoYXQgaXMgYSBmaWxlIHJlZnVzZXMuCmZ1bmN0aW9uIEdldC1NaXNzaW5nTGV2ZWxzKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93YWxrID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpCiAgICAkZm5fbWlzc2luZyA9IEAoKQogICAgd2hpbGUgKC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX3dhbGspIC1hbmQgJGZuX3dhbGsuTGVuZ3RoIC1ndCAyIC1hbmQgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtUGF0aFR5cGUgQ29udGFpbmVyKSkgewogICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl93YWxrKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnQSBmaWxlIGhhcyB0aGUgbmFtZSBvZiBvbmUgb2YgdGhlIGZvbGRlcnMsIHNvIGl0IGNhbm5vdCBiZSBtYWRlLicgfQogICAgICAgICRmbl9taXNzaW5nID0gQCgkZm5fd2FsaykgKyAkZm5fbWlzc2luZwogICAgICAgICRmbl93YWxrID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fd2FsaykKICAgIH0KICAgIHJldHVybiAkZm5fbWlzc2luZwp9CiMgV2hhdCBhIHNjcmlwdCBhc2tzIGJlZm9yZSBpdCBzdGFydHM6IGEgbWlzc2luZyBmb2xkZXIgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgbWFkZS4gTm90aGluZyBpcyBtYWRlIGhlcmUuCmZ1bmN0aW9uIEFzc2VydC1OZXdGb2xkZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1OZXdGb2xkZXJSZWFzb24gJGZuX1BhdGgKICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJGZuX3doeSB9CiAgICAkbnVsbCA9IEAoR2V0LU1pc3NpbmdMZXZlbHMgJGZuX1BhdGgpCn0KIyBNYWtlcyBhIHJlcXVlc3RlZCBmb2xkZXIgbGV2ZWwgYnkgbGV2ZWwuIEV2ZXJ5IGxldmVsIGlzIHdyaXR0ZW4gZG93biAobWFkZUZvbGRlcikgYmVmb3JlIGl0IGlzIG1hZGUsIHNvIHRoYXQgYSBSb2xsIGJhY2sgYW5kIGEgbGF0ZXIKIyBjbGVhbi11cCBjYW4gdGFrZSBpdCBhd2F5IGFnYWluIHdoaWxlIGl0IGlzIGVtcHR5LiBBIHNoYXJlJ3MgZm9sZGVyIGlzIGNoZWNrZWQgYnkgaXRzIGNhbGxlciwgd2hpY2ggb3BlbmVkIHRoZSBzaGFyZS4KZnVuY3Rpb24gTmV3LVJlcXVlc3RlZEZvbGRlcigkZm5fRSwgW3N0cmluZ10kZm5fUGF0aCwgW2ludF0kZm5fU3RlcCkgewogICAgJGZuX2xvY2FsID0gLW5vdCAkZm5fUGF0aC5TdGFydHNXaXRoKCdcXCcpCiAgICBpZiAoJGZuX2xvY2FsKSB7ICRmbl93aHkgPSBHZXQtTmV3Rm9sZGVyUmVhc29uICRmbl9QYXRoOyBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfSB9CiAgICAkZm5fbGV2ZWxzID0gQChHZXQtTWlzc2luZ0xldmVscyAkZm5fUGF0aCkKICAgIGlmICgkZm5fbGV2ZWxzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fbGV2ZWwgaW4gJGZuX2xldmVscykgewogICAgICAgIGlmIChAKCRmbl9FLm91dHB1dHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLmtpbmQgLWVxICdtYWRlRm9sZGVyJyAtYW5kIFtzdHJpbmddJF8udmFsdWUgLWVxICRmbl9sZXZlbCAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdnb25lJyB9KS5Db3VudCAtZXEgMCkgeyAkbnVsbCA9IEFkZC1PcE91dHB1dCAkZm5fRSAnbWFkZUZvbGRlcicgJGZuX2xldmVsICRmbl9TdGVwICRmYWxzZSAkbnVsbCB9CiAgICB9CiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkZm5fRSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9sZXZlbCBpbiAkZm5fbGV2ZWxzKSB7CiAgICAgICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fbGV2ZWwpCiAgICAgICAgaWYgKCRmbl9sb2NhbCAtYW5kIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fbGV2ZWwpKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9Cn0KIyBUaGUgZm9sZGVycyBhbiBvcGVyYXRpb24gbWFkZSBnbyB3aGVuIGl0IGRpZCBub3Qgc3VjY2VlZCwgZWFjaCBvbmx5IHdoaWxlIGl0IGhvbGRzIG5vdGhpbmcsIGRlZXBlc3QgZmlyc3QuCmZ1bmN0aW9uIFJlbW92ZS1NYWRlRm9sZGVycygkZm5fRSkgewogICAgJGZuX21hZGUgPSBAKEAoJGZuX0Uub3V0cHV0cykgfCBXaGVyZS1PYmplY3QgeyAkbnVsbCAtbmUgJF8gLWFuZCBbc3RyaW5nXSRfLmtpbmQgLWVxICdtYWRlRm9sZGVyJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdnb25lJyB9KQogICAgZm9yZWFjaCAoJGZuX28gaW4gQCgkZm5fbWFkZSB8IFNvcnQtT2JqZWN0IC1Qcm9wZXJ0eSB7IChbc3RyaW5nXSRfLnZhbHVlKS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsKICAgICAgICAkZm5fZGlyID0gW3N0cmluZ10kZm5fby52YWx1ZQogICAgICAgIGlmICgkZm5fZGlyLlN0YXJ0c1dpdGgoJ1xcJykpIHsKICAgICAgICAgICAgIyBBIHNoYXJlJ3MgZm9sZGVyIGlzIHRha2VuIGF3YXkgYnkgdGhlIHRyYW5zZmVyIHBhY2thZ2UsIHdob3NlIHN0ZXBzIGZpbGUgaXMgbG9hZGVkIGZvciB0aGUgb3BlcmF0aW9ucyB0aGF0IG1ha2Ugb25lLgogICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSBSZW1vdmUtVHhFbXB0eUZvbGRlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgUmVtb3ZlLVR4RW1wdHlGb2xkZXIgJGZuX2RpciB9CiAgICAgICAgfSBlbHNlIHsKICAgICAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm5fZGlyCiAgICAgICAgfQogICAgfQp9CgojIC0tLS0gd2hhdCBhbiBpbXBvcnQgd2l0aCBhIG5ldyBJRCBsZWF2ZXMgb2YgdGhlIGV4cG9ydCBpdCBjb3BpZWQgLS0tLQojIFRoZSBTSEEtMjU2IG9mIGEgZmlsZSwgcmVhZCBpbiBsYXJnZSBibG9ja3M6IEdldC1GaWxlSGFzaCByZWFkcyA0IEtCIGF0IGEgdGltZSwgYW5kIGluIGEgcnVubmVyIHRhc2sgdG9vayBvdmVyIDE2IG1pbnV0ZXMgZm9yIGEgNCBHQiBkaXNrCiMgb24gdGhlIGxhYiBob3N0OyB0aGlzIHRvb2sgdW5kZXIgMiAoMjAyNi0xMi0yNikuCmZ1bmN0aW9uIEdldC1UeFNoYTI1Nihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fc3RyZWFtID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRmlsZVN0cmVhbSgkZm5fUGF0aCwgW1N5c3RlbS5JTy5GaWxlTW9kZV06Ok9wZW4sIFtTeXN0ZW0uSU8uRmlsZUFjY2Vzc106OlJlYWQsIFtTeXN0ZW0uSU8uRmlsZVNoYXJlXTo6UmVhZCwgNDE5NDMwNCwgW1N5c3RlbS5JTy5GaWxlT3B0aW9uc106OlNlcXVlbnRpYWxTY2FuKQogICAgdHJ5IHsKICAgICAgICAkZm5fc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fYmxvY2sgPSBOZXctT2JqZWN0IGJ5dGVbXSA0MTk0MzA0CiAgICAgICAgICAgIHdoaWxlICgoJGZuX24gPSAkZm5fc3RyZWFtLlJlYWQoJGZuX2Jsb2NrLCAwLCAkZm5fYmxvY2suTGVuZ3RoKSkgLWd0IDApIHsgJG51bGwgPSAkZm5fc2hhLlRyYW5zZm9ybUJsb2NrKCRmbl9ibG9jaywgMCwgJGZuX24sICRudWxsLCAwKSB9CiAgICAgICAgICAgICRudWxsID0gJGZuX3NoYS5UcmFuc2Zvcm1GaW5hbEJsb2NrKCRmbl9ibG9jaywgMCwgMCkKICAgICAgICAgICAgcmV0dXJuIChbU3lzdGVtLkJpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRmbl9zaGEuSGFzaCkgLXJlcGxhY2UgJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgfSBmaW5hbGx5IHsgJGZuX3NoYS5EaXNwb3NlKCkgfQogICAgfSBmaW5hbGx5IHsgJGZuX3N0cmVhbS5EaXNwb3NlKCkgfQp9CiMgVGhlIElEIG9mIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW4gaW1wb3J0IHJlY29yZCByZWdpc3RlcmVkLCBvciAnJy4KZnVuY3Rpb24gR2V0LUltcG9ydGVkVm1JZCgkZm5fRSkgewogICAgaWYgKEAoJ2ltcG9ydCcsICdpbXBvcnRfY29weScpIC1ub3Rjb250YWlucyBbc3RyaW5nXSRmbl9FLmtpbmQpIHsgcmV0dXJuICcnIH0KICAgIGZvcmVhY2ggKCRmbl9vIGluIEAoR2V0LVByb3AgJGZuX0UgJ291dHB1dHMnKSkgeyBpZiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX28gJ2tpbmQnKSAtZXEgJ3ZtJykgeyByZXR1cm4gW3N0cmluZ10kZm5fby52YWx1ZSB9IH0KICAgIHJldHVybiAnJwp9CiMgV2hhdCBhbiBpbXBvcnQgd2l0aCBhIGNvcHkgYW5kIGEgbmV3IElEIGNvcGllZCB1bmRlciB0aGUgZXhwb3J0ZWQgbWFjaGluZSdzIElELCBhcyBpdHMgcmVjb3JkIGtlZXBzIGl0OiB7dm1JZCAodGhlIG5ldyBvbmUpLCBuYW1lLCByb290LAojIGZpbGVzfTsgJG51bGwgZm9yIGFueXRoaW5nIGVsc2UuIE9ubHkgY29uZmlndXJhdGlvbiwgZ3Vlc3Qgc3RhdGUgYW5kIHJ1bnRpbWUgc3RhdGUgZmlsZXMgb2YgdGhlIGV4cG9ydCdzIG1hbmlmZXN0IGFyZSBpbiBpdC4KZnVuY3Rpb24gR2V0LUltcG9ydGVkQ29weSgkZm5fRSkgewogICAgaWYgKFtzdHJpbmddJGZuX0Uua2luZCAtbmUgJ2ltcG9ydF9jb3B5JyAtb3IgW3N0cmluZ10oR2V0LVByb3AgKEdldC1Qcm9wICRmbl9FICdwYXJhbXMnKSAnbW9kZScpIC1uZSAnbmV3SWQnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5faWQgPSBHZXQtSW1wb3J0ZWRWbUlkICRmbl9FCiAgICAkZm5fcm9vdCA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9FLnBhcmFtcyAnZmluYWwnKQogICAgaWYgKCRmbl9pZCAtZXEgJycgLW9yICRmbl9yb290IC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2ZpbGVzID0gQChHZXQtUHJvcCAkZm5fRS5wYXJhbXMgJ2ZpbGVzJyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddKEdldC1Qcm9wICRfICdwYXRoJykgLW1hdGNoICdeKFZpcnR1YWwgTWFjaGluZXN8U25hcHNob3RzKVxcW15cXF0rXC4odm1jeHx2bXJzfHZtZ3N8dnN2fGJpbikkJyB9KQogICAgaWYgKCRmbl9maWxlcy5Db3VudCAtZXEgMCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB2bUlkID0gJGZuX2lkOyBuYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0UucGFyYW1zICd2bU5hbWUnKTsgcm9vdCA9ICRmbl9yb290OyBmaWxlcyA9ICRmbl9maWxlcyB9Cn0KIyBUaGUgZmluaXNoZWQgaW1wb3J0cyB0aGlzIGhvc3QgcmVtZW1iZXJzLCBmcm9tIGl0cyByZWNvcmRzIGFuZCBmcm9tIHRoZSB0b21ic3RvbmVzIG9mIG9sZCBvbmVzOiB7b3BJZCwgY29weX0uCmZ1bmN0aW9uIEdldC1JbXBvcnRlZENvcGllcyB7CiAgICAkZm5fZm91bmQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRmbl9lID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5faWQgfSBjYXRjaCB7ICRmbl9lID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UgLW9yIFtzdHJpbmddJGZuX2Uuc3RhdGUgLW5lICdzdWNjZWVkZWQnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fY29weSA9IEdldC1JbXBvcnRlZENvcHkgJGZuX2UKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9jb3B5KSB7ICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdQHsgb3BJZCA9ICRmbl9pZDsgY29weSA9ICRmbl9jb3B5IH0gfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICRmbl90ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGZuX2lkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJGZuX3QgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdCAtYW5kICRudWxsIC1uZSAoR2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkJykpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1AeyBvcElkID0gJGZuX2lkOyBjb3B5ID0gJGZuX3QuaW1wb3J0ZWQgfSB9CiAgICB9CiAgICByZXR1cm4gJGZuX2ZvdW5kCn0KIyBXaGljaCBvZiB0aG9zZSBjb3BpZWQgZmlsZXMgYXJlIHN0aWxsIHRoZXJlIGFuZCBhcmUgbm9ib2R5J3M6IHtpbmRleCwgcGF0aCwgc2l6ZX0uIEEgZmlsZSBpcyBvbmUgb25seSB3aGVuIGl0IGlzIHN0aWxsIHdoYXQgd2FzIGNvcGllZAojIChzaXplIGFuZCBTSEEtMjU2KSwgaW4gdGhlIGZvbGRlciB0aGUgaW1wb3J0IG1hZGUsIG5hbWVkIGJ5IGFuIElEIHRoYXQgaXMgbmVpdGhlciB0aGUgbmV3IG1hY2hpbmUncyBub3Igb25lIG9mIGl0cyBjaGVja3BvaW50cycsIGFuZCBub3QKIyBuYW1lZCBieSBhbnkgb2YgaXRzIHNldHRpbmdzLiBOb3RoaW5nIGlzIG9uZSB3aGlsZSBhbm90aGVyIG1hY2hpbmUgdXNlcyB0aGUgZm9sZGVyLCBvciB3aGlsZSBIeXBlci1WIGNhbm5vdCBiZSByZWFkLgpmdW5jdGlvbiBHZXQtSW1wb3J0U3RyYXlzKCRmbl9Db3B5KSB7CiAgICAkZm5fcm9vdCA9IChbc3RyaW5nXSRmbl9Db3B5LnJvb3QpLlRyaW1FbmQoJ1wnKQogICAgaWYgKCRmbl9yb290IC1lcSAnJyAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcm9vdCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gQCgpIH0KICAgICRmbl9pZCA9IChbc3RyaW5nXSRmbl9Db3B5LnZtSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2tlZXAgPSBAeyAkZm5faWQgPSAkdHJ1ZSB9CiAgICAkZm5fbmFtZWQgPSBAe30KICAgIHRyeSB7CiAgICAgICAgJGZuX2Z1ID0gR2V0LVZtRmlsZVVzZSBAKCkKICAgICAgICAkZm5fdG9wID0gJGZuX3Jvb3QuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9mdS5Sb290cy5LZXlzKSkgewogICAgICAgICAgICBpZiAoKCRmbl9rZXkgLWVxICRmbl90b3AgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fdG9wICsgJ1wnKSkgLWFuZCBbc3RyaW5nXSRmbl9mdS5Sb290c1skZm5fa2V5XS5vd25lciAtbmUgJGZuX2lkKSB7IHJldHVybiBAKCkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChDb252ZXJ0VG8tR3VpZFRleHQgJF8uSWQpIC1lcSAkZm5faWQgfSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFN0b3ApKSB7ICRmbl9rZWVwWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NldCBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fc2V0ICdWaXJ0dWFsU3lzdGVtSWRlbnRpZmllcicpKS5Ub0xvd2VySW52YXJpYW50KCkgLW5lICRmbl9pZCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluICRmbl9zZXQuUFNPYmplY3QuUHJvcGVydGllcykgewogICAgICAgICAgICAgICAgJGZuX3RleHQgPSBbc3RyaW5nXSRmbl9wcm9wLlZhbHVlCiAgICAgICAgICAgICAgICBpZiAoJGZuX3RleHQgLW1hdGNoICdcLih2bWN4fHZtcnN8dm1nc3x2c3Z8YmluKSQnKSB7ICRmbl9uYW1lZFsoJGZuX3RleHQgLXNwbGl0ICdcXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCldID0gJHRydWUgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfSBjYXRjaCB7IHJldHVybiBAKCkgfQogICAgJGZuX2ZvdW5kID0gQCgpCiAgICAkZm5faW5kZXggPSAtMQogICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgkZm5fQ29weS5maWxlcykpIHsKICAgICAgICAkZm5faW5kZXgrKwogICAgICAgICRmbl9wYXJ0cyA9IChbc3RyaW5nXSRmbl9mLnBhdGgpLlNwbGl0KFtjaGFyW11dQCgnXCcpKQogICAgICAgICRmbl9sZWFmID0gW3N0cmluZ10kZm5fcGFydHNbJGZuX3BhcnRzLkNvdW50IC0gMV0KICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCgkZm5fbGVhZiAtcmVwbGFjZSAnXC5bXi5dKiQnLCAnJyksIFtyZWZdJGZuX2cpKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX2tlZXAuQ29udGFpbnNLZXkoJGZuX2cuVG9TdHJpbmcoKSkgLW9yICRmbl9uYW1lZC5Db250YWluc0tleSgkZm5fbGVhZi5Ub0xvd2VySW52YXJpYW50KCkpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAkZm5fcm9vdCAoW3N0cmluZ10kZm5fZi5wYXRoKQogICAgICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSAtb3IgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9wYXRoKSAtb3IgKEdldC1QYXRoUmVhc29uICRmbl9wYXRoICR0cnVlKSAtbmUgJycpIHsgY29udGludWUgfQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9zaXplID0gW2xvbmddKFtTeXN0ZW0uSU8uRmlsZUluZm9dJGZuX3BhdGgpLkxlbmd0aAogICAgICAgICAgICBpZiAoJGZuX3NpemUgLW5lIFtsb25nXSRmbl9mLnNpemUgLW9yIChHZXQtVHhTaGEyNTYgJGZuX3BhdGgpIC1uZSBbc3RyaW5nXSRmbl9mLnNoYTI1NikgeyBjb250aW51ZSB9CiAgICAgICAgfSBjYXRjaCB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IGluZGV4ID0gJGZuX2luZGV4OyBwYXRoID0gJGZuX3BhdGg7IHNpemUgPSAkZm5fc2l6ZSB9CiAgICB9CiAgICByZXR1cm4gJGZuX2ZvdW5kCn0KIyBEZWxldGVzIHdoYXQgR2V0LUltcG9ydFN0cmF5cyBuYW1lcyAoYWxsIG9mIGl0LCBvciB0aGUgb25lIGF0ICRmbl9Pbmx5KSBhbmQgcmV0dXJucyB0aGUgcGF0aHMgdGhhdCB3ZW50LiBBIGZpbGUgSHlwZXItViBob2xkcyBvcGVuIHN0YXlzLgojIFRoZXkgY2FycnkgdGhlIGV4cG9ydGVkIG1hY2hpbmUncyBJRCwgd2hpY2ggdGhlIHNlcnZlciBtYXkgbGlzdCBhcyByZWdpc3RlcmVkIGVsc2V3aGVyZSwgc28gUmVtb3ZlLUZpbGVTYWZlbHkgd291bGQga2VlcCBldmVyeSBvbmUuCmZ1bmN0aW9uIFJlbW92ZS1JbXBvcnRTdHJheXMoJGZuX0NvcHksIFtpbnRdJGZuX09ubHkgPSAtMSkgewogICAgJGZuX2dvbmUgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUltcG9ydFN0cmF5cyAkZm5fQ29weSkpIHsKICAgICAgICBpZiAoJGZuX09ubHkgLWdlIDAgLWFuZCBbaW50XSRmbl9zLmluZGV4IC1uZSAkZm5fT25seSkgeyBjb250aW51ZSB9CiAgICAgICAgdHJ5IHsgW1N5c3RlbS5JTy5GaWxlXTo6RGVsZXRlKFtzdHJpbmddJGZuX3MucGF0aCk7ICRmbl9nb25lICs9IFtzdHJpbmddJGZuX3MucGF0aCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICB9CiAgICByZXR1cm4gJGZuX2dvbmUKfQoKIyAtLS0tIGlzIGEgcmVzdGFydCBvciBzaHV0ZG93biBjb3VudGluZyBkb3duIG9uIHRoaXMgY29tcHV0ZXIgKGV2ZW50IDEwNzQgc2luY2UgdGhlIGxhc3QgYm9vdCkgLS0tLQpmdW5jdGlvbiBUZXN0LVJlc3RhcnRQZW5kaW5nIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX2Jvb3QgPSBHZXQtSG9zdEJvb3RUaW1lCiAgICAgICAgJGZuX2V2ID0gQChHZXQtV2luRXZlbnQgLUZpbHRlckhhc2h0YWJsZSBAeyBMb2dOYW1lID0gJ1N5c3RlbSc7IElkID0gMTA3NDsgU3RhcnRUaW1lID0gJGZuX2Jvb3QgfSAtTWF4RXZlbnRzIDEgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICAgICAgaWYgKCRmbl9ldi5Db3VudCAtZXEgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAjIFdpbmRvd3Mga2VlcHMgbm8gYWJvcnQgZXZlbnQgdGhhdCBpcyBrbm93biBieSBudW1iZXIgaGVyZSwgc28gYSByZXF1ZXN0IG9mIHRoZSBsYXN0IDEwIG1pbnV0ZXMgY291bnRzIGFzIGNvdW50aW5nIGRvd24uCiAgICAgICAgcmV0dXJuICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2V2WzBdLlRpbWVDcmVhdGVkLlRvVW5pdmVyc2FsVGltZSgpKS5Ub3RhbE1pbnV0ZXMgLWx0IDEwKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CgojIC0tLS0gam9iczogZXZlcnkgVk1NUyBqb2IgY2xhc3MgaXMgcmVhZCB0aHJvdWdoIENJTV9Db25jcmV0ZUpvYiAoTXN2bV9Db25jcmV0ZUpvYiwgTXN2bV9TdG9yYWdlSm9iLCBNc3ZtX01pZ3JhdGlvbkpvYiBhbmQgdGhlIHJlc3QpIC0tLS0KZnVuY3Rpb24gQ29udmVydFRvLUpvYlN0YXRlKFtpbnRdJGZuX0NvZGUpIHsKICAgIHN3aXRjaCAoJGZuX0NvZGUpIHsKICAgICAgICAyIHsgcmV0dXJuICduZXcnIH0KICAgICAgICAzIHsgcmV0dXJuICdzdGFydGluZycgfQogICAgICAgIDQgeyByZXR1cm4gJ3J1bm5pbmcnIH0KICAgICAgICA1IHsgcmV0dXJuICdzdXNwZW5kZWQnIH0KICAgICAgICA2IHsgcmV0dXJuICdzaHV0dGluZ19kb3duJyB9CiAgICAgICAgNyB7IHJldHVybiAnY29tcGxldGVkJyB9CiAgICAgICAgOCB7IHJldHVybiAndGVybWluYXRlZCcgfQogICAgICAgIDkgeyByZXR1cm4gJ2tpbGxlZCcgfQogICAgICAgIDEwIHsgcmV0dXJuICdleGNlcHRpb24nIH0KICAgICAgICAxMSB7IHJldHVybiAnc2VydmljZScgfQogICAgfQogICAgcmV0dXJuICd1bmtub3duJwp9CiMgV2luZG93cyByZW1vdmVzIGEgZmluaXNoZWQgam9iIGFib3V0IGZpdmUgbWludXRlcyBhZnRlciBpdCBlbmRzIChUaW1lQmVmb3JlUmVtb3ZhbCBpcyAwMDowNTowMCBvbiBldmVyeSBqb2Igc2VlbiksIHNvIHRoZSBob3VyCiMga2VwdCBoZXJlIGlzIG9ubHkgYSBjZWlsaW5nOiBub3RoaW5nIG9sZGVyIHRoYW4gdGhhdCBpcyBldmVyIHRoZXJlLiBBIGZpbmlzaGVkIG9wZXJhdGlvbidzIGpvYnMgYXJlIGluIGl0cyBqb3VybmFsIHJlY29yZC4KZnVuY3Rpb24gR2V0LUpvYlJvd3MgewogICAgJGZuX2N1dG9mZiA9IChHZXQtRGF0ZSkuQWRkSG91cnMoLTEpCiAgICAkZm5fcm93cyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgQ0lNX0NvbmNyZXRlSm9iIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9zdGF0ZSA9IENvbnZlcnRUby1Kb2JTdGF0ZSAoW2ludF0kZm5fai5Kb2JTdGF0ZSkKICAgICAgICAkZm5fY2hhbmdlZCA9ICRmbl9qLlRpbWVPZkxhc3RTdGF0ZUNoYW5nZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2NoYW5nZWQpIHsgJGZuX2NoYW5nZWQgPSAkZm5fai5TdGFydFRpbWUgfQogICAgICAgICRmbl9lbmRlZCA9ICgkZm5fc3RhdGUgLW5lICduZXcnIC1hbmQgJGZuX3N0YXRlIC1uZSAnc3RhcnRpbmcnIC1hbmQgJGZuX3N0YXRlIC1uZSAncnVubmluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdXNwZW5kZWQnIC1hbmQgJGZuX3N0YXRlIC1uZSAnc2h1dHRpbmdfZG93bicpCiAgICAgICAgaWYgKCRmbl9lbmRlZCAtYW5kICgkbnVsbCAtZXEgJGZuX2NoYW5nZWQgLW9yIChbZGF0ZXRpbWVdJGZuX2NoYW5nZWQpIC1sdCAkZm5fY3V0b2ZmKSkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3ZtSWQgPSAnJwogICAgICAgICRmbl92bU5hbWUgPSAnJwogICAgICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2ogLUFzc29jaWF0aW9uIE1zdm1fQWZmZWN0ZWRKb2JFbGVtZW50IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScgLWFuZCBbZ3VpZF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX2EuTmFtZSwgW3JlZl0kZm5fZykpIHsKICAgICAgICAgICAgICAgICRmbl92bUlkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICAgICAgICAgJGZuX3ZtTmFtZSA9IFtzdHJpbmddJGZuX2EuRWxlbWVudE5hbWUKICAgICAgICAgICAgICAgIGJyZWFrCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSAkZm5fai5TdGFydFRpbWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9zdGFydGVkKSB7ICRmbl9zdGFydGVkID0gJGZuX2ouVGltZVN1Ym1pdHRlZCB9CiAgICAgICAgJGZuX3Jvd3MgKz0gW29yZGVyZWRdQHsKICAgICAgICAgICAgaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICAgICBpbnN0YW5jZUlkID0gW3N0cmluZ10kZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIHR5cGUgPSBbc3RyaW5nXSRmbl9qLkVsZW1lbnROYW1lCiAgICAgICAgICAgIHR5cGVDb2RlID0gW2ludF0kZm5fai5Kb2JUeXBlCiAgICAgICAgICAgIHZtSWQgPSAkZm5fdm1JZAogICAgICAgICAgICB2bU5hbWUgPSAkZm5fdm1OYW1lCiAgICAgICAgICAgIHBlcmNlbnQgPSBbaW50XSRmbl9qLlBlcmNlbnRDb21wbGV0ZQogICAgICAgICAgICBzdGF0ZSA9ICRmbl9zdGF0ZQogICAgICAgICAgICBzdGFydGVkID0gR2V0LVV0Y1RleHQgJGZuX3N0YXJ0ZWQKICAgICAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICAgICAgbWVzc2FnZSA9IFtzdHJpbmddJGZuX2ouRXJyb3JEZXNjcmlwdGlvbgogICAgICAgIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9yb3dzKQp9CiMgT25lIGpvYiBieSBpdHMgSW5zdGFuY2VJRCAoYW55IGNhc2UpLCB0aHJvdWdoIHRoZSBiYXNlIGNsYXNzOyAkbnVsbCB3aGVuIHRoZXJlIGlzIG5vbmUuCmZ1bmN0aW9uIEdldC1Kb2JCeUlkKFtzdHJpbmddJGZuX0pvYklkKSB7CiAgICBpZiAoJGZuX0pvYklkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgQ0lNX0NvbmNyZXRlSm9iIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoW3N0cmluZ10kZm5fai5JbnN0YW5jZUlEKS5FcXVhbHMoJGZuX0pvYklkLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJGZuX2ogfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KIyBXaGF0IHRoZSBqb3VybmFsIGtlZXBzIG9mIGEgam9iIHJlYWQgYnkgSUQ6IHtmb3VuZCwgam9iU3RhdGUsIHBlcmNlbnQsIGVycm9yQ29kZSwgZXJyb3JEZXNjcmlwdGlvbiwgcmVhZEF0fS4KZnVuY3Rpb24gUmVhZC1Kb2JJbmZvKFtzdHJpbmddJGZuX0pvYklkKSB7CiAgICAkZm5faiA9IEdldC1Kb2JCeUlkICRmbl9Kb2JJZAogICAgaWYgKCRudWxsIC1lcSAkZm5faikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBqb2JTdGF0ZSA9IDA7IHBlcmNlbnQgPSAwOyBlcnJvckNvZGUgPSAwOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgZm91bmQgPSAkdHJ1ZQogICAgICAgIGpvYlN0YXRlID0gW2ludF0kZm5fai5Kb2JTdGF0ZQogICAgICAgIHBlcmNlbnQgPSBbaW50XSRmbl9qLlBlcmNlbnRDb21wbGV0ZQogICAgICAgIGVycm9yQ29kZSA9IFtpbnRdJGZuX2ouRXJyb3JDb2RlCiAgICAgICAgZXJyb3JEZXNjcmlwdGlvbiA9IFtzdHJpbmddJGZuX2ouRXJyb3JEZXNjcmlwdGlvbgogICAgICAgIHJlYWRBdCA9IChHZXQtTm93VGV4dCkKICAgIH0KfQojIEEgam9iIHRoYXQgaXMgc3RpbGwgZ29pbmc6IG5ldywgc3RhcnRpbmcsIHJ1bm5pbmcsIHN1c3BlbmRlZCBvciBzaHV0dGluZyBkb3duLgpmdW5jdGlvbiBUZXN0LUpvYkFjdGl2ZShbaW50XSRmbl9TdGF0ZSkgeyByZXR1cm4gKCRmbl9TdGF0ZSAtZ2UgMiAtYW5kICRmbl9TdGF0ZSAtbGUgNikgfQoKIyAtLS0tIHRoZSB0d28gaG9zdHMgb2YgYSBwYWlyIChBRFItMDExNSBzZWN0aW9uIDEuMik6IHdoYXQgYSByZWNlaXZlIHdhaXRzIGZvciwgYW5kIGEgc2VuZCdzIG1pZ3JhdGlvbiBqb2IgZm91bmQgYWdhaW4gLS0tLQojIEEgR1VJRCBpbiBpdHMgY2Fub25pY2FsIGxvd2VyLWNhc2UgZm9ybSB3aXRob3V0IGJyYWNlcywgb3IgJycgd2hlbiBpdCBpcyBub25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tUGxhaW5HdWlkKCRmbl92KSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgoW3N0cmluZ10kZm5fdikuVHJpbSgneycsICd9JyksIFtyZWZdJGZuX2cpKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gJGZuX2cuVG9TdHJpbmcoKQp9CiMgVHJ1ZSB3aGVuIHRoZSBwYXRoIGlzIHRoZSBmb2xkZXIgb3IgYW55dGhpbmcgdW5kZXIgaXQgKGJvdGggbWFkZSBmdWxsIGZpcnN0OyBhIHBhdGggdGhhdCBjYW5ub3QgYmUgbWFkZSBmdWxsIGlzIG5vdCBpbnNpZGUpLgpmdW5jdGlvbiBUZXN0LVBhdGhJbnNpZGUoW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpIC1vciBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAgICAgJGZuX2Jhc2UgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fRm9sZGVyKS5UcmltRW5kKCdcJykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9iYXNlLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fYmFzZSArICdcJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpCn0KIyBBIFZNIGJ5IGl0cyBJRCBhcyBIeXBlci1WJ3MgV01JIHNob3dzIGl0IGF0IHRoaXMgbW9tZW50OiB7c3RhdHVzZXMgKE9wZXJhdGlvbmFsU3RhdHVzKSwgZW5hYmxlZFN0YXRlLCByb290ICh3aGVyZSBpdHMgY29uZmlndXJhdGlvbiBpcyl9LAojIG9yICRudWxsIHdoZW4gdGhpcyBob3N0IGhhcyBubyBzdWNoIFZNLiBOZXZlciBmcm9tIEdldC1WTTogaW4gYSBwcm9jZXNzIHRoYXQgbGl2ZXMgb24gKHRoZSBydW5uZXIpLCBHZXQtVk0gaGFuZHMgYmFjayB0aGUgb2JqZWN0IGl0IG1hZGUKIyBiZWZvcmUsIGFuZCBhIFZNIHRoYXQgYXJyaXZlZCBkdXJpbmcgYSBtb3ZlIGtlcHQgIm1pZ3JhdGluZyIgdGhlcmUgZm9yIGdvb2QgKHNlZW4gb24gdGhlIGxhYiwgVzMtMyk7IE1zdm1fQ29tcHV0ZXJTeXN0ZW0gaXMgcmVhZCBhbmV3LgpmdW5jdGlvbiBHZXQtVm1DaW1Ob3coW3N0cmluZ10kZm5fVm1JZCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9jcyA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJF8gJ05hbWUnKSkgLWVxICRmbl9pZCB9KQogICAgaWYgKCRmbl9jcy5Db3VudCAtbmUgMSkgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3Jvb3QgPSAnJwogICAgZm9yZWFjaCAoJGZuX3NldCBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fc2V0ICdWaXJ0dWFsU3lzdGVtSWRlbnRpZmllcicpKSAtZXEgJGZuX2lkKSB7ICRmbl9yb290ID0gR2V0LVRleHQgJGZuX3NldCAnQ29uZmlndXJhdGlvbkRhdGFSb290JyB9CiAgICB9CiAgICAkZm5fc3RhdHVzZXMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl92IGluIEAoR2V0LVByb3AgJGZuX2NzWzBdICdPcGVyYXRpb25hbFN0YXR1cycpKSB7IGlmICgkbnVsbCAtbmUgJGZuX3YpIHsgJGZuX3N0YXR1c2VzICs9IFtpbnRdJGZuX3YgfSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHN0YXR1c2VzID0gJGZuX3N0YXR1c2VzOyBlbmFibGVkU3RhdGUgPSBbaW50XShHZXQtUHJvcCAkZm5fY3NbMF0gJ0VuYWJsZWRTdGF0ZScpOyByb290ID0gJGZuX3Jvb3QgfQp9CiMgVGhlIGF3YWl0IHN0ZXAgb2YgYSByZWNlaXZlOiAnZG9uZScgd2hlbiBhIFZNIHdpdGggdGhpcyBJRCBpcyByZWdpc3RlcmVkIG9uIHRoaXMgaG9zdCBhbmQgc2V0dGxlZCAobm8gc2Vjb25kYXJ5IHN0YXR1czogSHlwZXItViBpcyBub3QKIyB3b3JraW5nIG9uIGl0KSwgYW5kIGl0cyBjb25maWd1cmF0aW9uIGlzIGluIHRoZSBmb2xkZXIgdGhlIHJlY2VpdmUgbWFkZTsgJ25vdGRvbmUnIG90aGVyd2lzZTogbm90IHRoZXJlIHlldCwgc3RpbGwgYXJyaXZpbmcsIG9yIHNvbWV3aGVyZQojIGVsc2UuIEl0IG9ubHkgcmVhZHMuCmZ1bmN0aW9uIFRlc3QtVm1SZWdpc3RlcmVkSGVyZShbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgICRmbl9ub3cgPSBHZXQtVm1DaW1Ob3cgJGZuX1ZtSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX25vdykgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX25vdy5zdGF0dXNlcykpIHsgaWYgKCRmbl9zIC1nZSAzMjc2OCkgeyByZXR1cm4gJ25vdGRvbmUnIH0gfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aEluc2lkZSAoW3N0cmluZ10kZm5fbm93LnJvb3QpICRmbl9Gb2xkZXIpKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgcmV0dXJuICdkb25lJwp9CiMgVHJ1ZSB3aGVuIHRoaXMgaG9zdCBoYXMgdGhlIFZNLCByZWdpc3RlcmVkIG9yIHBsYW5uZWQgKGEgVk0gSHlwZXItViBpcyBzdGlsbCBicmluZ2luZyBpbiBpcyBwbGFubmVkIGZpcnN0KTogYSByZWNlaXZlIGlzIHRoZW4gbmV2ZXIKIyByZWxlYXNlZCAodm1fYXJyaXZlZCkuCmZ1bmN0aW9uIFRlc3QtVm1IZXJlT3JQbGFubmVkKFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKCRudWxsIC1uZSAoR2V0LVZtQ2ltTm93ICRmbl9pZCkpIHsgcmV0dXJuICR0cnVlIH0KICAgIGZvcmVhY2ggKCRmbl9wY3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fcGNzICdOYW1lJykpIC1lcSAkZm5faWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFRoZSBWTSBhIG1pZ3JhdGlvbiBqb2IgbW92ZXM6IGl0cyBWaXJ0dWFsU3lzdGVtTmFtZSwgZWxzZSB0aGUgY29tcHV0ZXIgc3lzdGVtIHRoZSBqb2IgbmFtZXMgYXMgYWZmZWN0ZWQ7ICcnIHdoZW4gbmVpdGhlciBzYXlzLgpmdW5jdGlvbiBHZXQtTWlncmF0aW9uSm9iVm0oJGZuX0opIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9KICdWaXJ0dWFsU3lzdGVtTmFtZScpCiAgICBpZiAoJGZuX2lkIC1uZSAnJykgeyByZXR1cm4gJGZuX2lkIH0KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX0ogLUFzc29jaWF0aW9uIE1zdm1fQWZmZWN0ZWRKb2JFbGVtZW50IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nKSB7IHJldHVybiAoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX2EgJ05hbWUnKSkgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgSW5zdGFuY2VJRCBvZiB0aGUgbmV3ZXN0IG1pZ3JhdGlvbiBqb2IgKE1zdm1fTWlncmF0aW9uSm9iKSBvZiB0aGlzIFZNIHN1Ym1pdHRlZCBhdCBvciBhZnRlciAkZm5fQWZ0ZXIsIG9yICRudWxsLiAkZm5fQWZ0ZXIgaXMgdGhlIHN0ZXAncwojIHN0YXJ0aW5nQXQsIHdoaWNoIHRoZSBqb3VybmFsIGZsdXNoZWQgYmVmb3JlIGFueXRoaW5nIHdhcyBzdGFydGVkLCBzbyBhIGpvYiBmb3VuZCBoZXJlIGlzIHRoZSBzdGVwJ3Mgb3duICh0aGUgY29udHJhY3QncyBsb3N0LUlEIHJ1bGUpLgojIEh5cGVyLVYgZ2l2ZXMgVGltZVN1Ym1pdHRlZCBpbiB3aG9sZSBzZWNvbmRzIChhIGpvYiBzdWJtaXR0ZWQgMC40IHMgYWZ0ZXIgc3RhcnRpbmdBdCBzaG93cyB0aGUgc2Vjb25kIGJlZm9yZSBpdCksIHNvIHRoZSB0d28gYXJlCiMgY29tcGFyZWQgdG8gdGhlIHNlY29uZC4gQSBzdGVwIHVzZXMgaXQgaW4gaXRzIEZpbmQtU3RlcCBmdW5jdGlvbjsgdGhlIHJ1bm5lciB0aGVuIHdhdGNoZXMgdGhlIGpvYiBieSB0aGF0IElEIGFuZCBuZXZlciBzdGFydHMgYSBzZWNvbmQgb25lLgpmdW5jdGlvbiBGaW5kLU1pZ3JhdGlvbkpvYihbc3RyaW5nXSRmbl9WbUlkLCAkZm5fQWZ0ZXIpIHsKICAgICRmbl9zaW5jZSA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9BZnRlcgogICAgJGZuX3dhbnQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJG51bGwgLWVxICRmbl9zaW5jZSAtb3IgJGZuX3dhbnQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2luY2UgPSAkZm5fc2luY2UuQWRkVGlja3MoLSgkZm5fc2luY2UuVGlja3MgJSBbVGltZVNwYW5dOjpUaWNrc1BlclNlY29uZCkpCiAgICAkZm5fYmVzdCA9ICRudWxsCiAgICAkZm5fYmVzdEF0ID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fTWlncmF0aW9uSm9iIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9hdCA9IEdldC1Qcm9wICRmbl9qICdUaW1lU3VibWl0dGVkJwogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2F0KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYXQgPSAoW2RhdGV0aW1lXSRmbl9hdCkuVG9Vbml2ZXJzYWxUaW1lKCkKICAgICAgICBpZiAoJGZuX2F0IC1sdCAkZm5fc2luY2UgLW9yICRmbl9hdCAtbGUgJGZuX2Jlc3RBdCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKChHZXQtTWlncmF0aW9uSm9iVm0gJGZuX2opIC1uZSAkZm5fd2FudCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2Jlc3QgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAkZm5fYmVzdEF0ID0gJGZuX2F0CiAgICB9CiAgICByZXR1cm4gJGZuX2Jlc3QKfQoKIyAtLS0tIHdobyB1c2VzIHdoaWNoIGZpbGUsIGFuZCB0aGUgb25seSBmdW5jdGlvbnMgdGhhdCBkZWxldGUgb25lIChBRFItMDA5OSBzZWN0aW9uIDFiLjcpIC0tLS0KIyBUcnVlIHdoZW4gdGhlIHBhdGgsIG9yIGFueSBmb2xkZXIgYWJvdmUgaXQgdGhhdCBleGlzdHMsIGlzIGEgbGluazogYSBtb3VudCBwb2ludCwgYSBqdW5jdGlvbiwgYSBzeW1ib2xpYyBsaW5rLiBFdmVyeSBjbHVzdGVyIHNoYXJlZAojIHZvbHVtZSBpcyBvbmUgKEM6XENsdXN0ZXJTdG9yYWdlXFZvbHVtZU4pLCBzbyBub3RoaW5nIGlzIGRlbGV0ZWQgdGhlcmUuCmZ1bmN0aW9uIFRlc3QtUmVwYXJzZVVuZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgJGZuX3dhbGsgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMikgKyAnXCcKICAgICRmbl9wYXJ0cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fcGFydHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3BhcnRzKSB7CiAgICAgICAgJGZuX3dhbGsgPSBKb2luLVBhdGggJGZuX3dhbGsgJGZuX3NlZwogICAgICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl93YWxrIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2l0ZW0pIHsgYnJlYWsgfQogICAgICAgIGlmICgoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBBZGQtVXNlZFBhdGgoJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9GdS5Sb290cy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fRnUuUm9vdHNbJGZuX2tleV0gPSBbcHNjdXN0b21vYmplY3RdQHsgcGF0aCA9ICRmbl9QYXRoOyBraW5kID0gJGZuX0tpbmQ7IG93bmVyID0gJGZuX093bmVyIH0gfQp9CiMgRXZlcnkgZm9sZGVyIGFuZCBmaWxlIHRoYXQgYSByZWdpc3RlcmVkIG9yIHBsYW5uZWQgVk0sIG9yIG9uZSBvZiBpdHMgY2hlY2twb2ludHMsIHVzZXMsIGFuZCB0aGUgSURzIG9mIHRob3NlIFZNcyBhbmQKIyBjaGVja3BvaW50czoge1Jvb3RzLCBJZHMsIERpc2t9LiBEaXNrIGlzIEdldC1EaXNrVXNlIChldmVyeSBjaGFpbiwgRFZEIGFuZCB0aGUgcGFyZW50cyB1bmF0dGFjaGVkIGRpc2tzIG5hbWUpLgpmdW5jdGlvbiBHZXQtVm1GaWxlVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX2Z1ID0gQHsgUm9vdHMgPSBAe307IElkcyA9IEB7fTsgRGlzayA9ICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICAkZm5fZnUuSWRzWyRmbl9pZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fdm0gJGZuX24pICd2bScgJGZuX2lkIH0KICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2Z1Lklkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKV0gPSAkdHJ1ZQogICAgICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3MgJGZuX24pICdjaGVja3BvaW50JyAkZm5faWQgfQogICAgICAgIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9wY3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3BsYW5JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcGNzLk5hbWUKICAgICAgICAkZm5fZnUuSWRzWyRmbl9wbGFuSWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3BjcyAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdDb25maWd1cmF0aW9uRGF0YVJvb3QnLCAnU25hcHNob3REYXRhUm9vdCcsICdTd2FwRmlsZURhdGFSb290JywgJ0xvZ0RhdGFSb290JywgJ0NvbmZpZ3VyYXRpb25GaWxlJywgJ1JlY292ZXJ5RmlsZScpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zZXQgJGZuX24pICdwbGFubmVkJyAkZm5fcGxhbklkIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fc2V0IC1Bc3NvY2lhdGlvbiBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YUNvbXBvbmVudCAtUmVzdWx0Q2xhc3NOYW1lIE1zdm1fU3RvcmFnZUFsbG9jYXRpb25TZXR0aW5nRGF0YSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9ociBpbiBAKCRmbl9kLkhvc3RSZXNvdXJjZSkpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoW3N0cmluZ10kZm5faHIpICdwbGFubmVkJyAkZm5fcGxhbklkIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9mdS5EaXNrID0gR2V0LURpc2tVc2UgJGZuX0ZvbGRlcnMKICAgIHJldHVybiAkZm5fZnUKfQojICdpbl91c2UnIG9yICd2aGRfaXNfcGFyZW50JyB3aGVuIGEgVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiB1c2VzIHRoZSBwYXRoIG9yIGFueXRoaW5nIHVuZGVyIGl0OyAnJyB3aGVuIG5vbmUgZG9lcy4KZnVuY3Rpb24gR2V0LVVzZVJlYXNvbigkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5Sb290cy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3VzZScgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl91IGluIEAoJGZuX0Z1LkRpc2suRmlsZXNbJGZuX2tleV0pKSB7CiAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fdS5raW5kIC1lcSAncGFyZW50JyAtb3IgW3N0cmluZ10kZm5fdS5raW5kIC1lcSAnY2hpbGQnKSB7IHJldHVybiAndmhkX2lzX3BhcmVudCcgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIHJldHVybiAnaW5fdXNlJwogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgQW5vdGhlciBob3N0J3MgVk0gY291bGQgdXNlIGEgZm9sZGVyIG92ZXIgU01CLCBvciBoYXZlIG9uZSBvZiBpdHMgZmlsZXMgb3BlbjogYSBub24tc3BlY2lhbCBzaGFyZSBvdmVyIG9yIHVuZGVyIHRoZSBwYXRoLCBvciBhbgojIG9wZW4gZmlsZSB1bmRlciBpdCwgcmVmdXNlcy4gQSBzZXJ2ZXIgdGhhdCBjYW5ub3QgYmUgYXNrZWQgd2hpbGUgaXQgcnVucyByZWZ1c2VzIGFzIHdlbGwuCmZ1bmN0aW9uIEdldC1TbWJCbG9jayhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBMYW5tYW5TZXJ2ZXIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyByZXR1cm4gJycgfQogICAgdHJ5IHsKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1TbWJTaGFyZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgaWYgKCRmbl9zLlNwZWNpYWwgLWVxICR0cnVlKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3NwID0gKFtzdHJpbmddJGZuX3MuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX3NwIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX3NwIC1vciAkZm5fYy5TdGFydHNXaXRoKCRmbl9zcCArICdcJykgLW9yICRmbl9zcC5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3NoYXJlZF9mb2xkZXInIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChHZXQtU21iT3BlbkZpbGUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgICRmbl9mcCA9IChbc3RyaW5nXSRmbl9mLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9mcCAtZXEgJGZuX2MgLW9yICRmbl9mcC5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzIGFzIGEgc2V0IG9mIDgtY2hhcmFjdGVyIGxvd2VyLWNhc2UgaGV4IHByZWZpeGVzIG9mIFZNIElEcy4gVGhlIHNlcnZlciBzZW5kcyBvbmUgdGV4dCBvZiBwcmVmaXhlcyB3aXRoIG5vCiMgc2VwYXJhdG9yICh0aGUgYm91bmQgb24gYSBqb2IncyBwYXJhbWV0ZXJzIGhvbGRzIGFib3V0IDEsNjAwIG9mIHRoZW0sIG5vdCA0MDAgZnVsbCBJRHMpOyBhbiBhcnJheSBvZiBwcmVmaXhlcyBvciBvZiBmdWxsIElEcyBpcyByZWFkCiMgdGhlIHNhbWUgd2F5LiBBIGZpbGUgd2hvc2UgbmFtZSBzdGFydHMgd2l0aCBhIGxpc3RlZCBwcmVmaXggaXMga2VwdCwgc28gYSBjb2xsaXNpb24gb25seSBrZWVwcyBhIGZpbGUgdGhhdCBjb3VsZCBoYXZlIGJlZW4gZGVsZXRlZC4KIyAkbnVsbCBzdGF5cyAkbnVsbCAodGhlIHNlcnZlciBzZW50IG5vbmUpOyBhbnl0aGluZyB0aGF0IGlzIG5vdCBoZXggaXMgcmVmdXNlZCwgbmV2ZXIgcmVhZCBhcyBhbiBlbXB0eSBsaXN0LgpmdW5jdGlvbiBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCgkZm5fSWRzKSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl9JZHMpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zZXQgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5HZW5lcmljLkxpc3Rbc3RyaW5nXQogICAgZm9yZWFjaCAoJGZuX2UgaW4gQCgkZm5fSWRzKSkgewogICAgICAgICRmbl90ID0gKFtzdHJpbmddJGZuX2UpLlRyaW0oKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3QgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW1hdGNoICdeWzAtOWEtZl17OH0tWzAtOWEtZl17NH0tWzAtOWEtZl17NH0tWzAtOWEtZl17NH0tWzAtOWEtZl17MTJ9JCcpIHsgJGZuX3NldC5BZGQoJGZuX3QuU3Vic3RyaW5nKDAsIDgpKTsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbm90bWF0Y2ggJ15bMC05YS1mXSskJyAtb3IgKCRmbl90Lkxlbmd0aCAlIDgpIC1uZSAwKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgbGlzdCBvZiB2aXJ0dWFsIG1hY2hpbmVzIHRoZSBzZXJ2ZXIgc2VudCBpcyBub3QgdmFsaWQsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAkZm5fdC5MZW5ndGg7ICRmbl9pICs9IDgpIHsgJGZuX3NldC5BZGQoJGZuX3QuU3Vic3RyaW5nKCRmbl9pLCA4KSkgfQogICAgfQogICAgcmV0dXJuICwoJGZuX3NldC5Ub0FycmF5KCkpCn0KZnVuY3Rpb24gTmV3LUZpbGVWZXJkaWN0KFtib29sXSRmbl9PaywgW3N0cmluZ10kZm5fUmVhc29uKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fT2s7IHJlYXNvbiA9ICRmbl9SZWFzb24gfSB9CiMgV2hldGhlciBhIGZpbGUgbGllcyB1bmRlciBhIGNvbmZpZ3VyYXRpb24sIHNuYXBzaG90LCBzbWFydCBwYWdpbmcgb3IgY2hlY2twb2ludCBsb2NhdGlvbiB0aGF0IEh5cGVyLVYgcmVwb3J0cyBmb3IgdGhlIFZNICRmbl9JZCAodGhlIFZNJ3Mgb3duIHJvb3RzLAojIGFuZCBpdHMgY2hlY2twb2ludHMnLCB3aGljaCBhcmUgcmVjb3JkZWQgdW5kZXIgdGhlIFZNJ3MgSUQpLiBGb3IgdGhlIElEIG9mIGEgY2hlY2twb2ludCBvciBhIHBsYW5uZWQgVk0sIHdoaWNoIG5vIHJvb3QgbmFtZXMgYXMgaXRzIG93bmVyLAojIGFueSByZXBvcnRlZCBsb2NhdGlvbiBjb3VudHM6IHRoYXQgb25seSBrZWVwcyBtb3JlLgpmdW5jdGlvbiBUZXN0LUxpdmVWbUZpbGUoJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9vd25lZCA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX3IgaW4gQCgkZm5fRnUuUm9vdHMuVmFsdWVzKSkgeyBpZiAoW3N0cmluZ10kZm5fci5vd25lciAtZXEgJGZuX0lkKSB7ICRmbl9vd25lZCA9ICR0cnVlIH0gfQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5Sb290cy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fb3duZWQgLWFuZCBbc3RyaW5nXSRmbl9GdS5Sb290c1skZm5fa2V5XS5vd25lciAtbmUgJGZuX0lkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9rZXkgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX2tleSArICdcJykpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFdoZXRoZXIgb25lIGZpbGUgbWF5IGJlIGRlbGV0ZWQsIGFuZCB3aHkgbm90LiAkZm5fUmVnaXN0ZXJlZElkcyBpcyB0aGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyAoJG51bGwgd2hlbiBpdCBkaWQgbm90IHNlbmQgb25lOgojIHRoZSBmaWxlcyBuYW1lZCBieSBhIEdVSUQgYXJlIHRoZW4gcmVmdXNlZCkuIFRoZSB1c2UgaXMgcmVhZCBhZ2FpbiBoZXJlLCBhdCB0aGUgbW9tZW50IG9mIGFza2luZy4KZnVuY3Rpb24gR2V0LUZpbGVWZXJkaWN0KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX1BhdGgpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdjc3ZfZGVsZXRlX3JlZnVzZWQnKSB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmbl9QYXRoICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdwYXRoX3JlZnVzZWQnKSB9CiAgICAkZm5fZXh0ID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRmbl9QYXRoKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9ieUd1aWQgPSBAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nKSAtY29udGFpbnMgJGZuX2V4dAogICAgaWYgKC1ub3QgJGZuX2J5R3VpZCAtYW5kIEAoJy52aGQnLCAnLnZoZHgnLCAnLmF2aGQnLCAnLmF2aGR4JywgJy5pc28nKSAtbm90Y29udGFpbnMgJGZuX2V4dCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAjIHRoZSBmaWxlJ3Mgb3duIGZvbGRlciBpcyByZWFkIHRvbzogYSBjaGlsZCBkaXNrIG5leHQgdG8gaXRzIHBhcmVudCBpcyB0aGUgdXN1YWwgY2FzZSwgYW5kIGl0IG1heSBiZSBhdHRhY2hlZCBub3doZXJlCiAgICAkZm5fZnUgPSBHZXQtVm1GaWxlVXNlIEAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fUGF0aCkpCiAgICAkZm5fdXNlID0gR2V0LVVzZVJlYXNvbiAkZm5fZnUgJGZuX1BhdGgKICAgIGlmICgkZm5fdXNlIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3VzZSkgfQogICAgaWYgKCRmbl9ieUd1aWQpIHsKICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9SZWdpc3RlcmVkSWRzIC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRmbl9QYXRoKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgICAgICRmbl9pZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAkZm5fcHJlZml4ZXMgPSBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCAkZm5fUmVnaXN0ZXJlZElkcwogICAgICAgIGlmICgkZm5fZnUuSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsKICAgICAgICAgICAgIyBBIFZNIG9yIGNoZWNrcG9pbnQgdGhpcyBob3N0IGtub3dzOiBvbmx5IGl0cyBvd24gbGl2ZSBmaWxlcyBhcmUga2VwdCwgdGhvc2UgdW5kZXIgYSBsb2NhdGlvbiBIeXBlci1WIHJlcG9ydHMgZm9yIGl0LiBBIGNvcHkgd2l0aAogICAgICAgICAgICAjIGl0cyBJRCBpbiBhIG5hbWUgZWxzZXdoZXJlIChhIHN0YWdlZCBleHBvcnQpIGlzIG5vdCB0aGUgVk0ncyBmaWxlLgogICAgICAgICAgICBpZiAoVGVzdC1MaXZlVm1GaWxlICRmbl9mdSAkZm5fUGF0aCAkZm5faWQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICAgICAgfSBlbHNlaWYgKCRmbl9wcmVmaXhlcyAtY29udGFpbnMgJGZuX2lkLlN1YnN0cmluZygwLCA4KSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgIH0KICAgICRmbl9zbWIgPSBHZXQtU21iQmxvY2sgJGZuX1BhdGgKICAgIGlmICgkZm5fc21iIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3NtYikgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBUaGUgb25lIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGUgb2YgYSBWTSwgYSBkaXNrIG9yIGEgbGVmdG92ZXI6IHRoZSBjaGVja3MgYWJvdmUsIHRoZW4gdGhlIGRlbGV0ZS4ge29rLCByZWFzb259OyBhIGZpbGUgdGhhdAojIGlzIG5vdCB0aGVyZSBpcyB7ZmFsc2UsIG1pc3Npbmd9LgpmdW5jdGlvbiBSZW1vdmUtRmlsZVNhZmVseShbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgJGZuX3YgPSBHZXQtRmlsZVZlcmRpY3QgJGZuX1BhdGggJGZuX1JlZ2lzdGVyZWRJZHMKICAgIGlmICgtbm90ICRmbl92Lm9rKSB7IHJldHVybiAkZm5fdiB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdtaXNzaW5nJykgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5GaWxlXTo6RGVsZXRlKCRmbl9QYXRoKSB9IGNhdGNoIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdmYWlsZWQnKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIEFuIGVtcHR5IGZvbGRlciBnb2VzLCBhbmQgbm90aGluZyBlbHNlOiBub3QgYSBkcml2ZSByb290LCBub3QgdGhyb3VnaCBhIGxpbmssIG5vdCBvbmUgdGhlIHBhdGggcnVsZXMgcmVmdXNlLgpmdW5jdGlvbiBSZW1vdmUtRm9sZGVySWZFbXB0eShbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgJGZuX0ZvbGRlci5UcmltRW5kKCdcJykuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKChUZXN0LVJlcGFyc2VVbmRlciAkZm5fRm9sZGVyKSAtb3IgKEdldC1QYXRoUmVhc29uICRmbl9Gb2xkZXIgJHRydWUpIC1uZSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fRm9sZGVyLCAkZmFsc2UpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CgojIFRoZSBvdGhlciBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlOiBFYXN5Uk1NJ3Mgb3duIGZpbGVzIHVuZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cSHlwZXJWIGFuZCBub3RoaW5nIGVsc2UgKGhvc3RydW4ncwojIFJlbW92ZS1Ib3N0UnVuRmlsZSk6IHRoZSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtT3duRmlsZShbc3RyaW5nXSRmbl9QYXRoKSB7IHJldHVybiAoUmVtb3ZlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9QYXRoKSB9CiMgRXZlcnkgZmlsZSB1bmRlciBhIGZvbGRlciwgYXQgbW9zdCBlaWdodCBsZXZlbHMgYW5kIDIsMDAwIGZpbGVzIGRlZXAgKGEgbGVmdG92ZXIncyBvciBhbiBhcnJpdmluZyBWTSdzIGZvbGRlciwgbmV2ZXIgYSB3aG9sZSB2b2x1bWUpLgpmdW5jdGlvbiBHZXQtVHJlZUZpbGVzKFtzdHJpbmddJGZuX0RpciwgJGZuX0FjYywgW2ludF0kZm5fRGVwdGgpIHsKICAgIGlmICgkZm5fRGVwdGggLWd0IDggLW9yICRmbl9BY2MuQ291bnQgLWd0IDIwMDApIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RmlsZXMoJGZuX0RpcikpIHsgW3ZvaWRdJGZuX0FjYy5BZGQoJGZuX2YpIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJGZuX0RpcikpIHsgR2V0LVRyZWVGaWxlcyAkZm5fZCAkZm5fQWNjICgkZm5fRGVwdGggKyAxKSB9Cn0KIyBUaGUgYnl0ZXMgb2YgdGhlIGZpbGVzIHVuZGVyIGEgZm9sZGVyIChHZXQtVHJlZUZpbGVzJyBib3VuZHMpLgpmdW5jdGlvbiBHZXQtRm9sZGVyQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2ZpbGVzID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0CiAgICBHZXQtVHJlZUZpbGVzICRmbl9QYXRoICRmbl9maWxlcyAwCiAgICAkZm5fc3VtID0gW2xvbmddMAogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7ICRmbl9zdW0gKz0gKFtTeXN0ZW0uSU8uRmlsZUluZm9dJGZuX2YpLkxlbmd0aCB9CiAgICByZXR1cm4gJGZuX3N1bQp9CiMgVGhlIHdob2xlIGpvdXJuYWwga2V5LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLU9wUmVnaXN0cnkgeyBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIH0KCiMgLS0tLSB0aGUgcnVubmVyJ3MgZm9sZGVyLCBmaWxlcyBhbmQgdGFzayAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1SdW5uZXJGb2xkZXIgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyICdIeXBlclYnKSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJBY2xUZXh0IHsgcmV0dXJuIChHZXQtSG9zdFJ1bkFjbFRleHQpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lclRhc2tOYW1lIHsgcmV0dXJuICdFYXN5Uk1NIEh5cGVyLVYgcnVubmVyJyB9CmZ1bmN0aW9uIEdldC1SdW5uZXJGb2xkZXJTdGF0ZSB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnSHlwZXJWJykgfQpmdW5jdGlvbiBOZXctUnVubmVyRm9sZGVyIHsgTmV3LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicgfQpmdW5jdGlvbiBXcml0ZS1SdW5uZXJGaWxlKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQsIFtzdHJpbmddJGZuX1NoYSkgeyBXcml0ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fTmFtZSAkZm5fVGV4dCAkZm5fU2hhIH0KIyBUaGUgdGFzaydzIHdob2xlIGFjdGlvbiAoaG9zdHJ1bidzIEdldC1Ib3N0UnVuQ29tbWFuZCk6IHRoZSBydW5uZXIgZmlsZSBodnJ1bi08c2hhOD4ucHMxLCBjaGVja2VkIGlubGluZS4KZnVuY3Rpb24gR2V0LVJ1bm5lckNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCkgewogICAgcmV0dXJuIChHZXQtSG9zdFJ1bkNvbW1hbmQgJGZuX0ZvbGRlciAoJ2h2cnVuLScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1NoYSAkZm5fUHJlZml4ICdIdlJ1blNoYScpCn0KIyBSZWdpc3RlcnMgdGhlIHRhc2sgKFNZU1RFTSwgaGlnaGVzdCByaWdodHMsIG5vIHRpbWUgbGltaXQsIG9uZSBpbnN0YW5jZSBhdCBhIHRpbWUpIHVubGVzcyBpdCBhbHJlYWR5IHJ1bnMgZXhhY3RseSB0aGlzIGNvbW1hbmQuCmZ1bmN0aW9uIFJlZ2lzdGVyLU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCBbYm9vbF0kZm5fQXRTdGFydHVwKSB7CiAgICAkZm5fdHJpZ2dlcnMgPSBAKCkKICAgIGlmICgkZm5fQXRTdGFydHVwKSB7ICRmbl90cmlnZ2VycyA9IEAoTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1BdFN0YXJ0dXApIH0KICAgIFJlZ2lzdGVyLUhvc3RSdW5UYXNrICRmbl9OYW1lICRmbl9Db21tYW5kICRmbl90cmlnZ2VycyAkZmFsc2UKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJ1bm5lcidzIG11dGV4LgpmdW5jdGlvbiBUZXN0LU9wUnVubmVyUnVubmluZyB7IHJldHVybiAoVGVzdC1Ib3N0UnVuUnVubmluZyAnSHlwZXJWJykgfQojIE1ha2VzIHRoZSBydW5uZXIgcmVhZHk6IHRoZSBmb2xkZXIsIHRoZSBwaW5uZWQgcnVubmVyIGZpbGUgYW5kIHRoZSBzdGVwcyBmaWxlLCBhbmQgdGhlIHRhc2suIFJldHVybnMgJycgd2hlbiBpdCBpcywgZWxzZSB0aGUKIyByZWFzb24gdGhlIHJ1bm5lciBjYW5ub3QgYmUgdXNlZDogYWxsX3NpZ25lZCwgZm9sZGVyX2FjbCwgZmlsZXNfY2hhbmdlZCBvciBub3RfYXJtZWQuIEl0IG5ldmVyIHN0YXJ0cyB0aGUgcnVubmVyLgpmdW5jdGlvbiBJbnN0YWxsLU9wUnVubmVyKFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7IHJldHVybiAnYWxsX3NpZ25lZCcgfQogICAgaWYgKChHZXQtU2hhMjU2VGV4dCAkZm5fUnVuVGV4dCkgLW5lICRmbl9SdW5TaGEgLW9yICgkZm5fU3RlcHNUZXh0IC1uZSAnJyAtYW5kIChHZXQtU2hhMjU2VGV4dCAkZm5fU3RlcHNUZXh0KSAtbmUgJGZuX1N0ZXBzU2hhKSkgeyByZXR1cm4gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAgICAgaWYgKCRmbl9zdGF0ZSAtZXEgJ21pc3NpbmcnKSB7IE5ldy1SdW5uZXJGb2xkZXI7ICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZSB9CiAgICAgICAgaWYgKCRmbl9zdGF0ZSAtbmUgJ29rJykgeyByZXR1cm4gJ2ZvbGRlcl9hY2wnIH0KICAgICAgICBXcml0ZS1SdW5uZXJGaWxlICgnaHZydW4tJyArICRmbl9SdW5TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhCiAgICAgICAgaWYgKCRmbl9TdGVwc1RleHQgLW5lICcnKSB7IFdyaXRlLVJ1bm5lckZpbGUgKCRmbl9TdGVwc1ByZWZpeCArICctc3RlcHMtJyArICRmbl9TdGVwc1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzbTEnKSAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYSB9CiAgICAgICAgUmVnaXN0ZXItT3BUYXNrIChHZXQtUnVubmVyVGFza05hbWUpIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJGZuX1J1blNoYSAnJykgJHRydWUKICAgIH0gY2F0Y2ggeyByZXR1cm4gJ25vdF9hcm1lZCcgfQogICAgcmV0dXJuICcnCn0KIyBSdW5zIHRoZSBydW5uZXIgdGFzayBub3cuIFRoZSBydW5uZXIgZXhpdHMgYXQgb25jZSB3aGVuIGFub3RoZXIgcHJvY2VzcyBob2xkcyBpdHMgbXV0ZXguCmZ1bmN0aW9uIFN0YXJ0LU9wUnVubmVyIHsKICAgIHRyeSB7IFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtUnVubmVyVGFza05hbWUpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgV2FpdHMgdXAgdG8gJGZuX1NlY29uZHMgZm9yIHRoZSBydW5uZXIgdG8gYWNrbm93bGVkZ2UgYW4gZW50cnkgKGl0IHNldHMgYWNrQXQpOyB0cnVlIHdoZW4gaXQgZGlkLiBBIHJ1bm5lciB0aGF0IGlzIGZpbmlzaGluZyBhcyB0aGUgZW50cnkKIyBpcyBtYWRlIGRvZXMgbm90IHNlZSBpdCwgc28gd2hpbGUgbm9uZSBydW5zIHRoZSB0YXNrIGlzIHN0YXJ0ZWQgYWdhaW4uCmZ1bmN0aW9uIFdhaXQtT3BBY2soW3N0cmluZ10kZm5fT3BJZCwgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX25leHQpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3BSdW5uZXJSdW5uaW5nKSkgeyAkbnVsbCA9IFN0YXJ0LU9wUnVubmVyIH0KICAgICAgICAgICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDI1MAogICAgfQp9CiMgVGhlIHN0YXJ0IGhhbmRzaGFrZSBhZnRlciB0aGUgam91cm5hbCBlbnRyeSBleGlzdHMgKGNvbnRyYWN0IDYuNCk6IGFybSB0aGUgcnVubmVyLCBzdGFydCBpdCwgd2FpdCAxNSBzZWNvbmRzIGZvciBpdHMKIyBhY2tub3dsZWRnZW1lbnQuIFdoZW4gaXQgbmV2ZXIgY29tZXMgYW5kIHRoZSBydW5uZXIgaXMgbm90IHJ1bm5pbmcsIHRoZSBzY3JpcHQgcmVtb3ZlcyBpdHMgb3duIG5ldmVyLWFja25vd2xlZGdlZCBlbnRyeSBhbmQgaG9sZAojIGFuZCBzYXlzIHNvLiBSZXR1cm5zICcnIHdoZW4gdGhlIG9wZXJhdGlvbiBpcyBzdGFydGVkLCBlbHNlIHRoZSByZWFzb24gKG5vdGhpbmcgd2FzIHN0YXJ0ZWQpLgpmdW5jdGlvbiBTdGFydC1PcFdpdGhSdW5uZXIoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3doeSA9IEluc3RhbGwtT3BSdW5uZXIgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgIGlmICgkZm5fd2h5IC1lcSAnJykgewogICAgICAgIGlmICgtbm90IChTdGFydC1PcFJ1bm5lcikpIHsgJGZuX3doeSA9ICdub3RfYXJtZWQnIH0gZWxzZWlmIChXYWl0LU9wQWNrICRmbl9PcElkIDE1KSB7IHJldHVybiAnJyB9IGVsc2UgeyAkZm5fd2h5ID0gJ25vX2FjaycgfQogICAgfQogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAnJyB9CiAgICAgICAgaWYgKFRlc3QtT3BSdW5uZXJSdW5uaW5nKSB7IHJldHVybiAnJyB9CiAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICBSZW1vdmUtSG9zdEhvbGQgJGZuX09wSWQKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fd2h5Cn0KIyBUaGUgc3RhcnQgYm9keSBvZiBldmVyeSBvcGVyYXRpb24tc3RhcnRpbmcgYWN0aW9uIChjb250cmFjdCA2LjQgYW5kIDcuMSksIHNvIG5vIHBhY2thZ2UgY29waWVzIGl0LiBDYWxsIGl0IHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHM6CiMgICBXcml0ZS1SZXN1bHQgJHRydWUgKFN0YXJ0LUh2T3BlcmF0aW9uICdjcmVhdGUnICd2bV9jcmVhdGUnIChHZXQtVGV4dCAkcCAnb3BJZCcpIChHZXQtUHJvcCAkcCAnX2hvbGQnKSAkbnVsbCBAKCdkaXNrJywgJ3ZtJykgJGZuX3BhcmFtcyAkZm5fc3RlcHMgJ05vdGhpbmcgaGFzIGJlZW4gY3JlYXRlZCB5ZXQuJyAkZm5fSHZSdW5UZXh0ICRmbl9IdlJ1blNoYSAkZm5fSHZTdGVwc1ByZWZpeCAkZm5fSHZTdGVwc1RleHQgJGZuX0h2U3RlcHNTaGEpICRudWxsICRudWxsCiMgJGZuX1ZtIGlzIHRoZSBWTSBvYmplY3QgdGhlIG9wZXJhdGlvbiBuYW1lcywgb3IgJG51bGwuICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2Yge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9LiBUaGUgYm9keSBoYXMKIyBkb25lIGl0cyBjaGVja3MgKHNwYWNlLCBuYW1lcywgYnVzeSkgYmVmb3JlIHRoaXMgY2FsbCBhbmQgcmVmdXNlcyB3aXRoIGEgY29kZSBvZiB0aGUgY29udHJhY3QncyA3LjEgbGlzdCwgc28gdGhlIHJlY29yZCBzZXR0bGVzICJub3QKIyBzdGFydGVkIi4gVGhlIGJvZHkgcGFzc2VzIHRoZSByZXF1ZXN0J3Mgb3BJZCBhbmQgX2hvbGQgKGEgbGlicmFyeSBuZXZlciByZWFkcyAkcCkuIFRoaXMgZnVuY3Rpb24gd3JpdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSwgYXJtcyBhbmQgc3RhcnRzIHRoZSBydW5uZXIgYW5kIHdhaXRzIGZvciBpdHMKIyBhY2tub3dsZWRnZW1lbnQuIFRoZSBzYW1lIG9wSWQgYSBzZWNvbmQgdGltZSBjaGFuZ2VzIG5vdGhpbmcgYW5kIGFuc3dlcnMgYWxyZWFkeVN0YXJ0ZWQuIEl0IHJldHVybnMgdGhlIHN0YXJ0IHJlc3VsdAojIHtvcElkLCBqb2JJZCwgc3RhdGUsIHJldmlzaW9uLCBlcG9jaCwgYWxyZWFkeVN0YXJ0ZWR9OyB0aGUgcnVubmVyIHN0YXJ0cyB0aGUgVk1NUyBqb2IsIHNvIGpvYklkIGlzIG51bGwgaGVyZS4KZnVuY3Rpb24gU3RhcnQtSHZPcGVyYXRpb24oW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9PcElkVGV4dCwgJGZuX0xpbWl0cywgJGZuX1ZtLCBbc3RyaW5nW11dJGZuX1BhcnRzLCAkZm5fUGFyYW1zLCAkZm5fU3RlcHMsIFtzdHJpbmddJGZuX1NhZmVUZXh0LCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fb3BJZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fT3BJZFRleHQKICAgIGlmICgkZm5fb3BJZCAtZXEgJycpIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSByZXF1ZXN0IGRvZXMgbm90IGNhcnJ5IHRoZSBvcGVyYXRpb24nJ3MgSUQuJyB9CiAgICAkZm5fdm1JZCA9ICcnCiAgICAkZm5fdm1OYW1lID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX1ZtKSB7ICRmbl92bUlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZDsgJGZuX3ZtTmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUgfQogICAgJGZuX21hZGUgPSBOZXctT3BKb3VybmFsICRmbl9vcElkICRmbl9LaW5kICRmbl9BY3Rpb24gJGZuX3ZtSWQgJGZuX3ZtTmFtZSAkZm5fUGFydHMgJGZuX1BhcmFtcyAkZm5fU3RlcHMgJGZuX1N0ZXBzU2hhICRmbl9SdW5TaGEgJGZuX0xpbWl0cyAkZm5fU2FmZVRleHQKICAgICRmbl9hZ2FpbiA9ICgtbm90ICRmbl9tYWRlLmNyZWF0ZWQpCiAgICBpZiAoLW5vdCAkZm5fYWdhaW4pIHsKICAgICAgICAkZm5fd2h5ID0gU3RhcnQtT3BXaXRoUnVubmVyICRmbl9vcElkICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICAgICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncnVubmVyX3VuYXZhaWxhYmxlJyAoJ1RoZSBIeXBlci1WIHJ1bm5lciBjb3VsZCBub3QgYmUgc3RhcnRlZCBvbiB0aGlzIGNvbXB1dGVyICgnICsgJGZuX3doeSArICcpLCBzbyBub3RoaW5nIHdhcyBzdGFydGVkLicpIH0KICAgIH0KICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9vcElkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7ICRmbl9lID0gJGZuX21hZGUuZW50cnkgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgb3BJZCA9ICRmbl9vcElkCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIHN0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICByZXZpc2lvbiA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdyZXZpc2lvbicpCiAgICAgICAgZXBvY2ggPSBbaW50XShHZXQtUHJvcCAkZm5fZSAnZXBvY2gnKQogICAgICAgIGFscmVhZHlTdGFydGVkID0gJGZuX2FnYWluCiAgICB9Cn0KIyBXaGF0IHRoZSBydW5uZXIgbG9va3MgbGlrZSBub3csIGZvciBvcF9zdGF0dXMgYW5kIHJ1bm5lcl9yZXBhaXI6IHthcm1lZCwgZm9sZGVyT2ssIHRhc2tQcmVzZW50LCB0YXNrRW5hYmxlZCwgZmlsZXNPaywgcnVubmluZywgcGlkLAojIGh2cnVuU2hhLCBqb3VybmFsVmVyc2lvbiwgcmVhc29ufS4gJGZuX09wZW4gaXMgd2hldGhlciBhbiBlbnRyeSBpcyB3YWl0aW5nIGZvciB0aGUgcnVubmVyLgpmdW5jdGlvbiBHZXQtT3BSdW5uZXJTdGF0ZShbYm9vbF0kZm5fT3BlbikgewogICAgJGZuX2ZvbGRlciA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrIChHZXQtUnVubmVyVGFza05hbWUpCiAgICAkZm5fcHJlc2VudCA9ICgkbnVsbCAtbmUgJGZuX3Rhc2spCiAgICAkZm5fZW5hYmxlZCA9ICgkZm5fcHJlc2VudCAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlKQogICAgJGZuX3NoYSA9ICRudWxsCiAgICAkZm5fZmlsZXNPayA9ICRmYWxzZQogICAgaWYgKCRmbl9wcmVzZW50IC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSkgewogICAgICAgICRmbl9tID0gW3JlZ2V4XTo6TWF0Y2goW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cywgIkh2UnVuU2hhPScoWzAtOWEtZl17NjR9KSciKQogICAgICAgIGlmICgkZm5fbS5TdWNjZXNzKSB7CiAgICAgICAgICAgICRmbl9zaGEgPSAkZm5fbS5Hcm91cHNbMV0uVmFsdWUKICAgICAgICAgICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggKEdldC1SdW5uZXJGb2xkZXIpICgnaHZydW4tJyArICRmbl9zaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKQogICAgICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZmlsZSAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICAgICAgICAgJGZuX2ZpbGVzT2sgPSAoKEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fZmlsZSwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkpIC1lcSAkZm5fc2hhKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3J1bm5pbmcgPSBUZXN0LU9wUnVubmVyUnVubmluZwogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBSZWFkLU9wSnNvbiAnJyAnUnVubmVyJyB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fcHJvY0lkID0gJG51bGwKICAgIGlmICgkZm5fcnVubmluZyAtYW5kICRudWxsIC1uZSAkZm5faW5mbykgeyAkZm5fcHJvY0lkID0gR2V0LVByb3AgJGZuX2luZm8gJ3BpZCcgfQogICAgJGZuX3JlYXNvbiA9ICRudWxsCiAgICBpZiAoJGZuX2ZvbGRlciAtZXEgJ2FjbCcpIHsgJGZuX3JlYXNvbiA9ICdmb2xkZXJfYWNsJyB9CiAgICBlbHNlaWYgKCRmbl9mb2xkZXIgLWVxICdtaXNzaW5nJyAtb3IgLW5vdCAkZm5fcHJlc2VudCkgeyAkZm5fcmVhc29uID0gJ25vdF9hcm1lZCcgfQogICAgZWxzZWlmICgtbm90ICRmbl9lbmFibGVkKSB7ICRmbl9yZWFzb24gPSAndGFza19kaXNhYmxlZCcgfQogICAgZWxzZWlmICgtbm90ICRmbl9maWxlc09rKSB7ICRmbl9yZWFzb24gPSAnZmlsZXNfY2hhbmdlZCcgfQogICAgZWxzZWlmICgkZm5fT3BlbiAtYW5kIC1ub3QgJGZuX3J1bm5pbmcpIHsgJGZuX3JlYXNvbiA9ICdydW5uZXJfZGVhZCcgfQogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgJGZuX3JlYXNvbiA9ICdhbGxfc2lnbmVkJyB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBhcm1lZCA9ICgkZm5fZm9sZGVyIC1uZSAnbWlzc2luZycgLWFuZCAkZm5fcHJlc2VudCkKICAgICAgICBmb2xkZXJPayA9ICgkZm5fZm9sZGVyIC1lcSAnb2snKQogICAgICAgIHRhc2tQcmVzZW50ID0gJGZuX3ByZXNlbnQKICAgICAgICB0YXNrRW5hYmxlZCA9ICRmbl9lbmFibGVkCiAgICAgICAgZmlsZXNPayA9ICRmbl9maWxlc09rCiAgICAgICAgcnVubmluZyA9ICRmbl9ydW5uaW5nCiAgICAgICAgcGlkID0gJGZuX3Byb2NJZAogICAgICAgIGh2cnVuU2hhID0gJGZuX3NoYQogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIHJlYXNvbiA9ICRmbl9yZWFzb24KICAgIH0KfQoKIyBXaGF0IGEgZ3Vlc3Qgd3JpdGVzIGlzIHVudHJ1c3RlZCAoQURSLTAxMDQpOiB0ZXh0IGZyb20gYSBndWVzdCBpcyBjdXQgYW5kIHN0cmlwcGVkLCBhbmQgdGhlIE9TIGhpbnQgaXMgYSBoaW50IG9ubHkuCiMgVGV4dCB0aGF0IGNhbWUgZnJvbSBhIGd1ZXN0IG9yIGZyb20gSHlwZXItVidzIG93biB3b3JkczogYXQgbW9zdCAkZm5fTWF4IGNoYXJhY3RlcnMsIG5vIGNvbnRyb2wgY2hhcmFjdGVycy4KZnVuY3Rpb24gQ29udmVydFRvLUd1ZXN0VGV4dCgkZm5fdiwgW2ludF0kZm5fTWF4KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fc2IgPSBOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlN0cmluZ0J1aWxkZXIKICAgIGZvcmVhY2ggKCRmbl9jaCBpbiAoW3N0cmluZ10kZm5fdikuVG9DaGFyQXJyYXkoKSkgewogICAgICAgIGlmIChbY2hhcl06OklzQ29udHJvbCgkZm5fY2gpIC1vciBbY2hhcl06OklzU3Vycm9nYXRlKCRmbl9jaCkpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fc2IuTGVuZ3RoIC1nZSAkZm5fTWF4KSB7IGJyZWFrIH0KICAgICAgICBbdm9pZF0kZm5fc2IuQXBwZW5kKCRmbl9jaCkKICAgIH0KICAgIHJldHVybiAkZm5fc2IuVG9TdHJpbmcoKS5UcmltKCkKfQoKIyBUaGUgZ3Vlc3QncyBrZXktdmFsdWUgaXRlbXMgYXMge0NvbnRhY3QsIEludHJpbnNpYywgR3Vlc3R9OiBuYW1lcyB0byBkYXRhLCBhdCBtb3N0IDY0IGl0ZW1zIGVhY2gsIGVhY2ggdmFsdWUgY3V0IGF0IDI1NgojIGNoYXJhY3RlcnMuIENvbnRhY3QgaXMgdHJ1ZSBvbmx5IHdoZW4gdGhlIEtleS1WYWx1ZSBQYWlyIEV4Y2hhbmdlIGludGVncmF0aW9uIHNlcnZpY2UgaXMgT0s7IG90aGVyd2lzZSBib3RoIGxpc3RzIGFyZSBlbXB0eS4KZnVuY3Rpb24gR2V0LUd1ZXN0S3ZwKCRmbl9WbSkgewogICAgJGZuX291dCA9IEB7IENvbnRhY3QgPSAkZmFsc2U7IEludHJpbnNpYyA9IEB7fTsgR3Vlc3QgPSBAe30gfQogICAgJGZuX3N2YyA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLk5hbWUpIC1jZXEgJ0tleS1WYWx1ZSBQYWlyIEV4Y2hhbmdlJyB9KQogICAgaWYgKCRmbl9zdmMuQ291bnQgLW5lIDEgLW9yIChDb252ZXJ0VG8tRW51bVRleHQgJGZuX3N2Y1swXS5QcmltYXJ5T3BlcmF0aW9uYWxTdGF0dXMpIC1uZSAnb2snKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9ucyA9ICdyb290XHZpcnR1YWxpemF0aW9uXHYyJwogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZCkKICAgICRmbl9jcyA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJGZuX25zIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLk5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKSAtY2VxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9rdnAgPSBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9jc1swXSAtUmVzdWx0Q2xhc3NOYW1lIE1zdm1fS3ZwRXhjaGFuZ2VDb21wb25lbnQpCiAgICBpZiAoJGZuX2t2cC5Db3VudCAtbHQgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fb3V0LkNvbnRhY3QgPSAkdHJ1ZQogICAgZm9yZWFjaCAoJGZuX3BhaXIgaW4gQChAKCdHdWVzdEludHJpbnNpY0V4Y2hhbmdlSXRlbXMnLCAnSW50cmluc2ljJyksIEAoJ0d1ZXN0RXhjaGFuZ2VJdGVtcycsICdHdWVzdCcpKSkgewogICAgICAgICRmbl9jb3VudCA9IDAKICAgICAgICBmb3JlYWNoICgkZm5feG1sIGluIEAoJGZuX2t2cFswXS4oJGZuX3BhaXJbMF0pKSkgewogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl94bWwgLW9yICRmbl9jb3VudCAtZ2UgNjQpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fY291bnQrKwogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX2QgPSBbeG1sXShbc3RyaW5nXSRmbl94bWwpCiAgICAgICAgICAgICAgICAkZm5fbiA9ICcnCiAgICAgICAgICAgICAgICAkZm5fdiA9ICcnCiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5fcHJvcCBpbiBAKCRmbl9kLklOU1RBTkNFLlBST1BFUlRZKSkgewogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnTmFtZScpIHsgJGZuX24gPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdEYXRhJykgeyAkZm5fdiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgIH0KICAgICAgICAgICAgICAgIGlmICgkZm5fbiAtbmUgJycgLWFuZCAkZm5fbi5MZW5ndGggLWxlIDI1NSkgeyAkZm5fb3V0WyRmbl9wYWlyWzFdXVskZm5fbl0gPSAoQ29udmVydFRvLUd1ZXN0VGV4dCAkZm5fdiAyNTYpIH0KICAgICAgICAgICAgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fb3V0Cn0KCiMgd2luZG93cywgbGludXggb3IgdW5rbm93bjogYSBoaW50IGZyb20gdGhlIGd1ZXN0J3Mgb3duIE9TIG5hbWUsIG5vdGhpbmcgbW9yZS4gT3V0IG9mIGNvbnRhY3QsIGl0IGlzIHVua25vd24uCmZ1bmN0aW9uIEdldC1HdWVzdE9zSGludCgkZm5fS3ZwKSB7CiAgICBpZiAoLW5vdCAkZm5fS3ZwLkNvbnRhY3QpIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICAkZm5fbmFtZSA9ICcnCiAgICBpZiAoJGZuX0t2cC5JbnRyaW5zaWMuQ29udGFpbnNLZXkoJ09TTmFtZScpKSB7ICRmbl9uYW1lID0gW3N0cmluZ10kZm5fS3ZwLkludHJpbnNpY1snT1NOYW1lJ10gfQogICAgaWYgKCRmbl9uYW1lLlN0YXJ0c1dpdGgoJ1dpbmRvd3MnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX0t2cC5JbnRyaW5zaWMuQ29udGFpbnNLZXkoJ1Byb2R1Y3RUeXBlJykpIHsgcmV0dXJuICd3aW5kb3dzJyB9CiAgICBpZiAoJGZuX25hbWUgLW5lICcnKSB7IHJldHVybiAnbGludXgnIH0KICAgIHJldHVybiAndW5rbm93bicKfQoKIyBUaGUgaGVscGVycyBvZiB0aGUgc3dpdGNoIGFuZCBhZGFwdGVyIHNjcmlwdHMgKFdQLU4pLiBWYXJpYWJsZXMgaGVyZSBnZXQgYW4gZm5fIHByZWZpeCBmcm9tIGdlbi5zaDsgY2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzLgoKIyBBIGhvc3QgdGhhdCBydW5zIHRoZSBDbHVzdGVyIHNlcnZpY2UgaXMgYSBmYWlsb3ZlciBjbHVzdGVyIG5vZGU6IGEgc3dpdGNoIG11c3QgaGF2ZSB0aGUgc2FtZSBuYW1lIG9uIGV2ZXJ5IG5vZGUsIHNvIG9uZSBpcyBub3QKIyByZW5hbWVkIG9yIHJlbW92ZWQgaGVyZSwgYW5kIGEgY3JlYXRlIHNheXMgdG8gbWFrZSB0aGUgc2FtZSBvbmUgb24gdGhlIG90aGVyIG5vZGVzLiBBIHNlcnZpY2UgdGhhdCBleGlzdHMgYnV0IGRvZXMgbm90IHJ1biAodGhlCiMgZmVhdHVyZSBpcyBpbnN0YWxsZWQsIG5vIGNsdXN0ZXIgaXMgam9pbmVkKSBpcyBub3QgYSBub2RlLgpmdW5jdGlvbiBUZXN0LUNsdXN0ZXJOb2RlIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDbHVzU3ZjIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICByZXR1cm4gKCRudWxsIC1uZSAkZm5fc3ZjIC1hbmQgW2ludF0kZm5fc3ZjLlN0YXR1cyAtZXEgNCkKfQoKIyBBIG5hbWUgdGhhdCBhIGNtZGxldCBjb3VsZCByZWFkIGFzIGEgcGF0dGVybiBuZXZlciByZWFjaGVzIG9uZS4gVGhlIHNlcnZlciByZWZ1c2VzIHRoZXNlIHRvbzsgdGhpcyBpcyB0aGUgc2Vjb25kIGNoZWNrLgpmdW5jdGlvbiBBc3NlcnQtUGxhaW5OYW1lKFtzdHJpbmddJGZuX05hbWUpIHsKICAgIGlmICgkZm5fTmFtZS5MZW5ndGggLWx0IDEgLW9yICRmbl9OYW1lLkxlbmd0aCAtZ3QgMTAwIC1vciAkZm5fTmFtZSAtbmUgJGZuX05hbWUuVHJpbSgpIC1vciAkZm5fTmFtZS5JbmRleE9mQW55KFtjaGFyW11dJyo/W11gXC86Ijw+fCcpIC1nZSAwKSB7CiAgICAgICAgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBuYW1lIGlzIG5vdCBvbmUgYSBzd2l0Y2ggb3IgYWRhcHRlciBjYW4gaGF2ZS4nCiAgICB9Cn0KCiMgVGhlIHN3aXRjaCB3aXRoIHRoaXMgbmFtZSwgb3RoZXIgdGhhbiB0aGUgb25lIHdpdGggJGZuX0V4Y2VwdElkLCBjb21wYXJlZCBhcyB0ZXh0IChhIHN3aXRjaCBuYW1lIGlzIG5vdCBjYXNlIHNlbnNpdGl2ZSkuCmZ1bmN0aW9uIFRlc3QtU3dpdGNoTmFtZVRha2VuKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0V4Y2VwdElkKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKSAtZXEgJGZuX0V4Y2VwdElkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKFtzdHJpbmddJGZuX3MuTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIFRoZSBzd2l0Y2ggYW4gYWRhcHRlciBpcyB0byBiZSBjb25uZWN0ZWQgdG86IGJ5IElELCBhbmQgaXRzIGFic2VuY2UgaXMgaXRzIG93biByZWZ1c2FsIChub3QgdGhlIGdlbmVyaWMgbm90X2ZvdW5kKS4KZnVuY3Rpb24gR2V0LVN3aXRjaE9yUmVmdXNlKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ3N3aXRjaF9taXNzaW5nJyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nIH0KICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ3N3aXRjaF9taXNzaW5nJyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQoKIyBXaGljaCBWTXMgaGF2ZSBhbiBhZGFwdGVyIG9uIHdoaWNoIHN3aXRjaC4gVGhlIGtleSBpcyB0aGUgc3dpdGNoJ3MgSUQgaW4gbG93ZXIgY2FzZTsgYW4gYWRhcHRlciB0aGF0IHJlcG9ydHMgbm8gc3dpdGNoIElEIGlzIGNvdW50ZWQKIyB1bmRlciAibmFtZTo8bG93ZXItY2FzZSBzd2l0Y2ggbmFtZT4iLiBUaGUgaG9zdCdzIG93biBhZGFwdGVycyAobWFuYWdlbWVudCBPUykgYXJlIG5vdCBWTXMuCmZ1bmN0aW9uIEdldC1Td2l0Y2hVc2UgewogICAgJGZuX3VzZSA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwpKSB7CiAgICAgICAgaWYgKChHZXQtUHJvcCAkZm5fYSAnSXNNYW5hZ2VtZW50T3MnKSAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICRmbl92bUlkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fYSAnVk1JZCcpCiAgICAgICAgJGZuX3NpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX2EgJ1N3aXRjaElkJykKICAgICAgICAkZm5fa2V5ID0gJycKICAgICAgICBpZiAoJGZuX3NpZCAtbmUgJycgLWFuZCAkZm5fc2lkIC1uZSAnMDAwMDAwMDAtMDAwMC0wMDAwLTAwMDAtMDAwMDAwMDAwMDAwJykgeyAkZm5fa2V5ID0gJGZuX3NpZCB9CiAgICAgICAgZWxzZWlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX2EgJ1N3aXRjaE5hbWUnKSkgLW5lICcnKSB7ICRmbl9rZXkgPSAnbmFtZTonICsgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9hICdTd2l0Y2hOYW1lJykpLlRvTG93ZXJJbnZhcmlhbnQoKSB9CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoLW5vdCAkZm5fdXNlLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl91c2VbJGZuX2tleV0gPSBAe30gfQogICAgICAgICRmbl91c2VbJGZuX2tleV1bJGZuX3ZtSWRdID0gJHRydWUKICAgIH0KICAgIHJldHVybiAkZm5fdXNlCn0KZnVuY3Rpb24gR2V0LVN3aXRjaFZtQ291bnQoJGZuX1VzZSwgJGZuX1N3KSB7CiAgICAkZm5faWRzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1N3LklkKSwgKCduYW1lOicgKyAoW3N0cmluZ10kZm5fU3cuTmFtZSkuVG9Mb3dlckludmFyaWFudCgpKSkpIHsKICAgICAgICBpZiAoJGZuX1VzZS5Db250YWluc0tleSgkZm5faykpIHsgZm9yZWFjaCAoJGZuX3YgaW4gQCgkZm5fVXNlWyRmbl9rXS5LZXlzKSkgeyAkZm5faWRzWyRmbl92XSA9ICR0cnVlIH0gfQogICAgfQogICAgcmV0dXJuIFtpbnRdJGZuX2lkcy5Db3VudAp9CgpmdW5jdGlvbiBDb252ZXJ0VG8tU3dpdGNoUm93KCRmbl9TdywgJGZuX1VzZSkgewogICAgJGZuX25vdGVzID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOb3RlcycpCiAgICBpZiAoJGZuX25vdGVzLkxlbmd0aCAtZ3QgMjU2KSB7ICRmbl9ub3RlcyA9ICRmbl9ub3Rlcy5TdWJzdHJpbmcoMCwgMjU2KSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fU3cuSWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fU3cuTmFtZQogICAgICAgIHR5cGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1N3LlN3aXRjaFR5cGUKICAgICAgICBib3VuZEFkYXB0ZXIgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbicpCiAgICAgICAgYWxsb3dNYW5hZ2VtZW50T1MgPSAoKEdldC1Qcm9wICRmbl9TdyAnQWxsb3dNYW5hZ2VtZW50T1MnKSAtZXEgJHRydWUpCiAgICAgICAgdm1Db3VudCA9IEdldC1Td2l0Y2hWbUNvdW50ICRmbl9Vc2UgJGZuX1N3CiAgICAgICAgbm90ZXMgPSAkZm5fbm90ZXMKICAgICAgICBlbWJlZGRlZFRlYW1pbmcgPSAoKEdldC1Qcm9wICRmbl9TdyAnRW1iZWRkZWRUZWFtaW5nRW5hYmxlZCcpIC1lcSAkdHJ1ZSkKICAgIH0KfQojIFdoYXQgdGhlIGF1ZGl0IGtlZXBzIG9mIGEgc3dpdGNoOiBpdHMgbmFtZSwga2luZCBhbmQgbm90ZXMuCmZ1bmN0aW9uIENvbnZlcnRUby1Td2l0Y2hBdWRpdCgkZm5fU3cpIHsKICAgIHJldHVybiAoQ29udmVydFRvLUF1ZGl0VGV4dCAoW29yZGVyZWRdQHsgbmFtZSA9IFtzdHJpbmddJGZuX1N3Lk5hbWU7IHR5cGUgPSAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9Tdy5Td2l0Y2hUeXBlKTsgbm90ZXMgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05vdGVzJykgfSkpCn0KCiMgQSBWTSdzIGFkYXB0ZXIgYXMgdGhlIGNvbnNvbGUgcmVhZHMgaXQuIFRoZSBWTEFOIGNvbWVzIGZyb20gaXRzIG93biBjbWRsZXQ7IHRoZSBndWFyZHMgYXJlIE9uT2ZmU3RhdGUgZW51bXMgcmVhZCBieSBuYW1lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTmljUm93KCRmbl9BZGFwdGVyKSB7CiAgICAkZm5fdmxhbiA9ICRudWxsCiAgICB0cnkgeyAkZm5fdmxhbiA9IEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXJWbGFuIC1WTU5ldHdvcmtBZGFwdGVyICRmbl9BZGFwdGVyIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5fdmxhbiA9ICRudWxsIH0KICAgICRmbl9zaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9BZGFwdGVyICdTd2l0Y2hJZCcpCiAgICBpZiAoJGZuX3NpZCAtZXEgJzAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMCcpIHsgJGZuX3NpZCA9ICcnIH0KICAgICRmbl9zd2l0Y2hOYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ1N3aXRjaE5hbWUnKQogICAgJGZuX21vZGUgPSAnJwogICAgJGZuX3ZsYW5JZCA9IDAKICAgIGlmICgkbnVsbCAtbmUgJGZuX3ZsYW4pIHsgJGZuX21vZGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX3ZsYW4uT3BlcmF0aW9uTW9kZTsgJGZuX3ZsYW5JZCA9IFtpbnRdKEdldC1Qcm9wICRmbl92bGFuICdBY2Nlc3NWbGFuSWQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoKFtzdHJpbmddJGZuX0FkYXB0ZXIuSWQpLlNwbGl0KCdcJylbLTFdKQogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9BZGFwdGVyLk5hbWUKICAgICAgICBzd2l0Y2hJZCA9ICRmbl9zaWQKICAgICAgICBzd2l0Y2hOYW1lID0gJGZuX3N3aXRjaE5hbWUKICAgICAgICBjb25uZWN0ZWQgPSAoJGZuX3N3aXRjaE5hbWUgLW5lICcnKQogICAgICAgIG1hYyA9IENvbnZlcnRUby1NYWNUZXh0ICRmbl9BZGFwdGVyLk1hY0FkZHJlc3MKICAgICAgICBkeW5hbWljTWFjID0gKChHZXQtUHJvcCAkZm5fQWRhcHRlciAnRHluYW1pY01hY0FkZHJlc3NFbmFibGVkJykgLWVxICR0cnVlKQogICAgICAgIHZsYW5Nb2RlID0gJGZuX21vZGUKICAgICAgICB2bGFuSWQgPSAkZm5fdmxhbklkCiAgICAgICAgbWFjU3Bvb2ZpbmcgPSAoKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ01hY0FkZHJlc3NTcG9vZmluZycpKSAtZXEgJ29uJykKICAgICAgICBkaGNwR3VhcmQgPSAoKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ0RoY3BHdWFyZCcpKSAtZXEgJ29uJykKICAgICAgICByb3V0ZXJHdWFyZCA9ICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkZm5fQWRhcHRlciAnUm91dGVyR3VhcmQnKSkgLWVxICdvbicpCiAgICB9Cn0KZnVuY3Rpb24gQ29udmVydFRvLU5pY0F1ZGl0KCRmbl9Sb3cpIHsKICAgIHJldHVybiAoQ29udmVydFRvLUF1ZGl0VGV4dCAkZm5fUm93KQp9CgojIEEgc3RhdGljIGFkZHJlc3MgaW4gdGhlIGZvcm0gdGhlIGNtZGxldCB0YWtlczogdHdlbHZlIGhleCBkaWdpdHMuIFRoZSBtdWx0aWNhc3QgYml0IGFuZCBhbGwgemVyb3MgYXJlIHJlZnVzZWQgaGVyZSBhcyB0aGUgc2VydmVyIGRvZXMuCmZ1bmN0aW9uIENvbnZlcnRUby1TdGF0aWNNYWMoW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2QgPSAkZm5fVGV4dC5SZXBsYWNlKCctJywgJycpLlJlcGxhY2UoJzonLCAnJykuVG9VcHBlckludmFyaWFudCgpCiAgICBpZiAoJGZuX2QgLW5vdG1hdGNoICdeWzAtOUEtRl17MTJ9JCcgLW9yICRmbl9kIC1lcSAnMDAwMDAwMDAwMDAwJyAtb3IgKChbQ29udmVydF06OlRvSW50MzIoJGZuX2QuU3Vic3RyaW5nKDAsIDIpLCAxNikgLWJhbmQgMSkgLWVxIDEpKSB7CiAgICAgICAgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBhZGRyZXNzIGlzIG5vdCBvbmUgYSB2aXJ0dWFsIG1hY2hpbmUgY2FuIGhhdmUuJwogICAgfQogICAgcmV0dXJuICRmbl9kCn0KCiMgR2VuIDEgVk1zIHRha2UgYW4gYWRhcHRlciBvbmx5IHdoaWxlIG9mZjsgYSBHZW4gMiBWTSB0YWtlcyBvbmUgd2hpbGUgb2ZmIG9yIHJ1bm5pbmcgKG5vdCBzYXZlZCBvciBwYXVzZWQsIHdoaWNoIEh5cGVyLVYgcmVmdXNlcykuCmZ1bmN0aW9uIEFzc2VydC1OaWNBZGRSZW1vdmUoJGZuX1ZtKSB7CiAgICBpZiAoW2ludF0kZm5fVm0uR2VuZXJhdGlvbiAtZXEgMikgeyBBc3NlcnQtVm1TdGF0ZSAkZm5fVm0gQCgnb2ZmJywgJ3J1bm5pbmcnKSB9IGVsc2UgeyBBc3NlcnQtVm1PZmYgJGZuX1ZtIH0KfQoKIyBFeHRlcm5hbCB2aXJ0dWFsIHN3aXRjaGVzIChXUC1YKS4gQW4gZXh0ZXJuYWwgc3dpdGNoIGJpbmRzIGEgcGh5c2ljYWwgYWRhcHRlciBhbmQgc2hhcmVzIGl0IHdpdGggdGhlIGhvc3QsIHNvIGEgY2hhbmdlIG9mIG9uZSBjYW4gY3V0IHRoZQojIGhvc3Qgb2ZmIGl0cyBvd24gbmV0d29yay4gRXZlcnkgc2NyaXB0IHRoYXQgdG91Y2hlcyBvbmUgaXMgYSBob3N0cnVuIGNoYW5nZSBjbGllbnQgKGhvc3RydW4vc3JjL2NoYW5nZS50eHQpOiB0aGUgd2F5IGJhY2sgaXMgYXJtZWQKIyBmaXJzdCwgb24gdGhlIGNvbXB1dGVyLCBhbmQgYSBTWVNURU0gdGFzayBwdXRzIHRoZSBzd2l0Y2ggYmFjayB1bmxlc3Mgc29tZWJvZHkga2VlcHMgdGhlIGNoYW5nZS4gVGhpcyBmaWxlIGlzIGNhcnJpZWQgb25seSBieSB0aGUgc2NyaXB0cwojIHdob3NlIGJvZHkgc3RhcnRzIHdpdGggIiMgQGZuX2NoYW5nZSIsIGFuZCBieSB0aGUgcnVubmVyIGZpbGUgdGhhdCB0YXNrIHJ1bnMuIEl0IGRlZmluZXMgUmVzdG9yZS1DaGFuZ2VTdGF0ZSBhbmQgVGVzdC1DaGFuZ2VQcm9iZSwgd2hpY2gKIyB0aGUgcnVubmVyIGNhbGxzLCBhbmQgdGhlIHJlZnVzYWxzIHRoYXQgYXJlIG1hZGUgYmVmb3JlIGFueXRoaW5nIGlzIGFybWVkIG9yIGNoYW5nZWQuCiMKIyBWYXJpYWJsZXMgaGVyZSBnZXQgYW4gZm5fIHByZWZpeCBmcm9tIGdlbi5zaDsgY2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzLgoKIyAtLS0tIHRoZSByZXF1ZXN0IC0tLS0KIyBUaGUgd2luZG93IHRoZSBob3N0IHdhaXRzIGZvciB0aGUga2VlcDogMTgwIHRvIDMwMCBzZWNvbmRzLCBoZWxkIG9uIHRoZSBob3N0LiBUaGUgc2VydmVyJ3Mgb3duIGJvdW5kcyBhcmUgdGhlIHNhbWU7IHRoaXMgaXMgdGhlIHNlY29uZCBjaGVjay4KZnVuY3Rpb24gR2V0LUV4dGVybmFsV2luZG93KCRmbl9WYWx1ZSkgewogICAgJGZuX24gPSAwCiAgICBpZiAoLW5vdCBbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fVmFsdWUsIFtyZWZdJGZuX24pIC1vciAkZm5fbiAtbHQgMTgwIC1vciAkZm5fbiAtZ3QgMzAwKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgd2luZG93IGlzIDE4MCB0byAzMDAgc2Vjb25kcy4nIH0KICAgIHJldHVybiAkZm5fbgp9CgojIC0tLS0gd2hhdCBpcyBvbiB0aGUgY29tcHV0ZXIgLS0tLQojIEEgcGh5c2ljYWwgYWRhcHRlciBieSBpdHMgaW50ZXJmYWNlIEdVSUQsIG5ldmVyIGJ5IGl0cyBuYW1lIG9yIGEgcGF0dGVybi4gVGhlIGJyYWNlcyBvZiB0aGUgR1VJRCBhcmUgbm90IHBhcnQgb2YgaXQuCmZ1bmN0aW9uIEdldC1FeHRlcm5hbE5pYyhbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRmbl9JZC5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgU3RvcC1XaXRoICdhZGFwdGVyX21pc3NpbmcnICdUaGUgbmV0d29yayBhZGFwdGVyIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nIH0KICAgICRmbl9mb3VuZCA9IEAoKQogICAgdHJ5IHsKICAgICAgICAkZm5fZm91bmQgPSBAKEdldC1OZXRBZGFwdGVyIC1QaHlzaWNhbCAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXShHZXQtUHJvcCAkXyAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl9nLlRvU3RyaW5nKCkgfSkKICAgIH0gY2F0Y2ggeyAkZm5fZm91bmQgPSBAKCkgfQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ2FkYXB0ZXJfbWlzc2luZycgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgaXMgbm90IHRoZXJlIGFueSBtb3JlLiBSZWFkIHRoZSBsaXN0IGFnYWluLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEZpbmQtTmljQnlHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLlRyaW0oJ3snLCAnfScpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX24gaW4gQChHZXQtTmV0QWRhcHRlciAtUGh5c2ljYWwgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fbiAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl9nLlRvU3RyaW5nKCkpIHsgcmV0dXJuICRmbl9uIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIEZpbmQtTmljQnlEZXNjcmlwdGlvbihbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICBpZiAoJGZuX0Rlc2MgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1OZXRBZGFwdGVyIC1QaHlzaWNhbCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9uICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpKS5FcXVhbHMoJGZuX0Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmbl9uIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CgojIFdoZXRoZXIgYSBzd2l0Y2ggaG9sZHMgdGhlIGFkYXB0ZXIgKGJ5IHdoYXQgSHlwZXItViBjYWxscyBpdCksIGFsb25lIG9yIGFzIG9uZSBvZiBzZXZlcmFsLgpmdW5jdGlvbiBUZXN0LVN3aXRjaE9uTmljKCRmbl9TdywgW3N0cmluZ10kZm5fRGVzYykgewogICAgaWYgKCRmbl9EZXNjIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkuRXF1YWxzKCRmbl9EZXNjLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1Qcm9wICRmbl9TdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9ucycpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9kKS5FcXVhbHMoJGZuX0Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBHZXQtU3dpdGNoZXNPbk5pYyhbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICAkZm5fb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgewogICAgICAgIGlmIChUZXN0LVN3aXRjaE9uTmljICRmbl9zICRmbl9EZXNjKSB7ICRmbl9vdXQgKz0gJGZuX3MgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyBBIHN3aXRjaCB0aGUgd2F5IHRoZSByZXZlcnQgbmVlZHMgdG8gcmVhZCBpdCBiYWNrOiBieSB3aGF0IGl0IGlzLCBub3QgYnkgd2hhdCBpdCB3YXMgY2FsbGVkLgpmdW5jdGlvbiBHZXQtRXh0ZXJuYWxTd2l0Y2hTdGF0ZSgkZm5fU3cpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX1N3KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fU3cuSWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fU3cuTmFtZQogICAgICAgIHR5cGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1N3LlN3aXRjaFR5cGUKICAgICAgICBuaWNEZXNjID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKQogICAgICAgIGFsbG93TWFuYWdlbWVudE9TID0gKChHZXQtUHJvcCAkZm5fU3cgJ0FsbG93TWFuYWdlbWVudE9TJykgLWVxICR0cnVlKQogICAgICAgIG5vdGVzID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOb3RlcycpCiAgICB9Cn0KCiMgVGhlIHNlcnZlciB0aGUgYWdlbnRzIGFyZSBjb25uZWN0ZWQgdG8gbm93OiBhZGRyZXNzIGFuZCBwb3J0IG9mIGVhY2ggZXN0YWJsaXNoZWQgY29ubmVjdGlvbiBvZiB0aGVpciBwcm9jZXNzZXMuCmZ1bmN0aW9uIEdldC1Ib3N0UGVlcnMgewogICAgJGZuX3BlZXJzID0gQCgpCiAgICAkZm5faWRzID0gQChHZXQtUHJvY2VzcyAtTmFtZSAnZWFzeXJtbS1hZ2VudCcsICdtZXNoYWdlbnQnLCAnRWFzeVBhdGNoLkFnZW50JyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IEZvckVhY2gtT2JqZWN0IHsgJF8uSWQgfSkKICAgIGlmICgkZm5faWRzLkNvdW50IC1lcSAwKSB7IHJldHVybiAkZm5fcGVlcnMgfQogICAgZm9yZWFjaCAoJGZuX2MgaW4gQChHZXQtTmV0VENQQ29ubmVjdGlvbiAtU3RhdGUgRXN0YWJsaXNoZWQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmbl9pZHMgLWNvbnRhaW5zIFtpbnRdJGZuX2MuT3duaW5nUHJvY2VzcyAtYW5kICRmbl9jLlJlbW90ZUFkZHJlc3MgLW5vdGluIEAoJzEyNy4wLjAuMScsICc6OjEnKSkgewogICAgICAgICAgICAkZm5fa2V5ID0gW3N0cmluZ10kZm5fYy5SZW1vdGVBZGRyZXNzICsgJzonICsgW3N0cmluZ10kZm5fYy5SZW1vdGVQb3J0CiAgICAgICAgICAgIGlmICgkZm5fcGVlcnMgLW5vdGNvbnRhaW5zICRmbl9rZXkpIHsgJGZuX3BlZXJzICs9ICRmbl9rZXkgfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fcGVlcnMKfQpmdW5jdGlvbiBUZXN0LVBlZXJSZWFjaChbc3RyaW5nXSRmbl9QZWVyKSB7CiAgICAkZm5faSA9ICRmbl9QZWVyLkxhc3RJbmRleE9mKCc6JykKICAgICRmbl9jbGllbnQgPSBOZXctT2JqZWN0IFN5c3RlbS5OZXQuU29ja2V0cy5UY3BDbGllbnQKICAgIHRyeSB7CiAgICAgICAgJGZuX3Rhc2sgPSAkZm5fY2xpZW50LkNvbm5lY3RBc3luYygkZm5fUGVlci5TdWJzdHJpbmcoMCwgJGZuX2kpLCBbaW50XSRmbl9QZWVyLlN1YnN0cmluZygkZm5faSArIDEpKQogICAgICAgIHJldHVybiAoJGZuX3Rhc2suV2FpdCg1MDAwKSAtYW5kICRmbl9jbGllbnQuQ29ubmVjdGVkKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfSBmaW5hbGx5IHsKICAgICAgICAkZm5fY2xpZW50LkRpc3Bvc2UoKQogICAgfQp9CiMgVHJ1ZSB3aGVuIHRoZSBjb21wdXRlciByZWFjaGVzIGF0IGxlYXN0IG9uZSBvZiBpdHMgc2VydmVyJ3MgYWRkcmVzc2VzIG5vdy4gJGZuX1RyaWVzIGlzIGhvdyBtYW55IHRpbWVzIGl0IGxvb2tzLCB0aHJlZSBzZWNvbmRzIGFwYXJ0OiByaWdodAojIGFmdGVyIGEgc3dpdGNoIGlzIG1hZGUgb3IgbW92ZWQgdGhlIGFkYXB0ZXIgdGFrZXMgYSBmZXcgc2Vjb25kcyB0byBjb21lIGJhY2ssIGFuZCBhIGxvb2sgdGhhdCBmYWlscyBhdCBvbmNlIGlzIG5vdCB0aGUgZW5kIG9mIGl0LgpmdW5jdGlvbiBUZXN0LUhvc3RSZWFjaGVzKCRmbl9QZWVycywgW2ludF0kZm5fVHJpZXMgPSAxKSB7CiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl9UcmllczsgJGZuX2krKykgewogICAgICAgIGZvcmVhY2ggKCRmbl9wZWVyIGluIEAoJGZuX1BlZXJzKSkgewogICAgICAgICAgICBpZiAoVGVzdC1QZWVyUmVhY2ggKFtzdHJpbmddJGZuX3BlZXIpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5faSAtbHQgJGZuX1RyaWVzIC0gMSkgeyBTdGFydC1TbGVlcCAtU2Vjb25kcyAzIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFRoZSBpbnRlcmZhY2VzIHRoZSBjb21wdXRlcidzIG93biBjb25uZWN0aW9ucyB0byBpdHMgc2VydmVyIGxlYXZlIGJ5LgpmdW5jdGlvbiBHZXQtUmVhY2hJbnRlcmZhY2VzKCRmbl9QZWVycykgewogICAgJGZuX291dCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3BlZXIgaW4gQCgkZm5fUGVlcnMpKSB7CiAgICAgICAgJGZuX3RleHQgPSBbc3RyaW5nXSRmbl9wZWVyCiAgICAgICAgJGZuX2FkZHJlc3MgPSAkZm5fdGV4dC5TdWJzdHJpbmcoMCwgJGZuX3RleHQuTGFzdEluZGV4T2YoJzonKSkKICAgICAgICBmb3JlYWNoICgkZm5fciBpbiBAKEZpbmQtTmV0Um91dGUgLVJlbW90ZUlQQWRkcmVzcyAkZm5fYWRkcmVzcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2l4ID0gR2V0LVByb3AgJGZuX3IgJ0ludGVyZmFjZUluZGV4JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9peCAtYW5kICRmbl9vdXQgLW5vdGNvbnRhaW5zIFtpbnRdJGZuX2l4KSB7ICRmbl9vdXQgKz0gW2ludF0kZm5faXggfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fb3V0Cn0KCiMgQW4gYWRkcmVzcyBnaXZlbiBieSBhIERIQ1Agc2VydmVyIG9uIHRoZSBpbnRlcmZhY2UuCmZ1bmN0aW9uIFRlc3QtSW50ZXJmYWNlRGhjcChbaW50XSRmbl9JZkluZGV4KSB7CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkZm5fYSAnUHJlZml4T3JpZ2luJykpIC1lcSAnZGhjcCcgLW9yIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRmbl9hICdTdWZmaXhPcmlnaW4nKSkgLWVxICdkaGNwJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIGFkZHJlc3NlcywgdGhlIGRlZmF1bHQgZ2F0ZXdheSBhbmQgdGhlIG5hbWUgc2VydmVycyBhbiBpbnRlcmZhY2Ugd2FzIHNldCB1cCB3aXRoIGJ5IGhhbmQgKElQdjQpLCBzbyB0aGF0IHRoZXkgY2FuIGJlIHB1dCBiYWNrLgpmdW5jdGlvbiBHZXQtRXh0ZXJuYWxJcENvbmZpZyhbaW50XSRmbl9JZkluZGV4KSB7CiAgICAkZm5fYWRkcmVzc2VzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1BZGRyZXNzRmFtaWx5IElQdjQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRmbl9hICdQcmVmaXhPcmlnaW4nKSkgLW5lICdtYW51YWwnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYWRkcmVzc2VzICs9ICwoW29yZGVyZWRdQHsgYWRkcmVzcyA9IFtzdHJpbmddJGZuX2EuSVBBZGRyZXNzOyBwcmVmaXggPSBbaW50XSRmbl9hLlByZWZpeExlbmd0aCB9KQogICAgfQogICAgJGZuX2dhdGV3YXkgPSAnJwogICAgZm9yZWFjaCAoJGZuX3IgaW4gQChHZXQtTmV0Um91dGUgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1EZXN0aW5hdGlvblByZWZpeCAnMC4wLjAuMC8wJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoW3N0cmluZ10kZm5fci5OZXh0SG9wIC1uZSAnMC4wLjAuMCcpIHsgJGZuX2dhdGV3YXkgPSBbc3RyaW5nXSRmbl9yLk5leHRIb3AgfQogICAgfQogICAgJGZuX2RucyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2QgaW4gQChHZXQtRG5zQ2xpZW50U2VydmVyQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUFkZHJlc3NGYW1pbHkgSVB2NCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1Qcm9wICRmbl9kICdTZXJ2ZXJBZGRyZXNzZXMnKSkgeyAkZm5fZG5zICs9IFtzdHJpbmddJGZuX3MgfQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGFkZHJlc3NlcyA9IEAoJGZuX2FkZHJlc3Nlcyk7IGdhdGV3YXkgPSAkZm5fZ2F0ZXdheTsgZG5zID0gQCgkZm5fZG5zKSB9Cn0KCiMgVGhlIFdpbmRvd3MgYWRhcHRlciBvZiBhIGhvc3QgYWRhcHRlciBvZiBhIHN3aXRjaCwgZm91bmQgYnkgd2hhdCBpdCBJUzogdGhlIGRldmljZSBHVUlEIEh5cGVyLVYgZ2l2ZXMgdGhlIGhvc3QgYWRhcHRlciBpcyB0aGUgaW50ZXJmYWNlCiMgR1VJRCBvZiBpdHMgdmlydHVhbCBFdGhlcm5ldCBhZGFwdGVyLiBUaGUgbmFtZSAidkV0aGVybmV0ICg8bmFtZT4pIiBpcyB0aGUgc2Vjb25kIGxvb2sgb25seSwgZm9yIGFuIGFkYXB0ZXIgdGhhdCBjYXJyaWVzIG5vIEdVSUQ7IGEKIyByZW5hbWVkIHZFdGhlcm5ldCBhZGFwdGVyIGlzIGZvdW5kIGJ5IGl0cyBHVUlEIGFuZCBuZXZlciBsb3N0LiAkbnVsbCB3aGVuIG5laXRoZXIgZmluZHMgaXQuCmZ1bmN0aW9uIEZpbmQtSG9zdE5pYygkZm5fQWRhcHRlcikgewogICAgJGZuX2FsbCA9IEAoR2V0LU5ldEFkYXB0ZXIgLUluY2x1ZGVIaWRkZW4gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICAkZm5fZGV2ID0gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9BZGFwdGVyICdEZXZpY2VJZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fZGV2IC1uZSAnJykgewogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluICRmbl9hbGwpIHsKICAgICAgICAgICAgaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fbiAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl9kZXYpIHsgcmV0dXJuICRmbl9uIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FudCA9ICd2RXRoZXJuZXQgKCcgKyBbc3RyaW5nXSRmbl9BZGFwdGVyLk5hbWUgKyAnKScKICAgIGZvcmVhY2ggKCRmbl9uIGluICRmbl9hbGwpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX24uTmFtZSkuRXF1YWxzKCRmbl93YW50LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZm5fbiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQoKIyBUaGUgaG9zdCdzIG93biBhZGFwdGVycyBvbiBhIHN3aXRjaCAodGhlIHZpcnR1YWwgRXRoZXJuZXQgYWRhcHRlcnMgdGhlIGhvc3QgaGFzIG9uIGl0KTogdGhlIGludGVyZmFjZSBlYWNoIGlzLCBpdHMgVkxBTiBhbmQgaXRzIERIQ1AuCiMgcmVzb2x2ZWQgaXMgZmFsc2UgZm9yIGFuIGFkYXB0ZXIgd2hvc2UgaW50ZXJmYWNlIGNvdWxkIG5vdCBiZSBmb3VuZDogaXQgaXMgbmV2ZXIgbGVmdCBvdXQsIHRoZSByZWZ1c2FscyBhc2sgZm9yIGl0LgpmdW5jdGlvbiBHZXQtU3dpdGNoSG9zdEFkYXB0ZXJzKCRmbl9TdykgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGlmICgkbnVsbCAtZXEgJGZuX1N3KSB7IHJldHVybiAkZm5fcm93cyB9CiAgICAkZm5fc2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9Tdy5JZAogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1NYW5hZ2VtZW50T1MpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9hICdTd2l0Y2hJZCcpKSAtbmUgJGZuX3NpZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX21vZGUgPSAnJwogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl92bGFuID0gSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlclZsYW4gLVZNTmV0d29ya0FkYXB0ZXIgJGZuX2EgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdmxhbikgeyAkZm5fbW9kZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fdmxhbi5PcGVyYXRpb25Nb2RlIH0KICAgICAgICB9IGNhdGNoIHsgJGZuX21vZGUgPSAndW5rbm93bicgfQogICAgICAgICRmbl9pZHggPSAwCiAgICAgICAgJGZuX2huID0gRmluZC1Ib3N0TmljICRmbl9hCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faG4pIHsgJGZuX2lkeCA9IFtpbnRdJGZuX2huLmlmSW5kZXggfQogICAgICAgICRmbl9yb3dzICs9ICwoW29yZGVyZWRdQHsgbmFtZSA9IFtzdHJpbmddJGZuX2EuTmFtZTsgZGV2aWNlSWQgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2EgJ0RldmljZUlkJykpLlRyaW0oJ3snLCAnfScpLlRvTG93ZXJJbnZhcmlhbnQoKTsgaWZJbmRleCA9ICRmbl9pZHg7IHJlc29sdmVkID0gKCRmbl9pZHggLWd0IDApOyB2bGFuID0gKCRmbl9tb2RlIC1uZSAnJyAtYW5kICRmbl9tb2RlIC1uZSAndW50YWdnZWQnKTsgZGhjcCA9ICgkZm5faWR4IC1ndCAwIC1hbmQgKFRlc3QtSW50ZXJmYWNlRGhjcCAkZm5faWR4KSkgfSkKICAgIH0KICAgIHJldHVybiAkZm5fcm93cwp9CgojIFdoZXRoZXIgdGhlIGFkYXB0ZXIgaXMgcGFydCBvZiBhIHRlYW0sIG9yIHRoZSBzd2l0Y2ggaXMgdGVhbWVkIChhIHN3aXRjaC1lbWJlZGRlZCB0ZWFtLCBvciBtb3JlIHRoYW4gb25lIGFkYXB0ZXIpLgpmdW5jdGlvbiBUZXN0LU5pY1RlYW1lZCgkZm5fTmljLCAkZm5fU3cpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX05pYykgewogICAgICAgICRmbl9kZXNjID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX05pYyAnSW50ZXJmYWNlRGVzY3JpcHRpb24nKQogICAgICAgICRmbl9tZW1iZXJzID0gQCgpCiAgICAgICAgdHJ5IHsgJGZuX21lbWJlcnMgPSBAKEdldC1OZXRMYmZvVGVhbU1lbWJlciAtRXJyb3JBY3Rpb24gU3RvcCkgfSBjYXRjaCB7ICRmbl9tZW1iZXJzID0gQCgpIH0KICAgICAgICBmb3JlYWNoICgkZm5fbSBpbiAkZm5fbWVtYmVycykgewogICAgICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9tICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpKS5FcXVhbHMoJGZuX2Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICB9CiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9TdykgewogICAgICAgIGlmICgoR2V0LVByb3AgJGZuX1N3ICdFbWJlZGRlZFRlYW1pbmdFbmFibGVkJykgLWVxICR0cnVlKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKEAoR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb25zJykuQ291bnQgLWd0IDEpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQoKIyBXaGF0IGRlY2lkZXMgd2hldGhlciB0aGUgY2hhbmdlIG1heSBiZSBtYWRlLiAkZm5fTmljIGlzIHRoZSBhZGFwdGVyIHRoYXQgd2lsbCBiZSBib3VuZCAob3IgJG51bGwpLCAkZm5fU3cgdGhlIHN3aXRjaCB0aGF0IGlzIGNoYW5nZWQgKG9yCiMgJG51bGwgb24gYSBjcmVhdGlvbikuIFRoZSBpbnRlcmZhY2VzIGEgY2hhbmdlICJhZmZlY3RzIiBhcmUgdGhlIGFkYXB0ZXIncyBhbmQgdGhlIGhvc3QncyBvd24gYWRhcHRlcnMgb24gdGhlIHN3aXRjaC4KZnVuY3Rpb24gR2V0LUV4dGVybmFsRmFjdHMoJGZuX05pYywgJGZuX1N3KSB7CiAgICAkZm5fYWZmZWN0ZWQgPSBAKCkKICAgICRmbl91bnJlc29sdmVkID0gMAogICAgJGZuX2RoY3AgPSAkZmFsc2UKICAgICRmbl92bGFuID0gJGZhbHNlCiAgICBpZiAoJG51bGwgLW5lICRmbl9OaWMpIHsKICAgICAgICAkZm5fYWZmZWN0ZWQgKz0gW2ludF0kZm5fTmljLmlmSW5kZXgKICAgICAgICBpZiAoW2ludF0oR2V0LVByb3AgJGZuX05pYyAnVmxhbklEJykgLWd0IDApIHsgJGZuX3ZsYW4gPSAkdHJ1ZSB9CiAgICAgICAgaWYgKFRlc3QtSW50ZXJmYWNlRGhjcCAoW2ludF0kZm5fTmljLmlmSW5kZXgpKSB7ICRmbl9kaGNwID0gJHRydWUgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtU3dpdGNoSG9zdEFkYXB0ZXJzICRmbl9TdykpIHsKICAgICAgICBpZiAoW2ludF0kZm5faC5pZkluZGV4IC1ndCAwKSB7ICRmbl9hZmZlY3RlZCArPSBbaW50XSRmbl9oLmlmSW5kZXggfSBlbHNlIHsgJGZuX3VucmVzb2x2ZWQrKyB9CiAgICAgICAgaWYgKCRmbl9oLnZsYW4pIHsgJGZuX3ZsYW4gPSAkdHJ1ZSB9CiAgICAgICAgaWYgKCRmbl9oLmRoY3ApIHsgJGZuX2RoY3AgPSAkdHJ1ZSB9CiAgICB9CiAgICAkZm5fcGVlcnMgPSBAKEdldC1Ib3N0UGVlcnMpCiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBjbHVzdGVyID0gKFRlc3QtQ2x1c3Rlck5vZGUpCiAgICAgICAgdGVhbWVkID0gKFRlc3QtTmljVGVhbWVkICRmbl9OaWMgJGZuX1N3KQogICAgICAgIHZsYW4gPSAkZm5fdmxhbgogICAgICAgIGRoY3AgPSAkZm5fZGhjcAogICAgICAgIG1hbmFnZW1lbnRPcyA9ICgkbnVsbCAtZXEgJGZuX1N3IC1vciAoR2V0LVByb3AgJGZuX1N3ICdBbGxvd01hbmFnZW1lbnRPUycpIC1lcSAkdHJ1ZSkKICAgICAgICBwZWVycyA9IEAoJGZuX3BlZXJzKQogICAgICAgIHJlYWNoID0gQChHZXQtUmVhY2hJbnRlcmZhY2VzICRmbl9wZWVycykKICAgICAgICBhZmZlY3RlZCA9IEAoJGZuX2FmZmVjdGVkKQogICAgICAgIHVucmVzb2x2ZWQgPSAkZm5fdW5yZXNvbHZlZAogICAgfQp9CgojIFRoZSByZWZ1c2FscywgaW4gdGhpcyBvcmRlciwgZWFjaCBtYWRlIGJlZm9yZSBhbnl0aGluZyBpcyBhcm1lZCBvciBjaGFuZ2VkLiBBIGNoYW5nZSBvZiBhIG5hbWUgb3Igbm90ZXMgb25seSAoJGZuX05ldHdvcmsgZmFsc2UpIGNhbm5vdAojIG1vdmUgdGhlIGhvc3QncyBhZGRyZXNzIG9yIGl0cyByb3V0ZSwgc28gaXQgaXMgcmVmdXNlZCBvbmx5IG9uIGEgY2x1c3RlciBub2RlIG9yIGEgdGVhbWVkIHN3aXRjaC4KZnVuY3Rpb24gQXNzZXJ0LUV4dGVybmFsU2FmZSgkZm5fRmFjdHMsIFtib29sXSRmbl9OZXR3b3JrKSB7CiAgICBpZiAoJGZuX0ZhY3RzLmNsdXN0ZXIpIHsgU3RvcC1XaXRoICdjbHVzdGVyZWRfaG9zdCcgJ1RoaXMgY29tcHV0ZXIgaXMgYSBjbHVzdGVyIG5vZGUsIHdoZXJlIGEgc3dpdGNoIG11c3QgYmUgdGhlIHNhbWUgb24gZXZlcnkgbm9kZS4gQ2hhbmdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmICgkZm5fRmFjdHMudGVhbWVkKSB7IFN0b3AtV2l0aCAnbmljX3RlYW1lZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgaXMgcGFydCBvZiBhIHRlYW0sIG9yIHRoZSBzd2l0Y2ggaXMgdGVhbWVkLiBBIHRlYW0gaXMgbm90IGNoYW5nZWQgaGVyZS4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmICgtbm90ICRmbl9OZXR3b3JrKSB7IHJldHVybiB9CiAgICBpZiAoJGZuX0ZhY3RzLnZsYW4pIHsgU3RvcC1XaXRoICdtYW5hZ2VtZW50X3ZsYW4nICdUaGUgaG9zdCcncyBvd24gYWRkcmVzcyBpcyBvbiBhIFZMQU4uIEEgc3dpdGNoIHRoYXQgdGFrZXMgdGhhdCBhZGFwdGVyIGNhbiBjdXQgdGhlIGhvc3Qgb2ZmIGl0cyBuZXR3b3JrLCBzbyBpdCBpcyBub3QgY2hhbmdlZCBoZXJlLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKCRmbl9GYWN0cy5kaGNwKSB7IFN0b3AtV2l0aCAnbWFuYWdlbWVudF9kaGNwJyAnVGhlIGhvc3QnJ3Mgb3duIGFkZHJlc3MgY29tZXMgZnJvbSBhIERIQ1Agc2VydmVyLiBBIHN3aXRjaCB0aGF0IHRha2VzIHRoYXQgYWRhcHRlciBjYW4gY2hhbmdlIHRoZSBhZGRyZXNzLCBzbyBpdCBpcyBub3QgY2hhbmdlZCBoZXJlLiBHaXZlIHRoZSBhZGFwdGVyIGEgZml4ZWQgYWRkcmVzcywgb3IgdXNlIGFub3RoZXIgYWRhcHRlci4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmICgtbm90ICRmbl9GYWN0cy5tYW5hZ2VtZW50T3MpIHsgU3RvcC1XaXRoICdtYW5hZ2VtZW50X29zX29mZicgJ1RoZSBzd2l0Y2ggaXMgbm90IHNoYXJlZCB3aXRoIHRoZSBob3N0LiBBIHN3aXRjaCBvZiB0aGF0IGtpbmQgaXMgbm90IGNoYW5nZWQgaGVyZS4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmIChAKCRmbl9GYWN0cy5wZWVycykuQ291bnQgLWVxIDApIHsgU3RvcC1XaXRoICdyZWFjaF91bmtub3duJyAnVGhlIGNvbXB1dGVyIGNhbm5vdCBzYXkgd2hpY2ggbmV0d29yayBhZGFwdGVyIHJlYWNoZXMgdGhlIEVhc3lSTU0gc2VydmVyLCBzbyBpdCBjYW5ub3QgdGVsbCB3aGV0aGVyIHRoZSBjaGFuZ2Ugd291bGQgY3V0IGl0IG9mZi4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICMgYSByb3V0ZSB0aGF0IGNhbm5vdCBiZSByZWFkLCBvciBhIGhvc3QgYWRhcHRlciB3aG9zZSBpbnRlcmZhY2UgY2Fubm90IGJlIGZvdW5kLCBpcyBub3QgInNhZmUiOiB0aGUgY2hhbmdlIGlzIG5vdCBtYWRlIG9uIGEgZ3Vlc3MKICAgIGlmIChAKCRmbl9GYWN0cy5yZWFjaCkuQ291bnQgLWVxIDApIHsgU3RvcC1XaXRoICdyZWFjaF91bmtub3duJyAnVGhlIGNvbXB1dGVyIGtub3dzIGl0cyBjb25uZWN0aW9ucyB0byB0aGUgRWFzeVJNTSBzZXJ2ZXIgYnV0IGNhbm5vdCByZWFkIHdoaWNoIG5ldHdvcmsgYWRhcHRlciB0aGV5IGxlYXZlIGJ5LCBzbyBpdCBjYW5ub3QgdGVsbCB3aGV0aGVyIHRoZSBjaGFuZ2Ugd291bGQgY3V0IGl0IG9mZi4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmIChbaW50XSRmbl9GYWN0cy51bnJlc29sdmVkIC1ndCAwKSB7IFN0b3AtV2l0aCAncmVhY2hfdW5rbm93bicgJ1RoZSBjb21wdXRlciBjYW5ub3QgdGVsbCB3aGljaCBuZXR3b3JrIGludGVyZmFjZSBvbmUgb2YgdGhlIHN3aXRjaCcncyBvd24gYWRhcHRlcnMgaXMsIHNvIGl0IGNhbm5vdCB0ZWxsIHdoZXRoZXIgdGhlIGNoYW5nZSB3b3VsZCBjdXQgaXQgb2ZmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgZm9yZWFjaCAoJGZuX2kgaW4gQCgkZm5fRmFjdHMucmVhY2gpKSB7CiAgICAgICAgaWYgKEAoJGZuX0ZhY3RzLmFmZmVjdGVkKSAtY29udGFpbnMgW2ludF0kZm5faSkgeyBTdG9wLVdpdGggJ3JlYWNoZWRfb3Zlcl9uaWMnICdUaGlzIGNvbXB1dGVyIHJlYWNoZXMgRWFzeVJNTSBvdmVyIHRoZSBuZXR3b3JrIGFkYXB0ZXIgdGhhdCB0aGUgY2hhbmdlIG1vdmVzLiBVc2UgYW5vdGhlciBhZGFwdGVyLCBvciBjaGFuZ2UgaXQgZnJvbSB0aGUgY29tcHV0ZXIgaXRzZWxmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgfQp9CgojIC0tLS0gd2hhdCBpcyBzYXZlZCBiZWZvcmUgdGhlIGNoYW5nZSwgYW5kIHdoYXQgdGhlIGNoYW5nZSBuZWVkcyB0byBiZSBwdXQgYmFjayAtLS0tCiMgT25lIGFkYXB0ZXIncyByZWNvcmQ6IHRoZSBhZGFwdGVyIGJ5IGl0cyBHVUlEIGFuZCBpdHMgbmFtZSB0byBIeXBlci1WLCB3aGV0aGVyIGEgc3dpdGNoIGhvbGRzIGl0IG5vdywgYW5kIHRoZSBhZGRyZXNzZXMgaXQgd2FzIHNldCB1cCB3aXRoLgpmdW5jdGlvbiBOZXctRXh0ZXJuYWxOaWNSZWNvcmQoJGZuX05pYykgewogICAgJGZuX2Rlc2MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fTmljICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpCiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBndWlkID0gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9OaWMgJ0ludGVyZmFjZUd1aWQnKSkuVHJpbSgneycsICd9JykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgZGVzYyA9ICRmbl9kZXNjCiAgICAgICAgZnJlZSA9IChAKEdldC1Td2l0Y2hlc09uTmljICRmbl9kZXNjKS5Db3VudCAtZXEgMCkKICAgICAgICBpcCA9IChHZXQtRXh0ZXJuYWxJcENvbmZpZyAoW2ludF0kZm5fTmljLmlmSW5kZXgpKQogICAgfQp9CiMgJGZuX1N3IGlzIHRoZSBzd2l0Y2ggYXMgaXQgaXMgYmVmb3JlIChvciAkbnVsbCksICRmbl9OaWMgdGhlIGFkYXB0ZXIgdGhhdCB3aWxsIGJlIGJvdW5kIChvciAkbnVsbCkuIFNtYWxsIGFuZCBwbGFpbjogaXQgaXMga2VwdCBpbiB0aGUgcmVjb3JkLgpmdW5jdGlvbiBOZXctRXh0ZXJuYWxTYXZlZChbc3RyaW5nXSRmbl9BY3Rpb24sICRmbl9TdywgJGZuX05pYywgJGZuX0ZhY3RzLCBbc3RyaW5nXSRmbl9OZXdOYW1lKSB7CiAgICAkZm5faWRzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgeyAkZm5faWRzICs9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpIH0KICAgICRmbl9uaWNzID0gQCgpCiAgICBpZiAoJG51bGwgLW5lICRmbl9OaWMpIHsgJGZuX25pY3MgKz0gLChOZXctRXh0ZXJuYWxOaWNSZWNvcmQgJGZuX05pYykgfQogICAgJGZuX2hvc3RJcHMgPSBAKCkKICAgIGlmICgkbnVsbCAtbmUgJGZuX1N3KSB7CiAgICAgICAgJGZuX29sZCA9IEZpbmQtTmljQnlEZXNjcmlwdGlvbiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCAoJG51bGwgLWVxICRmbl9OaWMgLW9yIChbc3RyaW5nXSRmbl9vbGQuSW50ZXJmYWNlRGVzY3JpcHRpb24pIC1uZSAoW3N0cmluZ10kZm5fTmljLkludGVyZmFjZURlc2NyaXB0aW9uKSkpIHsgJGZuX25pY3MgKz0gLChOZXctRXh0ZXJuYWxOaWNSZWNvcmQgJGZuX29sZCkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LVN3aXRjaEhvc3RBZGFwdGVycyAkZm5fU3cpKSB7CiAgICAgICAgICAgIGlmIChbaW50XSRmbl9oLmlmSW5kZXggLWxlIDApIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5faG9zdElwcyArPSAsKFtvcmRlcmVkXUB7IG5hbWUgPSBbc3RyaW5nXSRmbl9oLm5hbWU7IGRldmljZUlkID0gW3N0cmluZ10kZm5faC5kZXZpY2VJZDsgaXAgPSAoR2V0LUV4dGVybmFsSXBDb25maWcgKFtpbnRdJGZuX2guaWZJbmRleCkpIH0pCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAga2luZCA9ICdleHRlcm5hbF9zd2l0Y2gnCiAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgIGV4aXN0aW5nSWRzID0gQCgkZm5faWRzKQogICAgICAgIHN3aXRjaCA9IChHZXQtRXh0ZXJuYWxTd2l0Y2hTdGF0ZSAkZm5fU3cpCiAgICAgICAgbmV3TmFtZSA9ICRmbl9OZXdOYW1lCiAgICAgICAgY3JlYXRlZElkID0gJycKICAgICAgICBuaWNzID0gQCgkZm5fbmljcykKICAgICAgICBob3N0SXBzID0gQCgkZm5faG9zdElwcykKICAgICAgICBwZWVycyA9IEAoJGZuX0ZhY3RzLnBlZXJzKQogICAgfQp9CgojIFdyaXRlcyBvbmUgbW9yZSB2YWx1ZSBpbnRvIHRoZSBzYXZlZCBzdGF0ZSBvZiB0aGUgb3BlbiBjaGFuZ2UsIHVuZGVyIHRoZSBjaGFuZ2UgbG9jaywgd2hpbGUgdGhlIGNoYW5nZSBpcyBhcm1lZC4KZnVuY3Rpb24gU2V0LUNoYW5nZVNhdmVkVmFsdWUoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fTmFtZSwgJGZuX1ZhbHVlKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSAtb3IgW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykgLW5lICdhcm1lZCcpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UucmV2ZXJ0LnNhdmVkICRmbl9OYW1lICRmbl9WYWx1ZQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgIHJldHVybiAkdHJ1ZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQp9CgojIEFybXMgdGhlIHdheSBiYWNrIGJlZm9yZSBhbnl0aGluZyBpcyBhbHRlcmVkIChob3N0cnVuIEluc3RhbGwtQ2hhbmdlUmV2ZXJ0KTogdGhlIHNhdmVkIHN0YXRlIGlzIHdyaXR0ZW4sIGEgU1lTVEVNIHRhc2sgaXMgc2V0IHRvIHB1dAojIGl0IGJhY2sgYXQgdGhlIGRlYWRsaW5lLCBhbmQgdGhlIGRyeSBydW4gcHJvdmVzIHRoZSB0YXNrIGNhbi4gQW55IHJlZnVzYWwgbGVhdmVzIHRoZSBjb21wdXRlciBhcyBpdCB3YXMuIFRoZSBydW5uZXIncyB0ZXh0IGFuZAojIFNIQS0yNTYgY29tZSBmcm9tIHRoZSBzY3JpcHQgdGhhdCBjYWxscyAodGhleSBhcmUgaXRzIGNvbnN0YW50cykuCmZ1bmN0aW9uIE9wZW4tRXh0ZXJuYWxDaGFuZ2UoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbaW50XSRmbl9XaW5kb3csICRmbl9TYXZlZCwgW3N0cmluZ1tdXSRmbl9TZXR0bGVkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEpIHsKICAgICRmbl9yID0gSW5zdGFsbC1DaGFuZ2VSZXZlcnQgJGZuX09wSWQgJ2h5cGVydicgJGZuX0FjdGlvbiAkZm5fV2luZG93ICRmbl9TYXZlZCBAKCd2bW1zJykgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU2V0dGxlZAogICAgaWYgKC1ub3QgJGZuX3Iub2spIHsKICAgICAgICBpZiAoJGZuX3IuY29kZSAtZXEgJ3JldmVydF9wZW5kaW5nJykgeyBTdG9wLVdpdGggJ3JldmVydF9wZW5kaW5nJyAnVGhpcyBjb21wdXRlciBoYXMgYSBjaGFuZ2UgdGhhdCBpcyBub3QgeWV0IGtlcHQuIEtlZXAgaXQgb3IgcHV0IGl0IGJhY2sgZmlyc3QuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJyB9CiAgICAgICAgaWYgKCRmbl9yLmNvZGUgLWVxICdhbHJlYWR5X3N0YXJ0ZWQnKSB7IFN0b3AtV2l0aCAnYWxyZWFkeV9zdGFydGVkJyAnVGhpcyBjaGFuZ2Ugd2FzIHN0YXJ0ZWQgYWxyZWFkeS4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICAgICAkZm5fd2h5ID0gW3N0cmluZ10kZm5fci5yZWFzb24KICAgICAgICBpZiAoW3N0cmluZ10kZm5fci5kZXRhaWwgLW5lICcnKSB7ICRmbl93aHkgPSAkZm5fd2h5ICsgJzogJyArIFtzdHJpbmddJGZuX3IuZGV0YWlsIH0KICAgICAgICBTdG9wLVdpdGggJ3JldmVydF91bmF2YWlsYWJsZScgKCdUaGUgY2hhbmdlIGNhbm5vdCBiZSBtYWRlIHNhZmUgb24gdGhpcyBjb21wdXRlciAoJyArICRmbl93aHkgKyAnKSwgc28gaXQgd2FzIG5vdCBtYWRlLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgb3BJZCA9ICRmbl9PcElkOyBzdGF0ZSA9ICdhcm1lZCc7IGRlYWRsaW5lVXRjID0gW3N0cmluZ10kZm5fci5kZWFkbGluZVV0Yzsgd2luZG93U2Vjb25kcyA9ICRmbl9XaW5kb3cgfQp9CiMgQSBjaGFuZ2UgdGhhdCBmYWlsZWQgYWZ0ZXIgaXQgd2FzIGFybWVkIGlzIHB1dCBiYWNrIGF0IG9uY2UsIHdpdGhvdXQgd2FpdGluZyBmb3IgdGhlIGRlYWRsaW5lLgpmdW5jdGlvbiBTdG9wLUV4dGVybmFsRmFpbGVkKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX01lc3NhZ2UpIHsKICAgIHRyeSB7ICRudWxsID0gSW52b2tlLUNoYW5nZVJldmVydE5vdyAkZm5fT3BJZCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBTdG9wLVdpdGggJ2NoYW5nZV9mYWlsZWQnICgnVGhlIGNoYW5nZSBmYWlsZWQgYW5kIGlzIGJlaW5nIHB1dCBiYWNrOiAnICsgJGZuX01lc3NhZ2UpCn0KIyBBIHN3aXRjaCBhcyB0aGUgY2hhbmdlIGxlZnQgaXQsIHJlYWQgYnkgaXRzIElEOiBpdHMgdHlwZSwgaXRzIGFkYXB0ZXIgYW5kIGl0cyBzaGFyaW5nIHdpdGggdGhlIGhvc3QuCmZ1bmN0aW9uIEFzc2VydC1FeHRlcm5hbEFwcGxpZWQoJGZuX1N3LCBbc3RyaW5nXSRmbl9UeXBlLCBbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fU3cuU3dpdGNoVHlwZSkgLW5lICRmbl9UeXBlKSB7IHRocm93ICdIeXBlci1WIGRpZCBub3QgY2hhbmdlIHRoZSB0eXBlIG9mIHRoZSBzd2l0Y2guJyB9CiAgICBpZiAoJGZuX1R5cGUgLWVxICdleHRlcm5hbCcpIHsKICAgICAgICBpZiAoLW5vdCAoW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkuRXF1YWxzKCRmbl9EZXNjLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHRocm93ICdIeXBlci1WIGRpZCBub3QgYmluZCB0aGUgc3dpdGNoIHRvIHRoZSBhZGFwdGVyLicgfQogICAgICAgIGlmICgoR2V0LVByb3AgJGZuX1N3ICdBbGxvd01hbmFnZW1lbnRPUycpIC1uZSAkdHJ1ZSkgeyB0aHJvdyAnVGhlIHN3aXRjaCBpcyBub3Qgc2hhcmVkIHdpdGggdGhlIGhvc3QuJyB9CiAgICB9Cn0KIyBBIHN3aXRjaCBieSBpdHMgSUQgZm9yIHRoZSBjb2RlIHRoYXQgcnVucyBhZnRlciB0aGUgY2hhbmdlIGlzIGFybWVkIChhbmQgZm9yIHRoZSB3YXkgYmFjayk6IGEgc3dpdGNoIHRoYXQgaXMgbm90IHRoZXJlIFRIUk9XUywgc28gdGhhdCB0aGUKIyBjYWxsZXIncyBjYXRjaCBwdXRzIHRoZSBjaGFuZ2UgYmFjayBhdCBvbmNlLiBHZXQtVGFyZ2V0U3dpdGNoIGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCBhbmQgZXhpdCBjb2RlIDAsIHdoaWNoIHdvdWxkIHNraXAgdGhhdC4KZnVuY3Rpb24gR2V0LUFybWVkU3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyB0aHJvdyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZS4nIH0KICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyB0aHJvdyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZS4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQojIFdhaXRzIGZvciB0aGUgc3dpdGNoIHRvIHNob3cgYSB0eXBlIChIeXBlci1WIGFuc3dlcnMgYmVmb3JlIGl0IGhhcyBmaW5pc2hlZCksIHRoZW4gcmV0dXJucyBpdC4gQSBzd2l0Y2ggdGhhdCBuZXZlciBzaG93cyB1cCB0aHJvd3MuCmZ1bmN0aW9uIEdldC1TZXR0bGVkU3dpdGNoKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9UeXBlLCBbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICAkZm5fc3cgPSAkbnVsbAogICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAyMDsgJGZuX2krKykgewogICAgICAgICRmbl9zdyA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX3N3ID0gR2V0LUFybWVkU3dpdGNoICRmbl9JZCB9IGNhdGNoIHsgJGZuX3N3ID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N3KSB7IFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwOyBjb250aW51ZSB9CiAgICAgICAgJGZuX2dvb2QgPSAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3cuU3dpdGNoVHlwZSkgLWVxICRmbl9UeXBlKQogICAgICAgIGlmICgkZm5fZ29vZCAtYW5kICRmbl9UeXBlIC1lcSAnZXh0ZXJuYWwnKSB7ICRmbl9nb29kID0gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9uJykpLkVxdWFscygkZm5fRGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSB9CiAgICAgICAgaWYgKCRmbl9nb29kKSB7IGJyZWFrIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgfQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3cpIHsgdGhyb3cgJ1RoZSB2aXJ0dWFsIHN3aXRjaCBpcyBub3QgdGhlcmUuJyB9CiAgICByZXR1cm4gJGZuX3N3Cn0KCiMgLS0tLSB0aGUgd2F5IGJhY2sgKHdoYXQgdGhlIFNZU1RFTSB0YXNrIHJ1bnMpIC0tLS0KIyBQdXRzIGFuIGFkYXB0ZXIncyBvciBhIGhvc3QgYWRhcHRlcidzIGhhbmQtbWFkZSBhZGRyZXNzZXMgYmFjayB3aGVyZSB0aGV5IGFyZSBtaXNzaW5nLiBSZXR1cm5zIHRoZSBlcnJvcnMuCmZ1bmN0aW9uIFJlc3RvcmUtSXBDb25maWcoW2ludF0kZm5fSWZJbmRleCwgJGZuX0lwKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICBpZiAoJGZuX0lmSW5kZXggLWxlIDAgLW9yICRudWxsIC1lcSAkZm5fSXApIHsgcmV0dXJuICRmbl9lcnJvcnMgfQogICAgJGZuX2hhdmUgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LU5ldElQQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUFkZHJlc3NGYW1pbHkgSVB2NCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJGZuX2hhdmVbW3N0cmluZ10kZm5fYS5JUEFkZHJlc3NdID0gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQCgkZm5fSXAuYWRkcmVzc2VzKSkgewogICAgICAgIGlmICgkZm5faGF2ZS5Db250YWluc0tleShbc3RyaW5nXSRmbl9hLmFkZHJlc3MpKSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgeyAkbnVsbCA9IE5ldy1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1JUEFkZHJlc3MgKFtzdHJpbmddJGZuX2EuYWRkcmVzcykgLVByZWZpeExlbmd0aCAoW2ludF0kZm5fYS5wcmVmaXgpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5fZXJyb3JzICs9ICgnYWRkcmVzcyAnICsgW3N0cmluZ10kZm5fYS5hZGRyZXNzICsgJyBub3QgcHV0IGJhY2s6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgfQogICAgaWYgKFtzdHJpbmddJGZuX0lwLmdhdGV3YXkgLW5lICcnKSB7CiAgICAgICAgJGZuX2hhdmVHYXRld2F5ID0gQChHZXQtTmV0Um91dGUgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1EZXN0aW5hdGlvblByZWZpeCAnMC4wLjAuMC8wJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uTmV4dEhvcCAtZXEgW3N0cmluZ10kZm5fSXAuZ2F0ZXdheSB9KS5Db3VudCAtZ3QgMAogICAgICAgIGlmICgtbm90ICRmbl9oYXZlR2F0ZXdheSkgewogICAgICAgICAgICB0cnkgeyAkbnVsbCA9IE5ldy1OZXRSb3V0ZSAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLURlc3RpbmF0aW9uUHJlZml4ICcwLjAuMC4wLzAnIC1OZXh0SG9wIChbc3RyaW5nXSRmbl9JcC5nYXRld2F5KSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2Vycm9ycyArPSAoJ2dhdGV3YXkgJyArIFtzdHJpbmddJGZuX0lwLmdhdGV3YXkgKyAnIG5vdCBwdXQgYmFjazogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAgICAgfQogICAgfQogICAgaWYgKEAoJGZuX0lwLmRucykuQ291bnQgLWd0IDApIHsKICAgICAgICB0cnkgeyBTZXQtRG5zQ2xpZW50U2VydmVyQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLVNlcnZlckFkZHJlc3NlcyBAKCRmbl9JcC5kbnMgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9lcnJvcnMgKz0gKCduYW1lIHNlcnZlcnMgbm90IHB1dCBiYWNrOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoJGZuX0lwLmFkZHJlc3NlcykpIHsKICAgICAgICBpZiAoQChHZXQtTmV0SVBBZGRyZXNzIC1JbnRlcmZhY2VJbmRleCAkZm5fSWZJbmRleCAtSVBBZGRyZXNzIChbc3RyaW5nXSRmbl9hLmFkZHJlc3MpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyAkZm5fZXJyb3JzICs9ICgnYWRkcmVzcyAnICsgW3N0cmluZ10kZm5fYS5hZGRyZXNzICsgJyBpcyBub3QgdGhlcmUgYWZ0ZXIgdGhlIHJlc3RvcmUnKSB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Vycm9ycwp9CgojIEEgY3JlYXRpb24gaXMgdW5kb25lIGJ5IHJlbW92aW5nIHdoYXQgaXQgbWFkZTogdGhlIHN3aXRjaCBmb3VuZCBieSB0aGUgSUQgdGhlIHNjcmlwdCByZWNvcmRlZCwgYW5kIGFsc28gYW55IHN3aXRjaCB0aGF0IGRpZCBub3QgZXhpc3QKIyBhdCBhcm1pbmcgYW5kIGhvbGRzIHRoZSBhZGFwdGVyIG9yIGhhcyB0aGUgbmV3IG5hbWUgKHRoZSBzY3JpcHQgbWF5IGhhdmUgYmVlbiBjdXQgYmVmb3JlIGl0IHJlY29yZGVkIHRoZSBJRCkuCmZ1bmN0aW9uIFJlc3RvcmUtRXh0ZXJuYWxDcmVhdGUoJGZuX1NhdmVkKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICAkZm5fZXhpc3RpbmcgPSBAKEdldC1Qcm9wICRmbl9TYXZlZCAnZXhpc3RpbmdJZHMnIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfIH0pCiAgICAkZm5fY3JlYXRlZElkID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1NhdmVkICdjcmVhdGVkSWQnKQogICAgJGZuX25ld05hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU2F2ZWQgJ25ld05hbWUnKQogICAgJGZuX2Rlc2NzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1Qcm9wICRmbl9TYXZlZCAnbmljcycpKSB7ICRmbl9kZXNjcyArPSBbc3RyaW5nXSRmbl9uLmRlc2MgfQogICAgJGZuX21hZGUgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zdyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fc3cuSWQKICAgICAgICBpZiAoJGZuX2V4aXN0aW5nIC1jb250YWlucyAkZm5faWQpIHsgY29udGludWUgfQogICAgICAgICMgdGhlIElEIHRoZSBzY3JpcHQgcmVjb3JkZWQgaXMgdGhlIG9uZSBzd2l0Y2ggdGhpcyB1bmRvZXM7IG9ubHkgd2hlbiB0aGUgc2NyaXB0IHdhcyBjdXQgYmVmb3JlIGl0IHJlY29yZGVkIHRoZSBJRCBpcyBhIHN3aXRjaCB0aGF0CiAgICAgICAgIyBpcyBuZXcgc2luY2UgYXJtaW5nIGFuZCBoYXMgdGhlIG5ldyBuYW1lLCBvciBob2xkcyB0aGUgYWRhcHRlciwgdGFrZW4gZm9yIGl0CiAgICAgICAgJGZuX2hpdCA9ICgkZm5fY3JlYXRlZElkIC1uZSAnJyAtYW5kICRmbl9pZCAtZXEgJGZuX2NyZWF0ZWRJZCkKICAgICAgICBpZiAoJGZuX2NyZWF0ZWRJZCAtZXEgJycpIHsKICAgICAgICAgICAgaWYgKCRmbl9uZXdOYW1lIC1uZSAnJyAtYW5kIChbc3RyaW5nXSRmbl9zdy5OYW1lKS5FcXVhbHMoJGZuX25ld05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgJGZuX2hpdCA9ICR0cnVlIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX2Rlc2NzKSB7IGlmIChUZXN0LVN3aXRjaE9uTmljICRmbl9zdyAkZm5fZCkgeyAkZm5faGl0ID0gJHRydWUgfSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5faGl0KSB7ICRmbl9tYWRlWyRmbl9pZF0gPSAkZm5fc3cgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoJGZuX21hZGUuS2V5cykpIHsKICAgICAgICB0cnkgeyBIeXBlci1WXFJlbW92ZS1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX21hZGVbJGZuX2lkXSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9lcnJvcnMgKz0gKCdzd2l0Y2ggJyArICRmbl9pZCArICcgd2FzIG5vdCByZW1vdmVkOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKCRmbl9tYWRlLktleXMpKSB7CiAgICAgICAgaWYgKEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkIChbZ3VpZF0kZm5faWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyAkZm5fZXJyb3JzICs9ICgnc3dpdGNoICcgKyAkZm5faWQgKyAnIGlzIHN0aWxsIHRoZXJlIGFmdGVyIHRoZSByZXN0b3JlJykgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX2Rlc2NzKSB7CiAgICAgICAgaWYgKEAoR2V0LVN3aXRjaGVzT25OaWMgJGZuX2QpLkNvdW50IC1ndCAwKSB7ICRmbl9lcnJvcnMgKz0gKCdhZGFwdGVyICcgKyAkZm5fZCArICcgaXMgc3RpbGwgaGVsZCBieSBhIHN3aXRjaCBhZnRlciB0aGUgcmVzdG9yZScpIH0KICAgIH0KICAgIHJldHVybiAkZm5fZXJyb3JzCn0KCiMgQSBjaGFuZ2Ugb3IgYSByZW1vdmFsIG9mIGEgc3dpdGNoIHRoYXQgZXhpc3RlZCBpcyB1bmRvbmUgYnkgbWFraW5nIHRoYXQgc3dpdGNoIGFzIGl0IHdhczogcmVhZCBiYWNrIGJ5IGl0cyBJRCwgYW5kIGJ5IHRoZSBhZGFwdGVyIGl0IGhlbGQKIyAoYSBzd2l0Y2ggdGhhdCB3YXMgcmVtb3ZlZCBoYXMgYSBuZXcgSUQgd2hlbiBpdCBpcyBtYWRlIGFnYWluLCBhbmQgYSBzd2l0Y2ggY2hhbmdlZCBoYWxmIHdheSBtYXkgaG9sZCB0aGUgYWRhcHRlciB3aXRob3V0IGJlaW5nIGV4dGVybmFsKS4KZnVuY3Rpb24gUmVzdG9yZS1FeHRlcm5hbEV4aXN0aW5nKCRmbl9TYXZlZCkgewogICAgJGZuX2Vycm9ycyA9IEAoKQogICAgJGZuX2JlZm9yZSA9IEdldC1Qcm9wICRmbl9TYXZlZCAnc3dpdGNoJwogICAgaWYgKCRudWxsIC1lcSAkZm5fYmVmb3JlKSB7IHJldHVybiBAKCd0aGUgc2F2ZWQgc3RhdGUgaGFzIG5vIHN3aXRjaCcpIH0KICAgICRmbl9pZCA9IFtzdHJpbmddJGZuX2JlZm9yZS5pZAogICAgJGZuX3R5cGUgPSBbc3RyaW5nXSRmbl9iZWZvcmUudHlwZQogICAgJGZuX2Rlc2MgPSBbc3RyaW5nXSRmbl9iZWZvcmUubmljRGVzYwogICAgJGZuX3N3ID0gJG51bGwKICAgICRmbl9ieUlkID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgKFtndWlkXSRmbl9pZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2J5SWQuQ291bnQgLWVxIDEpIHsgJGZuX3N3ID0gJGZuX2J5SWRbMF0gfQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3cpIHsKICAgICAgICBpZiAoJGZuX3R5cGUgLW5lICdleHRlcm5hbCcgLW9yICRmbl9kZXNjIC1lcSAnJykgeyByZXR1cm4gQCgnc3dpdGNoICcgKyAkZm5faWQgKyAnIGlzIGdvbmUgYW5kIHdhcyBub3QgYW4gZXh0ZXJuYWwgc3dpdGNoLCBzbyBpdCBpcyBub3QgbWFkZSBhZ2FpbicpIH0KICAgICAgICAjIEEgc3dpdGNoIGFscmVhZHkgb24gdGhlIGFkYXB0ZXIgaXMgdGhpcyByZXN0b3JlJ3Mgb3duIHdvcmsgZnJvbSBhbiBlYXJsaWVyIHBhc3Mgb3IgcnVuIHdoZW4gaXQgaXMgZXh0ZXJuYWwgYW5kIGNhcnJpZXMgdGhlIHJlY29yZGVkCiAgICAgICAgIyBuYW1lOiB0aGUgc3dpdGNoIHRoYXQgd2FzIG1hZGUgYWdhaW4gaGFzIGEgZnJlc2ggSUQsIHNvIGl0IGlzIG5vdCBmb3VuZCBieSB0aGUgcmVjb3JkZWQgb25lLCBhbmQgdGhlIHdheSBiYWNrIG11c3QgYmUgaWRlbXBvdGVudCAoaXRzCiAgICAgICAgIyBvd24gcmV0cnksIGFuZCB0aGUgdGFzayBydW5uaW5nIG9uY2UgbW9yZSwgYm90aCBydW4gaXQgdHdpY2UpLiBTdWNoIGEgc3dpdGNoIGlzIGFkb3B0ZWQgYW5kIHJlYWQgYmFjayBiZWxvdy4gQSBzd2l0Y2ggd2l0aCBhbnkgb3RoZXIKICAgICAgICAjIG5hbWUgaXMgc29tZWJvZHkgZWxzZSdzIGFuZCBpcyBuZXZlciB0YWtlbiBvdmVyIChpdCBpcyBub3QgcmVuYW1lZCBvciByZW1vdmVkKS4KICAgICAgICBmb3JlYWNoICgkZm5fb3RoZXIgaW4gQChHZXQtU3dpdGNoZXNPbk5pYyAkZm5fZGVzYykpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX290aGVyLlN3aXRjaFR5cGUpIC1lcSAnZXh0ZXJuYWwnIC1hbmQgKFtzdHJpbmddJGZuX290aGVyLk5hbWUpLkVxdWFscyhbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyAkZm5fc3cgPSAkZm5fb3RoZXI7IGJyZWFrIH0KICAgICAgICAgICAgcmV0dXJuIEAoJ2FkYXB0ZXIgJyArICRmbl9kZXNjICsgJyBpcyBoZWxkIGJ5IHN3aXRjaCAnICsgW3N0cmluZ10kZm5fb3RoZXIuTmFtZSArICcsIHdoaWNoIGlzIG5vdCB0aGUgc3dpdGNoIHRoYXQgd2FzIGNoYW5nZWQsIHNvIHN3aXRjaCAnICsgW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUgKyAnIHdhcyBub3QgbWFkZSBhZ2FpbicpCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N3KSB7CiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fc3cgPSBIeXBlci1WXE5ldy1WTVN3aXRjaCAtTmFtZSAoW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIC1OZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24gJGZuX2Rlc2MgLUFsbG93TWFuYWdlbWVudE9TICR0cnVlIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgICAgIH0gY2F0Y2ggeyByZXR1cm4gQCgnc3dpdGNoICcgKyBbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSArICcgd2FzIG5vdCBtYWRlIGFnYWluOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fbm93SWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3N3LklkCiAgICB0cnkgewogICAgICAgIGlmICgkZm5fdHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3cuU3dpdGNoVHlwZSkgLW5lICdleHRlcm5hbCcgLW9yIC1ub3QgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9uJykpLkVxdWFscygkZm5fZGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSAtb3IgKEdldC1Qcm9wICRmbl9zdyAnQWxsb3dNYW5hZ2VtZW50T1MnKSAtbmUgKFtib29sXSRmbl9iZWZvcmUuYWxsb3dNYW5hZ2VtZW50T1MpKSB7CiAgICAgICAgICAgICAgICBIeXBlci1WXFNldC1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX3N3IC1OZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24gJGZuX2Rlc2MgLUFsbG93TWFuYWdlbWVudE9TIChbYm9vbF0kZm5fYmVmb3JlLmFsbG93TWFuYWdlbWVudE9TKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgICAgICB9CiAgICAgICAgfSBlbHNlaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX3N3LlN3aXRjaFR5cGUpIC1uZSAkZm5fdHlwZSkgewogICAgICAgICAgICAkZm5fd2FudCA9ICdQcml2YXRlJwogICAgICAgICAgICBpZiAoJGZuX3R5cGUgLWVxICdpbnRlcm5hbCcpIHsgJGZuX3dhbnQgPSAnSW50ZXJuYWwnIH0KICAgICAgICAgICAgSHlwZXItVlxTZXQtVk1Td2l0Y2ggLVZNU3dpdGNoICRmbl9zdyAtU3dpdGNoVHlwZSAkZm5fd2FudCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIH0KICAgIH0gY2F0Y2ggeyAkZm5fZXJyb3JzICs9ICgndGhlIHN3aXRjaCB0eXBlIHdhcyBub3QgcHV0IGJhY2s6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgJGZuX3N3ID0gR2V0LVNldHRsZWRTd2l0Y2ggJGZuX25vd0lkICRmbl90eXBlICRmbl9kZXNjCiAgICB0cnkgewogICAgICAgIGlmICgtbm90IChbc3RyaW5nXSRmbl9zdy5OYW1lKS5FcXVhbHMoW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgSHlwZXItVlxSZW5hbWUtVk1Td2l0Y2ggLVZNU3dpdGNoICRmbl9zdyAtTmV3TmFtZSAoW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zdyAnTm90ZXMnKSkgLW5lIFtzdHJpbmddJGZuX2JlZm9yZS5ub3RlcykgeyBIeXBlci1WXFNldC1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX3N3IC1Ob3RlcyAoW3N0cmluZ10kZm5fYmVmb3JlLm5vdGVzKSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICB9IGNhdGNoIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBuYW1lIG9yIHRoZSBub3RlcyB3ZXJlIG5vdCBwdXQgYmFjazogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAjIHJlYWQgaXQgYmFjazogYnkgSUQsIGFuZCBieSB0aGUgYWRhcHRlcgogICAgJGZuX3N3ID0gR2V0LVNldHRsZWRTd2l0Y2ggJGZuX25vd0lkICRmbl90eXBlICRmbl9kZXNjCiAgICAkZm5fciA9IEdldC1FeHRlcm5hbFN3aXRjaFN0YXRlICRmbl9zdwogICAgaWYgKCRmbl9yLnR5cGUgLW5lICRmbl90eXBlKSB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgc3dpdGNoIGlzICcgKyBbc3RyaW5nXSRmbl9yLnR5cGUgKyAnLCBpdCB3YXMgJyArICRmbl90eXBlKSB9CiAgICBpZiAoJGZuX3IubmFtZSAtY25lIFtzdHJpbmddJGZuX2JlZm9yZS5uYW1lKSB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgc3dpdGNoIGlzIGNhbGxlZCAnICsgW3N0cmluZ10kZm5fci5uYW1lICsgJywgaXQgd2FzIGNhbGxlZCAnICsgW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIH0KICAgIGlmICgkZm5fci5ub3RlcyAtY25lIFtzdHJpbmddJGZuX2JlZm9yZS5ub3RlcykgeyAkZm5fZXJyb3JzICs9ICd0aGUgbm90ZXMgYXJlIG5vdCBhcyB0aGV5IHdlcmUnIH0KICAgIGlmICgkZm5fdHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgIGlmICgkZm5fci5uaWNEZXNjIC1jbmUgJGZuX2Rlc2MpIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBzd2l0Y2ggaG9sZHMgYWRhcHRlciAnICsgW3N0cmluZ10kZm5fci5uaWNEZXNjICsgJywgaXQgaGVsZCAnICsgJGZuX2Rlc2MpIH0KICAgICAgICBpZiAoJGZuX3IuYWxsb3dNYW5hZ2VtZW50T1MgLW5lIFtib29sXSRmbl9iZWZvcmUuYWxsb3dNYW5hZ2VtZW50T1MpIHsgJGZuX2Vycm9ycyArPSAndGhlIHNoYXJpbmcgd2l0aCB0aGUgaG9zdCBpcyBub3QgYXMgaXQgd2FzJyB9CiAgICAgICAgZm9yZWFjaCAoJGZuX290aGVyIGluIEAoR2V0LVN3aXRjaGVzT25OaWMgJGZuX2Rlc2MpKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9vdGhlci5JZCkgLW5lICRmbl9ub3dJZCkgeyAkZm5fZXJyb3JzICs9ICgnYWRhcHRlciAnICsgJGZuX2Rlc2MgKyAnIGlzIGFsc28gaGVsZCBieSBzd2l0Y2ggJyArIFtzdHJpbmddJGZuX290aGVyLk5hbWUpIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1Qcm9wICRmbl9TYXZlZCAnbmljcycpKSB7CiAgICAgICAgIyBhbiBhZGFwdGVyIHRoYXQgd2FzIGZyZWUgYmVmb3JlIGFuZCBpcyBib3VuZCB0byB0aGlzIHN3aXRjaCBhZnRlciBhIGNvbnZlcnNpb24gbXVzdCBiZSBmcmVlIGFnYWluCiAgICAgICAgaWYgKCRmbl90eXBlIC1uZSAnZXh0ZXJuYWwnIC1hbmQgW2Jvb2xdJGZuX24uZnJlZSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fb3RoZXIgaW4gQChHZXQtU3dpdGNoZXNPbk5pYyAoW3N0cmluZ10kZm5fbi5kZXNjKSkpIHsgJGZuX2Vycm9ycyArPSAoJ2FkYXB0ZXIgJyArIFtzdHJpbmddJGZuX24uZGVzYyArICcgaXMgc3RpbGwgaGVsZCBieSBzd2l0Y2ggJyArIFtzdHJpbmddJGZuX290aGVyLk5hbWUpIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Vycm9ycwp9CgojIFRoZSBhZGFwdGVycycgYWRkcmVzc2VzOiBhbiBhZGFwdGVyIHRoYXQgd2FzIGZyZWUgaXMgc2V0IHVwIGFzIGl0IHdhczsgdGhlIGhvc3QncyBhZGFwdGVyIG9uIGEgcmVzdG9yZWQgZXh0ZXJuYWwgc3dpdGNoIHRvby4KZnVuY3Rpb24gUmVzdG9yZS1FeHRlcm5hbEFkZHJlc3NlcygkZm5fU2F2ZWQpIHsKICAgICRmbl9lcnJvcnMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LVByb3AgJGZuX1NhdmVkICduaWNzJykpIHsKICAgICAgICBpZiAoLW5vdCBbYm9vbF0kZm5fbi5mcmVlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoQChHZXQtU3dpdGNoZXNPbk5pYyAoW3N0cmluZ10kZm5fbi5kZXNjKSkuQ291bnQgLWd0IDApIHsgY29udGludWUgfQogICAgICAgICRmbl9uaWMgPSBGaW5kLU5pY0J5R3VpZCAoW3N0cmluZ10kZm5fbi5ndWlkKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX25pYykgeyAkZm5fZXJyb3JzICs9ICgnYWRhcHRlciAnICsgW3N0cmluZ10kZm5fbi5kZXNjICsgJyBpcyBub3QgdGhlcmUnKTsgY29udGludWUgfQogICAgICAgICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUlwQ29uZmlnIChbaW50XSRmbl9uaWMuaWZJbmRleCkgJGZuX24uaXApCiAgICB9CiAgICAkZm5fYmVmb3JlID0gR2V0LVByb3AgJGZuX1NhdmVkICdzd2l0Y2gnCiAgICBpZiAoJG51bGwgLW5lICRmbl9iZWZvcmUgLWFuZCBbc3RyaW5nXSRmbl9iZWZvcmUudHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LVByb3AgJGZuX1NhdmVkICdob3N0SXBzJykpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9uaWMgPSBGaW5kLUhvc3ROaWMgKFtwc2N1c3RvbW9iamVjdF1AeyBOYW1lID0gW3N0cmluZ10kZm5faC5uYW1lOyBEZXZpY2VJZCA9IFtzdHJpbmddJGZuX2guZGV2aWNlSWQgfSkKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fbmljKSB7ICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUlwQ29uZmlnIChbaW50XSRmbl9uaWMuaWZJbmRleCkgJGZuX2guaXApIH0gZWxzZSB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgaG9zdCBhZGFwdGVyICcgKyBbc3RyaW5nXSRmbl9oLm5hbWUgKyAnIGlzIG5vdCB0aGVyZScpIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Vycm9ycwp9CgojIFRoZSBydW5uZXIncyB0d28gZnVuY3Rpb25zIChob3N0cnVuIGNoYW5nZS50eHQpLiBUaGUgcmVzdG9yZSByZWFkcyBldmVyeXRoaW5nIGJhY2sgYW5kIHNheXMgd2hhdCBkaWZmZXJzLiBUaGUgcnVubmVyIG1ha2VzIGl0IE9OQ0UgYW5kCiMgdGhlbiBnaXZlcyB1cCAoYSByZXN1bHQgb2YgInJldmVydF9mYWlsZWQiIGlzIGZpbmFsOiB0aGUgdGFzayBkb2VzIG5vdCBjb21lIGJhY2sgZm9yIGl0KSwgc28gdGhpcyBvbmUgZG9lcyBub3QgZ2l2ZSB1cCBvbiB0aGUgZmlyc3QgbWlzczoKIyBpdCBsb29rcyBhZ2FpbiBldmVyeSBmZXcgc2Vjb25kcywgZm9yIGFib3V0IGEgbWludXRlIGFuZCBhIGhhbGYsIHVudGlsIGl0cyBvd24gcmVhZC1iYWNrIGlzIGNsZWFuLiBBbiBhZGFwdGVyIHN0aWxsIGJpbmRpbmcsIGFuIGFkZHJlc3MKIyB0aGF0IGNhbm5vdCBiZSBzZXQgeWV0IG9uIGFuIGludGVyZmFjZSB0aGF0IHdhcyBqdXN0IGxldCBnbywgb3IgYSBIeXBlci1WIHNlcnZpY2UgdGhhdCBpcyBzdGFydGluZyBhZ2FpbiBhcmUgYWxsIGdvbmUgd2l0aGluIHRoYXQgdGltZS4KIyBFdmVyeSBwYXNzIGxvb2tzIGF0IHdoYXQgaXMgdGhlcmUgZmlyc3QsIHNvIGEgcGFzcyB0aGF0IGZpbmRzIGFsbCByaWdodCBjaGFuZ2VzIG5vdGhpbmcuCmZ1bmN0aW9uIFJlc3RvcmUtQ2hhbmdlU3RhdGUoJGZuX0UpIHsKICAgIHJldHVybiAoSW52b2tlLUV4dGVybmFsUmVzdG9yZSAkZm5fRSA5MCA1KQp9CmZ1bmN0aW9uIEludm9rZS1FeHRlcm5hbFJlc3RvcmUoJGZuX0UsIFtpbnRdJGZuX1NlY29uZHMsIFtpbnRdJGZuX1BhdXNlKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9yZXMgPSAkbnVsbAogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX3JlcyA9IFJlc3RvcmUtRXh0ZXJuYWxPbmNlICRmbl9FCiAgICAgICAgaWYgKCRmbl9yZXMub2sgLW9yIFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9QYXVzZSkgLWdlICRmbl91bnRpbCkgeyBicmVhayB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgJGZuX1BhdXNlCiAgICB9CiAgICByZXR1cm4gJGZuX3Jlcwp9CmZ1bmN0aW9uIFJlc3RvcmUtRXh0ZXJuYWxPbmNlKCRmbl9FKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICB0cnkgewogICAgICAgIEltcG9ydC1IeXBlclYKICAgICAgICAkZm5fc2F2ZWQgPSAkZm5fRS5yZXZlcnQuc2F2ZWQKICAgICAgICBpZiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX3NhdmVkICdhY3Rpb24nKSAtZXEgJ2NyZWF0ZScpIHsgJGZuX2Vycm9ycyArPSBAKFJlc3RvcmUtRXh0ZXJuYWxDcmVhdGUgJGZuX3NhdmVkKSB9IGVsc2UgeyAkZm5fZXJyb3JzICs9IEAoUmVzdG9yZS1FeHRlcm5hbEV4aXN0aW5nICRmbl9zYXZlZCkgfQogICAgICAgICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUV4dGVybmFsQWRkcmVzc2VzICRmbl9zYXZlZCkKICAgIH0gY2F0Y2ggewogICAgICAgICRmbl9lcnJvcnMgKz0gKCd0aGUgcmVzdG9yZSBzdG9wcGVkOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpCiAgICB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IG9rID0gKEAoJGZuX2Vycm9ycykuQ291bnQgLWVxIDApOyBlcnJvcnMgPSBAKCRmbl9lcnJvcnMpIH0KfQojIFRoZSBkcnkgcnVuLCBiZWZvcmUgYW55dGhpbmcgaXMgY2hhbmdlZDogdGhlIHRhc2sgcnVucyBhcyBTWVNURU0sIHJlYWRzIHRoZSByZWNvcmQsIGZpbmRzIHRoZSBzd2l0Y2ggYW5kIHRoZSBhZGFwdGVycyB0aGUgcmVzdG9yZSBuZWVkcywKIyBhbmQgdGhlIGNvbXB1dGVyIHJlYWNoZXMgaXRzIHNlcnZlciBub3cuIEEgY29tcHV0ZXIgdGhhdCBjYW5ub3QgcmVhY2ggaXQgbm93IGhhcyBubyBiYXNlbGluZSB0byBjb21lIGJhY2sgdG8uCmZ1bmN0aW9uIFRlc3QtQ2hhbmdlUHJvYmUoJGZuX0UpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3NhdmVkID0gJGZuX0UucmV2ZXJ0LnNhdmVkCiAgICAgICAgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zYXZlZCAna2luZCcpIC1uZSAnZXh0ZXJuYWxfc3dpdGNoJykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBJbXBvcnQtSHlwZXJWCiAgICAgICAgJGZuX2JlZm9yZSA9IEdldC1Qcm9wICRmbl9zYXZlZCAnc3dpdGNoJwogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2JlZm9yZSAtYW5kIEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkIChbZ3VpZF1bc3RyaW5nXSRmbl9iZWZvcmUuaWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtbmUgMSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1Qcm9wICRmbl9zYXZlZCAnbmljcycpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgKEZpbmQtTmljQnlHdWlkIChbc3RyaW5nXSRmbl9uLmd1aWQpKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICB9CiAgICAgICAgcmV0dXJuIChUZXN0LUhvc3RSZWFjaGVzIEAoR2V0LVByb3AgJGZuX3NhdmVkICdwZWVycycpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKCiMgVGhlIHRhc2sncyBjb21tYW5kIHNldHMgJENoYW5nZU9wSWQgYmVmb3JlIHRoaXMgZmlsZSBydW5zLgpJbnZva2UtQ2hhbmdlUnVubmVyICRDaGFuZ2VPcElkCg=='))
$ChangeRunSha = '46a2f98c3983453f7eeb11c085e21c71dbecb1b3158d4cfc50090b804badd9f1'

# @change
# Changes an external virtual switch, or turns another switch into one, behind keep-or-revert: a new name or notes, another physical
# adapter, an internal or private switch bound to one, or an external switch let go of its adapter. The switch is found by its ID. Every
# refusal comes before anything is armed; the way back is armed before the switch is touched.
try {
    Import-HyperV
    foreach ($need in @('opId', 'windowSeconds', 'switchId', 'switchName')) {
        if (-not (Test-Param $need)) { Stop-With 'invalid_params' 'The request is not complete.' }
    }
    $id = [guid]::Parse([string]$p.opId).ToString()
    $window = Get-ExternalWindow ([int]$p.windowSeconds)
    $swId = Get-Text $p 'switchId'
    $sw = Get-TargetSwitch $swId
    if (-not ([string]$sw.Name).Equals((Get-Text $p 'switchName'), [StringComparison]::Ordinal)) { Stop-With 'switch_renamed' 'The switch has been renamed since you opened it. Read the list again.' }
    $swId = ConvertTo-GuidText $sw.Id
    $isExternal = ((ConvertTo-EnumText $sw.SwitchType) -eq 'external')
    $nic = $null
    $desc = ''
    $toType = ''
    $network = $false
    if (Test-Param 'adapterId') {
        $nic = Get-ExternalNic (Get-Text $p 'adapterId')
        $desc = [string]$nic.InterfaceDescription
        if (Test-Param 'switchType') { Stop-With 'invalid_params' 'Name an adapter or a new type, not both.' }
        if ($isExternal -and ([string](Get-Prop $sw 'NetAdapterInterfaceDescription')).Equals($desc, [StringComparison]::Ordinal)) { $nic = $null; $desc = '' }
        if ($null -ne $nic) {
            $network = $true
            $other = @(Get-SwitchesOnNic $desc | Where-Object { (ConvertTo-GuidText $_.Id) -ne $swId })
            if ($other.Count -gt 0) { Stop-With 'adapter_in_use' 'A virtual switch already holds that network adapter.' }
        }
    }
    if (Test-Param 'switchType') {
        if (-not $isExternal) { Stop-With 'not_external' 'This switch is not an external switch. Change it with the plain switch change.' }
        $kind = Get-Text $p 'switchType'
        if ($kind -eq 'internal') { $toType = 'Internal' } elseif ($kind -eq 'private') { $toType = 'Private' } else { Stop-With 'invalid_params' 'An external switch is changed to private or internal only.' }
        $network = $true
    }
    if (-not $isExternal -and $null -eq $nic) { Stop-With 'not_external' 'This switch is not an external switch. Change it with the plain switch change.' }
    $rename = ''
    if (Test-Param 'newName') {
        $rename = Get-Text $p 'newName'
        Assert-PlainName $rename
        if ($rename.Equals([string]$sw.Name, [StringComparison]::Ordinal)) { $rename = '' }
        elseif (Test-SwitchNameTaken $rename $swId) { Stop-With 'exists' 'A virtual switch with that name already exists.' }
    }
    $notes = $null
    if (Test-Param 'notes') {
        $notes = Get-Text $p 'notes'
        if ($notes -ceq [string](Get-Prop $sw 'Notes')) { $notes = $null }
    }
    if ($rename -eq '' -and $null -eq $notes -and $null -eq $nic -and $toType -eq '') { Stop-With 'nothing_to_change' 'The request changes nothing.' }
    $facts = Get-ExternalFacts $nic $sw
    Assert-ExternalSafe $facts $network
    $old = ConvertTo-SwitchAudit $sw
    $saved = New-ExternalSaved 'set' $sw $nic $facts ''
    $change = Open-ExternalChange $id 'switch_external_set' $window $saved @(Get-Prop $p '_clean') $ChangeRunText $ChangeRunSha
    $row = $null
    $after = $null
    $audit = $null
    try {
        if ($null -ne $nic) {
            Hyper-V\Set-VMSwitch -VMSwitch $sw -NetAdapterInterfaceDescription $desc -AllowManagementOS $true -ErrorAction Stop
            $sw = Get-SettledSwitch $swId 'external' $desc
            Assert-ExternalApplied $sw 'external' $desc
        } elseif ($toType -ne '') {
            Hyper-V\Set-VMSwitch -VMSwitch $sw -SwitchType $toType -ErrorAction Stop
            $sw = Get-SettledSwitch $swId $toType.ToLowerInvariant() ''
            Assert-ExternalApplied $sw $toType.ToLowerInvariant() ''
        }
        if ($null -ne $notes) { Hyper-V\Set-VMSwitch -VMSwitch $sw -Notes $notes -ErrorAction Stop }
        if ($rename -ne '') { Hyper-V\Rename-VMSwitch -VMSwitch $sw -NewName $rename -ErrorAction Stop }
        $sw = Get-ArmedSwitch $swId
        if (-not (Test-HostReaches $facts.peers 5)) { throw 'The computer no longer reaches its server.' }
        $after = $sw
        $row = ConvertTo-SwitchRow $sw (Get-SwitchUse)
        $audit = ConvertTo-SwitchAudit $after
    } catch {
        Stop-ExternalFailed $id $_.Exception.Message
    }
    Write-Result $true ([ordered]@{ done = $true; switch = $row; change = $change; old = $old; new = $audit }) $null $null
} catch {
    Stop-ForHyperVError $_
}
