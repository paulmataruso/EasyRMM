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

# ======================================================================================================================
# The Windows firewall policy wizard (ADR-0101, plan section 3.6, package FW3W): what the preview, apply, undo, keep, revert and
# status scripts share. The server builds the rules (names, ports, addresses) and sends them; these functions read the computer
# (profiles, rules that exist, listeners, open sessions), judge whether the policy may be applied, and change it. The text goes
# through hostrun's prefix.py, so every variable here carries an "fn_" prefix.
# ======================================================================================================================

# ---- profiles ----
# The key a profile's Group Policy values are under (the Private profile's key is called StandardProfile).
function Get-PolicyKeyName([string]$fn_Profile) {
    if ($fn_Profile -eq 'Domain') { return 'DomainProfile' }
    if ($fn_Profile -eq 'Private') { return 'StandardProfile' }
    return 'PublicProfile'
}
# A Group Policy value of a profile, or $null when the policy does not set it.
function Get-PolicyValue([string]$fn_Profile, [string]$fn_Name) {
    $fn_path = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsFirewall\' + (Get-PolicyKeyName $fn_Profile)
    try {
        $fn_item = Get-ItemProperty -LiteralPath $fn_path -ErrorAction Stop
        $fn_prop = $fn_item.PSObject.Properties[$fn_Name]
        if ($null -ne $fn_prop) { return [int]$fn_prop.Value }
    } catch { $null = $_ }
    return $null
}
# A profile as the computer holds it (its own store: what a change here changes) with what Group Policy says of it.
function Get-PolicyProfile([string]$fn_Name) {
    $fn_per = Get-NetFirewallProfile -Name $fn_Name -PolicyStore PersistentStore
    return [pscustomobject][ordered]@{
        name = $fn_Name
        enabled = [string]$fn_per.Enabled
        defaultInbound = [string]$fn_per.DefaultInboundAction
        defaultOutbound = [string]$fn_per.DefaultOutboundAction
        allowInbound = [string]$fn_per.AllowInboundRules
        polDefaultInbound = (Get-PolicyValue $fn_Name 'DefaultInboundAction')
        polNoExceptions = (Get-PolicyValue $fn_Name 'DoNotAllowExceptions')
        polLocalMerge = (Get-PolicyValue $fn_Name 'AllowLocalPolicyMerge')
    }
}
function Get-PolicyProfiles([string[]]$fn_Names) {
    $fn_out = @()
    foreach ($fn_n in $fn_Names) { $fn_out += (Get-PolicyProfile $fn_n) }
    return $fn_out
}
# The profile's setting as the console shows it.
function ConvertTo-PolicyProfileDto($fn_Pr) {
    $fn_pol = $null
    if ($null -ne $fn_Pr.polDefaultInbound) {
        if ([int]$fn_Pr.polDefaultInbound -eq 1) { $fn_pol = 'Block' } else { $fn_pol = 'Allow' }
    }
    return [ordered]@{
        name = [string]$fn_Pr.name
        enabled = ([string]$fn_Pr.enabled -eq 'True')
        defaultInbound = [string]$fn_Pr.defaultInbound
        defaultOutbound = [string]$fn_Pr.defaultOutbound
        allowInboundRules = ([string]$fn_Pr.allowInbound -ne 'False')
        policyDefaultInbound = $fn_pol
    }
}

# ---- addresses and ports ----
function ConvertTo-PolicyIp([string]$fn_Text) {
    $fn_t = $fn_Text.Trim()
    $fn_i = $fn_t.IndexOf('%')
    if ($fn_i -ge 0) { $fn_t = $fn_t.Substring(0, $fn_i) }
    $fn_ip = $null
    if (-not [System.Net.IPAddress]::TryParse($fn_t, [ref]$fn_ip)) { return $null }
    if ($fn_ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6 -and $fn_ip.IsIPv4MappedToIPv6) { $fn_ip = $fn_ip.MapToIPv4() }
    return $fn_ip
}
# -1, 0, 1; 2 when one is IPv4 and the other IPv6.
function Compare-PolicyIp($fn_A, $fn_B) {
    $fn_x = $fn_A.GetAddressBytes()
    $fn_y = $fn_B.GetAddressBytes()
    if ($fn_x.Length -ne $fn_y.Length) { return 2 }
    for ($fn_i = 0; $fn_i -lt $fn_x.Length; $fn_i++) {
        if ($fn_x[$fn_i] -lt $fn_y[$fn_i]) { return -1 }
        if ($fn_x[$fn_i] -gt $fn_y[$fn_i]) { return 1 }
    }
    return 0
}
function Test-PolicyPrefix($fn_Ip, $fn_Net, [int]$fn_Bits) {
    $fn_a = $fn_Ip.GetAddressBytes()
    $fn_b = $fn_Net.GetAddressBytes()
    if ($fn_a.Length -ne $fn_b.Length -or $fn_Bits -gt ($fn_a.Length * 8)) { return $false }
    $fn_full = [int][math]::Floor($fn_Bits / 8)
    $fn_rest = $fn_Bits % 8
    for ($fn_i = 0; $fn_i -lt $fn_full; $fn_i++) { if ($fn_a[$fn_i] -ne $fn_b[$fn_i]) { return $false } }
    if ($fn_rest -gt 0) {
        $fn_m = (0xFF -shl (8 - $fn_rest)) -band 0xFF
        if (($fn_a[$fn_full] -band $fn_m) -ne ($fn_b[$fn_full] -band $fn_m)) { return $false }
    }
    return $true
}
# Is the remote address in a rule's address entry: Any, LocalSubnet, an address, a network (a.b.c.d/n or /mask) or a range?
# A keyword other than the two is not known here and counts as not matching, so the policy never relies on it.
function Test-PolicyAddr([string]$fn_Remote, [string]$fn_Entry, [string[]]$fn_Nets) {
    $fn_e = $fn_Entry.Trim()
    if ($fn_e -ieq 'Any' -or $fn_e -eq '') { return $true }
    $fn_ip = ConvertTo-PolicyIp $fn_Remote
    if ($null -eq $fn_ip) { return $false }
    if ($fn_e -ieq 'LocalSubnet') {
        foreach ($fn_n in $fn_Nets) { if (Test-PolicyAddr $fn_Remote $fn_n @()) { return $true } }
        return $false
    }
    $fn_slash = $fn_e.IndexOf('/')
    if ($fn_slash -gt 0) {
        $fn_net = ConvertTo-PolicyIp $fn_e.Substring(0, $fn_slash)
        $fn_tail = $fn_e.Substring($fn_slash + 1)
        if ($null -eq $fn_net) { return $false }
        $fn_bits = 0
        if ($fn_tail.Contains('.')) {
            $fn_mask = ConvertTo-PolicyIp $fn_tail
            if ($null -eq $fn_mask) { return $false }
            foreach ($fn_by in $fn_mask.GetAddressBytes()) { $fn_bits += [Convert]::ToString([int]$fn_by, 2).Replace('0', '').Length }
        } elseif (-not [int]::TryParse($fn_tail, [ref]$fn_bits)) { return $false }
        return (Test-PolicyPrefix $fn_ip $fn_net $fn_bits)
    }
    $fn_dash = $fn_e.IndexOf('-')
    if ($fn_dash -gt 0) {
        $fn_lo = ConvertTo-PolicyIp $fn_e.Substring(0, $fn_dash)
        $fn_hi = ConvertTo-PolicyIp $fn_e.Substring($fn_dash + 1)
        if ($null -eq $fn_lo -or $null -eq $fn_hi) { return $false }
        $fn_c1 = Compare-PolicyIp $fn_lo $fn_ip
        $fn_c2 = Compare-PolicyIp $fn_ip $fn_hi
        return ($fn_c1 -ne 2 -and $fn_c2 -ne 2 -and $fn_c1 -le 0 -and $fn_c2 -le 0)
    }
    $fn_one = ConvertTo-PolicyIp $fn_e
    return ($null -ne $fn_one -and (Compare-PolicyIp $fn_one $fn_ip) -eq 0)
}
# The networks this computer is on, as "address/prefix" (what LocalSubnet means).
function Get-PolicyLocalNets {
    $fn_out = @()
    foreach ($fn_a in @(Get-NetIPAddress -ErrorAction SilentlyContinue)) {
        $fn_addr = [string]$fn_a.IPAddress
        if ($fn_addr -like 'fe80*' -or $fn_addr -eq '127.0.0.1' -or $fn_addr -eq '::1' -or $fn_addr -like '169.254.*') { continue }
        $fn_out += ($fn_addr + '/' + [string]$fn_a.PrefixLength)
    }
    return $fn_out
}
# Is a port in a rule's port list (Any, numbers, ranges)? A keyword (RPC) counts as not.
function Test-PolicyPortIn([string]$fn_Port, [string]$fn_List) {
    $fn_l = $fn_List.Trim()
    if ($fn_l -ieq 'Any' -or $fn_l -eq '') { return $true }
    $fn_n = 0
    if (-not [int]::TryParse($fn_Port, [ref]$fn_n)) { return $false }
    foreach ($fn_part in $fn_l.Split(',')) {
        $fn_t = $fn_part.Trim()
        $fn_d = $fn_t.IndexOf('-')
        $fn_lo = 0
        $fn_hi = 0
        if ($fn_d -gt 0) {
            if ([int]::TryParse($fn_t.Substring(0, $fn_d), [ref]$fn_lo) -and [int]::TryParse($fn_t.Substring($fn_d + 1), [ref]$fn_hi) -and $fn_n -ge $fn_lo -and $fn_n -le $fn_hi) { return $true }
        } elseif ([int]::TryParse($fn_t, [ref]$fn_lo) -and $fn_lo -eq $fn_n) { return $true }
    }
    return $false
}
# Does a rule (protocol, localPort, remote[]) let a connection in: protocol TCP or UDP, local port, remote address?
function Test-PolicyCovers($fn_Rule, [string]$fn_Proto, [string]$fn_Port, [string]$fn_Remote, [string[]]$fn_Nets) {
    $fn_rp = [string](Get-Prop $fn_Rule 'protocol')
    if ($fn_rp -ine 'Any' -and $fn_rp -ine $fn_Proto) { return $false }
    if ($fn_rp -ine 'Any' -and -not (Test-PolicyPortIn $fn_Port ([string](Get-Prop $fn_Rule 'localPort')))) { return $false }
    $fn_rem = @()
    $fn_r0 = Get-Prop $fn_Rule 'remote'
    if ($null -ne $fn_r0) { $fn_rem = @($fn_r0) }
    if ($fn_rem.Count -eq 0) { return $true }
    foreach ($fn_r in $fn_rem) { if (Test-PolicyAddr $fn_Remote ([string]$fn_r) $fn_Nets) { return $true } }
    return $false
}

