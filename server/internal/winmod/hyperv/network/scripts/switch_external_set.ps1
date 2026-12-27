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
        if ($null -ne $fn_e -and [string]$fn_e.vmId -eq $fn_VmId) { $fn_found += @(Get-OpFolders $fn_e) }
    }
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        $fn_t = $null
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone' } catch { $fn_t = $null }
        if ($null -ne $fn_t -and [string](Get-Prop $fn_t 'vmId') -eq $fn_VmId) { $fn_found += @(Get-Prop $fn_t 'folders') }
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
        if ($fn_k -eq 'madeFolder') { $fn_found += [pscustomobject][ordered]@{ path = [string]$fn_o.value; made = $true } }
        elseif ($fn_k -eq 'folder' -and $fn_moves -contains [string]$fn_E.kind) { $fn_found += [pscustomobject][ordered]@{ path = [string]$fn_o.value; made = $false } }
    }
    return $fn_found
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
        folders = @(Get-OpFolders $fn_E)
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

$ChangeRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojIFByaW9yaXR5IDQ6IFRhc2sgU2NoZWR1bGVyJ3MgZGVmYXVsdCwgNywgZ2l2ZXMgdGhlIHByb2Nlc3MgYmVsb3ctbm9ybWFsIENQVSwgbG93IGRpc2sgYW5kIGxvdyBtZW1vcnkgcHJpb3JpdHksIGFuZCBhIGxhcmdlIGZpbGUgdGhlbgojIHRha2VzIGFib3V0IHRocmVlIHRpbWVzIGFzIGxvbmcgdG8gcmVhZCBhbmQgY2hlY2suCiMgJGZuX1RyaWdnZXJzIGlzIGEgbGlzdCBvZiB0cmlnZ2VycyAobm9uZTogdGhlIHRhc2sgcnVucyBvbmx5IHdoZW4gc3RhcnRlZCk7ICRmbl9XaGVuQXZhaWxhYmxlIHJ1bnMgYSBtaXNzZWQgc3RhcnQgYXMgc29vbiBhcyBpdCBjYW4uCmZ1bmN0aW9uIFJlZ2lzdGVyLUhvc3RSdW5UYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsICRmbl9UcmlnZ2VycywgW2Jvb2xdJGZuX1doZW5BdmFpbGFibGUpIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtUHJpb3JpdHkgNAogICAgaWYgKCRmbl9XaGVuQXZhaWxhYmxlKSB7ICRmbl9zZXR0aW5ncy5TdGFydFdoZW5BdmFpbGFibGUgPSAkdHJ1ZSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9UcmlnZ2VycyAtYW5kIEAoJGZuX1RyaWdnZXJzKS5Db3VudCAtZ3QgMCkgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX1RyaWdnZXJzKSAtRm9yY2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLUZvcmNlCiAgICB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4sIGtlZXAgb3IgcmV2ZXJ0IChPV05FUjEyMDUgcGxhbiBzZWN0aW9uIDIuMSBhbmQgMi4zLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCkuIEEgY2hhbmdlIHRvIGEgY29tcHV0ZXIgaXMgYXJtZWQgb24gdGhlCiMgY29tcHV0ZXIgYmVmb3JlIGFueXRoaW5nIGlzIGFsdGVyZWQ6IHdoYXQgdG8gcHV0IGJhY2sgaXMgc2F2ZWQsIGEgcnVubmVyIGZpbGUgaXMgcGlubmVkIGluICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cQ2hhbmdlLCBhbmQgYQojIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBwdXRzIHRoZSBjaGFuZ2UgYmFjayB1bmxlc3Mgc29tZWJvZHkga2VlcHMgaXQuIFRoZSB0YXNrIGRvZXMgbm90IGRlcGVuZCBvbiB0aGUgYWdlbnQsIHRoZSBzZXJ2ZXIgb3IgdGhlCiMgbmV0d29yazogaXQgc3Vydml2ZXMgdGhlIGFnZW50IGR5aW5nLCBhIHJlc3RhcnQgYW5kIGEgcG93ZXItb2ZmIGFjcm9zcyB0aGUgZGVhZGxpbmUuCiMKIyBPbmUgb3BlbiBjaGFuZ2UgcGVyIGNvbXB1dGVyOiB0aGUgcm9vdCBrZXkgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxDaGFuZ2UgaGFzIGEgdmFsdWUgImN1cnJlbnQiIHRoYXQgbmFtZXMgdGhlIGFybWVkIGNoYW5nZSwgYW5kCiMgZXZlcnkgd3JpdGUgZ29lcyB1bmRlciBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UuIFRoZSByZWNvcmQgaXMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxDaGFuZ2VcT3BzXDxvcElkPiwgdmFsdWUgImVudHJ5Iiwgb25lIEpTT04KIyBkb2N1bWVudCBpbiB0aGUgam91cm5hbCdzIGVudmVsb3BlIChqb3VybmFsVmVyc2lvbiwgb3BJZCwga2luZCwgYWN0aW9uLCBzdGF0ZSwgcmV2aXNpb24sIGJvb3RUaW1lLCBjcmVhdGVkQXQsIHVwZGF0ZWRBdCwgZW5kZWRBdCwKIyBlcnJvcikgYW5kIGEgInJldmVydCIgb2JqZWN0OiBtb2R1bGUsIGRlYWRsaW5lVXRjLCB3aW5kb3dTZWNvbmRzLCB0aWNrQXRBcm0sIHRpY2tGcmVxdWVuY3ksIGJvb3RBdEFybSwgc2F2ZWQsIHdhaXRTZXJ2aWNlcywgcnVubmVyRmlsZSwKIyBydW5uZXJTaGEsIHByb2JlUmVxdWVzdGVkLCBwcm9iZWRBdCwga2VwdEF0LCBmb3JjZUF0LCBkdWVCeSwgcmVzdWx0LiBTdGF0ZXM6IGFybWluZywgYXJtZWQsIGtlcHQsIHJldmVydGluZywgcmV2ZXJ0ZWQsCiMgcmV2ZXJ0X2ZhaWxlZC4KIwojIEEgbW9kdWxlIGluY2x1ZGVzIHRoaXMgZmlsZSBhZnRlciBsaWIudHh0IGFuZCB3cml0ZXMsIGluIGl0cyBydW5uZXIgZmlsZSwgdGhlIGZ1bmN0aW9ucwojICAgUmVzdG9yZS1DaGFuZ2VTdGF0ZSgkZm5fRSkgICBwdXRzIHRoZSBjaGFuZ2UgYmFjaywgcmVhZHMgaXQgYmFjaywgcmV0dXJucyB7IG9rID0gJGZuX2Jvb2w7IGVycm9ycyA9IEAoJ3RleHQnKSB9CiMgICBUZXN0LUNoYW5nZVByb2JlKCRmbl9FKSAgICAgIChvcHRpb25hbCkgdGhlIGRyeSBydW46ICR0cnVlIHdoZW4gdGhlIHJlc3RvcmUgY291bGQgcnVuIG5vdwojIGFuZCBlbmRzIHRoZSBydW5uZXIgd2l0aDogSW52b2tlLUNoYW5nZVJ1bm5lciAkZm5fQ2hhbmdlT3BJZCAgICgkZm5fQ2hhbmdlT3BJZCBpcyBzZXQgYnkgdGhlIHRhc2sncyBjb21tYW5kKS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgojIFRydWUgd2hpbGUgYW55IGNoYW5nZSBpcyBvcGVuIG9uIHRoaXMgY29tcHV0ZXI6IGFybWVkLCByZXZlcnRpbmcsIG9yIGFybWluZyBmb3IgbGVzcyB0aGFuIHR3byBtaW51dGVzIChhIGNyYXNoIHdoaWxlIGFybWluZwojIGNhbm5vdCBibG9jayBhIGNvbXB1dGVyIGZvciBnb29kKS4gSXQgaXMgc2VsZi1jb250YWluZWQsIHRha2VzIG5vIGxvY2ssIGFuZCBhIGNvcHkgb2YgaXQgaXMgaW4gdGhlIGhhcmRlbmluZyBzY3JpcHQgKGEgdGVzdAojIGNvbXBhcmVzIHRoZW0pOiBhIHJlY29yZCB0aGF0IGNhbm5vdCBiZSByZWFkIGNvdW50cyBhcyBvcGVuLCBzbyBub3RoaW5nIGlzIHdyaXR0ZW4gb24gYSBkb3VidC4KZnVuY3Rpb24gVGVzdC1DaGFuZ2VCdXN5IHsKICAgIHRyeSB7CiAgICAgICAgJGZuX2Jhc2UgPSBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fcm9vdCA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJ1NPRlRXQVJFXEVhc3lSTU1cQ2hhbmdlJykKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fcm9vdCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9pZCA9IFtzdHJpbmddJGZuX3Jvb3QuR2V0VmFsdWUoJ2N1cnJlbnQnKQogICAgICAgICAgICAgICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgICAgICAkZm5fb3BzID0gJGZuX3Jvb3QuT3BlblN1YktleSgnT3BzXCcgKyAkZm5faWQpCiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9vcHMpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgICAgICB0cnkgeyAkZm5fdGV4dCA9IFtzdHJpbmddJGZuX29wcy5HZXRWYWx1ZSgnZW50cnknKSB9IGZpbmFsbHkgeyAkZm5fb3BzLkNsb3NlKCkgfQogICAgICAgICAgICB9IGZpbmFsbHkgeyAkZm5fcm9vdC5DbG9zZSgpIH0KICAgICAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KICAgICAgICAkZm5fZSA9IENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0ICRmbl90ZXh0CiAgICAgICAgaWYgKCRmbl9lLnN0YXRlIC1lcSAnYXJtZWQnIC1vciAkZm5fZS5zdGF0ZSAtZXEgJ3JldmVydGluZycpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBpZiAoJGZuX2Uuc3RhdGUgLWVxICdhcm1pbmcnKSB7CiAgICAgICAgICAgICRmbl9hdCA9ICRmbl9lLmNyZWF0ZWRBdAogICAgICAgICAgICBpZiAoJGZuX2F0IC1pc25vdCBbZGF0ZXRpbWVdKSB7ICRmbl9hdCA9IFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX2F0LCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlLCAoW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QWRqdXN0VG9Vbml2ZXJzYWwgLWJvciBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBc3N1bWVVbml2ZXJzYWwpKSB9CiAgICAgICAgICAgIHJldHVybiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9hdC5Ub1VuaXZlcnNhbFRpbWUoKSkuVG90YWxTZWNvbmRzIC1sdCAxMjApCiAgICAgICAgfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CgpmdW5jdGlvbiBHZXQtQ2hhbmdlVGFza05hbWUoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKCdFYXN5Uk1NIGNoYW5nZSByZXZlcnQgJyArICRmbl9PcElkLlN1YnN0cmluZygwLCA4KSkgfQpmdW5jdGlvbiBHZXQtQ2hhbmdlUnVubmVyRmlsZShbc3RyaW5nXSRmbl9Nb2R1bGUsIFtzdHJpbmddJGZuX1NoYSkgeyByZXR1cm4gKCRmbl9Nb2R1bGUgKyAnLXJldmVydC0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpIH0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1DaGFuZ2VSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdDaGFuZ2UnIEAoJ09wcycpIH0KZnVuY3Rpb24gTG9jay1DaGFuZ2UgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnQ2hhbmdlJykgfQpmdW5jdGlvbiBVbmxvY2stQ2hhbmdlKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQpmdW5jdGlvbiBSZWFkLUNoYW5nZShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBXcml0ZXMgYSByZWNvcmQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGNoYW5nZSBsb2NrLiBFdmVyeSB3cml0ZSByYWlzZXMgdGhlIHJldmlzaW9uIGFuZCBzZXRzIHRoZSBob3N0J3MgYm9vdCB0aW1lIGFuZCB0aGUgdGltZS4KZnVuY3Rpb24gV3JpdGUtQ2hhbmdlKCRmbl9FKSB7CiAgICBTZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nIChbaW50XShHZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nKSArIDEpCiAgICB0cnkgeyBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBTZXQtUHJvcCAkZm5fRSAndXBkYXRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAkZm5fc3ViID0gJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkCiAgICBOZXctSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAkZm5fc3ViCiAgICBTZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICRmbl9zdWIgJ2VudHJ5JyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTApCn0KZnVuY3Rpb24gU2V0LUNoYW5nZUN1cnJlbnQoW3N0cmluZ10kZm5fT3BJZCkgeyBTZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JyAkZm5fT3BJZCB9CiMgQ2xlYXJzICJjdXJyZW50IiB3aGVuIGl0IHN0aWxsIG5hbWVzIHRoaXMgY2hhbmdlLgpmdW5jdGlvbiBDbGVhci1DaGFuZ2VDdXJyZW50KFtzdHJpbmddJGZuX09wSWQpIHsKICAgIGlmIChbc3RyaW5nXShHZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JykgLWVxICRmbl9PcElkKSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnICcnIH0KfQojIFRoZSBvcGVuIGNoYW5nZSwgb3IgJG51bGwuIFRoZSBjYWxsZXIgbWF5IGhvbGQgdGhlIGxvY2sgb3Igbm90IChhIHJlYWQpLgpmdW5jdGlvbiBHZXQtQ2hhbmdlT3BlbiB7CiAgICAkZm5faWQgPSBbc3RyaW5nXShHZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JykKICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9pZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKCRmbl9zIC1lcSAnYXJtZWQnIC1vciAkZm5fcyAtZXEgJ3JldmVydGluZycpIHsgcmV0dXJuICRmbl9lIH0KICAgIGlmICgkZm5fcyAtZXEgJ2FybWluZycpIHsKICAgICAgICAkZm5fYXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX2UgJ2NyZWF0ZWRBdCcpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0KS5Ub3RhbFNlY29uZHMgLWx0IDEyMCkgeyByZXR1cm4gJGZuX2UgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gTmV3LUNoYW5nZVJlc3VsdChbYm9vbF0kZm5fT2ssIFtzdHJpbmddJGZuX0NvZGUsIFtzdHJpbmddJGZuX1JlYXNvbikgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgY29kZSA9ICRmbl9Db2RlOyByZWFzb24gPSAkZm5fUmVhc29uOyBkZXRhaWwgPSAnJzsgc3RhdGUgPSAkbnVsbDsgZGVhZGxpbmVVdGMgPSAkbnVsbCB9Cn0KCiMgLS0tLSB0aW1lOiB0d28gY2xvY2tzLCBhbmQgd2hpY2hldmVyIGNvbWVzIGZpcnN0IC0tLS0KIyBUaGUgbW9ub3RvbmljIGNsb2NrOiBTdG9wd2F0Y2guR2V0VGltZXN0YW1wIGlzIGFuIEludDY0IGNvdW50IG9mIHRpY2tzIG9mIGEgZml4ZWQgZnJlcXVlbmN5LCBub3QgY2hhbmdlZCBieSBzZXR0aW5nIHRoZSBjbG9jaywgYW5kCiMgcHJlc2VudCBvbiAuTkVUIEZyYW1ld29yayAoV2luZG93cyBQb3dlclNoZWxsIDUuMSkuIEVudmlyb25tZW50LlRpY2tDb3VudCBpcyBub3QgdXNlZDogaXQgaXMgYW4gSW50MzIgdGhhdCBnb2VzIG5lZ2F0aXZlIGFmdGVyIDI0LjkKIyBkYXlzIGFuZCB3cmFwcyBhZnRlciA0OS43LgpmdW5jdGlvbiBHZXQtQ2hhbmdlVGljayB7IHJldHVybiBbU3lzdGVtLkRpYWdub3N0aWNzLlN0b3B3YXRjaF06OkdldFRpbWVzdGFtcCgpIH0KIyBNaWxsaXNlY29uZHMgc2luY2UgYXJtaW5nIG9uIHRoZSBtb25vdG9uaWMgY2xvY2ssIG9yIC0xIHdoZW4gaXQgY2Fubm90IGJlIHRvbGQgKGFub3RoZXIgc3RhcnQgb2YgdGhlIGNvbXB1dGVyLCB3aGljaCByZXN0YXJ0cyB0aGUKIyBjb3VudCkuICRmbl9Ob3cgaXMgYSB0aW1lc3RhbXAsIG9yIC0xIGZvciB0aGUgY2xvY2sncyBvd24uCmZ1bmN0aW9uIEdldC1DaGFuZ2VFbGFwc2VkTXMoJGZuX0UsIFtpbnQ2NF0kZm5fTm93KSB7CiAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9FICdyZXZlcnQnCiAgICAkZm5fYXQgPSBHZXQtUHJvcCAkZm5fciAndGlja0F0QXJtJwogICAgJGZuX2ZyZXEgPSBHZXQtUHJvcCAkZm5fciAndGlja0ZyZXF1ZW5jeScKICAgICRmbl9ib290QXRBcm0gPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX3IgJ2Jvb3RBdEFybScpCiAgICBpZiAoJG51bGwgLWVxICRmbl9hdCAtb3IgJG51bGwgLWVxICRmbl9mcmVxIC1vciAkbnVsbCAtZXEgJGZuX2Jvb3RBdEFybSkgeyByZXR1cm4gLTEgfQogICAgaWYgKCRmbl9Ob3cgLWx0IDApIHsgJGZuX05vdyA9IEdldC1DaGFuZ2VUaWNrIH0KICAgIGlmICgkZm5fTm93IC1sdCBbaW50NjRdJGZuX2F0IC1vciBbaW50NjRdJGZuX2ZyZXEgLWxlIDApIHsgcmV0dXJuIC0xIH0KICAgICMgdGhlIGJvb3QgdGltZSBtb3ZlcyB3aXRoIHRoZSBjbG9jaywgc28gYSBzdGVwIG9mIHRoZSBjbG9jayBpcyBhbGxvd2VkIGZvcjsgYSByZXN0YXJ0IGlzIG5vdAogICAgdHJ5IHsgaWYgKFttYXRoXTo6QWJzKCgoR2V0LUhvc3RCb290VGltZSkgLSAkZm5fYm9vdEF0QXJtKS5Ub3RhbE1pbnV0ZXMpIC1ndCA2MCkgeyByZXR1cm4gLTEgfSB9IGNhdGNoIHsgcmV0dXJuIC0xIH0KICAgIHJldHVybiBbaW50NjRdKFtkb3VibGVdKCRmbl9Ob3cgLSBbaW50NjRdJGZuX2F0KSAqIDEwMDAuMCAvIFtkb3VibGVdW2ludDY0XSRmbl9mcmVxKQp9CiMgJycgd2hlbiB0aGUgY2hhbmdlIGlzIG5vdCBkdWU7IGVsc2Ugd2h5IGl0IGlzOiBmb3JjZWQgKFJldmVydCBub3cpLCBkZWFkbGluZSAoVVRDIGNsb2NrKSBvciBlbGFwc2VkIChtb25vdG9uaWMgY2xvY2spLgpmdW5jdGlvbiBHZXQtQ2hhbmdlRHVlKCRmbl9FKSB7CiAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9FICdyZXZlcnQnCiAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZm5fciAnZm9yY2VBdCcpKSB7IHJldHVybiAnZm9yY2VkJyB9CiAgICAkZm5fZGVhZGxpbmUgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX3IgJ2RlYWRsaW5lVXRjJykKICAgIGlmICgkbnVsbCAtbmUgJGZuX2RlYWRsaW5lIC1hbmQgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fZGVhZGxpbmUpIHsgcmV0dXJuICdkZWFkbGluZScgfQogICAgJGZuX3dpbmRvdyA9IFtpbnRdKEdldC1Qcm9wICRmbl9yICd3aW5kb3dTZWNvbmRzJykKICAgIGlmICgkZm5fd2luZG93IC1ndCAwKSB7CiAgICAgICAgJGZuX21zID0gR2V0LUNoYW5nZUVsYXBzZWRNcyAkZm5fRSAoLTEpCiAgICAgICAgaWYgKCRmbl9tcyAtZ2UgMCAtYW5kICRmbl9tcyAtZ2UgKFtpbnQ2NF0kZm5fd2luZG93ICogMTAwMCkpIHsgcmV0dXJuICdlbGFwc2VkJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQoKIyAtLS0tIHRoZSB0YXNrIGFuZCB0aGUgcnVubmVyIGZpbGUgLS0tLQojIFJlbW92ZXMgdGhlIHRhc2suICRmbl9TdG9wIGVuZHMgaXRzIHJ1bm5pbmcgaW5zdGFuY2UgZmlyc3QsIHdoaWNoIGlzIHRoZSB3YXRjaDogZXZlcnkgY2FsbGVyIGJ1dCB0aGUgd2F0Y2ggaXRzZWxmIHBhc3NlcyAkdHJ1ZSAodGhlCiMgd2F0Y2ggcmVtb3ZlcyB0aGUgdGFzayBhcyBpdHMgbGFzdCBhY3QgYW5kIHRoZW4gZW5kcywgc28gaXQgbXVzdCBub3Qgc3RvcCBpdHNlbGYpLgpmdW5jdGlvbiBSZW1vdmUtQ2hhbmdlVGFzayhbc3RyaW5nXSRmbl9PcElkLCBbYm9vbF0kZm5fU3RvcCkgewogICAgaWYgKCRmbl9TdG9wKSB7IHRyeSB7IFN0b3AtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBUaGUgcnVubmVyIGZpbGUgZ29lcyB3aGVuIG5vIG90aGVyIHJlY29yZCB0aGF0IGlzIG5vdCBvdmVyIG5hbWVzIGl0LCBhbmQgdGhlIGZvbGRlciB3aGVuIGl0IGlzIHRoZW4gZW1wdHkuCmZ1bmN0aW9uIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICRmbl9uYW1lID0gW3N0cmluZ10oR2V0LVByb3AgKEdldC1Qcm9wICRmbl9lICdyZXZlcnQnKSAncnVubmVyRmlsZScpCiAgICBpZiAoJGZuX25hbWUgLWVxICcnKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdDaGFuZ2UnICdPcHMnKSkgewogICAgICAgIGlmICgkZm5faWQgLWVxICRmbl9PcElkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fbyA9IFJlYWQtQ2hhbmdlICRmbl9pZAogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX28gJ3N0YXRlJykKICAgICAgICBpZiAoKCRmbl9zIC1lcSAnYXJtZWQnIC1vciAkZm5fcyAtZXEgJ2FybWluZycgLW9yICRmbl9zIC1lcSAncmV2ZXJ0aW5nJykgLWFuZCBbc3RyaW5nXShHZXQtUHJvcCAoR2V0LVByb3AgJGZuX28gJ3JldmVydCcpICdydW5uZXJGaWxlJykgLWVxICRmbl9uYW1lKSB7IHJldHVybiB9CiAgICB9CiAgICAkZm5fZm9sZGVyID0gR2V0LUhvc3RSdW5Gb2xkZXIgJ0NoYW5nZScKICAgICRudWxsID0gUmVtb3ZlLUhvc3RSdW5GaWxlICdDaGFuZ2UnIChKb2luLVBhdGggJGZuX2ZvbGRlciAkZm5fbmFtZSkKICAgICRudWxsID0gUmVtb3ZlLUhvc3RSdW5GaWxlICdDaGFuZ2UnICRmbl9mb2xkZXIKfQojIFJlY29yZHMgdGhhdCBhcmUgb3ZlciBmb3Igc2V2ZW4gZGF5cyBnbywgYW5kIHNvIGRvIHRoZSBvbmVzIHRoZSBzZXJ2ZXIgbmFtZXMgYXMgc2V0dGxlZCAoJGZuX1NldHRsZWQ6IG9wZXJhdGlvbiBJRHMgb2YgY2hhbmdlcyBpdCBoYXMKIyBjbG9zZWQgYW5kIHJlYWQgdGhlIGxhc3Qgd29yZCBvZikuIEEgbmFtZWQgcmVjb3JkIGdvZXMgb25seSB3aGVuIGl0IGlzIGtlcHQgb3IgcmV2ZXJ0ZWQgKG5ldmVyIG9uZSB0aGF0IGlzIG9wZW4sIGJlaW5nIG1hZGUgb3IgYmVpbmcgcHV0CiMgYmFjaywgbmV2ZXIgYSBmYWlsZWQgcmV2ZXJ0KSBhbmQgaXMgbm90IHRoZSBjdXJyZW50IG9uZS4gVGhlIGNhbGxlciBob2xkcyB0aGUgbG9jay4KZnVuY3Rpb24gQ2xlYXItQ2hhbmdlUmVjb3Jkcyhbc3RyaW5nW11dJGZuX1NldHRsZWQgPSBAKCkpIHsKICAgICRmbl9uYW1lZCA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU2V0dGxlZCkpIHsKICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoW2d1aWRdOjpUcnlQYXJzZUV4YWN0KFtzdHJpbmddJGZuX3MsICdEJywgW3JlZl0kZm5fZykpIHsgJGZuX25hbWVkWyRmbl9nLlRvU3RyaW5nKCldID0gJHRydWUgfQogICAgfQogICAgJGZuX2N1cnJlbnQgPSBHZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JwogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnQ2hhbmdlJyAnT3BzJykpIHsKICAgICAgICAkZm5fZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5faWQgfSBjYXRjaCB7ICRmbl9lID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgY29udGludWUgfQogICAgICAgICRmbl9lbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcpCiAgICAgICAgJGZuX3N0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICAkZm5fb2xkID0gKCRudWxsIC1uZSAkZm5fZW5kZWQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2VuZGVkKS5Ub3RhbERheXMgLWd0IDcpCiAgICAgICAgJGZuX2Ryb3AgPSAoJGZuX25hbWVkLkNvbnRhaW5zS2V5KCRmbl9pZC5Ub0xvd2VySW52YXJpYW50KCkpIC1hbmQgKCRmbl9zdGF0ZSAtZXEgJ2tlcHQnIC1vciAkZm5fc3RhdGUgLWVxICdyZXZlcnRlZCcpIC1hbmQgJGZuX2lkIC1uZSAkZm5fY3VycmVudCkKICAgICAgICBpZiAoJGZuX29sZCAtb3IgJGZuX2Ryb3ApIHsgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0NoYW5nZScgKCdPcHNcJyArICRmbl9pZCkgfQogICAgfQp9CmZ1bmN0aW9uIFJlZ2lzdGVyLUNoYW5nZVRhc2soW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fRmlsZU5hbWUsIFtzdHJpbmddJGZuX1NoYSwgW2ludF0kZm5fV2luZG93KSB7CiAgICAkZm5fY21kID0gR2V0LUhvc3RSdW5Db21tYW5kIChHZXQtSG9zdFJ1bkZvbGRlciAnQ2hhbmdlJykgJGZuX0ZpbGVOYW1lICRmbl9TaGEgKCd+Q2hhbmdlT3BJZD0nJycgKyAkZm5fT3BJZCArICcnJzsnKSAnQ2hhbmdlUnVuU2hhJwogICAgJGZuX2F0U3RhcnQgPSBOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cAogICAgJGZuX2V2ZXJ5ID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1PbmNlIC1BdCAoW2RhdGV0aW1lXTo6Tm93LkFkZE1pbnV0ZXMoMSkpIC1SZXBldGl0aW9uSW50ZXJ2YWwgKFtUaW1lU3Bhbl06OkZyb21NaW51dGVzKDEpKSAtUmVwZXRpdGlvbkR1cmF0aW9uIChbVGltZVNwYW5dOjpGcm9tU2Vjb25kcygkZm5fV2luZG93ICsgOTAwKSkKICAgICRmbl9sYXRlID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1PbmNlIC1BdCAoW2RhdGV0aW1lXTo6Tm93LkFkZFNlY29uZHMoJGZuX1dpbmRvdyArIDYwKSkKICAgIFJlZ2lzdGVyLUhvc3RSdW5UYXNrIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpICRmbl9jbWQgQCgkZm5fYXRTdGFydCwgJGZuX2V2ZXJ5LCAkZm5fbGF0ZSkgJHRydWUKfQpmdW5jdGlvbiBTdGFydC1DaGFuZ2VUYXNrKFtzdHJpbmddJGZuX09wSWQpIHsKICAgIHRyeSB7IFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGFrZXMgZXZlcnl0aGluZyBvZiBhbiBhcm0gdGhhdCBkaWQgbm90IGZpbmlzaCBhd2F5IGFnYWluOiBub3RoaW5nIGhhcyBiZWVuIGNoYW5nZWQgYnkgdGhlbi4KZnVuY3Rpb24gUmVtb3ZlLUNoYW5nZUFybShbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkdHJ1ZQogICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgIFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KfQoKIyAtLS0tIGFybWluZyAtLS0tCiMgQXJtcyBhIGNoYW5nZSBiZWZvcmUgYW55dGhpbmcgaXMgYWx0ZXJlZC4gJGZuX1NhdmVkIGlzIHdoYXQgdGhlIG1vZHVsZSdzIHJlc3RvcmUgbmVlZHMgKGFueSBKU09OLWFibGUgb2JqZWN0OyBpdCBtdXN0IGJlIHNtYWxsLCBhbmQgYQojIG1vZHVsZSBrZWVwcyBiaWcgZmlsZXMgaW4gdGhlIGZvbGRlcikuICRmbl9XYWl0U2VydmljZXMgYXJlIHNlcnZpY2VzIHRoZSByZXN0b3JlIHdhaXRzIGZvciBhZnRlciBhIHN0YXJ0LXVwLiBUaGUgcnVubmVyIGlzIHRoZQojIG1vZHVsZSdzIHJ1bm5lciBmaWxlOiBpdHMgdGV4dCBhbmQgU0hBLTI1NiAodGhlIGZ1bmN0aW9uIGNoZWNrcyB0aGUgU0hBLTI1Niwgd3JpdGVzIHRoZSBmaWxlIHdpdGggdGhlIGZvbGRlcidzIGFjY2VzcyBsaXN0LCBhbmQKIyByZWdpc3RlcnMgdGhlIHRhc2sgd2l0aCBpdHMgaW5saW5lIGNoZWNrKS4gUmV0dXJucyB7IG9rLCBjb2RlLCByZWFzb24sIHN0YXRlLCBkZWFkbGluZVV0YyB9OgojICAgb2sgdHJ1ZTogIGFybWVkOyB0aGUgcHJvYmUgcmFuIHVuZGVyIFNZU1RFTSBhbmQgdGhlIHRhc2sgaXMgcnVubmluZyBpdHMgd2F0Y2guCiMgICByZXZlcnRfcGVuZGluZzogICAgIGFub3RoZXIgY2hhbmdlIGlzIG9wZW4gKHJlYXNvbiBuYW1lcyBpdHMgb3BJZCkuCiMgICByZXZlcnRfdW5hdmFpbGFibGU6IG5vdGhpbmcgd2FzIGNoYW5nZWQ7IHJlYXNvbiBpcyBhbGxfc2lnbmVkLCBmaWxlc19jaGFuZ2VkLCBmb2xkZXJfYWNsLCBub3RfYXJtZWQgb3IgcHJvYmVfZmFpbGVkLgojICAgYWxyZWFkeV9zdGFydGVkOiAgICB0aGlzIG9wSWQgaGFzIGEgcmVjb3JkLgpmdW5jdGlvbiBJbnN0YWxsLUNoYW5nZVJldmVydChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9Nb2R1bGUsIFtzdHJpbmddJGZuX0FjdGlvbiwgW2ludF0kZm5fV2luZG93LCAkZm5fU2F2ZWQsIFtzdHJpbmdbXV0kZm5fV2FpdFNlcnZpY2VzLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmdbXV0kZm5fU2V0dGxlZCA9IEAoKSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnYWxsX3NpZ25lZCcpIH0KICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJGZuX1J1blRleHQpIC1uZSAkZm5fUnVuU2hhKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ2ZpbGVzX2NoYW5nZWQnKSB9CiAgICAkZm5fbmFtZSA9IEdldC1DaGFuZ2VSdW5uZXJGaWxlICRmbl9Nb2R1bGUgJGZuX1J1blNoYQogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1DaGFuZ2VSZWdpc3RyeQogICAgICAgICRmbl9vbGQgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCkgewogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdhbHJlYWR5X3N0YXJ0ZWQnICcnCiAgICAgICAgICAgICRmbl9yLnN0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX29sZCAnc3RhdGUnKQogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICAgICAgJGZuX29wZW4gPSBHZXQtQ2hhbmdlT3BlbgogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29wZW4pIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3BlbmRpbmcnIChbc3RyaW5nXSRmbl9vcGVuLm9wSWQpKSB9CiAgICAgICAgIyBob3VzZWtlZXBpbmc6IGEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIGNsZWFuZWQgbXVzdCBuZXZlciBzdG9wIGEgY2hhbmdlIGZyb20gYmVpbmcgYXJtZWQKICAgICAgICB0cnkgeyBDbGVhci1DaGFuZ2VSZWNvcmRzICRmbl9TZXR0bGVkIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fc3RhdGUgPSBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdDaGFuZ2UnCiAgICAgICAgICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctSG9zdFJ1bkZvbGRlciAnQ2hhbmdlJzsgJGZuX3N0YXRlID0gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnQ2hhbmdlJyB9CiAgICAgICAgICAgIGlmICgkZm5fc3RhdGUgLW5lICdvaycpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnZm9sZGVyX2FjbCcpIH0KICAgICAgICAgICAgV3JpdGUtSG9zdFJ1bkZpbGUgJ0NoYW5nZScgJGZuX25hbWUgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdub3RfYXJtZWQnCiAgICAgICAgICAgICRmbl9yLmRldGFpbCA9ICd0aGUgcnVubmVyIGZpbGUgY291bGQgbm90IGJlIHdyaXR0ZW46ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZQogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICAgICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICAgICAgJGZuX2Jvb3QgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9ib290ID0gQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSB9IGNhdGNoIHsgJGZuX2Jvb3QgPSAkbnVsbCB9CiAgICAgICAgJGZuX2RlYWRsaW5lID0gQ29udmVydFRvLVRpbWVUZXh0IChbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fV2luZG93KSkKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAnY2hhbmdlJwogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHN0YXRlID0gJ2FybWluZycKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJGZuX2Jvb3QKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgICAgIHJldmVydCA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICAgICAgbW9kdWxlID0gJGZuX01vZHVsZQogICAgICAgICAgICAgICAgZGVhZGxpbmVVdGMgPSAkZm5fZGVhZGxpbmUKICAgICAgICAgICAgICAgIHdpbmRvd1NlY29uZHMgPSAkZm5fV2luZG93CiAgICAgICAgICAgICAgICB0aWNrQXRBcm0gPSAoR2V0LUNoYW5nZVRpY2spCiAgICAgICAgICAgICAgICB0aWNrRnJlcXVlbmN5ID0gW1N5c3RlbS5EaWFnbm9zdGljcy5TdG9wd2F0Y2hdOjpGcmVxdWVuY3kKICAgICAgICAgICAgICAgIGJvb3RBdEFybSA9ICRmbl9ib290CiAgICAgICAgICAgICAgICBzYXZlZCA9ICRmbl9TYXZlZAogICAgICAgICAgICAgICAgd2FpdFNlcnZpY2VzID0gQCgkZm5fV2FpdFNlcnZpY2VzKQogICAgICAgICAgICAgICAgcnVubmVyRmlsZSA9ICRmbl9uYW1lCiAgICAgICAgICAgICAgICBydW5uZXJTaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgICAgICBwcm9iZVJlcXVlc3RlZCA9ICR0cnVlCiAgICAgICAgICAgICAgICBwcm9iZWRBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBrZXB0QXQgPSAkbnVsbAogICAgICAgICAgICAgICAgZm9yY2VBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBkdWVCeSA9ICRudWxsCiAgICAgICAgICAgICAgICByZXN1bHQgPSAkbnVsbAogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIHRyeSB7CiAgICAgICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgICAgICBTZXQtQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgICAgICBSZWdpc3Rlci1DaGFuZ2VUYXNrICRmbl9PcElkICRmbl9uYW1lICRmbl9SdW5TaGEgJGZuX1dpbmRvdwogICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAkZm5fd2h5ID0gJF8uRXhjZXB0aW9uLk1lc3NhZ2UKICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJHRydWUKICAgICAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgICAgICBSZW1vdmUtSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ25vdF9hcm1lZCcKICAgICAgICAgICAgJGZuX3IuZGV0YWlsID0gJ3RoZSByZWNvcmQgb3IgdGhlIHRhc2sgY291bGQgbm90IGJlIG1hZGU6ICcgKyAkZm5fd2h5CiAgICAgICAgICAgIHJldHVybiAkZm5fcgogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KICAgICMgVGhlIGRyeSBydW46IHRoZSB0YXNrIGlzIHN0YXJ0ZWQgb25jZSBhbmQgbXVzdCByZWNvcmQgdGhhdCBpdCByYW4gYXMgU1lTVEVNLCByZWFkIHRoZSByZWNvcmQgYW5kIGNvdWxkIHJlc3RvcmUuCiAgICAkZm5fcHJvYmVkID0gJGZhbHNlCiAgICBpZiAoU3RhcnQtQ2hhbmdlVGFzayAkZm5fT3BJZCkgewogICAgICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDMwKQogICAgICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICRmbl91bnRpbCkgewogICAgICAgICAgICAkZm5feCA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRmbl94ID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQgfSBjYXRjaCB7ICRmbl94ID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl94IC1hbmQgJG51bGwgLW5lIChHZXQtUHJvcCAoR2V0LVByb3AgJGZuX3ggJ3JldmVydCcpICdwcm9iZWRBdCcpKSB7ICRmbl9wcm9iZWQgPSAkdHJ1ZTsgYnJlYWsgfQogICAgICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgICAgIH0KICAgIH0KICAgIGlmICgtbm90ICRmbl9wcm9iZWQpIHsKICAgICAgICBSZW1vdmUtQ2hhbmdlQXJtICRmbl9PcElkCiAgICAgICAgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAncHJvYmVfZmFpbGVkJykKICAgIH0KICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lIC1vciBbc3RyaW5nXSRmbl9lLnN0YXRlIC1uZSAnYXJtaW5nJykgewogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdub3RfYXJtZWQnCiAgICAgICAgICAgICRmbl9yLmRldGFpbCA9ICd0aGUgcmVjb3JkIGlzICcgKyAkKGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJ2dvbmUnIH0gZWxzZSB7IFtzdHJpbmddJGZuX2Uuc3RhdGUgfSkKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ2FybWVkJwogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQogICAgIyBUaGUgd2F0Y2g6IGEgcnVuIG9mIHRoZSB0YXNrIHRoYXQgc3RheXMgdW50aWwgdGhlIGNoYW5nZSBpcyBvdmVyLCBvbiB0aGUgY29tcHV0ZXIncyBvd24gY2xvY2sgb2YgZWxhcHNlZCB0aW1lLgogICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJycgJycKICAgICRmbl9yLnN0YXRlID0gJ2FybWVkJwogICAgJGZuX3IuZGVhZGxpbmVVdGMgPSAkZm5fZGVhZGxpbmUKICAgIHJldHVybiAkZm5fcgp9CgojIC0tLS0ga2VlcCwgcmV2ZXJ0IG5vdywgc3RhdHVzIC0tLS0KIyBXaGF0IGEgcmVxdWVzdCBmb3IgYSBjaGFuZ2UgdGhhdCBpcyBub3QgYXJtZWQgYW5zd2Vycy4KZnVuY3Rpb24gR2V0LUNoYW5nZUFuc3dlcigkZm5fRSkgewogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRSAnc3RhdGUnKQogICAgJGZuX2NvZGUgPSAkZm5fcwogICAgaWYgKCRmbl9zIC1lcSAncmV2ZXJ0ZWQnKSB7ICRmbl9jb2RlID0gJ2FscmVhZHlfcmV2ZXJ0ZWQnIH0KICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJGZuX2NvZGUgJycKICAgICRmbl9yLnN0YXRlID0gJGZuX3MKICAgIHJldHVybiAkZm5fcgp9CiMgS2VlcHMgYSBjaGFuZ2U6IHVuZGVyIHRoZSBsb2NrLCBvbmx5IHdoZW4gaXQgaXMgYXJtZWQgYW5kIG5vdCB5ZXQgZHVlLiBTZXRzIGtlcHQsIHJlbW92ZXMgdGhlIHRhc2sgYW5kIHRoZSBydW5uZXIgZmlsZSwgdGhlbiBjbGVhcnMKIyAiY3VycmVudCIgYW5kIGxldHMgZ28gb2YgdGhlIGxvY2suIFJldHVybnMgeyBvaywgY29kZSB9OiBrZXB0LCBhbHJlYWR5X3JldmVydGVkICh0aGUgaG9zdCBwdXQKIyBpdCBiYWNrKSwgcmV2ZXJ0aW5nLCByZXZlcnRfZmFpbGVkLCByZXZlcnRfZHVlICh0aGUgdGltZSB3YXMgdXAgZmlyc3Q6IHRoZSByZXZlcnQgaXMgc3RhcnRlZCBub3cpLCB1bmtub3duIChubyByZWNvcmQpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlS2VlcChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICd1bmtub3duJyAnJykgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICBpZiAoJGZuX3MgLWVxICdrZXB0JykgeyAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJ2tlcHQnICcnOyAkZm5fci5zdGF0ZSA9ICdrZXB0JzsgcmV0dXJuICRmbl9yIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcpIHsgcmV0dXJuIChHZXQtQ2hhbmdlQW5zd2VyICRmbl9lKSB9CiAgICAgICAgaWYgKChHZXQtQ2hhbmdlRHVlICRmbl9lKSAtbmUgJycpIHsKICAgICAgICAgICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF9kdWUnICcnCiAgICAgICAgICAgICRmbl9yLnN0YXRlID0gJGZuX3MKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9lLnJldmVydCAna2VwdEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAna2VwdCcKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICR0cnVlCiAgICAgICAgUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUgJGZuX09wSWQKICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICdrZXB0JyAnJwogICAgICAgICRmbl9yLnN0YXRlID0gJ2tlcHQnCiAgICAgICAgcmV0dXJuICRmbl9yCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KIyBBc2tzIGZvciB0aGUgcmV2ZXJ0IG5vdzogdGhlIHJlY29yZCBpcyBtYXJrZWQgYW5kIHRoZSB0YXNrIHN0YXJ0ZWQsIHNvIHRoZSByZXZlcnQgaXMgdGhlIHRhc2sncyBhbmQgZG9lcyBub3QgZGVwZW5kIG9uIHRoZQojIGNhbGxlci4gUmV0dXJucyB7IG9rLCBjb2RlIH06IHJldmVydGluZywgb3Igd2hhdCBJbnZva2UtQ2hhbmdlS2VlcCBhbnN3ZXJzIGZvciBhIGNoYW5nZSB0aGF0IGlzIG5vdCBhcm1lZC4KZnVuY3Rpb24gSW52b2tlLUNoYW5nZVJldmVydE5vdyhbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICd1bmtub3duJyAnJykgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7ICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAncmV2ZXJ0aW5nJyAnJzsgJGZuX3Iuc3RhdGUgPSAkZm5fczsgcmV0dXJuICRmbl9yIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcpIHsgcmV0dXJuIChHZXQtQ2hhbmdlQW5zd2VyICRmbl9lKSB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UucmV2ZXJ0ICdmb3JjZUF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9CiAgICAkbnVsbCA9IFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQKICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAncmV2ZXJ0aW5nJyAnJwogICAgJGZuX3Iuc3RhdGUgPSAncmV2ZXJ0aW5nJwogICAgcmV0dXJuICRmbl9yCn0KIyBXaGF0IHRoZSBzZXJ2ZXIgc2V0dGxlcyBhIGNoYW5nZSBmcm9tIChhIHJlYWQ6IGl0IGNoYW5nZXMgbm90aGluZyBhbmQgdGFrZXMgbm8gbG9jaykuIHN0YXRlIGlzIGFybWVkLCBrZXB0LCByZXZlcnRpbmcsIHJldmVydGVkLAojIHJldmVydF9mYWlsZWQgb3IgdW5rbm93biAobm8gcmVjb3JkLCBvciBzdGlsbCBhcm1pbmcpLiBUaGUgcmVzdCBpcyB0aGUgcmVjb3JkJ3Mgb3duIGZhY3RzLCB3aXRoIHRoZSBob3N0J3MgdGltZSBhbmQgYm9vdCB0aW1lLgpmdW5jdGlvbiBHZXQtQ2hhbmdlU3RhdHVzKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBvcElkID0gJGZuX09wSWQ7IHN0YXRlID0gJ3Vua25vd24nOyBub3dVdGMgPSAkZm5fbm93IH0gfQogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKCRmbl9zIC1lcSAnYXJtaW5nJykgeyAkZm5fcyA9ICd1bmtub3duJyB9CiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgc3RhdGUgPSAkZm5fcwogICAgICAgIG1vZHVsZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9yICdtb2R1bGUnKQogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdhY3Rpb24nKQogICAgICAgIGRlYWRsaW5lVXRjID0gKEdldC1Qcm9wICRmbl9yICdkZWFkbGluZVV0YycpCiAgICAgICAgd2luZG93U2Vjb25kcyA9IChHZXQtUHJvcCAkZm5fciAnd2luZG93U2Vjb25kcycpCiAgICAgICAgcHJvYmVkQXQgPSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JykKICAgICAgICBrZXB0QXQgPSAoR2V0LVByb3AgJGZuX3IgJ2tlcHRBdCcpCiAgICAgICAgZHVlQnkgPSAoR2V0LVByb3AgJGZuX3IgJ2R1ZUJ5JykKICAgICAgICByZXN1bHQgPSAoR2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcpCiAgICAgICAgcmV2aXNpb24gPSAoR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBjcmVhdGVkQXQgPSAoR2V0LVByb3AgJGZuX2UgJ2NyZWF0ZWRBdCcpCiAgICAgICAgZW5kZWRBdCA9IChHZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcpCiAgICAgICAgYm9vdFRpbWUgPSAoR2V0LVByb3AgJGZuX2UgJ2Jvb3RUaW1lJykKICAgICAgICBub3dVdGMgPSAkZm5fbm93CiAgICAgICAgdGFza1ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgICAgIHRhc2tFbmFibGVkID0gKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlKQogICAgfQp9CgojIC0tLS0gdGhlIHJ1bm5lciAodGhlIG1vZHVsZSdzIHJ1bm5lciBmaWxlIGNhbGxzIHRoaXMgbGFzdCkgLS0tLQpmdW5jdGlvbiBXYWl0LUNoYW5nZVNlcnZpY2VzKCRmbl9OYW1lcywgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkZm5fdW50aWwpIHsKICAgICAgICAkZm5fYWxsID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCRmbl9OYW1lcykpIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX24gLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIChbc3RyaW5nXSRmbl9uKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zdmMgLWFuZCBbc3RyaW5nXSRmbl9zdmMuU3RhdHVzIC1uZSAnUnVubmluZycpIHsgJGZuX2FsbCA9ICRmYWxzZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fYWxsKSB7IHJldHVybiB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQp9CiMgT25lIGxvb2sgYXQgdGhlIHJlY29yZCwgdW5kZXIgdGhlIGxvY2suIFJldHVybnMgJ3N0YXknIChhcm1lZCwgbm90IGR1ZSksICdkb25lJyAobm90aGluZyBsZWZ0IGZvciB0aGlzIHJ1bikgb3IKIyAnZmluaXNoZWQnIChhIGR1ZSBjaGFuZ2Ugd2FzIHB1dCBiYWNrIGhlcmUpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlU3RlcChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgICAgIGlmICgkZm5fcyAtZXEgJ2FybWluZycpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlUmVxdWVzdGVkJykgLWFuZCAkbnVsbCAtZXEgKEdldC1Qcm9wICRmbl9yICdwcm9iZWRBdCcpKSB7CiAgICAgICAgICAgICAgICAkZm5fb2sgPSAkdHJ1ZQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJ1Jlc3RvcmUtQ2hhbmdlU3RhdGUnIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAnVGVzdC1DaGFuZ2VQcm9iZScgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkZm5fb2sgPSBbYm9vbF0oVGVzdC1DaGFuZ2VQcm9iZSAkZm5fZSkgfQogICAgICAgICAgICAgICAgfSBlbHNlIHsgJGZuX29rID0gJGZhbHNlIH0KICAgICAgICAgICAgICAgIGlmICgkZm5fb2spIHsgU2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JyAoR2V0LU5vd1RleHQpOyBXcml0ZS1DaGFuZ2UgJGZuX2UgfQogICAgICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgICAgICB9CiAgICAgICAgICAgICMgQW4gYXJtIHRoYXQgbmV2ZXIgZmluaXNoZWQ6IHRoZSBjYWxsZXIgZGllZCBiZWZvcmUgYW55dGhpbmcgd2FzIGNoYW5nZWQuCiAgICAgICAgICAgICRmbl9hdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnY3JlYXRlZEF0JykKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0KS5Ub3RhbFNlY29uZHMgLWd0IDEyMCkgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0ZWQnCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICR0cnVlOyBlcnJvcnMgPSBAKCk7IG5vdGUgPSAnYXJtX2FiYW5kb25lZCc7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgICAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcgLWFuZCAkZm5fcyAtbmUgJ3JldmVydGluZycpIHsKICAgICAgICAgICAgIyBvdmVyIGFscmVhZHkgKGEga2VlcCB0aGF0IHJlbW92ZWQgdGhlIHRhc2sgYmVmb3JlIHRoaXMgcnVuIGJlZ2FuLCBvciBhIHJldmVydCB0aGF0IHdhcyBpbnRlcnJ1cHRlZCBhdCBpdHMgZW5kKQogICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkZmFsc2UKICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgIH0KICAgICAgICAkZm5fZHVlID0gJycKICAgICAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7ICRmbl9kdWUgPSAncmVzdW1lZCcgfSBlbHNlIHsgJGZuX2R1ZSA9IEdldC1DaGFuZ2VEdWUgJGZuX2UgfQogICAgICAgIGlmICgkZm5fZHVlIC1lcSAnJykgeyByZXR1cm4gJ3N0YXknIH0KICAgICAgICBXYWl0LUNoYW5nZVNlcnZpY2VzIEAoR2V0LVByb3AgJGZuX3IgJ3dhaXRTZXJ2aWNlcycpIDMwMAogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydGluZycKICAgICAgICBTZXQtUHJvcCAkZm5fciAnZHVlQnknICRmbl9kdWUKICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICAkZm5fcmVzID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fcmVzID0gUmVzdG9yZS1DaGFuZ2VTdGF0ZSAkZm5fZSB9IGNhdGNoIHsgJGZuX3JlcyA9IFtwc2N1c3RvbW9iamVjdF1AeyBvayA9ICRmYWxzZTsgZXJyb3JzID0gQChbc3RyaW5nXSRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9IH0KICAgICAgICAkZm5fZ29vZCA9ICgkbnVsbCAtbmUgJGZuX3JlcyAtYW5kIFtib29sXShHZXQtUHJvcCAkZm5fcmVzICdvaycpKQogICAgICAgICRmbl9lcnJzID0gQCgpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fcmVzKSB7ICRmbl9lcnJzID0gQChHZXQtUHJvcCAkZm5fcmVzICdlcnJvcnMnKSB9CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgICRmbl9yID0gR2V0LVByb3AgJGZuX2UgJ3JldmVydCcKICAgICAgICBpZiAoJGZuX2dvb2QpIHsgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0ZWQnIH0gZWxzZSB7IFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydF9mYWlsZWQnIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRmbl9yICdyZXN1bHQnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fZ29vZDsgZXJyb3JzID0gJGZuX2VycnM7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgIGlmICgtbm90ICRmbl9nb29kKSB7IFNldC1Qcm9wICRmbl9lICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJ3JldmVydF9mYWlsZWQnOyBtZXNzYWdlID0gJ1RoZSBjaGFuZ2UgY291bGQgbm90IGJlIHB1dCBiYWNrIGNvbXBsZXRlbHkuJyB9KSB9CiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgcmV0dXJuICdmaW5pc2hlZCcKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KfQojIFRoZSB3aG9sZSBydW46IGxvb2ssIGFuZCB3aGlsZSB0aGUgY2hhbmdlIGlzIGFybWVkIGFuZCBub3QgZHVlLCBsb29rIGFnYWluIGV2ZXJ5IDUgc2Vjb25kcyBvbiB0aGUgY29tcHV0ZXIncyBvd24gY2xvY2tzLiBBIGR1ZQojIGNoYW5nZSBpcyBwdXQgYmFjazsgdGhlIHRhc2sgaXMgdGhlbiByZW1vdmVkICh0aGUgbGFzdCB0aGluZywgc2luY2UgaXQgbWF5IGVuZCB0aGlzIHByb2Nlc3MpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlUnVubmVyKFtzdHJpbmddJGZuX09wSWQpIHsKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl93aGF0ID0gSW52b2tlLUNoYW5nZVN0ZXAgJGZuX09wSWQKICAgICAgICBpZiAoJGZuX3doYXQgLWVxICdmaW5pc2hlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBpZiAoJGZuX3doYXQgLWVxICdkb25lJykgeyByZXR1cm4gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KfQoKIyBBIEJJVFMgam9iIGJ5IGl0cyBJRCwgYWNyb3NzIGV2ZXJ5IHVzZXIgYW5kIHNlc3Npb24gKHRoZSBydW5uZXIgaXMgU1lTVEVNLCBhbmQgYSByZXN1bWUgbWF5IGNvbWUgZnJvbSBhbm90aGVyIHNlc3Npb24pLiBHZXQtQml0c1RyYW5zZmVyIGNhbm5vdCB0YWtlIC1Kb2JJZAojIHdpdGggLUFsbFVzZXJzIG9uIFdpbmRvd3MgUG93ZXJTaGVsbCA1LjEgKHRoZSBwYXJhbWV0ZXIgc2V0IGNhbm5vdCBiZSByZXNvbHZlZCksIHNvIHRoZSBsaXN0IGlzIGZpbHRlcmVkOyBub3QgZm91bmQgaXMgJG51bGwsIG5ldmVyIGFuIGVycm9yLgpmdW5jdGlvbiBHZXQtQml0c0pvYkJ5SWQoJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChbc3RyaW5nXSRmbl9JZCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5faGl0ID0gQChHZXQtQml0c1RyYW5zZmVyIC1BbGxVc2VycyAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLkpvYklkKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2hpdC5Db3VudCAtZXEgMCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICRmbl9oaXRbMF0KfQpmdW5jdGlvbiBXcml0ZS1SZXN1bHQoJGZuX29rLCAkZm5fZGF0YSwgJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICAkZm5fciA9IFtvcmRlcmVkXUB7IG9rID0gJGZuX29rOyB2ZXJzaW9uID0gJHZlcnNpb247IGRhdGEgPSAkZm5fZGF0YTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoLW5vdCAkZm5fb2spIHsgJGZuX3IuZXJyb3IgPSBbb3JkZXJlZF1AeyBjb2RlID0gJGZuX2NvZGU7IG1lc3NhZ2UgPSAkZm5fbWVzc2FnZSB9IH0KICAgIFtDb25zb2xlXTo6T3V0LldyaXRlTGluZSgnRUFTWVJNTS1XSU5NT0QtUkVTVUxULVYxICcgKyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9yIC1Db21wcmVzcyAtRGVwdGggOCkpCn0KZnVuY3Rpb24gU3RvcC1XaXRoKCRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgV3JpdGUtUmVzdWx0ICRmYWxzZSAkbnVsbCAkZm5fY29kZSAkZm5fbWVzc2FnZQogICAgZXhpdCAwCn0KZnVuY3Rpb24gVGVzdC1QYXJhbSgkZm5fbmFtZSkgewogICAgcmV0dXJuICgkbnVsbCAtbmUgJHAuUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pCn0KZnVuY3Rpb24gR2V0LVRleHQoJGZuX28sICRmbl9uYW1lKSB7CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9vICRmbl9uYW1lCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10kZm5fdgp9CmZ1bmN0aW9uIEdldC1VdGNUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFtkYXRldGltZV0kZm5fdikuVG9Vbml2ZXJzYWxUaW1lKCkuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3NaJykKfQojIEFuIGVudW0ncyBuYW1lIGFzIHNuYWtlX2Nhc2UgdGV4dCAoIlJ1bm5pbmdDcml0aWNhbCIgaXMgInJ1bm5pbmdfY3JpdGljYWwiKS4gU3RhdGVzLCBoZWFsdGggYW5kIHN0YXR1c2VzIGFyZSByZWFkIGFzIGVudW1zIGFuZAojIG5ldmVyIGFzIHRoZSB3b3JkcyBhIGNtZGxldCBwcmludHMsIHdoaWNoIGEgbGFuZ3VhZ2UgcGFjayB0cmFuc2xhdGVzIChBRFItMDA5OSBzZWN0aW9uIDUuMSkuCmZ1bmN0aW9uIENvbnZlcnRUby1FbnVtVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbcmVnZXhdOjpSZXBsYWNlKCRmbl92LlRvU3RyaW5nKCksICcoPzw9W2EtejAtOV0pKD89W0EtWl0pJywgJ18nKSkuVG9Mb3dlckludmFyaWFudCgpCn0KZnVuY3Rpb24gQ29udmVydFRvLUd1aWRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX3YpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CiMgQSBNQUMgYXMgYWE6YmI6Y2M6ZGQ6ZWU6ZmYsIG9yICcnIGZvciBhbiB1bmFzc2lnbmVkIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLU1hY1RleHQoJGZuX3YpIHsKICAgICRmbl9zID0gKFtzdHJpbmddJGZuX3YpLlJlcGxhY2UoJy0nLCAnJykuUmVwbGFjZSgnOicsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fcy5MZW5ndGggLW5lIDEyIC1vciAkZm5fcyAtZXEgJzAwMDAwMDAwMDAwMCcpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoJGZuX3MgLXJlcGxhY2UgJyguLikoPyEkKScsICckMTonKQp9CiMgQ29tcGFjdCBKU09OIG9mIGEgdmFsdWUgYXMgdGV4dCwgYXQgbW9zdCAzLDkwMCBjaGFyYWN0ZXJzLCBmb3IgYSByZXN1bHQncyBvbGQgYW5kIG5ldyB2YWx1ZXMgKHRoZSBhdWRpdCBjb3BpZXMgb25seSB0ZXh0KS4KZnVuY3Rpb24gQ29udmVydFRvLUF1ZGl0VGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3QgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3YgLUNvbXByZXNzIC1EZXB0aCA2CiAgICBpZiAoJGZuX3QuTGVuZ3RoIC1ndCAzOTAwKSB7ICRmbl90ID0gJGZuX3QuU3Vic3RyaW5nKDAsIDM4OTcpICsgJy4uLicgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgQSBDSU0gbWV0aG9kJ3MgcmV0dXJuIGNvZGU6IDAgaXMgZG9uZSwgNDA5NiBzdGFydGVkIGEgam9iLiBUaGUgb3RoZXJzIGFyZSBIeXBlci1WJ3Mgb3duLCBtYXBwZWQgYnkgbnVtYmVyLCBuZXZlciBieSB0ZXh0LgpmdW5jdGlvbiBTdG9wLUZvckNpbUNvZGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDMyNzY4IHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVwb3J0ZWQgdGhhdCB0aGUgb3BlcmF0aW9uIGZhaWxlZC4nIH0KICAgICAgICAzMjc2OSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICAgICAgMzI3NzAgeyBTdG9wLVdpdGggJ25vdF9zdXBwb3J0ZWQnICdUaGlzIEh5cGVyLVYgdmVyc2lvbiBkb2VzIG5vdCBzdXBwb3J0IHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzMgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZWZ1c2VkIGEgcGFyYW1ldGVyIG9mIHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzQgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdUaGUgb2JqZWN0IGlzIGluIHVzZSBieSBhbm90aGVyIEh5cGVyLVYgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc1IHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KICAgICAgICAzMjc3OCB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X21lbW9yeScgJ1RoZSBob3N0IGRvZXMgbm90IGhhdmUgZW5vdWdoIG1lbW9yeSBmb3IgdGhpcy4nIH0KICAgICAgICAzMjc3OSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnSHlwZXItViBjb3VsZCBub3QgZmluZCB0aGUgZmlsZS4nIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnSHlwZXItViByZXR1cm5lZCBjb2RlICcgKyBbc3RyaW5nXSRmbl9Db2RlICsgJy4nKQp9CiMgQSBjYXVnaHQgZXJyb3IsIG1hcHBlZCBieSB0aGUgZXhjZXB0aW9uJ3MgdHlwZSwgaXRzIGVycm9yIGNhdGVnb3J5IChhbiBlbnVtKSBhbmQsIHdoZXJlIGl0IGNhcnJpZXMgb25lLCBIeXBlci1WJ3MgbnVtZXJpYwojIGNvZGUuIFRoZSBtZXNzYWdlIGlzIGNvcGllZCBhcyBkaXNwbGF5IHRleHQgb25seSBhbmQgaXMgbmV2ZXIgcmVhZCB0byBkZWNpZGUgYW55dGhpbmcuCmZ1bmN0aW9uIFN0b3AtRm9ySHlwZXJWRXJyb3IoJGZuX2VycikgewogICAgJGZuX2V4ID0gJGZuX2Vyci5FeGNlcHRpb24KICAgICRmbl90ID0gJGZuX2V4LkdldFR5cGUoKS5OYW1lCiAgICAkZm5fY2F0ID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX2Vyci5DYXRlZ29yeUluZm8pIHsgJGZuX2NhdCA9ICRmbl9lcnIuQ2F0ZWdvcnlJbmZvLkNhdGVnb3J5LlRvU3RyaW5nKCkgfQogICAgaWYgKCRmbl90IC1lcSAnVW5hdXRob3JpemVkQWNjZXNzRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ1Blcm1pc3Npb25EZW5pZWQnKSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICBpZiAoJGZuX3QgLWVxICdGaWxlTm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fdCAtZXEgJ0RpcmVjdG9yeU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ09iamVjdE5vdEZvdW5kJykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIGlmICgkZm5fY2F0IC1lcSAnUmVzb3VyY2VFeGlzdHMnKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQW4gb2JqZWN0IHdpdGggdGhhdCBuYW1lIGFscmVhZHkgZXhpc3RzLicgfQogICAgJGZuX2NvZGUgPSBHZXQtUHJvcCAkZm5fZXggJ0Vycm9yQ29kZScKICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvZGUpIHsKICAgICAgICAkZm5fbiA9IDAKICAgICAgICBpZiAoW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX2NvZGUsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWdlIDMyNzY4IC1hbmQgJGZuX24gLWxlIDMyNzc5KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fbiB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBhY3Rpb24gZmFpbGVkOiAnICsgJGZuX3QgKyAnOiAnICsgJGZuX2V4Lk1lc3NhZ2UpCn0KCiMgVGhlIGZpcnN0IGxpbmUgb2YgZXZlcnkgSHlwZXItViBzY3JpcHQgZXhjZXB0IHN0YXR1cyBhbmQgdG9vbHNfaW5zdGFsbDogcmVmdXNlcywgaW4gdGhpcyBvcmRlciwgYW4gT1Mgb2xkZXIgdGhhbiBTZXJ2ZXIgMjAxNiwKIyBtaXNzaW5nIFBvd2VyU2hlbGwgdG9vbHMgYW5kIGEgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSB0aGF0IGRvZXMgbm90IHJ1bi4KZnVuY3Rpb24gSW1wb3J0LUh5cGVyViB7CiAgICAkZm5fYnVpbGQgPSBbaW50XShHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0pLkJ1aWxkTnVtYmVyCiAgICBpZiAoJGZuX2J1aWxkIC1sdCAxNDM5MykgeyBTdG9wLVdpdGggJ29zX3Vuc3VwcG9ydGVkJyAnSHlwZXItViBtYW5hZ2VtZW50IG5lZWRzIFdpbmRvd3MgU2VydmVyIDIwMTYgb3IgbGF0ZXIuJyB9CiAgICBpZiAoLW5vdCAoR2V0LU1vZHVsZSAtTGlzdEF2YWlsYWJsZSAtTmFtZSBIeXBlci1WKSkgewogICAgICAgIFN0b3AtV2l0aCAnbW9kdWxlX21pc3NpbmcnICdUaGUgSHlwZXItViBQb3dlclNoZWxsIHRvb2xzIGFyZSBub3QgaW5zdGFsbGVkIG9uIHRoaXMgY29tcHV0ZXIuJwogICAgfQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIHZtbXMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyBTdG9wLVdpdGggJ2h5cGVydl9ub3RfcnVubmluZycgJ1RoZSBIeXBlci1WIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgaXMgbm90IHJ1bm5pbmcuJyB9CiAgICBJbXBvcnQtTW9kdWxlIC1OYW1lIEh5cGVyLVYgLUVycm9yQWN0aW9uIFN0b3AKfQoKIyBPYmplY3RzIGFyZSBmb3VuZCBieSB0aGVpciBJRCwgbmV2ZXIgYnkgYSBuYW1lIGEgY21kbGV0IGNvdWxkIHJlYWQgYXMgYSB3aWxkY2FyZDogdGhlIElEIGlzIHBhcnNlZCBhcyBhIEdVSUQsIHRoZSBjbWRsZXQgZ2V0cwojIC1JZCwgYW5kIGV4YWN0bHkgb25lIG9iamVjdCBtdXN0IGNvbWUgYmFjay4gQSBuYW1lIGlzIG9ubHkgZXZlciBjb21wYXJlZCB3aXRoIC1jZXEuCmZ1bmN0aW9uIENvbnZlcnRUby1UYXJnZXRHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZwp9CmZ1bmN0aW9uIEdldC1UYXJnZXRWbShbc3RyaW5nXSRmbl9JZCwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmbl92bSA9ICRmbl9mb3VuZFswXQogICAgaWYgKCRmbl9OYW1lIC1uZSAnJyAtYW5kIC1ub3QgKFtzdHJpbmddJGZuX3ZtLk5hbWUpLkVxdWFscygkZm5fTmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgewogICAgICAgIFN0b3AtV2l0aCAndm1fcmVuYW1lZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaGFzIGJlZW4gcmVuYW1lZC4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nCiAgICB9CiAgICByZXR1cm4gJGZuX3ZtCn0KZnVuY3Rpb24gR2V0LVRhcmdldFN3aXRjaChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIHN3aXRjaCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRDaGVja3BvaW50KFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CiMgQW4gYWRhcHRlciBvciBhbiBpbnRlZ3JhdGlvbiBzZXJ2aWNlIG9mIG9uZSBWTTogbWF0Y2hlZCB3aXRoIC1lcSBvbiBpdHMgSUQsIG9yIG9uIHRoZSBHVUlEIGF0IHRoZSBlbmQgb2YgaXRzIElELgpmdW5jdGlvbiBHZXQtVGFyZ2V0QWRhcHRlcigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgbmV0d29yayBhZGFwdGVyIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldEludGVncmF0aW9uKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgaW50ZWdyYXRpb24gc2VydmljZSB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CgojIFdoYXQgdGhlIHNlcnZlciBhbHNvIGNoZWNrcyBvbiBpdHMgbGFzdCByZWFkIG9mIHRoZSBob3N0OiBhIGNoYW5nZSB0byBhIGNsdXN0ZXJlZCBvciBzaGllbGRlZCBWTSBpcyByZWZ1c2VkIGhlcmUgdG9vLgojIFRoZSBjaGVja3BvaW50IHRoZSBtYWNoaW5lIGlzIGF0IG5vdyAoIk5vdyI6IHRoZSBwYXJlbnQgb2YgaXRzIHJlYWxpemVkIHNldHRpbmdzKSwgYXMgYSBHVUlEIHRleHQsIG9yICcnIGZvciBub25lLiBOZXZlciByZWFkIGl0IGZyb20KIyBHZXQtVk0ncyBQYXJlbnRDaGVja3BvaW50SWQ6IHRoYXQgY2FuIHN0YXkgYXQgdGhlIG9sZCB2YWx1ZSBmb3IgYSBsb25nIHRpbWUgYWZ0ZXIgYSBjaGVja3BvaW50IHdhcyBhcHBsaWVkIChzZWVuIDE1IHNlY29uZHMgYW5kIG1vcmUsCiMgdW50aWwgc29tZXRoaW5nIGxpc3RzIHRoZSBjaGVja3BvaW50cyksIHdoZXJlIHRoZSBzZXR0aW5ncyBvYmplY3Qgc2hvd3MgdGhlIG5ldyBvbmUgYXQgb25jZS4KZnVuY3Rpb24gR2V0LVZtTm93Q2hlY2twb2ludCgkZm5fVm0pIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9mb3VuZCA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uQ29uZmlndXJhdGlvbklEIC1lcSAkZm5faWQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEgLW9yICRudWxsIC1lcSAkZm5fZm91bmRbMF0uUGFyZW50KSB7IHJldHVybiAnJyB9CiAgICAkZm5fcGFyZW50UmVmID0gJGZuX2ZvdW5kWzBdLlBhcmVudAogICAgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYKICAgIGlmICgkZm5fcGFyZW50UmVmIC1pcyBbTWljcm9zb2Z0Lk1hbmFnZW1lbnQuSW5mcmFzdHJ1Y3R1cmUuQ2ltSW5zdGFuY2VdKSB7ICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmLkluc3RhbmNlSUQgfQogICAgJGZuX2lkTWF0Y2ggPSBbcmVnZXhdOjpNYXRjaCgkZm5fcGFyZW50VGV4dCwgJ01pY3Jvc29mdDooWzAtOUEtRmEtZl17OH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17MTJ9KScpCiAgICBpZiAoLW5vdCAkZm5faWRNYXRjaC5TdWNjZXNzKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5faWRNYXRjaC5Hcm91cHNbMV0uVmFsdWUpCn0KZnVuY3Rpb24gVGVzdC1WbVNoaWVsZGVkKCRmbl9WbSkgewogICAgdHJ5IHsgcmV0dXJuICgoSHlwZXItVlxHZXQtVk1TZWN1cml0eSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTdG9wKS5TaGllbGRlZCAtZXEgJHRydWUpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1DaGFuZ2VhYmxlKCRmbl9WbSkgewogICAgaWYgKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpIHsgU3RvcC1XaXRoICdjbHVzdGVyZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBjbHVzdGVyZWQuIE1hbmFnZSBpdCBpbiBGYWlsb3ZlciBDbHVzdGVyIE1hbmFnZXIuJyB9CiAgICBpZiAoVGVzdC1WbVNoaWVsZGVkICRmbl9WbSkgeyBTdG9wLVdpdGggJ3NoaWVsZGVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgc2hpZWxkZWQ7IEVhc3lSTU0gZG9lcyBub3QgY2hhbmdlIGl0LicgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbVN0YXRlKCRmbl9WbSwgW3N0cmluZ1tdXSRmbl9BbGxvd2VkKSB7CiAgICBpZiAoJGZuX0FsbG93ZWQgLW5vdGNvbnRhaW5zIChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSkgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbU9mZigkZm5fVm0pIHsKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkgLW5lICdvZmYnKSB7IFN0b3AtV2l0aCAndm1fbXVzdF9iZV9vZmYnICdUdXJuIHRoZSB2aXJ0dWFsIG1hY2hpbmUgb2ZmIGZpcnN0OyBIeXBlci1WIGRvZXMgbm90IGFsbG93IHRoaXMgY2hhbmdlIHdoaWxlIGl0IHJ1bnMuJyB9Cn0KIyBWTU1TIG1heSBiZSBtZXJnaW5nLCBleHBvcnRpbmcgb3Igc25hcHNob3R0aW5nOiBpdHMgc2Vjb25kYXJ5IG9wZXJhdGlvbmFsIHN0YXR1cyAoYW4gZW51bSkgc2F5cyBzbywgRWFzeVJNTSdzIG93biBydW4gdGFibGUgZG9lcyBub3QuCmZ1bmN0aW9uIFRlc3QtVm1CdXN5KCRmbl9WbSkgewogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fVm0uU2Vjb25kYXJ5T3BlcmF0aW9uYWxTdGF0dXMpKSB7CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fcyAtYW5kICRmbl9zLlRvU3RyaW5nKCkgLW5lICdOb25lJyAtYW5kICRmbl9zLlRvU3RyaW5nKCkgLW5lICdPaycpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBBc3NlcnQtVm1Ob3RCdXN5KCRmbl9WbSkgewogICAgaWYgKFRlc3QtVm1CdXN5ICRmbl9WbSkgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdIeXBlci1WIGlzIHN0aWxsIHdvcmtpbmcgb24gdGhpcyB2aXJ0dWFsIG1hY2hpbmUuIEZvbGxvdyBpdCBpbiBUYXNrcy4nIH0KfQojIEEgVk0gdGhhdCBjcmVhdGlvbiBsZWZ0IGhhbGYtbWFkZSBjYXJyaWVzIHRoZSBtYXJrZXIgaW4gaXRzIG5vdGVzIHVudGlsIHRoZSBsYXN0IHN0ZXAuCmZ1bmN0aW9uIFRlc3QtVm1JbmNvbXBsZXRlKCRmbl9WbSkgewogICAgcmV0dXJuIChbc3RyaW5nXSRmbl9WbS5Ob3RlcykuU3RhcnRzV2l0aCgnRWFzeVJNTTpjcmVhdGluZzonLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpCn0KIyBXYWl0cyBhdCBtb3N0IHRoaXMgbWFueSBzZWNvbmRzICg2MCBhdCBtb3N0KSBmb3IgYSBzdGF0ZTsgcmV0dXJucyB0aGUgVk0gYXMgaXQgaXMgdGhlbi4KZnVuY3Rpb24gV2FpdC1WbVN0YXRlKCRmbl9WbSwgW3N0cmluZ10kZm5fV2FudCwgW2ludF0kZm5fU2Vjb25kcykgewogICAgaWYgKCRmbl9TZWNvbmRzIC1ndCA2MCkgeyAkZm5fU2Vjb25kcyA9IDYwIH0KICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX2N1ciA9ICRmbl9WbQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2N1ciA9IEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fVm0uSWQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fY3VyLlN0YXRlKSAtZXEgJGZuX1dhbnQgLW9yIFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZm5fY3VyIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgfQp9CgojIEEgQ0lNIG1ldGhvZCB0aGF0IHN0YXJ0cyBhIFZNTVMgam9iOiB0aGUgcmV0dXJuIHZhbHVlIDAgaXMgZG9uZSBhbmQgNDA5NiBpcyBhIGpvYiB0aGF0IFRhc2tzIGZvbGxvd3MuIFRoZSByZXN1bHQgaXMKIyB7ZG9uZSwgam9iSWR9OyBhbnkgb3RoZXIgdmFsdWUgaXMgYSByZWZ1c2FsLgpmdW5jdGlvbiBHZXQtSm9iUmVzdWx0KCRmbl9SZXN1bHQpIHsKICAgICRmbl9ydiA9IFtpbnRdJGZuX1Jlc3VsdC5SZXR1cm5WYWx1ZQogICAgaWYgKCRmbl9ydiAtZXEgMCkgeyByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICR0cnVlOyBqb2JJZCA9ICcnIH0gfQogICAgaWYgKCRmbl9ydiAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgJGZuX3J2IH0KICAgICRmbl9pZCA9ICcnCiAgICAkZm5fam9iID0gR2V0LVByb3AgJGZuX1Jlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1uZSAkZm5fam9iKSB7ICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX2pvYiAnSW5zdGFuY2VJRCcpIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJGZhbHNlOyBqb2JJZCA9ICRmbl9pZCB9Cn0KZnVuY3Rpb24gU3RhcnQtVm1tc0pvYigkZm5fVGFyZ2V0LCBbc3RyaW5nXSRmbl9NZXRob2QsICRmbl9Bcmd1bWVudHMpIHsKICAgICRmbl9yID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgJGZuX1RhcmdldCAtTWV0aG9kTmFtZSAkZm5fTWV0aG9kIC1Bcmd1bWVudHMgJGZuX0FyZ3VtZW50cyAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIChHZXQtSm9iUmVzdWx0ICRmbl9yKQp9CgojIFBhdGhzOiBhIGZpeGVkIHZvbHVtZSwgbm9uZSBvZiB0aGUgc3lzdGVtIGZvbGRlcnMsIG5vIDguMyBzaG9ydCBuYW1lIGFuZCBubyByZXBhcnNlIHBvaW50LCBzbyB0aGUgcGF0aCBtZWFucyB3aGF0IGl0IHNheXMuCiMgUG93ZXJTaGVsbCA1LjEgaGFzIG5vIGZpbmFsLXBhdGggY2FsbCB3aXRob3V0IEFkZC1UeXBlLCBzbyBhIHNob3J0IG5hbWUgb3IgYSBsaW5rIGlzIHJlZnVzZWQsIG5vdCByZXNvbHZlZC4gVGhlIHR3byBkZWZhdWx0CiMgZm9sZGVycyBvZiBIeXBlci1WIHVuZGVyIFByb2dyYW1EYXRhIGFyZSBhbGxvd2VkLgpmdW5jdGlvbiBHZXQtUGF0aFJlYXNvbihbc3RyaW5nXSRmbl9QYXRoLCBbYm9vbF0kZm5fQWxsb3dTdGFnaW5nID0gJGZhbHNlKSB7CiAgICBpZiAoJGZuX1BhdGguTGVuZ3RoIC1sdCAzIC1vciAkZm5fUGF0aCAtbm90bWF0Y2ggJ15bQS1aYS16XTpcXCcpIHsgcmV0dXJuICdUaGUgcGF0aCBtdXN0IHN0YXJ0IHdpdGggYSBkcml2ZSBsZXR0ZXIsIGFzIEM6XC4nIH0KICAgIGlmICgkZm5fUGF0aC5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnKSkgLWdlIDAgLW9yICRmbl9QYXRoLkluZGV4T2YoJzonLCAyKSAtZ2UgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBwYXRoIGlzIG5vdCB2YWxpZC4nIH0KICAgICRmbl9kaSA9ICRudWxsCiAgICB0cnkgeyAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9mdWxsLlN1YnN0cmluZygwLCAxKSkgfSBjYXRjaCB7IHJldHVybiAnVGhlIGRyaXZlIGlzIG5vdCB0aGVyZS4nIH0KICAgIGlmICgkZm5fZGkuRHJpdmVUeXBlLlRvU3RyaW5nKCkgLW5lICdGaXhlZCcpIHsgcmV0dXJuICdPbmx5IGEgZml4ZWQgZGlzayBvZiB0aGlzIGNvbXB1dGVyIGNhbiBiZSB1c2VkLicgfQogICAgJGZuX3NlZ21lbnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9zZWdtZW50cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ35bMC05XScpIHsgcmV0dXJuICdBIHNob3J0ICg4LjMpIG5hbWUgaXMgbm90IGFsbG93ZWQgaW4gdGhlIHBhdGguJyB9CiAgICAgICAgIyBBIGZvbGRlciB0aGF0IGhvbGRzIGEgd3JpdGUgaW4gcHJvZ3Jlc3MgaXMgbmV2ZXIgYSBwbGFjZSB0byByZWFkIGZyb20gb3IgYnVpbGQgb24gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkuCiAgICAgICAgaWYgKC1ub3QgJGZuX0FsbG93U3RhZ2luZyAtYW5kICRmbl9zZWcuU3RhcnRzV2l0aCgnLmVhc3lybW0tcGFydGlhbC0nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGhvbGRzIGEgZmlsZSB0aGF0IGlzIHN0aWxsIGJlaW5nIHdyaXR0ZW4sIGFuZCBpcyBub3QgdXNlZC4nIH0KICAgIH0KICAgICRmbl9kYXRhID0gW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnQ29tbW9uQXBwbGljYXRpb25EYXRhJykKICAgICRmbl9vd24gPSBAKChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXEh5cGVyLVYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcVmlydHVhbCBIYXJkIERpc2tzJykpCiAgICAkZm5faW5Pd24gPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9vIGluICRmbl9vd24pIHsgaWYgKCRmbl9mdWxsLkVxdWFscygkZm5fbywgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX28gKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSB7ICRmbl9pbk93biA9ICR0cnVlIH0gfQogICAgaWYgKC1ub3QgJGZuX2luT3duKSB7CiAgICAgICAgJGZuX2Jsb2NrZWQgPSBAKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1dpbmRvd3MnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlc1g4NicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnQnKSkKICAgICAgICBmb3JlYWNoICgkZm5fYiBpbiAkZm5fYmxvY2tlZCkgewogICAgICAgICAgICBpZiAoJGZuX2IgLWFuZCAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9iLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fYiArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgYmVsb25ncyB0byBXaW5kb3dzIG9yIHRvIGEgcHJvZ3JhbSBhbmQgaXMgbm90IHVzZWQgZm9yIHZpcnR1YWwgbWFjaGluZXMuJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnXihFYXN5Uk1NfEVhc3lQYXRjaCknKSB7IHJldHVybiAnQW4gRWFzeVJNTSBmb2xkZXIgaXMgbm90IHVzZWQgZm9yIHZpcnR1YWwgbWFjaGluZXMuJyB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3dhbGsgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMikgKyAnXCcKICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgJGZuX3dhbGsgPSBKb2luLVBhdGggJGZuX3dhbGsgJGZuX3NlZwogICAgICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl93YWxrIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2l0ZW0pIHsgYnJlYWsgfQogICAgICAgIGlmICgoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICdUaGUgcGF0aCBnb2VzIHRocm91Z2ggYSBsaW5rIChhIHJlcGFyc2UgcG9pbnQpLCB3aGljaCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIH0KICAgIHJldHVybiAnJwp9CmZ1bmN0aW9uIEFzc2VydC1Ib3N0UGF0aChbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fd2h5ID0gR2V0LVBhdGhSZWFzb24gJGZuX1BhdGgKICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJGZuX3doeSB9Cn0KCiMgRnJlZSBzcGFjZSBhZnRlciBhIHdyaXRlIG11c3Qgc3RheSBhdCBvciBhYm92ZSB0aGUgbGFyZ2VyIG9mIDEwIHBlcmNlbnQgb2YgdGhlIHZvbHVtZSBhbmQgMjAgR2lCOiBIeXBlci1WIHBhdXNlcyBldmVyeSBWTSBvbiBhCiMgZnVsbCB2b2x1bWUuICRmbl9CeXRlcyBpcyB3aGF0IHRoZSBjaGFuZ2Ugd2lsbCB3cml0ZS4KIyBUaGUgc2l6ZSBhbmQgZnJlZSBzcGFjZSBvZiB0aGUgdm9sdW1lIG9mIGEgcGF0aCAoYSBzZWFtOiB0aGUgaGFybmVzcyByZXBsYWNlcyBpdCB3aXRoIGEgZml4ZWQgdm9sdW1lIHNvIHRoZSByZXNlcnZlIGlzIGFsd2F5cyBjaGVja2VkKS4KZnVuY3Rpb24gR2V0LVZvbHVtZVNwYWNlKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpKQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyB0b3RhbCA9IFtsb25nXSRmbl9kaS5Ub3RhbFNpemU7IGZyZWUgPSBbbG9uZ10kZm5fZGkuQXZhaWxhYmxlRnJlZVNwYWNlIH0KfQojIFdoYXQgdGhlIG90aGVyIG9wZW4gb3BlcmF0aW9ucyBoYXZlIHJlc2VydmVkIG9uIHRoZSB2b2x1bWUgb2YgYSBwYXRoOiB0aGUgc2VydmVyIHNlbmRzIF9yZXNlcnZlZCBhcyB7Ijxsb3dlci1jYXNlIGRyaXZlIGxldHRlcj4iOiBieXRlc30KIyAoY29udHJhY3Qgc2VjdGlvbiA0KTsgdGhlIGJvZHkgcGFzc2VzIGl0IGluIGFzICRmbl9SZXNlcnZlZCAoR2V0LVByb3AgJHAgJ19yZXNlcnZlZCcpLCBiZWNhdXNlIGEgbGlicmFyeSBuZXZlciByZWFkcyAkcCBpdHNlbGYgKHRoZSBBU1QgY2hlY2sKIyBmb2xsb3dzIGEgdmFsdWUgbWFkZSBmcm9tICRwIGJ5IHZhcmlhYmxlIG5hbWUgdGhyb3VnaCB0aGUgd2hvbGUgc2NyaXB0KS4gQSAkbnVsbCwgYSBtaXNzaW5nIGtleSBvciBhIHZhbHVlIHRoYXQgaXMgbm8gbnVtYmVyIGlzIG5vbmUuCmZ1bmN0aW9uIEdldC1SZXNlcnZlZEJ5dGVzKFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZXNlcnZlZCkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSAtb3IgJG51bGwgLWVxICRmbl9SZXNlcnZlZCkgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9SZXNlcnZlZCAkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl9uID0gW2xvbmddMAogICAgaWYgKC1ub3QgW2xvbmddOjpUcnlQYXJzZSgoW3N0cmluZ10kZm5fdiksIFtyZWZdJGZuX24pIC1vciAkZm5fbiAtbHQgMCkgeyByZXR1cm4gW2xvbmddMCB9CiAgICByZXR1cm4gJGZuX24KfQpmdW5jdGlvbiBHZXQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fdm9sID0gR2V0LVZvbHVtZVNwYWNlICRmbl9QYXRoCiAgICAkZm5fcmVzZXJ2ZSA9IFtsb25nXVttYXRoXTo6TWF4KFtkb3VibGVdKCRmbl92b2wudG90YWwgLyAxMCksIFtkb3VibGVdKDIwR0IpKQogICAgJGZuX290aGVyID0gR2V0LVJlc2VydmVkQnl0ZXMgJGZuX1BhdGggJGZuX1Jlc2VydmVkCiAgICAkZm5fYWZ0ZXIgPSBbbG9uZ10kZm5fdm9sLmZyZWUgLSAkZm5fb3RoZXIgLSAkZm5fQnl0ZXMKICAgIHJldHVybiBbb3JkZXJlZF1AeyBvayA9ICgkZm5fYWZ0ZXIgLWdlICRmbl9yZXNlcnZlKTsgZnJlZUJ5dGVzID0gW2xvbmddJGZuX3ZvbC5mcmVlOyByZXNlcnZlQnl0ZXMgPSAkZm5fcmVzZXJ2ZTsgcmVzZXJ2ZWRCeXRlcyA9ICRmbl9vdGhlcjsgYWZ0ZXJCeXRlcyA9ICRmbl9hZnRlciB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3MgPSBHZXQtU3BhY2VSZXNlcnZlICRmbl9QYXRoICRmbl9CeXRlcyAkZm5fUmVzZXJ2ZWQKICAgIGlmICgtbm90ICRmbl9zLm9rKSB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X3NwYWNlJyAnVGhlcmUgaXMgbm90IGVub3VnaCBmcmVlIHNwYWNlIG9uIHRoYXQgZGlzazsgSHlwZXItViBwYXVzZXMgZXZlcnkgdmlydHVhbCBtYWNoaW5lIG9uIGEgZnVsbCBkaXNrLicgfQp9CgojIEV2ZXJ5IGZpbGUgYW55IFZNIG9yIGNoZWNrcG9pbnQgdXNlcywgZm91bmQgb25jZTogZWFjaCBoYXJkIGRpc2sgYW5kIHRoZSBwYXJlbnRzIHVwIGl0cyBjaGFpbiwgZWFjaCBEVkQsIGFuZCB0aGUgcGFyZW50cwojIHRoYXQgdW5hdHRhY2hlZCBkaWZmZXJlbmNpbmcgZGlza3MgaW4gdGhlIHVzdWFsIGZvbGRlcnMgbmFtZS4gRWFjaCBmaWxlIGxpc3RzIHdobyB1c2VzIGl0ICh7a2luZCwgaWQsIG5hbWV9OiB2bSwgY2hlY2twb2ludCwKIyBkdmQsIHBhcmVudCBvZiBhbiBvd25lciwgY2hpbGQgZGlzaykuIEEgZGlzayBvdXRzaWRlIHRoZSBmb2xkZXJzIGl0IHNjYW5zLCB3aG9zZSBjaGlsZCBpcyBub3QgYXR0YWNoZWQgYW55d2hlcmUsIGlzIG5vdAojIGZvdW5kLCBhbmQgdGhlIGRpYWxvZ3Mgc2F5IHNvLgpmdW5jdGlvbiBBZGQtRGlza1VzZSgkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSA9IEAoKSB9CiAgICAkZm5fVXNlLkZpbGVzWyRmbl9rZXldICs9IFtwc2N1c3RvbW9iamVjdF1AeyBraW5kID0gJGZuX0tpbmQ7IGlkID0gJGZuX093bmVySWQ7IG5hbWUgPSAkZm5fT3duZXJOYW1lIH0KfQpmdW5jdGlvbiBHZXQtVmhkSW5mbygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX1VzZS5WaGQuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuICRmbl9Vc2UuVmhkWyRmbl9rZXldIH0KICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gSHlwZXItVlxHZXQtVkhEIC1QYXRoICRmbl9QYXRoIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9Vc2UuVmhkWyRmbl9rZXldID0gJGZuX2luZm8KICAgIHJldHVybiAkZm5faW5mbwp9CmZ1bmN0aW9uIEFkZC1EaXNrQ2hhaW4oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICAkZm5fY3VyID0gJGZuX1BhdGgKICAgICRmbl9raW5kID0gJGZuX0tpbmQKICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgNjQgLWFuZCAtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9jdXIpOyAkZm5faSsrKSB7CiAgICAgICAgQWRkLURpc2tVc2UgJGZuX1VzZSAkZm5fY3VyICRmbl9raW5kICRmbl9Pd25lcklkICRmbl9Pd25lck5hbWUKICAgICAgICAkZm5fa2luZCA9ICdwYXJlbnQnCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9jdXIKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pbmZvKSB7IGJyZWFrIH0KICAgICAgICAkZm5fY3VyID0gW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoCiAgICB9Cn0KZnVuY3Rpb24gQWRkLURpc2tGb2xkZXIoJGZuX1VzZSwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gfQogICAgJGZuX2ZpbGVzID0gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uRXh0ZW5zaW9uIC1tYXRjaCAnXlwuKHZoZHx2aGR4fGF2aGR8YXZoZHgpJCcgfSkKICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9maWxlcykgewogICAgICAgIGlmICgkZm5fVXNlLlNjYW5uZWQgLWdlIDIwMDApIHsgJGZuX1VzZS5UcnVuY2F0ZWQgPSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICAkZm5fVXNlLlNjYW5uZWQrKwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fZi5GdWxsTmFtZQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2luZm8gLWFuZCAtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkpIHsKICAgICAgICAgICAgQWRkLURpc2tDaGFpbiAkZm5fVXNlIChbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpICdjaGlsZCcgJycgJGZuX2YuRnVsbE5hbWUKICAgICAgICB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LURpc2tVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fdXNlID0gQHsgRmlsZXMgPSBAe307IFZoZCA9IEB7fTsgVHJ1bmNhdGVkID0gJGZhbHNlOyBTY2FubmVkID0gMCB9CiAgICAkZm5fc2NhbiA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3ZtLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAndm0nICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3ZtLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2NoZWNrcG9pbnQnICRmbl9pZCAoW3N0cmluZ10kZm5fcy5OYW1lKSB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fcy5OYW1lKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5fdm0uUGF0aCwgW3N0cmluZ10kZm5fdm0uU25hcHNob3RGaWxlTG9jYXRpb24pKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICB9CiAgICAkZm5faCA9IEh5cGVyLVZcR2V0LVZNSG9zdAogICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl9oLlZpcnR1YWxIYXJkRGlza1BhdGgsIFtzdHJpbmddJGZuX2guVmlydHVhbE1hY2hpbmVQYXRoKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgkZm5fRm9sZGVycykpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyhbc3RyaW5nXSRmbl9mKS5Ub0xvd2VySW52YXJpYW50KCldID0gW3N0cmluZ10kZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9zY2FuLlZhbHVlcykgeyBBZGQtRGlza0ZvbGRlciAkZm5fdXNlICRmbl9mIH0KICAgIHJldHVybiAkZm5fdXNlCn0KIyBXaG8gdXNlcyBhIGZpbGUsIGFzIGFuIGFycmF5IChlbXB0eSB3aGVuIG5vIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gcmVhY2hlcyBpdCkuCmZ1bmN0aW9uIEdldC1EaXNrVXNlcnMoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gQCgpIH0KICAgIHJldHVybiBAKCRmbl9Vc2UuRmlsZXNbJGZuX2tleV0pCn0KCiMgQSBwYWdlIG9mIHJvd3M6IHNvcnRlZCBieSBuYW1lIChpZ25vcmluZyBjYXNlKSBhbmQgdGhlbiBJRCwgYWZ0ZXIgdGhlIGN1cnNvciAiPGlkPnw8bmFtZT4iIG9mIHRoZSBsYXN0IHJvdyBvZiB0aGUgcHJldmlvdXMKIyBwYWdlLCBhdCBtb3N0ICRmbl9TaXplIHJvd3MsIGFuZCBjdXQgc28gdGhhdCB0aGUgSlNPTiBzdGF5cyB1bmRlciAkZm5fTWF4Qnl0ZXMuIFJldHVybnMge2l0ZW1zLCBuZXh0LCB0b3RhbH0uCmZ1bmN0aW9uIEdldC1Sb3dUZXh0KCRmbl9Sb3csIFtzdHJpbmddJGZuX0tleSkgewogICAgaWYgKCRmbl9Sb3cgLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9Sb3cuQ29udGFpbnMoJGZuX0tleSkpIHsgcmV0dXJuIFtzdHJpbmddJGZuX1Jvd1skZm5fS2V5XSB9CiAgICAgICAgcmV0dXJuICcnCiAgICB9CiAgICByZXR1cm4gR2V0LVRleHQgJGZuX1JvdyAkZm5fS2V5Cn0KZnVuY3Rpb24gR2V0LVJvd0tleShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9JZCkgeyByZXR1cm4gKCRmbl9OYW1lLlRvTG93ZXJJbnZhcmlhbnQoKSArIFtzdHJpbmddW2NoYXJdMSArICRmbl9JZCkgfQpmdW5jdGlvbiBHZXQtU29ydGVkUm93cygkZm5fUm93cykgewogICAgJGZuX3Jvd3MgPSBAKCRmbl9Sb3dzKQogICAgaWYgKCRmbl9yb3dzLkNvdW50IC1sdCAyKSB7IHJldHVybiAkZm5fcm93cyB9CiAgICAkZm5fa2V5cyA9IFtzdHJpbmdbXV1AKCRmbl9yb3dzIHwgRm9yRWFjaC1PYmplY3QgeyBHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkXyAnbmFtZScpIChHZXQtUm93VGV4dCAkXyAnaWQnKSB9KQogICAgJGZuX2l0ZW1zID0gW29iamVjdFtdXSRmbl9yb3dzCiAgICBbQXJyYXldOjpTb3J0KCRmbl9rZXlzLCAkZm5faXRlbXMsIFtTdHJpbmdDb21wYXJlcl06Ok9yZGluYWwpCiAgICByZXR1cm4gJGZuX2l0ZW1zCn0KZnVuY3Rpb24gTGltaXQtUGFnZSgkZm5fUm93cywgW3N0cmluZ10kZm5fQWZ0ZXIsIFtpbnRdJGZuX1NpemUsIFtpbnRdJGZuX01heEJ5dGVzKSB7CiAgICAkZm5fcm93cyA9IEAoR2V0LVNvcnRlZFJvd3MgJGZuX1Jvd3MpCiAgICAkZm5fdG90YWwgPSAkZm5fcm93cy5Db3VudAogICAgJGZuX3N0YXJ0ID0gMAogICAgaWYgKCRmbl9BZnRlci5MZW5ndGggLWdlIDM3IC1hbmQgJGZuX0FmdGVyWzM2XSAtZXEgJ3wnKSB7CiAgICAgICAgJGZuX2N1cnNvciA9IEdldC1Sb3dLZXkgJGZuX0FmdGVyLlN1YnN0cmluZygzNykgJGZuX0FmdGVyLlN1YnN0cmluZygwLCAzNikuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgJGZuX3N0YXJ0ID0gJGZuX3RvdGFsCiAgICAgICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAkZm5fdG90YWw7ICRmbl9pKyspIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddOjpDb21wYXJlT3JkaW5hbCgoR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICduYW1lJykgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnaWQnKSksICRmbl9jdXJzb3IpIC1ndCAwKSB7ICRmbl9zdGFydCA9ICRmbl9pOyBicmVhayB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3Rha2UgPSBbbWF0aF06Ok1pbigkZm5fU2l6ZSwgJGZuX3RvdGFsIC0gJGZuX3N0YXJ0KQogICAgaWYgKCRmbl90YWtlIC1sdCAwKSB7ICRmbl90YWtlID0gMCB9CiAgICAkZm5fcGFnZSA9IEAoKQogICAgaWYgKCRmbl90YWtlIC1ndCAwKSB7ICRmbl9wYWdlID0gQCgkZm5fcm93c1skZm5fc3RhcnQuLigkZm5fc3RhcnQgKyAkZm5fdGFrZSAtIDEpXSkgfQogICAgd2hpbGUgKCRmbl9wYWdlLkNvdW50IC1ndCAxIC1hbmQgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fcGFnZSAtQ29tcHJlc3MgLURlcHRoIDYpLkxlbmd0aCAtZ3QgJGZuX01heEJ5dGVzKSB7CiAgICAgICAgJGZuX3BhZ2UgPSBAKCRmbl9wYWdlWzAuLihbaW50XVttYXRoXTo6Rmxvb3IoJGZuX3BhZ2UuQ291bnQgKiAzIC8gNCkgLSAxKV0pCiAgICB9CiAgICAkZm5fbmV4dCA9ICRudWxsCiAgICBpZiAoJGZuX3N0YXJ0ICsgJGZuX3BhZ2UuQ291bnQgLWx0ICRmbl90b3RhbCkgewogICAgICAgICRmbl9sYXN0ID0gJGZuX3BhZ2VbJGZuX3BhZ2UuQ291bnQgLSAxXQogICAgICAgICRmbl9uZXh0ID0gKFtzdHJpbmddJGZuX2xhc3QuaWQpICsgJ3wnICsgKFtzdHJpbmddJGZuX2xhc3QubmFtZSkKICAgIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBpdGVtcyA9ICRmbl9wYWdlOyBuZXh0ID0gJGZuX25leHQ7IHRvdGFsID0gJGZuX3RvdGFsIH0KfQoKIyBPbmUgcmVhZCBvZiB0aGUgd2hvbGUgaG9zdCBmb3IgdGhlIGxpc3RzOiBvbmUgR2V0LVZNLCBvbmUgcXVlcnkgZm9yIHRoZSBCSU9TIHNlcmlhbHMgb2YgdGhlIHJlYWxpemVkIHNldHRpbmdzIGFuZCBvbmUKIyBHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsIGZvciB0aGUgTUFDcy4gTm8gcGVyLVZNIGNhbGwgYW5kIG5vIElQIGFkZHJlc3NlcyAodGhvc2UgYXJlIGluIHZtX2dldCkuCmZ1bmN0aW9uIEdldC1WbUluZGV4IHsKICAgICRmbl92bXMgPSBAKEh5cGVyLVZcR2V0LVZNKQogICAgJGZuX2lkcyA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciKSkgewogICAgICAgICRmbl9pZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5WaXJ0dWFsU3lzdGVtSWRlbnRpZmllcildID0gW3BzY3VzdG9tb2JqZWN0XUB7IHNlcmlhbCA9IFtzdHJpbmddJGZuX3MuQklPU1NlcmlhbE51bWJlcjsgZ3VpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5CSU9TR1VJRCB9CiAgICB9CiAgICAkZm5fbWFjcyA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwpKSB7CiAgICAgICAgaWYgKCRmbl9hLklzTWFuYWdlbWVudE9zIC1lcSAkdHJ1ZSAtb3IgJG51bGwgLWVxICRmbl9hLlZNSWQpIHsgY29udGludWUgfQogICAgICAgICRmbl9rID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9hLlZNSWQKICAgICAgICAkZm5fbSA9IENvbnZlcnRUby1NYWNUZXh0ICRmbl9hLk1hY0FkZHJlc3MKICAgICAgICBpZiAoJGZuX20gLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoLW5vdCAkZm5fbWFjcy5Db250YWluc0tleSgkZm5faykpIHsgJGZuX21hY3NbJGZuX2tdID0gQCgpIH0KICAgICAgICAkZm5fbWFjc1skZm5fa10gKz0gJGZuX20KICAgIH0KICAgIHJldHVybiBAeyBWbXMgPSAkZm5fdm1zOyBJZHMgPSAkZm5faWRzOyBNYWNzID0gJGZuX21hY3MgfQp9CmZ1bmN0aW9uIENvbnZlcnRUby1WbVJvdygkZm5fVm0sICRmbl9JbmRleCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX3NlcmlhbCA9ICcnCiAgICBpZiAoJGZuX0luZGV4Lklkcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9zZXJpYWwgPSAkZm5fSW5kZXguSWRzWyRmbl9pZF0uc2VyaWFsIH0KICAgICRmbl9tID0gQCgpCiAgICBpZiAoJGZuX0luZGV4Lk1hY3MuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fbSA9IEAoJGZuX0luZGV4Lk1hY3NbJGZuX2lkXSkgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgaWQgPSAkZm5faWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZQogICAgICAgIHN0YXRlID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZQogICAgICAgIGdlbmVyYXRpb24gPSBbaW50XSRmbl9WbS5HZW5lcmF0aW9uCiAgICAgICAgdmVyc2lvbiA9IFtzdHJpbmddJGZuX1ZtLlZlcnNpb24KICAgICAgICBjcHVDb3VudCA9IFtpbnRdJGZuX1ZtLlByb2Nlc3NvckNvdW50CiAgICAgICAgY3B1VXNhZ2UgPSBbaW50XSRmbl9WbS5DUFVVc2FnZQogICAgICAgIG1lbW9yeUFzc2lnbmVkID0gW2xvbmddJGZuX1ZtLk1lbW9yeUFzc2lnbmVkCiAgICAgICAgbWVtb3J5RGVtYW5kID0gW2xvbmddJGZuX1ZtLk1lbW9yeURlbWFuZAogICAgICAgIG1lbW9yeVN0YXJ0dXAgPSBbbG9uZ10kZm5fVm0uTWVtb3J5U3RhcnR1cAogICAgICAgIGR5bmFtaWNNZW1vcnkgPSAoJGZuX1ZtLkR5bmFtaWNNZW1vcnlFbmFibGVkIC1lcSAkdHJ1ZSkKICAgICAgICB1cHRpbWVTZWNvbmRzID0gW2xvbmddKFt0aW1lc3Bhbl0kZm5fVm0uVXB0aW1lKS5Ub3RhbFNlY29uZHMKICAgICAgICBoZWFydGJlYXQgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLkhlYXJ0YmVhdAogICAgICAgIHJlcGxpY2F0aW9uSGVhbHRoID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5SZXBsaWNhdGlvbkhlYWx0aAogICAgICAgIGNsdXN0ZXJlZCA9ICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKQogICAgICAgIGluY29tcGxldGUgPSAoVGVzdC1WbUluY29tcGxldGUgJGZuX1ZtKQogICAgICAgIGJ1c3kgPSAoVGVzdC1WbUJ1c3kgJGZuX1ZtKQogICAgICAgIGJpb3NTZXJpYWwgPSAkZm5fc2VyaWFsCiAgICAgICAgbWFjcyA9ICRmbl9tCiAgICB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIEZhaWx1cmUgc2FmZXR5IChBRFItMDA5OSBzZWN0aW9uIDFiLCBkb2NzL25vdGVzL2h5cGVydi1zYWZldHktY29udHJhY3QubWQpOiB0aGUgam91cm5hbCwgdGhlIGhvc3QgaG9sZCwgdGhlIGpvYiByZWFkZXJzLAojIHRoZSBmaWxlcyB0aGF0IG11c3Qgbm90IGJlIGRlbGV0ZWQsIGFuZCB0aGUgcnVubmVyJ3MgZmlsZXMgYW5kIHRhc2suIFRoZSBqb3VybmFsIGFuZCB0aGUgaG9sZHMgYXJlIGluIHRoZSByZWdpc3RyeSB1bmRlcgojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cSHlwZXJWLCBhbmQgZXZlcnkgd3JpdGVyIHRha2VzIHRoZSBtYWNoaW5lLXdpZGUgam91cm5hbCBtdXRleC4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKIyAtLS0tIHRoZSByZWdpc3RyeSBhbmQgdGhlIG11dGV4OiBob3N0cnVuJ3MgaGVscGVycyAod2lubW9kL2hvc3RydW4vc3JjL2xpYi50eHQpIHdpdGggdGhpcyBtb2R1bGUncyByb290LCB1bmRlciB0b2RheSdzIG5hbWVzIC0tLS0KZnVuY3Rpb24gR2V0LU9wUmVnaXN0cnlCYXNlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkJhc2UpIH0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5IHsgSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgQCgnT3BzJywgJ1RvbWJzdG9uZXMnLCAnSG9sZCcpIH0KZnVuY3Rpb24gT3Blbi1PcEtleShbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgeyByZXR1cm4gKE9wZW4tSG9zdFJ1bktleSAnSHlwZXJWJyAkZm5fU3ViICRmbl9Xcml0ZSkgfQpmdW5jdGlvbiBUZXN0LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIE5ldy1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgTmV3LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YiB9CmZ1bmN0aW9uIFJlbW92ZS1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YiB9CmZ1bmN0aW9uIEdldC1PcFN1YktleU5hbWVzKFtzdHJpbmddJGZuX1N1YikgeyByZXR1cm4gKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBHZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KZnVuY3Rpb24gU2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSAkZm5fVGV4dCB9CmZ1bmN0aW9uIFJlYWQtT3BKc29uKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKFJlYWQtSG9zdFJ1bkpzb24gJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLU9wSm91cm5hbCBsZXRzIGl0IGdvLgpmdW5jdGlvbiBMb2NrLU9wSm91cm5hbCB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdIeXBlclYnKSB9CmZ1bmN0aW9uIFVubG9jay1PcEpvdXJuYWwoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CgojIC0tLS0gdGhlIGhvc3QgaG9sZCAoY29udHJhY3Qgc2VjdGlvbiAzKTogd3JpdHRlbiBiZWZvcmUgdGhlIGpvdXJuYWwgZW50cnksIHJlYWQgYnkgdGhlIGhvc3QncyBvd24gY2xvY2sgLS0tLQpmdW5jdGlvbiBOZXctSG9zdEhvbGRPYmplY3QoW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVm0sICRmbl9MaW1pdHMpIHsKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIHN0YXJ0ZWRBdCA9ICRmbl9ub3cKICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ub3cKICAgICAgICBzdGFsbGVkTGltaXRTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdzdGFsbGVkTGltaXRTZWNvbmRzJykgMjg4MDApCiAgICAgICAgY2VpbGluZ1NlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ2NlaWxpbmdTZWNvbmRzJykgNjA0ODAwKQogICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgIHZtID0gJGZuX1ZtCiAgICB9Cn0KZnVuY3Rpb24gV3JpdGUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0hvbGQpIHsKICAgIE5ldy1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKQogICAgU2V0LU9wVmFsdWUgKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0hvbGQgLUNvbXByZXNzKQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkKSB7IFJlbW92ZS1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKSB9CiMgTGl2ZSB3aGVuIGJvdGggYXJlIHRydWUgYnkgdGhlIGhvc3QncyBjbG9jazogdW5kZXIgdGhlIGNlaWxpbmcgc2luY2UgaXQgc3RhcnRlZCwgYW5kIG5vdCBzdGFsbGVkLiBBIGNsb2NrIHRoYXQgd2VudCBiYWNrIGlzIGxpdmUuCiMgQSB2YWx1ZSB0aGF0IGNhbm5vdCBiZSByZWFkIGlzIGxpdmUgdG9vOiBub3QgaG9sZGluZyBpcyB0aGUgb25lIG1pc3Rha2UgdGhhdCBtYXR0ZXJzLgpmdW5jdGlvbiBUZXN0LUhvbGRMaXZlKCRmbl9Ib2xkLCBbZGF0ZXRpbWVdJGZuX05vdykgewogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLnN0YXJ0ZWRBdAogICAgICAgICRmbl9sYXN0ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9zdGFydGVkIC1vciAkbnVsbCAtZXEgJGZuX2xhc3QpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICAkZm5fYWdlID0gKCRmbl9Ob3cgLSAkZm5fc3RhcnRlZCkuVG90YWxTZWNvbmRzCiAgICAgICAgJGZuX2lkbGUgPSAoJGZuX05vdyAtICRmbl9sYXN0KS5Ub3RhbFNlY29uZHMKICAgICAgICByZXR1cm4gKCRmbl9hZ2UgLWx0IFtkb3VibGVdJGZuX0hvbGQuY2VpbGluZ1NlY29uZHMgLWFuZCAkZm5faWRsZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5zdGFsbGVkTGltaXRTZWNvbmRzKQogICAgfSBjYXRjaCB7IHJldHVybiAkdHJ1ZSB9Cn0KIyBFdmVyeSBob2xkIG9uIHRoaXMgY29tcHV0ZXI6IHtvcElkLCBob2xkLCBsaXZlLCBoYXNFbnRyeX0uCmZ1bmN0aW9uIEdldC1Ib3N0SG9sZHMgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgICRmbl9ub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdIb2xkJykpIHsKICAgICAgICAkZm5faG9sZCA9ICRudWxsCiAgICAgICAgJGZuX2xpdmUgPSAkdHJ1ZQogICAgICAgIHRyeSB7ICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5faWQpICdob2xkJyB9IGNhdGNoIHsgJGZuX2hvbGQgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faG9sZCkgeyAkZm5fbGl2ZSA9IFRlc3QtSG9sZExpdmUgJGZuX2hvbGQgJGZuX25vdyB9CiAgICAgICAgJGZuX3Jvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9wSWQgPSAkZm5faWQ7IGhvbGQgPSAkZm5faG9sZDsgbGl2ZSA9ICRmbl9saXZlOyBoYXNFbnRyeSA9IChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5faWQpKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQpmdW5jdGlvbiBUZXN0LUhvc3RIb2xkIHsKICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LUhvc3RIb2xkcykpIHsgaWYgKCRmbl9oLmxpdmUpIHsgcmV0dXJuICR0cnVlIH0gfQogICAgcmV0dXJuICRmYWxzZQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2YgYSBob2xkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBTZXQtSG9zdEhvbGRGaWVsZHMoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0ZpZWxkcykgewogICAgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcKICAgIGlmICgkbnVsbCAtZXEgJGZuX2hvbGQpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgeyBTZXQtUHJvcCAkZm5faG9sZCAoW3N0cmluZ10kZm5faykgJGZuX0ZpZWxkc1skZm5fa10gfQogICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKfQoKIyAtLS0tIHRoZSBqb3VybmFsIGVudHJ5IChjb250cmFjdCBzZWN0aW9uIDEpIC0tLS0KZnVuY3Rpb24gUmVhZC1PcEVudHJ5KFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLU9wSnNvbiAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBXcml0ZXMgdGhlIGVudHJ5OiByZXZpc2lvbiBwbHVzIG9uZSwgdGhlIGJvb3QgdGltZSBhbmQgdGhlIHRpbWUgb2YgdGhlIHdyaXRlLCBmbHVzaGVkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBXcml0ZS1PcEVudHJ5KCRmbl9FKSB7CiAgICBTZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nIChbaW50XSRmbl9FLnJldmlzaW9uICsgMSkKICAgIFNldC1Qcm9wICRmbl9FICdib290VGltZScgKENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkpCiAgICBTZXQtUHJvcCAkZm5fRSAndXBkYXRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAkZm5fdGV4dCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRSAtQ29tcHJlc3MgLURlcHRoIDEyCiAgICBpZiAoJGZuX3RleHQuTGVuZ3RoIC1ndCAyNjIxNDQpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gaXMgdG9vIGxhcmdlLicgfQogICAgU2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJGZuX0Uub3BJZCkgJ2VudHJ5JyAkZm5fdGV4dAogICAgcmV0dXJuICRmbl9FCn0KZnVuY3Rpb24gTmV3LU9wU3RlcE9iamVjdChbaW50XSRmbl9JbmRleCwgJGZuX0RlZikgewogICAgJGZuX29uRmFpbCA9ICdpbnRlcnJ1cHQnCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ29uRmFpbCcpIC1lcSAnZW5kJykgeyAkZm5fb25GYWlsID0gJ2VuZCcgfQogICAgJGZuX3JvbGxiYWNrID0gJG51bGwKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSAtbmUgJycpIHsgJGZuX3JvbGxiYWNrID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGluZGV4ID0gJGZuX0luZGV4CiAgICAgICAgbmFtZSA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICduYW1lJykKICAgICAgICB0aXRsZSA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICd0aXRsZScpCiAgICAgICAgc3RhdGUgPSAncGVuZGluZycKICAgICAgICB3cml0aW5nID0gKChHZXQtRmllbGQgJGZuX0RlZiAnd3JpdGluZycpIC1lcSAkdHJ1ZSkKICAgICAgICBhdG9taWMgPSAoKEdldC1GaWVsZCAkZm5fRGVmICdhdG9taWMnKSAtZXEgJHRydWUpCiAgICAgICAgYXdhaXQgPSAoKEdldC1GaWVsZCAkZm5fRGVmICdhd2FpdCcpIC1lcSAkdHJ1ZSkKICAgICAgICBvbkZhaWwgPSAkZm5fb25GYWlsCiAgICAgICAgcm9sbGJhY2sgPSAkZm5fcm9sbGJhY2sKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgam9iS2luZCA9ICRudWxsCiAgICAgICAgc3RhcnRpbmdBdCA9ICRudWxsCiAgICAgICAgc3RhcnRlZEF0ID0gJG51bGwKICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICBwZXJjZW50ID0gMAogICAgICAgIHByb2dyZXNzID0gJG51bGwKICAgICAgICBqb2IgPSAkbnVsbAogICAgICAgIHdvcmsgPSAkbnVsbAogICAgICAgIGF0dGVtcHQgPSAxCiAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgIG91dHB1dHMgPSBAKCkKICAgIH0KfQojIENyZWF0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5IGZvciBvbmUgb3BlcmF0aW9uLCB1bmRlciB0aGUgam91cm5hbCBtdXRleC4ge2NyZWF0ZWQsIGVudHJ5fTogY3JlYXRlZCBpcyBmYWxzZSB3aGVuIHRoZQojIG9wZXJhdGlvbiBJRCBpcyBhbHJlYWR5IHRoZXJlIChhbiBlbnRyeSBvciBhIHRvbWJzdG9uZSksIGFuZCBub3RoaW5nIGlzIGNoYW5nZWQgdGhlbi4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZgojIHtuYW1lLCB0aXRsZSwgd3JpdGluZywgYXRvbWljLCBvbkZhaWwsIHJvbGxiYWNrfTsgJGZuX0xpbWl0cyBpcyB0aGUgc2VydmVyJ3MgX2hvbGQgKHtzdGFsbGVkTGltaXRTZWNvbmRzLCBjZWlsaW5nU2Vjb25kc30pIG9yICRudWxsLgpmdW5jdGlvbiBOZXctT3BKb3VybmFsKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX0FjdGlvbiwgW3N0cmluZ10kZm5fVm1JZCwgW3N0cmluZ10kZm5fVm1OYW1lLCBbc3RyaW5nW11dJGZuX1BhcnRzLCAkZm5fUGFyYW1zLCAkZm5fU3RlcHMsIFtzdHJpbmddJGZuX1N0ZXBzU2hhLCBbc3RyaW5nXSRmbl9SdW5TaGEsICRmbl9MaW1pdHMsIFtzdHJpbmddJGZuX1NhZmVUZXh0KSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgICAgICBpZiAoKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKSkgLW9yIChUZXN0LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGZuX09wSWQpKSkgewogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkZmFsc2U7IGVudHJ5ID0gKFJlYWQtT3BFbnRyeSAkZm5fT3BJZCkgfQogICAgICAgIH0KICAgICAgICAkZm5faG9sZCA9IE5ldy1Ib3N0SG9sZE9iamVjdCAkZm5fS2luZCAkZm5fVm1OYW1lICRmbl9MaW1pdHMKICAgICAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAogICAgICAgICRmbl9saXN0ID0gQCgpCiAgICAgICAgJGZuX2kgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fU3RlcHMpKSB7ICRmbl9saXN0ICs9IChOZXctT3BTdGVwT2JqZWN0ICRmbl9pICRmbl9kKTsgJGZuX2krKyB9CiAgICAgICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICAgICAgJGZuX2UgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIHJ1bm5lckpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBvcElkID0gJGZuX09wSWQKICAgICAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgICAgIGFjdGlvbiA9ICRmbl9BY3Rpb24KICAgICAgICAgICAgdm1JZCA9ICQoaWYgKCRmbl9WbUlkIC1lcSAnJykgeyAkbnVsbCB9IGVsc2UgeyAkZm5fVm1JZCB9KQogICAgICAgICAgICB2bU5hbWUgPSAkKGlmICgkZm5fVm1OYW1lIC1lcSAnJykgeyAkbnVsbCB9IGVsc2UgeyAkZm5fVm1OYW1lIH0pCiAgICAgICAgICAgIGhvc3ROYW1lID0gW0Vudmlyb25tZW50XTo6TWFjaGluZU5hbWUKICAgICAgICAgICAgcGFydHMgPSBAKCRmbl9QYXJ0cykKICAgICAgICAgICAgcGFyYW1zID0gJGZuX1BhcmFtcwogICAgICAgICAgICBzdGF0ZSA9ICdzdGFydGluZycKICAgICAgICAgICAgZGlyZWN0aW9uID0gJ2ZvcndhcmQnCiAgICAgICAgICAgIHNhZmVTdGF0ZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gKCRmbl9LaW5kICsgJy5zdGFydCcpOyB0ZXh0ID0gJGZuX1NhZmVUZXh0IH0KICAgICAgICAgICAgZXBvY2ggPSAxCiAgICAgICAgICAgIHJldmlzaW9uID0gMAogICAgICAgICAgICBib290VGltZSA9ICRudWxsCiAgICAgICAgICAgIHN0ZXBzU2hhID0gJGZuX1N0ZXBzU2hhCiAgICAgICAgICAgIGh2cnVuU2hhID0gJGZuX1J1blNoYQogICAgICAgICAgICBjcmVhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGFja0F0ID0gJG51bGwKICAgICAgICAgICAgc3RhcnRlZEF0ID0gJG51bGwKICAgICAgICAgICAgdXBkYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ob2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgICAgICBwZXJjZW50ID0gMAogICAgICAgICAgICBzdGVwcyA9IEAoJGZuX2xpc3QpCiAgICAgICAgICAgIG91dHB1dHMgPSBAKCkKICAgICAgICAgICAgY2xvc2VkQnkgPSAkbnVsbAogICAgICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgICAgIHJ1bm5lciA9ICRudWxsCiAgICAgICAgfQogICAgICAgIE5ldy1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9lCiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJHRydWU7IGVudHJ5ID0gKFJlYWQtT3BFbnRyeSAkZm5fT3BJZCkgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2Ygb25lIHN0ZXAgKGEgaGFzaHRhYmxlIG9mIG5hbWUgYW5kIHZhbHVlKS4gQSBjaGFuZ2Ugb2YgcGVyY2VudCwgcHJvZ3Jlc3Mgb3Igc3RhdGUgaXMgcHJvZ3Jlc3M6IHRoZSBlbnRyeSdzIGxhc3QKIyBwcm9ncmVzcyB0aW1lIG1vdmVzLCBhbmQgdGhlIGNhbGxlciB0aGVuIG1vdmVzIHRoZSBob2xkJ3MgKFNhdmUtT3BFbnRyeSBkb2VzIGJvdGgpLgpmdW5jdGlvbiBTZXQtT3BTdGVwKCRmbl9FLCBbaW50XSRmbl9JbmRleCwgJGZuX0ZpZWxkcykgewogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fSW5kZXhdCiAgICAkZm5fcHJvZ3Jlc3MgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgewogICAgICAgICRmbl9uYW1lID0gW3N0cmluZ10kZm5fawogICAgICAgICMgQSBqb2IncyBvd24gcGVyY2VudGFnZSBjYW4gZmFsbCBiZXR3ZWVuIHR3byByZWFkcyAoMjAsIDc2LCA0MCB3YXMgc2VlbiBvbiBhIHNhdmUpOyBhIHN0ZXAncyBuZXZlciBkb2VzIHdoaWxlIGl0IHJ1bnMuIEEgY2hhbmdlCiAgICAgICAgIyB0aGF0IGFsc28gc2V0cyB0aGUgc3RlcCdzIHN0YXRlIChhIHN0YXJ0LCBhIHJlc3RhcnQgb2YgdGhlIHN0ZXApIG1heSBzZXQgYW55IHZhbHVlLgogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1hbmQgQCgkZm5fRmllbGRzLktleXMpIC1ub3Rjb250YWlucyAnc3RhdGUnKSB7CiAgICAgICAgICAgICRmbl9vbGQgPSBHZXQtUHJvcCAkZm5fcyAncGVyY2VudCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fb2xkIC1hbmQgW2ludF0kZm5fRmllbGRzWyRmbl9rXSAtbHQgW2ludF0kZm5fb2xkKSB7IGNvbnRpbnVlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLW9yICRmbl9uYW1lIC1lcSAncHJvZ3Jlc3MnIC1vciAkZm5fbmFtZSAtZXEgJ3N0YXRlJykgewogICAgICAgICAgICBpZiAoKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAoR2V0LVByb3AgJGZuX3MgJGZuX25hbWUpIC1Db21wcmVzcyAtRGVwdGggNCkgLW5lIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0ZpZWxkc1skZm5fa10gLUNvbXByZXNzIC1EZXB0aCA0KSkgeyAkZm5fcHJvZ3Jlc3MgPSAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9zICRmbl9uYW1lICRmbl9GaWVsZHNbJGZuX2tdCiAgICB9CiAgICBpZiAoJGZuX3Byb2dyZXNzKSB7IFNldC1Qcm9wICRmbl9FICdsYXN0UHJvZ3Jlc3NBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICByZXR1cm4gJGZuX3Byb2dyZXNzCn0KIyBBbiBvdXRwdXQgaXMgd3JpdHRlbiBiZWZvcmUgdGhlIHN0ZXAgdGhhdCBtYWtlcyBpdCBydW5zIChzdGF0ZSBwbGFubmVkKSBhbmQgc2V0IHRvIGV4aXN0cyBvbmNlIHRoZSBlZmZlY3QgaXMgc2Vlbi4KZnVuY3Rpb24gQWRkLU9wT3V0cHV0KCRmbl9FLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WYWx1ZSwgW2ludF0kZm5fU3RlcCwgW2Jvb2xdJGZuX0NhbmRpZGF0ZSwgJGZuX1NpemUpIHsKICAgICRmbl9pbmRleCA9IEAoJGZuX0Uub3V0cHV0cykuQ291bnQKICAgICRmbl9vID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGluZGV4ID0gJGZuX2luZGV4OyBraW5kID0gJGZuX0tpbmQ7IHZhbHVlID0gJGZuX1ZhbHVlOyBzdGVwID0gJGZuX1N0ZXA7IHN0YXRlID0gJ3BsYW5uZWQnOyBsZWZ0b3ZlckNhbmRpZGF0ZSA9ICRmbl9DYW5kaWRhdGU7IHNpemUgPSAkZm5fU2l6ZSB9CiAgICBTZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycgQChAKCRmbl9FLm91dHB1dHMpICsgJGZuX28pCiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9TdGVwXQogICAgU2V0LVByb3AgJGZuX3MgJ291dHB1dHMnIEAoQCgkZm5fcy5vdXRwdXRzKSArICRmbl9pbmRleCkKICAgIHJldHVybiAkZm5faW5kZXgKfQojIFdyaXRlcyB0aGUgZW50cnkgdW5kZXIgdGhlIG11dGV4IGFuZCwgd2hlbiBwcm9ncmVzcyB3YXMgbWFkZSwgbW92ZXMgdGhlIGhvbGQncyBwcm9ncmVzcyB0aW1lIHRvIHRoZSBlbnRyeSdzLiBSZXR1cm5zIHRoZSBlbnRyeS4KZnVuY3Rpb24gU2F2ZS1PcEVudHJ5KCRmbl9FLCBbYm9vbF0kZm5fUHJvZ3Jlc3MpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fRQogICAgICAgIGlmICgkZm5fUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJGZuX0Uub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kZm5fRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJGZuX0UubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX0UKfQojIC0tLS0gdGhlIGZvbGRlcnMgYSBtYWNoaW5lIGxlYXZlcyBlbXB0eSAob25seSBSZW1vdmUtRm9sZGVySWZFbXB0eSByZW1vdmVzIG9uZSwgYW5kIGl0IG5ldmVyIHRha2VzIGEgZm9sZGVyIHRoYXQgaG9sZHMgYW55dGhpbmcpIC0tLS0KIyBUaGUgZm9sZGVycyBIeXBlci1WIG1ha2VzIGluc2lkZSBhIG1hY2hpbmUncyBmb2xkZXIuIEEgbW92ZSBsZWF2ZXMgIlVuZG9Mb2cgQ29uZmlndXJhdGlvbiIgYmVoaW5kLCBlbXB0eS4KZnVuY3Rpb24gR2V0LVZtU3ViRm9sZGVyTmFtZXMgeyByZXR1cm4gQCgnVmlydHVhbCBNYWNoaW5lcycsICdTbmFwc2hvdHMnLCAnVmlydHVhbCBIYXJkIERpc2tzJywgJ1VuZG9Mb2cgQ29uZmlndXJhdGlvbicsICdQbGFubmVkIFZpcnR1YWwgTWFjaGluZXMnKSB9CgojIEEgZm9sZGVyIGdvZXMgb25seSB3aGVuIGl0IGlzIGVtcHR5LCBpcyBub3QgYSBkcml2ZSByb290IG9yIGEgZGVmYXVsdCBmb2xkZXIgb2YgdGhlIGhvc3QsIGFuZCBwYXNzZXMgdGhlIHBhdGggcnVsZXMuCmZ1bmN0aW9uIFJlbW92ZS1FbXB0eUZvbGRlcihbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgJGZuX0ZvbGRlci5UcmltRW5kKCdcJykuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX0RlZmF1bHRzKSB7IGlmICgkZm5fZCAtYW5kICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkVxdWFscygkZm5fZC5UcmltRW5kKCdcJyksICdPcmRpbmFsSWdub3JlQ2FzZScpKSB7IHJldHVybiAkZmFsc2UgfSB9CiAgICByZXR1cm4gKFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9Gb2xkZXIpCn0KCiMgQSBmb2xkZXIgYW5kIHRoZSBmb2xkZXJzIGluIGl0LCBkZWVwZXN0IGZpcnN0LCBlYWNoIG9ubHkgd2hlbiBpdCBob2xkcyBub3RoaW5nLiBOZXZlciB0aHJvdWdoIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUVtcHR5VHJlZShbc3RyaW5nXSRmbl9Gb2xkZXIsIFtpbnRdJGZuX0RlcHRoKSB7CiAgICBpZiAoJGZuX0RlcHRoIC1ndCA0IC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikgLW9yIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fRm9sZGVyKSkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRm9sZGVyKSkgeyBSZW1vdmUtRW1wdHlUcmVlICRmbl9kICgkZm5fRGVwdGggKyAxKSB9CiAgICBbdm9pZF0oUmVtb3ZlLUZvbGRlcklmRW1wdHkgJGZuX0ZvbGRlcikKfQoKIyBUaGUgZm9sZGVycyB0aGlzIGhvc3QncyByZWNvcmRzLCBhbmQgdGhlIHRvbWJzdG9uZXMgb2YgaXRzIG9sZCBvbmVzLCBrbm93IGFzIHRoaXMgdmlydHVhbCBtYWNoaW5lJ3Mgb3duIChHZXQtT3BGb2xkZXJzKS4KZnVuY3Rpb24gR2V0LVZtS25vd25Gb2xkZXJzKFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9pZCB9IGNhdGNoIHsgJGZuX2UgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kIFtzdHJpbmddJGZuX2Uudm1JZCAtZXEgJGZuX1ZtSWQpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LU9wRm9sZGVycyAkZm5fZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICRmbl90ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGZuX2lkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJGZuX3QgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdCAtYW5kIFtzdHJpbmddKEdldC1Qcm9wICRmbl90ICd2bUlkJykgLWVxICRmbl9WbUlkKSB7ICRmbl9mb3VuZCArPSBAKEdldC1Qcm9wICRmbl90ICdmb2xkZXJzJykgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX2ZvdW5kIHwgV2hlcmUtT2JqZWN0IHsgJG51bGwgLW5lICRfIH0pCn0KCiMgV2hldGhlciBhbiBlbXB0eSBmb2xkZXIgdGhlIG1hY2hpbmUncyBmaWxlcyB3ZXJlIGluIG1heSBnbzogb25seSBvbmUgRWFzeVJNTSBtYWRlIGZvciBpdCAoYSBtb3ZlJ3MgbmV3IGZvbGRlcikgb3Igb25lIHdpdGgKIyB0aGUgbWFjaGluZSdzIG5hbWUsIGFuZCBuZXZlciBhIGRyaXZlIHJvb3QsIGEgZGVmYXVsdCBmb2xkZXIgb2YgdGhlIGhvc3Qgb3IgYSBmb2xkZXIgYWJvdmUgb25lLiBBIGZvbGRlciBzb21lb25lIGNob3NlCiMgdGhhdCBoZWxkIHRoaXMgbWFjaGluZSdzIGZpbGVzIGFuZCBub3cgaG9sZHMgbm90aGluZyBzdGF5czogaXQgbWF5IGJlIHdoZXJlIG90aGVycyBnbyBuZXh0LgpmdW5jdGlvbiBUZXN0LVZtT3duRm9sZGVyKFtzdHJpbmddJGZuX0ZvbGRlciwgW3N0cmluZ10kZm5fVm1OYW1lLCBbYm9vbF0kZm5fTWFkZSwgW3N0cmluZ1tdXSRmbl9EZWZhdWx0cykgewogICAgJGZuX2RpciA9ICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpCiAgICBpZiAoJGZuX2Rpci5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiAkZm5fRGVmYXVsdHMpIHsgaWYgKCRmbl9kIC1hbmQgKCRmbl9kLlRyaW1FbmQoJ1wnKSArICdcJykuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJGZhbHNlIH0gfQogICAgcmV0dXJuICgkZm5fTWFkZSAtb3IgKCRmbl9WbU5hbWUgLW5lICcnIC1hbmQgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLWVxICRmbl9WbU5hbWUpKQp9CgojIFJlbW92ZXMgdGhlIGZvbGRlcnMgb2YgYSBtYWNoaW5lIHRoYXQgYXJlIGxlZnQgZW1wdHkgb25jZSBpdCwgb3IgaXRzIGZpbGVzLCBhcmUgZ29uZS4gVHdvIGtpbmRzLCBib3RoIHRoZSBtYWNoaW5lJ3Mgb3duOgojICAgKiB0aGUgZm9sZGVycyBuYW1lZCBieSBpdHMgSUQgdGhhdCBIeXBlci1WIG1ha2VzIChhIHJlcGxpY2EncyAiSHlwZXItViBSZXBsaWNhXFZpcnR1YWwgaGFyZCBkaXNrc1w8SUQ+IiBhbmQgaXRzIGxpa2UpLAojICAgICBiZWxvdyB0aGUgbWFjaGluZSdzIG93biBmb2xkZXJzLCB0aGUgaG9zdCdzIGRlZmF1bHQgZm9sZGVycyBhbmQgdGhlIGZvbGRlcnMgaXRzIGZpbGVzIHdlcmUgaW47CiMgICAqIHRoZSBmb2xkZXJzIGl0cyBmaWxlcyB3ZXJlIGluOiBvbmUgYSBtb3ZlIG1hZGUgb3IgYSByZWNvcmQgbmFtZXMsIG9yIG9uZSB3aXRoIHRoZSBtYWNoaW5lJ3MgbmFtZS4KIyAkZm5fRmlsZXMgYXJlIGZpbGVzIG9mIHRoZSBtYWNoaW5lIHRoYXQgd2VyZSBkZWxldGVkIG9yIGxlZnQgYmVoaW5kLCAkZm5fUm9vdHMgaXRzIGZvbGRlcnMgYXMgSHlwZXItViBoYWQgdGhlbS4KZnVuY3Rpb24gUmVtb3ZlLVZtRW1wdHlGb2xkZXJzKFtzdHJpbmddJGZuX1ZtTmFtZSwgW3N0cmluZ10kZm5fVm1JZCwgJGZuX0ZpbGVzLCBbc3RyaW5nW11dJGZuX1Jvb3RzLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICAkZm5fYnlJZCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdAogICAgaWYgKCRmbl9WbUlkIC1uZSAnJykgewogICAgICAgICMgQSBmb2xkZXIgbmFtZWQgYnkgdGhlIElEIHNpdHMgaW4gb25lIG9mIHRob3NlIEh5cGVyLVYgbWFrZXM6IHRoZSBvbmUgYWJvdmUgdGhhdCBpcyB3aGVyZSBpdHMgb3RoZXJzIGFyZS4KICAgICAgICAkZm5fYmFzZXMgPSBAKEAoJGZuX1Jvb3RzKSArIEAoJGZuX0RlZmF1bHRzKSkKICAgICAgICBmb3JlYWNoICgkZm5fYXQgaW4gQChAKCRmbl9Sb290cykgKyBAKCRmbl9GaWxlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0gfCBGb3JFYWNoLU9iamVjdCB7IFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoW3N0cmluZ10kXykgfSkgfCBXaGVyZS1PYmplY3QgeyAkXyB9KSkgewogICAgICAgICAgICAkZm5fZGlyID0gKFtzdHJpbmddJGZuX2F0KS5UcmltRW5kKCdcJykKICAgICAgICAgICAgaWYgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1uZSAkZm5fVm1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgIFt2b2lkXSRmbl9ieUlkLkFkZCgkZm5fZGlyKQogICAgICAgICAgICAkZm5fYmFzZXMgKz0gW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fZGlyKSkKICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2Jhc2UgaW4gQCgkZm5fYmFzZXMgfCBXaGVyZS1PYmplY3QgeyAkXyB9IHwgU2VsZWN0LU9iamVjdCAtVW5pcXVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fcm9vdCBpbiBAKCRmbl9iYXNlLCAoSm9pbi1QYXRoICRmbl9iYXNlICdIeXBlci1WIFJlcGxpY2EnKSkpIHsKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9zdWIgaW4gKEdldC1WbVN1YkZvbGRlck5hbWVzKSkgeyBbdm9pZF0kZm5fYnlJZC5BZGQoKEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9yb290ICRmbl9zdWIpICRmbl9WbUlkKSkgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2ZvdW5kID0gQHt9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKEdldC1WbUtub3duRm9sZGVycyAkZm5fVm1JZCkpIHsKICAgICAgICAkZm5fZGlyID0gKFtzdHJpbmddJGZuX2sucGF0aCkuVHJpbUVuZCgnXCcpCiAgICAgICAgaWYgKCRmbl9kaXIgLW5lICcnKSB7ICRmbl9mb3VuZFskZm5fZGlyXSA9ICgkZm5fZm91bmRbJGZuX2Rpcl0gLWVxICR0cnVlIC1vciAkZm5fay5tYWRlIC1lcSAkdHJ1ZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgkZm5fRmlsZXMgfCBXaGVyZS1PYmplY3QgeyAkXyB9KSkgewogICAgICAgICRmbl9kaXIgPSBbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoW3N0cmluZ10kZm5fZikKICAgICAgICBpZiAoJGZuX1ZtSWQgLW5lICcnIC1hbmQgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLWVxICRmbl9WbUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLWVxICdWaXJ0dWFsIEhhcmQgRGlza3MnKSB7ICRmbl9kaXIgPSBbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX2RpcikgfQogICAgICAgIGlmICgkZm5fVm1OYW1lIC1uZSAnJyAtYW5kICRmbl9kaXIgLW5lICcnIC1hbmQgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLWVxICRmbl9WbU5hbWUgLWFuZCAtbm90ICRmbl9mb3VuZC5Db250YWluc0tleSgkZm5fZGlyKSkgeyAkZm5fZm91bmRbJGZuX2Rpcl0gPSAkZmFsc2UgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2RpciBpbiAkZm5fYnlJZCkgeyBSZW1vdmUtRW1wdHlUcmVlICRmbl9kaXIgMCB9CiAgICBmb3JlYWNoICgkZm5fZGlyIGluIEAoJGZuX2ZvdW5kLktleXMgfCBTb3J0LU9iamVjdCAtUHJvcGVydHkgTGVuZ3RoIC1EZXNjZW5kaW5nKSkgewogICAgICAgIGlmICgtbm90IChUZXN0LVZtT3duRm9sZGVyICRmbl9kaXIgJGZuX1ZtTmFtZSAkZm5fZm91bmRbJGZuX2Rpcl0gJGZuX0RlZmF1bHRzKSkgeyBjb250aW51ZSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3N1YiBpbiAoR2V0LVZtU3ViRm9sZGVyTmFtZXMpKSB7IFt2b2lkXShSZW1vdmUtRW1wdHlGb2xkZXIgKEpvaW4tUGF0aCAkZm5fZGlyICRmbl9zdWIpICRmbl9EZWZhdWx0cykgfQogICAgICAgIFt2b2lkXShSZW1vdmUtRW1wdHlGb2xkZXIgJGZuX2RpciAkZm5fRGVmYXVsdHMpCiAgICB9Cn0KCiMgVGhlIGZvbGRlcnMgYSByZWNvcmQga25vd3MgYXMgaXRzIHZpcnR1YWwgbWFjaGluZSdzIG93bjogb25lIGl0IG1hZGUgZm9yIHRoZSBtYWNoaW5lJ3MgZmlsZXMgKG1hZGUpLCBhbmQgdGhlIG9uZXMgdGhlCiMgbWFjaGluZSB3YXMgbW92ZWQgb3IgY29waWVkIGZyb20gb3IgdG8uCmZ1bmN0aW9uIEdldC1PcEZvbGRlcnMoJGZuX0UpIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgJGZuX21vdmVzID0gQCgnc3RvcmFnZV9tb3ZlJywgJ21pZ3JhdGVfc2VuZCcsICdtaWdyYXRlX3JlY2VpdmUnLCAnaW1wb3J0X2NvcHknKQogICAgZm9yZWFjaCAoJGZuX28gaW4gQChHZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycpKSB7CiAgICAgICAgJGZuX2sgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fbyAna2luZCcpCiAgICAgICAgaWYgKCRmbl9rIC1lcSAnbWFkZUZvbGRlcicpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICR0cnVlIH0gfQogICAgICAgIGVsc2VpZiAoJGZuX2sgLWVxICdmb2xkZXInIC1hbmQgJGZuX21vdmVzIC1jb250YWlucyBbc3RyaW5nXSRmbl9FLmtpbmQpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICRmYWxzZSB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQpmdW5jdGlvbiBOZXctT3BUb21ic3RvbmUoJGZuX0UpIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICBvcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAgICAga2luZCA9IFtzdHJpbmddJGZuX0Uua2luZAogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddJGZuX0UuYWN0aW9uCiAgICAgICAgdm1JZCA9ICRmbl9FLnZtSWQKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddJGZuX0Uuc3RhdGUKICAgICAgICBlbmRlZEF0ID0gJGZuX0UuZW5kZWRBdAogICAgICAgIGVwb2NoID0gW2ludF0kZm5fRS5lcG9jaAogICAgICAgIHRvbWJzdG9uZWRBdCA9IChHZXQtTm93VGV4dCkKICAgICAgICBmb2xkZXJzID0gQChHZXQtT3BGb2xkZXJzICRmbl9FKQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIEEgVk0gYnkgaXRzIElEIGFzIEh5cGVyLVYncyBXTUkgc2hvd3MgaXQgYXQgdGhpcyBtb21lbnQ6IHtzdGF0dXNlcyAoT3BlcmF0aW9uYWxTdGF0dXMpLCBlbmFibGVkU3RhdGUsIHJvb3QgKHdoZXJlIGl0cyBjb25maWd1cmF0aW9uIGlzKX0sCiMgb3IgJG51bGwgd2hlbiB0aGlzIGhvc3QgaGFzIG5vIHN1Y2ggVk0uIE5ldmVyIGZyb20gR2V0LVZNOiBpbiBhIHByb2Nlc3MgdGhhdCBsaXZlcyBvbiAodGhlIHJ1bm5lciksIEdldC1WTSBoYW5kcyBiYWNrIHRoZSBvYmplY3QgaXQgbWFkZQojIGJlZm9yZSwgYW5kIGEgVk0gdGhhdCBhcnJpdmVkIGR1cmluZyBhIG1vdmUga2VwdCAibWlncmF0aW5nIiB0aGVyZSBmb3IgZ29vZCAoc2VlbiBvbiB0aGUgbGFiLCBXMy0zKTsgTXN2bV9Db21wdXRlclN5c3RlbSBpcyByZWFkIGFuZXcuCmZ1bmN0aW9uIEdldC1WbUNpbU5vdyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkXyAnTmFtZScpKSAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9ICcnCiAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpIC1lcSAkZm5faWQpIHsgJGZuX3Jvb3QgPSBHZXQtVGV4dCAkZm5fc2V0ICdDb25maWd1cmF0aW9uRGF0YVJvb3QnIH0KICAgIH0KICAgICRmbl9zdGF0dXNlcyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3YgaW4gQChHZXQtUHJvcCAkZm5fY3NbMF0gJ09wZXJhdGlvbmFsU3RhdHVzJykpIHsgaWYgKCRudWxsIC1uZSAkZm5fdikgeyAkZm5fc3RhdHVzZXMgKz0gW2ludF0kZm5fdiB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc3RhdHVzZXMgPSAkZm5fc3RhdHVzZXM7IGVuYWJsZWRTdGF0ZSA9IFtpbnRdKEdldC1Qcm9wICRmbl9jc1swXSAnRW5hYmxlZFN0YXRlJyk7IHJvb3QgPSAkZm5fcm9vdCB9Cn0KIyBUaGUgYXdhaXQgc3RlcCBvZiBhIHJlY2VpdmU6ICdkb25lJyB3aGVuIGEgVk0gd2l0aCB0aGlzIElEIGlzIHJlZ2lzdGVyZWQgb24gdGhpcyBob3N0IGFuZCBzZXR0bGVkIChubyBzZWNvbmRhcnkgc3RhdHVzOiBIeXBlci1WIGlzIG5vdAojIHdvcmtpbmcgb24gaXQpLCBhbmQgaXRzIGNvbmZpZ3VyYXRpb24gaXMgaW4gdGhlIGZvbGRlciB0aGUgcmVjZWl2ZSBtYWRlOyAnbm90ZG9uZScgb3RoZXJ3aXNlOiBub3QgdGhlcmUgeWV0LCBzdGlsbCBhcnJpdmluZywgb3Igc29tZXdoZXJlCiMgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX25vdyA9IEdldC1WbUNpbU5vdyAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fbm93KSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fbm93LnN0YXR1c2VzKSkgeyBpZiAoJGZuX3MgLWdlIDMyNzY4KSB7IHJldHVybiAnbm90ZG9uZScgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoSW5zaWRlIChbc3RyaW5nXSRmbl9ub3cucm9vdCkgJGZuX0ZvbGRlcikpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KIyBUcnVlIHdoZW4gdGhpcyBob3N0IGhhcyB0aGUgVk0sIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCAoYSBWTSBIeXBlci1WIGlzIHN0aWxsIGJyaW5naW5nIGluIGlzIHBsYW5uZWQgZmlyc3QpOiBhIHJlY2VpdmUgaXMgdGhlbiBuZXZlcgojIHJlbGVhc2VkICh2bV9hcnJpdmVkKS4KZnVuY3Rpb24gVGVzdC1WbUhlcmVPclBsYW5uZWQoW3N0cmluZ10kZm5fVm1JZCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJG51bGwgLW5lIChHZXQtVm1DaW1Ob3cgJGZuX2lkKSkgeyByZXR1cm4gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9wY3MgJ05hbWUnKSkgLWVxICRmbl9pZCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIFZNIGEgbWlncmF0aW9uIGpvYiBtb3ZlczogaXRzIFZpcnR1YWxTeXN0ZW1OYW1lLCBlbHNlIHRoZSBjb21wdXRlciBzeXN0ZW0gdGhlIGpvYiBuYW1lcyBhcyBhZmZlY3RlZDsgJycgd2hlbiBuZWl0aGVyIHNheXMuCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25Kb2JWbSgkZm5fSikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX0ogJ1ZpcnR1YWxTeXN0ZW1OYW1lJykKICAgIGlmICgkZm5faWQgLW5lICcnKSB7IHJldHVybiAkZm5faWQgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fSiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScpIHsgcmV0dXJuIChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fYSAnTmFtZScpKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJbnN0YW5jZUlEIG9mIHRoZSBuZXdlc3QgbWlncmF0aW9uIGpvYiAoTXN2bV9NaWdyYXRpb25Kb2IpIG9mIHRoaXMgVk0gc3VibWl0dGVkIGF0IG9yIGFmdGVyICRmbl9BZnRlciwgb3IgJG51bGwuICRmbl9BZnRlciBpcyB0aGUgc3RlcCdzCiMgc3RhcnRpbmdBdCwgd2hpY2ggdGhlIGpvdXJuYWwgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgd2FzIHN0YXJ0ZWQsIHNvIGEgam9iIGZvdW5kIGhlcmUgaXMgdGhlIHN0ZXAncyBvd24gKHRoZSBjb250cmFjdCdzIGxvc3QtSUQgcnVsZSkuCiMgSHlwZXItViBnaXZlcyBUaW1lU3VibWl0dGVkIGluIHdob2xlIHNlY29uZHMgKGEgam9iIHN1Ym1pdHRlZCAwLjQgcyBhZnRlciBzdGFydGluZ0F0IHNob3dzIHRoZSBzZWNvbmQgYmVmb3JlIGl0KSwgc28gdGhlIHR3byBhcmUKIyBjb21wYXJlZCB0byB0aGUgc2Vjb25kLiBBIHN0ZXAgdXNlcyBpdCBpbiBpdHMgRmluZC1TdGVwIGZ1bmN0aW9uOyB0aGUgcnVubmVyIHRoZW4gd2F0Y2hlcyB0aGUgam9iIGJ5IHRoYXQgSUQgYW5kIG5ldmVyIHN0YXJ0cyBhIHNlY29uZCBvbmUuCmZ1bmN0aW9uIEZpbmQtTWlncmF0aW9uSm9iKFtzdHJpbmddJGZuX1ZtSWQsICRmbl9BZnRlcikgewogICAgJGZuX3NpbmNlID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0FmdGVyCiAgICAkZm5fd2FudCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX3NpbmNlIC1vciAkZm5fd2FudCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zaW5jZSA9ICRmbl9zaW5jZS5BZGRUaWNrcygtKCRmbl9zaW5jZS5UaWNrcyAlIFtUaW1lU3Bhbl06OlRpY2tzUGVyU2Vjb25kKSkKICAgICRmbl9iZXN0ID0gJG51bGwKICAgICRmbl9iZXN0QXQgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9NaWdyYXRpb25Kb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX2ogJ1RpbWVTdWJtaXR0ZWQnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYXQpIHsgY29udGludWUgfQogICAgICAgICRmbl9hdCA9IChbZGF0ZXRpbWVdJGZuX2F0KS5Ub1VuaXZlcnNhbFRpbWUoKQogICAgICAgIGlmICgkZm5fYXQgLWx0ICRmbl9zaW5jZSAtb3IgJGZuX2F0IC1sZSAkZm5fYmVzdEF0KSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKEdldC1NaWdyYXRpb25Kb2JWbSAkZm5faikgLW5lICRmbl93YW50KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYmVzdCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICRmbl9iZXN0QXQgPSAkZm5fYXQKICAgIH0KICAgIHJldHVybiAkZm5fYmVzdAp9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBFdmVyeSBmaWxlIHVuZGVyIGEgZm9sZGVyLCBhdCBtb3N0IGVpZ2h0IGxldmVscyBhbmQgMiwwMDAgZmlsZXMgZGVlcCAoYSBsZWZ0b3ZlcidzIG9yIGFuIGFycml2aW5nIFZNJ3MgZm9sZGVyLCBuZXZlciBhIHdob2xlIHZvbHVtZSkuCmZ1bmN0aW9uIEdldC1UcmVlRmlsZXMoW3N0cmluZ10kZm5fRGlyLCAkZm5fQWNjLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgOCAtb3IgJGZuX0FjYy5Db3VudCAtZ3QgMjAwMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkZm5fRGlyKSkgeyBbdm9pZF0kZm5fQWNjLkFkZCgkZm5fZikgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRGlyKSkgeyBHZXQtVHJlZUZpbGVzICRmbl9kICRmbl9BY2MgKCRmbl9EZXB0aCArIDEpIH0KfQojIFRoZSBieXRlcyBvZiB0aGUgZmlsZXMgdW5kZXIgYSBmb2xkZXIgKEdldC1UcmVlRmlsZXMnIGJvdW5kcykuCmZ1bmN0aW9uIEdldC1Gb2xkZXJCeXRlcyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZmlsZXMgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIEdldC1UcmVlRmlsZXMgJGZuX1BhdGggJGZuX2ZpbGVzIDAKICAgICRmbl9zdW0gPSBbbG9uZ10wCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsgJGZuX3N1bSArPSAoW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fZikuTGVuZ3RoIH0KICAgIHJldHVybiAkZm5fc3VtCn0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBoZWxwZXJzIG9mIHRoZSBzd2l0Y2ggYW5kIGFkYXB0ZXIgc2NyaXB0cyAoV1AtTikuIFZhcmlhYmxlcyBoZXJlIGdldCBhbiBmbl8gcHJlZml4IGZyb20gZ2VuLnNoOyBjYWxsIHRoZXNlIHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHMuCgojIEEgaG9zdCB0aGF0IHJ1bnMgdGhlIENsdXN0ZXIgc2VydmljZSBpcyBhIGZhaWxvdmVyIGNsdXN0ZXIgbm9kZTogYSBzd2l0Y2ggbXVzdCBoYXZlIHRoZSBzYW1lIG5hbWUgb24gZXZlcnkgbm9kZSwgc28gb25lIGlzIG5vdAojIHJlbmFtZWQgb3IgcmVtb3ZlZCBoZXJlLCBhbmQgYSBjcmVhdGUgc2F5cyB0byBtYWtlIHRoZSBzYW1lIG9uZSBvbiB0aGUgb3RoZXIgbm9kZXMuIEEgc2VydmljZSB0aGF0IGV4aXN0cyBidXQgZG9lcyBub3QgcnVuICh0aGUKIyBmZWF0dXJlIGlzIGluc3RhbGxlZCwgbm8gY2x1c3RlciBpcyBqb2luZWQpIGlzIG5vdCBhIG5vZGUuCmZ1bmN0aW9uIFRlc3QtQ2x1c3Rlck5vZGUgewogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIENsdXNTdmMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIHJldHVybiAoJG51bGwgLW5lICRmbl9zdmMgLWFuZCBbaW50XSRmbl9zdmMuU3RhdHVzIC1lcSA0KQp9CgojIEEgbmFtZSB0aGF0IGEgY21kbGV0IGNvdWxkIHJlYWQgYXMgYSBwYXR0ZXJuIG5ldmVyIHJlYWNoZXMgb25lLiBUaGUgc2VydmVyIHJlZnVzZXMgdGhlc2UgdG9vOyB0aGlzIGlzIHRoZSBzZWNvbmQgY2hlY2suCmZ1bmN0aW9uIEFzc2VydC1QbGFpbk5hbWUoW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9OYW1lLkxlbmd0aCAtbHQgMSAtb3IgJGZuX05hbWUuTGVuZ3RoIC1ndCAxMDAgLW9yICRmbl9OYW1lIC1uZSAkZm5fTmFtZS5UcmltKCkgLW9yICRmbl9OYW1lLkluZGV4T2ZBbnkoW2NoYXJbXV0nKj9bXWBcLzoiPD58JykgLWdlIDApIHsKICAgICAgICBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIG5hbWUgaXMgbm90IG9uZSBhIHN3aXRjaCBvciBhZGFwdGVyIGNhbiBoYXZlLicKICAgIH0KfQoKIyBUaGUgc3dpdGNoIHdpdGggdGhpcyBuYW1lLCBvdGhlciB0aGFuIHRoZSBvbmUgd2l0aCAkZm5fRXhjZXB0SWQsIGNvbXBhcmVkIGFzIHRleHQgKGEgc3dpdGNoIG5hbWUgaXMgbm90IGNhc2Ugc2Vuc2l0aXZlKS4KZnVuY3Rpb24gVGVzdC1Td2l0Y2hOYW1lVGFrZW4oW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fRXhjZXB0SWQpIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1Td2l0Y2gpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpIC1lcSAkZm5fRXhjZXB0SWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgoW3N0cmluZ10kZm5fcy5OYW1lKS5FcXVhbHMoJGZuX05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KCiMgVGhlIHN3aXRjaCBhbiBhZGFwdGVyIGlzIHRvIGJlIGNvbm5lY3RlZCB0bzogYnkgSUQsIGFuZCBpdHMgYWJzZW5jZSBpcyBpdHMgb3duIHJlZnVzYWwgKG5vdCB0aGUgZ2VuZXJpYyBub3RfZm91bmQpLgpmdW5jdGlvbiBHZXQtU3dpdGNoT3JSZWZ1c2UoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnc3dpdGNoX21pc3NpbmcnICdUaGUgdmlydHVhbCBzd2l0Y2ggaXMgbm90IHRoZXJlIGFueSBtb3JlLiBSZWFkIHRoZSBsaXN0IGFnYWluLicgfQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnc3dpdGNoX21pc3NpbmcnICdUaGUgdmlydHVhbCBzd2l0Y2ggaXMgbm90IHRoZXJlIGFueSBtb3JlLiBSZWFkIHRoZSBsaXN0IGFnYWluLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CgojIFdoaWNoIFZNcyBoYXZlIGFuIGFkYXB0ZXIgb24gd2hpY2ggc3dpdGNoLiBUaGUga2V5IGlzIHRoZSBzd2l0Y2gncyBJRCBpbiBsb3dlciBjYXNlOyBhbiBhZGFwdGVyIHRoYXQgcmVwb3J0cyBubyBzd2l0Y2ggSUQgaXMgY291bnRlZAojIHVuZGVyICJuYW1lOjxsb3dlci1jYXNlIHN3aXRjaCBuYW1lPiIuIFRoZSBob3N0J3Mgb3duIGFkYXB0ZXJzIChtYW5hZ2VtZW50IE9TKSBhcmUgbm90IFZNcy4KZnVuY3Rpb24gR2V0LVN3aXRjaFVzZSB7CiAgICAkZm5fdXNlID0gQHt9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCkpIHsKICAgICAgICBpZiAoKEdldC1Qcm9wICRmbl9hICdJc01hbmFnZW1lbnRPcycpIC1lcSAkdHJ1ZSkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9hICdWTUlkJykKICAgICAgICAkZm5fc2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fYSAnU3dpdGNoSWQnKQogICAgICAgICRmbl9rZXkgPSAnJwogICAgICAgIGlmICgkZm5fc2lkIC1uZSAnJyAtYW5kICRmbl9zaWQgLW5lICcwMDAwMDAwMC0wMDAwLTAwMDAtMDAwMC0wMDAwMDAwMDAwMDAnKSB7ICRmbl9rZXkgPSAkZm5fc2lkIH0KICAgICAgICBlbHNlaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fYSAnU3dpdGNoTmFtZScpKSAtbmUgJycpIHsgJGZuX2tleSA9ICduYW1lOicgKyAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2EgJ1N3aXRjaE5hbWUnKSkuVG9Mb3dlckludmFyaWFudCgpIH0KICAgICAgICBpZiAoJGZuX2tleSAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90ICRmbl91c2UuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX3VzZVskZm5fa2V5XSA9IEB7fSB9CiAgICAgICAgJGZuX3VzZVskZm5fa2V5XVskZm5fdm1JZF0gPSAkdHJ1ZQogICAgfQogICAgcmV0dXJuICRmbl91c2UKfQpmdW5jdGlvbiBHZXQtU3dpdGNoVm1Db3VudCgkZm5fVXNlLCAkZm5fU3cpIHsKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fU3cuSWQpLCAoJ25hbWU6JyArIChbc3RyaW5nXSRmbl9Tdy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkpKSkgewogICAgICAgIGlmICgkZm5fVXNlLkNvbnRhaW5zS2V5KCRmbl9rKSkgeyBmb3JlYWNoICgkZm5fdiBpbiBAKCRmbl9Vc2VbJGZuX2tdLktleXMpKSB7ICRmbl9pZHNbJGZuX3ZdID0gJHRydWUgfSB9CiAgICB9CiAgICByZXR1cm4gW2ludF0kZm5faWRzLkNvdW50Cn0KCmZ1bmN0aW9uIENvbnZlcnRUby1Td2l0Y2hSb3coJGZuX1N3LCAkZm5fVXNlKSB7CiAgICAkZm5fbm90ZXMgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05vdGVzJykKICAgIGlmICgkZm5fbm90ZXMuTGVuZ3RoIC1ndCAyNTYpIHsgJGZuX25vdGVzID0gJGZuX25vdGVzLlN1YnN0cmluZygwLCAyNTYpIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9Tdy5JZAogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9Tdy5OYW1lCiAgICAgICAgdHlwZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fU3cuU3dpdGNoVHlwZQogICAgICAgIGJvdW5kQWRhcHRlciA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9TdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9uJykKICAgICAgICBhbGxvd01hbmFnZW1lbnRPUyA9ICgoR2V0LVByb3AgJGZuX1N3ICdBbGxvd01hbmFnZW1lbnRPUycpIC1lcSAkdHJ1ZSkKICAgICAgICB2bUNvdW50ID0gR2V0LVN3aXRjaFZtQ291bnQgJGZuX1VzZSAkZm5fU3cKICAgICAgICBub3RlcyA9ICRmbl9ub3RlcwogICAgICAgIGVtYmVkZGVkVGVhbWluZyA9ICgoR2V0LVByb3AgJGZuX1N3ICdFbWJlZGRlZFRlYW1pbmdFbmFibGVkJykgLWVxICR0cnVlKQogICAgfQp9CiMgV2hhdCB0aGUgYXVkaXQga2VlcHMgb2YgYSBzd2l0Y2g6IGl0cyBuYW1lLCBraW5kIGFuZCBub3Rlcy4KZnVuY3Rpb24gQ29udmVydFRvLVN3aXRjaEF1ZGl0KCRmbl9TdykgewogICAgcmV0dXJuIChDb252ZXJ0VG8tQXVkaXRUZXh0IChbb3JkZXJlZF1AeyBuYW1lID0gW3N0cmluZ10kZm5fU3cuTmFtZTsgdHlwZSA9IChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1N3LlN3aXRjaFR5cGUpOyBub3RlcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9TdyAnTm90ZXMnKSB9KSkKfQoKIyBBIFZNJ3MgYWRhcHRlciBhcyB0aGUgY29uc29sZSByZWFkcyBpdC4gVGhlIFZMQU4gY29tZXMgZnJvbSBpdHMgb3duIGNtZGxldDsgdGhlIGd1YXJkcyBhcmUgT25PZmZTdGF0ZSBlbnVtcyByZWFkIGJ5IG5hbWUuCmZ1bmN0aW9uIENvbnZlcnRUby1OaWNSb3coJGZuX0FkYXB0ZXIpIHsKICAgICRmbl92bGFuID0gJG51bGwKICAgIHRyeSB7ICRmbl92bGFuID0gSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlclZsYW4gLVZNTmV0d29ya0FkYXB0ZXIgJGZuX0FkYXB0ZXIgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl92bGFuID0gJG51bGwgfQogICAgJGZuX3NpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ1N3aXRjaElkJykKICAgIGlmICgkZm5fc2lkIC1lcSAnMDAwMDAwMDAtMDAwMC0wMDAwLTAwMDAtMDAwMDAwMDAwMDAwJykgeyAkZm5fc2lkID0gJycgfQogICAgJGZuX3N3aXRjaE5hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fQWRhcHRlciAnU3dpdGNoTmFtZScpCiAgICAkZm5fbW9kZSA9ICcnCiAgICAkZm5fdmxhbklkID0gMAogICAgaWYgKCRudWxsIC1uZSAkZm5fdmxhbikgeyAkZm5fbW9kZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fdmxhbi5PcGVyYXRpb25Nb2RlOyAkZm5fdmxhbklkID0gW2ludF0oR2V0LVByb3AgJGZuX3ZsYW4gJ0FjY2Vzc1ZsYW5JZCcpIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICgoW3N0cmluZ10kZm5fQWRhcHRlci5JZCkuU3BsaXQoJ1wnKVstMV0pCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX0FkYXB0ZXIuTmFtZQogICAgICAgIHN3aXRjaElkID0gJGZuX3NpZAogICAgICAgIHN3aXRjaE5hbWUgPSAkZm5fc3dpdGNoTmFtZQogICAgICAgIGNvbm5lY3RlZCA9ICgkZm5fc3dpdGNoTmFtZSAtbmUgJycpCiAgICAgICAgbWFjID0gQ29udmVydFRvLU1hY1RleHQgJGZuX0FkYXB0ZXIuTWFjQWRkcmVzcwogICAgICAgIGR5bmFtaWNNYWMgPSAoKEdldC1Qcm9wICRmbl9BZGFwdGVyICdEeW5hbWljTWFjQWRkcmVzc0VuYWJsZWQnKSAtZXEgJHRydWUpCiAgICAgICAgdmxhbk1vZGUgPSAkZm5fbW9kZQogICAgICAgIHZsYW5JZCA9ICRmbl92bGFuSWQKICAgICAgICBtYWNTcG9vZmluZyA9ICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkZm5fQWRhcHRlciAnTWFjQWRkcmVzc1Nwb29maW5nJykpIC1lcSAnb24nKQogICAgICAgIGRoY3BHdWFyZCA9ICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkZm5fQWRhcHRlciAnRGhjcEd1YXJkJykpIC1lcSAnb24nKQogICAgICAgIHJvdXRlckd1YXJkID0gKChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRmbl9BZGFwdGVyICdSb3V0ZXJHdWFyZCcpKSAtZXEgJ29uJykKICAgIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tTmljQXVkaXQoJGZuX1JvdykgewogICAgcmV0dXJuIChDb252ZXJ0VG8tQXVkaXRUZXh0ICRmbl9Sb3cpCn0KCiMgQSBzdGF0aWMgYWRkcmVzcyBpbiB0aGUgZm9ybSB0aGUgY21kbGV0IHRha2VzOiB0d2VsdmUgaGV4IGRpZ2l0cy4gVGhlIG11bHRpY2FzdCBiaXQgYW5kIGFsbCB6ZXJvcyBhcmUgcmVmdXNlZCBoZXJlIGFzIHRoZSBzZXJ2ZXIgZG9lcy4KZnVuY3Rpb24gQ29udmVydFRvLVN0YXRpY01hYyhbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fZCA9ICRmbl9UZXh0LlJlcGxhY2UoJy0nLCAnJykuUmVwbGFjZSgnOicsICcnKS5Ub1VwcGVySW52YXJpYW50KCkKICAgIGlmICgkZm5fZCAtbm90bWF0Y2ggJ15bMC05QS1GXXsxMn0kJyAtb3IgJGZuX2QgLWVxICcwMDAwMDAwMDAwMDAnIC1vciAoKFtDb252ZXJ0XTo6VG9JbnQzMigkZm5fZC5TdWJzdHJpbmcoMCwgMiksIDE2KSAtYmFuZCAxKSAtZXEgMSkpIHsKICAgICAgICBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIGFkZHJlc3MgaXMgbm90IG9uZSBhIHZpcnR1YWwgbWFjaGluZSBjYW4gaGF2ZS4nCiAgICB9CiAgICByZXR1cm4gJGZuX2QKfQoKIyBHZW4gMSBWTXMgdGFrZSBhbiBhZGFwdGVyIG9ubHkgd2hpbGUgb2ZmOyBhIEdlbiAyIFZNIHRha2VzIG9uZSB3aGlsZSBvZmYgb3IgcnVubmluZyAobm90IHNhdmVkIG9yIHBhdXNlZCwgd2hpY2ggSHlwZXItViByZWZ1c2VzKS4KZnVuY3Rpb24gQXNzZXJ0LU5pY0FkZFJlbW92ZSgkZm5fVm0pIHsKICAgIGlmIChbaW50XSRmbl9WbS5HZW5lcmF0aW9uIC1lcSAyKSB7IEFzc2VydC1WbVN0YXRlICRmbl9WbSBAKCdvZmYnLCAncnVubmluZycpIH0gZWxzZSB7IEFzc2VydC1WbU9mZiAkZm5fVm0gfQp9CgojIEV4dGVybmFsIHZpcnR1YWwgc3dpdGNoZXMgKFdQLVgpLiBBbiBleHRlcm5hbCBzd2l0Y2ggYmluZHMgYSBwaHlzaWNhbCBhZGFwdGVyIGFuZCBzaGFyZXMgaXQgd2l0aCB0aGUgaG9zdCwgc28gYSBjaGFuZ2Ugb2Ygb25lIGNhbiBjdXQgdGhlCiMgaG9zdCBvZmYgaXRzIG93biBuZXR3b3JrLiBFdmVyeSBzY3JpcHQgdGhhdCB0b3VjaGVzIG9uZSBpcyBhIGhvc3RydW4gY2hhbmdlIGNsaWVudCAoaG9zdHJ1bi9zcmMvY2hhbmdlLnR4dCk6IHRoZSB3YXkgYmFjayBpcyBhcm1lZAojIGZpcnN0LCBvbiB0aGUgY29tcHV0ZXIsIGFuZCBhIFNZU1RFTSB0YXNrIHB1dHMgdGhlIHN3aXRjaCBiYWNrIHVubGVzcyBzb21lYm9keSBrZWVwcyB0aGUgY2hhbmdlLiBUaGlzIGZpbGUgaXMgY2FycmllZCBvbmx5IGJ5IHRoZSBzY3JpcHRzCiMgd2hvc2UgYm9keSBzdGFydHMgd2l0aCAiIyBAZm5fY2hhbmdlIiwgYW5kIGJ5IHRoZSBydW5uZXIgZmlsZSB0aGF0IHRhc2sgcnVucy4gSXQgZGVmaW5lcyBSZXN0b3JlLUNoYW5nZVN0YXRlIGFuZCBUZXN0LUNoYW5nZVByb2JlLCB3aGljaAojIHRoZSBydW5uZXIgY2FsbHMsIGFuZCB0aGUgcmVmdXNhbHMgdGhhdCBhcmUgbWFkZSBiZWZvcmUgYW55dGhpbmcgaXMgYXJtZWQgb3IgY2hhbmdlZC4KIwojIFZhcmlhYmxlcyBoZXJlIGdldCBhbiBmbl8gcHJlZml4IGZyb20gZ2VuLnNoOyBjYWxsIHRoZXNlIHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHMuCgojIC0tLS0gdGhlIHJlcXVlc3QgLS0tLQojIFRoZSB3aW5kb3cgdGhlIGhvc3Qgd2FpdHMgZm9yIHRoZSBrZWVwOiAxODAgdG8gMzAwIHNlY29uZHMsIGhlbGQgb24gdGhlIGhvc3QuIFRoZSBzZXJ2ZXIncyBvd24gYm91bmRzIGFyZSB0aGUgc2FtZTsgdGhpcyBpcyB0aGUgc2Vjb25kIGNoZWNrLgpmdW5jdGlvbiBHZXQtRXh0ZXJuYWxXaW5kb3coJGZuX1ZhbHVlKSB7CiAgICAkZm5fbiA9IDAKICAgIGlmICgtbm90IFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9WYWx1ZSwgW3JlZl0kZm5fbikgLW9yICRmbl9uIC1sdCAxODAgLW9yICRmbl9uIC1ndCAzMDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSB3aW5kb3cgaXMgMTgwIHRvIDMwMCBzZWNvbmRzLicgfQogICAgcmV0dXJuICRmbl9uCn0KCiMgLS0tLSB3aGF0IGlzIG9uIHRoZSBjb21wdXRlciAtLS0tCiMgQSBwaHlzaWNhbCBhZGFwdGVyIGJ5IGl0cyBpbnRlcmZhY2UgR1VJRCwgbmV2ZXIgYnkgaXRzIG5hbWUgb3IgYSBwYXR0ZXJuLiBUaGUgYnJhY2VzIG9mIHRoZSBHVUlEIGFyZSBub3QgcGFydCBvZiBpdC4KZnVuY3Rpb24gR2V0LUV4dGVybmFsTmljKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLlRyaW0oJ3snLCAnfScpLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ2FkYXB0ZXJfbWlzc2luZycgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgaXMgbm90IHRoZXJlIGFueSBtb3JlLiBSZWFkIHRoZSBsaXN0IGFnYWluLicgfQogICAgJGZuX2ZvdW5kID0gQCgpCiAgICB0cnkgewogICAgICAgICRmbl9mb3VuZCA9IEAoR2V0LU5ldEFkYXB0ZXIgLVBoeXNpY2FsIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddKEdldC1Qcm9wICRfICdJbnRlcmZhY2VHdWlkJykpLlRyaW0oJ3snLCAnfScpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX2cuVG9TdHJpbmcoKSB9KQogICAgfSBjYXRjaCB7ICRmbl9mb3VuZCA9IEAoKSB9CiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnYWRhcHRlcl9taXNzaW5nJyAnVGhlIG5ldHdvcmsgYWRhcHRlciBpcyBub3QgdGhlcmUgYW55IG1vcmUuIFJlYWQgdGhlIGxpc3QgYWdhaW4uJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gRmluZC1OaWNCeUd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQuVHJpbSgneycsICd9JyksIFtyZWZdJGZuX2cpKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1OZXRBZGFwdGVyIC1QaHlzaWNhbCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9uICdJbnRlcmZhY2VHdWlkJykpLlRyaW0oJ3snLCAnfScpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX2cuVG9TdHJpbmcoKSkgeyByZXR1cm4gJGZuX24gfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gRmluZC1OaWNCeURlc2NyaXB0aW9uKFtzdHJpbmddJGZuX0Rlc2MpIHsKICAgIGlmICgkZm5fRGVzYyAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LU5ldEFkYXB0ZXIgLVBoeXNpY2FsIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX24gJ0ludGVyZmFjZURlc2NyaXB0aW9uJykpLkVxdWFscygkZm5fRGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyByZXR1cm4gJGZuX24gfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KCiMgV2hldGhlciBhIHN3aXRjaCBob2xkcyB0aGUgYWRhcHRlciAoYnkgd2hhdCBIeXBlci1WIGNhbGxzIGl0KSwgYWxvbmUgb3IgYXMgb25lIG9mIHNldmVyYWwuCmZ1bmN0aW9uIFRlc3QtU3dpdGNoT25OaWMoJGZuX1N3LCBbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICBpZiAoJGZuX0Rlc2MgLWVxICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbicpKS5FcXVhbHMoJGZuX0Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICR0cnVlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb25zJykpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX2QpLkVxdWFscygkZm5fRGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEdldC1Td2l0Y2hlc09uTmljKFtzdHJpbmddJGZuX0Rlc2MpIHsKICAgICRmbl9vdXQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1Td2l0Y2gpKSB7CiAgICAgICAgaWYgKFRlc3QtU3dpdGNoT25OaWMgJGZuX3MgJGZuX0Rlc2MpIHsgJGZuX291dCArPSAkZm5fcyB9CiAgICB9CiAgICByZXR1cm4gJGZuX291dAp9CgojIEEgc3dpdGNoIHRoZSB3YXkgdGhlIHJldmVydCBuZWVkcyB0byByZWFkIGl0IGJhY2s6IGJ5IHdoYXQgaXQgaXMsIG5vdCBieSB3aGF0IGl0IHdhcyBjYWxsZWQuCmZ1bmN0aW9uIEdldC1FeHRlcm5hbFN3aXRjaFN0YXRlKCRmbl9TdykgewogICAgaWYgKCRudWxsIC1lcSAkZm5fU3cpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9Tdy5JZAogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9Tdy5OYW1lCiAgICAgICAgdHlwZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fU3cuU3dpdGNoVHlwZQogICAgICAgIG5pY0Rlc2MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbicpCiAgICAgICAgYWxsb3dNYW5hZ2VtZW50T1MgPSAoKEdldC1Qcm9wICRmbl9TdyAnQWxsb3dNYW5hZ2VtZW50T1MnKSAtZXEgJHRydWUpCiAgICAgICAgbm90ZXMgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05vdGVzJykKICAgIH0KfQoKIyBUaGUgc2VydmVyIHRoZSBhZ2VudHMgYXJlIGNvbm5lY3RlZCB0byBub3c6IGFkZHJlc3MgYW5kIHBvcnQgb2YgZWFjaCBlc3RhYmxpc2hlZCBjb25uZWN0aW9uIG9mIHRoZWlyIHByb2Nlc3Nlcy4KZnVuY3Rpb24gR2V0LUhvc3RQZWVycyB7CiAgICAkZm5fcGVlcnMgPSBAKCkKICAgICRmbl9pZHMgPSBAKEdldC1Qcm9jZXNzIC1OYW1lICdlYXN5cm1tLWFnZW50JywgJ21lc2hhZ2VudCcsICdFYXN5UGF0Y2guQWdlbnQnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgRm9yRWFjaC1PYmplY3QgeyAkXy5JZCB9KQogICAgaWYgKCRmbl9pZHMuQ291bnQgLWVxIDApIHsgcmV0dXJuICRmbl9wZWVycyB9CiAgICBmb3JlYWNoICgkZm5fYyBpbiBAKEdldC1OZXRUQ1BDb25uZWN0aW9uIC1TdGF0ZSBFc3RhYmxpc2hlZCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGZuX2lkcyAtY29udGFpbnMgW2ludF0kZm5fYy5Pd25pbmdQcm9jZXNzIC1hbmQgJGZuX2MuUmVtb3RlQWRkcmVzcyAtbm90aW4gQCgnMTI3LjAuMC4xJywgJzo6MScpKSB7CiAgICAgICAgICAgICRmbl9rZXkgPSBbc3RyaW5nXSRmbl9jLlJlbW90ZUFkZHJlc3MgKyAnOicgKyBbc3RyaW5nXSRmbl9jLlJlbW90ZVBvcnQKICAgICAgICAgICAgaWYgKCRmbl9wZWVycyAtbm90Y29udGFpbnMgJGZuX2tleSkgeyAkZm5fcGVlcnMgKz0gJGZuX2tleSB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9wZWVycwp9CmZ1bmN0aW9uIFRlc3QtUGVlclJlYWNoKFtzdHJpbmddJGZuX1BlZXIpIHsKICAgICRmbl9pID0gJGZuX1BlZXIuTGFzdEluZGV4T2YoJzonKQogICAgJGZuX2NsaWVudCA9IE5ldy1PYmplY3QgU3lzdGVtLk5ldC5Tb2NrZXRzLlRjcENsaWVudAogICAgdHJ5IHsKICAgICAgICAkZm5fdGFzayA9ICRmbl9jbGllbnQuQ29ubmVjdEFzeW5jKCRmbl9QZWVyLlN1YnN0cmluZygwLCAkZm5faSksIFtpbnRdJGZuX1BlZXIuU3Vic3RyaW5nKCRmbl9pICsgMSkpCiAgICAgICAgcmV0dXJuICgkZm5fdGFzay5XYWl0KDUwMDApIC1hbmQgJGZuX2NsaWVudC5Db25uZWN0ZWQpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9IGZpbmFsbHkgewogICAgICAgICRmbl9jbGllbnQuRGlzcG9zZSgpCiAgICB9Cn0KIyBUcnVlIHdoZW4gdGhlIGNvbXB1dGVyIHJlYWNoZXMgYXQgbGVhc3Qgb25lIG9mIGl0cyBzZXJ2ZXIncyBhZGRyZXNzZXMgbm93LiAkZm5fVHJpZXMgaXMgaG93IG1hbnkgdGltZXMgaXQgbG9va3MsIHRocmVlIHNlY29uZHMgYXBhcnQ6IHJpZ2h0CiMgYWZ0ZXIgYSBzd2l0Y2ggaXMgbWFkZSBvciBtb3ZlZCB0aGUgYWRhcHRlciB0YWtlcyBhIGZldyBzZWNvbmRzIHRvIGNvbWUgYmFjaywgYW5kIGEgbG9vayB0aGF0IGZhaWxzIGF0IG9uY2UgaXMgbm90IHRoZSBlbmQgb2YgaXQuCmZ1bmN0aW9uIFRlc3QtSG9zdFJlYWNoZXMoJGZuX1BlZXJzLCBbaW50XSRmbl9UcmllcyA9IDEpIHsKICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX1RyaWVzOyAkZm5faSsrKSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX3BlZXIgaW4gQCgkZm5fUGVlcnMpKSB7CiAgICAgICAgICAgIGlmIChUZXN0LVBlZXJSZWFjaCAoW3N0cmluZ10kZm5fcGVlcikpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9pIC1sdCAkZm5fVHJpZXMgLSAxKSB7IFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDMgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIGludGVyZmFjZXMgdGhlIGNvbXB1dGVyJ3Mgb3duIGNvbm5lY3Rpb25zIHRvIGl0cyBzZXJ2ZXIgbGVhdmUgYnkuCmZ1bmN0aW9uIEdldC1SZWFjaEludGVyZmFjZXMoJGZuX1BlZXJzKSB7CiAgICAkZm5fb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcGVlciBpbiBAKCRmbl9QZWVycykpIHsKICAgICAgICAkZm5fdGV4dCA9IFtzdHJpbmddJGZuX3BlZXIKICAgICAgICAkZm5fYWRkcmVzcyA9ICRmbl90ZXh0LlN1YnN0cmluZygwLCAkZm5fdGV4dC5MYXN0SW5kZXhPZignOicpKQogICAgICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoRmluZC1OZXRSb3V0ZSAtUmVtb3RlSVBBZGRyZXNzICRmbl9hZGRyZXNzIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5faXggPSBHZXQtUHJvcCAkZm5fciAnSW50ZXJmYWNlSW5kZXgnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2l4IC1hbmQgJGZuX291dCAtbm90Y29udGFpbnMgW2ludF0kZm5faXgpIHsgJGZuX291dCArPSBbaW50XSRmbl9peCB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyBBbiBhZGRyZXNzIGdpdmVuIGJ5IGEgREhDUCBzZXJ2ZXIgb24gdGhlIGludGVyZmFjZS4KZnVuY3Rpb24gVGVzdC1JbnRlcmZhY2VEaGNwKFtpbnRdJGZuX0lmSW5kZXgpIHsKICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LU5ldElQQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRmbl9hICdQcmVmaXhPcmlnaW4nKSkgLWVxICdkaGNwJyAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJGZuX2EgJ1N1ZmZpeE9yaWdpbicpKSAtZXEgJ2RoY3AnKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBUaGUgYWRkcmVzc2VzLCB0aGUgZGVmYXVsdCBnYXRld2F5IGFuZCB0aGUgbmFtZSBzZXJ2ZXJzIGFuIGludGVyZmFjZSB3YXMgc2V0IHVwIHdpdGggYnkgaGFuZCAoSVB2NCksIHNvIHRoYXQgdGhleSBjYW4gYmUgcHV0IGJhY2suCmZ1bmN0aW9uIEdldC1FeHRlcm5hbElwQ29uZmlnKFtpbnRdJGZuX0lmSW5kZXgpIHsKICAgICRmbl9hZGRyZXNzZXMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LU5ldElQQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUFkZHJlc3NGYW1pbHkgSVB2NCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJGZuX2EgJ1ByZWZpeE9yaWdpbicpKSAtbmUgJ21hbnVhbCcpIHsgY29udGludWUgfQogICAgICAgICRmbl9hZGRyZXNzZXMgKz0gLChbb3JkZXJlZF1AeyBhZGRyZXNzID0gW3N0cmluZ10kZm5fYS5JUEFkZHJlc3M7IHByZWZpeCA9IFtpbnRdJGZuX2EuUHJlZml4TGVuZ3RoIH0pCiAgICB9CiAgICAkZm5fZ2F0ZXdheSA9ICcnCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKEdldC1OZXRSb3V0ZSAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLURlc3RpbmF0aW9uUHJlZml4ICcwLjAuMC4wLzAnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRmbl9yLk5leHRIb3AgLW5lICcwLjAuMC4wJykgeyAkZm5fZ2F0ZXdheSA9IFtzdHJpbmddJGZuX3IuTmV4dEhvcCB9CiAgICB9CiAgICAkZm5fZG5zID0gQCgpCiAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1EbnNDbGllbnRTZXJ2ZXJBZGRyZXNzIC1JbnRlcmZhY2VJbmRleCAkZm5fSWZJbmRleCAtQWRkcmVzc0ZhbWlseSBJUHY0IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVByb3AgJGZuX2QgJ1NlcnZlckFkZHJlc3NlcycpKSB7ICRmbl9kbnMgKz0gW3N0cmluZ10kZm5fcyB9CiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgYWRkcmVzc2VzID0gQCgkZm5fYWRkcmVzc2VzKTsgZ2F0ZXdheSA9ICRmbl9nYXRld2F5OyBkbnMgPSBAKCRmbl9kbnMpIH0KfQoKIyBUaGUgV2luZG93cyBhZGFwdGVyIG9mIGEgaG9zdCBhZGFwdGVyIG9mIGEgc3dpdGNoLCBmb3VuZCBieSB3aGF0IGl0IElTOiB0aGUgZGV2aWNlIEdVSUQgSHlwZXItViBnaXZlcyB0aGUgaG9zdCBhZGFwdGVyIGlzIHRoZSBpbnRlcmZhY2UKIyBHVUlEIG9mIGl0cyB2aXJ0dWFsIEV0aGVybmV0IGFkYXB0ZXIuIFRoZSBuYW1lICJ2RXRoZXJuZXQgKDxuYW1lPikiIGlzIHRoZSBzZWNvbmQgbG9vayBvbmx5LCBmb3IgYW4gYWRhcHRlciB0aGF0IGNhcnJpZXMgbm8gR1VJRDsgYQojIHJlbmFtZWQgdkV0aGVybmV0IGFkYXB0ZXIgaXMgZm91bmQgYnkgaXRzIEdVSUQgYW5kIG5ldmVyIGxvc3QuICRudWxsIHdoZW4gbmVpdGhlciBmaW5kcyBpdC4KZnVuY3Rpb24gRmluZC1Ib3N0TmljKCRmbl9BZGFwdGVyKSB7CiAgICAkZm5fYWxsID0gQChHZXQtTmV0QWRhcHRlciAtSW5jbHVkZUhpZGRlbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICRmbl9kZXYgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ0RldmljZUlkJykpLlRyaW0oJ3snLCAnfScpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9kZXYgLW5lICcnKSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gJGZuX2FsbCkgewogICAgICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9uICdJbnRlcmZhY2VHdWlkJykpLlRyaW0oJ3snLCAnfScpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX2RldikgeyByZXR1cm4gJGZuX24gfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YW50ID0gJ3ZFdGhlcm5ldCAoJyArIFtzdHJpbmddJGZuX0FkYXB0ZXIuTmFtZSArICcpJwogICAgZm9yZWFjaCAoJGZuX24gaW4gJGZuX2FsbCkgewogICAgICAgIGlmICgoW3N0cmluZ10kZm5fbi5OYW1lKS5FcXVhbHMoJGZuX3dhbnQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmbl9uIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CgojIFRoZSBob3N0J3Mgb3duIGFkYXB0ZXJzIG9uIGEgc3dpdGNoICh0aGUgdmlydHVhbCBFdGhlcm5ldCBhZGFwdGVycyB0aGUgaG9zdCBoYXMgb24gaXQpOiB0aGUgaW50ZXJmYWNlIGVhY2ggaXMsIGl0cyBWTEFOIGFuZCBpdHMgREhDUC4KIyByZXNvbHZlZCBpcyBmYWxzZSBmb3IgYW4gYWRhcHRlciB3aG9zZSBpbnRlcmZhY2UgY291bGQgbm90IGJlIGZvdW5kOiBpdCBpcyBuZXZlciBsZWZ0IG91dCwgdGhlIHJlZnVzYWxzIGFzayBmb3IgaXQuCmZ1bmN0aW9uIEdldC1Td2l0Y2hIb3N0QWRhcHRlcnMoJGZuX1N3KSB7CiAgICAkZm5fcm93cyA9IEAoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fU3cpIHsgcmV0dXJuICRmbl9yb3dzIH0KICAgICRmbl9zaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1N3LklkCiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLU1hbmFnZW1lbnRPUykpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX2EgJ1N3aXRjaElkJykpIC1uZSAkZm5fc2lkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fbW9kZSA9ICcnCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3ZsYW4gPSBIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyVmxhbiAtVk1OZXR3b3JrQWRhcHRlciAkZm5fYSAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl92bGFuKSB7ICRmbl9tb2RlID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl92bGFuLk9wZXJhdGlvbk1vZGUgfQogICAgICAgIH0gY2F0Y2ggeyAkZm5fbW9kZSA9ICd1bmtub3duJyB9CiAgICAgICAgJGZuX2lkeCA9IDAKICAgICAgICAkZm5faG4gPSBGaW5kLUhvc3ROaWMgJGZuX2EKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9obikgeyAkZm5faWR4ID0gW2ludF0kZm5faG4uaWZJbmRleCB9CiAgICAgICAgJGZuX3Jvd3MgKz0gLChbb3JkZXJlZF1AeyBuYW1lID0gW3N0cmluZ10kZm5fYS5OYW1lOyBkZXZpY2VJZCA9IChbc3RyaW5nXShHZXQtUHJvcCAkZm5fYSAnRGV2aWNlSWQnKSkuVHJpbSgneycsICd9JykuVG9Mb3dlckludmFyaWFudCgpOyBpZkluZGV4ID0gJGZuX2lkeDsgcmVzb2x2ZWQgPSAoJGZuX2lkeCAtZ3QgMCk7IHZsYW4gPSAoJGZuX21vZGUgLW5lICcnIC1hbmQgJGZuX21vZGUgLW5lICd1bnRhZ2dlZCcpOyBkaGNwID0gKCRmbl9pZHggLWd0IDAgLWFuZCAoVGVzdC1JbnRlcmZhY2VEaGNwICRmbl9pZHgpKSB9KQogICAgfQogICAgcmV0dXJuICRmbl9yb3dzCn0KCiMgV2hldGhlciB0aGUgYWRhcHRlciBpcyBwYXJ0IG9mIGEgdGVhbSwgb3IgdGhlIHN3aXRjaCBpcyB0ZWFtZWQgKGEgc3dpdGNoLWVtYmVkZGVkIHRlYW0sIG9yIG1vcmUgdGhhbiBvbmUgYWRhcHRlcikuCmZ1bmN0aW9uIFRlc3QtTmljVGVhbWVkKCRmbl9OaWMsICRmbl9TdykgewogICAgaWYgKCRudWxsIC1uZSAkZm5fTmljKSB7CiAgICAgICAgJGZuX2Rlc2MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fTmljICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpCiAgICAgICAgJGZuX21lbWJlcnMgPSBAKCkKICAgICAgICB0cnkgeyAkZm5fbWVtYmVycyA9IEAoR2V0LU5ldExiZm9UZWFtTWVtYmVyIC1FcnJvckFjdGlvbiBTdG9wKSB9IGNhdGNoIHsgJGZuX21lbWJlcnMgPSBAKCkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9tIGluICRmbl9tZW1iZXJzKSB7CiAgICAgICAgICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX20gJ0ludGVyZmFjZURlc2NyaXB0aW9uJykpLkVxdWFscygkZm5fZGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIH0KICAgIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX1N3KSB7CiAgICAgICAgaWYgKChHZXQtUHJvcCAkZm5fU3cgJ0VtYmVkZGVkVGVhbWluZ0VuYWJsZWQnKSAtZXEgJHRydWUpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBpZiAoQChHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbnMnKS5Db3VudCAtZ3QgMSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIFdoYXQgZGVjaWRlcyB3aGV0aGVyIHRoZSBjaGFuZ2UgbWF5IGJlIG1hZGUuICRmbl9OaWMgaXMgdGhlIGFkYXB0ZXIgdGhhdCB3aWxsIGJlIGJvdW5kIChvciAkbnVsbCksICRmbl9TdyB0aGUgc3dpdGNoIHRoYXQgaXMgY2hhbmdlZCAob3IKIyAkbnVsbCBvbiBhIGNyZWF0aW9uKS4gVGhlIGludGVyZmFjZXMgYSBjaGFuZ2UgImFmZmVjdHMiIGFyZSB0aGUgYWRhcHRlcidzIGFuZCB0aGUgaG9zdCdzIG93biBhZGFwdGVycyBvbiB0aGUgc3dpdGNoLgpmdW5jdGlvbiBHZXQtRXh0ZXJuYWxGYWN0cygkZm5fTmljLCAkZm5fU3cpIHsKICAgICRmbl9hZmZlY3RlZCA9IEAoKQogICAgJGZuX3VucmVzb2x2ZWQgPSAwCiAgICAkZm5fZGhjcCA9ICRmYWxzZQogICAgJGZuX3ZsYW4gPSAkZmFsc2UKICAgIGlmICgkbnVsbCAtbmUgJGZuX05pYykgewogICAgICAgICRmbl9hZmZlY3RlZCArPSBbaW50XSRmbl9OaWMuaWZJbmRleAogICAgICAgIGlmIChbaW50XShHZXQtUHJvcCAkZm5fTmljICdWbGFuSUQnKSAtZ3QgMCkgeyAkZm5fdmxhbiA9ICR0cnVlIH0KICAgICAgICBpZiAoVGVzdC1JbnRlcmZhY2VEaGNwIChbaW50XSRmbl9OaWMuaWZJbmRleCkpIHsgJGZuX2RoY3AgPSAkdHJ1ZSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Td2l0Y2hIb3N0QWRhcHRlcnMgJGZuX1N3KSkgewogICAgICAgIGlmIChbaW50XSRmbl9oLmlmSW5kZXggLWd0IDApIHsgJGZuX2FmZmVjdGVkICs9IFtpbnRdJGZuX2guaWZJbmRleCB9IGVsc2UgeyAkZm5fdW5yZXNvbHZlZCsrIH0KICAgICAgICBpZiAoJGZuX2gudmxhbikgeyAkZm5fdmxhbiA9ICR0cnVlIH0KICAgICAgICBpZiAoJGZuX2guZGhjcCkgeyAkZm5fZGhjcCA9ICR0cnVlIH0KICAgIH0KICAgICRmbl9wZWVycyA9IEAoR2V0LUhvc3RQZWVycykKICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGNsdXN0ZXIgPSAoVGVzdC1DbHVzdGVyTm9kZSkKICAgICAgICB0ZWFtZWQgPSAoVGVzdC1OaWNUZWFtZWQgJGZuX05pYyAkZm5fU3cpCiAgICAgICAgdmxhbiA9ICRmbl92bGFuCiAgICAgICAgZGhjcCA9ICRmbl9kaGNwCiAgICAgICAgbWFuYWdlbWVudE9zID0gKCRudWxsIC1lcSAkZm5fU3cgLW9yIChHZXQtUHJvcCAkZm5fU3cgJ0FsbG93TWFuYWdlbWVudE9TJykgLWVxICR0cnVlKQogICAgICAgIHBlZXJzID0gQCgkZm5fcGVlcnMpCiAgICAgICAgcmVhY2ggPSBAKEdldC1SZWFjaEludGVyZmFjZXMgJGZuX3BlZXJzKQogICAgICAgIGFmZmVjdGVkID0gQCgkZm5fYWZmZWN0ZWQpCiAgICAgICAgdW5yZXNvbHZlZCA9ICRmbl91bnJlc29sdmVkCiAgICB9Cn0KCiMgVGhlIHJlZnVzYWxzLCBpbiB0aGlzIG9yZGVyLCBlYWNoIG1hZGUgYmVmb3JlIGFueXRoaW5nIGlzIGFybWVkIG9yIGNoYW5nZWQuIEEgY2hhbmdlIG9mIGEgbmFtZSBvciBub3RlcyBvbmx5ICgkZm5fTmV0d29yayBmYWxzZSkgY2Fubm90CiMgbW92ZSB0aGUgaG9zdCdzIGFkZHJlc3Mgb3IgaXRzIHJvdXRlLCBzbyBpdCBpcyByZWZ1c2VkIG9ubHkgb24gYSBjbHVzdGVyIG5vZGUgb3IgYSB0ZWFtZWQgc3dpdGNoLgpmdW5jdGlvbiBBc3NlcnQtRXh0ZXJuYWxTYWZlKCRmbl9GYWN0cywgW2Jvb2xdJGZuX05ldHdvcmspIHsKICAgIGlmICgkZm5fRmFjdHMuY2x1c3RlcikgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF9ob3N0JyAnVGhpcyBjb21wdXRlciBpcyBhIGNsdXN0ZXIgbm9kZSwgd2hlcmUgYSBzd2l0Y2ggbXVzdCBiZSB0aGUgc2FtZSBvbiBldmVyeSBub2RlLiBDaGFuZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKCRmbl9GYWN0cy50ZWFtZWQpIHsgU3RvcC1XaXRoICduaWNfdGVhbWVkJyAnVGhlIG5ldHdvcmsgYWRhcHRlciBpcyBwYXJ0IG9mIGEgdGVhbSwgb3IgdGhlIHN3aXRjaCBpcyB0ZWFtZWQuIEEgdGVhbSBpcyBub3QgY2hhbmdlZCBoZXJlLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKC1ub3QgJGZuX05ldHdvcmspIHsgcmV0dXJuIH0KICAgIGlmICgkZm5fRmFjdHMudmxhbikgeyBTdG9wLVdpdGggJ21hbmFnZW1lbnRfdmxhbicgJ1RoZSBob3N0JydzIG93biBhZGRyZXNzIGlzIG9uIGEgVkxBTi4gQSBzd2l0Y2ggdGhhdCB0YWtlcyB0aGF0IGFkYXB0ZXIgY2FuIGN1dCB0aGUgaG9zdCBvZmYgaXRzIG5ldHdvcmssIHNvIGl0IGlzIG5vdCBjaGFuZ2VkIGhlcmUuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJyB9CiAgICBpZiAoJGZuX0ZhY3RzLmRoY3ApIHsgU3RvcC1XaXRoICdtYW5hZ2VtZW50X2RoY3AnICdUaGUgaG9zdCcncyBvd24gYWRkcmVzcyBjb21lcyBmcm9tIGEgREhDUCBzZXJ2ZXIuIEEgc3dpdGNoIHRoYXQgdGFrZXMgdGhhdCBhZGFwdGVyIGNhbiBjaGFuZ2UgdGhlIGFkZHJlc3MsIHNvIGl0IGlzIG5vdCBjaGFuZ2VkIGhlcmUuIEdpdmUgdGhlIGFkYXB0ZXIgYSBmaXhlZCBhZGRyZXNzLCBvciB1c2UgYW5vdGhlciBhZGFwdGVyLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKC1ub3QgJGZuX0ZhY3RzLm1hbmFnZW1lbnRPcykgeyBTdG9wLVdpdGggJ21hbmFnZW1lbnRfb3Nfb2ZmJyAnVGhlIHN3aXRjaCBpcyBub3Qgc2hhcmVkIHdpdGggdGhlIGhvc3QuIEEgc3dpdGNoIG9mIHRoYXQga2luZCBpcyBub3QgY2hhbmdlZCBoZXJlLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKEAoJGZuX0ZhY3RzLnBlZXJzKS5Db3VudCAtZXEgMCkgeyBTdG9wLVdpdGggJ3JlYWNoX3Vua25vd24nICdUaGUgY29tcHV0ZXIgY2Fubm90IHNheSB3aGljaCBuZXR3b3JrIGFkYXB0ZXIgcmVhY2hlcyB0aGUgRWFzeVJNTSBzZXJ2ZXIsIHNvIGl0IGNhbm5vdCB0ZWxsIHdoZXRoZXIgdGhlIGNoYW5nZSB3b3VsZCBjdXQgaXQgb2ZmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgIyBhIHJvdXRlIHRoYXQgY2Fubm90IGJlIHJlYWQsIG9yIGEgaG9zdCBhZGFwdGVyIHdob3NlIGludGVyZmFjZSBjYW5ub3QgYmUgZm91bmQsIGlzIG5vdCAic2FmZSI6IHRoZSBjaGFuZ2UgaXMgbm90IG1hZGUgb24gYSBndWVzcwogICAgaWYgKEAoJGZuX0ZhY3RzLnJlYWNoKS5Db3VudCAtZXEgMCkgeyBTdG9wLVdpdGggJ3JlYWNoX3Vua25vd24nICdUaGUgY29tcHV0ZXIga25vd3MgaXRzIGNvbm5lY3Rpb25zIHRvIHRoZSBFYXN5Uk1NIHNlcnZlciBidXQgY2Fubm90IHJlYWQgd2hpY2ggbmV0d29yayBhZGFwdGVyIHRoZXkgbGVhdmUgYnksIHNvIGl0IGNhbm5vdCB0ZWxsIHdoZXRoZXIgdGhlIGNoYW5nZSB3b3VsZCBjdXQgaXQgb2ZmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKFtpbnRdJGZuX0ZhY3RzLnVucmVzb2x2ZWQgLWd0IDApIHsgU3RvcC1XaXRoICdyZWFjaF91bmtub3duJyAnVGhlIGNvbXB1dGVyIGNhbm5vdCB0ZWxsIHdoaWNoIG5ldHdvcmsgaW50ZXJmYWNlIG9uZSBvZiB0aGUgc3dpdGNoJydzIG93biBhZGFwdGVycyBpcywgc28gaXQgY2Fubm90IHRlbGwgd2hldGhlciB0aGUgY2hhbmdlIHdvdWxkIGN1dCBpdCBvZmYuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJyB9CiAgICBmb3JlYWNoICgkZm5faSBpbiBAKCRmbl9GYWN0cy5yZWFjaCkpIHsKICAgICAgICBpZiAoQCgkZm5fRmFjdHMuYWZmZWN0ZWQpIC1jb250YWlucyBbaW50XSRmbl9pKSB7IFN0b3AtV2l0aCAncmVhY2hlZF9vdmVyX25pYycgJ1RoaXMgY29tcHV0ZXIgcmVhY2hlcyBFYXN5Uk1NIG92ZXIgdGhlIG5ldHdvcmsgYWRhcHRlciB0aGF0IHRoZSBjaGFuZ2UgbW92ZXMuIFVzZSBhbm90aGVyIGFkYXB0ZXIsIG9yIGNoYW5nZSBpdCBmcm9tIHRoZSBjb21wdXRlciBpdHNlbGYuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJyB9CiAgICB9Cn0KCiMgLS0tLSB3aGF0IGlzIHNhdmVkIGJlZm9yZSB0aGUgY2hhbmdlLCBhbmQgd2hhdCB0aGUgY2hhbmdlIG5lZWRzIHRvIGJlIHB1dCBiYWNrIC0tLS0KIyBPbmUgYWRhcHRlcidzIHJlY29yZDogdGhlIGFkYXB0ZXIgYnkgaXRzIEdVSUQgYW5kIGl0cyBuYW1lIHRvIEh5cGVyLVYsIHdoZXRoZXIgYSBzd2l0Y2ggaG9sZHMgaXQgbm93LCBhbmQgdGhlIGFkZHJlc3NlcyBpdCB3YXMgc2V0IHVwIHdpdGguCmZ1bmN0aW9uIE5ldy1FeHRlcm5hbE5pY1JlY29yZCgkZm5fTmljKSB7CiAgICAkZm5fZGVzYyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9OaWMgJ0ludGVyZmFjZURlc2NyaXB0aW9uJykKICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGd1aWQgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX05pYyAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBkZXNjID0gJGZuX2Rlc2MKICAgICAgICBmcmVlID0gKEAoR2V0LVN3aXRjaGVzT25OaWMgJGZuX2Rlc2MpLkNvdW50IC1lcSAwKQogICAgICAgIGlwID0gKEdldC1FeHRlcm5hbElwQ29uZmlnIChbaW50XSRmbl9OaWMuaWZJbmRleCkpCiAgICB9Cn0KIyAkZm5fU3cgaXMgdGhlIHN3aXRjaCBhcyBpdCBpcyBiZWZvcmUgKG9yICRudWxsKSwgJGZuX05pYyB0aGUgYWRhcHRlciB0aGF0IHdpbGwgYmUgYm91bmQgKG9yICRudWxsKS4gU21hbGwgYW5kIHBsYWluOiBpdCBpcyBrZXB0IGluIHRoZSByZWNvcmQuCmZ1bmN0aW9uIE5ldy1FeHRlcm5hbFNhdmVkKFtzdHJpbmddJGZuX0FjdGlvbiwgJGZuX1N3LCAkZm5fTmljLCAkZm5fRmFjdHMsIFtzdHJpbmddJGZuX05ld05hbWUpIHsKICAgICRmbl9pZHMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1Td2l0Y2gpKSB7ICRmbl9pZHMgKz0gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCkgfQogICAgJGZuX25pY3MgPSBAKCkKICAgIGlmICgkbnVsbCAtbmUgJGZuX05pYykgeyAkZm5fbmljcyArPSAsKE5ldy1FeHRlcm5hbE5pY1JlY29yZCAkZm5fTmljKSB9CiAgICAkZm5faG9zdElwcyA9IEAoKQogICAgaWYgKCRudWxsIC1uZSAkZm5fU3cpIHsKICAgICAgICAkZm5fb2xkID0gRmluZC1OaWNCeURlc2NyaXB0aW9uIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbicpKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCAtYW5kICgkbnVsbCAtZXEgJGZuX05pYyAtb3IgKFtzdHJpbmddJGZuX29sZC5JbnRlcmZhY2VEZXNjcmlwdGlvbikgLW5lIChbc3RyaW5nXSRmbl9OaWMuSW50ZXJmYWNlRGVzY3JpcHRpb24pKSkgeyAkZm5fbmljcyArPSAsKE5ldy1FeHRlcm5hbE5pY1JlY29yZCAkZm5fb2xkKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtU3dpdGNoSG9zdEFkYXB0ZXJzICRmbl9TdykpIHsKICAgICAgICAgICAgaWYgKFtpbnRdJGZuX2guaWZJbmRleCAtbGUgMCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9ob3N0SXBzICs9ICwoW29yZGVyZWRdQHsgbmFtZSA9IFtzdHJpbmddJGZuX2gubmFtZTsgZGV2aWNlSWQgPSBbc3RyaW5nXSRmbl9oLmRldmljZUlkOyBpcCA9IChHZXQtRXh0ZXJuYWxJcENvbmZpZyAoW2ludF0kZm5faC5pZkluZGV4KSkgfSkKICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBraW5kID0gJ2V4dGVybmFsX3N3aXRjaCcKICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgZXhpc3RpbmdJZHMgPSBAKCRmbl9pZHMpCiAgICAgICAgc3dpdGNoID0gKEdldC1FeHRlcm5hbFN3aXRjaFN0YXRlICRmbl9TdykKICAgICAgICBuZXdOYW1lID0gJGZuX05ld05hbWUKICAgICAgICBjcmVhdGVkSWQgPSAnJwogICAgICAgIG5pY3MgPSBAKCRmbl9uaWNzKQogICAgICAgIGhvc3RJcHMgPSBAKCRmbl9ob3N0SXBzKQogICAgICAgIHBlZXJzID0gQCgkZm5fRmFjdHMucGVlcnMpCiAgICB9Cn0KCiMgV3JpdGVzIG9uZSBtb3JlIHZhbHVlIGludG8gdGhlIHNhdmVkIHN0YXRlIG9mIHRoZSBvcGVuIGNoYW5nZSwgdW5kZXIgdGhlIGNoYW5nZSBsb2NrLCB3aGlsZSB0aGUgY2hhbmdlIGlzIGFybWVkLgpmdW5jdGlvbiBTZXQtQ2hhbmdlU2F2ZWRWYWx1ZShbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9OYW1lLCAkZm5fVmFsdWUpIHsKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKSAtbmUgJ2FybWVkJykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZS5yZXZlcnQuc2F2ZWQgJGZuX05hbWUgJGZuX1ZhbHVlCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgcmV0dXJuICR0cnVlCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KCiMgQXJtcyB0aGUgd2F5IGJhY2sgYmVmb3JlIGFueXRoaW5nIGlzIGFsdGVyZWQgKGhvc3RydW4gSW5zdGFsbC1DaGFuZ2VSZXZlcnQpOiB0aGUgc2F2ZWQgc3RhdGUgaXMgd3JpdHRlbiwgYSBTWVNURU0gdGFzayBpcyBzZXQgdG8gcHV0CiMgaXQgYmFjayBhdCB0aGUgZGVhZGxpbmUsIGFuZCB0aGUgZHJ5IHJ1biBwcm92ZXMgdGhlIHRhc2sgY2FuLiBBbnkgcmVmdXNhbCBsZWF2ZXMgdGhlIGNvbXB1dGVyIGFzIGl0IHdhcy4gVGhlIHJ1bm5lcidzIHRleHQgYW5kCiMgU0hBLTI1NiBjb21lIGZyb20gdGhlIHNjcmlwdCB0aGF0IGNhbGxzICh0aGV5IGFyZSBpdHMgY29uc3RhbnRzKS4KZnVuY3Rpb24gT3Blbi1FeHRlcm5hbENoYW5nZShbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtpbnRdJGZuX1dpbmRvdywgJGZuX1NhdmVkLCBbc3RyaW5nW11dJGZuX1NldHRsZWQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSkgewogICAgJGZuX3IgPSBJbnN0YWxsLUNoYW5nZVJldmVydCAkZm5fT3BJZCAnaHlwZXJ2JyAkZm5fQWN0aW9uICRmbl9XaW5kb3cgJGZuX1NhdmVkIEAoJ3ZtbXMnKSAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TZXR0bGVkCiAgICBpZiAoLW5vdCAkZm5fci5vaykgewogICAgICAgIGlmICgkZm5fci5jb2RlIC1lcSAncmV2ZXJ0X3BlbmRpbmcnKSB7IFN0b3AtV2l0aCAncmV2ZXJ0X3BlbmRpbmcnICdUaGlzIGNvbXB1dGVyIGhhcyBhIGNoYW5nZSB0aGF0IGlzIG5vdCB5ZXQga2VwdC4gS2VlcCBpdCBvciBwdXQgaXQgYmFjayBmaXJzdC4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICAgICBpZiAoJGZuX3IuY29kZSAtZXEgJ2FscmVhZHlfc3RhcnRlZCcpIHsgU3RvcC1XaXRoICdhbHJlYWR5X3N0YXJ0ZWQnICdUaGlzIGNoYW5nZSB3YXMgc3RhcnRlZCBhbHJlYWR5LiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgICAgICRmbl93aHkgPSBbc3RyaW5nXSRmbl9yLnJlYXNvbgogICAgICAgIGlmIChbc3RyaW5nXSRmbl9yLmRldGFpbCAtbmUgJycpIHsgJGZuX3doeSA9ICRmbl93aHkgKyAnOiAnICsgW3N0cmluZ10kZm5fci5kZXRhaWwgfQogICAgICAgIFN0b3AtV2l0aCAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAoJ1RoZSBjaGFuZ2UgY2Fubm90IGJlIG1hZGUgc2FmZSBvbiB0aGlzIGNvbXB1dGVyICgnICsgJGZuX3doeSArICcpLCBzbyBpdCB3YXMgbm90IG1hZGUuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJykKICAgIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBvcElkID0gJGZuX09wSWQ7IHN0YXRlID0gJ2FybWVkJzsgZGVhZGxpbmVVdGMgPSBbc3RyaW5nXSRmbl9yLmRlYWRsaW5lVXRjOyB3aW5kb3dTZWNvbmRzID0gJGZuX1dpbmRvdyB9Cn0KIyBBIGNoYW5nZSB0aGF0IGZhaWxlZCBhZnRlciBpdCB3YXMgYXJtZWQgaXMgcHV0IGJhY2sgYXQgb25jZSwgd2l0aG91dCB3YWl0aW5nIGZvciB0aGUgZGVhZGxpbmUuCmZ1bmN0aW9uIFN0b3AtRXh0ZXJuYWxGYWlsZWQoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fTWVzc2FnZSkgewogICAgdHJ5IHsgJG51bGwgPSBJbnZva2UtQ2hhbmdlUmV2ZXJ0Tm93ICRmbl9PcElkIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIFN0b3AtV2l0aCAnY2hhbmdlX2ZhaWxlZCcgKCdUaGUgY2hhbmdlIGZhaWxlZCBhbmQgaXMgYmVpbmcgcHV0IGJhY2s6ICcgKyAkZm5fTWVzc2FnZSkKfQojIEEgc3dpdGNoIGFzIHRoZSBjaGFuZ2UgbGVmdCBpdCwgcmVhZCBieSBpdHMgSUQ6IGl0cyB0eXBlLCBpdHMgYWRhcHRlciBhbmQgaXRzIHNoYXJpbmcgd2l0aCB0aGUgaG9zdC4KZnVuY3Rpb24gQXNzZXJ0LUV4dGVybmFsQXBwbGllZCgkZm5fU3csIFtzdHJpbmddJGZuX1R5cGUsIFtzdHJpbmddJGZuX0Rlc2MpIHsKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9Tdy5Td2l0Y2hUeXBlKSAtbmUgJGZuX1R5cGUpIHsgdGhyb3cgJ0h5cGVyLVYgZGlkIG5vdCBjaGFuZ2UgdGhlIHR5cGUgb2YgdGhlIHN3aXRjaC4nIH0KICAgIGlmICgkZm5fVHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgIGlmICgtbm90IChbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbicpKS5FcXVhbHMoJGZuX0Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgdGhyb3cgJ0h5cGVyLVYgZGlkIG5vdCBiaW5kIHRoZSBzd2l0Y2ggdG8gdGhlIGFkYXB0ZXIuJyB9CiAgICAgICAgaWYgKChHZXQtUHJvcCAkZm5fU3cgJ0FsbG93TWFuYWdlbWVudE9TJykgLW5lICR0cnVlKSB7IHRocm93ICdUaGUgc3dpdGNoIGlzIG5vdCBzaGFyZWQgd2l0aCB0aGUgaG9zdC4nIH0KICAgIH0KfQojIEEgc3dpdGNoIGJ5IGl0cyBJRCBmb3IgdGhlIGNvZGUgdGhhdCBydW5zIGFmdGVyIHRoZSBjaGFuZ2UgaXMgYXJtZWQgKGFuZCBmb3IgdGhlIHdheSBiYWNrKTogYSBzd2l0Y2ggdGhhdCBpcyBub3QgdGhlcmUgVEhST1dTLCBzbyB0aGF0IHRoZQojIGNhbGxlcidzIGNhdGNoIHB1dHMgdGhlIGNoYW5nZSBiYWNrIGF0IG9uY2UuIEdldC1UYXJnZXRTd2l0Y2ggZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsIGFuZCBleGl0IGNvZGUgMCwgd2hpY2ggd291bGQgc2tpcCB0aGF0LgpmdW5jdGlvbiBHZXQtQXJtZWRTd2l0Y2goW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IHRocm93ICdUaGUgdmlydHVhbCBzd2l0Y2ggaXMgbm90IHRoZXJlLicgfQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IHRocm93ICdUaGUgdmlydHVhbCBzd2l0Y2ggaXMgbm90IHRoZXJlLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CiMgV2FpdHMgZm9yIHRoZSBzd2l0Y2ggdG8gc2hvdyBhIHR5cGUgKEh5cGVyLVYgYW5zd2VycyBiZWZvcmUgaXQgaGFzIGZpbmlzaGVkKSwgdGhlbiByZXR1cm5zIGl0LiBBIHN3aXRjaCB0aGF0IG5ldmVyIHNob3dzIHVwIHRocm93cy4KZnVuY3Rpb24gR2V0LVNldHRsZWRTd2l0Y2goW3N0cmluZ10kZm5fSWQsIFtzdHJpbmddJGZuX1R5cGUsIFtzdHJpbmddJGZuX0Rlc2MpIHsKICAgICRmbl9zdyA9ICRudWxsCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDIwOyAkZm5faSsrKSB7CiAgICAgICAgJGZuX3N3ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fc3cgPSBHZXQtQXJtZWRTd2l0Y2ggJGZuX0lkIH0gY2F0Y2ggeyAkZm5fc3cgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3cpIHsgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDA7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fZ29vZCA9ICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9zdy5Td2l0Y2hUeXBlKSAtZXEgJGZuX1R5cGUpCiAgICAgICAgaWYgKCRmbl9nb29kIC1hbmQgJGZuX1R5cGUgLWVxICdleHRlcm5hbCcpIHsgJGZuX2dvb2QgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX3N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkuRXF1YWxzKCRmbl9EZXNjLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpIH0KICAgICAgICBpZiAoJGZuX2dvb2QpIHsgYnJlYWsgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRmbl9zdykgeyB0aHJvdyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZS4nIH0KICAgIHJldHVybiAkZm5fc3cKfQoKIyAtLS0tIHRoZSB3YXkgYmFjayAod2hhdCB0aGUgU1lTVEVNIHRhc2sgcnVucykgLS0tLQojIFB1dHMgYW4gYWRhcHRlcidzIG9yIGEgaG9zdCBhZGFwdGVyJ3MgaGFuZC1tYWRlIGFkZHJlc3NlcyBiYWNrIHdoZXJlIHRoZXkgYXJlIG1pc3NpbmcuIFJldHVybnMgdGhlIGVycm9ycy4KZnVuY3Rpb24gUmVzdG9yZS1JcENvbmZpZyhbaW50XSRmbl9JZkluZGV4LCAkZm5fSXApIHsKICAgICRmbl9lcnJvcnMgPSBAKCkKICAgIGlmICgkZm5fSWZJbmRleCAtbGUgMCAtb3IgJG51bGwgLWVxICRmbl9JcCkgeyByZXR1cm4gJGZuX2Vycm9ycyB9CiAgICAkZm5faGF2ZSA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtTmV0SVBBZGRyZXNzIC1JbnRlcmZhY2VJbmRleCAkZm5fSWZJbmRleCAtQWRkcmVzc0ZhbWlseSBJUHY0IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkZm5faGF2ZVtbc3RyaW5nXSRmbl9hLklQQWRkcmVzc10gPSAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKCRmbl9JcC5hZGRyZXNzZXMpKSB7CiAgICAgICAgaWYgKCRmbl9oYXZlLkNvbnRhaW5zS2V5KFtzdHJpbmddJGZuX2EuYWRkcmVzcykpIHsgY29udGludWUgfQogICAgICAgIHRyeSB7ICRudWxsID0gTmV3LU5ldElQQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUlQQWRkcmVzcyAoW3N0cmluZ10kZm5fYS5hZGRyZXNzKSAtUHJlZml4TGVuZ3RoIChbaW50XSRmbl9hLnByZWZpeCkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9lcnJvcnMgKz0gKCdhZGRyZXNzICcgKyBbc3RyaW5nXSRmbl9hLmFkZHJlc3MgKyAnIG5vdCBwdXQgYmFjazogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICB9CiAgICBpZiAoW3N0cmluZ10kZm5fSXAuZ2F0ZXdheSAtbmUgJycpIHsKICAgICAgICAkZm5faGF2ZUdhdGV3YXkgPSBAKEdldC1OZXRSb3V0ZSAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLURlc3RpbmF0aW9uUHJlZml4ICcwLjAuMC4wLzAnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5OZXh0SG9wIC1lcSBbc3RyaW5nXSRmbl9JcC5nYXRld2F5IH0pLkNvdW50IC1ndCAwCiAgICAgICAgaWYgKC1ub3QgJGZuX2hhdmVHYXRld2F5KSB7CiAgICAgICAgICAgIHRyeSB7ICRudWxsID0gTmV3LU5ldFJvdXRlIC1JbnRlcmZhY2VJbmRleCAkZm5fSWZJbmRleCAtRGVzdGluYXRpb25QcmVmaXggJzAuMC4wLjAvMCcgLU5leHRIb3AgKFtzdHJpbmddJGZuX0lwLmdhdGV3YXkpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5fZXJyb3JzICs9ICgnZ2F0ZXdheSAnICsgW3N0cmluZ10kZm5fSXAuZ2F0ZXdheSArICcgbm90IHB1dCBiYWNrOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICAgICB9CiAgICB9CiAgICBpZiAoQCgkZm5fSXAuZG5zKS5Db3VudCAtZ3QgMCkgewogICAgICAgIHRyeSB7IFNldC1EbnNDbGllbnRTZXJ2ZXJBZGRyZXNzIC1JbnRlcmZhY2VJbmRleCAkZm5fSWZJbmRleCAtU2VydmVyQWRkcmVzc2VzIEAoJGZuX0lwLmRucyB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXyB9KSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2Vycm9ycyArPSAoJ25hbWUgc2VydmVycyBub3QgcHV0IGJhY2s6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQCgkZm5fSXAuYWRkcmVzc2VzKSkgewogICAgICAgIGlmIChAKEdldC1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1JUEFkZHJlc3MgKFtzdHJpbmddJGZuX2EuYWRkcmVzcykgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1lcSAwKSB7ICRmbl9lcnJvcnMgKz0gKCdhZGRyZXNzICcgKyBbc3RyaW5nXSRmbl9hLmFkZHJlc3MgKyAnIGlzIG5vdCB0aGVyZSBhZnRlciB0aGUgcmVzdG9yZScpIH0KICAgIH0KICAgIHJldHVybiAkZm5fZXJyb3JzCn0KCiMgQSBjcmVhdGlvbiBpcyB1bmRvbmUgYnkgcmVtb3Zpbmcgd2hhdCBpdCBtYWRlOiB0aGUgc3dpdGNoIGZvdW5kIGJ5IHRoZSBJRCB0aGUgc2NyaXB0IHJlY29yZGVkLCBhbmQgYWxzbyBhbnkgc3dpdGNoIHRoYXQgZGlkIG5vdCBleGlzdAojIGF0IGFybWluZyBhbmQgaG9sZHMgdGhlIGFkYXB0ZXIgb3IgaGFzIHRoZSBuZXcgbmFtZSAodGhlIHNjcmlwdCBtYXkgaGF2ZSBiZWVuIGN1dCBiZWZvcmUgaXQgcmVjb3JkZWQgdGhlIElEKS4KZnVuY3Rpb24gUmVzdG9yZS1FeHRlcm5hbENyZWF0ZSgkZm5fU2F2ZWQpIHsKICAgICRmbl9lcnJvcnMgPSBAKCkKICAgICRmbl9leGlzdGluZyA9IEAoR2V0LVByb3AgJGZuX1NhdmVkICdleGlzdGluZ0lkcycgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkKICAgICRmbl9jcmVhdGVkSWQgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU2F2ZWQgJ2NyZWF0ZWRJZCcpCiAgICAkZm5fbmV3TmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9TYXZlZCAnbmV3TmFtZScpCiAgICAkZm5fZGVzY3MgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LVByb3AgJGZuX1NhdmVkICduaWNzJykpIHsgJGZuX2Rlc2NzICs9IFtzdHJpbmddJGZuX24uZGVzYyB9CiAgICAkZm5fbWFkZSA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3N3IGluIEAoSHlwZXItVlxHZXQtVk1Td2l0Y2gpKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zdy5JZAogICAgICAgIGlmICgkZm5fZXhpc3RpbmcgLWNvbnRhaW5zICRmbl9pZCkgeyBjb250aW51ZSB9CiAgICAgICAgIyB0aGUgSUQgdGhlIHNjcmlwdCByZWNvcmRlZCBpcyB0aGUgb25lIHN3aXRjaCB0aGlzIHVuZG9lczsgb25seSB3aGVuIHRoZSBzY3JpcHQgd2FzIGN1dCBiZWZvcmUgaXQgcmVjb3JkZWQgdGhlIElEIGlzIGEgc3dpdGNoIHRoYXQKICAgICAgICAjIGlzIG5ldyBzaW5jZSBhcm1pbmcgYW5kIGhhcyB0aGUgbmV3IG5hbWUsIG9yIGhvbGRzIHRoZSBhZGFwdGVyLCB0YWtlbiBmb3IgaXQKICAgICAgICAkZm5faGl0ID0gKCRmbl9jcmVhdGVkSWQgLW5lICcnIC1hbmQgJGZuX2lkIC1lcSAkZm5fY3JlYXRlZElkKQogICAgICAgIGlmICgkZm5fY3JlYXRlZElkIC1lcSAnJykgewogICAgICAgICAgICBpZiAoJGZuX25ld05hbWUgLW5lICcnIC1hbmQgKFtzdHJpbmddJGZuX3N3Lk5hbWUpLkVxdWFscygkZm5fbmV3TmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyAkZm5faGl0ID0gJHRydWUgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiAkZm5fZGVzY3MpIHsgaWYgKFRlc3QtU3dpdGNoT25OaWMgJGZuX3N3ICRmbl9kKSB7ICRmbl9oaXQgPSAkdHJ1ZSB9IH0KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9oaXQpIHsgJGZuX21hZGVbJGZuX2lkXSA9ICRmbl9zdyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQCgkZm5fbWFkZS5LZXlzKSkgewogICAgICAgIHRyeSB7IEh5cGVyLVZcUmVtb3ZlLVZNU3dpdGNoIC1WTVN3aXRjaCAkZm5fbWFkZVskZm5faWRdIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2Vycm9ycyArPSAoJ3N3aXRjaCAnICsgJGZuX2lkICsgJyB3YXMgbm90IHJlbW92ZWQ6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoJGZuX21hZGUuS2V5cykpIHsKICAgICAgICBpZiAoQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgKFtndWlkXSRmbl9pZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1ndCAwKSB7ICRmbl9lcnJvcnMgKz0gKCdzd2l0Y2ggJyArICRmbl9pZCArICcgaXMgc3RpbGwgdGhlcmUgYWZ0ZXIgdGhlIHJlc3RvcmUnKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiAkZm5fZGVzY3MpIHsKICAgICAgICBpZiAoQChHZXQtU3dpdGNoZXNPbk5pYyAkZm5fZCkuQ291bnQgLWd0IDApIHsgJGZuX2Vycm9ycyArPSAoJ2FkYXB0ZXIgJyArICRmbl9kICsgJyBpcyBzdGlsbCBoZWxkIGJ5IGEgc3dpdGNoIGFmdGVyIHRoZSByZXN0b3JlJykgfQogICAgfQogICAgcmV0dXJuICRmbl9lcnJvcnMKfQoKIyBBIGNoYW5nZSBvciBhIHJlbW92YWwgb2YgYSBzd2l0Y2ggdGhhdCBleGlzdGVkIGlzIHVuZG9uZSBieSBtYWtpbmcgdGhhdCBzd2l0Y2ggYXMgaXQgd2FzOiByZWFkIGJhY2sgYnkgaXRzIElELCBhbmQgYnkgdGhlIGFkYXB0ZXIgaXQgaGVsZAojIChhIHN3aXRjaCB0aGF0IHdhcyByZW1vdmVkIGhhcyBhIG5ldyBJRCB3aGVuIGl0IGlzIG1hZGUgYWdhaW4sIGFuZCBhIHN3aXRjaCBjaGFuZ2VkIGhhbGYgd2F5IG1heSBob2xkIHRoZSBhZGFwdGVyIHdpdGhvdXQgYmVpbmcgZXh0ZXJuYWwpLgpmdW5jdGlvbiBSZXN0b3JlLUV4dGVybmFsRXhpc3RpbmcoJGZuX1NhdmVkKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICAkZm5fYmVmb3JlID0gR2V0LVByb3AgJGZuX1NhdmVkICdzd2l0Y2gnCiAgICBpZiAoJG51bGwgLWVxICRmbl9iZWZvcmUpIHsgcmV0dXJuIEAoJ3RoZSBzYXZlZCBzdGF0ZSBoYXMgbm8gc3dpdGNoJykgfQogICAgJGZuX2lkID0gW3N0cmluZ10kZm5fYmVmb3JlLmlkCiAgICAkZm5fdHlwZSA9IFtzdHJpbmddJGZuX2JlZm9yZS50eXBlCiAgICAkZm5fZGVzYyA9IFtzdHJpbmddJGZuX2JlZm9yZS5uaWNEZXNjCiAgICAkZm5fc3cgPSAkbnVsbAogICAgJGZuX2J5SWQgPSBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoIC1JZCAoW2d1aWRdJGZuX2lkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fYnlJZC5Db3VudCAtZXEgMSkgeyAkZm5fc3cgPSAkZm5fYnlJZFswXSB9CiAgICBpZiAoJG51bGwgLWVxICRmbl9zdykgewogICAgICAgIGlmICgkZm5fdHlwZSAtbmUgJ2V4dGVybmFsJyAtb3IgJGZuX2Rlc2MgLWVxICcnKSB7IHJldHVybiBAKCdzd2l0Y2ggJyArICRmbl9pZCArICcgaXMgZ29uZSBhbmQgd2FzIG5vdCBhbiBleHRlcm5hbCBzd2l0Y2gsIHNvIGl0IGlzIG5vdCBtYWRlIGFnYWluJykgfQogICAgICAgICMgQSBzd2l0Y2ggYWxyZWFkeSBvbiB0aGUgYWRhcHRlciBpcyB0aGlzIHJlc3RvcmUncyBvd24gd29yayBmcm9tIGFuIGVhcmxpZXIgcGFzcyBvciBydW4gd2hlbiBpdCBpcyBleHRlcm5hbCBhbmQgY2FycmllcyB0aGUgcmVjb3JkZWQKICAgICAgICAjIG5hbWU6IHRoZSBzd2l0Y2ggdGhhdCB3YXMgbWFkZSBhZ2FpbiBoYXMgYSBmcmVzaCBJRCwgc28gaXQgaXMgbm90IGZvdW5kIGJ5IHRoZSByZWNvcmRlZCBvbmUsIGFuZCB0aGUgd2F5IGJhY2sgbXVzdCBiZSBpZGVtcG90ZW50IChpdHMKICAgICAgICAjIG93biByZXRyeSwgYW5kIHRoZSB0YXNrIHJ1bm5pbmcgb25jZSBtb3JlLCBib3RoIHJ1biBpdCB0d2ljZSkuIFN1Y2ggYSBzd2l0Y2ggaXMgYWRvcHRlZCBhbmQgcmVhZCBiYWNrIGJlbG93LiBBIHN3aXRjaCB3aXRoIGFueSBvdGhlcgogICAgICAgICMgbmFtZSBpcyBzb21lYm9keSBlbHNlJ3MgYW5kIGlzIG5ldmVyIHRha2VuIG92ZXIgKGl0IGlzIG5vdCByZW5hbWVkIG9yIHJlbW92ZWQpLgogICAgICAgIGZvcmVhY2ggKCRmbl9vdGhlciBpbiBAKEdldC1Td2l0Y2hlc09uTmljICRmbl9kZXNjKSkgewogICAgICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fb3RoZXIuU3dpdGNoVHlwZSkgLWVxICdleHRlcm5hbCcgLWFuZCAoW3N0cmluZ10kZm5fb3RoZXIuTmFtZSkuRXF1YWxzKFtzdHJpbmddJGZuX2JlZm9yZS5uYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7ICRmbl9zdyA9ICRmbl9vdGhlcjsgYnJlYWsgfQogICAgICAgICAgICByZXR1cm4gQCgnYWRhcHRlciAnICsgJGZuX2Rlc2MgKyAnIGlzIGhlbGQgYnkgc3dpdGNoICcgKyBbc3RyaW5nXSRmbl9vdGhlci5OYW1lICsgJywgd2hpY2ggaXMgbm90IHRoZSBzd2l0Y2ggdGhhdCB3YXMgY2hhbmdlZCwgc28gc3dpdGNoICcgKyBbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSArICcgd2FzIG5vdCBtYWRlIGFnYWluJykKICAgICAgICB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3cpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9zdyA9IEh5cGVyLVZcTmV3LVZNU3dpdGNoIC1OYW1lIChbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSkgLU5ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbiAkZm5fZGVzYyAtQWxsb3dNYW5hZ2VtZW50T1MgJHRydWUgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAgICAgfSBjYXRjaCB7IHJldHVybiBAKCdzd2l0Y2ggJyArIFtzdHJpbmddJGZuX2JlZm9yZS5uYW1lICsgJyB3YXMgbm90IG1hZGUgYWdhaW46ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9ub3dJZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fc3cuSWQKICAgIHRyeSB7CiAgICAgICAgaWYgKCRmbl90eXBlIC1lcSAnZXh0ZXJuYWwnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9zdy5Td2l0Y2hUeXBlKSAtbmUgJ2V4dGVybmFsJyAtb3IgLW5vdCAoW3N0cmluZ10oR2V0LVByb3AgJGZuX3N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkuRXF1YWxzKCRmbl9kZXNjLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpIC1vciAoR2V0LVByb3AgJGZuX3N3ICdBbGxvd01hbmFnZW1lbnRPUycpIC1uZSAoW2Jvb2xdJGZuX2JlZm9yZS5hbGxvd01hbmFnZW1lbnRPUykpIHsKICAgICAgICAgICAgICAgIEh5cGVyLVZcU2V0LVZNU3dpdGNoIC1WTVN3aXRjaCAkZm5fc3cgLU5ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbiAkZm5fZGVzYyAtQWxsb3dNYW5hZ2VtZW50T1MgKFtib29sXSRmbl9iZWZvcmUuYWxsb3dNYW5hZ2VtZW50T1MpIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgICAgIH0KICAgICAgICB9IGVsc2VpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3cuU3dpdGNoVHlwZSkgLW5lICRmbl90eXBlKSB7CiAgICAgICAgICAgICRmbl93YW50ID0gJ1ByaXZhdGUnCiAgICAgICAgICAgIGlmICgkZm5fdHlwZSAtZXEgJ2ludGVybmFsJykgeyAkZm5fd2FudCA9ICdJbnRlcm5hbCcgfQogICAgICAgICAgICBIeXBlci1WXFNldC1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX3N3IC1Td2l0Y2hUeXBlICRmbl93YW50IC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgfQogICAgfSBjYXRjaCB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgc3dpdGNoIHR5cGUgd2FzIG5vdCBwdXQgYmFjazogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAkZm5fc3cgPSBHZXQtU2V0dGxlZFN3aXRjaCAkZm5fbm93SWQgJGZuX3R5cGUgJGZuX2Rlc2MKICAgIHRyeSB7CiAgICAgICAgaWYgKC1ub3QgKFtzdHJpbmddJGZuX3N3Lk5hbWUpLkVxdWFscyhbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyBIeXBlci1WXFJlbmFtZS1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX3N3IC1OZXdOYW1lIChbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX3N3ICdOb3RlcycpKSAtbmUgW3N0cmluZ10kZm5fYmVmb3JlLm5vdGVzKSB7IEh5cGVyLVZcU2V0LVZNU3dpdGNoIC1WTVN3aXRjaCAkZm5fc3cgLU5vdGVzIChbc3RyaW5nXSRmbl9iZWZvcmUubm90ZXMpIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0gY2F0Y2ggeyAkZm5fZXJyb3JzICs9ICgndGhlIG5hbWUgb3IgdGhlIG5vdGVzIHdlcmUgbm90IHB1dCBiYWNrOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICMgcmVhZCBpdCBiYWNrOiBieSBJRCwgYW5kIGJ5IHRoZSBhZGFwdGVyCiAgICAkZm5fc3cgPSBHZXQtU2V0dGxlZFN3aXRjaCAkZm5fbm93SWQgJGZuX3R5cGUgJGZuX2Rlc2MKICAgICRmbl9yID0gR2V0LUV4dGVybmFsU3dpdGNoU3RhdGUgJGZuX3N3CiAgICBpZiAoJGZuX3IudHlwZSAtbmUgJGZuX3R5cGUpIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBzd2l0Y2ggaXMgJyArIFtzdHJpbmddJGZuX3IudHlwZSArICcsIGl0IHdhcyAnICsgJGZuX3R5cGUpIH0KICAgIGlmICgkZm5fci5uYW1lIC1jbmUgW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBzd2l0Y2ggaXMgY2FsbGVkICcgKyBbc3RyaW5nXSRmbl9yLm5hbWUgKyAnLCBpdCB3YXMgY2FsbGVkICcgKyBbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSkgfQogICAgaWYgKCRmbl9yLm5vdGVzIC1jbmUgW3N0cmluZ10kZm5fYmVmb3JlLm5vdGVzKSB7ICRmbl9lcnJvcnMgKz0gJ3RoZSBub3RlcyBhcmUgbm90IGFzIHRoZXkgd2VyZScgfQogICAgaWYgKCRmbl90eXBlIC1lcSAnZXh0ZXJuYWwnKSB7CiAgICAgICAgaWYgKCRmbl9yLm5pY0Rlc2MgLWNuZSAkZm5fZGVzYykgeyAkZm5fZXJyb3JzICs9ICgndGhlIHN3aXRjaCBob2xkcyBhZGFwdGVyICcgKyBbc3RyaW5nXSRmbl9yLm5pY0Rlc2MgKyAnLCBpdCBoZWxkICcgKyAkZm5fZGVzYykgfQogICAgICAgIGlmICgkZm5fci5hbGxvd01hbmFnZW1lbnRPUyAtbmUgW2Jvb2xdJGZuX2JlZm9yZS5hbGxvd01hbmFnZW1lbnRPUykgeyAkZm5fZXJyb3JzICs9ICd0aGUgc2hhcmluZyB3aXRoIHRoZSBob3N0IGlzIG5vdCBhcyBpdCB3YXMnIH0KICAgICAgICBmb3JlYWNoICgkZm5fb3RoZXIgaW4gQChHZXQtU3dpdGNoZXNPbk5pYyAkZm5fZGVzYykpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX290aGVyLklkKSAtbmUgJGZuX25vd0lkKSB7ICRmbl9lcnJvcnMgKz0gKCdhZGFwdGVyICcgKyAkZm5fZGVzYyArICcgaXMgYWxzbyBoZWxkIGJ5IHN3aXRjaCAnICsgW3N0cmluZ10kZm5fb3RoZXIuTmFtZSkgfQogICAgICAgIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LVByb3AgJGZuX1NhdmVkICduaWNzJykpIHsKICAgICAgICAjIGFuIGFkYXB0ZXIgdGhhdCB3YXMgZnJlZSBiZWZvcmUgYW5kIGlzIGJvdW5kIHRvIHRoaXMgc3dpdGNoIGFmdGVyIGEgY29udmVyc2lvbiBtdXN0IGJlIGZyZWUgYWdhaW4KICAgICAgICBpZiAoJGZuX3R5cGUgLW5lICdleHRlcm5hbCcgLWFuZCBbYm9vbF0kZm5fbi5mcmVlKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9vdGhlciBpbiBAKEdldC1Td2l0Y2hlc09uTmljIChbc3RyaW5nXSRmbl9uLmRlc2MpKSkgeyAkZm5fZXJyb3JzICs9ICgnYWRhcHRlciAnICsgW3N0cmluZ10kZm5fbi5kZXNjICsgJyBpcyBzdGlsbCBoZWxkIGJ5IHN3aXRjaCAnICsgW3N0cmluZ10kZm5fb3RoZXIuTmFtZSkgfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fZXJyb3JzCn0KCiMgVGhlIGFkYXB0ZXJzJyBhZGRyZXNzZXM6IGFuIGFkYXB0ZXIgdGhhdCB3YXMgZnJlZSBpcyBzZXQgdXAgYXMgaXQgd2FzOyB0aGUgaG9zdCdzIGFkYXB0ZXIgb24gYSByZXN0b3JlZCBleHRlcm5hbCBzd2l0Y2ggdG9vLgpmdW5jdGlvbiBSZXN0b3JlLUV4dGVybmFsQWRkcmVzc2VzKCRmbl9TYXZlZCkgewogICAgJGZuX2Vycm9ycyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX24gaW4gQChHZXQtUHJvcCAkZm5fU2F2ZWQgJ25pY3MnKSkgewogICAgICAgIGlmICgtbm90IFtib29sXSRmbl9uLmZyZWUpIHsgY29udGludWUgfQogICAgICAgIGlmIChAKEdldC1Td2l0Y2hlc09uTmljIChbc3RyaW5nXSRmbl9uLmRlc2MpKS5Db3VudCAtZ3QgMCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX25pYyA9IEZpbmQtTmljQnlHdWlkIChbc3RyaW5nXSRmbl9uLmd1aWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fbmljKSB7ICRmbl9lcnJvcnMgKz0gKCdhZGFwdGVyICcgKyBbc3RyaW5nXSRmbl9uLmRlc2MgKyAnIGlzIG5vdCB0aGVyZScpOyBjb250aW51ZSB9CiAgICAgICAgJGZuX2Vycm9ycyArPSBAKFJlc3RvcmUtSXBDb25maWcgKFtpbnRdJGZuX25pYy5pZkluZGV4KSAkZm5fbi5pcCkKICAgIH0KICAgICRmbl9iZWZvcmUgPSBHZXQtUHJvcCAkZm5fU2F2ZWQgJ3N3aXRjaCcKICAgIGlmICgkbnVsbCAtbmUgJGZuX2JlZm9yZSAtYW5kIFtzdHJpbmddJGZuX2JlZm9yZS50eXBlIC1lcSAnZXh0ZXJuYWwnKSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtUHJvcCAkZm5fU2F2ZWQgJ2hvc3RJcHMnKSkgewogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9oKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX25pYyA9IEZpbmQtSG9zdE5pYyAoW3BzY3VzdG9tb2JqZWN0XUB7IE5hbWUgPSBbc3RyaW5nXSRmbl9oLm5hbWU7IERldmljZUlkID0gW3N0cmluZ10kZm5faC5kZXZpY2VJZCB9KQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9uaWMpIHsgJGZuX2Vycm9ycyArPSBAKFJlc3RvcmUtSXBDb25maWcgKFtpbnRdJGZuX25pYy5pZkluZGV4KSAkZm5faC5pcCkgfSBlbHNlIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBob3N0IGFkYXB0ZXIgJyArIFtzdHJpbmddJGZuX2gubmFtZSArICcgaXMgbm90IHRoZXJlJykgfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fZXJyb3JzCn0KCiMgVGhlIHJ1bm5lcidzIHR3byBmdW5jdGlvbnMgKGhvc3RydW4gY2hhbmdlLnR4dCkuIFRoZSByZXN0b3JlIHJlYWRzIGV2ZXJ5dGhpbmcgYmFjayBhbmQgc2F5cyB3aGF0IGRpZmZlcnMuIFRoZSBydW5uZXIgbWFrZXMgaXQgT05DRSBhbmQKIyB0aGVuIGdpdmVzIHVwIChhIHJlc3VsdCBvZiAicmV2ZXJ0X2ZhaWxlZCIgaXMgZmluYWw6IHRoZSB0YXNrIGRvZXMgbm90IGNvbWUgYmFjayBmb3IgaXQpLCBzbyB0aGlzIG9uZSBkb2VzIG5vdCBnaXZlIHVwIG9uIHRoZSBmaXJzdCBtaXNzOgojIGl0IGxvb2tzIGFnYWluIGV2ZXJ5IGZldyBzZWNvbmRzLCBmb3IgYWJvdXQgYSBtaW51dGUgYW5kIGEgaGFsZiwgdW50aWwgaXRzIG93biByZWFkLWJhY2sgaXMgY2xlYW4uIEFuIGFkYXB0ZXIgc3RpbGwgYmluZGluZywgYW4gYWRkcmVzcwojIHRoYXQgY2Fubm90IGJlIHNldCB5ZXQgb24gYW4gaW50ZXJmYWNlIHRoYXQgd2FzIGp1c3QgbGV0IGdvLCBvciBhIEh5cGVyLVYgc2VydmljZSB0aGF0IGlzIHN0YXJ0aW5nIGFnYWluIGFyZSBhbGwgZ29uZSB3aXRoaW4gdGhhdCB0aW1lLgojIEV2ZXJ5IHBhc3MgbG9va3MgYXQgd2hhdCBpcyB0aGVyZSBmaXJzdCwgc28gYSBwYXNzIHRoYXQgZmluZHMgYWxsIHJpZ2h0IGNoYW5nZXMgbm90aGluZy4KZnVuY3Rpb24gUmVzdG9yZS1DaGFuZ2VTdGF0ZSgkZm5fRSkgewogICAgcmV0dXJuIChJbnZva2UtRXh0ZXJuYWxSZXN0b3JlICRmbl9FIDkwIDUpCn0KZnVuY3Rpb24gSW52b2tlLUV4dGVybmFsUmVzdG9yZSgkZm5fRSwgW2ludF0kZm5fU2Vjb25kcywgW2ludF0kZm5fUGF1c2UpIHsKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX3JlcyA9ICRudWxsCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fcmVzID0gUmVzdG9yZS1FeHRlcm5hbE9uY2UgJGZuX0UKICAgICAgICBpZiAoJGZuX3Jlcy5vayAtb3IgW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1BhdXNlKSAtZ2UgJGZuX3VudGlsKSB7IGJyZWFrIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyAkZm5fUGF1c2UKICAgIH0KICAgIHJldHVybiAkZm5fcmVzCn0KZnVuY3Rpb24gUmVzdG9yZS1FeHRlcm5hbE9uY2UoJGZuX0UpIHsKICAgICRmbl9lcnJvcnMgPSBAKCkKICAgIHRyeSB7CiAgICAgICAgSW1wb3J0LUh5cGVyVgogICAgICAgICRmbl9zYXZlZCA9ICRmbl9FLnJldmVydC5zYXZlZAogICAgICAgIGlmIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fc2F2ZWQgJ2FjdGlvbicpIC1lcSAnY3JlYXRlJykgeyAkZm5fZXJyb3JzICs9IEAoUmVzdG9yZS1FeHRlcm5hbENyZWF0ZSAkZm5fc2F2ZWQpIH0gZWxzZSB7ICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUV4dGVybmFsRXhpc3RpbmcgJGZuX3NhdmVkKSB9CiAgICAgICAgJGZuX2Vycm9ycyArPSBAKFJlc3RvcmUtRXh0ZXJuYWxBZGRyZXNzZXMgJGZuX3NhdmVkKQogICAgfSBjYXRjaCB7CiAgICAgICAgJGZuX2Vycm9ycyArPSAoJ3RoZSByZXN0b3JlIHN0b3BwZWQ6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkKICAgIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgb2sgPSAoQCgkZm5fZXJyb3JzKS5Db3VudCAtZXEgMCk7IGVycm9ycyA9IEAoJGZuX2Vycm9ycykgfQp9CiMgVGhlIGRyeSBydW4sIGJlZm9yZSBhbnl0aGluZyBpcyBjaGFuZ2VkOiB0aGUgdGFzayBydW5zIGFzIFNZU1RFTSwgcmVhZHMgdGhlIHJlY29yZCwgZmluZHMgdGhlIHN3aXRjaCBhbmQgdGhlIGFkYXB0ZXJzIHRoZSByZXN0b3JlIG5lZWRzLAojIGFuZCB0aGUgY29tcHV0ZXIgcmVhY2hlcyBpdHMgc2VydmVyIG5vdy4gQSBjb21wdXRlciB0aGF0IGNhbm5vdCByZWFjaCBpdCBub3cgaGFzIG5vIGJhc2VsaW5lIHRvIGNvbWUgYmFjayB0by4KZnVuY3Rpb24gVGVzdC1DaGFuZ2VQcm9iZSgkZm5fRSkgewogICAgdHJ5IHsKICAgICAgICAkZm5fc2F2ZWQgPSAkZm5fRS5yZXZlcnQuc2F2ZWQKICAgICAgICBpZiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX3NhdmVkICdraW5kJykgLW5lICdleHRlcm5hbF9zd2l0Y2gnKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIEltcG9ydC1IeXBlclYKICAgICAgICAkZm5fYmVmb3JlID0gR2V0LVByb3AgJGZuX3NhdmVkICdzd2l0Y2gnCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYmVmb3JlIC1hbmQgQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgKFtndWlkXVtzdHJpbmddJGZuX2JlZm9yZS5pZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1uZSAxKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LVByb3AgJGZuX3NhdmVkICduaWNzJykpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAoRmluZC1OaWNCeUd1aWQgKFtzdHJpbmddJGZuX24uZ3VpZCkpKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICByZXR1cm4gKFRlc3QtSG9zdFJlYWNoZXMgQChHZXQtUHJvcCAkZm5fc2F2ZWQgJ3BlZXJzJykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9Cn0KCiMgVGhlIHJ1bm5lciBoYXMgbm9ib2R5IHRvIGFuc3dlci4gVGhlc2UgdHdvIHJlcGxhY2UgaHZsaWInczogYSByZWZ1c2FsIGluc2lkZSBhIGZ1bmN0aW9uIGl0IGNhbGxzIGlzIGFuIGV4Y2VwdGlvbiB0aGF0IHRoZSBsb29wCiMgY2F0Y2hlcywgd2l0aCBpdHMgY29kZSBhbmQgdGV4dCBrZXB0OyBhbmQgYSByZXN1bHQgaXMgbmV2ZXIgcHJpbnRlZC4KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRvaywgJGRhdGEsICRjb2RlLCAkbWVzc2FnZSkgeyB9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkY29kZSwgJG1lc3NhZ2UpIHsgdGhyb3cgKCdFQVNZUk1NLVNUT1A6JyArIFtzdHJpbmddJGNvZGUgKyAnOicgKyBbc3RyaW5nXSRtZXNzYWdlKSB9CgoKIyBUaGUgdGFzaydzIGNvbW1hbmQgc2V0cyAkQ2hhbmdlT3BJZCBiZWZvcmUgdGhpcyBmaWxlIHJ1bnMuCkludm9rZS1DaGFuZ2VSdW5uZXIgJENoYW5nZU9wSWQK'))
$ChangeRunSha = 'c3d94d593bdcb7ad6c331cfd7a515f001906afe9cf6c7d926410ac059300d35c'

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
