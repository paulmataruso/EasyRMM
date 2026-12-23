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
# $fn_Triggers is a list of triggers (none: the task runs only when started); $fn_WhenAvailable runs a missed start as soon as it can.
function Register-HostRunTask([string]$fn_Name, [string]$fn_Command, $fn_Triggers, [bool]$fn_WhenAvailable) {
    $fn_taskArgs = Get-TaskArguments $fn_Command
    $fn_task = Get-OpTask $fn_Name
    if ($null -ne $fn_task -and $fn_task.Settings.Enabled -eq $true -and @($fn_task.Actions).Count -eq 1 -and [string]$fn_task.Actions[0].Arguments -ceq $fn_taskArgs) { return }
    $fn_exe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $fn_action = New-ScheduledTaskAction -Execute $fn_exe -Argument $fn_taskArgs
    $fn_principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $fn_settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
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
# The await step of a receive: 'done' when a VM with this ID is registered on this host and settled (Hyper-V is not working on it, and its
# configuration is in the folder the receive made); 'notdone' otherwise: not there yet, still arriving, or somewhere else. It only reads.
function Test-VmRegisteredHere([string]$fn_VmId, [string]$fn_Folder) {
    $fn_id = ConvertTo-PlainGuid $fn_VmId
    if ($fn_id -eq '') { return 'notdone' }
    $fn_found = @(Hyper-V\Get-VM -Id ([guid]$fn_id) -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { return 'notdone' }
    $fn_vm = $fn_found[0]
    if (Test-VmBusy $fn_vm) { return 'notdone' }
    $fn_root = Get-Text $fn_vm 'ConfigurationLocation'
    if ($fn_root -eq '') { $fn_root = Get-Text $fn_vm 'Path' }
    if (-not (Test-PathInside $fn_root $fn_Folder)) { return 'notdone' }
    return 'done'
}
# True when this host has the VM, registered or planned (a VM Hyper-V is still bringing in is planned first): a receive is then never
# released (vm_arrived).
function Test-VmHereOrPlanned([string]$fn_VmId) {
    $fn_id = ConvertTo-PlainGuid $fn_VmId
    if ($fn_id -eq '') { return $false }
    if (@(Hyper-V\Get-VM -Id ([guid]$fn_id) -ErrorAction SilentlyContinue).Count -gt 0) { return $true }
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
# A step uses it in its Find-Step function; the runner then watches the job by that ID and never starts a second one.
function Find-MigrationJob([string]$fn_VmId, $fn_After) {
    $fn_since = ConvertTo-UtcTime $fn_After
    $fn_want = ConvertTo-PlainGuid $fn_VmId
    if ($null -eq $fn_since -or $fn_want -eq '') { return $null }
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

$ChangeRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBob3N0cnVuLCBrZWVwIG9yIHJldmVydCAoT1dORVIxMjA1IHBsYW4gc2VjdGlvbiAyLjEgYW5kIDIuMywgZG9jcy9ub3Rlcy9mZWF0LWhvc3RydW4ubWQpLiBBIGNoYW5nZSB0byBhIGNvbXB1dGVyIGlzIGFybWVkIG9uIHRoZQojIGNvbXB1dGVyIGJlZm9yZSBhbnl0aGluZyBpcyBhbHRlcmVkOiB3aGF0IHRvIHB1dCBiYWNrIGlzIHNhdmVkLCBhIHJ1bm5lciBmaWxlIGlzIHBpbm5lZCBpbiAlUHJvZ3JhbUZpbGVzJVxFYXN5Uk1NXENoYW5nZSwgYW5kIGEKIyBTWVNURU0gc2NoZWR1bGVkIHRhc2sgcHV0cyB0aGUgY2hhbmdlIGJhY2sgdW5sZXNzIHNvbWVib2R5IGtlZXBzIGl0LiBUaGUgdGFzayBkb2VzIG5vdCBkZXBlbmQgb24gdGhlIGFnZW50LCB0aGUgc2VydmVyIG9yIHRoZQojIG5ldHdvcms6IGl0IHN1cnZpdmVzIHRoZSBhZ2VudCBkeWluZywgYSByZXN0YXJ0IGFuZCBhIHBvd2VyLW9mZiBhY3Jvc3MgdGhlIGRlYWRsaW5lLgojCiMgT25lIG9wZW4gY2hhbmdlIHBlciBjb21wdXRlcjogdGhlIHJvb3Qga2V5IEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cQ2hhbmdlIGhhcyBhIHZhbHVlICJjdXJyZW50IiB0aGF0IG5hbWVzIHRoZSBhcm1lZCBjaGFuZ2UsIGFuZAojIGV2ZXJ5IHdyaXRlIGdvZXMgdW5kZXIgR2xvYmFsXEVhc3lSTU0tQ2hhbmdlLiBUaGUgcmVjb3JkIGlzIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cQ2hhbmdlXE9wc1w8b3BJZD4sIHZhbHVlICJlbnRyeSIsIG9uZSBKU09OCiMgZG9jdW1lbnQgaW4gdGhlIGpvdXJuYWwncyBlbnZlbG9wZSAoam91cm5hbFZlcnNpb24sIG9wSWQsIGtpbmQsIGFjdGlvbiwgc3RhdGUsIHJldmlzaW9uLCBib290VGltZSwgY3JlYXRlZEF0LCB1cGRhdGVkQXQsIGVuZGVkQXQsCiMgZXJyb3IpIGFuZCBhICJyZXZlcnQiIG9iamVjdDogbW9kdWxlLCBkZWFkbGluZVV0Yywgd2luZG93U2Vjb25kcywgdGlja0F0QXJtLCB0aWNrRnJlcXVlbmN5LCBib290QXRBcm0sIHNhdmVkLCB3YWl0U2VydmljZXMsIHJ1bm5lckZpbGUsCiMgcnVubmVyU2hhLCBwcm9iZVJlcXVlc3RlZCwgcHJvYmVkQXQsIGtlcHRBdCwgZm9yY2VBdCwgZHVlQnksIHJlc3VsdC4gU3RhdGVzOiBhcm1pbmcsIGFybWVkLCBrZXB0LCByZXZlcnRpbmcsIHJldmVydGVkLAojIHJldmVydF9mYWlsZWQuCiMKIyBBIG1vZHVsZSBpbmNsdWRlcyB0aGlzIGZpbGUgYWZ0ZXIgbGliLnR4dCBhbmQgd3JpdGVzLCBpbiBpdHMgcnVubmVyIGZpbGUsIHRoZSBmdW5jdGlvbnMKIyAgIFJlc3RvcmUtQ2hhbmdlU3RhdGUoJGZuX0UpICAgcHV0cyB0aGUgY2hhbmdlIGJhY2ssIHJlYWRzIGl0IGJhY2ssIHJldHVybnMgeyBvayA9ICRmbl9ib29sOyBlcnJvcnMgPSBAKCd0ZXh0JykgfQojICAgVGVzdC1DaGFuZ2VQcm9iZSgkZm5fRSkgICAgICAob3B0aW9uYWwpIHRoZSBkcnkgcnVuOiAkdHJ1ZSB3aGVuIHRoZSByZXN0b3JlIGNvdWxkIHJ1biBub3cKIyBhbmQgZW5kcyB0aGUgcnVubmVyIHdpdGg6IEludm9rZS1DaGFuZ2VSdW5uZXIgJGZuX0NoYW5nZU9wSWQgICAoJGZuX0NoYW5nZU9wSWQgaXMgc2V0IGJ5IHRoZSB0YXNrJ3MgY29tbWFuZCkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKIyBUcnVlIHdoaWxlIGFueSBjaGFuZ2UgaXMgb3BlbiBvbiB0aGlzIGNvbXB1dGVyOiBhcm1lZCwgcmV2ZXJ0aW5nLCBvciBhcm1pbmcgZm9yIGxlc3MgdGhhbiB0d28gbWludXRlcyAoYSBjcmFzaCB3aGlsZSBhcm1pbmcKIyBjYW5ub3QgYmxvY2sgYSBjb21wdXRlciBmb3IgZ29vZCkuIEl0IGlzIHNlbGYtY29udGFpbmVkLCB0YWtlcyBubyBsb2NrLCBhbmQgYSBjb3B5IG9mIGl0IGlzIGluIHRoZSBoYXJkZW5pbmcgc2NyaXB0IChhIHRlc3QKIyBjb21wYXJlcyB0aGVtKTogYSByZWNvcmQgdGhhdCBjYW5ub3QgYmUgcmVhZCBjb3VudHMgYXMgb3Blbiwgc28gbm90aGluZyBpcyB3cml0dGVuIG9uIGEgZG91YnQuCmZ1bmN0aW9uIFRlc3QtQ2hhbmdlQnVzeSB7CiAgICB0cnkgewogICAgICAgICRmbl9iYXNlID0gW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleV06Ok9wZW5CYXNlS2V5KFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlIaXZlXTo6TG9jYWxNYWNoaW5lLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5Vmlld106OlJlZ2lzdHJ5NjQpCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3Jvb3QgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCdTT0ZUV0FSRVxFYXN5Uk1NXENoYW5nZScpCiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3Jvb3QpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5faWQgPSBbc3RyaW5nXSRmbl9yb290LkdldFZhbHVlKCdjdXJyZW50JykKICAgICAgICAgICAgICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICAgICAgICAgJGZuX29wcyA9ICRmbl9yb290Lk9wZW5TdWJLZXkoJ09wc1wnICsgJGZuX2lkKQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fb3BzKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICAgICAgICAgdHJ5IHsgJGZuX3RleHQgPSBbc3RyaW5nXSRmbl9vcHMuR2V0VmFsdWUoJ2VudHJ5JykgfSBmaW5hbGx5IHsgJGZuX29wcy5DbG9zZSgpIH0KICAgICAgICAgICAgfSBmaW5hbGx5IHsgJGZuX3Jvb3QuQ2xvc2UoKSB9CiAgICAgICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9CiAgICAgICAgJGZuX2UgPSBDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdGV4dAogICAgICAgIGlmICgkZm5fZS5zdGF0ZSAtZXEgJ2FybWVkJyAtb3IgJGZuX2Uuc3RhdGUgLWVxICdyZXZlcnRpbmcnKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKCRmbl9lLnN0YXRlIC1lcSAnYXJtaW5nJykgewogICAgICAgICAgICAkZm5fYXQgPSAkZm5fZS5jcmVhdGVkQXQKICAgICAgICAgICAgaWYgKCRmbl9hdCAtaXNub3QgW2RhdGV0aW1lXSkgeyAkZm5fYXQgPSBbZGF0ZXRpbWVdOjpQYXJzZShbc3RyaW5nXSRmbl9hdCwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgKFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsKSkgfQogICAgICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fYXQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsU2Vjb25kcyAtbHQgMTIwKQogICAgICAgIH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9IGNhdGNoIHsgcmV0dXJuICR0cnVlIH0KfQoKZnVuY3Rpb24gR2V0LUNoYW5nZVRhc2tOYW1lKFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuICgnRWFzeVJNTSBjaGFuZ2UgcmV2ZXJ0ICcgKyAkZm5fT3BJZC5TdWJzdHJpbmcoMCwgOCkpIH0KZnVuY3Rpb24gR2V0LUNoYW5nZVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTW9kdWxlLCBbc3RyaW5nXSRmbl9TaGEpIHsgcmV0dXJuICgkZm5fTW9kdWxlICsgJy1yZXZlcnQtJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtQ2hhbmdlUmVnaXN0cnkgeyBJbml0aWFsaXplLUhvc3RSdW5SZWdpc3RyeSAnQ2hhbmdlJyBAKCdPcHMnKSB9CmZ1bmN0aW9uIExvY2stQ2hhbmdlIHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ0NoYW5nZScpIH0KZnVuY3Rpb24gVW5sb2NrLUNoYW5nZSgkZm5fTXgpIHsgVW5sb2NrLUhvc3RSdW4gJGZuX014IH0KZnVuY3Rpb24gUmVhZC1DaGFuZ2UoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKFJlYWQtSG9zdFJ1bkpzb24gJ0NoYW5nZScgKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIGEgcmVjb3JkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBjaGFuZ2UgbG9jay4gRXZlcnkgd3JpdGUgcmFpc2VzIHRoZSByZXZpc2lvbiBhbmQgc2V0cyB0aGUgaG9zdCdzIGJvb3QgdGltZSBhbmQgdGhlIHRpbWUuCmZ1bmN0aW9uIFdyaXRlLUNoYW5nZSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0oR2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJykgKyAxKQogICAgdHJ5IHsgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3N1YiA9ICdPcHNcJyArIFtzdHJpbmddJGZuX0Uub3BJZAogICAgTmV3LUhvc3RSdW5TdWJLZXkgJ0NoYW5nZScgJGZuX3N1YgogICAgU2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAkZm5fc3ViICdlbnRyeScgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRSAtQ29tcHJlc3MgLURlcHRoIDEwKQp9CmZ1bmN0aW9uIFNldC1DaGFuZ2VDdXJyZW50KFtzdHJpbmddJGZuX09wSWQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcgJGZuX09wSWQgfQojIENsZWFycyAiY3VycmVudCIgd2hlbiBpdCBzdGlsbCBuYW1lcyB0aGlzIGNoYW5nZS4KZnVuY3Rpb24gQ2xlYXItQ2hhbmdlQ3VycmVudChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICBpZiAoW3N0cmluZ10oR2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcpIC1lcSAkZm5fT3BJZCkgeyBTZXQtSG9zdFJ1blZhbHVlICdDaGFuZ2UnICcnICdjdXJyZW50JyAnJyB9Cn0KIyBUaGUgb3BlbiBjaGFuZ2UsIG9yICRudWxsLiBUaGUgY2FsbGVyIG1heSBob2xkIHRoZSBsb2NrIG9yIG5vdCAoYSByZWFkKS4KZnVuY3Rpb24gR2V0LUNoYW5nZU9wZW4gewogICAgJGZuX2lkID0gW3N0cmluZ10oR2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcpCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5faWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgIGlmICgkZm5fcyAtZXEgJ2FybWVkJyAtb3IgJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7IHJldHVybiAkZm5fZSB9CiAgICBpZiAoJGZuX3MgLWVxICdhcm1pbmcnKSB7CiAgICAgICAgJGZuX2F0ID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9lICdjcmVhdGVkQXQnKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2F0IC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9hdCkuVG90YWxTZWNvbmRzIC1sdCAxMjApIHsgcmV0dXJuICRmbl9lIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIE5ldy1DaGFuZ2VSZXN1bHQoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9Db2RlLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fT2s7IGNvZGUgPSAkZm5fQ29kZTsgcmVhc29uID0gJGZuX1JlYXNvbjsgZGV0YWlsID0gJyc7IHN0YXRlID0gJG51bGw7IGRlYWRsaW5lVXRjID0gJG51bGwgfQp9CgojIC0tLS0gdGltZTogdHdvIGNsb2NrcywgYW5kIHdoaWNoZXZlciBjb21lcyBmaXJzdCAtLS0tCiMgVGhlIG1vbm90b25pYyBjbG9jazogU3RvcHdhdGNoLkdldFRpbWVzdGFtcCBpcyBhbiBJbnQ2NCBjb3VudCBvZiB0aWNrcyBvZiBhIGZpeGVkIGZyZXF1ZW5jeSwgbm90IGNoYW5nZWQgYnkgc2V0dGluZyB0aGUgY2xvY2ssIGFuZAojIHByZXNlbnQgb24gLk5FVCBGcmFtZXdvcmsgKFdpbmRvd3MgUG93ZXJTaGVsbCA1LjEpLiBFbnZpcm9ubWVudC5UaWNrQ291bnQgaXMgbm90IHVzZWQ6IGl0IGlzIGFuIEludDMyIHRoYXQgZ29lcyBuZWdhdGl2ZSBhZnRlciAyNC45CiMgZGF5cyBhbmQgd3JhcHMgYWZ0ZXIgNDkuNy4KZnVuY3Rpb24gR2V0LUNoYW5nZVRpY2sgeyByZXR1cm4gW1N5c3RlbS5EaWFnbm9zdGljcy5TdG9wd2F0Y2hdOjpHZXRUaW1lc3RhbXAoKSB9CiMgTWlsbGlzZWNvbmRzIHNpbmNlIGFybWluZyBvbiB0aGUgbW9ub3RvbmljIGNsb2NrLCBvciAtMSB3aGVuIGl0IGNhbm5vdCBiZSB0b2xkIChhbm90aGVyIHN0YXJ0IG9mIHRoZSBjb21wdXRlciwgd2hpY2ggcmVzdGFydHMgdGhlCiMgY291bnQpLiAkZm5fTm93IGlzIGEgdGltZXN0YW1wLCBvciAtMSBmb3IgdGhlIGNsb2NrJ3Mgb3duLgpmdW5jdGlvbiBHZXQtQ2hhbmdlRWxhcHNlZE1zKCRmbl9FLCBbaW50NjRdJGZuX05vdykgewogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fRSAncmV2ZXJ0JwogICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX3IgJ3RpY2tBdEFybScKICAgICRmbl9mcmVxID0gR2V0LVByb3AgJGZuX3IgJ3RpY2tGcmVxdWVuY3knCiAgICAkZm5fYm9vdEF0QXJtID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9yICdib290QXRBcm0nKQogICAgaWYgKCRudWxsIC1lcSAkZm5fYXQgLW9yICRudWxsIC1lcSAkZm5fZnJlcSAtb3IgJG51bGwgLWVxICRmbl9ib290QXRBcm0pIHsgcmV0dXJuIC0xIH0KICAgIGlmICgkZm5fTm93IC1sdCAwKSB7ICRmbl9Ob3cgPSBHZXQtQ2hhbmdlVGljayB9CiAgICBpZiAoJGZuX05vdyAtbHQgW2ludDY0XSRmbl9hdCAtb3IgW2ludDY0XSRmbl9mcmVxIC1sZSAwKSB7IHJldHVybiAtMSB9CiAgICAjIHRoZSBib290IHRpbWUgbW92ZXMgd2l0aCB0aGUgY2xvY2ssIHNvIGEgc3RlcCBvZiB0aGUgY2xvY2sgaXMgYWxsb3dlZCBmb3I7IGEgcmVzdGFydCBpcyBub3QKICAgIHRyeSB7IGlmIChbbWF0aF06OkFicygoKEdldC1Ib3N0Qm9vdFRpbWUpIC0gJGZuX2Jvb3RBdEFybSkuVG90YWxNaW51dGVzKSAtZ3QgNjApIHsgcmV0dXJuIC0xIH0gfSBjYXRjaCB7IHJldHVybiAtMSB9CiAgICByZXR1cm4gW2ludDY0XShbZG91YmxlXSgkZm5fTm93IC0gW2ludDY0XSRmbl9hdCkgKiAxMDAwLjAgLyBbZG91YmxlXVtpbnQ2NF0kZm5fZnJlcSkKfQojICcnIHdoZW4gdGhlIGNoYW5nZSBpcyBub3QgZHVlOyBlbHNlIHdoeSBpdCBpczogZm9yY2VkIChSZXZlcnQgbm93KSwgZGVhZGxpbmUgKFVUQyBjbG9jaykgb3IgZWxhcHNlZCAobW9ub3RvbmljIGNsb2NrKS4KZnVuY3Rpb24gR2V0LUNoYW5nZUR1ZSgkZm5fRSkgewogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fRSAncmV2ZXJ0JwogICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX3IgJ2ZvcmNlQXQnKSkgeyByZXR1cm4gJ2ZvcmNlZCcgfQogICAgJGZuX2RlYWRsaW5lID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9yICdkZWFkbGluZVV0YycpCiAgICBpZiAoJG51bGwgLW5lICRmbl9kZWFkbGluZSAtYW5kIFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX2RlYWRsaW5lKSB7IHJldHVybiAnZGVhZGxpbmUnIH0KICAgICRmbl93aW5kb3cgPSBbaW50XShHZXQtUHJvcCAkZm5fciAnd2luZG93U2Vjb25kcycpCiAgICBpZiAoJGZuX3dpbmRvdyAtZ3QgMCkgewogICAgICAgICRmbl9tcyA9IEdldC1DaGFuZ2VFbGFwc2VkTXMgJGZuX0UgKC0xKQogICAgICAgIGlmICgkZm5fbXMgLWdlIDAgLWFuZCAkZm5fbXMgLWdlIChbaW50NjRdJGZuX3dpbmRvdyAqIDEwMDApKSB7IHJldHVybiAnZWxhcHNlZCcgfQogICAgfQogICAgcmV0dXJuICcnCn0KCiMgLS0tLSB0aGUgdGFzayBhbmQgdGhlIHJ1bm5lciBmaWxlIC0tLS0KIyBSZW1vdmVzIHRoZSB0YXNrLiAkZm5fU3RvcCBlbmRzIGl0cyBydW5uaW5nIGluc3RhbmNlIGZpcnN0LCB3aGljaCBpcyB0aGUgd2F0Y2g6IGV2ZXJ5IGNhbGxlciBidXQgdGhlIHdhdGNoIGl0c2VsZiBwYXNzZXMgJHRydWUgKHRoZQojIHdhdGNoIHJlbW92ZXMgdGhlIHRhc2sgYXMgaXRzIGxhc3QgYWN0IGFuZCB0aGVuIGVuZHMsIHNvIGl0IG11c3Qgbm90IHN0b3AgaXRzZWxmKS4KZnVuY3Rpb24gUmVtb3ZlLUNoYW5nZVRhc2soW3N0cmluZ10kZm5fT3BJZCwgW2Jvb2xdJGZuX1N0b3ApIHsKICAgIGlmICgkZm5fU3RvcCkgeyB0cnkgeyBTdG9wLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgVGhlIHJ1bm5lciBmaWxlIGdvZXMgd2hlbiBubyBvdGhlciByZWNvcmQgdGhhdCBpcyBub3Qgb3ZlciBuYW1lcyBpdCwgYW5kIHRoZSBmb2xkZXIgd2hlbiBpdCBpcyB0aGVuIGVtcHR5LgpmdW5jdGlvbiBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZShbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAkZm5fbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wIChHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JykgJ3J1bm5lckZpbGUnKQogICAgaWYgKCRmbl9uYW1lIC1lcSAnJykgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnQ2hhbmdlJyAnT3BzJykpIHsKICAgICAgICBpZiAoJGZuX2lkIC1lcSAkZm5fT3BJZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX28gPSBSZWFkLUNoYW5nZSAkZm5faWQKICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdzdGF0ZScpCiAgICAgICAgaWYgKCgkZm5fcyAtZXEgJ2FybWVkJyAtb3IgJGZuX3MgLWVxICdhcm1pbmcnIC1vciAkZm5fcyAtZXEgJ3JldmVydGluZycpIC1hbmQgW3N0cmluZ10oR2V0LVByb3AgKEdldC1Qcm9wICRmbl9vICdyZXZlcnQnKSAncnVubmVyRmlsZScpIC1lcSAkZm5fbmFtZSkgeyByZXR1cm4gfQogICAgfQogICAgJGZuX2ZvbGRlciA9IEdldC1Ib3N0UnVuRm9sZGVyICdDaGFuZ2UnCiAgICAkbnVsbCA9IFJlbW92ZS1Ib3N0UnVuRmlsZSAnQ2hhbmdlJyAoSm9pbi1QYXRoICRmbl9mb2xkZXIgJGZuX25hbWUpCiAgICAkbnVsbCA9IFJlbW92ZS1Ib3N0UnVuRmlsZSAnQ2hhbmdlJyAkZm5fZm9sZGVyCn0KIyBSZWNvcmRzIHRoYXQgYXJlIG92ZXIgZm9yIHNldmVuIGRheXMgZ28sIGFuZCBzbyBkbyB0aGUgb25lcyB0aGUgc2VydmVyIG5hbWVzIGFzIHNldHRsZWQgKCRmbl9TZXR0bGVkOiBvcGVyYXRpb24gSURzIG9mIGNoYW5nZXMgaXQgaGFzCiMgY2xvc2VkIGFuZCByZWFkIHRoZSBsYXN0IHdvcmQgb2YpLiBBIG5hbWVkIHJlY29yZCBnb2VzIG9ubHkgd2hlbiBpdCBpcyBrZXB0IG9yIHJldmVydGVkIChuZXZlciBvbmUgdGhhdCBpcyBvcGVuLCBiZWluZyBtYWRlIG9yIGJlaW5nIHB1dAojIGJhY2ssIG5ldmVyIGEgZmFpbGVkIHJldmVydCkgYW5kIGlzIG5vdCB0aGUgY3VycmVudCBvbmUuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGxvY2suCmZ1bmN0aW9uIENsZWFyLUNoYW5nZVJlY29yZHMoW3N0cmluZ1tdXSRmbl9TZXR0bGVkID0gQCgpKSB7CiAgICAkZm5fbmFtZWQgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1NldHRsZWQpKSB7CiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKFtndWlkXTo6VHJ5UGFyc2VFeGFjdChbc3RyaW5nXSRmbl9zLCAnRCcsIFtyZWZdJGZuX2cpKSB7ICRmbl9uYW1lZFskZm5fZy5Ub1N0cmluZygpXSA9ICR0cnVlIH0KICAgIH0KICAgICRmbl9jdXJyZW50ID0gR2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0NoYW5nZScgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX2lkIH0gY2F0Y2ggeyAkZm5fZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnKQogICAgICAgICRmbl9zdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgJGZuX29sZCA9ICgkbnVsbCAtbmUgJGZuX2VuZGVkIC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9lbmRlZCkuVG90YWxEYXlzIC1ndCA3KQogICAgICAgICRmbl9kcm9wID0gKCRmbl9uYW1lZC5Db250YWluc0tleSgkZm5faWQuVG9Mb3dlckludmFyaWFudCgpKSAtYW5kICgkZm5fc3RhdGUgLWVxICdrZXB0JyAtb3IgJGZuX3N0YXRlIC1lcSAncmV2ZXJ0ZWQnKSAtYW5kICRmbl9pZCAtbmUgJGZuX2N1cnJlbnQpCiAgICAgICAgaWYgKCRmbl9vbGQgLW9yICRmbl9kcm9wKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5faWQpIH0KICAgIH0KfQpmdW5jdGlvbiBSZWdpc3Rlci1DaGFuZ2VUYXNrKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtpbnRdJGZuX1dpbmRvdykgewogICAgJGZuX2NtZCA9IEdldC1Ib3N0UnVuQ29tbWFuZCAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0NoYW5nZScpICRmbl9GaWxlTmFtZSAkZm5fU2hhICgnfkNoYW5nZU9wSWQ9JycnICsgJGZuX09wSWQgKyAnJyc7JykgJ0NoYW5nZVJ1blNoYScKICAgICRmbl9hdFN0YXJ0ID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1BdFN0YXJ0dXAKICAgICRmbl9ldmVyeSA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtT25jZSAtQXQgKFtkYXRldGltZV06Ok5vdy5BZGRNaW51dGVzKDEpKSAtUmVwZXRpdGlvbkludGVydmFsIChbVGltZVNwYW5dOjpGcm9tTWludXRlcygxKSkgLVJlcGV0aXRpb25EdXJhdGlvbiAoW1RpbWVTcGFuXTo6RnJvbVNlY29uZHMoJGZuX1dpbmRvdyArIDkwMCkpCiAgICAkZm5fbGF0ZSA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtT25jZSAtQXQgKFtkYXRldGltZV06Ok5vdy5BZGRTZWNvbmRzKCRmbl9XaW5kb3cgKyA2MCkpCiAgICBSZWdpc3Rlci1Ib3N0UnVuVGFzayAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAkZm5fY21kIEAoJGZuX2F0U3RhcnQsICRmbl9ldmVyeSwgJGZuX2xhdGUpICR0cnVlCn0KZnVuY3Rpb24gU3RhcnQtQ2hhbmdlVGFzayhbc3RyaW5nXSRmbl9PcElkKSB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRha2VzIGV2ZXJ5dGhpbmcgb2YgYW4gYXJtIHRoYXQgZGlkIG5vdCBmaW5pc2ggYXdheSBhZ2Fpbjogbm90aGluZyBoYXMgYmVlbiBjaGFuZ2VkIGJ5IHRoZW4uCmZ1bmN0aW9uIFJlbW92ZS1DaGFuZ2VBcm0oW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJHRydWUKICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgIENsZWFyLUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICBSZW1vdmUtSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX09wSWQpCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KCiMgLS0tLSBhcm1pbmcgLS0tLQojIEFybXMgYSBjaGFuZ2UgYmVmb3JlIGFueXRoaW5nIGlzIGFsdGVyZWQuICRmbl9TYXZlZCBpcyB3aGF0IHRoZSBtb2R1bGUncyByZXN0b3JlIG5lZWRzIChhbnkgSlNPTi1hYmxlIG9iamVjdDsgaXQgbXVzdCBiZSBzbWFsbCwgYW5kIGEKIyBtb2R1bGUga2VlcHMgYmlnIGZpbGVzIGluIHRoZSBmb2xkZXIpLiAkZm5fV2FpdFNlcnZpY2VzIGFyZSBzZXJ2aWNlcyB0aGUgcmVzdG9yZSB3YWl0cyBmb3IgYWZ0ZXIgYSBzdGFydC11cC4gVGhlIHJ1bm5lciBpcyB0aGUKIyBtb2R1bGUncyBydW5uZXIgZmlsZTogaXRzIHRleHQgYW5kIFNIQS0yNTYgKHRoZSBmdW5jdGlvbiBjaGVja3MgdGhlIFNIQS0yNTYsIHdyaXRlcyB0aGUgZmlsZSB3aXRoIHRoZSBmb2xkZXIncyBhY2Nlc3MgbGlzdCwgYW5kCiMgcmVnaXN0ZXJzIHRoZSB0YXNrIHdpdGggaXRzIGlubGluZSBjaGVjaykuIFJldHVybnMgeyBvaywgY29kZSwgcmVhc29uLCBzdGF0ZSwgZGVhZGxpbmVVdGMgfToKIyAgIG9rIHRydWU6ICBhcm1lZDsgdGhlIHByb2JlIHJhbiB1bmRlciBTWVNURU0gYW5kIHRoZSB0YXNrIGlzIHJ1bm5pbmcgaXRzIHdhdGNoLgojICAgcmV2ZXJ0X3BlbmRpbmc6ICAgICBhbm90aGVyIGNoYW5nZSBpcyBvcGVuIChyZWFzb24gbmFtZXMgaXRzIG9wSWQpLgojICAgcmV2ZXJ0X3VuYXZhaWxhYmxlOiBub3RoaW5nIHdhcyBjaGFuZ2VkOyByZWFzb24gaXMgYWxsX3NpZ25lZCwgZmlsZXNfY2hhbmdlZCwgZm9sZGVyX2FjbCwgbm90X2FybWVkIG9yIHByb2JlX2ZhaWxlZC4KIyAgIGFscmVhZHlfc3RhcnRlZDogICAgdGhpcyBvcElkIGhhcyBhIHJlY29yZC4KZnVuY3Rpb24gSW5zdGFsbC1DaGFuZ2VSZXZlcnQoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fTW9kdWxlLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtpbnRdJGZuX1dpbmRvdywgJGZuX1NhdmVkLCBbc3RyaW5nW11dJGZuX1dhaXRTZXJ2aWNlcywgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nW11dJGZuX1NldHRsZWQgPSBAKCkpIHsKICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ2FsbF9zaWduZWQnKSB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdmaWxlc19jaGFuZ2VkJykgfQogICAgJGZuX25hbWUgPSBHZXQtQ2hhbmdlUnVubmVyRmlsZSAkZm5fTW9kdWxlICRmbl9SdW5TaGEKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtQ2hhbmdlUmVnaXN0cnkKICAgICAgICAkZm5fb2xkID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQpIHsKICAgICAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAnYWxyZWFkeV9zdGFydGVkJyAnJwogICAgICAgICAgICAkZm5fci5zdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vbGQgJ3N0YXRlJykKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgICRmbl9vcGVuID0gR2V0LUNoYW5nZU9wZW4KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vcGVuKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF9wZW5kaW5nJyAoW3N0cmluZ10kZm5fb3Blbi5vcElkKSkgfQogICAgICAgICMgaG91c2VrZWVwaW5nOiBhIHJlY29yZCB0aGF0IGNhbm5vdCBiZSBjbGVhbmVkIG11c3QgbmV2ZXIgc3RvcCBhIGNoYW5nZSBmcm9tIGJlaW5nIGFybWVkCiAgICAgICAgdHJ5IHsgQ2xlYXItQ2hhbmdlUmVjb3JkcyAkZm5fU2V0dGxlZCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3N0YXRlID0gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnQ2hhbmdlJwogICAgICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LUhvc3RSdW5Gb2xkZXIgJ0NoYW5nZSc7ICRmbl9zdGF0ZSA9IEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0NoYW5nZScgfQogICAgICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ2ZvbGRlcl9hY2wnKSB9CiAgICAgICAgICAgIFdyaXRlLUhvc3RSdW5GaWxlICdDaGFuZ2UnICRmbl9uYW1lICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnbm90X2FybWVkJwogICAgICAgICAgICAkZm5fci5kZXRhaWwgPSAndGhlIHJ1bm5lciBmaWxlIGNvdWxkIG5vdCBiZSB3cml0dGVuOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9ib290ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fYm9vdCA9IENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkgfSBjYXRjaCB7ICRmbl9ib290ID0gJG51bGwgfQogICAgICAgICRmbl9kZWFkbGluZSA9IENvbnZlcnRUby1UaW1lVGV4dCAoW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1dpbmRvdykpCiAgICAgICAgJGZuX2UgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJ2NoYW5nZScKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICBzdGF0ZSA9ICdhcm1pbmcnCiAgICAgICAgICAgIHJldmlzaW9uID0gMAogICAgICAgICAgICBib290VGltZSA9ICRmbl9ib290CiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgdXBkYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICByZXZlcnQgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgICAgIG1vZHVsZSA9ICRmbl9Nb2R1bGUKICAgICAgICAgICAgICAgIGRlYWRsaW5lVXRjID0gJGZuX2RlYWRsaW5lCiAgICAgICAgICAgICAgICB3aW5kb3dTZWNvbmRzID0gJGZuX1dpbmRvdwogICAgICAgICAgICAgICAgdGlja0F0QXJtID0gKEdldC1DaGFuZ2VUaWNrKQogICAgICAgICAgICAgICAgdGlja0ZyZXF1ZW5jeSA9IFtTeXN0ZW0uRGlhZ25vc3RpY3MuU3RvcHdhdGNoXTo6RnJlcXVlbmN5CiAgICAgICAgICAgICAgICBib290QXRBcm0gPSAkZm5fYm9vdAogICAgICAgICAgICAgICAgc2F2ZWQgPSAkZm5fU2F2ZWQKICAgICAgICAgICAgICAgIHdhaXRTZXJ2aWNlcyA9IEAoJGZuX1dhaXRTZXJ2aWNlcykKICAgICAgICAgICAgICAgIHJ1bm5lckZpbGUgPSAkZm5fbmFtZQogICAgICAgICAgICAgICAgcnVubmVyU2hhID0gJGZuX1J1blNoYQogICAgICAgICAgICAgICAgcHJvYmVSZXF1ZXN0ZWQgPSAkdHJ1ZQogICAgICAgICAgICAgICAgcHJvYmVkQXQgPSAkbnVsbAogICAgICAgICAgICAgICAga2VwdEF0ID0gJG51bGwKICAgICAgICAgICAgICAgIGZvcmNlQXQgPSAkbnVsbAogICAgICAgICAgICAgICAgZHVlQnkgPSAkbnVsbAogICAgICAgICAgICAgICAgcmVzdWx0ID0gJG51bGwKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICB0cnkgewogICAgICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICAgICAgU2V0LUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICAgICAgUmVnaXN0ZXItQ2hhbmdlVGFzayAkZm5fT3BJZCAkZm5fbmFtZSAkZm5fUnVuU2hhICRmbl9XaW5kb3cKICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgJGZuX3doeSA9ICRfLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICAgICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICR0cnVlCiAgICAgICAgICAgIENsZWFyLUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICAgICAgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0NoYW5nZScgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdub3RfYXJtZWQnCiAgICAgICAgICAgICRmbl9yLmRldGFpbCA9ICd0aGUgcmVjb3JkIG9yIHRoZSB0YXNrIGNvdWxkIG5vdCBiZSBtYWRlOiAnICsgJGZuX3doeQogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9CiAgICAjIFRoZSBkcnkgcnVuOiB0aGUgdGFzayBpcyBzdGFydGVkIG9uY2UgYW5kIG11c3QgcmVjb3JkIHRoYXQgaXQgcmFuIGFzIFNZU1RFTSwgcmVhZCB0aGUgcmVjb3JkIGFuZCBjb3VsZCByZXN0b3JlLgogICAgJGZuX3Byb2JlZCA9ICRmYWxzZQogICAgaWYgKFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQpIHsKICAgICAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygzMCkKICAgICAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkZm5fdW50aWwpIHsKICAgICAgICAgICAgJGZuX3ggPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZm5feCA9IFJlYWQtQ2hhbmdlICRmbl9PcElkIH0gY2F0Y2ggeyAkZm5feCA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5feCAtYW5kICRudWxsIC1uZSAoR2V0LVByb3AgKEdldC1Qcm9wICRmbl94ICdyZXZlcnQnKSAncHJvYmVkQXQnKSkgeyAkZm5fcHJvYmVkID0gJHRydWU7IGJyZWFrIH0KICAgICAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgICAgICB9CiAgICB9CiAgICBpZiAoLW5vdCAkZm5fcHJvYmVkKSB7CiAgICAgICAgUmVtb3ZlLUNoYW5nZUFybSAkZm5fT3BJZAogICAgICAgIHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ3Byb2JlX2ZhaWxlZCcpCiAgICB9CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSAtb3IgW3N0cmluZ10kZm5fZS5zdGF0ZSAtbmUgJ2FybWluZycpIHsKICAgICAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnbm90X2FybWVkJwogICAgICAgICAgICAkZm5fci5kZXRhaWwgPSAndGhlIHJlY29yZCBpcyAnICsgJChpZiAoJG51bGwgLWVxICRmbl9lKSB7ICdnb25lJyB9IGVsc2UgeyBbc3RyaW5nXSRmbl9lLnN0YXRlIH0pCiAgICAgICAgICAgIHJldHVybiAkZm5fcgogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdhcm1lZCcKICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KICAgICMgVGhlIHdhdGNoOiBhIHJ1biBvZiB0aGUgdGFzayB0aGF0IHN0YXlzIHVudGlsIHRoZSBjaGFuZ2UgaXMgb3Zlciwgb24gdGhlIGNvbXB1dGVyJ3Mgb3duIGNsb2NrIG9mIGVsYXBzZWQgdGltZS4KICAgICRudWxsID0gU3RhcnQtQ2hhbmdlVGFzayAkZm5fT3BJZAogICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICcnICcnCiAgICAkZm5fci5zdGF0ZSA9ICdhcm1lZCcKICAgICRmbl9yLmRlYWRsaW5lVXRjID0gJGZuX2RlYWRsaW5lCiAgICByZXR1cm4gJGZuX3IKfQoKIyAtLS0tIGtlZXAsIHJldmVydCBub3csIHN0YXR1cyAtLS0tCiMgV2hhdCBhIHJlcXVlc3QgZm9yIGEgY2hhbmdlIHRoYXQgaXMgbm90IGFybWVkIGFuc3dlcnMuCmZ1bmN0aW9uIEdldC1DaGFuZ2VBbnN3ZXIoJGZuX0UpIHsKICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0UgJ3N0YXRlJykKICAgICRmbl9jb2RlID0gJGZuX3MKICAgIGlmICgkZm5fcyAtZXEgJ3JldmVydGVkJykgeyAkZm5fY29kZSA9ICdhbHJlYWR5X3JldmVydGVkJyB9CiAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICRmbl9jb2RlICcnCiAgICAkZm5fci5zdGF0ZSA9ICRmbl9zCiAgICByZXR1cm4gJGZuX3IKfQojIEtlZXBzIGEgY2hhbmdlOiB1bmRlciB0aGUgbG9jaywgb25seSB3aGVuIGl0IGlzIGFybWVkIGFuZCBub3QgeWV0IGR1ZS4gU2V0cyBrZXB0LCByZW1vdmVzIHRoZSB0YXNrIGFuZCB0aGUgcnVubmVyIGZpbGUsIHRoZW4gY2xlYXJzCiMgImN1cnJlbnQiIGFuZCBsZXRzIGdvIG9mIHRoZSBsb2NrLiBSZXR1cm5zIHsgb2ssIGNvZGUgfToga2VwdCwgYWxyZWFkeV9yZXZlcnRlZCAodGhlIGhvc3QgcHV0CiMgaXQgYmFjayksIHJldmVydGluZywgcmV2ZXJ0X2ZhaWxlZCwgcmV2ZXJ0X2R1ZSAodGhlIHRpbWUgd2FzIHVwIGZpcnN0OiB0aGUgcmV2ZXJ0IGlzIHN0YXJ0ZWQgbm93KSwgdW5rbm93biAobm8gcmVjb3JkKS4KZnVuY3Rpb24gSW52b2tlLUNoYW5nZUtlZXAoW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAndW5rbm93bicgJycpIH0KICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgaWYgKCRmbl9zIC1lcSAna2VwdCcpIHsgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICdrZXB0JyAnJzsgJGZuX3Iuc3RhdGUgPSAna2VwdCc7IHJldHVybiAkZm5fciB9CiAgICAgICAgaWYgKCRmbl9zIC1uZSAnYXJtZWQnKSB7IHJldHVybiAoR2V0LUNoYW5nZUFuc3dlciAkZm5fZSkgfQogICAgICAgIGlmICgoR2V0LUNoYW5nZUR1ZSAkZm5fZSkgLW5lICcnKSB7CiAgICAgICAgICAgICRudWxsID0gU3RhcnQtQ2hhbmdlVGFzayAkZm5fT3BJZAogICAgICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfZHVlJyAnJwogICAgICAgICAgICAkZm5fci5zdGF0ZSA9ICRmbl9zCiAgICAgICAgICAgIHJldHVybiAkZm5fcgogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZS5yZXZlcnQgJ2tlcHRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ2tlcHQnCiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkdHJ1ZQogICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAna2VwdCcgJycKICAgICAgICAkZm5fci5zdGF0ZSA9ICdrZXB0JwogICAgICAgIHJldHVybiAkZm5fcgogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQp9CiMgQXNrcyBmb3IgdGhlIHJldmVydCBub3c6IHRoZSByZWNvcmQgaXMgbWFya2VkIGFuZCB0aGUgdGFzayBzdGFydGVkLCBzbyB0aGUgcmV2ZXJ0IGlzIHRoZSB0YXNrJ3MgYW5kIGRvZXMgbm90IGRlcGVuZCBvbiB0aGUKIyBjYWxsZXIuIFJldHVybnMgeyBvaywgY29kZSB9OiByZXZlcnRpbmcsIG9yIHdoYXQgSW52b2tlLUNoYW5nZUtlZXAgYW5zd2VycyBmb3IgYSBjaGFuZ2UgdGhhdCBpcyBub3QgYXJtZWQuCmZ1bmN0aW9uIEludm9rZS1DaGFuZ2VSZXZlcnROb3coW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAndW5rbm93bicgJycpIH0KICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgaWYgKCRmbl9zIC1lcSAncmV2ZXJ0aW5nJykgeyAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJ3JldmVydGluZycgJyc7ICRmbl9yLnN0YXRlID0gJGZuX3M7IHJldHVybiAkZm5fciB9CiAgICAgICAgaWYgKCRmbl9zIC1uZSAnYXJtZWQnKSB7IHJldHVybiAoR2V0LUNoYW5nZUFuc3dlciAkZm5fZSkgfQogICAgICAgIFNldC1Qcm9wICRmbl9lLnJldmVydCAnZm9yY2VBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQogICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJ3JldmVydGluZycgJycKICAgICRmbl9yLnN0YXRlID0gJ3JldmVydGluZycKICAgIHJldHVybiAkZm5fcgp9CiMgV2hhdCB0aGUgc2VydmVyIHNldHRsZXMgYSBjaGFuZ2UgZnJvbSAoYSByZWFkOiBpdCBjaGFuZ2VzIG5vdGhpbmcgYW5kIHRha2VzIG5vIGxvY2spLiBzdGF0ZSBpcyBhcm1lZCwga2VwdCwgcmV2ZXJ0aW5nLCByZXZlcnRlZCwKIyByZXZlcnRfZmFpbGVkIG9yIHVua25vd24gKG5vIHJlY29yZCwgb3Igc3RpbGwgYXJtaW5nKS4gVGhlIHJlc3QgaXMgdGhlIHJlY29yZCdzIG93biBmYWN0cywgd2l0aCB0aGUgaG9zdCdzIHRpbWUgYW5kIGJvb3QgdGltZS4KZnVuY3Rpb24gR2V0LUNoYW5nZVN0YXR1cyhbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgb3BJZCA9ICRmbl9PcElkOyBzdGF0ZSA9ICd1bmtub3duJzsgbm93VXRjID0gJGZuX25vdyB9IH0KICAgICRmbl9yID0gR2V0LVByb3AgJGZuX2UgJ3JldmVydCcKICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgIGlmICgkZm5fcyAtZXEgJ2FybWluZycpIHsgJGZuX3MgPSAndW5rbm93bicgfQogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgZm91bmQgPSAkdHJ1ZQogICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgIHN0YXRlID0gJGZuX3MKICAgICAgICBtb2R1bGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fciAnbW9kdWxlJykKICAgICAgICBhY3Rpb24gPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnYWN0aW9uJykKICAgICAgICBkZWFkbGluZVV0YyA9IChHZXQtUHJvcCAkZm5fciAnZGVhZGxpbmVVdGMnKQogICAgICAgIHdpbmRvd1NlY29uZHMgPSAoR2V0LVByb3AgJGZuX3IgJ3dpbmRvd1NlY29uZHMnKQogICAgICAgIHByb2JlZEF0ID0gKEdldC1Qcm9wICRmbl9yICdwcm9iZWRBdCcpCiAgICAgICAga2VwdEF0ID0gKEdldC1Qcm9wICRmbl9yICdrZXB0QXQnKQogICAgICAgIGR1ZUJ5ID0gKEdldC1Qcm9wICRmbl9yICdkdWVCeScpCiAgICAgICAgcmVzdWx0ID0gKEdldC1Qcm9wICRmbl9yICdyZXN1bHQnKQogICAgICAgIHJldmlzaW9uID0gKEdldC1Qcm9wICRmbl9lICdyZXZpc2lvbicpCiAgICAgICAgY3JlYXRlZEF0ID0gKEdldC1Qcm9wICRmbl9lICdjcmVhdGVkQXQnKQogICAgICAgIGVuZGVkQXQgPSAoR2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnKQogICAgICAgIGJvb3RUaW1lID0gKEdldC1Qcm9wICRmbl9lICdib290VGltZScpCiAgICAgICAgbm93VXRjID0gJGZuX25vdwogICAgICAgIHRhc2tQcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICAgICB0YXNrRW5hYmxlZCA9ICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSkKICAgIH0KfQoKIyAtLS0tIHRoZSBydW5uZXIgKHRoZSBtb2R1bGUncyBydW5uZXIgZmlsZSBjYWxscyB0aGlzIGxhc3QpIC0tLS0KZnVuY3Rpb24gV2FpdC1DaGFuZ2VTZXJ2aWNlcygkZm5fTmFtZXMsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgd2hpbGUgKFtkYXRldGltZV06OlV0Y05vdyAtbHQgJGZuX3VudGlsKSB7CiAgICAgICAgJGZuX2FsbCA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgkZm5fTmFtZXMpKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9uIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSAoW3N0cmluZ10kZm5fbikgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fc3ZjIC1hbmQgW3N0cmluZ10kZm5fc3ZjLlN0YXR1cyAtbmUgJ1J1bm5pbmcnKSB7ICRmbl9hbGwgPSAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX2FsbCkgeyByZXR1cm4gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KfQojIE9uZSBsb29rIGF0IHRoZSByZWNvcmQsIHVuZGVyIHRoZSBsb2NrLiBSZXR1cm5zICdzdGF5JyAoYXJtZWQsIG5vdCBkdWUpLCAnZG9uZScgKG5vdGhpbmcgbGVmdCBmb3IgdGhpcyBydW4pIG9yCiMgJ2ZpbmlzaGVkJyAoYSBkdWUgY2hhbmdlIHdhcyBwdXQgYmFjayBoZXJlKS4KZnVuY3Rpb24gSW52b2tlLUNoYW5nZVN0ZXAoW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuICdkb25lJyB9CiAgICAgICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgICRmbl9yID0gR2V0LVByb3AgJGZuX2UgJ3JldmVydCcKICAgICAgICBpZiAoJGZuX3MgLWVxICdhcm1pbmcnKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRmbl9yICdwcm9iZVJlcXVlc3RlZCcpIC1hbmQgJG51bGwgLWVxIChHZXQtUHJvcCAkZm5fciAncHJvYmVkQXQnKSkgewogICAgICAgICAgICAgICAgJGZuX29rID0gJHRydWUKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Db21tYW5kIC1OYW1lICdSZXN0b3JlLUNoYW5nZVN0YXRlJyAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJ1Rlc3QtQ2hhbmdlUHJvYmUnIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJGZuX29rID0gW2Jvb2xdKFRlc3QtQ2hhbmdlUHJvYmUgJGZuX2UpIH0KICAgICAgICAgICAgICAgIH0gZWxzZSB7ICRmbl9vayA9ICRmYWxzZSB9CiAgICAgICAgICAgICAgICBpZiAoJGZuX29rKSB7IFNldC1Qcm9wICRmbl9yICdwcm9iZWRBdCcgKEdldC1Ob3dUZXh0KTsgV3JpdGUtQ2hhbmdlICRmbl9lIH0KICAgICAgICAgICAgICAgIHJldHVybiAnZG9uZScKICAgICAgICAgICAgfQogICAgICAgICAgICAjIEFuIGFybSB0aGF0IG5ldmVyIGZpbmlzaGVkOiB0aGUgY2FsbGVyIGRpZWQgYmVmb3JlIGFueXRoaW5nIHdhcyBjaGFuZ2VkLgogICAgICAgICAgICAkZm5fYXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX2UgJ2NyZWF0ZWRBdCcpCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2F0IC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9hdCkuVG90YWxTZWNvbmRzIC1ndCAxMjApIHsKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydGVkJwogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRmbl9yICdyZXN1bHQnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkdHJ1ZTsgZXJyb3JzID0gQCgpOyBub3RlID0gJ2FybV9hYmFuZG9uZWQnOyBhdCA9IChHZXQtTm93VGV4dCkgfSkKICAgICAgICAgICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgICAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUgJGZuX09wSWQKICAgICAgICAgICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICRmYWxzZQogICAgICAgICAgICB9CiAgICAgICAgICAgIHJldHVybiAnZG9uZScKICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9zIC1uZSAnYXJtZWQnIC1hbmQgJGZuX3MgLW5lICdyZXZlcnRpbmcnKSB7CiAgICAgICAgICAgICMgb3ZlciBhbHJlYWR5IChhIGtlZXAgdGhhdCByZW1vdmVkIHRoZSB0YXNrIGJlZm9yZSB0aGlzIHJ1biBiZWdhbiwgb3IgYSByZXZlcnQgdGhhdCB3YXMgaW50ZXJydXB0ZWQgYXQgaXRzIGVuZCkKICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIHJldHVybiAnZG9uZScKICAgICAgICB9CiAgICAgICAgJGZuX2R1ZSA9ICcnCiAgICAgICAgaWYgKCRmbl9zIC1lcSAncmV2ZXJ0aW5nJykgeyAkZm5fZHVlID0gJ3Jlc3VtZWQnIH0gZWxzZSB7ICRmbl9kdWUgPSBHZXQtQ2hhbmdlRHVlICRmbl9lIH0KICAgICAgICBpZiAoJGZuX2R1ZSAtZXEgJycpIHsgcmV0dXJuICdzdGF5JyB9CiAgICAgICAgV2FpdC1DaGFuZ2VTZXJ2aWNlcyBAKEdldC1Qcm9wICRmbl9yICd3YWl0U2VydmljZXMnKSAzMDAKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdyZXZlcnRpbmcnCiAgICAgICAgU2V0LVByb3AgJGZuX3IgJ2R1ZUJ5JyAkZm5fZHVlCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgJGZuX3JlcyA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX3JlcyA9IFJlc3RvcmUtQ2hhbmdlU3RhdGUgJGZuX2UgfSBjYXRjaCB7ICRmbl9yZXMgPSBbcHNjdXN0b21vYmplY3RdQHsgb2sgPSAkZmFsc2U7IGVycm9ycyA9IEAoW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSkgfSB9CiAgICAgICAgJGZuX2dvb2QgPSAoJG51bGwgLW5lICRmbl9yZXMgLWFuZCBbYm9vbF0oR2V0LVByb3AgJGZuX3JlcyAnb2snKSkKICAgICAgICAkZm5fZXJycyA9IEAoKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3JlcykgeyAkZm5fZXJycyA9IEAoR2V0LVByb3AgJGZuX3JlcyAnZXJyb3JzJykgfQogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9lICdyZXZlcnQnCiAgICAgICAgaWYgKCRmbl9nb29kKSB7IFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydGVkJyB9IGVsc2UgeyBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdyZXZlcnRfZmFpbGVkJyB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBTZXQtUHJvcCAkZm5fciAncmVzdWx0JyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX2dvb2Q7IGVycm9ycyA9ICRmbl9lcnJzOyBhdCA9IChHZXQtTm93VGV4dCkgfSkKICAgICAgICBpZiAoLW5vdCAkZm5fZ29vZCkgeyBTZXQtUHJvcCAkZm5fZSAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICdyZXZlcnRfZmFpbGVkJzsgbWVzc2FnZSA9ICdUaGUgY2hhbmdlIGNvdWxkIG5vdCBiZSBwdXQgYmFjayBjb21wbGV0ZWx5LicgfSkgfQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgIENsZWFyLUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgIHJldHVybiAnZmluaXNoZWQnCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KIyBUaGUgd2hvbGUgcnVuOiBsb29rLCBhbmQgd2hpbGUgdGhlIGNoYW5nZSBpcyBhcm1lZCBhbmQgbm90IGR1ZSwgbG9vayBhZ2FpbiBldmVyeSA1IHNlY29uZHMgb24gdGhlIGNvbXB1dGVyJ3Mgb3duIGNsb2Nrcy4gQSBkdWUKIyBjaGFuZ2UgaXMgcHV0IGJhY2s7IHRoZSB0YXNrIGlzIHRoZW4gcmVtb3ZlZCAodGhlIGxhc3QgdGhpbmcsIHNpbmNlIGl0IG1heSBlbmQgdGhpcyBwcm9jZXNzKS4KZnVuY3Rpb24gSW52b2tlLUNoYW5nZVJ1bm5lcihbc3RyaW5nXSRmbl9PcElkKSB7CiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fd2hhdCA9IEludm9rZS1DaGFuZ2VTdGVwICRmbl9PcElkCiAgICAgICAgaWYgKCRmbl93aGF0IC1lcSAnZmluaXNoZWQnKSB7CiAgICAgICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICRmYWxzZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl93aGF0IC1lcSAnZG9uZScpIHsgcmV0dXJuIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyA1CiAgICB9Cn0KCiMgQSBCSVRTIGpvYiBieSBpdHMgSUQsIGFjcm9zcyBldmVyeSB1c2VyIGFuZCBzZXNzaW9uICh0aGUgcnVubmVyIGlzIFNZU1RFTSwgYW5kIGEgcmVzdW1lIG1heSBjb21lIGZyb20gYW5vdGhlciBzZXNzaW9uKS4gR2V0LUJpdHNUcmFuc2ZlciBjYW5ub3QgdGFrZSAtSm9iSWQKIyB3aXRoIC1BbGxVc2VycyBvbiBXaW5kb3dzIFBvd2VyU2hlbGwgNS4xICh0aGUgcGFyYW1ldGVyIHNldCBjYW5ub3QgYmUgcmVzb2x2ZWQpLCBzbyB0aGUgbGlzdCBpcyBmaWx0ZXJlZDsgbm90IGZvdW5kIGlzICRudWxsLCBuZXZlciBhbiBlcnJvci4KZnVuY3Rpb24gR2V0LUJpdHNKb2JCeUlkKCRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoW3N0cmluZ10kZm5fSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2hpdCA9IEAoR2V0LUJpdHNUcmFuc2ZlciAtQWxsVXNlcnMgLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5Kb2JJZCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9oaXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5faGl0WzBdCn0KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRmbl9vaywgJGZuX2RhdGEsICRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgJGZuX3IgPSBbb3JkZXJlZF1AeyBvayA9ICRmbl9vazsgdmVyc2lvbiA9ICR2ZXJzaW9uOyBkYXRhID0gJGZuX2RhdGE7IGVycm9yID0gJG51bGwgfQogICAgaWYgKC1ub3QgJGZuX29rKSB7ICRmbl9yLmVycm9yID0gW29yZGVyZWRdQHsgY29kZSA9ICRmbl9jb2RlOyBtZXNzYWdlID0gJGZuX21lc3NhZ2UgfSB9CiAgICBbQ29uc29sZV06Ok91dC5Xcml0ZUxpbmUoJ0VBU1lSTU0tV0lOTU9ELVJFU1VMVC1WMSAnICsgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fciAtQ29tcHJlc3MgLURlcHRoIDgpKQp9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgIFdyaXRlLVJlc3VsdCAkZmFsc2UgJG51bGwgJGZuX2NvZGUgJGZuX21lc3NhZ2UKICAgIGV4aXQgMAp9CmZ1bmN0aW9uIFRlc3QtUGFyYW0oJGZuX25hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lICRwLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKQp9CmZ1bmN0aW9uIEdldC1UZXh0KCRmbl9vLCAkZm5fbmFtZSkgewogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fbyAkZm5fbmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIFtzdHJpbmddJGZuX3YKfQpmdW5jdGlvbiBHZXQtVXRjVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX3YpLlRvVW5pdmVyc2FsVGltZSgpLlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzWicpCn0KIyBBbiBlbnVtJ3MgbmFtZSBhcyBzbmFrZV9jYXNlIHRleHQgKCJSdW5uaW5nQ3JpdGljYWwiIGlzICJydW5uaW5nX2NyaXRpY2FsIikuIFN0YXRlcywgaGVhbHRoIGFuZCBzdGF0dXNlcyBhcmUgcmVhZCBhcyBlbnVtcyBhbmQKIyBuZXZlciBhcyB0aGUgd29yZHMgYSBjbWRsZXQgcHJpbnRzLCB3aGljaCBhIGxhbmd1YWdlIHBhY2sgdHJhbnNsYXRlcyAoQURSLTAwOTkgc2VjdGlvbiA1LjEpLgpmdW5jdGlvbiBDb252ZXJ0VG8tRW51bVRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3JlZ2V4XTo6UmVwbGFjZSgkZm5fdi5Ub1N0cmluZygpLCAnKD88PVthLXowLTldKSg/PVtBLVpdKScsICdfJykpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1HdWlkVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbc3RyaW5nXSRmbl92KS5Ub0xvd2VySW52YXJpYW50KCkKfQojIEEgTUFDIGFzIGFhOmJiOmNjOmRkOmVlOmZmLCBvciAnJyBmb3IgYW4gdW5hc3NpZ25lZCBvbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1NYWNUZXh0KCRmbl92KSB7CiAgICAkZm5fcyA9IChbc3RyaW5nXSRmbl92KS5SZXBsYWNlKCctJywgJycpLlJlcGxhY2UoJzonLCAnJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX3MuTGVuZ3RoIC1uZSAxMiAtb3IgJGZuX3MgLWVxICcwMDAwMDAwMDAwMDAnKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKCRmbl9zIC1yZXBsYWNlICcoLi4pKD8hJCknLCAnJDE6JykKfQojIENvbXBhY3QgSlNPTiBvZiBhIHZhbHVlIGFzIHRleHQsIGF0IG1vc3QgMyw5MDAgY2hhcmFjdGVycywgZm9yIGEgcmVzdWx0J3Mgb2xkIGFuZCBuZXcgdmFsdWVzICh0aGUgYXVkaXQgY29waWVzIG9ubHkgdGV4dCkuCmZ1bmN0aW9uIENvbnZlcnRUby1BdWRpdFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl90ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl92IC1Db21wcmVzcyAtRGVwdGggNgogICAgaWYgKCRmbl90Lkxlbmd0aCAtZ3QgMzkwMCkgeyAkZm5fdCA9ICRmbl90LlN1YnN0cmluZygwLCAzODk3KSArICcuLi4nIH0KICAgIHJldHVybiAkZm5fdAp9CgojIEEgQ0lNIG1ldGhvZCdzIHJldHVybiBjb2RlOiAwIGlzIGRvbmUsIDQwOTYgc3RhcnRlZCBhIGpvYi4gVGhlIG90aGVycyBhcmUgSHlwZXItVidzIG93biwgbWFwcGVkIGJ5IG51bWJlciwgbmV2ZXIgYnkgdGV4dC4KZnVuY3Rpb24gU3RvcC1Gb3JDaW1Db2RlKFtpbnRdJGZuX0NvZGUpIHsKICAgIHN3aXRjaCAoJGZuX0NvZGUpIHsKICAgICAgICAzMjc2OCB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlcG9ydGVkIHRoYXQgdGhlIG9wZXJhdGlvbiBmYWlsZWQuJyB9CiAgICAgICAgMzI3NjkgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgICAgIDMyNzcwIHsgU3RvcC1XaXRoICdub3Rfc3VwcG9ydGVkJyAnVGhpcyBIeXBlci1WIHZlcnNpb24gZG9lcyBub3Qgc3VwcG9ydCB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzczIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVmdXNlZCBhIHBhcmFtZXRlciBvZiB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc0IHsgU3RvcC1XaXRoICd2bV9idXN5JyAnVGhlIG9iamVjdCBpcyBpbiB1c2UgYnkgYW5vdGhlciBIeXBlci1WIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9CiAgICAgICAgMzI3NzggeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9tZW1vcnknICdUaGUgaG9zdCBkb2VzIG5vdCBoYXZlIGVub3VnaCBtZW1vcnkgZm9yIHRoaXMuJyB9CiAgICAgICAgMzI3NzkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ0h5cGVyLVYgY291bGQgbm90IGZpbmQgdGhlIGZpbGUuJyB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ0h5cGVyLVYgcmV0dXJuZWQgY29kZSAnICsgW3N0cmluZ10kZm5fQ29kZSArICcuJykKfQojIEEgY2F1Z2h0IGVycm9yLCBtYXBwZWQgYnkgdGhlIGV4Y2VwdGlvbidzIHR5cGUsIGl0cyBlcnJvciBjYXRlZ29yeSAoYW4gZW51bSkgYW5kLCB3aGVyZSBpdCBjYXJyaWVzIG9uZSwgSHlwZXItVidzIG51bWVyaWMKIyBjb2RlLiBUaGUgbWVzc2FnZSBpcyBjb3BpZWQgYXMgZGlzcGxheSB0ZXh0IG9ubHkgYW5kIGlzIG5ldmVyIHJlYWQgdG8gZGVjaWRlIGFueXRoaW5nLgpmdW5jdGlvbiBTdG9wLUZvckh5cGVyVkVycm9yKCRmbl9lcnIpIHsKICAgICRmbl9leCA9ICRmbl9lcnIuRXhjZXB0aW9uCiAgICAkZm5fdCA9ICRmbl9leC5HZXRUeXBlKCkuTmFtZQogICAgJGZuX2NhdCA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9lcnIuQ2F0ZWdvcnlJbmZvKSB7ICRmbl9jYXQgPSAkZm5fZXJyLkNhdGVnb3J5SW5mby5DYXRlZ29yeS5Ub1N0cmluZygpIH0KICAgIGlmICgkZm5fdCAtZXEgJ1VuYXV0aG9yaXplZEFjY2Vzc0V4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdQZXJtaXNzaW9uRGVuaWVkJykgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgaWYgKCRmbl90IC1lcSAnRmlsZU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX3QgLWVxICdEaXJlY3RvcnlOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdPYmplY3ROb3RGb3VuZCcpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICBpZiAoJGZuX2NhdCAtZXEgJ1Jlc291cmNlRXhpc3RzJykgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0FuIG9iamVjdCB3aXRoIHRoYXQgbmFtZSBhbHJlYWR5IGV4aXN0cy4nIH0KICAgICRmbl9jb2RlID0gR2V0LVByb3AgJGZuX2V4ICdFcnJvckNvZGUnCiAgICBpZiAoJG51bGwgLW5lICRmbl9jb2RlKSB7CiAgICAgICAgJGZuX24gPSAwCiAgICAgICAgaWYgKFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9jb2RlLCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1nZSAzMjc2OCAtYW5kICRmbl9uIC1sZSAzMjc3OSkgeyBTdG9wLUZvckNpbUNvZGUgJGZuX24gfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgYWN0aW9uIGZhaWxlZDogJyArICRmbl90ICsgJzogJyArICRmbl9leC5NZXNzYWdlKQp9CgojIFRoZSBmaXJzdCBsaW5lIG9mIGV2ZXJ5IEh5cGVyLVYgc2NyaXB0IGV4Y2VwdCBzdGF0dXMgYW5kIHRvb2xzX2luc3RhbGw6IHJlZnVzZXMsIGluIHRoaXMgb3JkZXIsIGFuIE9TIG9sZGVyIHRoYW4gU2VydmVyIDIwMTYsCiMgbWlzc2luZyBQb3dlclNoZWxsIHRvb2xzIGFuZCBhIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgdGhhdCBkb2VzIG5vdCBydW4uCmZ1bmN0aW9uIEltcG9ydC1IeXBlclYgewogICAgJGZuX2J1aWxkID0gW2ludF0oR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfT3BlcmF0aW5nU3lzdGVtKS5CdWlsZE51bWJlcgogICAgaWYgKCRmbl9idWlsZCAtbHQgMTQzOTMpIHsgU3RvcC1XaXRoICdvc191bnN1cHBvcnRlZCcgJ0h5cGVyLVYgbWFuYWdlbWVudCBuZWVkcyBXaW5kb3dzIFNlcnZlciAyMDE2IG9yIGxhdGVyLicgfQogICAgaWYgKC1ub3QgKEdldC1Nb2R1bGUgLUxpc3RBdmFpbGFibGUgLU5hbWUgSHlwZXItVikpIHsKICAgICAgICBTdG9wLVdpdGggJ21vZHVsZV9taXNzaW5nJyAnVGhlIEh5cGVyLVYgUG93ZXJTaGVsbCB0b29scyBhcmUgbm90IGluc3RhbGxlZCBvbiB0aGlzIGNvbXB1dGVyLicKICAgIH0KICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSB2bW1zIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgU3RvcC1XaXRoICdoeXBlcnZfbm90X3J1bm5pbmcnICdUaGUgSHlwZXItViBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIGlzIG5vdCBydW5uaW5nLicgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSBIeXBlci1WIC1FcnJvckFjdGlvbiBTdG9wCn0KCiMgT2JqZWN0cyBhcmUgZm91bmQgYnkgdGhlaXIgSUQsIG5ldmVyIGJ5IGEgbmFtZSBhIGNtZGxldCBjb3VsZCByZWFkIGFzIGEgd2lsZGNhcmQ6IHRoZSBJRCBpcyBwYXJzZWQgYXMgYSBHVUlELCB0aGUgY21kbGV0IGdldHMKIyAtSWQsIGFuZCBleGFjdGx5IG9uZSBvYmplY3QgbXVzdCBjb21lIGJhY2suIEEgbmFtZSBpcyBvbmx5IGV2ZXIgY29tcGFyZWQgd2l0aCAtY2VxLgpmdW5jdGlvbiBDb252ZXJ0VG8tVGFyZ2V0R3VpZChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRmbl9JZCwgW3JlZl0kZm5fZykpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2cKfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Vm0oW3N0cmluZ10kZm5fSWQsIFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkZm5fdm0gPSAkZm5fZm91bmRbMF0KICAgIGlmICgkZm5fTmFtZSAtbmUgJycgLWFuZCAtbm90IChbc3RyaW5nXSRmbl92bS5OYW1lKS5FcXVhbHMoJGZuX05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsKICAgICAgICBTdG9wLVdpdGggJ3ZtX3JlbmFtZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIGhhcyBiZWVuIHJlbmFtZWQuIFJlYWQgdGhlIGxpc3QgYWdhaW4uJwogICAgfQogICAgcmV0dXJuICRmbl92bQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRTd2l0Y2goW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBzd2l0Y2ggd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Q2hlY2twb2ludChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNoZWNrcG9pbnQgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQojIEFuIGFkYXB0ZXIgb3IgYW4gaW50ZWdyYXRpb24gc2VydmljZSBvZiBvbmUgVk06IG1hdGNoZWQgd2l0aCAtZXEgb24gaXRzIElELCBvciBvbiB0aGUgR1VJRCBhdCB0aGUgZW5kIG9mIGl0cyBJRC4KZnVuY3Rpb24gR2V0LVRhcmdldEFkYXB0ZXIoJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG5ldHdvcmsgYWRhcHRlciB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRJbnRlZ3JhdGlvbigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGludGVncmF0aW9uIHNlcnZpY2Ugd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQoKIyBXaGF0IHRoZSBzZXJ2ZXIgYWxzbyBjaGVja3Mgb24gaXRzIGxhc3QgcmVhZCBvZiB0aGUgaG9zdDogYSBjaGFuZ2UgdG8gYSBjbHVzdGVyZWQgb3Igc2hpZWxkZWQgVk0gaXMgcmVmdXNlZCBoZXJlIHRvby4KIyBUaGUgY2hlY2twb2ludCB0aGUgbWFjaGluZSBpcyBhdCBub3cgKCJOb3ciOiB0aGUgcGFyZW50IG9mIGl0cyByZWFsaXplZCBzZXR0aW5ncyksIGFzIGEgR1VJRCB0ZXh0LCBvciAnJyBmb3Igbm9uZS4gTmV2ZXIgcmVhZCBpdCBmcm9tCiMgR2V0LVZNJ3MgUGFyZW50Q2hlY2twb2ludElkOiB0aGF0IGNhbiBzdGF5IGF0IHRoZSBvbGQgdmFsdWUgZm9yIGEgbG9uZyB0aW1lIGFmdGVyIGEgY2hlY2twb2ludCB3YXMgYXBwbGllZCAoc2VlbiAxNSBzZWNvbmRzIGFuZCBtb3JlLAojIHVudGlsIHNvbWV0aGluZyBsaXN0cyB0aGUgY2hlY2twb2ludHMpLCB3aGVyZSB0aGUgc2V0dGluZ3Mgb2JqZWN0IHNob3dzIHRoZSBuZXcgb25lIGF0IG9uY2UuCmZ1bmN0aW9uIEdldC1WbU5vd0NoZWNrcG9pbnQoJGZuX1ZtKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fZm91bmQgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLkNvbmZpZ3VyYXRpb25JRCAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxIC1vciAkbnVsbCAtZXEgJGZuX2ZvdW5kWzBdLlBhcmVudCkgeyByZXR1cm4gJycgfQogICAgJGZuX3BhcmVudFJlZiA9ICRmbl9mb3VuZFswXS5QYXJlbnQKICAgICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmCiAgICBpZiAoJGZuX3BhcmVudFJlZiAtaXMgW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLkNpbUluc3RhbmNlXSkgeyAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZi5JbnN0YW5jZUlEIH0KICAgICRmbl9pZE1hdGNoID0gW3JlZ2V4XTo6TWF0Y2goJGZuX3BhcmVudFRleHQsICdNaWNyb3NvZnQ6KFswLTlBLUZhLWZdezh9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezEyfSknKQogICAgaWYgKC1ub3QgJGZuX2lkTWF0Y2guU3VjY2VzcykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2lkTWF0Y2guR3JvdXBzWzFdLlZhbHVlKQp9CmZ1bmN0aW9uIFRlc3QtVm1TaGllbGRlZCgkZm5fVm0pIHsKICAgIHRyeSB7IHJldHVybiAoKEh5cGVyLVZcR2V0LVZNU2VjdXJpdHkgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU3RvcCkuU2hpZWxkZWQgLWVxICR0cnVlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtQ2hhbmdlYWJsZSgkZm5fVm0pIHsKICAgIGlmICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKSB7IFN0b3AtV2l0aCAnY2x1c3RlcmVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgY2x1c3RlcmVkLiBNYW5hZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLicgfQogICAgaWYgKFRlc3QtVm1TaGllbGRlZCAkZm5fVm0pIHsgU3RvcC1XaXRoICdzaGllbGRlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIHNoaWVsZGVkOyBFYXN5Uk1NIGRvZXMgbm90IGNoYW5nZSBpdC4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmdbXV0kZm5fQWxsb3dlZCkgewogICAgaWYgKCRmbl9BbGxvd2VkIC1ub3Rjb250YWlucyAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkpIHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1PZmYoJGZuX1ZtKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpIC1uZSAnb2ZmJykgeyBTdG9wLVdpdGggJ3ZtX211c3RfYmVfb2ZmJyAnVHVybiB0aGUgdmlydHVhbCBtYWNoaW5lIG9mZiBmaXJzdDsgSHlwZXItViBkb2VzIG5vdCBhbGxvdyB0aGlzIGNoYW5nZSB3aGlsZSBpdCBydW5zLicgfQp9CiMgVk1NUyBtYXkgYmUgbWVyZ2luZywgZXhwb3J0aW5nIG9yIHNuYXBzaG90dGluZzogaXRzIHNlY29uZGFyeSBvcGVyYXRpb25hbCBzdGF0dXMgKGFuIGVudW0pIHNheXMgc28sIEVhc3lSTU0ncyBvd24gcnVuIHRhYmxlIGRvZXMgbm90LgpmdW5jdGlvbiBUZXN0LVZtQnVzeSgkZm5fVm0pIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1ZtLlNlY29uZGFyeU9wZXJhdGlvbmFsU3RhdHVzKSkgewogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3MgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnTm9uZScgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnT2snKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQXNzZXJ0LVZtTm90QnVzeSgkZm5fVm0pIHsKICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fVm0pIHsgU3RvcC1XaXRoICd2bV9idXN5JyAnSHlwZXItViBpcyBzdGlsbCB3b3JraW5nIG9uIHRoaXMgdmlydHVhbCBtYWNoaW5lLiBGb2xsb3cgaXQgaW4gVGFza3MuJyB9Cn0KIyBBIFZNIHRoYXQgY3JlYXRpb24gbGVmdCBoYWxmLW1hZGUgY2FycmllcyB0aGUgbWFya2VyIGluIGl0cyBub3RlcyB1bnRpbCB0aGUgbGFzdCBzdGVwLgpmdW5jdGlvbiBUZXN0LVZtSW5jb21wbGV0ZSgkZm5fVm0pIHsKICAgIHJldHVybiAoW3N0cmluZ10kZm5fVm0uTm90ZXMpLlN0YXJ0c1dpdGgoJ0Vhc3lSTU06Y3JlYXRpbmc6JywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKQp9CiMgV2FpdHMgYXQgbW9zdCB0aGlzIG1hbnkgc2Vjb25kcyAoNjAgYXQgbW9zdCkgZm9yIGEgc3RhdGU7IHJldHVybnMgdGhlIFZNIGFzIGl0IGlzIHRoZW4uCmZ1bmN0aW9uIFdhaXQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmddJGZuX1dhbnQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgIGlmICgkZm5fU2Vjb25kcyAtZ3QgNjApIHsgJGZuX1NlY29uZHMgPSA2MCB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9jdXIgPSAkZm5fVm0KICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9jdXIgPSBIeXBlci1WXEdldC1WTSAtSWQgJGZuX1ZtLklkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX2N1ci5TdGF0ZSkgLWVxICRmbl9XYW50IC1vciBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZuX2N1ciB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KfQoKIyBBIENJTSBtZXRob2QgdGhhdCBzdGFydHMgYSBWTU1TIGpvYjogdGhlIHJldHVybiB2YWx1ZSAwIGlzIGRvbmUgYW5kIDQwOTYgaXMgYSBqb2IgdGhhdCBUYXNrcyBmb2xsb3dzLiBUaGUgcmVzdWx0IGlzCiMge2RvbmUsIGpvYklkfTsgYW55IG90aGVyIHZhbHVlIGlzIGEgcmVmdXNhbC4KZnVuY3Rpb24gR2V0LUpvYlJlc3VsdCgkZm5fUmVzdWx0KSB7CiAgICAkZm5fcnYgPSBbaW50XSRmbl9SZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkZm5fcnYgLWVxIDApIHsgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgam9iSWQgPSAnJyB9IH0KICAgIGlmICgkZm5fcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9ydiB9CiAgICAkZm5faWQgPSAnJwogICAgJGZuX2pvYiA9IEdldC1Qcm9wICRmbl9SZXN1bHQgJ0pvYicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2pvYikgeyAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9qb2IgJ0luc3RhbmNlSUQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICRmYWxzZTsgam9iSWQgPSAkZm5faWQgfQp9CmZ1bmN0aW9uIFN0YXJ0LVZtbXNKb2IoJGZuX1RhcmdldCwgW3N0cmluZ10kZm5fTWV0aG9kLCAkZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmbl9UYXJnZXQgLU1ldGhvZE5hbWUgJGZuX01ldGhvZCAtQXJndW1lbnRzICRmbl9Bcmd1bWVudHMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiAoR2V0LUpvYlJlc3VsdCAkZm5fcikKfQoKIyBQYXRoczogYSBmaXhlZCB2b2x1bWUsIG5vbmUgb2YgdGhlIHN5c3RlbSBmb2xkZXJzLCBubyA4LjMgc2hvcnQgbmFtZSBhbmQgbm8gcmVwYXJzZSBwb2ludCwgc28gdGhlIHBhdGggbWVhbnMgd2hhdCBpdCBzYXlzLgojIFBvd2VyU2hlbGwgNS4xIGhhcyBubyBmaW5hbC1wYXRoIGNhbGwgd2l0aG91dCBBZGQtVHlwZSwgc28gYSBzaG9ydCBuYW1lIG9yIGEgbGluayBpcyByZWZ1c2VkLCBub3QgcmVzb2x2ZWQuIFRoZSB0d28gZGVmYXVsdAojIGZvbGRlcnMgb2YgSHlwZXItViB1bmRlciBQcm9ncmFtRGF0YSBhcmUgYWxsb3dlZC4KZnVuY3Rpb24gR2V0LVBhdGhSZWFzb24oW3N0cmluZ10kZm5fUGF0aCwgW2Jvb2xdJGZuX0FsbG93U3RhZ2luZyA9ICRmYWxzZSkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtbHQgMyAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnVGhlIHBhdGggbXVzdCBzdGFydCB3aXRoIGEgZHJpdmUgbGV0dGVyLCBhcyBDOlwuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgICRmbl9mdWxsID0gJycKICAgIHRyeSB7ICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgcGF0aCBpcyBub3QgdmFsaWQuJyB9CiAgICAkZm5fZGkgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBkcml2ZSBpcyBub3QgdGhlcmUuJyB9CiAgICBpZiAoJGZuX2RpLkRyaXZlVHlwZS5Ub1N0cmluZygpIC1uZSAnRml4ZWQnKSB7IHJldHVybiAnT25seSBhIGZpeGVkIGRpc2sgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgdXNlZC4nIH0KICAgICRmbl9zZWdtZW50cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fc2VnbWVudHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgICMgQSBmb2xkZXIgdGhhdCBob2xkcyBhIHdyaXRlIGluIHByb2dyZXNzIGlzIG5ldmVyIGEgcGxhY2UgdG8gcmVhZCBmcm9tIG9yIGJ1aWxkIG9uIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpLgogICAgICAgIGlmICgtbm90ICRmbl9BbGxvd1N0YWdpbmcgLWFuZCAkZm5fc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICB9CiAgICAkZm5fZGF0YSA9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpCiAgICAkZm5fb3duID0gQCgoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xIeXBlci1WJyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXFZpcnR1YWwgSGFyZCBEaXNrcycpKQogICAgJGZuX2luT3duID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbyBpbiAkZm5fb3duKSB7IGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX28sICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9vICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyAkZm5faW5Pd24gPSAkdHJ1ZSB9IH0KICAgIGlmICgtbm90ICRmbl9pbk93bikgewogICAgICAgICRmbl9ibG9ja2VkID0gQChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdXaW5kb3dzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXNYODYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0JykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2IgaW4gJGZuX2Jsb2NrZWQpIHsKICAgICAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGJlbG9uZ3MgdG8gV2luZG93cyBvciB0byBhIHByb2dyYW0gYW5kIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ14oRWFzeVJNTXxFYXN5UGF0Y2gpJykgeyByZXR1cm4gJ0FuIEVhc3lSTU0gZm9sZGVyIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBBc3NlcnQtSG9zdFBhdGgoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1QYXRoUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQp9CgojIEZyZWUgc3BhY2UgYWZ0ZXIgYSB3cml0ZSBtdXN0IHN0YXkgYXQgb3IgYWJvdmUgdGhlIGxhcmdlciBvZiAxMCBwZXJjZW50IG9mIHRoZSB2b2x1bWUgYW5kIDIwIEdpQjogSHlwZXItViBwYXVzZXMgZXZlcnkgVk0gb24gYQojIGZ1bGwgdm9sdW1lLiAkZm5fQnl0ZXMgaXMgd2hhdCB0aGUgY2hhbmdlIHdpbGwgd3JpdGUuCiMgVGhlIHNpemUgYW5kIGZyZWUgc3BhY2Ugb2YgdGhlIHZvbHVtZSBvZiBhIHBhdGggKGEgc2VhbTogdGhlIGhhcm5lc3MgcmVwbGFjZXMgaXQgd2l0aCBhIGZpeGVkIHZvbHVtZSBzbyB0aGUgcmVzZXJ2ZSBpcyBhbHdheXMgY2hlY2tlZCkuCmZ1bmN0aW9uIEdldC1Wb2x1bWVTcGFjZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9QYXRoLlN1YnN0cmluZygwLCAxKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdG90YWwgPSBbbG9uZ10kZm5fZGkuVG90YWxTaXplOyBmcmVlID0gW2xvbmddJGZuX2RpLkF2YWlsYWJsZUZyZWVTcGFjZSB9Cn0KIyBXaGF0IHRoZSBvdGhlciBvcGVuIG9wZXJhdGlvbnMgaGF2ZSByZXNlcnZlZCBvbiB0aGUgdm9sdW1lIG9mIGEgcGF0aDogdGhlIHNlcnZlciBzZW5kcyBfcmVzZXJ2ZWQgYXMgeyI8bG93ZXItY2FzZSBkcml2ZSBsZXR0ZXI+IjogYnl0ZXN9CiMgKGNvbnRyYWN0IHNlY3Rpb24gNCk7IHRoZSBib2R5IHBhc3NlcyBpdCBpbiBhcyAkZm5fUmVzZXJ2ZWQgKEdldC1Qcm9wICRwICdfcmVzZXJ2ZWQnKSwgYmVjYXVzZSBhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHAgaXRzZWxmICh0aGUgQVNUIGNoZWNrCiMgZm9sbG93cyBhIHZhbHVlIG1hZGUgZnJvbSAkcCBieSB2YXJpYWJsZSBuYW1lIHRocm91Z2ggdGhlIHdob2xlIHNjcmlwdCkuIEEgJG51bGwsIGEgbWlzc2luZyBrZXkgb3IgYSB2YWx1ZSB0aGF0IGlzIG5vIG51bWJlciBpcyBub25lLgpmdW5jdGlvbiBHZXQtUmVzZXJ2ZWRCeXRlcyhbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVzZXJ2ZWQpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yICRudWxsIC1lcSAkZm5fUmVzZXJ2ZWQpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fUmVzZXJ2ZWQgJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fbiA9IFtsb25nXTAKICAgIGlmICgtbm90IFtsb25nXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLCBbcmVmXSRmbl9uKSAtb3IgJGZuX24gLWx0IDApIHsgcmV0dXJuIFtsb25nXTAgfQogICAgcmV0dXJuICRmbl9uCn0KZnVuY3Rpb24gR2V0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3ZvbCA9IEdldC1Wb2x1bWVTcGFjZSAkZm5fUGF0aAogICAgJGZuX3Jlc2VydmUgPSBbbG9uZ11bbWF0aF06Ok1heChbZG91YmxlXSgkZm5fdm9sLnRvdGFsIC8gMTApLCBbZG91YmxlXSgyMEdCKSkKICAgICRmbl9vdGhlciA9IEdldC1SZXNlcnZlZEJ5dGVzICRmbl9QYXRoICRmbl9SZXNlcnZlZAogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX290aGVyIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IHJlc2VydmVkQnl0ZXMgPSAkZm5fb3RoZXI7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl9zID0gR2V0LVNwYWNlUmVzZXJ2ZSAkZm5fUGF0aCAkZm5fQnl0ZXMgJGZuX1Jlc2VydmVkCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIGF3YWl0ID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXdhaXQnKSAtZXEgJHRydWUpCiAgICAgICAgb25GYWlsID0gJGZuX29uRmFpbAogICAgICAgIHJvbGxiYWNrID0gJGZuX3JvbGxiYWNrCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIGpvYktpbmQgPSAkbnVsbAogICAgICAgIHN0YXJ0aW5nQXQgPSAkbnVsbAogICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICBwcm9ncmVzcyA9ICRudWxsCiAgICAgICAgam9iID0gJG51bGwKICAgICAgICB3b3JrID0gJG51bGwKICAgICAgICBhdHRlbXB0ID0gMQogICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICBvdXRwdXRzID0gQCgpCiAgICB9Cn0KIyBDcmVhdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSBmb3Igb25lIG9wZXJhdGlvbiwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguIHtjcmVhdGVkLCBlbnRyeX06IGNyZWF0ZWQgaXMgZmFsc2Ugd2hlbiB0aGUKIyBvcGVyYXRpb24gSUQgaXMgYWxyZWFkeSB0aGVyZSAoYW4gZW50cnkgb3IgYSB0b21ic3RvbmUpLCBhbmQgbm90aGluZyBpcyBjaGFuZ2VkIHRoZW4uICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2YKIyB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja307ICRmbl9MaW1pdHMgaXMgdGhlIHNlcnZlcidzIF9ob2xkICh7c3RhbGxlZExpbWl0U2Vjb25kcywgY2VpbGluZ1NlY29uZHN9KSBvciAkbnVsbC4KZnVuY3Rpb24gTmV3LU9wSm91cm5hbChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TdGVwc1NoYSwgW3N0cmluZ10kZm5fUnVuU2hhLCAkZm5fTGltaXRzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCkgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgaWYgKChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkpIC1vciAoVGVzdC1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRmbl9PcElkKSkpIHsKICAgICAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJGZhbHNlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgICAgICB9CiAgICAgICAgJGZuX2hvbGQgPSBOZXctSG9zdEhvbGRPYmplY3QgJGZuX0tpbmQgJGZuX1ZtTmFtZSAkZm5fTGltaXRzCiAgICAgICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKICAgICAgICAkZm5fbGlzdCA9IEAoKQogICAgICAgICRmbl9pID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX1N0ZXBzKSkgeyAkZm5fbGlzdCArPSAoTmV3LU9wU3RlcE9iamVjdCAkZm5faSAkZm5fZCk7ICRmbl9pKysgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9lID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBydW5uZXJKb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHZtSWQgPSAkKGlmICgkZm5fVm1JZCAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtSWQgfSkKICAgICAgICAgICAgdm1OYW1lID0gJChpZiAoJGZuX1ZtTmFtZSAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtTmFtZSB9KQogICAgICAgICAgICBob3N0TmFtZSA9IFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lCiAgICAgICAgICAgIHBhcnRzID0gQCgkZm5fUGFydHMpCiAgICAgICAgICAgIHBhcmFtcyA9ICRmbl9QYXJhbXMKICAgICAgICAgICAgc3RhdGUgPSAnc3RhcnRpbmcnCiAgICAgICAgICAgIGRpcmVjdGlvbiA9ICdmb3J3YXJkJwogICAgICAgICAgICBzYWZlU3RhdGUgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICgkZm5fS2luZCArICcuc3RhcnQnKTsgdGV4dCA9ICRmbl9TYWZlVGV4dCB9CiAgICAgICAgICAgIGVwb2NoID0gMQogICAgICAgICAgICByZXZpc2lvbiA9IDAKICAgICAgICAgICAgYm9vdFRpbWUgPSAkbnVsbAogICAgICAgICAgICBzdGVwc1NoYSA9ICRmbl9TdGVwc1NoYQogICAgICAgICAgICBodnJ1blNoYSA9ICRmbl9SdW5TaGEKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBhY2tBdCA9ICRudWxsCiAgICAgICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHVwZGF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5faG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICAgICAgc3RlcHMgPSBAKCRmbl9saXN0KQogICAgICAgICAgICBvdXRwdXRzID0gQCgpCiAgICAgICAgICAgIGNsb3NlZEJ5ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICBydW5uZXIgPSAkbnVsbAogICAgICAgIH0KICAgICAgICBOZXctT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fZQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICR0cnVlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KfQojIENoYW5nZXMgZmllbGRzIG9mIG9uZSBzdGVwIChhIGhhc2h0YWJsZSBvZiBuYW1lIGFuZCB2YWx1ZSkuIEEgY2hhbmdlIG9mIHBlcmNlbnQsIHByb2dyZXNzIG9yIHN0YXRlIGlzIHByb2dyZXNzOiB0aGUgZW50cnkncyBsYXN0CiMgcHJvZ3Jlc3MgdGltZSBtb3ZlcywgYW5kIHRoZSBjYWxsZXIgdGhlbiBtb3ZlcyB0aGUgaG9sZCdzIChTYXZlLU9wRW50cnkgZG9lcyBib3RoKS4KZnVuY3Rpb24gU2V0LU9wU3RlcCgkZm5fRSwgW2ludF0kZm5fSW5kZXgsICRmbl9GaWVsZHMpIHsKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX0luZGV4XQogICAgJGZuX3Byb2dyZXNzID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX2sKICAgICAgICAjIEEgam9iJ3Mgb3duIHBlcmNlbnRhZ2UgY2FuIGZhbGwgYmV0d2VlbiB0d28gcmVhZHMgKDIwLCA3NiwgNDAgd2FzIHNlZW4gb24gYSBzYXZlKTsgYSBzdGVwJ3MgbmV2ZXIgZG9lcyB3aGlsZSBpdCBydW5zLiBBIGNoYW5nZQogICAgICAgICMgdGhhdCBhbHNvIHNldHMgdGhlIHN0ZXAncyBzdGF0ZSAoYSBzdGFydCwgYSByZXN0YXJ0IG9mIHRoZSBzdGVwKSBtYXkgc2V0IGFueSB2YWx1ZS4KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtYW5kIEAoJGZuX0ZpZWxkcy5LZXlzKSAtbm90Y29udGFpbnMgJ3N0YXRlJykgewogICAgICAgICAgICAkZm5fb2xkID0gR2V0LVByb3AgJGZuX3MgJ3BlcmNlbnQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCAtYW5kIFtpbnRdJGZuX0ZpZWxkc1skZm5fa10gLWx0IFtpbnRdJGZuX29sZCkgeyBjb250aW51ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1vciAkZm5fbmFtZSAtZXEgJ3Byb2dyZXNzJyAtb3IgJGZuX25hbWUgLWVxICdzdGF0ZScpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKEdldC1Qcm9wICRmbl9zICRmbl9uYW1lKSAtQ29tcHJlc3MgLURlcHRoIDQpIC1uZSAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9GaWVsZHNbJGZuX2tdIC1Db21wcmVzcyAtRGVwdGggNCkpIHsgJGZuX3Byb2dyZXNzID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSAkZm5fRmllbGRzWyRmbl9rXQogICAgfQogICAgaWYgKCRmbl9wcm9ncmVzcykgeyBTZXQtUHJvcCAkZm5fRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkgfQogICAgcmV0dXJuICRmbl9wcm9ncmVzcwp9CiMgQW4gb3V0cHV0IGlzIHdyaXR0ZW4gYmVmb3JlIHRoZSBzdGVwIHRoYXQgbWFrZXMgaXQgcnVucyAoc3RhdGUgcGxhbm5lZCkgYW5kIHNldCB0byBleGlzdHMgb25jZSB0aGUgZWZmZWN0IGlzIHNlZW4uCmZ1bmN0aW9uIEFkZC1PcE91dHB1dCgkZm5fRSwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVmFsdWUsIFtpbnRdJGZuX1N0ZXAsIFtib29sXSRmbl9DYW5kaWRhdGUsICRmbl9TaXplKSB7CiAgICAkZm5faW5kZXggPSBAKCRmbl9FLm91dHB1dHMpLkNvdW50CiAgICAkZm5fbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBpbmRleCA9ICRmbl9pbmRleDsga2luZCA9ICRmbl9LaW5kOyB2YWx1ZSA9ICRmbl9WYWx1ZTsgc3RlcCA9ICRmbl9TdGVwOyBzdGF0ZSA9ICdwbGFubmVkJzsgbGVmdG92ZXJDYW5kaWRhdGUgPSAkZm5fQ2FuZGlkYXRlOyBzaXplID0gJGZuX1NpemUgfQogICAgU2V0LVByb3AgJGZuX0UgJ291dHB1dHMnIEAoQCgkZm5fRS5vdXRwdXRzKSArICRmbl9vKQogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fU3RlcF0KICAgIFNldC1Qcm9wICRmbl9zICdvdXRwdXRzJyBAKEAoJGZuX3Mub3V0cHV0cykgKyAkZm5faW5kZXgpCiAgICByZXR1cm4gJGZuX2luZGV4Cn0KIyBXcml0ZXMgdGhlIGVudHJ5IHVuZGVyIHRoZSBtdXRleCBhbmQsIHdoZW4gcHJvZ3Jlc3Mgd2FzIG1hZGUsIG1vdmVzIHRoZSBob2xkJ3MgcHJvZ3Jlc3MgdGltZSB0byB0aGUgZW50cnkncy4gUmV0dXJucyB0aGUgZW50cnkuCmZ1bmN0aW9uIFNhdmUtT3BFbnRyeSgkZm5fRSwgW2Jvb2xdJGZuX1Byb2dyZXNzKSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX0UKICAgICAgICBpZiAoJGZuX1Byb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJGZuX0Uub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRmbl9FLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl9FCn0KZnVuY3Rpb24gTmV3LU9wVG9tYnN0b25lKCRmbl9FKSB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgICAgIGtpbmQgPSBbc3RyaW5nXSRmbl9FLmtpbmQKICAgICAgICBhY3Rpb24gPSBbc3RyaW5nXSRmbl9FLmFjdGlvbgogICAgICAgIHZtSWQgPSAkZm5fRS52bUlkCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXSRmbl9FLnN0YXRlCiAgICAgICAgZW5kZWRBdCA9ICRmbl9FLmVuZGVkQXQKICAgICAgICBlcG9jaCA9IFtpbnRdJGZuX0UuZXBvY2gKICAgICAgICB0b21ic3RvbmVkQXQgPSAoR2V0LU5vd1RleHQpCiAgICB9Cn0KCiMgLS0tLSBpcyBhIHJlc3RhcnQgb3Igc2h1dGRvd24gY291bnRpbmcgZG93biBvbiB0aGlzIGNvbXB1dGVyIChldmVudCAxMDc0IHNpbmNlIHRoZSBsYXN0IGJvb3QpIC0tLS0KZnVuY3Rpb24gVGVzdC1SZXN0YXJ0UGVuZGluZyB7CiAgICB0cnkgewogICAgICAgICRmbl9ib290ID0gR2V0LUhvc3RCb290VGltZQogICAgICAgICRmbl9ldiA9IEAoR2V0LVdpbkV2ZW50IC1GaWx0ZXJIYXNodGFibGUgQHsgTG9nTmFtZSA9ICdTeXN0ZW0nOyBJZCA9IDEwNzQ7IFN0YXJ0VGltZSA9ICRmbl9ib290IH0gLU1heEV2ZW50cyAxIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgICAgIGlmICgkZm5fZXYuQ291bnQgLWVxIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgIyBXaW5kb3dzIGtlZXBzIG5vIGFib3J0IGV2ZW50IHRoYXQgaXMga25vd24gYnkgbnVtYmVyIGhlcmUsIHNvIGEgcmVxdWVzdCBvZiB0aGUgbGFzdCAxMCBtaW51dGVzIGNvdW50cyBhcyBjb3VudGluZyBkb3duLgogICAgICAgIHJldHVybiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9ldlswXS5UaW1lQ3JlYXRlZC5Ub1VuaXZlcnNhbFRpbWUoKSkuVG90YWxNaW51dGVzIC1sdCAxMCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQoKIyAtLS0tIGpvYnM6IGV2ZXJ5IFZNTVMgam9iIGNsYXNzIGlzIHJlYWQgdGhyb3VnaCBDSU1fQ29uY3JldGVKb2IgKE1zdm1fQ29uY3JldGVKb2IsIE1zdm1fU3RvcmFnZUpvYiwgTXN2bV9NaWdyYXRpb25Kb2IgYW5kIHRoZSByZXN0KSAtLS0tCmZ1bmN0aW9uIENvbnZlcnRUby1Kb2JTdGF0ZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMiB7IHJldHVybiAnbmV3JyB9CiAgICAgICAgMyB7IHJldHVybiAnc3RhcnRpbmcnIH0KICAgICAgICA0IHsgcmV0dXJuICdydW5uaW5nJyB9CiAgICAgICAgNSB7IHJldHVybiAnc3VzcGVuZGVkJyB9CiAgICAgICAgNiB7IHJldHVybiAnc2h1dHRpbmdfZG93bicgfQogICAgICAgIDcgeyByZXR1cm4gJ2NvbXBsZXRlZCcgfQogICAgICAgIDggeyByZXR1cm4gJ3Rlcm1pbmF0ZWQnIH0KICAgICAgICA5IHsgcmV0dXJuICdraWxsZWQnIH0KICAgICAgICAxMCB7IHJldHVybiAnZXhjZXB0aW9uJyB9CiAgICAgICAgMTEgeyByZXR1cm4gJ3NlcnZpY2UnIH0KICAgIH0KICAgIHJldHVybiAndW5rbm93bicKfQojIFdpbmRvd3MgcmVtb3ZlcyBhIGZpbmlzaGVkIGpvYiBhYm91dCBmaXZlIG1pbnV0ZXMgYWZ0ZXIgaXQgZW5kcyAoVGltZUJlZm9yZVJlbW92YWwgaXMgMDA6MDU6MDAgb24gZXZlcnkgam9iIHNlZW4pLCBzbyB0aGUgaG91cgojIGtlcHQgaGVyZSBpcyBvbmx5IGEgY2VpbGluZzogbm90aGluZyBvbGRlciB0aGFuIHRoYXQgaXMgZXZlciB0aGVyZS4gQSBmaW5pc2hlZCBvcGVyYXRpb24ncyBqb2JzIGFyZSBpbiBpdHMgam91cm5hbCByZWNvcmQuCmZ1bmN0aW9uIEdldC1Kb2JSb3dzIHsKICAgICRmbl9jdXRvZmYgPSAoR2V0LURhdGUpLkFkZEhvdXJzKC0xKQogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fc3RhdGUgPSBDb252ZXJ0VG8tSm9iU3RhdGUgKFtpbnRdJGZuX2ouSm9iU3RhdGUpCiAgICAgICAgJGZuX2NoYW5nZWQgPSAkZm5fai5UaW1lT2ZMYXN0U3RhdGVDaGFuZ2UKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9jaGFuZ2VkKSB7ICRmbl9jaGFuZ2VkID0gJGZuX2ouU3RhcnRUaW1lIH0KICAgICAgICAkZm5fZW5kZWQgPSAoJGZuX3N0YXRlIC1uZSAnbmV3JyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N0YXJ0aW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3J1bm5pbmcnIC1hbmQgJGZuX3N0YXRlIC1uZSAnc3VzcGVuZGVkJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3NodXR0aW5nX2Rvd24nKQogICAgICAgIGlmICgkZm5fZW5kZWQgLWFuZCAoJG51bGwgLWVxICRmbl9jaGFuZ2VkIC1vciAoW2RhdGV0aW1lXSRmbl9jaGFuZ2VkKSAtbHQgJGZuX2N1dG9mZikpIHsgY29udGludWUgfQogICAgICAgICRmbl92bUlkID0gJycKICAgICAgICAkZm5fdm1OYW1lID0gJycKICAgICAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9qIC1Bc3NvY2lhdGlvbiBNc3ZtX0FmZmVjdGVkSm9iRWxlbWVudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nIC1hbmQgW2d1aWRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9hLk5hbWUsIFtyZWZdJGZuX2cpKSB7CiAgICAgICAgICAgICAgICAkZm5fdm1JZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAgICAgICAgICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9hLkVsZW1lbnROYW1lCiAgICAgICAgICAgICAgICBicmVhawogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRmbl9zdGFydGVkID0gJGZuX2ouU3RhcnRUaW1lCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCkgeyAkZm5fc3RhcnRlZCA9ICRmbl9qLlRpbWVTdWJtaXR0ZWQgfQogICAgICAgICRmbl9yb3dzICs9IFtvcmRlcmVkXUB7CiAgICAgICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgaW5zdGFuY2VJZCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICAgICB0eXBlID0gW3N0cmluZ10kZm5fai5FbGVtZW50TmFtZQogICAgICAgICAgICB0eXBlQ29kZSA9IFtpbnRdJGZuX2ouSm9iVHlwZQogICAgICAgICAgICB2bUlkID0gJGZuX3ZtSWQKICAgICAgICAgICAgdm1OYW1lID0gJGZuX3ZtTmFtZQogICAgICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICAgICAgc3RhdGUgPSAkZm5fc3RhdGUKICAgICAgICAgICAgc3RhcnRlZCA9IEdldC1VdGNUZXh0ICRmbl9zdGFydGVkCiAgICAgICAgICAgIGVycm9yQ29kZSA9IFtpbnRdJGZuX2ouRXJyb3JDb2RlCiAgICAgICAgICAgIG1lc3NhZ2UgPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQojIE9uZSBqb2IgYnkgaXRzIEluc3RhbmNlSUQgKGFueSBjYXNlKSwgdGhyb3VnaCB0aGUgYmFzZSBjbGFzczsgJG51bGwgd2hlbiB0aGVyZSBpcyBub25lLgpmdW5jdGlvbiBHZXQtSm9iQnlJZChbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgaWYgKCRmbl9Kb2JJZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRCkuRXF1YWxzKCRmbl9Kb2JJZCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICRmbl9qIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgV2hhdCB0aGUgam91cm5hbCBrZWVwcyBvZiBhIGpvYiByZWFkIGJ5IElEOiB7Zm91bmQsIGpvYlN0YXRlLCBwZXJjZW50LCBlcnJvckNvZGUsIGVycm9yRGVzY3JpcHRpb24sIHJlYWRBdH0uCmZ1bmN0aW9uIFJlYWQtSm9iSW5mbyhbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgJGZuX2ogPSBHZXQtSm9iQnlJZCAkZm5fSm9iSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2opIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGZvdW5kID0gJHRydWUKICAgICAgICBqb2JTdGF0ZSA9IFtpbnRdJGZuX2ouSm9iU3RhdGUKICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgIGVycm9yRGVzY3JpcHRpb24gPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICByZWFkQXQgPSAoR2V0LU5vd1RleHQpCiAgICB9Cn0KIyBBIGpvYiB0aGF0IGlzIHN0aWxsIGdvaW5nOiBuZXcsIHN0YXJ0aW5nLCBydW5uaW5nLCBzdXNwZW5kZWQgb3Igc2h1dHRpbmcgZG93bi4KZnVuY3Rpb24gVGVzdC1Kb2JBY3RpdmUoW2ludF0kZm5fU3RhdGUpIHsgcmV0dXJuICgkZm5fU3RhdGUgLWdlIDIgLWFuZCAkZm5fU3RhdGUgLWxlIDYpIH0KCiMgLS0tLSB0aGUgdHdvIGhvc3RzIG9mIGEgcGFpciAoQURSLTAxMTUgc2VjdGlvbiAxLjIpOiB3aGF0IGEgcmVjZWl2ZSB3YWl0cyBmb3IsIGFuZCBhIHNlbmQncyBtaWdyYXRpb24gam9iIGZvdW5kIGFnYWluIC0tLS0KIyBBIEdVSUQgaW4gaXRzIGNhbm9uaWNhbCBsb3dlci1jYXNlIGZvcm0gd2l0aG91dCBicmFjZXMsIG9yICcnIHdoZW4gaXQgaXMgbm9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVBsYWluR3VpZCgkZm5fdikgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoJG51bGwgLWVxICRmbl92IC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLlRyaW0oJ3snLCAnfScpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICRmbl9nLlRvU3RyaW5nKCkKfQojIFRydWUgd2hlbiB0aGUgcGF0aCBpcyB0aGUgZm9sZGVyIG9yIGFueXRoaW5nIHVuZGVyIGl0IChib3RoIG1hZGUgZnVsbCBmaXJzdDsgYSBwYXRoIHRoYXQgY2Fubm90IGJlIG1hZGUgZnVsbCBpcyBub3QgaW5zaWRlKS4KZnVuY3Rpb24gVGVzdC1QYXRoSW5zaWRlKFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSAtb3IgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgICAgICRmbl9iYXNlID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX0ZvbGRlcikuVHJpbUVuZCgnXCcpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gKCRmbl9mdWxsLkVxdWFscygkZm5fYmFzZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2Jhc2UgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKQp9CiMgVGhlIGF3YWl0IHN0ZXAgb2YgYSByZWNlaXZlOiAnZG9uZScgd2hlbiBhIFZNIHdpdGggdGhpcyBJRCBpcyByZWdpc3RlcmVkIG9uIHRoaXMgaG9zdCBhbmQgc2V0dGxlZCAoSHlwZXItViBpcyBub3Qgd29ya2luZyBvbiBpdCwgYW5kIGl0cwojIGNvbmZpZ3VyYXRpb24gaXMgaW4gdGhlIGZvbGRlciB0aGUgcmVjZWl2ZSBtYWRlKTsgJ25vdGRvbmUnIG90aGVyd2lzZTogbm90IHRoZXJlIHlldCwgc3RpbGwgYXJyaXZpbmcsIG9yIHNvbWV3aGVyZSBlbHNlLiBJdCBvbmx5IHJlYWRzLgpmdW5jdGlvbiBUZXN0LVZtUmVnaXN0ZXJlZEhlcmUoW3N0cmluZ10kZm5fVm1JZCwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkIChbZ3VpZF0kZm5faWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRmbl92bSA9ICRmbl9mb3VuZFswXQogICAgaWYgKFRlc3QtVm1CdXN5ICRmbl92bSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRmbl9yb290ID0gR2V0LVRleHQgJGZuX3ZtICdDb25maWd1cmF0aW9uTG9jYXRpb24nCiAgICBpZiAoJGZuX3Jvb3QgLWVxICcnKSB7ICRmbl9yb290ID0gR2V0LVRleHQgJGZuX3ZtICdQYXRoJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoSW5zaWRlICRmbl9yb290ICRmbl9Gb2xkZXIpKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgcmV0dXJuICdkb25lJwp9CiMgVHJ1ZSB3aGVuIHRoaXMgaG9zdCBoYXMgdGhlIFZNLCByZWdpc3RlcmVkIG9yIHBsYW5uZWQgKGEgVk0gSHlwZXItViBpcyBzdGlsbCBicmluZ2luZyBpbiBpcyBwbGFubmVkIGZpcnN0KTogYSByZWNlaXZlIGlzIHRoZW4gbmV2ZXIKIyByZWxlYXNlZCAodm1fYXJyaXZlZCkuCmZ1bmN0aW9uIFRlc3QtVm1IZXJlT3JQbGFubmVkKFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKEAoSHlwZXItVlxHZXQtVk0gLUlkIChbZ3VpZF0kZm5faWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9wY3MgJ05hbWUnKSkgLWVxICRmbl9pZCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIFZNIGEgbWlncmF0aW9uIGpvYiBtb3ZlczogaXRzIFZpcnR1YWxTeXN0ZW1OYW1lLCBlbHNlIHRoZSBjb21wdXRlciBzeXN0ZW0gdGhlIGpvYiBuYW1lcyBhcyBhZmZlY3RlZDsgJycgd2hlbiBuZWl0aGVyIHNheXMuCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25Kb2JWbSgkZm5fSikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX0ogJ1ZpcnR1YWxTeXN0ZW1OYW1lJykKICAgIGlmICgkZm5faWQgLW5lICcnKSB7IHJldHVybiAkZm5faWQgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fSiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScpIHsgcmV0dXJuIChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fYSAnTmFtZScpKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJbnN0YW5jZUlEIG9mIHRoZSBuZXdlc3QgbWlncmF0aW9uIGpvYiAoTXN2bV9NaWdyYXRpb25Kb2IpIG9mIHRoaXMgVk0gc3VibWl0dGVkIGF0IG9yIGFmdGVyICRmbl9BZnRlciwgb3IgJG51bGwuICRmbl9BZnRlciBpcyB0aGUgc3RlcCdzCiMgc3RhcnRpbmdBdCwgd2hpY2ggdGhlIGpvdXJuYWwgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgd2FzIHN0YXJ0ZWQsIHNvIGEgam9iIGZvdW5kIGhlcmUgaXMgdGhlIHN0ZXAncyBvd24gKHRoZSBjb250cmFjdCdzIGxvc3QtSUQgcnVsZSkuCiMgQSBzdGVwIHVzZXMgaXQgaW4gaXRzIEZpbmQtU3RlcCBmdW5jdGlvbjsgdGhlIHJ1bm5lciB0aGVuIHdhdGNoZXMgdGhlIGpvYiBieSB0aGF0IElEIGFuZCBuZXZlciBzdGFydHMgYSBzZWNvbmQgb25lLgpmdW5jdGlvbiBGaW5kLU1pZ3JhdGlvbkpvYihbc3RyaW5nXSRmbl9WbUlkLCAkZm5fQWZ0ZXIpIHsKICAgICRmbl9zaW5jZSA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9BZnRlcgogICAgJGZuX3dhbnQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJG51bGwgLWVxICRmbl9zaW5jZSAtb3IgJGZuX3dhbnQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fYmVzdCA9ICRudWxsCiAgICAkZm5fYmVzdEF0ID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fTWlncmF0aW9uSm9iIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9hdCA9IEdldC1Qcm9wICRmbl9qICdUaW1lU3VibWl0dGVkJwogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2F0KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYXQgPSAoW2RhdGV0aW1lXSRmbl9hdCkuVG9Vbml2ZXJzYWxUaW1lKCkKICAgICAgICBpZiAoJGZuX2F0IC1sdCAkZm5fc2luY2UgLW9yICRmbl9hdCAtbGUgJGZuX2Jlc3RBdCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKChHZXQtTWlncmF0aW9uSm9iVm0gJGZuX2opIC1uZSAkZm5fd2FudCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2Jlc3QgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAkZm5fYmVzdEF0ID0gJGZuX2F0CiAgICB9CiAgICByZXR1cm4gJGZuX2Jlc3QKfQoKIyAtLS0tIHdobyB1c2VzIHdoaWNoIGZpbGUsIGFuZCB0aGUgb25seSBmdW5jdGlvbnMgdGhhdCBkZWxldGUgb25lIChBRFItMDA5OSBzZWN0aW9uIDFiLjcpIC0tLS0KIyBUcnVlIHdoZW4gdGhlIHBhdGgsIG9yIGFueSBmb2xkZXIgYWJvdmUgaXQgdGhhdCBleGlzdHMsIGlzIGEgbGluazogYSBtb3VudCBwb2ludCwgYSBqdW5jdGlvbiwgYSBzeW1ib2xpYyBsaW5rLiBFdmVyeSBjbHVzdGVyIHNoYXJlZAojIHZvbHVtZSBpcyBvbmUgKEM6XENsdXN0ZXJTdG9yYWdlXFZvbHVtZU4pLCBzbyBub3RoaW5nIGlzIGRlbGV0ZWQgdGhlcmUuCmZ1bmN0aW9uIFRlc3QtUmVwYXJzZVVuZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgJGZuX3dhbGsgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMikgKyAnXCcKICAgICRmbl9wYXJ0cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fcGFydHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3BhcnRzKSB7CiAgICAgICAgJGZuX3dhbGsgPSBKb2luLVBhdGggJGZuX3dhbGsgJGZuX3NlZwogICAgICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl93YWxrIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2l0ZW0pIHsgYnJlYWsgfQogICAgICAgIGlmICgoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBBZGQtVXNlZFBhdGgoJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9GdS5Sb290cy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fRnUuUm9vdHNbJGZuX2tleV0gPSBbcHNjdXN0b21vYmplY3RdQHsgcGF0aCA9ICRmbl9QYXRoOyBraW5kID0gJGZuX0tpbmQ7IG93bmVyID0gJGZuX093bmVyIH0gfQp9CiMgRXZlcnkgZm9sZGVyIGFuZCBmaWxlIHRoYXQgYSByZWdpc3RlcmVkIG9yIHBsYW5uZWQgVk0sIG9yIG9uZSBvZiBpdHMgY2hlY2twb2ludHMsIHVzZXMsIGFuZCB0aGUgSURzIG9mIHRob3NlIFZNcyBhbmQKIyBjaGVja3BvaW50czoge1Jvb3RzLCBJZHMsIERpc2t9LiBEaXNrIGlzIEdldC1EaXNrVXNlIChldmVyeSBjaGFpbiwgRFZEIGFuZCB0aGUgcGFyZW50cyB1bmF0dGFjaGVkIGRpc2tzIG5hbWUpLgpmdW5jdGlvbiBHZXQtVm1GaWxlVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX2Z1ID0gQHsgUm9vdHMgPSBAe307IElkcyA9IEB7fTsgRGlzayA9ICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICAkZm5fZnUuSWRzWyRmbl9pZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fdm0gJGZuX24pICd2bScgJGZuX2lkIH0KICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2Z1Lklkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKV0gPSAkdHJ1ZQogICAgICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3MgJGZuX24pICdjaGVja3BvaW50JyAkZm5faWQgfQogICAgICAgIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9wY3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3BsYW5JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcGNzLk5hbWUKICAgICAgICAkZm5fZnUuSWRzWyRmbl9wbGFuSWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3BjcyAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdDb25maWd1cmF0aW9uRGF0YVJvb3QnLCAnU25hcHNob3REYXRhUm9vdCcsICdTd2FwRmlsZURhdGFSb290JywgJ0xvZ0RhdGFSb290JywgJ0NvbmZpZ3VyYXRpb25GaWxlJywgJ1JlY292ZXJ5RmlsZScpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zZXQgJGZuX24pICdwbGFubmVkJyAkZm5fcGxhbklkIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fc2V0IC1Bc3NvY2lhdGlvbiBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YUNvbXBvbmVudCAtUmVzdWx0Q2xhc3NOYW1lIE1zdm1fU3RvcmFnZUFsbG9jYXRpb25TZXR0aW5nRGF0YSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9ociBpbiBAKCRmbl9kLkhvc3RSZXNvdXJjZSkpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoW3N0cmluZ10kZm5faHIpICdwbGFubmVkJyAkZm5fcGxhbklkIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9mdS5EaXNrID0gR2V0LURpc2tVc2UgJGZuX0ZvbGRlcnMKICAgIHJldHVybiAkZm5fZnUKfQojICdpbl91c2UnIG9yICd2aGRfaXNfcGFyZW50JyB3aGVuIGEgVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiB1c2VzIHRoZSBwYXRoIG9yIGFueXRoaW5nIHVuZGVyIGl0OyAnJyB3aGVuIG5vbmUgZG9lcy4KZnVuY3Rpb24gR2V0LVVzZVJlYXNvbigkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5Sb290cy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3VzZScgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl91IGluIEAoJGZuX0Z1LkRpc2suRmlsZXNbJGZuX2tleV0pKSB7CiAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fdS5raW5kIC1lcSAncGFyZW50JyAtb3IgW3N0cmluZ10kZm5fdS5raW5kIC1lcSAnY2hpbGQnKSB7IHJldHVybiAndmhkX2lzX3BhcmVudCcgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIHJldHVybiAnaW5fdXNlJwogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgQW5vdGhlciBob3N0J3MgVk0gY291bGQgdXNlIGEgZm9sZGVyIG92ZXIgU01CLCBvciBoYXZlIG9uZSBvZiBpdHMgZmlsZXMgb3BlbjogYSBub24tc3BlY2lhbCBzaGFyZSBvdmVyIG9yIHVuZGVyIHRoZSBwYXRoLCBvciBhbgojIG9wZW4gZmlsZSB1bmRlciBpdCwgcmVmdXNlcy4gQSBzZXJ2ZXIgdGhhdCBjYW5ub3QgYmUgYXNrZWQgd2hpbGUgaXQgcnVucyByZWZ1c2VzIGFzIHdlbGwuCmZ1bmN0aW9uIEdldC1TbWJCbG9jayhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBMYW5tYW5TZXJ2ZXIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyByZXR1cm4gJycgfQogICAgdHJ5IHsKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1TbWJTaGFyZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgaWYgKCRmbl9zLlNwZWNpYWwgLWVxICR0cnVlKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3NwID0gKFtzdHJpbmddJGZuX3MuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX3NwIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX3NwIC1vciAkZm5fYy5TdGFydHNXaXRoKCRmbl9zcCArICdcJykgLW9yICRmbl9zcC5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3NoYXJlZF9mb2xkZXInIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChHZXQtU21iT3BlbkZpbGUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgICRmbl9mcCA9IChbc3RyaW5nXSRmbl9mLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9mcCAtZXEgJGZuX2MgLW9yICRmbl9mcC5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzIGFzIGEgc2V0IG9mIDgtY2hhcmFjdGVyIGxvd2VyLWNhc2UgaGV4IHByZWZpeGVzIG9mIFZNIElEcy4gVGhlIHNlcnZlciBzZW5kcyBvbmUgdGV4dCBvZiBwcmVmaXhlcyB3aXRoIG5vCiMgc2VwYXJhdG9yICh0aGUgYm91bmQgb24gYSBqb2IncyBwYXJhbWV0ZXJzIGhvbGRzIGFib3V0IDEsNjAwIG9mIHRoZW0sIG5vdCA0MDAgZnVsbCBJRHMpOyBhbiBhcnJheSBvZiBwcmVmaXhlcyBvciBvZiBmdWxsIElEcyBpcyByZWFkCiMgdGhlIHNhbWUgd2F5LiBBIGZpbGUgd2hvc2UgbmFtZSBzdGFydHMgd2l0aCBhIGxpc3RlZCBwcmVmaXggaXMga2VwdCwgc28gYSBjb2xsaXNpb24gb25seSBrZWVwcyBhIGZpbGUgdGhhdCBjb3VsZCBoYXZlIGJlZW4gZGVsZXRlZC4KIyAkbnVsbCBzdGF5cyAkbnVsbCAodGhlIHNlcnZlciBzZW50IG5vbmUpOyBhbnl0aGluZyB0aGF0IGlzIG5vdCBoZXggaXMgcmVmdXNlZCwgbmV2ZXIgcmVhZCBhcyBhbiBlbXB0eSBsaXN0LgpmdW5jdGlvbiBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCgkZm5fSWRzKSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl9JZHMpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zZXQgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5HZW5lcmljLkxpc3Rbc3RyaW5nXQogICAgZm9yZWFjaCAoJGZuX2UgaW4gQCgkZm5fSWRzKSkgewogICAgICAgICRmbl90ID0gKFtzdHJpbmddJGZuX2UpLlRyaW0oKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3QgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW1hdGNoICdeWzAtOWEtZl17OH0tWzAtOWEtZl17NH0tWzAtOWEtZl17NH0tWzAtOWEtZl17NH0tWzAtOWEtZl17MTJ9JCcpIHsgJGZuX3NldC5BZGQoJGZuX3QuU3Vic3RyaW5nKDAsIDgpKTsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbm90bWF0Y2ggJ15bMC05YS1mXSskJyAtb3IgKCRmbl90Lkxlbmd0aCAlIDgpIC1uZSAwKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgbGlzdCBvZiB2aXJ0dWFsIG1hY2hpbmVzIHRoZSBzZXJ2ZXIgc2VudCBpcyBub3QgdmFsaWQsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAkZm5fdC5MZW5ndGg7ICRmbl9pICs9IDgpIHsgJGZuX3NldC5BZGQoJGZuX3QuU3Vic3RyaW5nKCRmbl9pLCA4KSkgfQogICAgfQogICAgcmV0dXJuICwoJGZuX3NldC5Ub0FycmF5KCkpCn0KZnVuY3Rpb24gTmV3LUZpbGVWZXJkaWN0KFtib29sXSRmbl9PaywgW3N0cmluZ10kZm5fUmVhc29uKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fT2s7IHJlYXNvbiA9ICRmbl9SZWFzb24gfSB9CiMgV2hldGhlciBhIGZpbGUgbGllcyB1bmRlciBhIGNvbmZpZ3VyYXRpb24sIHNuYXBzaG90LCBzbWFydCBwYWdpbmcgb3IgY2hlY2twb2ludCBsb2NhdGlvbiB0aGF0IEh5cGVyLVYgcmVwb3J0cyBmb3IgdGhlIFZNICRmbl9JZCAodGhlIFZNJ3Mgb3duIHJvb3RzLAojIGFuZCBpdHMgY2hlY2twb2ludHMnLCB3aGljaCBhcmUgcmVjb3JkZWQgdW5kZXIgdGhlIFZNJ3MgSUQpLiBGb3IgdGhlIElEIG9mIGEgY2hlY2twb2ludCBvciBhIHBsYW5uZWQgVk0sIHdoaWNoIG5vIHJvb3QgbmFtZXMgYXMgaXRzIG93bmVyLAojIGFueSByZXBvcnRlZCBsb2NhdGlvbiBjb3VudHM6IHRoYXQgb25seSBrZWVwcyBtb3JlLgpmdW5jdGlvbiBUZXN0LUxpdmVWbUZpbGUoJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9vd25lZCA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX3IgaW4gQCgkZm5fRnUuUm9vdHMuVmFsdWVzKSkgeyBpZiAoW3N0cmluZ10kZm5fci5vd25lciAtZXEgJGZuX0lkKSB7ICRmbl9vd25lZCA9ICR0cnVlIH0gfQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5Sb290cy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fb3duZWQgLWFuZCBbc3RyaW5nXSRmbl9GdS5Sb290c1skZm5fa2V5XS5vd25lciAtbmUgJGZuX0lkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9rZXkgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX2tleSArICdcJykpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFdoZXRoZXIgb25lIGZpbGUgbWF5IGJlIGRlbGV0ZWQsIGFuZCB3aHkgbm90LiAkZm5fUmVnaXN0ZXJlZElkcyBpcyB0aGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyAoJG51bGwgd2hlbiBpdCBkaWQgbm90IHNlbmQgb25lOgojIHRoZSBmaWxlcyBuYW1lZCBieSBhIEdVSUQgYXJlIHRoZW4gcmVmdXNlZCkuIFRoZSB1c2UgaXMgcmVhZCBhZ2FpbiBoZXJlLCBhdCB0aGUgbW9tZW50IG9mIGFza2luZy4KZnVuY3Rpb24gR2V0LUZpbGVWZXJkaWN0KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX1BhdGgpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdjc3ZfZGVsZXRlX3JlZnVzZWQnKSB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmbl9QYXRoICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdwYXRoX3JlZnVzZWQnKSB9CiAgICAkZm5fZXh0ID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRmbl9QYXRoKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9ieUd1aWQgPSBAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nKSAtY29udGFpbnMgJGZuX2V4dAogICAgaWYgKC1ub3QgJGZuX2J5R3VpZCAtYW5kIEAoJy52aGQnLCAnLnZoZHgnLCAnLmF2aGQnLCAnLmF2aGR4JywgJy5pc28nKSAtbm90Y29udGFpbnMgJGZuX2V4dCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAjIHRoZSBmaWxlJ3Mgb3duIGZvbGRlciBpcyByZWFkIHRvbzogYSBjaGlsZCBkaXNrIG5leHQgdG8gaXRzIHBhcmVudCBpcyB0aGUgdXN1YWwgY2FzZSwgYW5kIGl0IG1heSBiZSBhdHRhY2hlZCBub3doZXJlCiAgICAkZm5fZnUgPSBHZXQtVm1GaWxlVXNlIEAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fUGF0aCkpCiAgICAkZm5fdXNlID0gR2V0LVVzZVJlYXNvbiAkZm5fZnUgJGZuX1BhdGgKICAgIGlmICgkZm5fdXNlIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3VzZSkgfQogICAgaWYgKCRmbl9ieUd1aWQpIHsKICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9SZWdpc3RlcmVkSWRzIC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRmbl9QYXRoKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgICAgICRmbl9pZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAkZm5fcHJlZml4ZXMgPSBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCAkZm5fUmVnaXN0ZXJlZElkcwogICAgICAgIGlmICgkZm5fZnUuSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsKICAgICAgICAgICAgIyBBIFZNIG9yIGNoZWNrcG9pbnQgdGhpcyBob3N0IGtub3dzOiBvbmx5IGl0cyBvd24gbGl2ZSBmaWxlcyBhcmUga2VwdCwgdGhvc2UgdW5kZXIgYSBsb2NhdGlvbiBIeXBlci1WIHJlcG9ydHMgZm9yIGl0LiBBIGNvcHkgd2l0aAogICAgICAgICAgICAjIGl0cyBJRCBpbiBhIG5hbWUgZWxzZXdoZXJlIChhIHN0YWdlZCBleHBvcnQpIGlzIG5vdCB0aGUgVk0ncyBmaWxlLgogICAgICAgICAgICBpZiAoVGVzdC1MaXZlVm1GaWxlICRmbl9mdSAkZm5fUGF0aCAkZm5faWQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICAgICAgfSBlbHNlaWYgKCRmbl9wcmVmaXhlcyAtY29udGFpbnMgJGZuX2lkLlN1YnN0cmluZygwLCA4KSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgIH0KICAgICRmbl9zbWIgPSBHZXQtU21iQmxvY2sgJGZuX1BhdGgKICAgIGlmICgkZm5fc21iIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3NtYikgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBUaGUgb25lIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGUgb2YgYSBWTSwgYSBkaXNrIG9yIGEgbGVmdG92ZXI6IHRoZSBjaGVja3MgYWJvdmUsIHRoZW4gdGhlIGRlbGV0ZS4ge29rLCByZWFzb259OyBhIGZpbGUgdGhhdAojIGlzIG5vdCB0aGVyZSBpcyB7ZmFsc2UsIG1pc3Npbmd9LgpmdW5jdGlvbiBSZW1vdmUtRmlsZVNhZmVseShbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgJGZuX3YgPSBHZXQtRmlsZVZlcmRpY3QgJGZuX1BhdGggJGZuX1JlZ2lzdGVyZWRJZHMKICAgIGlmICgtbm90ICRmbl92Lm9rKSB7IHJldHVybiAkZm5fdiB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdtaXNzaW5nJykgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5GaWxlXTo6RGVsZXRlKCRmbl9QYXRoKSB9IGNhdGNoIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdmYWlsZWQnKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIEFuIGVtcHR5IGZvbGRlciBnb2VzLCBhbmQgbm90aGluZyBlbHNlOiBub3QgYSBkcml2ZSByb290LCBub3QgdGhyb3VnaCBhIGxpbmssIG5vdCBvbmUgdGhlIHBhdGggcnVsZXMgcmVmdXNlLgpmdW5jdGlvbiBSZW1vdmUtRm9sZGVySWZFbXB0eShbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgJGZuX0ZvbGRlci5UcmltRW5kKCdcJykuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKChUZXN0LVJlcGFyc2VVbmRlciAkZm5fRm9sZGVyKSAtb3IgKEdldC1QYXRoUmVhc29uICRmbl9Gb2xkZXIgJHRydWUpIC1uZSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fRm9sZGVyLCAkZmFsc2UpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CgojIFRoZSBvdGhlciBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlOiBFYXN5Uk1NJ3Mgb3duIGZpbGVzIHVuZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cSHlwZXJWIGFuZCBub3RoaW5nIGVsc2UgKGhvc3RydW4ncwojIFJlbW92ZS1Ib3N0UnVuRmlsZSk6IHRoZSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtT3duRmlsZShbc3RyaW5nXSRmbl9QYXRoKSB7IHJldHVybiAoUmVtb3ZlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9QYXRoKSB9CiMgRXZlcnkgZmlsZSB1bmRlciBhIGZvbGRlciwgYXQgbW9zdCBlaWdodCBsZXZlbHMgYW5kIDIsMDAwIGZpbGVzIGRlZXAgKGEgbGVmdG92ZXIncyBvciBhbiBhcnJpdmluZyBWTSdzIGZvbGRlciwgbmV2ZXIgYSB3aG9sZSB2b2x1bWUpLgpmdW5jdGlvbiBHZXQtVHJlZUZpbGVzKFtzdHJpbmddJGZuX0RpciwgJGZuX0FjYywgW2ludF0kZm5fRGVwdGgpIHsKICAgIGlmICgkZm5fRGVwdGggLWd0IDggLW9yICRmbl9BY2MuQ291bnQgLWd0IDIwMDApIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RmlsZXMoJGZuX0RpcikpIHsgW3ZvaWRdJGZuX0FjYy5BZGQoJGZuX2YpIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJGZuX0RpcikpIHsgR2V0LVRyZWVGaWxlcyAkZm5fZCAkZm5fQWNjICgkZm5fRGVwdGggKyAxKSB9Cn0KIyBUaGUgYnl0ZXMgb2YgdGhlIGZpbGVzIHVuZGVyIGEgZm9sZGVyIChHZXQtVHJlZUZpbGVzJyBib3VuZHMpLgpmdW5jdGlvbiBHZXQtRm9sZGVyQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2ZpbGVzID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0CiAgICBHZXQtVHJlZUZpbGVzICRmbl9QYXRoICRmbl9maWxlcyAwCiAgICAkZm5fc3VtID0gW2xvbmddMAogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7ICRmbl9zdW0gKz0gKFtTeXN0ZW0uSU8uRmlsZUluZm9dJGZuX2YpLkxlbmd0aCB9CiAgICByZXR1cm4gJGZuX3N1bQp9CiMgVGhlIHdob2xlIGpvdXJuYWwga2V5LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLU9wUmVnaXN0cnkgeyBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIH0KCiMgLS0tLSB0aGUgcnVubmVyJ3MgZm9sZGVyLCBmaWxlcyBhbmQgdGFzayAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1SdW5uZXJGb2xkZXIgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyICdIeXBlclYnKSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJBY2xUZXh0IHsgcmV0dXJuIChHZXQtSG9zdFJ1bkFjbFRleHQpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lclRhc2tOYW1lIHsgcmV0dXJuICdFYXN5Uk1NIEh5cGVyLVYgcnVubmVyJyB9CmZ1bmN0aW9uIEdldC1SdW5uZXJGb2xkZXJTdGF0ZSB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnSHlwZXJWJykgfQpmdW5jdGlvbiBOZXctUnVubmVyRm9sZGVyIHsgTmV3LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicgfQpmdW5jdGlvbiBXcml0ZS1SdW5uZXJGaWxlKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQsIFtzdHJpbmddJGZuX1NoYSkgeyBXcml0ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fTmFtZSAkZm5fVGV4dCAkZm5fU2hhIH0KIyBUaGUgdGFzaydzIHdob2xlIGFjdGlvbiAoaG9zdHJ1bidzIEdldC1Ib3N0UnVuQ29tbWFuZCk6IHRoZSBydW5uZXIgZmlsZSBodnJ1bi08c2hhOD4ucHMxLCBjaGVja2VkIGlubGluZS4KZnVuY3Rpb24gR2V0LVJ1bm5lckNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCkgewogICAgcmV0dXJuIChHZXQtSG9zdFJ1bkNvbW1hbmQgJGZuX0ZvbGRlciAoJ2h2cnVuLScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1NoYSAkZm5fUHJlZml4ICdIdlJ1blNoYScpCn0KIyBSZWdpc3RlcnMgdGhlIHRhc2sgKFNZU1RFTSwgaGlnaGVzdCByaWdodHMsIG5vIHRpbWUgbGltaXQsIG9uZSBpbnN0YW5jZSBhdCBhIHRpbWUpIHVubGVzcyBpdCBhbHJlYWR5IHJ1bnMgZXhhY3RseSB0aGlzIGNvbW1hbmQuCmZ1bmN0aW9uIFJlZ2lzdGVyLU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCBbYm9vbF0kZm5fQXRTdGFydHVwKSB7CiAgICAkZm5fdHJpZ2dlcnMgPSBAKCkKICAgIGlmICgkZm5fQXRTdGFydHVwKSB7ICRmbl90cmlnZ2VycyA9IEAoTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1BdFN0YXJ0dXApIH0KICAgIFJlZ2lzdGVyLUhvc3RSdW5UYXNrICRmbl9OYW1lICRmbl9Db21tYW5kICRmbl90cmlnZ2VycyAkZmFsc2UKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJ1bm5lcidzIG11dGV4LgpmdW5jdGlvbiBUZXN0LU9wUnVubmVyUnVubmluZyB7IHJldHVybiAoVGVzdC1Ib3N0UnVuUnVubmluZyAnSHlwZXJWJykgfQojIE1ha2VzIHRoZSBydW5uZXIgcmVhZHk6IHRoZSBmb2xkZXIsIHRoZSBwaW5uZWQgcnVubmVyIGZpbGUgYW5kIHRoZSBzdGVwcyBmaWxlLCBhbmQgdGhlIHRhc2suIFJldHVybnMgJycgd2hlbiBpdCBpcywgZWxzZSB0aGUKIyByZWFzb24gdGhlIHJ1bm5lciBjYW5ub3QgYmUgdXNlZDogYWxsX3NpZ25lZCwgZm9sZGVyX2FjbCwgZmlsZXNfY2hhbmdlZCBvciBub3RfYXJtZWQuIEl0IG5ldmVyIHN0YXJ0cyB0aGUgcnVubmVyLgpmdW5jdGlvbiBJbnN0YWxsLU9wUnVubmVyKFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7IHJldHVybiAnYWxsX3NpZ25lZCcgfQogICAgaWYgKChHZXQtU2hhMjU2VGV4dCAkZm5fUnVuVGV4dCkgLW5lICRmbl9SdW5TaGEgLW9yICgkZm5fU3RlcHNUZXh0IC1uZSAnJyAtYW5kIChHZXQtU2hhMjU2VGV4dCAkZm5fU3RlcHNUZXh0KSAtbmUgJGZuX1N0ZXBzU2hhKSkgeyByZXR1cm4gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAgICAgaWYgKCRmbl9zdGF0ZSAtZXEgJ21pc3NpbmcnKSB7IE5ldy1SdW5uZXJGb2xkZXI7ICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZSB9CiAgICAgICAgaWYgKCRmbl9zdGF0ZSAtbmUgJ29rJykgeyByZXR1cm4gJ2ZvbGRlcl9hY2wnIH0KICAgICAgICBXcml0ZS1SdW5uZXJGaWxlICgnaHZydW4tJyArICRmbl9SdW5TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhCiAgICAgICAgaWYgKCRmbl9TdGVwc1RleHQgLW5lICcnKSB7IFdyaXRlLVJ1bm5lckZpbGUgKCRmbl9TdGVwc1ByZWZpeCArICctc3RlcHMtJyArICRmbl9TdGVwc1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzbTEnKSAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYSB9CiAgICAgICAgUmVnaXN0ZXItT3BUYXNrIChHZXQtUnVubmVyVGFza05hbWUpIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJGZuX1J1blNoYSAnJykgJHRydWUKICAgIH0gY2F0Y2ggeyByZXR1cm4gJ25vdF9hcm1lZCcgfQogICAgcmV0dXJuICcnCn0KIyBSdW5zIHRoZSBydW5uZXIgdGFzayBub3cuIFRoZSBydW5uZXIgZXhpdHMgYXQgb25jZSB3aGVuIGFub3RoZXIgcHJvY2VzcyBob2xkcyBpdHMgbXV0ZXguCmZ1bmN0aW9uIFN0YXJ0LU9wUnVubmVyIHsKICAgIHRyeSB7IFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtUnVubmVyVGFza05hbWUpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgV2FpdHMgdXAgdG8gJGZuX1NlY29uZHMgZm9yIHRoZSBydW5uZXIgdG8gYWNrbm93bGVkZ2UgYW4gZW50cnkgKGl0IHNldHMgYWNrQXQpOyB0cnVlIHdoZW4gaXQgZGlkLiBBIHJ1bm5lciB0aGF0IGlzIGZpbmlzaGluZyBhcyB0aGUgZW50cnkKIyBpcyBtYWRlIGRvZXMgbm90IHNlZSBpdCwgc28gd2hpbGUgbm9uZSBydW5zIHRoZSB0YXNrIGlzIHN0YXJ0ZWQgYWdhaW4uCmZ1bmN0aW9uIFdhaXQtT3BBY2soW3N0cmluZ10kZm5fT3BJZCwgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX25leHQpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3BSdW5uZXJSdW5uaW5nKSkgeyAkbnVsbCA9IFN0YXJ0LU9wUnVubmVyIH0KICAgICAgICAgICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDI1MAogICAgfQp9CiMgVGhlIHN0YXJ0IGhhbmRzaGFrZSBhZnRlciB0aGUgam91cm5hbCBlbnRyeSBleGlzdHMgKGNvbnRyYWN0IDYuNCk6IGFybSB0aGUgcnVubmVyLCBzdGFydCBpdCwgd2FpdCAxNSBzZWNvbmRzIGZvciBpdHMKIyBhY2tub3dsZWRnZW1lbnQuIFdoZW4gaXQgbmV2ZXIgY29tZXMgYW5kIHRoZSBydW5uZXIgaXMgbm90IHJ1bm5pbmcsIHRoZSBzY3JpcHQgcmVtb3ZlcyBpdHMgb3duIG5ldmVyLWFja25vd2xlZGdlZCBlbnRyeSBhbmQgaG9sZAojIGFuZCBzYXlzIHNvLiBSZXR1cm5zICcnIHdoZW4gdGhlIG9wZXJhdGlvbiBpcyBzdGFydGVkLCBlbHNlIHRoZSByZWFzb24gKG5vdGhpbmcgd2FzIHN0YXJ0ZWQpLgpmdW5jdGlvbiBTdGFydC1PcFdpdGhSdW5uZXIoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3doeSA9IEluc3RhbGwtT3BSdW5uZXIgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgIGlmICgkZm5fd2h5IC1lcSAnJykgewogICAgICAgIGlmICgtbm90IChTdGFydC1PcFJ1bm5lcikpIHsgJGZuX3doeSA9ICdub3RfYXJtZWQnIH0gZWxzZWlmIChXYWl0LU9wQWNrICRmbl9PcElkIDE1KSB7IHJldHVybiAnJyB9IGVsc2UgeyAkZm5fd2h5ID0gJ25vX2FjaycgfQogICAgfQogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAnJyB9CiAgICAgICAgaWYgKFRlc3QtT3BSdW5uZXJSdW5uaW5nKSB7IHJldHVybiAnJyB9CiAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICBSZW1vdmUtSG9zdEhvbGQgJGZuX09wSWQKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fd2h5Cn0KIyBUaGUgc3RhcnQgYm9keSBvZiBldmVyeSBvcGVyYXRpb24tc3RhcnRpbmcgYWN0aW9uIChjb250cmFjdCA2LjQgYW5kIDcuMSksIHNvIG5vIHBhY2thZ2UgY29waWVzIGl0LiBDYWxsIGl0IHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHM6CiMgICBXcml0ZS1SZXN1bHQgJHRydWUgKFN0YXJ0LUh2T3BlcmF0aW9uICdjcmVhdGUnICd2bV9jcmVhdGUnIChHZXQtVGV4dCAkcCAnb3BJZCcpIChHZXQtUHJvcCAkcCAnX2hvbGQnKSAkbnVsbCBAKCdkaXNrJywgJ3ZtJykgJGZuX3BhcmFtcyAkZm5fc3RlcHMgJ05vdGhpbmcgaGFzIGJlZW4gY3JlYXRlZCB5ZXQuJyAkZm5fSHZSdW5UZXh0ICRmbl9IdlJ1blNoYSAkZm5fSHZTdGVwc1ByZWZpeCAkZm5fSHZTdGVwc1RleHQgJGZuX0h2U3RlcHNTaGEpICRudWxsICRudWxsCiMgJGZuX1ZtIGlzIHRoZSBWTSBvYmplY3QgdGhlIG9wZXJhdGlvbiBuYW1lcywgb3IgJG51bGwuICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2Yge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9LiBUaGUgYm9keSBoYXMKIyBkb25lIGl0cyBjaGVja3MgKHNwYWNlLCBuYW1lcywgYnVzeSkgYmVmb3JlIHRoaXMgY2FsbCBhbmQgcmVmdXNlcyB3aXRoIGEgY29kZSBvZiB0aGUgY29udHJhY3QncyA3LjEgbGlzdCwgc28gdGhlIHJlY29yZCBzZXR0bGVzICJub3QKIyBzdGFydGVkIi4gVGhlIGJvZHkgcGFzc2VzIHRoZSByZXF1ZXN0J3Mgb3BJZCBhbmQgX2hvbGQgKGEgbGlicmFyeSBuZXZlciByZWFkcyAkcCkuIFRoaXMgZnVuY3Rpb24gd3JpdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSwgYXJtcyBhbmQgc3RhcnRzIHRoZSBydW5uZXIgYW5kIHdhaXRzIGZvciBpdHMKIyBhY2tub3dsZWRnZW1lbnQuIFRoZSBzYW1lIG9wSWQgYSBzZWNvbmQgdGltZSBjaGFuZ2VzIG5vdGhpbmcgYW5kIGFuc3dlcnMgYWxyZWFkeVN0YXJ0ZWQuIEl0IHJldHVybnMgdGhlIHN0YXJ0IHJlc3VsdAojIHtvcElkLCBqb2JJZCwgc3RhdGUsIHJldmlzaW9uLCBlcG9jaCwgYWxyZWFkeVN0YXJ0ZWR9OyB0aGUgcnVubmVyIHN0YXJ0cyB0aGUgVk1NUyBqb2IsIHNvIGpvYklkIGlzIG51bGwgaGVyZS4KZnVuY3Rpb24gU3RhcnQtSHZPcGVyYXRpb24oW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9PcElkVGV4dCwgJGZuX0xpbWl0cywgJGZuX1ZtLCBbc3RyaW5nW11dJGZuX1BhcnRzLCAkZm5fUGFyYW1zLCAkZm5fU3RlcHMsIFtzdHJpbmddJGZuX1NhZmVUZXh0LCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fb3BJZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fT3BJZFRleHQKICAgIGlmICgkZm5fb3BJZCAtZXEgJycpIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSByZXF1ZXN0IGRvZXMgbm90IGNhcnJ5IHRoZSBvcGVyYXRpb24nJ3MgSUQuJyB9CiAgICAkZm5fdm1JZCA9ICcnCiAgICAkZm5fdm1OYW1lID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX1ZtKSB7ICRmbl92bUlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZDsgJGZuX3ZtTmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUgfQogICAgJGZuX21hZGUgPSBOZXctT3BKb3VybmFsICRmbl9vcElkICRmbl9LaW5kICRmbl9BY3Rpb24gJGZuX3ZtSWQgJGZuX3ZtTmFtZSAkZm5fUGFydHMgJGZuX1BhcmFtcyAkZm5fU3RlcHMgJGZuX1N0ZXBzU2hhICRmbl9SdW5TaGEgJGZuX0xpbWl0cyAkZm5fU2FmZVRleHQKICAgICRmbl9hZ2FpbiA9ICgtbm90ICRmbl9tYWRlLmNyZWF0ZWQpCiAgICBpZiAoLW5vdCAkZm5fYWdhaW4pIHsKICAgICAgICAkZm5fd2h5ID0gU3RhcnQtT3BXaXRoUnVubmVyICRmbl9vcElkICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICAgICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncnVubmVyX3VuYXZhaWxhYmxlJyAoJ1RoZSBIeXBlci1WIHJ1bm5lciBjb3VsZCBub3QgYmUgc3RhcnRlZCBvbiB0aGlzIGNvbXB1dGVyICgnICsgJGZuX3doeSArICcpLCBzbyBub3RoaW5nIHdhcyBzdGFydGVkLicpIH0KICAgIH0KICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9vcElkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7ICRmbl9lID0gJGZuX21hZGUuZW50cnkgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgb3BJZCA9ICRmbl9vcElkCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIHN0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICByZXZpc2lvbiA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdyZXZpc2lvbicpCiAgICAgICAgZXBvY2ggPSBbaW50XShHZXQtUHJvcCAkZm5fZSAnZXBvY2gnKQogICAgICAgIGFscmVhZHlTdGFydGVkID0gJGZuX2FnYWluCiAgICB9Cn0KIyBXaGF0IHRoZSBydW5uZXIgbG9va3MgbGlrZSBub3csIGZvciBvcF9zdGF0dXMgYW5kIHJ1bm5lcl9yZXBhaXI6IHthcm1lZCwgZm9sZGVyT2ssIHRhc2tQcmVzZW50LCB0YXNrRW5hYmxlZCwgZmlsZXNPaywgcnVubmluZywgcGlkLAojIGh2cnVuU2hhLCBqb3VybmFsVmVyc2lvbiwgcmVhc29ufS4gJGZuX09wZW4gaXMgd2hldGhlciBhbiBlbnRyeSBpcyB3YWl0aW5nIGZvciB0aGUgcnVubmVyLgpmdW5jdGlvbiBHZXQtT3BSdW5uZXJTdGF0ZShbYm9vbF0kZm5fT3BlbikgewogICAgJGZuX2ZvbGRlciA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrIChHZXQtUnVubmVyVGFza05hbWUpCiAgICAkZm5fcHJlc2VudCA9ICgkbnVsbCAtbmUgJGZuX3Rhc2spCiAgICAkZm5fZW5hYmxlZCA9ICgkZm5fcHJlc2VudCAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlKQogICAgJGZuX3NoYSA9ICRudWxsCiAgICAkZm5fZmlsZXNPayA9ICRmYWxzZQogICAgaWYgKCRmbl9wcmVzZW50IC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSkgewogICAgICAgICRmbl9tID0gW3JlZ2V4XTo6TWF0Y2goW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cywgIkh2UnVuU2hhPScoWzAtOWEtZl17NjR9KSciKQogICAgICAgIGlmICgkZm5fbS5TdWNjZXNzKSB7CiAgICAgICAgICAgICRmbl9zaGEgPSAkZm5fbS5Hcm91cHNbMV0uVmFsdWUKICAgICAgICAgICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggKEdldC1SdW5uZXJGb2xkZXIpICgnaHZydW4tJyArICRmbl9zaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKQogICAgICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZmlsZSAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICAgICAgICAgJGZuX2ZpbGVzT2sgPSAoKEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fZmlsZSwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkpIC1lcSAkZm5fc2hhKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3J1bm5pbmcgPSBUZXN0LU9wUnVubmVyUnVubmluZwogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBSZWFkLU9wSnNvbiAnJyAnUnVubmVyJyB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fcHJvY0lkID0gJG51bGwKICAgIGlmICgkZm5fcnVubmluZyAtYW5kICRudWxsIC1uZSAkZm5faW5mbykgeyAkZm5fcHJvY0lkID0gR2V0LVByb3AgJGZuX2luZm8gJ3BpZCcgfQogICAgJGZuX3JlYXNvbiA9ICRudWxsCiAgICBpZiAoJGZuX2ZvbGRlciAtZXEgJ2FjbCcpIHsgJGZuX3JlYXNvbiA9ICdmb2xkZXJfYWNsJyB9CiAgICBlbHNlaWYgKCRmbl9mb2xkZXIgLWVxICdtaXNzaW5nJyAtb3IgLW5vdCAkZm5fcHJlc2VudCkgeyAkZm5fcmVhc29uID0gJ25vdF9hcm1lZCcgfQogICAgZWxzZWlmICgtbm90ICRmbl9lbmFibGVkKSB7ICRmbl9yZWFzb24gPSAndGFza19kaXNhYmxlZCcgfQogICAgZWxzZWlmICgtbm90ICRmbl9maWxlc09rKSB7ICRmbl9yZWFzb24gPSAnZmlsZXNfY2hhbmdlZCcgfQogICAgZWxzZWlmICgkZm5fT3BlbiAtYW5kIC1ub3QgJGZuX3J1bm5pbmcpIHsgJGZuX3JlYXNvbiA9ICdydW5uZXJfZGVhZCcgfQogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgJGZuX3JlYXNvbiA9ICdhbGxfc2lnbmVkJyB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBhcm1lZCA9ICgkZm5fZm9sZGVyIC1uZSAnbWlzc2luZycgLWFuZCAkZm5fcHJlc2VudCkKICAgICAgICBmb2xkZXJPayA9ICgkZm5fZm9sZGVyIC1lcSAnb2snKQogICAgICAgIHRhc2tQcmVzZW50ID0gJGZuX3ByZXNlbnQKICAgICAgICB0YXNrRW5hYmxlZCA9ICRmbl9lbmFibGVkCiAgICAgICAgZmlsZXNPayA9ICRmbl9maWxlc09rCiAgICAgICAgcnVubmluZyA9ICRmbl9ydW5uaW5nCiAgICAgICAgcGlkID0gJGZuX3Byb2NJZAogICAgICAgIGh2cnVuU2hhID0gJGZuX3NoYQogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIHJlYXNvbiA9ICRmbl9yZWFzb24KICAgIH0KfQoKIyBXaGF0IGEgZ3Vlc3Qgd3JpdGVzIGlzIHVudHJ1c3RlZCAoQURSLTAxMDQpOiB0ZXh0IGZyb20gYSBndWVzdCBpcyBjdXQgYW5kIHN0cmlwcGVkLCBhbmQgdGhlIE9TIGhpbnQgaXMgYSBoaW50IG9ubHkuCiMgVGV4dCB0aGF0IGNhbWUgZnJvbSBhIGd1ZXN0IG9yIGZyb20gSHlwZXItVidzIG93biB3b3JkczogYXQgbW9zdCAkZm5fTWF4IGNoYXJhY3RlcnMsIG5vIGNvbnRyb2wgY2hhcmFjdGVycy4KZnVuY3Rpb24gQ29udmVydFRvLUd1ZXN0VGV4dCgkZm5fdiwgW2ludF0kZm5fTWF4KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fc2IgPSBOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlN0cmluZ0J1aWxkZXIKICAgIGZvcmVhY2ggKCRmbl9jaCBpbiAoW3N0cmluZ10kZm5fdikuVG9DaGFyQXJyYXkoKSkgewogICAgICAgIGlmIChbY2hhcl06OklzQ29udHJvbCgkZm5fY2gpIC1vciBbY2hhcl06OklzU3Vycm9nYXRlKCRmbl9jaCkpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fc2IuTGVuZ3RoIC1nZSAkZm5fTWF4KSB7IGJyZWFrIH0KICAgICAgICBbdm9pZF0kZm5fc2IuQXBwZW5kKCRmbl9jaCkKICAgIH0KICAgIHJldHVybiAkZm5fc2IuVG9TdHJpbmcoKS5UcmltKCkKfQoKIyBUaGUgZ3Vlc3QncyBrZXktdmFsdWUgaXRlbXMgYXMge0NvbnRhY3QsIEludHJpbnNpYywgR3Vlc3R9OiBuYW1lcyB0byBkYXRhLCBhdCBtb3N0IDY0IGl0ZW1zIGVhY2gsIGVhY2ggdmFsdWUgY3V0IGF0IDI1NgojIGNoYXJhY3RlcnMuIENvbnRhY3QgaXMgdHJ1ZSBvbmx5IHdoZW4gdGhlIEtleS1WYWx1ZSBQYWlyIEV4Y2hhbmdlIGludGVncmF0aW9uIHNlcnZpY2UgaXMgT0s7IG90aGVyd2lzZSBib3RoIGxpc3RzIGFyZSBlbXB0eS4KZnVuY3Rpb24gR2V0LUd1ZXN0S3ZwKCRmbl9WbSkgewogICAgJGZuX291dCA9IEB7IENvbnRhY3QgPSAkZmFsc2U7IEludHJpbnNpYyA9IEB7fTsgR3Vlc3QgPSBAe30gfQogICAgJGZuX3N2YyA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLk5hbWUpIC1jZXEgJ0tleS1WYWx1ZSBQYWlyIEV4Y2hhbmdlJyB9KQogICAgaWYgKCRmbl9zdmMuQ291bnQgLW5lIDEgLW9yIChDb252ZXJ0VG8tRW51bVRleHQgJGZuX3N2Y1swXS5QcmltYXJ5T3BlcmF0aW9uYWxTdGF0dXMpIC1uZSAnb2snKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9ucyA9ICdyb290XHZpcnR1YWxpemF0aW9uXHYyJwogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZCkKICAgICRmbl9jcyA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJGZuX25zIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLk5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKSAtY2VxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9rdnAgPSBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9jc1swXSAtUmVzdWx0Q2xhc3NOYW1lIE1zdm1fS3ZwRXhjaGFuZ2VDb21wb25lbnQpCiAgICBpZiAoJGZuX2t2cC5Db3VudCAtbHQgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fb3V0LkNvbnRhY3QgPSAkdHJ1ZQogICAgZm9yZWFjaCAoJGZuX3BhaXIgaW4gQChAKCdHdWVzdEludHJpbnNpY0V4Y2hhbmdlSXRlbXMnLCAnSW50cmluc2ljJyksIEAoJ0d1ZXN0RXhjaGFuZ2VJdGVtcycsICdHdWVzdCcpKSkgewogICAgICAgICRmbl9jb3VudCA9IDAKICAgICAgICBmb3JlYWNoICgkZm5feG1sIGluIEAoJGZuX2t2cFswXS4oJGZuX3BhaXJbMF0pKSkgewogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl94bWwgLW9yICRmbl9jb3VudCAtZ2UgNjQpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fY291bnQrKwogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX2QgPSBbeG1sXShbc3RyaW5nXSRmbl94bWwpCiAgICAgICAgICAgICAgICAkZm5fbiA9ICcnCiAgICAgICAgICAgICAgICAkZm5fdiA9ICcnCiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5fcHJvcCBpbiBAKCRmbl9kLklOU1RBTkNFLlBST1BFUlRZKSkgewogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnTmFtZScpIHsgJGZuX24gPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdEYXRhJykgeyAkZm5fdiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgIH0KICAgICAgICAgICAgICAgIGlmICgkZm5fbiAtbmUgJycgLWFuZCAkZm5fbi5MZW5ndGggLWxlIDI1NSkgeyAkZm5fb3V0WyRmbl9wYWlyWzFdXVskZm5fbl0gPSAoQ29udmVydFRvLUd1ZXN0VGV4dCAkZm5fdiAyNTYpIH0KICAgICAgICAgICAgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fb3V0Cn0KCiMgd2luZG93cywgbGludXggb3IgdW5rbm93bjogYSBoaW50IGZyb20gdGhlIGd1ZXN0J3Mgb3duIE9TIG5hbWUsIG5vdGhpbmcgbW9yZS4gT3V0IG9mIGNvbnRhY3QsIGl0IGlzIHVua25vd24uCmZ1bmN0aW9uIEdldC1HdWVzdE9zSGludCgkZm5fS3ZwKSB7CiAgICBpZiAoLW5vdCAkZm5fS3ZwLkNvbnRhY3QpIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICAkZm5fbmFtZSA9ICcnCiAgICBpZiAoJGZuX0t2cC5JbnRyaW5zaWMuQ29udGFpbnNLZXkoJ09TTmFtZScpKSB7ICRmbl9uYW1lID0gW3N0cmluZ10kZm5fS3ZwLkludHJpbnNpY1snT1NOYW1lJ10gfQogICAgaWYgKCRmbl9uYW1lLlN0YXJ0c1dpdGgoJ1dpbmRvd3MnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX0t2cC5JbnRyaW5zaWMuQ29udGFpbnNLZXkoJ1Byb2R1Y3RUeXBlJykpIHsgcmV0dXJuICd3aW5kb3dzJyB9CiAgICBpZiAoJGZuX25hbWUgLW5lICcnKSB7IHJldHVybiAnbGludXgnIH0KICAgIHJldHVybiAndW5rbm93bicKfQoKIyBUaGUgaGVscGVycyBvZiB0aGUgc3dpdGNoIGFuZCBhZGFwdGVyIHNjcmlwdHMgKFdQLU4pLiBWYXJpYWJsZXMgaGVyZSBnZXQgYW4gZm5fIHByZWZpeCBmcm9tIGdlbi5zaDsgY2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzLgoKIyBBIGhvc3QgdGhhdCBydW5zIHRoZSBDbHVzdGVyIHNlcnZpY2UgaXMgYSBmYWlsb3ZlciBjbHVzdGVyIG5vZGU6IGEgc3dpdGNoIG11c3QgaGF2ZSB0aGUgc2FtZSBuYW1lIG9uIGV2ZXJ5IG5vZGUsIHNvIG9uZSBpcyBub3QKIyByZW5hbWVkIG9yIHJlbW92ZWQgaGVyZSwgYW5kIGEgY3JlYXRlIHNheXMgdG8gbWFrZSB0aGUgc2FtZSBvbmUgb24gdGhlIG90aGVyIG5vZGVzLiBBIHNlcnZpY2UgdGhhdCBleGlzdHMgYnV0IGRvZXMgbm90IHJ1biAodGhlCiMgZmVhdHVyZSBpcyBpbnN0YWxsZWQsIG5vIGNsdXN0ZXIgaXMgam9pbmVkKSBpcyBub3QgYSBub2RlLgpmdW5jdGlvbiBUZXN0LUNsdXN0ZXJOb2RlIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDbHVzU3ZjIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICByZXR1cm4gKCRudWxsIC1uZSAkZm5fc3ZjIC1hbmQgW2ludF0kZm5fc3ZjLlN0YXR1cyAtZXEgNCkKfQoKIyBBIG5hbWUgdGhhdCBhIGNtZGxldCBjb3VsZCByZWFkIGFzIGEgcGF0dGVybiBuZXZlciByZWFjaGVzIG9uZS4gVGhlIHNlcnZlciByZWZ1c2VzIHRoZXNlIHRvbzsgdGhpcyBpcyB0aGUgc2Vjb25kIGNoZWNrLgpmdW5jdGlvbiBBc3NlcnQtUGxhaW5OYW1lKFtzdHJpbmddJGZuX05hbWUpIHsKICAgIGlmICgkZm5fTmFtZS5MZW5ndGggLWx0IDEgLW9yICRmbl9OYW1lLkxlbmd0aCAtZ3QgMTAwIC1vciAkZm5fTmFtZSAtbmUgJGZuX05hbWUuVHJpbSgpIC1vciAkZm5fTmFtZS5JbmRleE9mQW55KFtjaGFyW11dJyo/W11gXC86Ijw+fCcpIC1nZSAwKSB7CiAgICAgICAgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBuYW1lIGlzIG5vdCBvbmUgYSBzd2l0Y2ggb3IgYWRhcHRlciBjYW4gaGF2ZS4nCiAgICB9Cn0KCiMgVGhlIHN3aXRjaCB3aXRoIHRoaXMgbmFtZSwgb3RoZXIgdGhhbiB0aGUgb25lIHdpdGggJGZuX0V4Y2VwdElkLCBjb21wYXJlZCBhcyB0ZXh0IChhIHN3aXRjaCBuYW1lIGlzIG5vdCBjYXNlIHNlbnNpdGl2ZSkuCmZ1bmN0aW9uIFRlc3QtU3dpdGNoTmFtZVRha2VuKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0V4Y2VwdElkKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKSAtZXEgJGZuX0V4Y2VwdElkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKFtzdHJpbmddJGZuX3MuTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIFRoZSBzd2l0Y2ggYW4gYWRhcHRlciBpcyB0byBiZSBjb25uZWN0ZWQgdG86IGJ5IElELCBhbmQgaXRzIGFic2VuY2UgaXMgaXRzIG93biByZWZ1c2FsIChub3QgdGhlIGdlbmVyaWMgbm90X2ZvdW5kKS4KZnVuY3Rpb24gR2V0LVN3aXRjaE9yUmVmdXNlKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ3N3aXRjaF9taXNzaW5nJyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nIH0KICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ3N3aXRjaF9taXNzaW5nJyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQoKIyBXaGljaCBWTXMgaGF2ZSBhbiBhZGFwdGVyIG9uIHdoaWNoIHN3aXRjaC4gVGhlIGtleSBpcyB0aGUgc3dpdGNoJ3MgSUQgaW4gbG93ZXIgY2FzZTsgYW4gYWRhcHRlciB0aGF0IHJlcG9ydHMgbm8gc3dpdGNoIElEIGlzIGNvdW50ZWQKIyB1bmRlciAibmFtZTo8bG93ZXItY2FzZSBzd2l0Y2ggbmFtZT4iLiBUaGUgaG9zdCdzIG93biBhZGFwdGVycyAobWFuYWdlbWVudCBPUykgYXJlIG5vdCBWTXMuCmZ1bmN0aW9uIEdldC1Td2l0Y2hVc2UgewogICAgJGZuX3VzZSA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwpKSB7CiAgICAgICAgaWYgKChHZXQtUHJvcCAkZm5fYSAnSXNNYW5hZ2VtZW50T3MnKSAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICRmbl92bUlkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fYSAnVk1JZCcpCiAgICAgICAgJGZuX3NpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX2EgJ1N3aXRjaElkJykKICAgICAgICAkZm5fa2V5ID0gJycKICAgICAgICBpZiAoJGZuX3NpZCAtbmUgJycgLWFuZCAkZm5fc2lkIC1uZSAnMDAwMDAwMDAtMDAwMC0wMDAwLTAwMDAtMDAwMDAwMDAwMDAwJykgeyAkZm5fa2V5ID0gJGZuX3NpZCB9CiAgICAgICAgZWxzZWlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX2EgJ1N3aXRjaE5hbWUnKSkgLW5lICcnKSB7ICRmbl9rZXkgPSAnbmFtZTonICsgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9hICdTd2l0Y2hOYW1lJykpLlRvTG93ZXJJbnZhcmlhbnQoKSB9CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoLW5vdCAkZm5fdXNlLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl91c2VbJGZuX2tleV0gPSBAe30gfQogICAgICAgICRmbl91c2VbJGZuX2tleV1bJGZuX3ZtSWRdID0gJHRydWUKICAgIH0KICAgIHJldHVybiAkZm5fdXNlCn0KZnVuY3Rpb24gR2V0LVN3aXRjaFZtQ291bnQoJGZuX1VzZSwgJGZuX1N3KSB7CiAgICAkZm5faWRzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1N3LklkKSwgKCduYW1lOicgKyAoW3N0cmluZ10kZm5fU3cuTmFtZSkuVG9Mb3dlckludmFyaWFudCgpKSkpIHsKICAgICAgICBpZiAoJGZuX1VzZS5Db250YWluc0tleSgkZm5faykpIHsgZm9yZWFjaCAoJGZuX3YgaW4gQCgkZm5fVXNlWyRmbl9rXS5LZXlzKSkgeyAkZm5faWRzWyRmbl92XSA9ICR0cnVlIH0gfQogICAgfQogICAgcmV0dXJuIFtpbnRdJGZuX2lkcy5Db3VudAp9CgpmdW5jdGlvbiBDb252ZXJ0VG8tU3dpdGNoUm93KCRmbl9TdywgJGZuX1VzZSkgewogICAgJGZuX25vdGVzID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOb3RlcycpCiAgICBpZiAoJGZuX25vdGVzLkxlbmd0aCAtZ3QgMjU2KSB7ICRmbl9ub3RlcyA9ICRmbl9ub3Rlcy5TdWJzdHJpbmcoMCwgMjU2KSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fU3cuSWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fU3cuTmFtZQogICAgICAgIHR5cGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1N3LlN3aXRjaFR5cGUKICAgICAgICBib3VuZEFkYXB0ZXIgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05ldEFkYXB0ZXJJbnRlcmZhY2VEZXNjcmlwdGlvbicpCiAgICAgICAgYWxsb3dNYW5hZ2VtZW50T1MgPSAoKEdldC1Qcm9wICRmbl9TdyAnQWxsb3dNYW5hZ2VtZW50T1MnKSAtZXEgJHRydWUpCiAgICAgICAgdm1Db3VudCA9IEdldC1Td2l0Y2hWbUNvdW50ICRmbl9Vc2UgJGZuX1N3CiAgICAgICAgbm90ZXMgPSAkZm5fbm90ZXMKICAgICAgICBlbWJlZGRlZFRlYW1pbmcgPSAoKEdldC1Qcm9wICRmbl9TdyAnRW1iZWRkZWRUZWFtaW5nRW5hYmxlZCcpIC1lcSAkdHJ1ZSkKICAgIH0KfQojIFdoYXQgdGhlIGF1ZGl0IGtlZXBzIG9mIGEgc3dpdGNoOiBpdHMgbmFtZSwga2luZCBhbmQgbm90ZXMuCmZ1bmN0aW9uIENvbnZlcnRUby1Td2l0Y2hBdWRpdCgkZm5fU3cpIHsKICAgIHJldHVybiAoQ29udmVydFRvLUF1ZGl0VGV4dCAoW29yZGVyZWRdQHsgbmFtZSA9IFtzdHJpbmddJGZuX1N3Lk5hbWU7IHR5cGUgPSAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9Tdy5Td2l0Y2hUeXBlKTsgbm90ZXMgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU3cgJ05vdGVzJykgfSkpCn0KCiMgQSBWTSdzIGFkYXB0ZXIgYXMgdGhlIGNvbnNvbGUgcmVhZHMgaXQuIFRoZSBWTEFOIGNvbWVzIGZyb20gaXRzIG93biBjbWRsZXQ7IHRoZSBndWFyZHMgYXJlIE9uT2ZmU3RhdGUgZW51bXMgcmVhZCBieSBuYW1lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTmljUm93KCRmbl9BZGFwdGVyKSB7CiAgICAkZm5fdmxhbiA9ICRudWxsCiAgICB0cnkgeyAkZm5fdmxhbiA9IEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXJWbGFuIC1WTU5ldHdvcmtBZGFwdGVyICRmbl9BZGFwdGVyIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5fdmxhbiA9ICRudWxsIH0KICAgICRmbl9zaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9BZGFwdGVyICdTd2l0Y2hJZCcpCiAgICBpZiAoJGZuX3NpZCAtZXEgJzAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMCcpIHsgJGZuX3NpZCA9ICcnIH0KICAgICRmbl9zd2l0Y2hOYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ1N3aXRjaE5hbWUnKQogICAgJGZuX21vZGUgPSAnJwogICAgJGZuX3ZsYW5JZCA9IDAKICAgIGlmICgkbnVsbCAtbmUgJGZuX3ZsYW4pIHsgJGZuX21vZGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX3ZsYW4uT3BlcmF0aW9uTW9kZTsgJGZuX3ZsYW5JZCA9IFtpbnRdKEdldC1Qcm9wICRmbl92bGFuICdBY2Nlc3NWbGFuSWQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoKFtzdHJpbmddJGZuX0FkYXB0ZXIuSWQpLlNwbGl0KCdcJylbLTFdKQogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9BZGFwdGVyLk5hbWUKICAgICAgICBzd2l0Y2hJZCA9ICRmbl9zaWQKICAgICAgICBzd2l0Y2hOYW1lID0gJGZuX3N3aXRjaE5hbWUKICAgICAgICBjb25uZWN0ZWQgPSAoJGZuX3N3aXRjaE5hbWUgLW5lICcnKQogICAgICAgIG1hYyA9IENvbnZlcnRUby1NYWNUZXh0ICRmbl9BZGFwdGVyLk1hY0FkZHJlc3MKICAgICAgICBkeW5hbWljTWFjID0gKChHZXQtUHJvcCAkZm5fQWRhcHRlciAnRHluYW1pY01hY0FkZHJlc3NFbmFibGVkJykgLWVxICR0cnVlKQogICAgICAgIHZsYW5Nb2RlID0gJGZuX21vZGUKICAgICAgICB2bGFuSWQgPSAkZm5fdmxhbklkCiAgICAgICAgbWFjU3Bvb2ZpbmcgPSAoKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ01hY0FkZHJlc3NTcG9vZmluZycpKSAtZXEgJ29uJykKICAgICAgICBkaGNwR3VhcmQgPSAoKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJGZuX0FkYXB0ZXIgJ0RoY3BHdWFyZCcpKSAtZXEgJ29uJykKICAgICAgICByb3V0ZXJHdWFyZCA9ICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkZm5fQWRhcHRlciAnUm91dGVyR3VhcmQnKSkgLWVxICdvbicpCiAgICB9Cn0KZnVuY3Rpb24gQ29udmVydFRvLU5pY0F1ZGl0KCRmbl9Sb3cpIHsKICAgIHJldHVybiAoQ29udmVydFRvLUF1ZGl0VGV4dCAkZm5fUm93KQp9CgojIEEgc3RhdGljIGFkZHJlc3MgaW4gdGhlIGZvcm0gdGhlIGNtZGxldCB0YWtlczogdHdlbHZlIGhleCBkaWdpdHMuIFRoZSBtdWx0aWNhc3QgYml0IGFuZCBhbGwgemVyb3MgYXJlIHJlZnVzZWQgaGVyZSBhcyB0aGUgc2VydmVyIGRvZXMuCmZ1bmN0aW9uIENvbnZlcnRUby1TdGF0aWNNYWMoW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2QgPSAkZm5fVGV4dC5SZXBsYWNlKCctJywgJycpLlJlcGxhY2UoJzonLCAnJykuVG9VcHBlckludmFyaWFudCgpCiAgICBpZiAoJGZuX2QgLW5vdG1hdGNoICdeWzAtOUEtRl17MTJ9JCcgLW9yICRmbl9kIC1lcSAnMDAwMDAwMDAwMDAwJyAtb3IgKChbQ29udmVydF06OlRvSW50MzIoJGZuX2QuU3Vic3RyaW5nKDAsIDIpLCAxNikgLWJhbmQgMSkgLWVxIDEpKSB7CiAgICAgICAgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBhZGRyZXNzIGlzIG5vdCBvbmUgYSB2aXJ0dWFsIG1hY2hpbmUgY2FuIGhhdmUuJwogICAgfQogICAgcmV0dXJuICRmbl9kCn0KCiMgR2VuIDEgVk1zIHRha2UgYW4gYWRhcHRlciBvbmx5IHdoaWxlIG9mZjsgYSBHZW4gMiBWTSB0YWtlcyBvbmUgd2hpbGUgb2ZmIG9yIHJ1bm5pbmcgKG5vdCBzYXZlZCBvciBwYXVzZWQsIHdoaWNoIEh5cGVyLVYgcmVmdXNlcykuCmZ1bmN0aW9uIEFzc2VydC1OaWNBZGRSZW1vdmUoJGZuX1ZtKSB7CiAgICBpZiAoW2ludF0kZm5fVm0uR2VuZXJhdGlvbiAtZXEgMikgeyBBc3NlcnQtVm1TdGF0ZSAkZm5fVm0gQCgnb2ZmJywgJ3J1bm5pbmcnKSB9IGVsc2UgeyBBc3NlcnQtVm1PZmYgJGZuX1ZtIH0KfQoKIyBFeHRlcm5hbCB2aXJ0dWFsIHN3aXRjaGVzIChXUC1YKS4gQW4gZXh0ZXJuYWwgc3dpdGNoIGJpbmRzIGEgcGh5c2ljYWwgYWRhcHRlciBhbmQgc2hhcmVzIGl0IHdpdGggdGhlIGhvc3QsIHNvIGEgY2hhbmdlIG9mIG9uZSBjYW4gY3V0IHRoZQojIGhvc3Qgb2ZmIGl0cyBvd24gbmV0d29yay4gRXZlcnkgc2NyaXB0IHRoYXQgdG91Y2hlcyBvbmUgaXMgYSBob3N0cnVuIGNoYW5nZSBjbGllbnQgKGhvc3RydW4vc3JjL2NoYW5nZS50eHQpOiB0aGUgd2F5IGJhY2sgaXMgYXJtZWQKIyBmaXJzdCwgb24gdGhlIGNvbXB1dGVyLCBhbmQgYSBTWVNURU0gdGFzayBwdXRzIHRoZSBzd2l0Y2ggYmFjayB1bmxlc3Mgc29tZWJvZHkga2VlcHMgdGhlIGNoYW5nZS4gVGhpcyBmaWxlIGlzIGNhcnJpZWQgb25seSBieSB0aGUgc2NyaXB0cwojIHdob3NlIGJvZHkgc3RhcnRzIHdpdGggIiMgQGZuX2NoYW5nZSIsIGFuZCBieSB0aGUgcnVubmVyIGZpbGUgdGhhdCB0YXNrIHJ1bnMuIEl0IGRlZmluZXMgUmVzdG9yZS1DaGFuZ2VTdGF0ZSBhbmQgVGVzdC1DaGFuZ2VQcm9iZSwgd2hpY2gKIyB0aGUgcnVubmVyIGNhbGxzLCBhbmQgdGhlIHJlZnVzYWxzIHRoYXQgYXJlIG1hZGUgYmVmb3JlIGFueXRoaW5nIGlzIGFybWVkIG9yIGNoYW5nZWQuCiMKIyBWYXJpYWJsZXMgaGVyZSBnZXQgYW4gZm5fIHByZWZpeCBmcm9tIGdlbi5zaDsgY2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzLgoKIyAtLS0tIHRoZSByZXF1ZXN0IC0tLS0KIyBUaGUgd2luZG93IHRoZSBob3N0IHdhaXRzIGZvciB0aGUga2VlcDogMTgwIHRvIDMwMCBzZWNvbmRzLCBoZWxkIG9uIHRoZSBob3N0LiBUaGUgc2VydmVyJ3Mgb3duIGJvdW5kcyBhcmUgdGhlIHNhbWU7IHRoaXMgaXMgdGhlIHNlY29uZCBjaGVjay4KZnVuY3Rpb24gR2V0LUV4dGVybmFsV2luZG93KCRmbl9WYWx1ZSkgewogICAgJGZuX24gPSAwCiAgICBpZiAoLW5vdCBbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fVmFsdWUsIFtyZWZdJGZuX24pIC1vciAkZm5fbiAtbHQgMTgwIC1vciAkZm5fbiAtZ3QgMzAwKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgd2luZG93IGlzIDE4MCB0byAzMDAgc2Vjb25kcy4nIH0KICAgIHJldHVybiAkZm5fbgp9CgojIC0tLS0gd2hhdCBpcyBvbiB0aGUgY29tcHV0ZXIgLS0tLQojIEEgcGh5c2ljYWwgYWRhcHRlciBieSBpdHMgaW50ZXJmYWNlIEdVSUQsIG5ldmVyIGJ5IGl0cyBuYW1lIG9yIGEgcGF0dGVybi4gVGhlIGJyYWNlcyBvZiB0aGUgR1VJRCBhcmUgbm90IHBhcnQgb2YgaXQuCmZ1bmN0aW9uIEdldC1FeHRlcm5hbE5pYyhbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRmbl9JZC5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgU3RvcC1XaXRoICdhZGFwdGVyX21pc3NpbmcnICdUaGUgbmV0d29yayBhZGFwdGVyIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nIH0KICAgICRmbl9mb3VuZCA9IEAoKQogICAgdHJ5IHsKICAgICAgICAkZm5fZm91bmQgPSBAKEdldC1OZXRBZGFwdGVyIC1QaHlzaWNhbCAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXShHZXQtUHJvcCAkXyAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl9nLlRvU3RyaW5nKCkgfSkKICAgIH0gY2F0Y2ggeyAkZm5fZm91bmQgPSBAKCkgfQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ2FkYXB0ZXJfbWlzc2luZycgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgaXMgbm90IHRoZXJlIGFueSBtb3JlLiBSZWFkIHRoZSBsaXN0IGFnYWluLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEZpbmQtTmljQnlHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLlRyaW0oJ3snLCAnfScpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX24gaW4gQChHZXQtTmV0QWRhcHRlciAtUGh5c2ljYWwgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fbiAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl9nLlRvU3RyaW5nKCkpIHsgcmV0dXJuICRmbl9uIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIEZpbmQtTmljQnlEZXNjcmlwdGlvbihbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICBpZiAoJGZuX0Rlc2MgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1OZXRBZGFwdGVyIC1QaHlzaWNhbCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9uICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpKS5FcXVhbHMoJGZuX0Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmbl9uIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CgojIFdoZXRoZXIgYSBzd2l0Y2ggaG9sZHMgdGhlIGFkYXB0ZXIgKGJ5IHdoYXQgSHlwZXItViBjYWxscyBpdCksIGFsb25lIG9yIGFzIG9uZSBvZiBzZXZlcmFsLgpmdW5jdGlvbiBUZXN0LVN3aXRjaE9uTmljKCRmbl9TdywgW3N0cmluZ10kZm5fRGVzYykgewogICAgaWYgKCRmbl9EZXNjIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkuRXF1YWxzKCRmbl9EZXNjLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1Qcm9wICRmbl9TdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9ucycpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9kKS5FcXVhbHMoJGZuX0Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBHZXQtU3dpdGNoZXNPbk5pYyhbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICAkZm5fb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgewogICAgICAgIGlmIChUZXN0LVN3aXRjaE9uTmljICRmbl9zICRmbl9EZXNjKSB7ICRmbl9vdXQgKz0gJGZuX3MgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyBBIHN3aXRjaCB0aGUgd2F5IHRoZSByZXZlcnQgbmVlZHMgdG8gcmVhZCBpdCBiYWNrOiBieSB3aGF0IGl0IGlzLCBub3QgYnkgd2hhdCBpdCB3YXMgY2FsbGVkLgpmdW5jdGlvbiBHZXQtRXh0ZXJuYWxTd2l0Y2hTdGF0ZSgkZm5fU3cpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX1N3KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fU3cuSWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fU3cuTmFtZQogICAgICAgIHR5cGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1N3LlN3aXRjaFR5cGUKICAgICAgICBuaWNEZXNjID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKQogICAgICAgIGFsbG93TWFuYWdlbWVudE9TID0gKChHZXQtUHJvcCAkZm5fU3cgJ0FsbG93TWFuYWdlbWVudE9TJykgLWVxICR0cnVlKQogICAgICAgIG5vdGVzID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOb3RlcycpCiAgICB9Cn0KCiMgVGhlIHNlcnZlciB0aGUgYWdlbnRzIGFyZSBjb25uZWN0ZWQgdG8gbm93OiBhZGRyZXNzIGFuZCBwb3J0IG9mIGVhY2ggZXN0YWJsaXNoZWQgY29ubmVjdGlvbiBvZiB0aGVpciBwcm9jZXNzZXMuCmZ1bmN0aW9uIEdldC1Ib3N0UGVlcnMgewogICAgJGZuX3BlZXJzID0gQCgpCiAgICAkZm5faWRzID0gQChHZXQtUHJvY2VzcyAtTmFtZSAnZWFzeXJtbS1hZ2VudCcsICdtZXNoYWdlbnQnLCAnRWFzeVBhdGNoLkFnZW50JyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IEZvckVhY2gtT2JqZWN0IHsgJF8uSWQgfSkKICAgIGlmICgkZm5faWRzLkNvdW50IC1lcSAwKSB7IHJldHVybiAkZm5fcGVlcnMgfQogICAgZm9yZWFjaCAoJGZuX2MgaW4gQChHZXQtTmV0VENQQ29ubmVjdGlvbiAtU3RhdGUgRXN0YWJsaXNoZWQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmbl9pZHMgLWNvbnRhaW5zIFtpbnRdJGZuX2MuT3duaW5nUHJvY2VzcyAtYW5kICRmbl9jLlJlbW90ZUFkZHJlc3MgLW5vdGluIEAoJzEyNy4wLjAuMScsICc6OjEnKSkgewogICAgICAgICAgICAkZm5fa2V5ID0gW3N0cmluZ10kZm5fYy5SZW1vdGVBZGRyZXNzICsgJzonICsgW3N0cmluZ10kZm5fYy5SZW1vdGVQb3J0CiAgICAgICAgICAgIGlmICgkZm5fcGVlcnMgLW5vdGNvbnRhaW5zICRmbl9rZXkpIHsgJGZuX3BlZXJzICs9ICRmbl9rZXkgfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fcGVlcnMKfQpmdW5jdGlvbiBUZXN0LVBlZXJSZWFjaChbc3RyaW5nXSRmbl9QZWVyKSB7CiAgICAkZm5faSA9ICRmbl9QZWVyLkxhc3RJbmRleE9mKCc6JykKICAgICRmbl9jbGllbnQgPSBOZXctT2JqZWN0IFN5c3RlbS5OZXQuU29ja2V0cy5UY3BDbGllbnQKICAgIHRyeSB7CiAgICAgICAgJGZuX3Rhc2sgPSAkZm5fY2xpZW50LkNvbm5lY3RBc3luYygkZm5fUGVlci5TdWJzdHJpbmcoMCwgJGZuX2kpLCBbaW50XSRmbl9QZWVyLlN1YnN0cmluZygkZm5faSArIDEpKQogICAgICAgIHJldHVybiAoJGZuX3Rhc2suV2FpdCg1MDAwKSAtYW5kICRmbl9jbGllbnQuQ29ubmVjdGVkKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfSBmaW5hbGx5IHsKICAgICAgICAkZm5fY2xpZW50LkRpc3Bvc2UoKQogICAgfQp9CiMgVHJ1ZSB3aGVuIHRoZSBjb21wdXRlciByZWFjaGVzIGF0IGxlYXN0IG9uZSBvZiBpdHMgc2VydmVyJ3MgYWRkcmVzc2VzIG5vdy4gJGZuX1RyaWVzIGlzIGhvdyBtYW55IHRpbWVzIGl0IGxvb2tzLCB0aHJlZSBzZWNvbmRzIGFwYXJ0OiByaWdodAojIGFmdGVyIGEgc3dpdGNoIGlzIG1hZGUgb3IgbW92ZWQgdGhlIGFkYXB0ZXIgdGFrZXMgYSBmZXcgc2Vjb25kcyB0byBjb21lIGJhY2ssIGFuZCBhIGxvb2sgdGhhdCBmYWlscyBhdCBvbmNlIGlzIG5vdCB0aGUgZW5kIG9mIGl0LgpmdW5jdGlvbiBUZXN0LUhvc3RSZWFjaGVzKCRmbl9QZWVycywgW2ludF0kZm5fVHJpZXMgPSAxKSB7CiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl9UcmllczsgJGZuX2krKykgewogICAgICAgIGZvcmVhY2ggKCRmbl9wZWVyIGluIEAoJGZuX1BlZXJzKSkgewogICAgICAgICAgICBpZiAoVGVzdC1QZWVyUmVhY2ggKFtzdHJpbmddJGZuX3BlZXIpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5faSAtbHQgJGZuX1RyaWVzIC0gMSkgeyBTdGFydC1TbGVlcCAtU2Vjb25kcyAzIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFRoZSBpbnRlcmZhY2VzIHRoZSBjb21wdXRlcidzIG93biBjb25uZWN0aW9ucyB0byBpdHMgc2VydmVyIGxlYXZlIGJ5LgpmdW5jdGlvbiBHZXQtUmVhY2hJbnRlcmZhY2VzKCRmbl9QZWVycykgewogICAgJGZuX291dCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3BlZXIgaW4gQCgkZm5fUGVlcnMpKSB7CiAgICAgICAgJGZuX3RleHQgPSBbc3RyaW5nXSRmbl9wZWVyCiAgICAgICAgJGZuX2FkZHJlc3MgPSAkZm5fdGV4dC5TdWJzdHJpbmcoMCwgJGZuX3RleHQuTGFzdEluZGV4T2YoJzonKSkKICAgICAgICBmb3JlYWNoICgkZm5fciBpbiBAKEZpbmQtTmV0Um91dGUgLVJlbW90ZUlQQWRkcmVzcyAkZm5fYWRkcmVzcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2l4ID0gR2V0LVByb3AgJGZuX3IgJ0ludGVyZmFjZUluZGV4JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9peCAtYW5kICRmbl9vdXQgLW5vdGNvbnRhaW5zIFtpbnRdJGZuX2l4KSB7ICRmbl9vdXQgKz0gW2ludF0kZm5faXggfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fb3V0Cn0KCiMgQW4gYWRkcmVzcyBnaXZlbiBieSBhIERIQ1Agc2VydmVyIG9uIHRoZSBpbnRlcmZhY2UuCmZ1bmN0aW9uIFRlc3QtSW50ZXJmYWNlRGhjcChbaW50XSRmbl9JZkluZGV4KSB7CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkZm5fYSAnUHJlZml4T3JpZ2luJykpIC1lcSAnZGhjcCcgLW9yIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRmbl9hICdTdWZmaXhPcmlnaW4nKSkgLWVxICdkaGNwJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIGFkZHJlc3NlcywgdGhlIGRlZmF1bHQgZ2F0ZXdheSBhbmQgdGhlIG5hbWUgc2VydmVycyBhbiBpbnRlcmZhY2Ugd2FzIHNldCB1cCB3aXRoIGJ5IGhhbmQgKElQdjQpLCBzbyB0aGF0IHRoZXkgY2FuIGJlIHB1dCBiYWNrLgpmdW5jdGlvbiBHZXQtRXh0ZXJuYWxJcENvbmZpZyhbaW50XSRmbl9JZkluZGV4KSB7CiAgICAkZm5fYWRkcmVzc2VzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1BZGRyZXNzRmFtaWx5IElQdjQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRmbl9hICdQcmVmaXhPcmlnaW4nKSkgLW5lICdtYW51YWwnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYWRkcmVzc2VzICs9ICwoW29yZGVyZWRdQHsgYWRkcmVzcyA9IFtzdHJpbmddJGZuX2EuSVBBZGRyZXNzOyBwcmVmaXggPSBbaW50XSRmbl9hLlByZWZpeExlbmd0aCB9KQogICAgfQogICAgJGZuX2dhdGV3YXkgPSAnJwogICAgZm9yZWFjaCAoJGZuX3IgaW4gQChHZXQtTmV0Um91dGUgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1EZXN0aW5hdGlvblByZWZpeCAnMC4wLjAuMC8wJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoW3N0cmluZ10kZm5fci5OZXh0SG9wIC1uZSAnMC4wLjAuMCcpIHsgJGZuX2dhdGV3YXkgPSBbc3RyaW5nXSRmbl9yLk5leHRIb3AgfQogICAgfQogICAgJGZuX2RucyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2QgaW4gQChHZXQtRG5zQ2xpZW50U2VydmVyQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUFkZHJlc3NGYW1pbHkgSVB2NCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1Qcm9wICRmbl9kICdTZXJ2ZXJBZGRyZXNzZXMnKSkgeyAkZm5fZG5zICs9IFtzdHJpbmddJGZuX3MgfQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGFkZHJlc3NlcyA9IEAoJGZuX2FkZHJlc3Nlcyk7IGdhdGV3YXkgPSAkZm5fZ2F0ZXdheTsgZG5zID0gQCgkZm5fZG5zKSB9Cn0KCiMgVGhlIFdpbmRvd3MgYWRhcHRlciBvZiBhIGhvc3QgYWRhcHRlciBvZiBhIHN3aXRjaCwgZm91bmQgYnkgd2hhdCBpdCBJUzogdGhlIGRldmljZSBHVUlEIEh5cGVyLVYgZ2l2ZXMgdGhlIGhvc3QgYWRhcHRlciBpcyB0aGUgaW50ZXJmYWNlCiMgR1VJRCBvZiBpdHMgdmlydHVhbCBFdGhlcm5ldCBhZGFwdGVyLiBUaGUgbmFtZSAidkV0aGVybmV0ICg8bmFtZT4pIiBpcyB0aGUgc2Vjb25kIGxvb2sgb25seSwgZm9yIGFuIGFkYXB0ZXIgdGhhdCBjYXJyaWVzIG5vIEdVSUQ7IGEKIyByZW5hbWVkIHZFdGhlcm5ldCBhZGFwdGVyIGlzIGZvdW5kIGJ5IGl0cyBHVUlEIGFuZCBuZXZlciBsb3N0LiAkbnVsbCB3aGVuIG5laXRoZXIgZmluZHMgaXQuCmZ1bmN0aW9uIEZpbmQtSG9zdE5pYygkZm5fQWRhcHRlcikgewogICAgJGZuX2FsbCA9IEAoR2V0LU5ldEFkYXB0ZXIgLUluY2x1ZGVIaWRkZW4gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICAkZm5fZGV2ID0gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9BZGFwdGVyICdEZXZpY2VJZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fZGV2IC1uZSAnJykgewogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluICRmbl9hbGwpIHsKICAgICAgICAgICAgaWYgKChbc3RyaW5nXShHZXQtUHJvcCAkZm5fbiAnSW50ZXJmYWNlR3VpZCcpKS5UcmltKCd7JywgJ30nKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl9kZXYpIHsgcmV0dXJuICRmbl9uIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FudCA9ICd2RXRoZXJuZXQgKCcgKyBbc3RyaW5nXSRmbl9BZGFwdGVyLk5hbWUgKyAnKScKICAgIGZvcmVhY2ggKCRmbl9uIGluICRmbl9hbGwpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX24uTmFtZSkuRXF1YWxzKCRmbl93YW50LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZm5fbiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQoKIyBUaGUgaG9zdCdzIG93biBhZGFwdGVycyBvbiBhIHN3aXRjaCAodGhlIHZpcnR1YWwgRXRoZXJuZXQgYWRhcHRlcnMgdGhlIGhvc3QgaGFzIG9uIGl0KTogdGhlIGludGVyZmFjZSBlYWNoIGlzLCBpdHMgVkxBTiBhbmQgaXRzIERIQ1AuCiMgcmVzb2x2ZWQgaXMgZmFsc2UgZm9yIGFuIGFkYXB0ZXIgd2hvc2UgaW50ZXJmYWNlIGNvdWxkIG5vdCBiZSBmb3VuZDogaXQgaXMgbmV2ZXIgbGVmdCBvdXQsIHRoZSByZWZ1c2FscyBhc2sgZm9yIGl0LgpmdW5jdGlvbiBHZXQtU3dpdGNoSG9zdEFkYXB0ZXJzKCRmbl9TdykgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGlmICgkbnVsbCAtZXEgJGZuX1N3KSB7IHJldHVybiAkZm5fcm93cyB9CiAgICAkZm5fc2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9Tdy5JZAogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1NYW5hZ2VtZW50T1MpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9hICdTd2l0Y2hJZCcpKSAtbmUgJGZuX3NpZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX21vZGUgPSAnJwogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl92bGFuID0gSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlclZsYW4gLVZNTmV0d29ya0FkYXB0ZXIgJGZuX2EgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdmxhbikgeyAkZm5fbW9kZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fdmxhbi5PcGVyYXRpb25Nb2RlIH0KICAgICAgICB9IGNhdGNoIHsgJGZuX21vZGUgPSAndW5rbm93bicgfQogICAgICAgICRmbl9pZHggPSAwCiAgICAgICAgJGZuX2huID0gRmluZC1Ib3N0TmljICRmbl9hCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faG4pIHsgJGZuX2lkeCA9IFtpbnRdJGZuX2huLmlmSW5kZXggfQogICAgICAgICRmbl9yb3dzICs9ICwoW29yZGVyZWRdQHsgbmFtZSA9IFtzdHJpbmddJGZuX2EuTmFtZTsgZGV2aWNlSWQgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2EgJ0RldmljZUlkJykpLlRyaW0oJ3snLCAnfScpLlRvTG93ZXJJbnZhcmlhbnQoKTsgaWZJbmRleCA9ICRmbl9pZHg7IHJlc29sdmVkID0gKCRmbl9pZHggLWd0IDApOyB2bGFuID0gKCRmbl9tb2RlIC1uZSAnJyAtYW5kICRmbl9tb2RlIC1uZSAndW50YWdnZWQnKTsgZGhjcCA9ICgkZm5faWR4IC1ndCAwIC1hbmQgKFRlc3QtSW50ZXJmYWNlRGhjcCAkZm5faWR4KSkgfSkKICAgIH0KICAgIHJldHVybiAkZm5fcm93cwp9CgojIFdoZXRoZXIgdGhlIGFkYXB0ZXIgaXMgcGFydCBvZiBhIHRlYW0sIG9yIHRoZSBzd2l0Y2ggaXMgdGVhbWVkIChhIHN3aXRjaC1lbWJlZGRlZCB0ZWFtLCBvciBtb3JlIHRoYW4gb25lIGFkYXB0ZXIpLgpmdW5jdGlvbiBUZXN0LU5pY1RlYW1lZCgkZm5fTmljLCAkZm5fU3cpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX05pYykgewogICAgICAgICRmbl9kZXNjID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX05pYyAnSW50ZXJmYWNlRGVzY3JpcHRpb24nKQogICAgICAgICRmbl9tZW1iZXJzID0gQCgpCiAgICAgICAgdHJ5IHsgJGZuX21lbWJlcnMgPSBAKEdldC1OZXRMYmZvVGVhbU1lbWJlciAtRXJyb3JBY3Rpb24gU3RvcCkgfSBjYXRjaCB7ICRmbl9tZW1iZXJzID0gQCgpIH0KICAgICAgICBmb3JlYWNoICgkZm5fbSBpbiAkZm5fbWVtYmVycykgewogICAgICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9tICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpKS5FcXVhbHMoJGZuX2Rlc2MsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICB9CiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9TdykgewogICAgICAgIGlmICgoR2V0LVByb3AgJGZuX1N3ICdFbWJlZGRlZFRlYW1pbmdFbmFibGVkJykgLWVxICR0cnVlKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKEAoR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb25zJykuQ291bnQgLWd0IDEpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQoKIyBXaGF0IGRlY2lkZXMgd2hldGhlciB0aGUgY2hhbmdlIG1heSBiZSBtYWRlLiAkZm5fTmljIGlzIHRoZSBhZGFwdGVyIHRoYXQgd2lsbCBiZSBib3VuZCAob3IgJG51bGwpLCAkZm5fU3cgdGhlIHN3aXRjaCB0aGF0IGlzIGNoYW5nZWQgKG9yCiMgJG51bGwgb24gYSBjcmVhdGlvbikuIFRoZSBpbnRlcmZhY2VzIGEgY2hhbmdlICJhZmZlY3RzIiBhcmUgdGhlIGFkYXB0ZXIncyBhbmQgdGhlIGhvc3QncyBvd24gYWRhcHRlcnMgb24gdGhlIHN3aXRjaC4KZnVuY3Rpb24gR2V0LUV4dGVybmFsRmFjdHMoJGZuX05pYywgJGZuX1N3KSB7CiAgICAkZm5fYWZmZWN0ZWQgPSBAKCkKICAgICRmbl91bnJlc29sdmVkID0gMAogICAgJGZuX2RoY3AgPSAkZmFsc2UKICAgICRmbl92bGFuID0gJGZhbHNlCiAgICBpZiAoJG51bGwgLW5lICRmbl9OaWMpIHsKICAgICAgICAkZm5fYWZmZWN0ZWQgKz0gW2ludF0kZm5fTmljLmlmSW5kZXgKICAgICAgICBpZiAoW2ludF0oR2V0LVByb3AgJGZuX05pYyAnVmxhbklEJykgLWd0IDApIHsgJGZuX3ZsYW4gPSAkdHJ1ZSB9CiAgICAgICAgaWYgKFRlc3QtSW50ZXJmYWNlRGhjcCAoW2ludF0kZm5fTmljLmlmSW5kZXgpKSB7ICRmbl9kaGNwID0gJHRydWUgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtU3dpdGNoSG9zdEFkYXB0ZXJzICRmbl9TdykpIHsKICAgICAgICBpZiAoW2ludF0kZm5faC5pZkluZGV4IC1ndCAwKSB7ICRmbl9hZmZlY3RlZCArPSBbaW50XSRmbl9oLmlmSW5kZXggfSBlbHNlIHsgJGZuX3VucmVzb2x2ZWQrKyB9CiAgICAgICAgaWYgKCRmbl9oLnZsYW4pIHsgJGZuX3ZsYW4gPSAkdHJ1ZSB9CiAgICAgICAgaWYgKCRmbl9oLmRoY3ApIHsgJGZuX2RoY3AgPSAkdHJ1ZSB9CiAgICB9CiAgICAkZm5fcGVlcnMgPSBAKEdldC1Ib3N0UGVlcnMpCiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBjbHVzdGVyID0gKFRlc3QtQ2x1c3Rlck5vZGUpCiAgICAgICAgdGVhbWVkID0gKFRlc3QtTmljVGVhbWVkICRmbl9OaWMgJGZuX1N3KQogICAgICAgIHZsYW4gPSAkZm5fdmxhbgogICAgICAgIGRoY3AgPSAkZm5fZGhjcAogICAgICAgIG1hbmFnZW1lbnRPcyA9ICgkbnVsbCAtZXEgJGZuX1N3IC1vciAoR2V0LVByb3AgJGZuX1N3ICdBbGxvd01hbmFnZW1lbnRPUycpIC1lcSAkdHJ1ZSkKICAgICAgICBwZWVycyA9IEAoJGZuX3BlZXJzKQogICAgICAgIHJlYWNoID0gQChHZXQtUmVhY2hJbnRlcmZhY2VzICRmbl9wZWVycykKICAgICAgICBhZmZlY3RlZCA9IEAoJGZuX2FmZmVjdGVkKQogICAgICAgIHVucmVzb2x2ZWQgPSAkZm5fdW5yZXNvbHZlZAogICAgfQp9CgojIFRoZSByZWZ1c2FscywgaW4gdGhpcyBvcmRlciwgZWFjaCBtYWRlIGJlZm9yZSBhbnl0aGluZyBpcyBhcm1lZCBvciBjaGFuZ2VkLiBBIGNoYW5nZSBvZiBhIG5hbWUgb3Igbm90ZXMgb25seSAoJGZuX05ldHdvcmsgZmFsc2UpIGNhbm5vdAojIG1vdmUgdGhlIGhvc3QncyBhZGRyZXNzIG9yIGl0cyByb3V0ZSwgc28gaXQgaXMgcmVmdXNlZCBvbmx5IG9uIGEgY2x1c3RlciBub2RlIG9yIGEgdGVhbWVkIHN3aXRjaC4KZnVuY3Rpb24gQXNzZXJ0LUV4dGVybmFsU2FmZSgkZm5fRmFjdHMsIFtib29sXSRmbl9OZXR3b3JrKSB7CiAgICBpZiAoJGZuX0ZhY3RzLmNsdXN0ZXIpIHsgU3RvcC1XaXRoICdjbHVzdGVyZWRfaG9zdCcgJ1RoaXMgY29tcHV0ZXIgaXMgYSBjbHVzdGVyIG5vZGUsIHdoZXJlIGEgc3dpdGNoIG11c3QgYmUgdGhlIHNhbWUgb24gZXZlcnkgbm9kZS4gQ2hhbmdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmICgkZm5fRmFjdHMudGVhbWVkKSB7IFN0b3AtV2l0aCAnbmljX3RlYW1lZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgaXMgcGFydCBvZiBhIHRlYW0sIG9yIHRoZSBzd2l0Y2ggaXMgdGVhbWVkLiBBIHRlYW0gaXMgbm90IGNoYW5nZWQgaGVyZS4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmICgtbm90ICRmbl9OZXR3b3JrKSB7IHJldHVybiB9CiAgICBpZiAoJGZuX0ZhY3RzLnZsYW4pIHsgU3RvcC1XaXRoICdtYW5hZ2VtZW50X3ZsYW4nICdUaGUgaG9zdCcncyBvd24gYWRkcmVzcyBpcyBvbiBhIFZMQU4uIEEgc3dpdGNoIHRoYXQgdGFrZXMgdGhhdCBhZGFwdGVyIGNhbiBjdXQgdGhlIGhvc3Qgb2ZmIGl0cyBuZXR3b3JrLCBzbyBpdCBpcyBub3QgY2hhbmdlZCBoZXJlLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgaWYgKCRmbl9GYWN0cy5kaGNwKSB7IFN0b3AtV2l0aCAnbWFuYWdlbWVudF9kaGNwJyAnVGhlIGhvc3QnJ3Mgb3duIGFkZHJlc3MgY29tZXMgZnJvbSBhIERIQ1Agc2VydmVyLiBBIHN3aXRjaCB0aGF0IHRha2VzIHRoYXQgYWRhcHRlciBjYW4gY2hhbmdlIHRoZSBhZGRyZXNzLCBzbyBpdCBpcyBub3QgY2hhbmdlZCBoZXJlLiBHaXZlIHRoZSBhZGFwdGVyIGEgZml4ZWQgYWRkcmVzcywgb3IgdXNlIGFub3RoZXIgYWRhcHRlci4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmICgtbm90ICRmbl9GYWN0cy5tYW5hZ2VtZW50T3MpIHsgU3RvcC1XaXRoICdtYW5hZ2VtZW50X29zX29mZicgJ1RoZSBzd2l0Y2ggaXMgbm90IHNoYXJlZCB3aXRoIHRoZSBob3N0LiBBIHN3aXRjaCBvZiB0aGF0IGtpbmQgaXMgbm90IGNoYW5nZWQgaGVyZS4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmIChAKCRmbl9GYWN0cy5wZWVycykuQ291bnQgLWVxIDApIHsgU3RvcC1XaXRoICdyZWFjaF91bmtub3duJyAnVGhlIGNvbXB1dGVyIGNhbm5vdCBzYXkgd2hpY2ggbmV0d29yayBhZGFwdGVyIHJlYWNoZXMgdGhlIEVhc3lSTU0gc2VydmVyLCBzbyBpdCBjYW5ub3QgdGVsbCB3aGV0aGVyIHRoZSBjaGFuZ2Ugd291bGQgY3V0IGl0IG9mZi4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICMgYSByb3V0ZSB0aGF0IGNhbm5vdCBiZSByZWFkLCBvciBhIGhvc3QgYWRhcHRlciB3aG9zZSBpbnRlcmZhY2UgY2Fubm90IGJlIGZvdW5kLCBpcyBub3QgInNhZmUiOiB0aGUgY2hhbmdlIGlzIG5vdCBtYWRlIG9uIGEgZ3Vlc3MKICAgIGlmIChAKCRmbl9GYWN0cy5yZWFjaCkuQ291bnQgLWVxIDApIHsgU3RvcC1XaXRoICdyZWFjaF91bmtub3duJyAnVGhlIGNvbXB1dGVyIGtub3dzIGl0cyBjb25uZWN0aW9ucyB0byB0aGUgRWFzeVJNTSBzZXJ2ZXIgYnV0IGNhbm5vdCByZWFkIHdoaWNoIG5ldHdvcmsgYWRhcHRlciB0aGV5IGxlYXZlIGJ5LCBzbyBpdCBjYW5ub3QgdGVsbCB3aGV0aGVyIHRoZSBjaGFuZ2Ugd291bGQgY3V0IGl0IG9mZi4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgIGlmIChbaW50XSRmbl9GYWN0cy51bnJlc29sdmVkIC1ndCAwKSB7IFN0b3AtV2l0aCAncmVhY2hfdW5rbm93bicgJ1RoZSBjb21wdXRlciBjYW5ub3QgdGVsbCB3aGljaCBuZXR3b3JrIGludGVyZmFjZSBvbmUgb2YgdGhlIHN3aXRjaCcncyBvd24gYWRhcHRlcnMgaXMsIHNvIGl0IGNhbm5vdCB0ZWxsIHdoZXRoZXIgdGhlIGNoYW5nZSB3b3VsZCBjdXQgaXQgb2ZmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgZm9yZWFjaCAoJGZuX2kgaW4gQCgkZm5fRmFjdHMucmVhY2gpKSB7CiAgICAgICAgaWYgKEAoJGZuX0ZhY3RzLmFmZmVjdGVkKSAtY29udGFpbnMgW2ludF0kZm5faSkgeyBTdG9wLVdpdGggJ3JlYWNoZWRfb3Zlcl9uaWMnICdUaGlzIGNvbXB1dGVyIHJlYWNoZXMgRWFzeVJNTSBvdmVyIHRoZSBuZXR3b3JrIGFkYXB0ZXIgdGhhdCB0aGUgY2hhbmdlIG1vdmVzLiBVc2UgYW5vdGhlciBhZGFwdGVyLCBvciBjaGFuZ2UgaXQgZnJvbSB0aGUgY29tcHV0ZXIgaXRzZWxmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgfQp9CgojIC0tLS0gd2hhdCBpcyBzYXZlZCBiZWZvcmUgdGhlIGNoYW5nZSwgYW5kIHdoYXQgdGhlIGNoYW5nZSBuZWVkcyB0byBiZSBwdXQgYmFjayAtLS0tCiMgT25lIGFkYXB0ZXIncyByZWNvcmQ6IHRoZSBhZGFwdGVyIGJ5IGl0cyBHVUlEIGFuZCBpdHMgbmFtZSB0byBIeXBlci1WLCB3aGV0aGVyIGEgc3dpdGNoIGhvbGRzIGl0IG5vdywgYW5kIHRoZSBhZGRyZXNzZXMgaXQgd2FzIHNldCB1cCB3aXRoLgpmdW5jdGlvbiBOZXctRXh0ZXJuYWxOaWNSZWNvcmQoJGZuX05pYykgewogICAgJGZuX2Rlc2MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fTmljICdJbnRlcmZhY2VEZXNjcmlwdGlvbicpCiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBndWlkID0gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9OaWMgJ0ludGVyZmFjZUd1aWQnKSkuVHJpbSgneycsICd9JykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgZGVzYyA9ICRmbl9kZXNjCiAgICAgICAgZnJlZSA9IChAKEdldC1Td2l0Y2hlc09uTmljICRmbl9kZXNjKS5Db3VudCAtZXEgMCkKICAgICAgICBpcCA9IChHZXQtRXh0ZXJuYWxJcENvbmZpZyAoW2ludF0kZm5fTmljLmlmSW5kZXgpKQogICAgfQp9CiMgJGZuX1N3IGlzIHRoZSBzd2l0Y2ggYXMgaXQgaXMgYmVmb3JlIChvciAkbnVsbCksICRmbl9OaWMgdGhlIGFkYXB0ZXIgdGhhdCB3aWxsIGJlIGJvdW5kIChvciAkbnVsbCkuIFNtYWxsIGFuZCBwbGFpbjogaXQgaXMga2VwdCBpbiB0aGUgcmVjb3JkLgpmdW5jdGlvbiBOZXctRXh0ZXJuYWxTYXZlZChbc3RyaW5nXSRmbl9BY3Rpb24sICRmbl9TdywgJGZuX05pYywgJGZuX0ZhY3RzLCBbc3RyaW5nXSRmbl9OZXdOYW1lKSB7CiAgICAkZm5faWRzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgeyAkZm5faWRzICs9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpIH0KICAgICRmbl9uaWNzID0gQCgpCiAgICBpZiAoJG51bGwgLW5lICRmbl9OaWMpIHsgJGZuX25pY3MgKz0gLChOZXctRXh0ZXJuYWxOaWNSZWNvcmQgJGZuX05pYykgfQogICAgJGZuX2hvc3RJcHMgPSBAKCkKICAgIGlmICgkbnVsbCAtbmUgJGZuX1N3KSB7CiAgICAgICAgJGZuX29sZCA9IEZpbmQtTmljQnlEZXNjcmlwdGlvbiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCAoJG51bGwgLWVxICRmbl9OaWMgLW9yIChbc3RyaW5nXSRmbl9vbGQuSW50ZXJmYWNlRGVzY3JpcHRpb24pIC1uZSAoW3N0cmluZ10kZm5fTmljLkludGVyZmFjZURlc2NyaXB0aW9uKSkpIHsgJGZuX25pY3MgKz0gLChOZXctRXh0ZXJuYWxOaWNSZWNvcmQgJGZuX29sZCkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LVN3aXRjaEhvc3RBZGFwdGVycyAkZm5fU3cpKSB7CiAgICAgICAgICAgIGlmIChbaW50XSRmbl9oLmlmSW5kZXggLWxlIDApIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5faG9zdElwcyArPSAsKFtvcmRlcmVkXUB7IG5hbWUgPSBbc3RyaW5nXSRmbl9oLm5hbWU7IGRldmljZUlkID0gW3N0cmluZ10kZm5faC5kZXZpY2VJZDsgaXAgPSAoR2V0LUV4dGVybmFsSXBDb25maWcgKFtpbnRdJGZuX2guaWZJbmRleCkpIH0pCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAga2luZCA9ICdleHRlcm5hbF9zd2l0Y2gnCiAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgIGV4aXN0aW5nSWRzID0gQCgkZm5faWRzKQogICAgICAgIHN3aXRjaCA9IChHZXQtRXh0ZXJuYWxTd2l0Y2hTdGF0ZSAkZm5fU3cpCiAgICAgICAgbmV3TmFtZSA9ICRmbl9OZXdOYW1lCiAgICAgICAgY3JlYXRlZElkID0gJycKICAgICAgICBuaWNzID0gQCgkZm5fbmljcykKICAgICAgICBob3N0SXBzID0gQCgkZm5faG9zdElwcykKICAgICAgICBwZWVycyA9IEAoJGZuX0ZhY3RzLnBlZXJzKQogICAgfQp9CgojIFdyaXRlcyBvbmUgbW9yZSB2YWx1ZSBpbnRvIHRoZSBzYXZlZCBzdGF0ZSBvZiB0aGUgb3BlbiBjaGFuZ2UsIHVuZGVyIHRoZSBjaGFuZ2UgbG9jaywgd2hpbGUgdGhlIGNoYW5nZSBpcyBhcm1lZC4KZnVuY3Rpb24gU2V0LUNoYW5nZVNhdmVkVmFsdWUoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fTmFtZSwgJGZuX1ZhbHVlKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSAtb3IgW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykgLW5lICdhcm1lZCcpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UucmV2ZXJ0LnNhdmVkICRmbl9OYW1lICRmbl9WYWx1ZQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgIHJldHVybiAkdHJ1ZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQp9CgojIEFybXMgdGhlIHdheSBiYWNrIGJlZm9yZSBhbnl0aGluZyBpcyBhbHRlcmVkIChob3N0cnVuIEluc3RhbGwtQ2hhbmdlUmV2ZXJ0KTogdGhlIHNhdmVkIHN0YXRlIGlzIHdyaXR0ZW4sIGEgU1lTVEVNIHRhc2sgaXMgc2V0IHRvIHB1dAojIGl0IGJhY2sgYXQgdGhlIGRlYWRsaW5lLCBhbmQgdGhlIGRyeSBydW4gcHJvdmVzIHRoZSB0YXNrIGNhbi4gQW55IHJlZnVzYWwgbGVhdmVzIHRoZSBjb21wdXRlciBhcyBpdCB3YXMuIFRoZSBydW5uZXIncyB0ZXh0IGFuZAojIFNIQS0yNTYgY29tZSBmcm9tIHRoZSBzY3JpcHQgdGhhdCBjYWxscyAodGhleSBhcmUgaXRzIGNvbnN0YW50cykuCmZ1bmN0aW9uIE9wZW4tRXh0ZXJuYWxDaGFuZ2UoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbaW50XSRmbl9XaW5kb3csICRmbl9TYXZlZCwgW3N0cmluZ1tdXSRmbl9TZXR0bGVkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEpIHsKICAgICRmbl9yID0gSW5zdGFsbC1DaGFuZ2VSZXZlcnQgJGZuX09wSWQgJ2h5cGVydicgJGZuX0FjdGlvbiAkZm5fV2luZG93ICRmbl9TYXZlZCBAKCd2bW1zJykgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU2V0dGxlZAogICAgaWYgKC1ub3QgJGZuX3Iub2spIHsKICAgICAgICBpZiAoJGZuX3IuY29kZSAtZXEgJ3JldmVydF9wZW5kaW5nJykgeyBTdG9wLVdpdGggJ3JldmVydF9wZW5kaW5nJyAnVGhpcyBjb21wdXRlciBoYXMgYSBjaGFuZ2UgdGhhdCBpcyBub3QgeWV0IGtlcHQuIEtlZXAgaXQgb3IgcHV0IGl0IGJhY2sgZmlyc3QuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJyB9CiAgICAgICAgaWYgKCRmbl9yLmNvZGUgLWVxICdhbHJlYWR5X3N0YXJ0ZWQnKSB7IFN0b3AtV2l0aCAnYWxyZWFkeV9zdGFydGVkJyAnVGhpcyBjaGFuZ2Ugd2FzIHN0YXJ0ZWQgYWxyZWFkeS4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICAgICAkZm5fd2h5ID0gW3N0cmluZ10kZm5fci5yZWFzb24KICAgICAgICBpZiAoW3N0cmluZ10kZm5fci5kZXRhaWwgLW5lICcnKSB7ICRmbl93aHkgPSAkZm5fd2h5ICsgJzogJyArIFtzdHJpbmddJGZuX3IuZGV0YWlsIH0KICAgICAgICBTdG9wLVdpdGggJ3JldmVydF91bmF2YWlsYWJsZScgKCdUaGUgY2hhbmdlIGNhbm5vdCBiZSBtYWRlIHNhZmUgb24gdGhpcyBjb21wdXRlciAoJyArICRmbl93aHkgKyAnKSwgc28gaXQgd2FzIG5vdCBtYWRlLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgb3BJZCA9ICRmbl9PcElkOyBzdGF0ZSA9ICdhcm1lZCc7IGRlYWRsaW5lVXRjID0gW3N0cmluZ10kZm5fci5kZWFkbGluZVV0Yzsgd2luZG93U2Vjb25kcyA9ICRmbl9XaW5kb3cgfQp9CiMgQSBjaGFuZ2UgdGhhdCBmYWlsZWQgYWZ0ZXIgaXQgd2FzIGFybWVkIGlzIHB1dCBiYWNrIGF0IG9uY2UsIHdpdGhvdXQgd2FpdGluZyBmb3IgdGhlIGRlYWRsaW5lLgpmdW5jdGlvbiBTdG9wLUV4dGVybmFsRmFpbGVkKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX01lc3NhZ2UpIHsKICAgIHRyeSB7ICRudWxsID0gSW52b2tlLUNoYW5nZVJldmVydE5vdyAkZm5fT3BJZCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBTdG9wLVdpdGggJ2NoYW5nZV9mYWlsZWQnICgnVGhlIGNoYW5nZSBmYWlsZWQgYW5kIGlzIGJlaW5nIHB1dCBiYWNrOiAnICsgJGZuX01lc3NhZ2UpCn0KIyBBIHN3aXRjaCBhcyB0aGUgY2hhbmdlIGxlZnQgaXQsIHJlYWQgYnkgaXRzIElEOiBpdHMgdHlwZSwgaXRzIGFkYXB0ZXIgYW5kIGl0cyBzaGFyaW5nIHdpdGggdGhlIGhvc3QuCmZ1bmN0aW9uIEFzc2VydC1FeHRlcm5hbEFwcGxpZWQoJGZuX1N3LCBbc3RyaW5nXSRmbl9UeXBlLCBbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fU3cuU3dpdGNoVHlwZSkgLW5lICRmbl9UeXBlKSB7IHRocm93ICdIeXBlci1WIGRpZCBub3QgY2hhbmdlIHRoZSB0eXBlIG9mIHRoZSBzd2l0Y2guJyB9CiAgICBpZiAoJGZuX1R5cGUgLWVxICdleHRlcm5hbCcpIHsKICAgICAgICBpZiAoLW5vdCAoW3N0cmluZ10oR2V0LVByb3AgJGZuX1N3ICdOZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24nKSkuRXF1YWxzKCRmbl9EZXNjLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHRocm93ICdIeXBlci1WIGRpZCBub3QgYmluZCB0aGUgc3dpdGNoIHRvIHRoZSBhZGFwdGVyLicgfQogICAgICAgIGlmICgoR2V0LVByb3AgJGZuX1N3ICdBbGxvd01hbmFnZW1lbnRPUycpIC1uZSAkdHJ1ZSkgeyB0aHJvdyAnVGhlIHN3aXRjaCBpcyBub3Qgc2hhcmVkIHdpdGggdGhlIGhvc3QuJyB9CiAgICB9Cn0KIyBBIHN3aXRjaCBieSBpdHMgSUQgZm9yIHRoZSBjb2RlIHRoYXQgcnVucyBhZnRlciB0aGUgY2hhbmdlIGlzIGFybWVkIChhbmQgZm9yIHRoZSB3YXkgYmFjayk6IGEgc3dpdGNoIHRoYXQgaXMgbm90IHRoZXJlIFRIUk9XUywgc28gdGhhdCB0aGUKIyBjYWxsZXIncyBjYXRjaCBwdXRzIHRoZSBjaGFuZ2UgYmFjayBhdCBvbmNlLiBHZXQtVGFyZ2V0U3dpdGNoIGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCBhbmQgZXhpdCBjb2RlIDAsIHdoaWNoIHdvdWxkIHNraXAgdGhhdC4KZnVuY3Rpb24gR2V0LUFybWVkU3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyB0aHJvdyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZS4nIH0KICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyB0aHJvdyAnVGhlIHZpcnR1YWwgc3dpdGNoIGlzIG5vdCB0aGVyZS4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQojIFdhaXRzIGZvciB0aGUgc3dpdGNoIHRvIHNob3cgYSB0eXBlIChIeXBlci1WIGFuc3dlcnMgYmVmb3JlIGl0IGhhcyBmaW5pc2hlZCksIHRoZW4gcmV0dXJucyBpdC4gQSBzd2l0Y2ggdGhhdCBuZXZlciBzaG93cyB1cCB0aHJvd3MuCmZ1bmN0aW9uIEdldC1TZXR0bGVkU3dpdGNoKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9UeXBlLCBbc3RyaW5nXSRmbl9EZXNjKSB7CiAgICAkZm5fc3cgPSAkbnVsbAogICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAyMDsgJGZuX2krKykgewogICAgICAgICRmbl9zdyA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX3N3ID0gR2V0LUFybWVkU3dpdGNoICRmbl9JZCB9IGNhdGNoIHsgJGZuX3N3ID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N3KSB7IFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwOyBjb250aW51ZSB9CiAgICAgICAgJGZuX2dvb2QgPSAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3cuU3dpdGNoVHlwZSkgLWVxICRmbl9UeXBlKQogICAgICAgIGlmICgkZm5fZ29vZCAtYW5kICRmbl9UeXBlIC1lcSAnZXh0ZXJuYWwnKSB7ICRmbl9nb29kID0gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9uJykpLkVxdWFscygkZm5fRGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSB9CiAgICAgICAgaWYgKCRmbl9nb29kKSB7IGJyZWFrIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgfQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3cpIHsgdGhyb3cgJ1RoZSB2aXJ0dWFsIHN3aXRjaCBpcyBub3QgdGhlcmUuJyB9CiAgICByZXR1cm4gJGZuX3N3Cn0KCiMgLS0tLSB0aGUgd2F5IGJhY2sgKHdoYXQgdGhlIFNZU1RFTSB0YXNrIHJ1bnMpIC0tLS0KIyBQdXRzIGFuIGFkYXB0ZXIncyBvciBhIGhvc3QgYWRhcHRlcidzIGhhbmQtbWFkZSBhZGRyZXNzZXMgYmFjayB3aGVyZSB0aGV5IGFyZSBtaXNzaW5nLiBSZXR1cm5zIHRoZSBlcnJvcnMuCmZ1bmN0aW9uIFJlc3RvcmUtSXBDb25maWcoW2ludF0kZm5fSWZJbmRleCwgJGZuX0lwKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICBpZiAoJGZuX0lmSW5kZXggLWxlIDAgLW9yICRudWxsIC1lcSAkZm5fSXApIHsgcmV0dXJuICRmbl9lcnJvcnMgfQogICAgJGZuX2hhdmUgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LU5ldElQQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLUFkZHJlc3NGYW1pbHkgSVB2NCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJGZuX2hhdmVbW3N0cmluZ10kZm5fYS5JUEFkZHJlc3NdID0gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQCgkZm5fSXAuYWRkcmVzc2VzKSkgewogICAgICAgIGlmICgkZm5faGF2ZS5Db250YWluc0tleShbc3RyaW5nXSRmbl9hLmFkZHJlc3MpKSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgeyAkbnVsbCA9IE5ldy1OZXRJUEFkZHJlc3MgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1JUEFkZHJlc3MgKFtzdHJpbmddJGZuX2EuYWRkcmVzcykgLVByZWZpeExlbmd0aCAoW2ludF0kZm5fYS5wcmVmaXgpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5fZXJyb3JzICs9ICgnYWRkcmVzcyAnICsgW3N0cmluZ10kZm5fYS5hZGRyZXNzICsgJyBub3QgcHV0IGJhY2s6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgfQogICAgaWYgKFtzdHJpbmddJGZuX0lwLmdhdGV3YXkgLW5lICcnKSB7CiAgICAgICAgJGZuX2hhdmVHYXRld2F5ID0gQChHZXQtTmV0Um91dGUgLUludGVyZmFjZUluZGV4ICRmbl9JZkluZGV4IC1EZXN0aW5hdGlvblByZWZpeCAnMC4wLjAuMC8wJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uTmV4dEhvcCAtZXEgW3N0cmluZ10kZm5fSXAuZ2F0ZXdheSB9KS5Db3VudCAtZ3QgMAogICAgICAgIGlmICgtbm90ICRmbl9oYXZlR2F0ZXdheSkgewogICAgICAgICAgICB0cnkgeyAkbnVsbCA9IE5ldy1OZXRSb3V0ZSAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLURlc3RpbmF0aW9uUHJlZml4ICcwLjAuMC4wLzAnIC1OZXh0SG9wIChbc3RyaW5nXSRmbl9JcC5nYXRld2F5KSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2Vycm9ycyArPSAoJ2dhdGV3YXkgJyArIFtzdHJpbmddJGZuX0lwLmdhdGV3YXkgKyAnIG5vdCBwdXQgYmFjazogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAgICAgfQogICAgfQogICAgaWYgKEAoJGZuX0lwLmRucykuQ291bnQgLWd0IDApIHsKICAgICAgICB0cnkgeyBTZXQtRG5zQ2xpZW50U2VydmVyQWRkcmVzcyAtSW50ZXJmYWNlSW5kZXggJGZuX0lmSW5kZXggLVNlcnZlckFkZHJlc3NlcyBAKCRmbl9JcC5kbnMgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9lcnJvcnMgKz0gKCduYW1lIHNlcnZlcnMgbm90IHB1dCBiYWNrOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoJGZuX0lwLmFkZHJlc3NlcykpIHsKICAgICAgICBpZiAoQChHZXQtTmV0SVBBZGRyZXNzIC1JbnRlcmZhY2VJbmRleCAkZm5fSWZJbmRleCAtSVBBZGRyZXNzIChbc3RyaW5nXSRmbl9hLmFkZHJlc3MpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyAkZm5fZXJyb3JzICs9ICgnYWRkcmVzcyAnICsgW3N0cmluZ10kZm5fYS5hZGRyZXNzICsgJyBpcyBub3QgdGhlcmUgYWZ0ZXIgdGhlIHJlc3RvcmUnKSB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Vycm9ycwp9CgojIEEgY3JlYXRpb24gaXMgdW5kb25lIGJ5IHJlbW92aW5nIHdoYXQgaXQgbWFkZTogdGhlIHN3aXRjaCBmb3VuZCBieSB0aGUgSUQgdGhlIHNjcmlwdCByZWNvcmRlZCwgYW5kIGFsc28gYW55IHN3aXRjaCB0aGF0IGRpZCBub3QgZXhpc3QKIyBhdCBhcm1pbmcgYW5kIGhvbGRzIHRoZSBhZGFwdGVyIG9yIGhhcyB0aGUgbmV3IG5hbWUgKHRoZSBzY3JpcHQgbWF5IGhhdmUgYmVlbiBjdXQgYmVmb3JlIGl0IHJlY29yZGVkIHRoZSBJRCkuCmZ1bmN0aW9uIFJlc3RvcmUtRXh0ZXJuYWxDcmVhdGUoJGZuX1NhdmVkKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICAkZm5fZXhpc3RpbmcgPSBAKEdldC1Qcm9wICRmbl9TYXZlZCAnZXhpc3RpbmdJZHMnIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfIH0pCiAgICAkZm5fY3JlYXRlZElkID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1NhdmVkICdjcmVhdGVkSWQnKQogICAgJGZuX25ld05hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fU2F2ZWQgJ25ld05hbWUnKQogICAgJGZuX2Rlc2NzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1Qcm9wICRmbl9TYXZlZCAnbmljcycpKSB7ICRmbl9kZXNjcyArPSBbc3RyaW5nXSRmbl9uLmRlc2MgfQogICAgJGZuX21hZGUgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zdyBpbiBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fc3cuSWQKICAgICAgICBpZiAoJGZuX2V4aXN0aW5nIC1jb250YWlucyAkZm5faWQpIHsgY29udGludWUgfQogICAgICAgICMgdGhlIElEIHRoZSBzY3JpcHQgcmVjb3JkZWQgaXMgdGhlIG9uZSBzd2l0Y2ggdGhpcyB1bmRvZXM7IG9ubHkgd2hlbiB0aGUgc2NyaXB0IHdhcyBjdXQgYmVmb3JlIGl0IHJlY29yZGVkIHRoZSBJRCBpcyBhIHN3aXRjaCB0aGF0CiAgICAgICAgIyBpcyBuZXcgc2luY2UgYXJtaW5nIGFuZCBoYXMgdGhlIG5ldyBuYW1lLCBvciBob2xkcyB0aGUgYWRhcHRlciwgdGFrZW4gZm9yIGl0CiAgICAgICAgJGZuX2hpdCA9ICgkZm5fY3JlYXRlZElkIC1uZSAnJyAtYW5kICRmbl9pZCAtZXEgJGZuX2NyZWF0ZWRJZCkKICAgICAgICBpZiAoJGZuX2NyZWF0ZWRJZCAtZXEgJycpIHsKICAgICAgICAgICAgaWYgKCRmbl9uZXdOYW1lIC1uZSAnJyAtYW5kIChbc3RyaW5nXSRmbl9zdy5OYW1lKS5FcXVhbHMoJGZuX25ld05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgJGZuX2hpdCA9ICR0cnVlIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX2Rlc2NzKSB7IGlmIChUZXN0LVN3aXRjaE9uTmljICRmbl9zdyAkZm5fZCkgeyAkZm5faGl0ID0gJHRydWUgfSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5faGl0KSB7ICRmbl9tYWRlWyRmbl9pZF0gPSAkZm5fc3cgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoJGZuX21hZGUuS2V5cykpIHsKICAgICAgICB0cnkgeyBIeXBlci1WXFJlbW92ZS1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX21hZGVbJGZuX2lkXSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9lcnJvcnMgKz0gKCdzd2l0Y2ggJyArICRmbl9pZCArICcgd2FzIG5vdCByZW1vdmVkOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKCRmbl9tYWRlLktleXMpKSB7CiAgICAgICAgaWYgKEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkIChbZ3VpZF0kZm5faWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyAkZm5fZXJyb3JzICs9ICgnc3dpdGNoICcgKyAkZm5faWQgKyAnIGlzIHN0aWxsIHRoZXJlIGFmdGVyIHRoZSByZXN0b3JlJykgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX2Rlc2NzKSB7CiAgICAgICAgaWYgKEAoR2V0LVN3aXRjaGVzT25OaWMgJGZuX2QpLkNvdW50IC1ndCAwKSB7ICRmbl9lcnJvcnMgKz0gKCdhZGFwdGVyICcgKyAkZm5fZCArICcgaXMgc3RpbGwgaGVsZCBieSBhIHN3aXRjaCBhZnRlciB0aGUgcmVzdG9yZScpIH0KICAgIH0KICAgIHJldHVybiAkZm5fZXJyb3JzCn0KCiMgQSBjaGFuZ2Ugb3IgYSByZW1vdmFsIG9mIGEgc3dpdGNoIHRoYXQgZXhpc3RlZCBpcyB1bmRvbmUgYnkgbWFraW5nIHRoYXQgc3dpdGNoIGFzIGl0IHdhczogcmVhZCBiYWNrIGJ5IGl0cyBJRCwgYW5kIGJ5IHRoZSBhZGFwdGVyIGl0IGhlbGQKIyAoYSBzd2l0Y2ggdGhhdCB3YXMgcmVtb3ZlZCBoYXMgYSBuZXcgSUQgd2hlbiBpdCBpcyBtYWRlIGFnYWluLCBhbmQgYSBzd2l0Y2ggY2hhbmdlZCBoYWxmIHdheSBtYXkgaG9sZCB0aGUgYWRhcHRlciB3aXRob3V0IGJlaW5nIGV4dGVybmFsKS4KZnVuY3Rpb24gUmVzdG9yZS1FeHRlcm5hbEV4aXN0aW5nKCRmbl9TYXZlZCkgewogICAgJGZuX2Vycm9ycyA9IEAoKQogICAgJGZuX2JlZm9yZSA9IEdldC1Qcm9wICRmbl9TYXZlZCAnc3dpdGNoJwogICAgaWYgKCRudWxsIC1lcSAkZm5fYmVmb3JlKSB7IHJldHVybiBAKCd0aGUgc2F2ZWQgc3RhdGUgaGFzIG5vIHN3aXRjaCcpIH0KICAgICRmbl9pZCA9IFtzdHJpbmddJGZuX2JlZm9yZS5pZAogICAgJGZuX3R5cGUgPSBbc3RyaW5nXSRmbl9iZWZvcmUudHlwZQogICAgJGZuX2Rlc2MgPSBbc3RyaW5nXSRmbl9iZWZvcmUubmljRGVzYwogICAgJGZuX3N3ID0gJG51bGwKICAgICRmbl9ieUlkID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgKFtndWlkXSRmbl9pZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2J5SWQuQ291bnQgLWVxIDEpIHsgJGZuX3N3ID0gJGZuX2J5SWRbMF0gfQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3cpIHsKICAgICAgICBpZiAoJGZuX3R5cGUgLW5lICdleHRlcm5hbCcgLW9yICRmbl9kZXNjIC1lcSAnJykgeyByZXR1cm4gQCgnc3dpdGNoICcgKyAkZm5faWQgKyAnIGlzIGdvbmUgYW5kIHdhcyBub3QgYW4gZXh0ZXJuYWwgc3dpdGNoLCBzbyBpdCBpcyBub3QgbWFkZSBhZ2FpbicpIH0KICAgICAgICAjIEEgc3dpdGNoIGFscmVhZHkgb24gdGhlIGFkYXB0ZXIgaXMgdGhpcyByZXN0b3JlJ3Mgb3duIHdvcmsgZnJvbSBhbiBlYXJsaWVyIHBhc3Mgb3IgcnVuIHdoZW4gaXQgaXMgZXh0ZXJuYWwgYW5kIGNhcnJpZXMgdGhlIHJlY29yZGVkCiAgICAgICAgIyBuYW1lOiB0aGUgc3dpdGNoIHRoYXQgd2FzIG1hZGUgYWdhaW4gaGFzIGEgZnJlc2ggSUQsIHNvIGl0IGlzIG5vdCBmb3VuZCBieSB0aGUgcmVjb3JkZWQgb25lLCBhbmQgdGhlIHdheSBiYWNrIG11c3QgYmUgaWRlbXBvdGVudCAoaXRzCiAgICAgICAgIyBvd24gcmV0cnksIGFuZCB0aGUgdGFzayBydW5uaW5nIG9uY2UgbW9yZSwgYm90aCBydW4gaXQgdHdpY2UpLiBTdWNoIGEgc3dpdGNoIGlzIGFkb3B0ZWQgYW5kIHJlYWQgYmFjayBiZWxvdy4gQSBzd2l0Y2ggd2l0aCBhbnkgb3RoZXIKICAgICAgICAjIG5hbWUgaXMgc29tZWJvZHkgZWxzZSdzIGFuZCBpcyBuZXZlciB0YWtlbiBvdmVyIChpdCBpcyBub3QgcmVuYW1lZCBvciByZW1vdmVkKS4KICAgICAgICBmb3JlYWNoICgkZm5fb3RoZXIgaW4gQChHZXQtU3dpdGNoZXNPbk5pYyAkZm5fZGVzYykpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX290aGVyLlN3aXRjaFR5cGUpIC1lcSAnZXh0ZXJuYWwnIC1hbmQgKFtzdHJpbmddJGZuX290aGVyLk5hbWUpLkVxdWFscyhbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyAkZm5fc3cgPSAkZm5fb3RoZXI7IGJyZWFrIH0KICAgICAgICAgICAgcmV0dXJuIEAoJ2FkYXB0ZXIgJyArICRmbl9kZXNjICsgJyBpcyBoZWxkIGJ5IHN3aXRjaCAnICsgW3N0cmluZ10kZm5fb3RoZXIuTmFtZSArICcsIHdoaWNoIGlzIG5vdCB0aGUgc3dpdGNoIHRoYXQgd2FzIGNoYW5nZWQsIHNvIHN3aXRjaCAnICsgW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUgKyAnIHdhcyBub3QgbWFkZSBhZ2FpbicpCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N3KSB7CiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fc3cgPSBIeXBlci1WXE5ldy1WTVN3aXRjaCAtTmFtZSAoW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIC1OZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24gJGZuX2Rlc2MgLUFsbG93TWFuYWdlbWVudE9TICR0cnVlIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgICAgIH0gY2F0Y2ggeyByZXR1cm4gQCgnc3dpdGNoICcgKyBbc3RyaW5nXSRmbl9iZWZvcmUubmFtZSArICcgd2FzIG5vdCBtYWRlIGFnYWluOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fbm93SWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3N3LklkCiAgICB0cnkgewogICAgICAgIGlmICgkZm5fdHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3cuU3dpdGNoVHlwZSkgLW5lICdleHRlcm5hbCcgLW9yIC1ub3QgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zdyAnTmV0QWRhcHRlckludGVyZmFjZURlc2NyaXB0aW9uJykpLkVxdWFscygkZm5fZGVzYywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSAtb3IgKEdldC1Qcm9wICRmbl9zdyAnQWxsb3dNYW5hZ2VtZW50T1MnKSAtbmUgKFtib29sXSRmbl9iZWZvcmUuYWxsb3dNYW5hZ2VtZW50T1MpKSB7CiAgICAgICAgICAgICAgICBIeXBlci1WXFNldC1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX3N3IC1OZXRBZGFwdGVySW50ZXJmYWNlRGVzY3JpcHRpb24gJGZuX2Rlc2MgLUFsbG93TWFuYWdlbWVudE9TIChbYm9vbF0kZm5fYmVmb3JlLmFsbG93TWFuYWdlbWVudE9TKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgICAgICB9CiAgICAgICAgfSBlbHNlaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX3N3LlN3aXRjaFR5cGUpIC1uZSAkZm5fdHlwZSkgewogICAgICAgICAgICAkZm5fd2FudCA9ICdQcml2YXRlJwogICAgICAgICAgICBpZiAoJGZuX3R5cGUgLWVxICdpbnRlcm5hbCcpIHsgJGZuX3dhbnQgPSAnSW50ZXJuYWwnIH0KICAgICAgICAgICAgSHlwZXItVlxTZXQtVk1Td2l0Y2ggLVZNU3dpdGNoICRmbl9zdyAtU3dpdGNoVHlwZSAkZm5fd2FudCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIH0KICAgIH0gY2F0Y2ggeyAkZm5fZXJyb3JzICs9ICgndGhlIHN3aXRjaCB0eXBlIHdhcyBub3QgcHV0IGJhY2s6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSkgfQogICAgJGZuX3N3ID0gR2V0LVNldHRsZWRTd2l0Y2ggJGZuX25vd0lkICRmbl90eXBlICRmbl9kZXNjCiAgICB0cnkgewogICAgICAgIGlmICgtbm90IChbc3RyaW5nXSRmbl9zdy5OYW1lKS5FcXVhbHMoW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgSHlwZXItVlxSZW5hbWUtVk1Td2l0Y2ggLVZNU3dpdGNoICRmbl9zdyAtTmV3TmFtZSAoW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zdyAnTm90ZXMnKSkgLW5lIFtzdHJpbmddJGZuX2JlZm9yZS5ub3RlcykgeyBIeXBlci1WXFNldC1WTVN3aXRjaCAtVk1Td2l0Y2ggJGZuX3N3IC1Ob3RlcyAoW3N0cmluZ10kZm5fYmVmb3JlLm5vdGVzKSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICB9IGNhdGNoIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBuYW1lIG9yIHRoZSBub3RlcyB3ZXJlIG5vdCBwdXQgYmFjazogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAjIHJlYWQgaXQgYmFjazogYnkgSUQsIGFuZCBieSB0aGUgYWRhcHRlcgogICAgJGZuX3N3ID0gR2V0LVNldHRsZWRTd2l0Y2ggJGZuX25vd0lkICRmbl90eXBlICRmbl9kZXNjCiAgICAkZm5fciA9IEdldC1FeHRlcm5hbFN3aXRjaFN0YXRlICRmbl9zdwogICAgaWYgKCRmbl9yLnR5cGUgLW5lICRmbl90eXBlKSB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgc3dpdGNoIGlzICcgKyBbc3RyaW5nXSRmbl9yLnR5cGUgKyAnLCBpdCB3YXMgJyArICRmbl90eXBlKSB9CiAgICBpZiAoJGZuX3IubmFtZSAtY25lIFtzdHJpbmddJGZuX2JlZm9yZS5uYW1lKSB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgc3dpdGNoIGlzIGNhbGxlZCAnICsgW3N0cmluZ10kZm5fci5uYW1lICsgJywgaXQgd2FzIGNhbGxlZCAnICsgW3N0cmluZ10kZm5fYmVmb3JlLm5hbWUpIH0KICAgIGlmICgkZm5fci5ub3RlcyAtY25lIFtzdHJpbmddJGZuX2JlZm9yZS5ub3RlcykgeyAkZm5fZXJyb3JzICs9ICd0aGUgbm90ZXMgYXJlIG5vdCBhcyB0aGV5IHdlcmUnIH0KICAgIGlmICgkZm5fdHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgIGlmICgkZm5fci5uaWNEZXNjIC1jbmUgJGZuX2Rlc2MpIHsgJGZuX2Vycm9ycyArPSAoJ3RoZSBzd2l0Y2ggaG9sZHMgYWRhcHRlciAnICsgW3N0cmluZ10kZm5fci5uaWNEZXNjICsgJywgaXQgaGVsZCAnICsgJGZuX2Rlc2MpIH0KICAgICAgICBpZiAoJGZuX3IuYWxsb3dNYW5hZ2VtZW50T1MgLW5lIFtib29sXSRmbl9iZWZvcmUuYWxsb3dNYW5hZ2VtZW50T1MpIHsgJGZuX2Vycm9ycyArPSAndGhlIHNoYXJpbmcgd2l0aCB0aGUgaG9zdCBpcyBub3QgYXMgaXQgd2FzJyB9CiAgICAgICAgZm9yZWFjaCAoJGZuX290aGVyIGluIEAoR2V0LVN3aXRjaGVzT25OaWMgJGZuX2Rlc2MpKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9vdGhlci5JZCkgLW5lICRmbl9ub3dJZCkgeyAkZm5fZXJyb3JzICs9ICgnYWRhcHRlciAnICsgJGZuX2Rlc2MgKyAnIGlzIGFsc28gaGVsZCBieSBzd2l0Y2ggJyArIFtzdHJpbmddJGZuX290aGVyLk5hbWUpIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1Qcm9wICRmbl9TYXZlZCAnbmljcycpKSB7CiAgICAgICAgIyBhbiBhZGFwdGVyIHRoYXQgd2FzIGZyZWUgYmVmb3JlIGFuZCBpcyBib3VuZCB0byB0aGlzIHN3aXRjaCBhZnRlciBhIGNvbnZlcnNpb24gbXVzdCBiZSBmcmVlIGFnYWluCiAgICAgICAgaWYgKCRmbl90eXBlIC1uZSAnZXh0ZXJuYWwnIC1hbmQgW2Jvb2xdJGZuX24uZnJlZSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fb3RoZXIgaW4gQChHZXQtU3dpdGNoZXNPbk5pYyAoW3N0cmluZ10kZm5fbi5kZXNjKSkpIHsgJGZuX2Vycm9ycyArPSAoJ2FkYXB0ZXIgJyArIFtzdHJpbmddJGZuX24uZGVzYyArICcgaXMgc3RpbGwgaGVsZCBieSBzd2l0Y2ggJyArIFtzdHJpbmddJGZuX290aGVyLk5hbWUpIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Vycm9ycwp9CgojIFRoZSBhZGFwdGVycycgYWRkcmVzc2VzOiBhbiBhZGFwdGVyIHRoYXQgd2FzIGZyZWUgaXMgc2V0IHVwIGFzIGl0IHdhczsgdGhlIGhvc3QncyBhZGFwdGVyIG9uIGEgcmVzdG9yZWQgZXh0ZXJuYWwgc3dpdGNoIHRvby4KZnVuY3Rpb24gUmVzdG9yZS1FeHRlcm5hbEFkZHJlc3NlcygkZm5fU2F2ZWQpIHsKICAgICRmbl9lcnJvcnMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LVByb3AgJGZuX1NhdmVkICduaWNzJykpIHsKICAgICAgICBpZiAoLW5vdCBbYm9vbF0kZm5fbi5mcmVlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoQChHZXQtU3dpdGNoZXNPbk5pYyAoW3N0cmluZ10kZm5fbi5kZXNjKSkuQ291bnQgLWd0IDApIHsgY29udGludWUgfQogICAgICAgICRmbl9uaWMgPSBGaW5kLU5pY0J5R3VpZCAoW3N0cmluZ10kZm5fbi5ndWlkKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX25pYykgeyAkZm5fZXJyb3JzICs9ICgnYWRhcHRlciAnICsgW3N0cmluZ10kZm5fbi5kZXNjICsgJyBpcyBub3QgdGhlcmUnKTsgY29udGludWUgfQogICAgICAgICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUlwQ29uZmlnIChbaW50XSRmbl9uaWMuaWZJbmRleCkgJGZuX24uaXApCiAgICB9CiAgICAkZm5fYmVmb3JlID0gR2V0LVByb3AgJGZuX1NhdmVkICdzd2l0Y2gnCiAgICBpZiAoJG51bGwgLW5lICRmbl9iZWZvcmUgLWFuZCBbc3RyaW5nXSRmbl9iZWZvcmUudHlwZSAtZXEgJ2V4dGVybmFsJykgewogICAgICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LVByb3AgJGZuX1NhdmVkICdob3N0SXBzJykpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9uaWMgPSBGaW5kLUhvc3ROaWMgKFtwc2N1c3RvbW9iamVjdF1AeyBOYW1lID0gW3N0cmluZ10kZm5faC5uYW1lOyBEZXZpY2VJZCA9IFtzdHJpbmddJGZuX2guZGV2aWNlSWQgfSkKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fbmljKSB7ICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUlwQ29uZmlnIChbaW50XSRmbl9uaWMuaWZJbmRleCkgJGZuX2guaXApIH0gZWxzZSB7ICRmbl9lcnJvcnMgKz0gKCd0aGUgaG9zdCBhZGFwdGVyICcgKyBbc3RyaW5nXSRmbl9oLm5hbWUgKyAnIGlzIG5vdCB0aGVyZScpIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Vycm9ycwp9CgojIFRoZSBydW5uZXIncyB0d28gZnVuY3Rpb25zIChob3N0cnVuIGNoYW5nZS50eHQpLiBUaGUgcmVzdG9yZSByZWFkcyBldmVyeXRoaW5nIGJhY2sgYW5kIHNheXMgd2hhdCBkaWZmZXJzLiBUaGUgcnVubmVyIG1ha2VzIGl0IE9OQ0UgYW5kCiMgdGhlbiBnaXZlcyB1cCAoYSByZXN1bHQgb2YgInJldmVydF9mYWlsZWQiIGlzIGZpbmFsOiB0aGUgdGFzayBkb2VzIG5vdCBjb21lIGJhY2sgZm9yIGl0KSwgc28gdGhpcyBvbmUgZG9lcyBub3QgZ2l2ZSB1cCBvbiB0aGUgZmlyc3QgbWlzczoKIyBpdCBsb29rcyBhZ2FpbiBldmVyeSBmZXcgc2Vjb25kcywgZm9yIGFib3V0IGEgbWludXRlIGFuZCBhIGhhbGYsIHVudGlsIGl0cyBvd24gcmVhZC1iYWNrIGlzIGNsZWFuLiBBbiBhZGFwdGVyIHN0aWxsIGJpbmRpbmcsIGFuIGFkZHJlc3MKIyB0aGF0IGNhbm5vdCBiZSBzZXQgeWV0IG9uIGFuIGludGVyZmFjZSB0aGF0IHdhcyBqdXN0IGxldCBnbywgb3IgYSBIeXBlci1WIHNlcnZpY2UgdGhhdCBpcyBzdGFydGluZyBhZ2FpbiBhcmUgYWxsIGdvbmUgd2l0aGluIHRoYXQgdGltZS4KIyBFdmVyeSBwYXNzIGxvb2tzIGF0IHdoYXQgaXMgdGhlcmUgZmlyc3QsIHNvIGEgcGFzcyB0aGF0IGZpbmRzIGFsbCByaWdodCBjaGFuZ2VzIG5vdGhpbmcuCmZ1bmN0aW9uIFJlc3RvcmUtQ2hhbmdlU3RhdGUoJGZuX0UpIHsKICAgIHJldHVybiAoSW52b2tlLUV4dGVybmFsUmVzdG9yZSAkZm5fRSA5MCA1KQp9CmZ1bmN0aW9uIEludm9rZS1FeHRlcm5hbFJlc3RvcmUoJGZuX0UsIFtpbnRdJGZuX1NlY29uZHMsIFtpbnRdJGZuX1BhdXNlKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9yZXMgPSAkbnVsbAogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX3JlcyA9IFJlc3RvcmUtRXh0ZXJuYWxPbmNlICRmbl9FCiAgICAgICAgaWYgKCRmbl9yZXMub2sgLW9yIFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9QYXVzZSkgLWdlICRmbl91bnRpbCkgeyBicmVhayB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgJGZuX1BhdXNlCiAgICB9CiAgICByZXR1cm4gJGZuX3Jlcwp9CmZ1bmN0aW9uIFJlc3RvcmUtRXh0ZXJuYWxPbmNlKCRmbl9FKSB7CiAgICAkZm5fZXJyb3JzID0gQCgpCiAgICB0cnkgewogICAgICAgIEltcG9ydC1IeXBlclYKICAgICAgICAkZm5fc2F2ZWQgPSAkZm5fRS5yZXZlcnQuc2F2ZWQKICAgICAgICBpZiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX3NhdmVkICdhY3Rpb24nKSAtZXEgJ2NyZWF0ZScpIHsgJGZuX2Vycm9ycyArPSBAKFJlc3RvcmUtRXh0ZXJuYWxDcmVhdGUgJGZuX3NhdmVkKSB9IGVsc2UgeyAkZm5fZXJyb3JzICs9IEAoUmVzdG9yZS1FeHRlcm5hbEV4aXN0aW5nICRmbl9zYXZlZCkgfQogICAgICAgICRmbl9lcnJvcnMgKz0gQChSZXN0b3JlLUV4dGVybmFsQWRkcmVzc2VzICRmbl9zYXZlZCkKICAgIH0gY2F0Y2ggewogICAgICAgICRmbl9lcnJvcnMgKz0gKCd0aGUgcmVzdG9yZSBzdG9wcGVkOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpCiAgICB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IG9rID0gKEAoJGZuX2Vycm9ycykuQ291bnQgLWVxIDApOyBlcnJvcnMgPSBAKCRmbl9lcnJvcnMpIH0KfQojIFRoZSBkcnkgcnVuLCBiZWZvcmUgYW55dGhpbmcgaXMgY2hhbmdlZDogdGhlIHRhc2sgcnVucyBhcyBTWVNURU0sIHJlYWRzIHRoZSByZWNvcmQsIGZpbmRzIHRoZSBzd2l0Y2ggYW5kIHRoZSBhZGFwdGVycyB0aGUgcmVzdG9yZSBuZWVkcywKIyBhbmQgdGhlIGNvbXB1dGVyIHJlYWNoZXMgaXRzIHNlcnZlciBub3cuIEEgY29tcHV0ZXIgdGhhdCBjYW5ub3QgcmVhY2ggaXQgbm93IGhhcyBubyBiYXNlbGluZSB0byBjb21lIGJhY2sgdG8uCmZ1bmN0aW9uIFRlc3QtQ2hhbmdlUHJvYmUoJGZuX0UpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3NhdmVkID0gJGZuX0UucmV2ZXJ0LnNhdmVkCiAgICAgICAgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zYXZlZCAna2luZCcpIC1uZSAnZXh0ZXJuYWxfc3dpdGNoJykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBJbXBvcnQtSHlwZXJWCiAgICAgICAgJGZuX2JlZm9yZSA9IEdldC1Qcm9wICRmbl9zYXZlZCAnc3dpdGNoJwogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2JlZm9yZSAtYW5kIEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkIChbZ3VpZF1bc3RyaW5nXSRmbl9iZWZvcmUuaWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtbmUgMSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1Qcm9wICRmbl9zYXZlZCAnbmljcycpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgKEZpbmQtTmljQnlHdWlkIChbc3RyaW5nXSRmbl9uLmd1aWQpKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICB9CiAgICAgICAgcmV0dXJuIChUZXN0LUhvc3RSZWFjaGVzIEAoR2V0LVByb3AgJGZuX3NhdmVkICdwZWVycycpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKCiMgVGhlIHRhc2sncyBjb21tYW5kIHNldHMgJENoYW5nZU9wSWQgYmVmb3JlIHRoaXMgZmlsZSBydW5zLgpJbnZva2UtQ2hhbmdlUnVubmVyICRDaGFuZ2VPcElkCg=='))
$ChangeRunSha = 'c3b2eb83898d11bf15cfa5a016d119e1891201b2c7e46b44ab61755355fb101d'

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