# ---- what is on the computer ----
# The ports the computer's own remote access answers on: Remote Desktop (its registry setting, and the ports its service
# listens on: a changed setting is used only after the service restarts), OpenSSH and WinRM (their listeners).
function Get-PolicyServiceListenPorts([string]$fn_Service) {
    $fn_out = @()
    try {
        $fn_svc = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { $_.Name -eq $fn_Service })
        if ($fn_svc.Count -eq 0) { return $fn_out }
        $fn_procId = [int]$fn_svc[0].ProcessId
        if ($fn_procId -le 0) { return $fn_out }
        # A process that hosts other services too says nothing of this one: its ports are not counted.
        $fn_shared = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { [int]$_.ProcessId -eq $fn_procId })
        if ($fn_shared.Count -ne 1) { return $fn_out }
        foreach ($fn_c in @(Get-NetTCPConnection -State Listen -OwningProcess $fn_procId -ErrorAction SilentlyContinue)) {
            $fn_port = [string][int]$fn_c.LocalPort
            if ($fn_out -notcontains $fn_port) { $fn_out += $fn_port }
        }
    } catch { $null = $_ }
    return $fn_out
}
function Get-PolicyRdpPorts {
    $fn_out = @()
    try {
        $fn_n = [int](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name PortNumber -ErrorAction Stop).PortNumber
        if ($fn_n -ge 1 -and $fn_n -le 65535) { $fn_out += [string]$fn_n }
    } catch { $null = $_ }
    foreach ($fn_port in @(Get-PolicyServiceListenPorts 'TermService')) {
        if ($fn_out -notcontains $fn_port) { $fn_out += $fn_port }
    }
    return $fn_out
}
function Get-PolicyWinrmPorts {
    $fn_out = @()
    try {
        foreach ($fn_l in @(Get-ChildItem -LiteralPath 'WSMan:\localhost\Listener' -ErrorAction Stop)) {
            foreach ($fn_k in @(Get-ChildItem -LiteralPath $fn_l.PSPath -ErrorAction SilentlyContinue)) {
                if ($fn_k.Name -eq 'Port') { $fn_out += [string]$fn_k.Value }
            }
        }
    } catch { $null = $_ }
    if ($fn_out.Count -eq 0) { $fn_out = @('5985', '5986') }
    return $fn_out
}
function Get-PolicySshPorts {
    $fn_out = @()
    if ($null -eq (Get-Service -Name 'sshd' -ErrorAction SilentlyContinue)) { return $fn_out }
    try {
        $fn_conf = Join-Path -Path ([Environment]::GetFolderPath('CommonApplicationData')) -ChildPath 'ssh\sshd_config'
        if (Test-Path -LiteralPath $fn_conf -PathType Leaf) {
            foreach ($fn_line in @(Get-Content -LiteralPath $fn_conf -TotalCount 2000 -ErrorAction Stop)) {
                if ($fn_line -match '^\s*Port\s+(\d{1,5})\s*(#.*)?$') {
                    $fn_n = [int]$Matches[1]
                    if ($fn_n -ge 1 -and $fn_n -le 65535 -and ($fn_out -notcontains [string]$fn_n)) { $fn_out += [string]$fn_n }
                }
            }
        }
    } catch { $null = $_ }
    foreach ($fn_port in @(Get-PolicyServiceListenPorts 'sshd')) {
        if ($fn_out -notcontains $fn_port) { $fn_out += $fn_port }
    }
    if ($fn_out.Count -eq 0) { $fn_out = @('22') }
    return $fn_out
}
# Open TCP sessions on the computer's remote access ports: { protocol, port, from, name }.
function Get-PolicySessions([string[]]$fn_Ports, [hashtable]$fn_Names) {
    $fn_out = @()
    foreach ($fn_c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
        $fn_lp = [string]$fn_c.LocalPort
        $fn_ra = [string]$fn_c.RemoteAddress
        if ($fn_Ports -notcontains $fn_lp) { continue }
        if ($fn_ra -eq '127.0.0.1' -or $fn_ra -eq '::1') { continue }
        $fn_out += [pscustomobject][ordered]@{ protocol = 'tcp'; port = $fn_lp; from = $fn_ra; name = [string]$fn_Names[$fn_lp] }
    }
    return $fn_out
}
# The programs that listen: { protocol, port, address, process, path }. Loopback only is left out.
function Get-PolicyListening {
    $fn_out = @()
    $fn_procs = @{}
    foreach ($fn_pr in @(Get-Process -ErrorAction SilentlyContinue)) {
        $fn_path = ''
        try { $fn_path = [string]$fn_pr.Path } catch { $fn_path = '' }
        $fn_procs[[int]$fn_pr.Id] = [pscustomobject]@{ name = [string]$fn_pr.ProcessName; path = $fn_path }
    }
    foreach ($fn_c in @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)) {
        $fn_a = [string]$fn_c.LocalAddress
        if ($fn_a -eq '127.0.0.1' -or $fn_a -eq '::1') { continue }
        $fn_pi = $fn_procs[[int]$fn_c.OwningProcess]
        $fn_nm = ''
        $fn_pt = ''
        if ($null -ne $fn_pi) { $fn_nm = $fn_pi.name; $fn_pt = $fn_pi.path }
        $fn_out += [pscustomobject][ordered]@{ protocol = 'tcp'; port = [string]$fn_c.LocalPort; address = $fn_a; process = $fn_nm; path = $fn_pt }
    }
    foreach ($fn_c in @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue)) {
        $fn_a = [string]$fn_c.LocalAddress
        if ($fn_a -eq '127.0.0.1' -or $fn_a -eq '::1' -or [int]$fn_c.LocalPort -eq 0) { continue }
        $fn_pi = $fn_procs[[int]$fn_c.OwningProcess]
        $fn_nm = ''
        $fn_pt = ''
        if ($null -ne $fn_pi) { $fn_nm = $fn_pi.name; $fn_pt = $fn_pi.path }
        $fn_out += [pscustomobject][ordered]@{ protocol = 'udp'; port = [string]$fn_c.LocalPort; address = $fn_a; process = $fn_nm; path = $fn_pt }
    }
    $fn_seen = @{}
    $fn_uniq = @()
    foreach ($fn_o in $fn_out) {
        $fn_k = $fn_o.protocol + '/' + $fn_o.port
        if ($fn_seen.ContainsKey($fn_k)) { continue }
        $fn_seen[$fn_k] = $true
        $fn_uniq += $fn_o
    }
    return @($fn_uniq | Select-Object -First 300)
}
# Rule groups that are part of a role this computer runs: the rules are shown, never offered to turn off.
function Get-PolicyRoleGroups {
    $fn_map = [ordered]@{
        'Active Directory Domain Services' = 'NTDS'
        'Active Directory Web Services' = 'ADWS'
        'DNS Service' = 'DNS'
        'DHCP Server' = 'DHCPServer'
        'Active Directory Certificate Services' = 'CertSvc'
        'Certification Authority' = 'CertSvc'
        'Hyper-V' = 'vmms'
        'Hyper-V Replica HTTP' = 'vmms'
        'Hyper-V Replica HTTPS' = 'vmms'
    }
    $fn_out = @{}
    foreach ($fn_k in $fn_map.Keys) {
        $fn_svc = [string]$fn_map[$fn_k]
        $fn_s = Get-Service -Name $fn_svc -ErrorAction SilentlyContinue
        if ($null -ne $fn_s -and [string]$fn_s.Status -eq 'Running') { $fn_out[[string]$fn_k] = $fn_svc }
    }
    $fn_shares = 0
    try { $fn_shares = @(Get-SmbShare -Special $false -ErrorAction Stop).Count } catch { $fn_shares = 0 }
    if ($fn_shares -gt 0) { $fn_out['File and Printer Sharing'] = 'LanmanServer' }
    return $fn_out
}

# The enabled inbound allow rules in force (the computer's own, Group Policy's and Windows'): what the policy leaves in place.
# { id, display, group, store, protocol, localPort, remote[], program, offered, why }
function Get-PolicyExisting([string[]]$fn_Profiles, [string]$fn_OwnPrefix, $fn_Sessions, [string[]]$fn_Nets) {
    $fn_rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow -Enabled True)
    $fn_dup = @{}
    $fn_seen = @{}
    foreach ($fn_r in $fn_rules) {
        $fn_k = [string]$fn_r.Name
        if ($fn_seen.ContainsKey($fn_k)) { $fn_dup[$fn_k] = $true } else { $fn_seen[$fn_k] = $true }
    }
    $fn_ports = @{}
    $fn_addrs = @{}
    $fn_apps = @{}
    foreach ($fn_f in @(Get-NetFirewallPortFilter -PolicyStore ActiveStore)) { $fn_ports[[string]$fn_f.InstanceID] = $fn_f }
    foreach ($fn_f in @(Get-NetFirewallAddressFilter -PolicyStore ActiveStore)) { $fn_addrs[[string]$fn_f.InstanceID] = $fn_f }
    foreach ($fn_f in @(Get-NetFirewallApplicationFilter -PolicyStore ActiveStore)) { $fn_apps[[string]$fn_f.InstanceID] = $fn_f }
    $fn_roles = Get-PolicyRoleGroups
    $fn_agents = @('easyrmm-agent.exe', 'meshagent.exe', 'easypatch.agent.exe')
    $fn_out = @()
    foreach ($fn_r in $fn_rules) {
        $fn_rp = ([string]$fn_r.Profile).Replace(' ', '')
        $fn_applies = ($fn_rp -ieq 'Any')
        if (-not $fn_applies) {
            foreach ($fn_pn in $fn_rp.Split(',')) { if ($fn_Profiles -contains $fn_pn) { $fn_applies = $true } }
        }
        if (-not $fn_applies) { continue }
        $fn_name = [string]$fn_r.Name
        if ($fn_name.StartsWith($fn_OwnPrefix)) { continue }
        $fn_pf = Get-RuleFilter $fn_r $fn_ports 'port' $fn_dup
        $fn_af = Get-RuleFilter $fn_r $fn_addrs 'addr' $fn_dup
        $fn_gf = Get-RuleFilter $fn_r $fn_apps 'app' $fn_dup
        $fn_prog = ''
        if ($null -ne $fn_gf) { $fn_prog = [string]$fn_gf.Program }
        $fn_proto = 'Any'
        $fn_lport = 'Any'
        if ($null -ne $fn_pf) {
            $fn_proto = [string]$fn_pf.Protocol
            $fn_lport = Get-JoinedValue $fn_pf.LocalPort
            if ($fn_lport -eq '') { $fn_lport = 'Any' }
        }
        $fn_remote = @()
        if ($null -ne $fn_af) { $fn_remote = @(@($fn_af.RemoteAddress) | ForEach-Object { [string]$_ }) }
        $fn_acc = Get-RuleAccess $fn_r
        $fn_offered = $true
        $fn_why = ''
        $fn_dgroup = [string]$fn_r.DisplayGroup
        $fn_leaf = ''
        if ($fn_prog -ne '' -and $fn_prog -ine 'Any' -and $fn_prog -ine 'System') { $fn_leaf = [System.IO.Path]::GetFileName($fn_prog).ToLowerInvariant() }
        if (-not $fn_acc.editable) {
            $fn_offered = $false
            $fn_why = [string]$fn_acc.why
        } elseif ([string]$fn_r.Group -ilike 'EasyRMM*') {
            $fn_offered = $false
            $fn_why = 'EasyRMM added this rule.'
        } elseif ($fn_agents -contains $fn_leaf) {
            $fn_offered = $false
            $fn_why = 'It keeps an EasyRMM agent connected.'
        } elseif ($fn_dgroup -ne '' -and $fn_roles.ContainsKey($fn_dgroup)) {
            $fn_offered = $false
            $fn_why = 'This computer runs the role that needs it.'
        }
        if ($fn_offered) {
            $fn_one = [pscustomobject]@{ protocol = $fn_proto; localPort = $fn_lport; remote = $fn_remote }
            foreach ($fn_s in $fn_Sessions) {
                if (Test-PolicyCovers $fn_one 'TCP' ([string]$fn_s.port) ([string]$fn_s.from) $fn_Nets) {
                    $fn_offered = $false
                    $fn_why = 'A session that is open now uses it.'
                    break
                }
            }
        }
        $fn_out += [pscustomobject][ordered]@{ id = $fn_name; display = [string]$fn_r.DisplayName; group = $fn_dgroup; store = [string]$fn_r.PolicyStoreSourceType; protocol = $fn_proto; localPort = $fn_lport; remote = $fn_remote; program = $fn_prog; offered = $fn_offered; why = $fn_why }
    }
    return $fn_out
}
# One line a person reads about an existing rule.
function Get-PolicyRuleText($fn_Ex) {
    $fn_what = [string]$fn_Ex.protocol
    if ([string]$fn_Ex.localPort -ne 'Any') { $fn_what = $fn_what + ' ' + [string]$fn_Ex.localPort }
    $fn_from = 'any address'
    $fn_rem = @($fn_Ex.remote)
    if ($fn_rem.Count -gt 0 -and [string]$fn_rem[0] -ine 'Any') { $fn_from = ($fn_rem -join ', ') }
    $fn_t = [string]$fn_Ex.display + ': ' + $fn_what + ' from ' + $fn_from
    if ([string]$fn_Ex.program -ne '' -and [string]$fn_Ex.program -ine 'Any') { $fn_t = $fn_t + ' (' + [System.IO.Path]::GetFileName([string]$fn_Ex.program) + ')' }
    return $fn_t
}
# Virtual switches the computer hands DHCP or DNS out on: { name }.
function Get-PolicyBridges {
    $fn_out = @()
    $fn_listen = @{}
    foreach ($fn_c in @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue)) {
        if ([int]$fn_c.LocalPort -eq 67 -or [int]$fn_c.LocalPort -eq 53) { $fn_listen[[string]$fn_c.LocalAddress] = $true }
    }
    foreach ($fn_a in @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue)) {
        $fn_n = [string]$fn_a.Name
        if ($fn_n -notlike 'vEthernet*' -and $fn_n -notlike '*ICS*') { continue }
        $fn_has = $false
        foreach ($fn_ip in @(Get-NetIPAddress -InterfaceIndex $fn_a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
            if ($fn_listen.ContainsKey([string]$fn_ip.IPAddress) -or $fn_listen.ContainsKey('0.0.0.0')) { $fn_has = $true }
        }
        if ($fn_has) { $fn_out += [pscustomobject][ordered]@{ name = $fn_n } }
    }
    return $fn_out
}

# ---- creating and taking away ----
function ConvertTo-PolicyProtocol([string]$fn_Text) {
    if ($fn_Text -ieq 'tcp') { return 'TCP' }
    if ($fn_Text -ieq 'udp') { return 'UDP' }
    if ($fn_Text -ieq 'icmpv4' -or $fn_Text -ieq 'icmp') { return 'ICMPv4' }
    if ($fn_Text -ieq 'icmpv6') { return 'ICMPv6' }
    return 'Any'
}
# Is a Name one of the wizard's (EasyRMM-P-<8 hex>-<2 characters>)?
function Test-PolicyName([string]$fn_Name) { return ($fn_Name -match '^EasyRMM-P-[0-9a-f]{8}-[0-9A-Za-z]{2}$') }
# Makes one allow rule from the server's definition. The rule is for every profile, so that a profile misdetected after a
# start cannot drop it. Returns the definition as it was made, which an undo's revert makes again.
function New-PolicyRule($fn_Def, [string]$fn_OpId) {
    $fn_name = [string]$fn_Def.name
    if (-not (Test-PolicyName $fn_name)) { throw 'not one of the wizard''s rule names' }
    $fn_ruleSplat = @{
        Name = $fn_name
        DisplayName = [string]$fn_Def.displayName
        Group = 'EasyRMM policy'
        Description = ('Added by the EasyRMM firewall wizard, operation ' + $fn_OpId)
        Direction = 'Inbound'
        Action = 'Allow'
        Profile = 'Any'
        Enabled = 'True'
    }
    $fn_proto = ConvertTo-PolicyProtocol ([string]$fn_Def.protocol)
    if ($fn_proto -ne 'Any') { $fn_ruleSplat['Protocol'] = $fn_proto }
    $fn_lp = [string](Get-Prop $fn_Def 'localPort')
    if ($fn_lp -ne '' -and $fn_lp -ine 'Any') { $fn_ruleSplat['LocalPort'] = $fn_lp.Split(',') }
    $fn_it = [string](Get-Prop $fn_Def 'icmpType')
    if ($fn_it -ne '') { $fn_ruleSplat['IcmpType'] = $fn_it }
    $fn_ia = [string](Get-Prop $fn_Def 'interfaceAlias')
    if ($fn_ia -ne '') { $fn_ruleSplat['InterfaceAlias'] = $fn_ia.Split(',') }
    $fn_rem = @()
    $fn_r0 = Get-Prop $fn_Def 'remote'
    if ($null -ne $fn_r0) { $fn_rem = @(@($fn_r0) | ForEach-Object { [string]$_ }) }
    if ($fn_rem.Count -gt 0) { $fn_ruleSplat['RemoteAddress'] = $fn_rem }
    $null = New-NetFirewallRule @fn_ruleSplat
    return [ordered]@{ name = $fn_name; displayName = [string]$fn_Def.displayName; protocol = [string]$fn_Def.protocol; localPort = $fn_lp; icmpType = $fn_it; interfaceAlias = $fn_ia; remote = $fn_rem }
}
function Remove-PolicyRule([string]$fn_Name) {
    if (-not (Test-PolicyName $fn_Name)) { throw 'not one of the wizard''s rule names' }
    Remove-NetFirewallRule -PolicyStore PersistentStore -Name $fn_Name -ErrorAction SilentlyContinue
}
function Set-PolicyRuleEnabled([string]$fn_Name, [string]$fn_State) {
    Set-NetFirewallRule -PolicyStore PersistentStore -Name $fn_Name -Enabled $fn_State
}
function Set-PolicyProfile([string]$fn_Name, [string]$fn_Enabled, [string]$fn_Inbound, [string]$fn_AllowInbound) {
    $fn_profileSplat = @{ Name = $fn_Name; PolicyStore = 'PersistentStore' }
    if ($fn_Enabled -ne '') { $fn_profileSplat['Enabled'] = $fn_Enabled }
    if ($fn_Inbound -ne '') { $fn_profileSplat['DefaultInboundAction'] = $fn_Inbound }
    if ($fn_AllowInbound -ne '') { $fn_profileSplat['AllowInboundRules'] = $fn_AllowInbound }
    Set-NetFirewallProfile @fn_profileSplat
}
# The text of a refusal the hostrun library gave (Install-ChangeRevert and the like): one fixed sentence per reason.
function Get-PolicyChangeText([string]$fn_Code, [string]$fn_Reason) {
    if ($fn_Code -eq 'revert_pending') { return 'This computer has a change that is not yet kept. Keep it or revert it first.' }
    if ($fn_Code -eq 'already_started') { return 'This operation was started already.' }
    if ($fn_Reason -eq 'all_signed') { return 'A policy on this computer only allows signed scripts, so the automatic way back cannot run. Nothing was changed.' }
    if ($fn_Reason -eq 'probe_failed') { return 'The automatic way back did not start in time. Nothing was changed.' }
    if ($fn_Reason -eq 'folder_acl') { return 'The folder for the way back is not protected as it should be. Nothing was changed.' }
    return 'The automatic way back could not be set up. Nothing was changed.'
}


# ---- the judgement ----
# Everything the preview shows and the apply rechecks. $fn_Req is the request. Returns { data, refusals, existing, before, defs, disable }.
# data is what the preview answers (the fields of docs/notes/feat-fw-web-wizard.md); a refusal is { code, message }.
function Get-PolicyAnalysis($fn_Req) {
    $fn_refusals = @()
    $fn_warnings = @()
    $fn_profiles = @(@($fn_Req.profiles) | ForEach-Object { [string]$_ })
    $fn_nets = @(Get-PolicyLocalNets)
    $fn_mgmt = @()
    if ($null -ne (Get-Prop $fn_Req 'management')) { $fn_mgmt = @(@($fn_Req.management) | ForEach-Object { [string]$_ }) }

    # the rules the policy adds: the server's, and the one for the virtual switches this computer hands addresses out on
    $fn_bridges = @(Get-PolicyBridges)
    $fn_defs = @()
    foreach ($fn_r in @($fn_Req.rules)) { $fn_defs += $fn_r }
    if ([bool]$fn_Req.virtualNetworks -and $fn_bridges.Count -gt 0) {
        $fn_alias = (@($fn_bridges | ForEach-Object { [string]$_.name }) -join ',')
        foreach ($fn_v in @($fn_Req.vnet)) {
            $fn_defs += [pscustomobject]@{ name = [string]$fn_v.name; displayName = [string]$fn_v.displayName; text = [string]$fn_v.text; protocol = [string]$fn_v.protocol; localPort = [string]$fn_v.localPort; icmpType = ''; interfaceAlias = $fn_alias; remote = @() }
        }
    }
    $fn_rules = @()
    foreach ($fn_r in $fn_defs) {
        $fn_rules += [pscustomobject]@{ name = [string]$fn_r.name; text = [string](Get-Prop $fn_r 'text'); protocol = [string]$fn_r.protocol; localPort = [string](Get-Prop $fn_r 'localPort'); remote = @(Get-Prop $fn_r 'remote') }
    }

    # the tools and the way back
    $fn_svc = Get-Service -Name 'MpsSvc' -ErrorAction SilentlyContinue
    if ($null -eq $fn_svc -or [string]$fn_svc.Status -ne 'Running') {
        $fn_refusals += [pscustomobject]@{ code = 'no_firewall_tool'; message = 'Windows Defender Firewall is not running on this computer, so there is nothing to change.' }
    }
    $fn_sched = Get-Service -Name 'Schedule' -ErrorAction SilentlyContinue
    $fn_policyExec = ''
    try { $fn_policyExec = (Get-ExecutionPolicy -Scope MachinePolicy).ToString() } catch { $fn_policyExec = '' }
    if ($null -eq $fn_sched -or [string]$fn_sched.Status -ne 'Running' -or $fn_policyExec -eq 'AllSigned') {
        $fn_refusals += [pscustomobject]@{ code = 'revert_unavailable'; message = 'This computer cannot arm the automatic way back (the Task Scheduler is off, or a policy only allows signed scripts). Nothing was changed.' }
    }
    if (Test-ChangeBusy) {
        $fn_refusals += [pscustomobject]@{ code = 'revert_pending'; message = 'This computer has a change that is not yet kept. Keep it or revert it first.' }
    }

    # profiles and Group Policy
    $fn_before = @(Get-PolicyProfiles $fn_profiles)
    foreach ($fn_pr in $fn_before) {
        if ($null -ne $fn_pr.polNoExceptions -and [int]$fn_pr.polNoExceptions -eq 1) {
            $fn_refusals += [pscustomobject]@{ code = 'inbound_rules_blocked_by_policy'; message = ('Group Policy blocks every inbound connection on the ' + [string]$fn_pr.name + ' profile, the allowed ones too, so no rule would let anything in. Change the policy first.') }
        }
        if ($null -ne $fn_pr.polLocalMerge -and [int]$fn_pr.polLocalMerge -eq 0) {
            $fn_refusals += [pscustomobject]@{ code = 'local_rules_ignored'; message = ('Group Policy ignores the rules made on this computer on the ' + [string]$fn_pr.name + ' profile, so the rules the wizard adds would do nothing there. Change the policy first.') }
        }
        if ($null -ne $fn_pr.polDefaultInbound) {
            $fn_refusals += [pscustomobject]@{ code = 'managed_by_policy'; message = ('Group Policy sets the default for inbound connections on the ' + [string]$fn_pr.name + ' profile. Change it in the policy.') }
        }
        if ([string]$fn_pr.allowInbound -eq 'False') {
            $fn_warnings += ('Inbound rules are turned off on the ' + [string]$fn_pr.name + ' profile (a setting of this computer). The wizard turns them on, and puts the setting back if the change is reverted.')
        }
    }
    if ([string](Get-Prop $fn_Req 'echo') -eq 'block') {
        $fn_warnings += 'Ping is blocked only if the rules that answer it are turned off below: Windows has its own.'
    }

    # who is connected, and what answers
    $fn_names = @{}
    $fn_ports = @()
    foreach ($fn_x in @(Get-PolicyRdpPorts)) { $fn_names[[string]$fn_x] = 'Remote Desktop'; $fn_ports += [string]$fn_x }
    foreach ($fn_x in @(Get-PolicyWinrmPorts)) { $fn_names[[string]$fn_x] = 'WinRM'; $fn_ports += [string]$fn_x }
    foreach ($fn_x in @(Get-PolicySshPorts)) { $fn_names[[string]$fn_x] = 'SSH'; $fn_ports += [string]$fn_x }
    $fn_sessions = @(Get-PolicySessions $fn_ports $fn_names)
    $fn_existing = @(Get-PolicyExisting $fn_profiles ([string]$fn_Req.prefix) $fn_sessions $fn_nets)

    # the Remote Desktop port of the computer against the one the server built the rules on
    $fn_rdpNow = @(Get-PolicyRdpPorts)
    $fn_rdpWas = @()
    if ($null -ne (Get-Prop $fn_Req 'hostRdp')) { $fn_rdpWas = @(@($fn_Req.hostRdp) | ForEach-Object { [string]$_ }) }
    if ($fn_rdpWas.Count -gt 0 -and ((($fn_rdpNow | Sort-Object) -join ',') -ne (($fn_rdpWas | Sort-Object) -join ','))) {
        $fn_refusals += [pscustomobject]@{ code = 'ports_changed'; message = 'The Remote Desktop port of this computer is not the one the policy was built on. Preview it again.' }
    }

    # the existing allow rules that carry on, and the ones to turn off
    $fn_disable = @{}
    foreach ($fn_k in @(Get-Prop $fn_Req 'keep')) {
        if ($null -ne $fn_k -and [bool]$fn_k.disable) { $fn_disable[[string]$fn_k.ref] = $true }
    }
    $fn_offeredIds = @{}
    foreach ($fn_e in $fn_existing) { $fn_offeredIds[[string]$fn_e.id] = [bool]$fn_e.offered }
    foreach ($fn_ref in @($fn_disable.Keys)) {
        if (-not $fn_offeredIds.ContainsKey($fn_ref) -or -not $fn_offeredIds[$fn_ref]) {
            $fn_refusals += [pscustomobject]@{ code = 'not_offered'; message = 'A rule you chose to turn off cannot be turned off here.' }
            break
        }
    }
    $fn_stay = @()
    foreach ($fn_e in $fn_existing) { if (-not $fn_disable.ContainsKey([string]$fn_e.id)) { $fn_stay += $fn_e } }

    $fn_sessOut = @()
    $fn_cut = $false
    foreach ($fn_s in $fn_sessions) {
        $fn_covered = $false
        foreach ($fn_r in $fn_rules) { if (Test-PolicyCovers $fn_r 'TCP' ([string]$fn_s.port) ([string]$fn_s.from) $fn_nets) { $fn_covered = $true; break } }
        if (-not $fn_covered) {
            foreach ($fn_e in $fn_stay) { if (Test-PolicyCovers $fn_e 'TCP' ([string]$fn_s.port) ([string]$fn_s.from) $fn_nets) { $fn_covered = $true; break } }
        }
        $fn_sessOut += [ordered]@{ protocol = 'tcp'; port = [string]$fn_s.port; from = [string]$fn_s.from; covered = $fn_covered; name = [string]$fn_s.name }
        if (-not $fn_covered) { $fn_cut = $true }
    }
    if ($fn_cut) {
        $fn_refusals += [pscustomobject]@{ code = 'would_cut_session'; message = 'A session that is open now would be cut. Allow its address, or have it end first.' }
    }

    # a way in: a management network, or Remote Desktop or WinRM allowed from somewhere
    $fn_wayIn = ($fn_mgmt.Count -gt 0)
    if (-not $fn_wayIn) {
        $fn_via = @($fn_rdpNow) + @(Get-PolicyWinrmPorts)
        foreach ($fn_vp in $fn_via) {
            foreach ($fn_r in $fn_rules) { if (Test-PolicyCovers $fn_r 'TCP' ([string]$fn_vp) '203.0.113.9' $fn_nets) { $fn_wayIn = $true } }
            foreach ($fn_e in $fn_stay) { if (Test-PolicyCovers $fn_e 'TCP' ([string]$fn_vp) '203.0.113.9' $fn_nets) { $fn_wayIn = $true } }
        }
    }
    if (-not $fn_wayIn) {
        $fn_refusals += [pscustomobject]@{ code = 'no_way_in'; message = 'Nothing would let you in by Remote Desktop or WinRM: there is no management network, and neither is allowed from everywhere. Nothing was changed.' }
    }

    # what listens and would be shut
    $fn_listening = @(Get-PolicyListening)
    $fn_willBlock = @()
    foreach ($fn_l in $fn_listening) {
        $fn_proto = ([string]$fn_l.protocol).ToUpperInvariant()
        $fn_ok = $false
        foreach ($fn_r in $fn_rules) { if (Test-PolicyCovers $fn_r $fn_proto ([string]$fn_l.port) '203.0.113.9' $fn_nets) { $fn_ok = $true; break } }
        if (-not $fn_ok) {
            foreach ($fn_e in $fn_stay) { if (Test-PolicyCovers $fn_e $fn_proto ([string]$fn_l.port) '203.0.113.9' $fn_nets) { $fn_ok = $true; break } }
        }
        if (-not $fn_ok -and [string]$fn_l.path -ne '') {
            foreach ($fn_e in $fn_stay) { if ([string]$fn_e.program -ieq [string]$fn_l.path) { $fn_ok = $true; break } }
        }
        if (-not $fn_ok) {
            $fn_who = ''
            if ([string]$fn_l.process -ne '') { $fn_who = ' (' + [string]$fn_l.process + ')' }
            $fn_willBlock += ($fn_proto + ' ' + [string]$fn_l.port + $fn_who + ' from other computers')
        }
    }

    $fn_after = @()
    foreach ($fn_pr in $fn_before) {
        $fn_d = ConvertTo-PolicyProfileDto $fn_pr
        $fn_d['enabled'] = $true
        $fn_d['defaultInbound'] = 'Block'
        $fn_d['allowInboundRules'] = $true
        $fn_after += $fn_d
    }
    $fn_exOut = @()
    foreach ($fn_e in $fn_existing) {
        $fn_row = [ordered]@{ id = [string]$fn_e.id; text = (Get-PolicyRuleText $fn_e); offered = [bool]$fn_e.offered }
        if ([string]$fn_e.why -ne '') { $fn_row['why'] = [string]$fn_e.why }
        $fn_exOut += $fn_row
    }
    $fn_changes = @()
    foreach ($fn_r in $fn_rules) { $fn_changes += ('Add the rule: ' + [string]$fn_r.text) }
    foreach ($fn_ref in @($fn_disable.Keys)) { $fn_changes += 'Turn off an existing rule (it is kept, not deleted).' }
    foreach ($fn_pr in $fn_before) { $fn_changes += ('Block new inbound connections on the ' + [string]$fn_pr.name + ' profile.') }
    $fn_listenOut = @($fn_listening | ForEach-Object { [ordered]@{ protocol = [string]$_.protocol; port = [string]$_.port; address = [string]$_.address; process = [string]$_.process } })
    $fn_data = [ordered]@{
        backend = 'windows'
        before = @($fn_before | ForEach-Object { ConvertTo-PolicyProfileDto $_ })
        after = $fn_after
        changes = $fn_changes
        listening = $fn_listenOut
        willBlock = $fn_willBlock
        sessions = $fn_sessOut
        bridges = @($fn_bridges | ForEach-Object { [ordered]@{ name = [string]$_.name } })
        existingAllows = $fn_exOut
        unparsed = @()
        reloadDrops = @()
        warnings = $fn_warnings
        refusals = @($fn_refusals | ForEach-Object { [ordered]@{ code = [string]$_.code; message = [string]$_.message } })
    }
    return [pscustomobject]@{ data = $fn_data; refusals = $fn_refusals; existing = $fn_existing; before = $fn_before; defs = $fn_defs; disable = $fn_disable }
}


# ---- apply ----
# What the revert needs, known before anything changes: the profiles as they are, the rules the policy adds (whole, so an undo's revert can
# make them again), and the existing rules it turns off. It goes into the change's record on the computer ("saved").
function New-PolicySaved($fn_Req, $fn_An) {
    $fn_profs = @()
    foreach ($fn_b in $fn_An.before) {
        $fn_profs += [ordered]@{ name = [string]$fn_b.name; enabled = [string]$fn_b.enabled; defaultInbound = [string]$fn_b.defaultInbound; defaultOutbound = [string]$fn_b.defaultOutbound; allowInbound = [string]$fn_b.allowInbound }
    }
    $fn_created = @()
    foreach ($fn_d in $fn_An.defs) {
        $fn_rem = @()
        $fn_r0 = Get-Prop $fn_d 'remote'
        if ($null -ne $fn_r0) { $fn_rem = @(@($fn_r0) | ForEach-Object { [string]$_ }) }
        $fn_created += [ordered]@{ name = [string]$fn_d.name; displayName = [string]$fn_d.displayName; protocol = [string]$fn_d.protocol; localPort = [string](Get-Prop $fn_d 'localPort'); icmpType = [string](Get-Prop $fn_d 'icmpType'); interfaceAlias = [string](Get-Prop $fn_d 'interfaceAlias'); remote = $fn_rem }
    }
    $fn_disabled = @()
    foreach ($fn_e in $fn_An.existing) { if ($fn_An.disable.ContainsKey([string]$fn_e.id)) { $fn_disabled += [string]$fn_e.id } }
    return [ordered]@{ kind = 'apply'; opId = [string]$fn_Req.opId; profiles = $fn_profs; created = $fn_created; disabled = $fn_disabled }
}
# The change itself: the allow rules first, then the turned-off rules, the profiles last. There is never a moment when the block
# applies without the allows.
function Invoke-PolicyChange($fn_Req, $fn_An) {
    foreach ($fn_d in $fn_An.defs) { $null = New-PolicyRule $fn_d ([string]$fn_Req.opId) }
    foreach ($fn_ref in @($fn_An.disable.Keys)) { Set-PolicyRuleEnabled ([string]$fn_ref) 'False' }
    foreach ($fn_b in $fn_An.before) {
        $fn_ai = ''
        if ([string]$fn_b.allowInbound -eq 'False') { $fn_ai = 'True' }
        Set-PolicyProfile ([string]$fn_b.name) 'True' 'Block' $fn_ai
    }
}
# The self-check after the change: read it back. '' when all is as the policy says; else a short reason.
function Test-PolicyApplied($fn_Req, $fn_An, $fn_Saved) {
    $fn_own = @{}
    foreach ($fn_r in @(Get-NetFirewallRule -PolicyStore PersistentStore -Group 'EasyRMM policy' -ErrorAction SilentlyContinue)) { $fn_own[[string]$fn_r.Name] = $fn_r }
    foreach ($fn_d in $fn_An.defs) {
        $fn_r = $fn_own[[string]$fn_d.name]
        if ($null -eq $fn_r) { return 'a rule is missing' }
        if ([string]$fn_r.Enabled -ne 'True') { return 'a rule is off' }
        if (([string]$fn_r.Profile).Replace(' ', '') -ne 'Any') { return 'a rule is not for every profile' }
    }
    foreach ($fn_ref in @($fn_An.disable.Keys)) {
        $fn_r = Get-NetFirewallRule -PolicyStore PersistentStore -Name ([string]$fn_ref) -ErrorAction SilentlyContinue
        if ($null -eq $fn_r -or [string]$fn_r.Enabled -ne 'False') { return 'a rule was not turned off' }
    }
    foreach ($fn_sp in @($fn_Saved.profiles)) {
        $fn_now = Get-PolicyProfile ([string]$fn_sp.name)
        if ([string]$fn_now.enabled -ne 'True' -or [string]$fn_now.defaultInbound -ne 'Block') { return 'a profile does not block' }
        if ([string]$fn_now.allowInbound -eq 'False') { return 'inbound rules are off on a profile' }
        if ([string]$fn_now.defaultOutbound -ne [string]$fn_sp.defaultOutbound) { return 'the outbound setting changed' }
    }
    # a session that was open must still be allowed by what is in force now
    $fn_nets = @(Get-PolicyLocalNets)
    $fn_names = @{}
    $fn_ports = @()
    foreach ($fn_x in @(Get-PolicyRdpPorts)) { $fn_names[[string]$fn_x] = 'Remote Desktop'; $fn_ports += [string]$fn_x }
    foreach ($fn_x in @(Get-PolicyWinrmPorts)) { $fn_names[[string]$fn_x] = 'WinRM'; $fn_ports += [string]$fn_x }
    foreach ($fn_x in @(Get-PolicySshPorts)) { $fn_names[[string]$fn_x] = 'SSH'; $fn_ports += [string]$fn_x }
    $fn_sessions = @(Get-PolicySessions $fn_ports $fn_names)
    if ($fn_sessions.Count -gt 0) {
        $fn_inForce = @(Get-PolicyExisting @($fn_Saved.profiles | ForEach-Object { [string]$_.name }) 'zz-no-such-prefix-' $fn_sessions $fn_nets)
        foreach ($fn_s in $fn_sessions) {
            $fn_ok = $false
            foreach ($fn_e in $fn_inForce) { if (Test-PolicyCovers $fn_e 'TCP' ([string]$fn_s.port) ([string]$fn_s.from) $fn_nets) { $fn_ok = $true; break } }
            if (-not $fn_ok) { return 'an open session is not allowed' }
        }
    }
    return ''
}
function Get-PolicyFailText([string]$fn_Why, [string]$fn_State) {
    $fn_t = 'The change did not check out (' + $fn_Why + '), so it was put back'
    if ($fn_State -eq 'reverted') { return ($fn_t + '. Nothing is changed.') }
    return ($fn_t + ', but the way back reported "' + $fn_State + '". Look at the firewall of this computer.')
}
# After a revert now: wait for the task to finish and say how it ended.
function Wait-PolicyRevert([string]$fn_OpId) {
    $fn_until = [datetime]::UtcNow.AddSeconds(60)
    $fn_state = 'unknown'
    while ([datetime]::UtcNow -lt $fn_until) {
        $fn_st = Get-ChangeStatus $fn_OpId
        $fn_state = [string]$fn_st.state
        if ($fn_state -eq 'reverted' -or $fn_state -eq 'revert_failed' -or $fn_state -eq 'kept') { return $fn_state }
        Start-Sleep -Milliseconds 700
    }
    return $fn_state
}

# ---- undo ----
# What an undo does and what it leaves, from the record the kept policy left on the computer (or, when the computer has dropped it, from
# what the server remembered of it). Returns { saved (what its revert needs), removeNames, reenable[], profiles[], skipped[], refusals[], undone }.
function Get-PolicyUndoPlan($fn_Req) {
    $fn_refusals = @()
    $fn_skipped = @()
    $fn_src = $null
    $fn_rec = $null
    $fn_uid = [string]$fn_Req.undoes
    try { $fn_rec = Read-Change $fn_uid } catch { $fn_rec = $null }
    if ($null -ne $fn_rec) { $fn_src = Get-Prop (Get-Prop $fn_rec 'revert') 'saved' }
    if ($null -eq $fn_src -and $null -ne (Get-Prop $fn_Req 'saved')) { $fn_src = $fn_Req.saved }
    if ($null -eq $fn_src -or [string](Get-Prop $fn_src 'kind') -ne 'apply') {
        $fn_refusals += [pscustomobject]@{ code = 'no_policy'; message = 'This computer has no record of the policy to take away.' }
        return [pscustomobject]@{ refusals = $fn_refusals }
    }
    foreach ($fn_c in @(Get-Prop $fn_src 'created')) {
        if (-not (Test-PolicyName ([string]$fn_c.name))) { $fn_refusals += [pscustomobject]@{ code = 'no_policy'; message = 'The record of the policy is not one this wizard wrote.' } ; return [pscustomobject]@{ refusals = $fn_refusals } }
    }
    $fn_removed = @()
    foreach ($fn_c in @(Get-Prop $fn_src 'created')) {
        $fn_r = Get-NetFirewallRule -PolicyStore PersistentStore -Name ([string]$fn_c.name) -ErrorAction SilentlyContinue
        if ($null -eq $fn_r) { $fn_skipped += ('The rule ' + [string]$fn_c.displayName + ' was not there any more.'); continue }
        $fn_removed += $fn_c
    }
    $fn_reenable = @()
    foreach ($fn_n in @(Get-Prop $fn_src 'disabled')) {
        $fn_r = Get-NetFirewallRule -PolicyStore PersistentStore -Name ([string]$fn_n) -ErrorAction SilentlyContinue
        if ($null -eq $fn_r) { $fn_skipped += 'A rule that the policy turned off is not there any more.'; continue }
        if ([string]$fn_r.Enabled -ne 'False') { $fn_skipped += ('The rule ' + [string]$fn_r.DisplayName + ' was turned on again since; it is left as it is.'); continue }
        $fn_reenable += [string]$fn_n
    }
    $fn_profs = @()
    foreach ($fn_sp in @(Get-Prop $fn_src 'profiles')) {
        $fn_now = Get-PolicyProfile ([string]$fn_sp.name)
        $fn_to = [ordered]@{ name = [string]$fn_sp.name; enabled = ''; defaultInbound = ''; allowInbound = '' }
        $fn_from = [ordered]@{ name = [string]$fn_sp.name; enabled = [string]$fn_now.enabled; defaultInbound = [string]$fn_now.defaultInbound; allowInbound = [string]$fn_now.allowInbound }
        # only what is still as the policy left it goes back
        if ([string]$fn_now.defaultInbound -eq 'Block') { $fn_to['defaultInbound'] = [string]$fn_sp.defaultInbound } elseif ([string]$fn_sp.defaultInbound -ne 'Block') { $fn_skipped += ('The inbound default of the ' + [string]$fn_sp.name + ' profile was changed since; it is left as it is.') }
        if ([string]$fn_now.enabled -eq 'True') { $fn_to['enabled'] = [string]$fn_sp.enabled }
        if ([string]$fn_now.allowInbound -ne 'False' -and [string]$fn_sp.allowInbound -eq 'False') { $fn_to['allowInbound'] = 'False' }
        $fn_profs += [pscustomobject]@{ to = $fn_to; from = $fn_from }
    }
    return [pscustomobject]@{ refusals = $fn_refusals; removed = $fn_removed; reenable = $fn_reenable; profiles = $fn_profs; skipped = $fn_skipped; src = $fn_src }
}
# Would an open session still be allowed once the policy's own rules are gone and the profiles are as they were? '' or the reason.
function Test-PolicyUndoSafe($fn_Plan) {
    $fn_nets = @(Get-PolicyLocalNets)
    $fn_names = @{}
    $fn_ports = @()
    foreach ($fn_x in @(Get-PolicyRdpPorts)) { $fn_names[[string]$fn_x] = 'Remote Desktop'; $fn_ports += [string]$fn_x }
    foreach ($fn_x in @(Get-PolicyWinrmPorts)) { $fn_names[[string]$fn_x] = 'WinRM'; $fn_ports += [string]$fn_x }
    foreach ($fn_x in @(Get-PolicySshPorts)) { $fn_names[[string]$fn_x] = 'SSH'; $fn_ports += [string]$fn_x }
    $fn_sessions = @(Get-PolicySessions $fn_ports $fn_names)
    if ($fn_sessions.Count -eq 0) { return '' }
    $fn_gone = @{}
    foreach ($fn_c in @($fn_Plan.removed)) { $fn_gone[[string]$fn_c.name] = $true }
    # when every profile goes back to allowing inbound connections, nothing is cut
    $fn_openAfter = $true
    foreach ($fn_pp in @($fn_Plan.profiles)) {
        if ([string]$fn_pp.to.defaultInbound -ne 'Allow') { $fn_openAfter = $false }
    }
    if ($fn_openAfter -and @($fn_Plan.profiles).Count -gt 0) { return '' }
    $fn_profiles = @(@($fn_Plan.profiles) | ForEach-Object { [string]$_.to.name })
    $fn_inForce = @(Get-PolicyExisting $fn_profiles 'zz-no-such-prefix-' $fn_sessions $fn_nets)
    foreach ($fn_s in $fn_sessions) {
        $fn_ok = $false
        foreach ($fn_e in $fn_inForce) {
            if ($fn_gone.ContainsKey([string]$fn_e.id)) { continue }
            if (Test-PolicyCovers $fn_e 'TCP' ([string]$fn_s.port) ([string]$fn_s.from) $fn_nets) { $fn_ok = $true; break }
        }
        if (-not $fn_ok) { return 'an open session would be cut' }
    }
    return ''
}
# The undo's saved object: what its revert needs to put the policy back.
function New-PolicyUndoSaved($fn_Req, $fn_Plan) {
    $fn_profs = @()
    foreach ($fn_pp in @($fn_Plan.profiles)) { $fn_profs += [ordered]@{ to = $fn_pp.to; from = $fn_pp.from } }
    return [ordered]@{ kind = 'undo'; opId = [string]$fn_Req.opId; undoes = [string]$fn_Req.undoes; profiles = $fn_profs; removed = @($fn_Plan.removed); reenabled = @($fn_Plan.reenable) }
}
function Invoke-PolicyUndo($fn_Plan) {
    # the profiles first (the same or more open), then the rules that were off, then the policy's own rules
    foreach ($fn_pp in @($fn_Plan.profiles)) {
        Set-PolicyProfile ([string]$fn_pp.to.name) ([string]$fn_pp.to.enabled) ([string]$fn_pp.to.defaultInbound) ([string]$fn_pp.to.allowInbound)
    }
    foreach ($fn_n in @($fn_Plan.reenable)) { Set-PolicyRuleEnabled ([string]$fn_n) 'True' }
    foreach ($fn_c in @($fn_Plan.removed)) { Remove-PolicyRule ([string]$fn_c.name) }
}
function Test-PolicyUndone($fn_Plan) {
    foreach ($fn_c in @($fn_Plan.removed)) {
        if ($null -ne (Get-NetFirewallRule -PolicyStore PersistentStore -Name ([string]$fn_c.name) -ErrorAction SilentlyContinue)) { return 'a rule is still there' }
    }
    foreach ($fn_n in @($fn_Plan.reenable)) {
        $fn_r = Get-NetFirewallRule -PolicyStore PersistentStore -Name ([string]$fn_n) -ErrorAction SilentlyContinue
        if ($null -eq $fn_r -or [string]$fn_r.Enabled -ne 'True') { return 'a rule was not turned on again' }
    }
    return ''
}

function Get-JoinedValue($fn_v) {
    if ($null -eq $fn_v) { return '' }
    return ((@($fn_v) | ForEach-Object { [string]$_ }) -join ',')
}

# Who owns a rule and whether this module may change it (ADR-0101, section 3.4). A rule that Group Policy or Windows sets
# is read-only; so is Core Networking, which keeps the computer on the network. A rule that EasyRMM did not add (owner "other",
# either direction) is changed only through the foreign_* actions, which arm the three-minute revert first ("change" is true);
# the plain actions refuse it (Assert-Writable).
function Get-RuleAccess($fn_rule) {
    $fn_group = ''
    if ($null -ne $fn_rule.Group) { $fn_group = [string]$fn_rule.Group }
    $fn_store = [string]$fn_rule.PolicyStoreSourceType
    $fn_owner = 'other'
    if ($fn_group -ieq 'EasyRMM' -or $fn_group -ieq 'EasyRMM-AgentGuard') { $fn_owner = 'easyrmm' }
    $fn_edit = $true
    $fn_code = ''
    $fn_why = ''
    $fn_change = $false
    if ($fn_store -eq 'GroupPolicy') {
        $fn_owner = 'policy'
        $fn_edit = $false
        $fn_code = 'managed_by_policy'
        $fn_why = 'Set by Group Policy.'
    } elseif ($fn_store -ne 'Local') {
        $fn_owner = 'policy'
        $fn_edit = $false
        $fn_code = 'managed_by_policy'
        $fn_why = 'Set by Windows.'
    } elseif (([string]$fn_rule.Name) -like 'CoreNet-*' -or ([string]$fn_rule.DisplayGroup) -ieq 'Core Networking') {
        $fn_edit = $false
        $fn_code = 'core_networking'
        $fn_why = 'Core Networking keeps this computer on the network, so it is not changed here.'
    } elseif ($fn_owner -ne 'easyrmm') {
        $fn_change = $true
        $fn_why = 'EasyRMM did not add this rule, so a change to it goes back by itself after 3 minutes unless you keep it.'
    }
    return [ordered]@{ owner = $fn_owner; editable = $fn_edit; code = $fn_code; why = $fn_why; change = $fn_change }
}

# One of a rule's filters (kind: port, addr, app, svc, itype, ifc). The bulk read of a filter is keyed by the rule's Name;
# a Name two rules share (a local rule and a Group Policy copy), or one the bulk read missed, asks the rule for its own.
function Get-RuleFilter($fn_rule, $fn_map, $fn_kind, $fn_dup) {
    $fn_key = [string]$fn_rule.Name
    if ($fn_map.ContainsKey($fn_key) -and -not $fn_dup.ContainsKey($fn_key)) { return $fn_map[$fn_key] }
    $fn_found = @()
    try {
        if ($fn_kind -eq 'port') { $fn_found = @($fn_rule | Get-NetFirewallPortFilter) }
        elseif ($fn_kind -eq 'addr') { $fn_found = @($fn_rule | Get-NetFirewallAddressFilter) }
        elseif ($fn_kind -eq 'app') { $fn_found = @($fn_rule | Get-NetFirewallApplicationFilter) }
        elseif ($fn_kind -eq 'svc') { $fn_found = @($fn_rule | Get-NetFirewallServiceFilter) }
        elseif ($fn_kind -eq 'itype') { $fn_found = @($fn_rule | Get-NetFirewallInterfaceTypeFilter) }
        else { $fn_found = @($fn_rule | Get-NetFirewallInterfaceFilter) }
    } catch {
        $fn_found = @()
    }
    if ($fn_found.Count -gt 0) { return $fn_found[0] }
    return $null
}

try {
    $data = [ordered]@{ rdp = @(Get-PolicyRdpPorts); winrm = @(Get-PolicyWinrmPorts); ssh = @(Get-PolicySshPorts) }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
