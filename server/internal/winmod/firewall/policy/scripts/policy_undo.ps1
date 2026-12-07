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

$FwRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKZnVuY3Rpb24gU3RvcC1XaXRoKCRjb2RlLCAkbWVzc2FnZSkgeyB0aHJvdyAoJ0VBU1lSTU0tU1RPUCAnICsgJGNvZGUgKyAnOiAnICsgJG1lc3NhZ2UpIH0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4gKEFEUi0wMTAxLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCk6IHdoYXQgYSBtb2R1bGUgbmVlZHMgdG8gcnVuIHNvbWV0aGluZyBvbiBhIGNvbXB1dGVyIHRoYXQgc3Vydml2ZXMgdGhlIGFnZW50LCB0aGUKIyBzZXJ2ZXIgYW5kIGEgcmVzdGFydC4gQSBqb3VybmFsIGluIHRoZSByZWdpc3RyeSAob25lIEpTT04gdmFsdWUgcGVyIGVudHJ5LCB3cml0dGVuIGFuZCBmbHVzaGVkIHVuZGVyIGEgbWFjaGluZS13aWRlIG11dGV4KSwgYQojIHByb3RlY3RlZCBmb2xkZXIgZm9yIHRoZSBmaWxlcyBhIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBydW5zLCBhbmQgdGhhdCB0YXNrLiBFYWNoIGhlbHBlciB0YWtlcyBhIFJPT1QgbmFtZTogSHlwZXJWICh0aGUgSHlwZXItVgojIHJ1bm5lciksIENoYW5nZSAoa2VlcC1vci1yZXZlcnQgb2YgYSBjaGFuZ2UsIGNoYW5nZS50eHQpIG9yIENBIChhbiBBRCBDUyByZXN0b3JlKS4gVGhlIHJvb3QgbmFtZXMgdGhlIHJlZ2lzdHJ5IGtleQojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cPFJvb3Q+IGFuZCB0aGUgZm9sZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cPFJvb3Q+LgojCiMgVGhlIG1vZHVsZSB0aGF0IGluY2x1ZGVzIHRoaXMgZmlsZSBwcm92aWRlcyBTdG9wLVdpdGggKGl0IGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCkuIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkIChob3N0cnVuL3ByZWZpeC5weSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKZnVuY3Rpb24gR2V0LVByb3AoJGZuX28sICRmbl9uYW1lKSB7CiAgICBpZiAoJG51bGwgLW5lICRmbl9vIC1hbmQgJG51bGwgLW5lICRmbl9vLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKSB7IHJldHVybiAkZm5fby4kZm5fbmFtZSB9CiAgICByZXR1cm4gJG51bGwKfQoKZnVuY3Rpb24gR2V0LU5vd1RleHQgewogICAgcmV0dXJuIFtkYXRldGltZV06OlV0Y05vdy5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQojIEEgdGltZSBmcm9tIHRoZSBqb3VybmFsICh0ZXh0LCBvciBhIGRhdGUgd2hlbiBQb3dlclNoZWxsIDcgYWxyZWFkeSBtYWRlIG9uZSkgYXMgVVRDLCBvciAkbnVsbCBmb3Igbm90aGluZy4KZnVuY3Rpb24gQ29udmVydFRvLVV0Y1RpbWUoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YgLW9yIFtzdHJpbmddJGZuX3YgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBpZiAoJGZuX3YgLWlzIFtkYXRldGltZV0pIHsgcmV0dXJuICRmbl92LlRvVW5pdmVyc2FsVGltZSgpIH0KICAgICRmbl9zdHlsZXMgPSBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbAogICAgcmV0dXJuIFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX3YsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsICRmbl9zdHlsZXMpCn0KZnVuY3Rpb24gQ29udmVydFRvLVRpbWVUZXh0KCRmbl92KSB7CiAgICAkZm5fdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl92CiAgICBpZiAoJG51bGwgLWVxICRmbl90KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX3QuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3MuZmZmWicsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUpCn0KZnVuY3Rpb24gR2V0LUhvc3RCb290VGltZSB7CiAgICAkZm5fb3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl9vcy5MYXN0Qm9vdFVwVGltZSkuVG9Vbml2ZXJzYWxUaW1lKCkKfQojIFNldHMgYSBwcm9wZXJ0eSwgYWRkaW5nIGl0IHRvIGFuIG9iamVjdCByZWFkIGZyb20gSlNPTiB0aGF0IGRvZXMgbm90IGhhdmUgaXQgeWV0ICh0aGUgc2NoZW1hIG9ubHkgZXZlciBncm93cykuCmZ1bmN0aW9uIFNldC1Qcm9wKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lLCAkZm5fVmFsdWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fTmFtZV0pIHsgJGZuX28uJGZuX05hbWUgPSAkZm5fVmFsdWUgfSBlbHNlIHsgQWRkLU1lbWJlciAtSW5wdXRPYmplY3QgJGZuX28gLU5vdGVQcm9wZXJ0eU5hbWUgJGZuX05hbWUgLU5vdGVQcm9wZXJ0eVZhbHVlICRmbl9WYWx1ZSAtRm9yY2UgfQp9CiMgQSBmaWVsZCBvZiBhbiBvYmplY3Qgb3Igb2YgYSBoYXNodGFibGUgKEdldC1Qcm9wIHJlYWRzIGFuIG9iamVjdCdzIHByb3BlcnRpZXMgb25seSkuCmZ1bmN0aW9uIEdldC1GaWVsZCgkZm5fbywgW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9vIC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fby5Db250YWlucygkZm5fTmFtZSkpIHsgcmV0dXJuICRmbl9vWyRmbl9OYW1lXSB9CiAgICAgICAgcmV0dXJuICRudWxsCiAgICB9CiAgICByZXR1cm4gKEdldC1Qcm9wICRmbl9vICRmbl9OYW1lKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1TZWNvbmRzTGltaXQoJGZuX3YsIFtpbnRdJGZuX0RlZmF1bHQpIHsKICAgICRmbl9uID0gMAogICAgaWYgKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl92LCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1ndCAwKSB7IHJldHVybiAkZm5fbiB9CiAgICByZXR1cm4gJGZuX0RlZmF1bHQKfQoKIyAtLS0tIHRoZSByZWdpc3RyeTogb25lIGtleSBwZXIgb3BlcmF0aW9uLCBvbmUgSlNPTiB2YWx1ZSBpbiBpdCAoYWxsIG9yIG5vdGhpbmcpIC0tLS0KIyBUaGUgd29yZHMgYSByZWZ1c2FsIHVzZXMgZm9yIGEgcm9vdC4KZnVuY3Rpb24gR2V0LUhvc3RSdW5MYWJlbChbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnSHlwZXItVicgfQogICAgaWYgKCRmbl9Sb290IC1lcSAnQ2hhbmdlJykgeyByZXR1cm4gJ2NoYW5nZScgfQogICAgcmV0dXJuICRmbl9Sb290Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5CYXNlIHsKICAgIHJldHVybiBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKfQojIFRoZSByb290IGtleSBpcyBtYWRlIHdpdGggYW4gYWNjZXNzIGxpc3Qgb2YgU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5LCBzbyBhIHVzZXIgY2Fubm90IHdyaXRlIGEgam91cm5hbCBlbnRyeSBvciBhIGhvbGQuCmZ1bmN0aW9uIEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmdbXV0kZm5fU3VicykgewogICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgewogICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkdHJ1ZSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9ycyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuUmVnaXN0cnlTZWN1cml0eQogICAgICAgICAgICAgICAgJGZuX3JzLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlBBSShBO0NJO0tBOzs7U1kpKEE7Q0k7S0E7OztCQSknKQogICAgICAgICAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLkNyZWF0ZVN1YktleSgkZm5fcGF0aCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleVBlcm1pc3Npb25DaGVja106OlJlYWRXcml0ZVN1YlRyZWUsICRmbl9ycykKICAgICAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1N1YnMpKSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX3MpOyAkZm5fay5DbG9zZSgpIH0KICAgICAgICAkZm5fa2V5LkNsb3NlKCkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIE9wZW4tSG9zdFJ1bktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgewogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICAgICBpZiAoJGZuX1N1YiAtbmUgJycpIHsgJGZuX3BhdGggPSAkZm5fcGF0aCArICdcJyArICRmbl9TdWIgfQogICAgICAgIHJldHVybiAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkZm5fV3JpdGUpCiAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBUZXN0LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9rLkNsb3NlKCkKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIE5ldy1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX1N1Yik7ICRmbl9rLkNsb3NlKCkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rZXkgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJycgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgeyByZXR1cm4gfQogICAgdHJ5IHsgJGZuX2tleS5EZWxldGVTdWJLZXlUcmVlKCRmbl9TdWIsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blN1YktleU5hbWVzKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuIEAoKSB9CiAgICB0cnkgeyByZXR1cm4gQCgkZm5fay5HZXRTdWJLZXlOYW1lcygpKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuICRudWxsIH0KICAgIHRyeSB7IHJldHVybiAkZm5fay5HZXRWYWx1ZSgkZm5fTmFtZSkgfSBmaW5hbGx5IHsgJGZuX2suQ2xvc2UoKSB9Cn0KIyBBIHZhbHVlIGlzIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdG8gZGlzayBiZWZvcmUgYW55dGhpbmcgZWxzZSBnb2VzIG9uLgpmdW5jdGlvbiBTZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIGlzIG5vdCB0aGVyZS4nKSB9CiAgICB0cnkgewogICAgICAgICRmbl9rLlNldFZhbHVlKCRmbl9OYW1lLCAkZm5fVGV4dCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZhbHVlS2luZF06OlN0cmluZykKICAgICAgICAkZm5fay5GbHVzaCgpCiAgICB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZWFkLUhvc3RSdW5Kc29uKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX3QgPSBHZXQtSG9zdFJ1blZhbHVlICRmbl9Sb290ICRmbl9TdWIgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QgLW9yIFtzdHJpbmddJGZuX3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRmbl90KSkKfQojIFRoZSB3aG9sZSBrZXkgb2YgYSByb290LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsgJGZuX2Jhc2UuRGVsZXRlU3ViS2V5VHJlZSgnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KCiMgLS0tLSB0aGUgbXV0ZXhlcyAoU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5KSAtLS0tCmZ1bmN0aW9uIE5ldy1OYW1lZE11dGV4KFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9jcmVhdGVkID0gJGZhbHNlCiAgICB0cnkgewogICAgICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4U2VjdXJpdHkKICAgICAgICBmb3JlYWNoICgkZm5fc2lkIGluIEAoJ1MtMS01LTE4JywgJ1MtMS01LTMyLTU0NCcpKSB7CiAgICAgICAgICAgICRmbl93aG8gPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyICRmbl9zaWQKICAgICAgICAgICAgJGZuX3J1bGUgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4QWNjZXNzUnVsZSAoJGZuX3dobywgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4UmlnaHRzXTo6RnVsbENvbnRyb2wsIFtTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5BY2Nlc3NDb250cm9sVHlwZV06OkFsbG93KQogICAgICAgICAgICAkZm5fc2VjLkFkZEFjY2Vzc1J1bGUoJGZuX3J1bGUpCiAgICAgICAgfQogICAgICAgIHJldHVybiAoTmV3LU9iamVjdCBTeXN0ZW0uVGhyZWFkaW5nLk11dGV4KCRmYWxzZSwgJGZuX05hbWUsIFtyZWZdJGZuX2NyZWF0ZWQsICRmbl9zZWMpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSkpCiAgICB9Cn0KIyBUaGUgam91cm5hbCdzIG11dGV4OiBHbG9iYWxcRWFzeVJNTS1IeXBlclYtSm91cm5hbCwgR2xvYmFsXEVhc3lSTU0tQ2hhbmdlLCBHbG9iYWxcRWFzeVJNTS1DQS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5NdXRleE5hbWUoW3N0cmluZ10kZm5fUm9vdCkgewogICAgaWYgKCRmbl9Sb290IC1lcSAnSHlwZXJWJykgeyByZXR1cm4gJ0dsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsJyB9CiAgICByZXR1cm4gKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QpCn0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1Ib3N0UnVuIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stSG9zdFJ1bihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoR2V0LUhvc3RSdW5NdXRleE5hbWUgJGZuX1Jvb3QpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMzAwMDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsKICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBvbiB0aGlzIGNvbXB1dGVyIGlzIGJ1c3kuIFRyeSBhZ2Fpbi4nKQogICAgfQogICAgcmV0dXJuICRmbl9teAp9CmZ1bmN0aW9uIFVubG9jay1Ib3N0UnVuKCRmbl9NeCkgewogICAgdHJ5IHsgJGZuX014LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRmbl9NeC5EaXNwb3NlKCkKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJvb3QncyBydW5uZXIgbXV0ZXg6IHRoZSBtdXRleCBpcyBhc2tlZCBmb3IsIGFuZCB0YWtlbiBvbmx5IGlmIG5vYm9keSBoYXMgaXQuCmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blJ1bm5pbmcoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX214ID0gTmV3LU5hbWVkTXV0ZXggKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QgKyAnLVJ1bm5lcicpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKCRmbl9nb3QpIHsgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgJGZuX214LkRpc3Bvc2UoKQogICAgcmV0dXJuICgtbm90ICRmbl9nb3QpCn0KCiMgLS0tLSB0aGUgZm9sZGVyIGFuZCBmaWxlcyBvZiBhIHJvb3QsIGFuZCB0aGUgc2NoZWR1bGVkIHRhc2sgdGhhdCBydW5zIHRoZW0gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtU2hhMjU2VGV4dChbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgIHRyeSB7IHJldHVybiAoW0JpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRmbl9zaGEuQ29tcHV0ZUhhc2goW1N5c3RlbS5UZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRCeXRlcygkZm5fVGV4dCkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSkgfSBmaW5hbGx5IHsgJGZuX3NoYS5EaXNwb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuRm9sZGVyKFtzdHJpbmddJGZuX1Jvb3QpIHsgcmV0dXJuIChKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpKSAoJ0Vhc3lSTU1cJyArICRmbl9Sb290KSkgfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkFjbFRleHQgeyByZXR1cm4gJ0Q6UChBO09JQ0k7RkE7OztTWSkoQTtPSUNJO0ZBOzs7QkEpJyB9CiMgJ29rJywgJ21pc3NpbmcnLCBvciAnYWNsJyAoYW4gb3duZXIgb3RoZXIgdGhhbiBTWVNURU0gb3IgQWRtaW5pc3RyYXRvcnMsIG9yIGFueSBvdGhlciBhY2Nlc3MgbGlzdDogbmV2ZXIgcmVwYWlyZWQgYnkgaXRzZWxmKS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZiAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJ21pc3NpbmcnIH0KICAgICRmbl9hY2wgPSBHZXQtQWNsIC1MaXRlcmFsUGF0aCAkZm5fZgogICAgJGZuX293bmVyID0gJGZuX2FjbC5HZXRPd25lcihbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZQogICAgaWYgKCRmbl9vd25lciAtbmUgJ1MtMS01LTE4JyAtYW5kICRmbl9vd25lciAtbmUgJ1MtMS01LTMyLTU0NCcpIHsgcmV0dXJuICdhY2wnIH0KICAgICMgV2luZG93cyBhZGRzIHRoZSBhdXRvLWluaGVyaXRlZCBmbGFnIChBSSkgd2hlbmV2ZXIgYW4gYWRtaW5pc3RyYXRvciBlZGl0cyBhIHByb3RlY3RlZCBsaXN0OyB3aG8gaGFzIGFjY2VzcyBkb2VzIG5vdCBjaGFuZ2UKICAgIGlmICgoJGZuX2FjbC5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnQWNjZXNzJykgLXJlcGxhY2UgJ15EOlBBSScsICdEOlAnKSAtbmUgKEdldC1Ib3N0UnVuQWNsVGV4dCkpIHsgcmV0dXJuICdhY2wnIH0KICAgIHJldHVybiAnb2snCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX2YgPSBHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdAogICAgJGZuX3BhcmVudCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhcmVudCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX3BhcmVudCB9CiAgICAkZm5fc2VjID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5EaXJlY3RvcnlTZWN1cml0eQogICAgJGZuX3NlYy5TZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgoR2V0LUhvc3RSdW5BY2xUZXh0KSkKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2YsICRmbl9zZWMpCn0KZnVuY3Rpb24gV3JpdGUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpICRmbl9OYW1lCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRmbl9ub3cgPSBHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX3BhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpCiAgICAgICAgaWYgKCRmbl9ub3cgLWVxICRmbl9TaGEpIHsgcmV0dXJuIH0KICAgIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06OldyaXRlQWxsVGV4dCgkZm5fcGF0aCwgJGZuX1RleHQsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKfQojIEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgdGhlIHJvb3QncyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSAoYSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHksIGFuZAojICVQcm9ncmFtRmlsZXMlXEVhc3lSTU0gd2hlbiB0aGF0IGlzIHRoZW4gZW1wdHkpLiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5GaWxlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaXIgPSAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpLlRyaW1FbmQoJ1wnKQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSAtb3IgKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9kaXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9mdWxsLCAkZmFsc2UpCiAgICAgICAgICAgICMgdGhlIGZvbGRlciBhYm92ZSBpdCwgbWFkZSBmb3IgdGhlIHJ1bm5lciwgZ29lcyB0b28gd2hlbiBub3RoaW5nIGVsc2UgKHRoZSBhZ2VudCdzIGZpbGVzKSBpcyBpbiBpdAogICAgICAgICAgICAkZm5fdXAgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2Z1bGwKICAgICAgICAgICAgdHJ5IHsgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3VwIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX3VwLCAkZmFsc2UpIH0gfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICByZXR1cm4gJHRydWUKICAgICAgICB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2l0ZW0uUFNJc0NvbnRhaW5lcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX2Z1bGwpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uOiBhIGZpeGVkIHRleHQsIHdyaXR0ZW4gaGVyZSBhbmQgbm93aGVyZSBlbHNlLiBCZWZvcmUgaXQgcnVucyB0aGUgZmlsZSBpdCBjaGVja3MgdGhlIGZvbGRlcidzIG93bmVyIGFuZAojIGFjY2VzcyBsaXN0IGFuZCB0aGUgZmlsZSdzIFNIQS0yNTYsIHJlYWRpbmcgdGhlIGJ5dGVzIG9uY2UgYW5kIHJ1bm5pbmcgdGhvc2UgYnl0ZXM7IGl0IGVuZHMgd2l0aCBleGl0IGNvZGUgOSBvbiBhbnkgZGlmZmVyZW5jZS4KIyBQcmVmaXggaXMgUG93ZXJTaGVsbCB0ZXh0IHRoYXQgc2V0cyB2YXJpYWJsZXMgZm9yIHRoZSBydW5uZXIgZmlyc3QgKGEgd29yayB0YXNrIG5hbWVzIGl0cyBvcGVyYXRpb24gYW5kIHN0ZXApOyBTaGFWYXIgaXMgdGhlIG5hbWUKIyBvZiB0aGUgdmFyaWFibGUgdGhlIGNvbW1hbmQgc2V0cyB0byB0aGUgcnVubmVyJ3MgU0hBLTI1NiAoSHZSdW5TaGEgZm9yIEh5cGVyLVYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9GaWxlTmFtZSwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgsIFtzdHJpbmddJGZuX1NoYVZhcikgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggJGZuX0ZvbGRlciAkZm5fRmlsZU5hbWUKICAgICMgV3JpdHRlbiB3aXRoIH4gZm9yIHRoZSBkb2xsYXIgc2lnbjogZ2VuLnNoIHJlbmFtZXMgZXZlcnkgZG9sbGFyLW5hbWUgb2YgdGhpcyBmaWxlLCBzdHJpbmdzIGluY2x1ZGVkLgogICAgJGZuX3QgPSAne1BSRUZJWH1+e1ZBUn09Jyd7U0hBfScnO35mPScne0ZJTEV9Jyc7fmE9R2V0LUFjbCAtTGl0ZXJhbFBhdGggKFNwbGl0LVBhdGggLUxpdGVyYWxQYXRoIH5mKTsnCiAgICAkZm5fdCArPSAnfm89fmEuR2V0T3duZXIoW1NlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZTtpZih+byAtbmUgJydTLTEtNS0xOCcnIC1hbmQgfm8gLW5lICcnUy0xLTUtMzItNTQ0Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ2lmKCh+YS5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnJ0FjY2VzcycnKSAtcmVwbGFjZSAnJ15EOlBBSScnLCcnRDpQJycpIC1uZSAnJ3tBQ0x9Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ35iPVtJTy5GaWxlXTo6UmVhZEFsbEJ5dGVzKH5mKTt+aD1bQml0Q29udmVydGVyXTo6VG9TdHJpbmcoW1NlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKS5Db21wdXRlSGFzaCh+YikpLlJlcGxhY2UoJyctJycsJycnJykuVG9Mb3dlcigpOycKICAgICRmbl90ICs9ICdpZih+aCAtbmUgJyd7U0hBfScnKXtleGl0IDl9Oy4gKFtzY3JpcHRibG9ja106OkNyZWF0ZShbVGV4dC5FbmNvZGluZ106OlVURjguR2V0U3RyaW5nKH5iKSkpJwogICAgcmV0dXJuICRmbl90LlJlcGxhY2UoJ3tQUkVGSVh9JywgJGZuX1ByZWZpeCkuUmVwbGFjZSgne1ZBUn0nLCAkZm5fU2hhVmFyKS5SZXBsYWNlKCd7U0hBfScsICRmbl9TaGEpLlJlcGxhY2UoJ3tGSUxFfScsICRmbl9maWxlKS5SZXBsYWNlKCd7QUNMfScsIChHZXQtSG9zdFJ1bkFjbFRleHQpKS5SZXBsYWNlKCd+JywgW3N0cmluZ11bY2hhcl0zNikKfQpmdW5jdGlvbiBHZXQtVGFza0FyZ3VtZW50cyhbc3RyaW5nXSRmbl9Db21tYW5kKSB7CiAgICByZXR1cm4gKCctTm9Qcm9maWxlIC1Ob25JbnRlcmFjdGl2ZSAtRXhlY3V0aW9uUG9saWN5IEJ5cGFzcyAtQ29tbWFuZCAiJyArICRmbl9Db21tYW5kICsgJyInKQp9CmZ1bmN0aW9uIEdldC1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KIyAkZm5fVHJpZ2dlcnMgaXMgYSBsaXN0IG9mIHRyaWdnZXJzIChub25lOiB0aGUgdGFzayBydW5zIG9ubHkgd2hlbiBzdGFydGVkKTsgJGZuX1doZW5BdmFpbGFibGUgcnVucyBhIG1pc3NlZCBzdGFydCBhcyBzb29uIGFzIGl0IGNhbi4KZnVuY3Rpb24gUmVnaXN0ZXItSG9zdFJ1blRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgJGZuX1RyaWdnZXJzLCBbYm9vbF0kZm5fV2hlbkF2YWlsYWJsZSkgewogICAgJGZuX3Rhc2tBcmdzID0gR2V0LVRhc2tBcmd1bWVudHMgJGZuX0NvbW1hbmQKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlIC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSAtYW5kIFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMgLWNlcSAkZm5fdGFza0FyZ3MpIHsgcmV0dXJuIH0KICAgICRmbl9leGUgPSBKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ1dpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAkZm5fYWN0aW9uID0gTmV3LVNjaGVkdWxlZFRhc2tBY3Rpb24gLUV4ZWN1dGUgJGZuX2V4ZSAtQXJndW1lbnQgJGZuX3Rhc2tBcmdzCiAgICAkZm5fcHJpbmNpcGFsID0gTmV3LVNjaGVkdWxlZFRhc2tQcmluY2lwYWwgLVVzZXJJZCAnUy0xLTUtMTgnIC1Mb2dvblR5cGUgU2VydmljZUFjY291bnQgLVJ1bkxldmVsIEhpZ2hlc3QKICAgICRmbl9zZXR0aW5ncyA9IE5ldy1TY2hlZHVsZWRUYXNrU2V0dGluZ3NTZXQgLU11bHRpcGxlSW5zdGFuY2VzIElnbm9yZU5ldyAtRXhlY3V0aW9uVGltZUxpbWl0IChbVGltZVNwYW5dOjpaZXJvKSAtQWxsb3dTdGFydElmT25CYXR0ZXJpZXMgLURvbnRTdG9wSWZHb2luZ09uQmF0dGVyaWVzCiAgICBpZiAoJGZuX1doZW5BdmFpbGFibGUpIHsgJGZuX3NldHRpbmdzLlN0YXJ0V2hlbkF2YWlsYWJsZSA9ICR0cnVlIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX1RyaWdnZXJzIC1hbmQgQCgkZm5fVHJpZ2dlcnMpLkNvdW50IC1ndCAwKSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLVRyaWdnZXIgQCgkZm5fVHJpZ2dlcnMpIC1Gb3JjZQogICAgfSBlbHNlIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtRm9yY2UKICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biwga2VlcCBvciByZXZlcnQgKE9XTkVSMTIwNSBwbGFuIHNlY3Rpb24gMi4xIGFuZCAyLjMsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKS4gQSBjaGFuZ2UgdG8gYSBjb21wdXRlciBpcyBhcm1lZCBvbiB0aGUKIyBjb21wdXRlciBiZWZvcmUgYW55dGhpbmcgaXMgYWx0ZXJlZDogd2hhdCB0byBwdXQgYmFjayBpcyBzYXZlZCwgYSBydW5uZXIgZmlsZSBpcyBwaW5uZWQgaW4gJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxDaGFuZ2UsIGFuZCBhCiMgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHB1dHMgdGhlIGNoYW5nZSBiYWNrIHVubGVzcyBzb21lYm9keSBrZWVwcyBpdC4gVGhlIHRhc2sgZG9lcyBub3QgZGVwZW5kIG9uIHRoZSBhZ2VudCwgdGhlIHNlcnZlciBvciB0aGUKIyBuZXR3b3JrOiBpdCBzdXJ2aXZlcyB0aGUgYWdlbnQgZHlpbmcsIGEgcmVzdGFydCBhbmQgYSBwb3dlci1vZmYgYWNyb3NzIHRoZSBkZWFkbGluZS4KIwojIE9uZSBvcGVuIGNoYW5nZSBwZXIgY29tcHV0ZXI6IHRoZSByb290IGtleSBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXENoYW5nZSBoYXMgYSB2YWx1ZSAiY3VycmVudCIgdGhhdCBuYW1lcyB0aGUgYXJtZWQgY2hhbmdlLCBhbmQKIyBldmVyeSB3cml0ZSBnb2VzIHVuZGVyIEdsb2JhbFxFYXN5Uk1NLUNoYW5nZS4gVGhlIHJlY29yZCBpcyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXENoYW5nZVxPcHNcPG9wSWQ+LCB2YWx1ZSAiZW50cnkiLCBvbmUgSlNPTgojIGRvY3VtZW50IGluIHRoZSBqb3VybmFsJ3MgZW52ZWxvcGUgKGpvdXJuYWxWZXJzaW9uLCBvcElkLCBraW5kLCBhY3Rpb24sIHN0YXRlLCByZXZpc2lvbiwgYm9vdFRpbWUsIGNyZWF0ZWRBdCwgdXBkYXRlZEF0LCBlbmRlZEF0LAojIGVycm9yKSBhbmQgYSAicmV2ZXJ0IiBvYmplY3Q6IG1vZHVsZSwgZGVhZGxpbmVVdGMsIHdpbmRvd1NlY29uZHMsIHRpY2tBdEFybSwgdGlja0ZyZXF1ZW5jeSwgYm9vdEF0QXJtLCBzYXZlZCwgd2FpdFNlcnZpY2VzLCBydW5uZXJGaWxlLAojIHJ1bm5lclNoYSwgcHJvYmVSZXF1ZXN0ZWQsIHByb2JlZEF0LCBrZXB0QXQsIGZvcmNlQXQsIGR1ZUJ5LCByZXN1bHQuIFN0YXRlczogYXJtaW5nLCBhcm1lZCwga2VwdCwgcmV2ZXJ0aW5nLCByZXZlcnRlZCwKIyByZXZlcnRfZmFpbGVkLgojCiMgQSBtb2R1bGUgaW5jbHVkZXMgdGhpcyBmaWxlIGFmdGVyIGxpYi50eHQgYW5kIHdyaXRlcywgaW4gaXRzIHJ1bm5lciBmaWxlLCB0aGUgZnVuY3Rpb25zCiMgICBSZXN0b3JlLUNoYW5nZVN0YXRlKCRmbl9FKSAgIHB1dHMgdGhlIGNoYW5nZSBiYWNrLCByZWFkcyBpdCBiYWNrLCByZXR1cm5zIHsgb2sgPSAkZm5fYm9vbDsgZXJyb3JzID0gQCgndGV4dCcpIH0KIyAgIFRlc3QtQ2hhbmdlUHJvYmUoJGZuX0UpICAgICAgKG9wdGlvbmFsKSB0aGUgZHJ5IHJ1bjogJHRydWUgd2hlbiB0aGUgcmVzdG9yZSBjb3VsZCBydW4gbm93CiMgYW5kIGVuZHMgdGhlIHJ1bm5lciB3aXRoOiBJbnZva2UtQ2hhbmdlUnVubmVyICRmbl9DaGFuZ2VPcElkICAgKCRmbl9DaGFuZ2VPcElkIGlzIHNldCBieSB0aGUgdGFzaydzIGNvbW1hbmQpLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgVHJ1ZSB3aGlsZSBhbnkgY2hhbmdlIGlzIG9wZW4gb24gdGhpcyBjb21wdXRlcjogYXJtZWQsIHJldmVydGluZywgb3IgYXJtaW5nIGZvciBsZXNzIHRoYW4gdHdvIG1pbnV0ZXMgKGEgY3Jhc2ggd2hpbGUgYXJtaW5nCiMgY2Fubm90IGJsb2NrIGEgY29tcHV0ZXIgZm9yIGdvb2QpLiBJdCBpcyBzZWxmLWNvbnRhaW5lZCwgdGFrZXMgbm8gbG9jaywgYW5kIGEgY29weSBvZiBpdCBpcyBpbiB0aGUgaGFyZGVuaW5nIHNjcmlwdCAoYSB0ZXN0CiMgY29tcGFyZXMgdGhlbSk6IGEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIHJlYWQgY291bnRzIGFzIG9wZW4sIHNvIG5vdGhpbmcgaXMgd3JpdHRlbiBvbiBhIGRvdWJ0LgpmdW5jdGlvbiBUZXN0LUNoYW5nZUJ1c3kgewogICAgdHJ5IHsKICAgICAgICAkZm5fYmFzZSA9IFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9yb290ID0gJGZuX2Jhc2UuT3BlblN1YktleSgnU09GVFdBUkVcRWFzeVJNTVxDaGFuZ2UnKQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9yb290KSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX2lkID0gW3N0cmluZ10kZm5fcm9vdC5HZXRWYWx1ZSgnY3VycmVudCcpCiAgICAgICAgICAgICAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgICAgICRmbl9vcHMgPSAkZm5fcm9vdC5PcGVuU3ViS2V5KCdPcHNcJyArICRmbl9pZCkKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX29wcykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgICAgIHRyeSB7ICRmbl90ZXh0ID0gW3N0cmluZ10kZm5fb3BzLkdldFZhbHVlKCdlbnRyeScpIH0gZmluYWxseSB7ICRmbl9vcHMuQ2xvc2UoKSB9CiAgICAgICAgICAgIH0gZmluYWxseSB7ICRmbl9yb290LkNsb3NlKCkgfQogICAgICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQogICAgICAgICRmbl9lID0gQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3RleHQKICAgICAgICBpZiAoJGZuX2Uuc3RhdGUgLWVxICdhcm1lZCcgLW9yICRmbl9lLnN0YXRlIC1lcSAncmV2ZXJ0aW5nJykgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmICgkZm5fZS5zdGF0ZSAtZXEgJ2FybWluZycpIHsKICAgICAgICAgICAgJGZuX2F0ID0gJGZuX2UuY3JlYXRlZEF0CiAgICAgICAgICAgIGlmICgkZm5fYXQgLWlzbm90IFtkYXRldGltZV0pIHsgJGZuX2F0ID0gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fYXQsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsIChbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbCkpIH0KICAgICAgICAgICAgcmV0dXJuICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0LlRvVW5pdmVyc2FsVGltZSgpKS5Ub3RhbFNlY29uZHMgLWx0IDEyMCkKICAgICAgICB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfSBjYXRjaCB7IHJldHVybiAkdHJ1ZSB9Cn0KCmZ1bmN0aW9uIEdldC1DaGFuZ2VUYXNrTmFtZShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoJ0Vhc3lSTU0gY2hhbmdlIHJldmVydCAnICsgJGZuX09wSWQuU3Vic3RyaW5nKDAsIDgpKSB9CmZ1bmN0aW9uIEdldC1DaGFuZ2VSdW5uZXJGaWxlKFtzdHJpbmddJGZuX01vZHVsZSwgW3N0cmluZ10kZm5fU2hhKSB7IHJldHVybiAoJGZuX01vZHVsZSArICctcmV2ZXJ0LScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgfQpmdW5jdGlvbiBJbml0aWFsaXplLUNoYW5nZVJlZ2lzdHJ5IHsgSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkgJ0NoYW5nZScgQCgnT3BzJykgfQpmdW5jdGlvbiBMb2NrLUNoYW5nZSB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdDaGFuZ2UnKSB9CmZ1bmN0aW9uIFVubG9jay1DaGFuZ2UoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CmZ1bmN0aW9uIFJlYWQtQ2hhbmdlKFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyBhIHJlY29yZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgY2hhbmdlIGxvY2suIEV2ZXJ5IHdyaXRlIHJhaXNlcyB0aGUgcmV2aXNpb24gYW5kIHNldHMgdGhlIGhvc3QncyBib290IHRpbWUgYW5kIHRoZSB0aW1lLgpmdW5jdGlvbiBXcml0ZS1DaGFuZ2UoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdKEdldC1Qcm9wICRmbl9FICdyZXZpc2lvbicpICsgMSkKICAgIHRyeSB7IFNldC1Qcm9wICRmbl9FICdib290VGltZScgKENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl9zdWIgPSAnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQKICAgIE5ldy1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICRmbl9zdWIKICAgIFNldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJGZuX3N1YiAnZW50cnknIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMCkKfQpmdW5jdGlvbiBTZXQtQ2hhbmdlQ3VycmVudChbc3RyaW5nXSRmbl9PcElkKSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnICRmbl9PcElkIH0KIyBDbGVhcnMgImN1cnJlbnQiIHdoZW4gaXQgc3RpbGwgbmFtZXMgdGhpcyBjaGFuZ2UuCmZ1bmN0aW9uIENsZWFyLUNoYW5nZUN1cnJlbnQoW3N0cmluZ10kZm5fT3BJZCkgewogICAgaWYgKFtzdHJpbmddKEdldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnKSAtZXEgJGZuX09wSWQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcgJycgfQp9CiMgVGhlIG9wZW4gY2hhbmdlLCBvciAkbnVsbC4gVGhlIGNhbGxlciBtYXkgaG9sZCB0aGUgbG9jayBvciBub3QgKGEgcmVhZCkuCmZ1bmN0aW9uIEdldC1DaGFuZ2VPcGVuIHsKICAgICRmbl9pZCA9IFtzdHJpbmddKEdldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnKQogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX2lkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICBpZiAoJGZuX3MgLWVxICdhcm1lZCcgLW9yICRmbl9zIC1lcSAncmV2ZXJ0aW5nJykgeyByZXR1cm4gJGZuX2UgfQogICAgaWYgKCRmbl9zIC1lcSAnYXJtaW5nJykgewogICAgICAgICRmbl9hdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnY3JlYXRlZEF0JykKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9hdCAtYW5kIChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fYXQpLlRvdGFsU2Vjb25kcyAtbHQgMTIwKSB7IHJldHVybiAkZm5fZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBOZXctQ2hhbmdlUmVzdWx0KFtib29sXSRmbl9PaywgW3N0cmluZ10kZm5fQ29kZSwgW3N0cmluZ10kZm5fUmVhc29uKSB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX09rOyBjb2RlID0gJGZuX0NvZGU7IHJlYXNvbiA9ICRmbl9SZWFzb247IGRldGFpbCA9ICcnOyBzdGF0ZSA9ICRudWxsOyBkZWFkbGluZVV0YyA9ICRudWxsIH0KfQoKIyAtLS0tIHRpbWU6IHR3byBjbG9ja3MsIGFuZCB3aGljaGV2ZXIgY29tZXMgZmlyc3QgLS0tLQojIFRoZSBtb25vdG9uaWMgY2xvY2s6IFN0b3B3YXRjaC5HZXRUaW1lc3RhbXAgaXMgYW4gSW50NjQgY291bnQgb2YgdGlja3Mgb2YgYSBmaXhlZCBmcmVxdWVuY3ksIG5vdCBjaGFuZ2VkIGJ5IHNldHRpbmcgdGhlIGNsb2NrLCBhbmQKIyBwcmVzZW50IG9uIC5ORVQgRnJhbWV3b3JrIChXaW5kb3dzIFBvd2VyU2hlbGwgNS4xKS4gRW52aXJvbm1lbnQuVGlja0NvdW50IGlzIG5vdCB1c2VkOiBpdCBpcyBhbiBJbnQzMiB0aGF0IGdvZXMgbmVnYXRpdmUgYWZ0ZXIgMjQuOQojIGRheXMgYW5kIHdyYXBzIGFmdGVyIDQ5LjcuCmZ1bmN0aW9uIEdldC1DaGFuZ2VUaWNrIHsgcmV0dXJuIFtTeXN0ZW0uRGlhZ25vc3RpY3MuU3RvcHdhdGNoXTo6R2V0VGltZXN0YW1wKCkgfQojIE1pbGxpc2Vjb25kcyBzaW5jZSBhcm1pbmcgb24gdGhlIG1vbm90b25pYyBjbG9jaywgb3IgLTEgd2hlbiBpdCBjYW5ub3QgYmUgdG9sZCAoYW5vdGhlciBzdGFydCBvZiB0aGUgY29tcHV0ZXIsIHdoaWNoIHJlc3RhcnRzIHRoZQojIGNvdW50KS4gJGZuX05vdyBpcyBhIHRpbWVzdGFtcCwgb3IgLTEgZm9yIHRoZSBjbG9jaydzIG93bi4KZnVuY3Rpb24gR2V0LUNoYW5nZUVsYXBzZWRNcygkZm5fRSwgW2ludDY0XSRmbl9Ob3cpIHsKICAgICRmbl9yID0gR2V0LVByb3AgJGZuX0UgJ3JldmVydCcKICAgICRmbl9hdCA9IEdldC1Qcm9wICRmbl9yICd0aWNrQXRBcm0nCiAgICAkZm5fZnJlcSA9IEdldC1Qcm9wICRmbl9yICd0aWNrRnJlcXVlbmN5JwogICAgJGZuX2Jvb3RBdEFybSA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fciAnYm9vdEF0QXJtJykKICAgIGlmICgkbnVsbCAtZXEgJGZuX2F0IC1vciAkbnVsbCAtZXEgJGZuX2ZyZXEgLW9yICRudWxsIC1lcSAkZm5fYm9vdEF0QXJtKSB7IHJldHVybiAtMSB9CiAgICBpZiAoJGZuX05vdyAtbHQgMCkgeyAkZm5fTm93ID0gR2V0LUNoYW5nZVRpY2sgfQogICAgaWYgKCRmbl9Ob3cgLWx0IFtpbnQ2NF0kZm5fYXQgLW9yIFtpbnQ2NF0kZm5fZnJlcSAtbGUgMCkgeyByZXR1cm4gLTEgfQogICAgIyB0aGUgYm9vdCB0aW1lIG1vdmVzIHdpdGggdGhlIGNsb2NrLCBzbyBhIHN0ZXAgb2YgdGhlIGNsb2NrIGlzIGFsbG93ZWQgZm9yOyBhIHJlc3RhcnQgaXMgbm90CiAgICB0cnkgeyBpZiAoW21hdGhdOjpBYnMoKChHZXQtSG9zdEJvb3RUaW1lKSAtICRmbl9ib290QXRBcm0pLlRvdGFsTWludXRlcykgLWd0IDYwKSB7IHJldHVybiAtMSB9IH0gY2F0Y2ggeyByZXR1cm4gLTEgfQogICAgcmV0dXJuIFtpbnQ2NF0oW2RvdWJsZV0oJGZuX05vdyAtIFtpbnQ2NF0kZm5fYXQpICogMTAwMC4wIC8gW2RvdWJsZV1baW50NjRdJGZuX2ZyZXEpCn0KIyAnJyB3aGVuIHRoZSBjaGFuZ2UgaXMgbm90IGR1ZTsgZWxzZSB3aHkgaXQgaXM6IGZvcmNlZCAoUmV2ZXJ0IG5vdyksIGRlYWRsaW5lIChVVEMgY2xvY2spIG9yIGVsYXBzZWQgKG1vbm90b25pYyBjbG9jaykuCmZ1bmN0aW9uIEdldC1DaGFuZ2VEdWUoJGZuX0UpIHsKICAgICRmbl9yID0gR2V0LVByb3AgJGZuX0UgJ3JldmVydCcKICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRmbl9yICdmb3JjZUF0JykpIHsgcmV0dXJuICdmb3JjZWQnIH0KICAgICRmbl9kZWFkbGluZSA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fciAnZGVhZGxpbmVVdGMnKQogICAgaWYgKCRudWxsIC1uZSAkZm5fZGVhZGxpbmUgLWFuZCBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl9kZWFkbGluZSkgeyByZXR1cm4gJ2RlYWRsaW5lJyB9CiAgICAkZm5fd2luZG93ID0gW2ludF0oR2V0LVByb3AgJGZuX3IgJ3dpbmRvd1NlY29uZHMnKQogICAgaWYgKCRmbl93aW5kb3cgLWd0IDApIHsKICAgICAgICAkZm5fbXMgPSBHZXQtQ2hhbmdlRWxhcHNlZE1zICRmbl9FICgtMSkKICAgICAgICBpZiAoJGZuX21zIC1nZSAwIC1hbmQgJGZuX21zIC1nZSAoW2ludDY0XSRmbl93aW5kb3cgKiAxMDAwKSkgeyByZXR1cm4gJ2VsYXBzZWQnIH0KICAgIH0KICAgIHJldHVybiAnJwp9CgojIC0tLS0gdGhlIHRhc2sgYW5kIHRoZSBydW5uZXIgZmlsZSAtLS0tCiMgUmVtb3ZlcyB0aGUgdGFzay4gJGZuX1N0b3AgZW5kcyBpdHMgcnVubmluZyBpbnN0YW5jZSBmaXJzdCwgd2hpY2ggaXMgdGhlIHdhdGNoOiBldmVyeSBjYWxsZXIgYnV0IHRoZSB3YXRjaCBpdHNlbGYgcGFzc2VzICR0cnVlICh0aGUKIyB3YXRjaCByZW1vdmVzIHRoZSB0YXNrIGFzIGl0cyBsYXN0IGFjdCBhbmQgdGhlbiBlbmRzLCBzbyBpdCBtdXN0IG5vdCBzdG9wIGl0c2VsZikuCmZ1bmN0aW9uIFJlbW92ZS1DaGFuZ2VUYXNrKFtzdHJpbmddJGZuX09wSWQsIFtib29sXSRmbl9TdG9wKSB7CiAgICBpZiAoJGZuX1N0b3ApIHsgdHJ5IHsgU3RvcC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9IH0KICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFRoZSBydW5uZXIgZmlsZSBnb2VzIHdoZW4gbm8gb3RoZXIgcmVjb3JkIHRoYXQgaXMgbm90IG92ZXIgbmFtZXMgaXQsIGFuZCB0aGUgZm9sZGVyIHdoZW4gaXQgaXMgdGhlbiBlbXB0eS4KZnVuY3Rpb24gUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgJGZuX25hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAoR2V0LVByb3AgJGZuX2UgJ3JldmVydCcpICdydW5uZXJGaWxlJykKICAgIGlmICgkZm5fbmFtZSAtZXEgJycpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0NoYW5nZScgJ09wcycpKSB7CiAgICAgICAgaWYgKCRmbl9pZCAtZXEgJGZuX09wSWQpIHsgY29udGludWUgfQogICAgICAgICRmbl9vID0gUmVhZC1DaGFuZ2UgJGZuX2lkCiAgICAgICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fbyAnc3RhdGUnKQogICAgICAgIGlmICgoJGZuX3MgLWVxICdhcm1lZCcgLW9yICRmbl9zIC1lcSAnYXJtaW5nJyAtb3IgJGZuX3MgLWVxICdyZXZlcnRpbmcnKSAtYW5kIFtzdHJpbmddKEdldC1Qcm9wIChHZXQtUHJvcCAkZm5fbyAncmV2ZXJ0JykgJ3J1bm5lckZpbGUnKSAtZXEgJGZuX25hbWUpIHsgcmV0dXJuIH0KICAgIH0KICAgICRmbl9mb2xkZXIgPSBHZXQtSG9zdFJ1bkZvbGRlciAnQ2hhbmdlJwogICAgJG51bGwgPSBSZW1vdmUtSG9zdFJ1bkZpbGUgJ0NoYW5nZScgKEpvaW4tUGF0aCAkZm5fZm9sZGVyICRmbl9uYW1lKQogICAgJG51bGwgPSBSZW1vdmUtSG9zdFJ1bkZpbGUgJ0NoYW5nZScgJGZuX2ZvbGRlcgp9CiMgUmVjb3JkcyB0aGF0IGFyZSBvdmVyIGZvciBzZXZlbiBkYXlzIGdvLCBhbmQgc28gZG8gdGhlIG9uZXMgdGhlIHNlcnZlciBuYW1lcyBhcyBzZXR0bGVkICgkZm5fU2V0dGxlZDogb3BlcmF0aW9uIElEcyBvZiBjaGFuZ2VzIGl0IGhhcwojIGNsb3NlZCBhbmQgcmVhZCB0aGUgbGFzdCB3b3JkIG9mKS4gQSBuYW1lZCByZWNvcmQgZ29lcyBvbmx5IHdoZW4gaXQgaXMga2VwdCBvciByZXZlcnRlZCAobmV2ZXIgb25lIHRoYXQgaXMgb3BlbiwgYmVpbmcgbWFkZSBvciBiZWluZyBwdXQKIyBiYWNrLCBuZXZlciBhIGZhaWxlZCByZXZlcnQpIGFuZCBpcyBub3QgdGhlIGN1cnJlbnQgb25lLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBsb2NrLgpmdW5jdGlvbiBDbGVhci1DaGFuZ2VSZWNvcmRzKFtzdHJpbmdbXV0kZm5fU2V0dGxlZCA9IEAoKSkgewogICAgJGZuX25hbWVkID0gQHt9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9TZXR0bGVkKSkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmIChbZ3VpZF06OlRyeVBhcnNlRXhhY3QoW3N0cmluZ10kZm5fcywgJ0QnLCBbcmVmXSRmbl9nKSkgeyAkZm5fbmFtZWRbJGZuX2cuVG9TdHJpbmcoKV0gPSAkdHJ1ZSB9CiAgICB9CiAgICAkZm5fY3VycmVudCA9IEdldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnCiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdDaGFuZ2UnICdPcHMnKSkgewogICAgICAgICRmbl9lID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9pZCB9IGNhdGNoIHsgJGZuX2UgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2VuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9lICdlbmRlZEF0JykKICAgICAgICAkZm5fc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgICRmbl9vbGQgPSAoJG51bGwgLW5lICRmbl9lbmRlZCAtYW5kIChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZW5kZWQpLlRvdGFsRGF5cyAtZ3QgNykKICAgICAgICAkZm5fZHJvcCA9ICgkZm5fbmFtZWQuQ29udGFpbnNLZXkoJGZuX2lkLlRvTG93ZXJJbnZhcmlhbnQoKSkgLWFuZCAoJGZuX3N0YXRlIC1lcSAna2VwdCcgLW9yICRmbl9zdGF0ZSAtZXEgJ3JldmVydGVkJykgLWFuZCAkZm5faWQgLW5lICRmbl9jdXJyZW50KQogICAgICAgIGlmICgkZm5fb2xkIC1vciAkZm5fZHJvcCkgeyBSZW1vdmUtSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX2lkKSB9CiAgICB9Cn0KZnVuY3Rpb24gUmVnaXN0ZXItQ2hhbmdlVGFzayhbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9GaWxlTmFtZSwgW3N0cmluZ10kZm5fU2hhLCBbaW50XSRmbl9XaW5kb3cpIHsKICAgICRmbl9jbWQgPSBHZXQtSG9zdFJ1bkNvbW1hbmQgKEdldC1Ib3N0UnVuRm9sZGVyICdDaGFuZ2UnKSAkZm5fRmlsZU5hbWUgJGZuX1NoYSAoJ35DaGFuZ2VPcElkPScnJyArICRmbl9PcElkICsgJycnOycpICdDaGFuZ2VSdW5TaGEnCiAgICAkZm5fYXRTdGFydCA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwCiAgICAkZm5fZXZlcnkgPSBOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLU9uY2UgLUF0IChbZGF0ZXRpbWVdOjpOb3cuQWRkTWludXRlcygxKSkgLVJlcGV0aXRpb25JbnRlcnZhbCAoW1RpbWVTcGFuXTo6RnJvbU1pbnV0ZXMoMSkpIC1SZXBldGl0aW9uRHVyYXRpb24gKFtUaW1lU3Bhbl06OkZyb21TZWNvbmRzKCRmbl9XaW5kb3cgKyA5MDApKQogICAgJGZuX2xhdGUgPSBOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLU9uY2UgLUF0IChbZGF0ZXRpbWVdOjpOb3cuQWRkU2Vjb25kcygkZm5fV2luZG93ICsgNjApKQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkgJGZuX2NtZCBAKCRmbl9hdFN0YXJ0LCAkZm5fZXZlcnksICRmbl9sYXRlKSAkdHJ1ZQp9CmZ1bmN0aW9uIFN0YXJ0LUNoYW5nZVRhc2soW3N0cmluZ10kZm5fT3BJZCkgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBUYWtlcyBldmVyeXRoaW5nIG9mIGFuIGFybSB0aGF0IGRpZCBub3QgZmluaXNoIGF3YXkgYWdhaW46IG5vdGhpbmcgaGFzIGJlZW4gY2hhbmdlZCBieSB0aGVuLgpmdW5jdGlvbiBSZW1vdmUtQ2hhbmdlQXJtKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICR0cnVlCiAgICAgICAgUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUgJGZuX09wSWQKICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0NoYW5nZScgKCdPcHNcJyArICRmbl9PcElkKQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQp9CgojIC0tLS0gYXJtaW5nIC0tLS0KIyBBcm1zIGEgY2hhbmdlIGJlZm9yZSBhbnl0aGluZyBpcyBhbHRlcmVkLiAkZm5fU2F2ZWQgaXMgd2hhdCB0aGUgbW9kdWxlJ3MgcmVzdG9yZSBuZWVkcyAoYW55IEpTT04tYWJsZSBvYmplY3Q7IGl0IG11c3QgYmUgc21hbGwsIGFuZCBhCiMgbW9kdWxlIGtlZXBzIGJpZyBmaWxlcyBpbiB0aGUgZm9sZGVyKS4gJGZuX1dhaXRTZXJ2aWNlcyBhcmUgc2VydmljZXMgdGhlIHJlc3RvcmUgd2FpdHMgZm9yIGFmdGVyIGEgc3RhcnQtdXAuIFRoZSBydW5uZXIgaXMgdGhlCiMgbW9kdWxlJ3MgcnVubmVyIGZpbGU6IGl0cyB0ZXh0IGFuZCBTSEEtMjU2ICh0aGUgZnVuY3Rpb24gY2hlY2tzIHRoZSBTSEEtMjU2LCB3cml0ZXMgdGhlIGZpbGUgd2l0aCB0aGUgZm9sZGVyJ3MgYWNjZXNzIGxpc3QsIGFuZAojIHJlZ2lzdGVycyB0aGUgdGFzayB3aXRoIGl0cyBpbmxpbmUgY2hlY2spLiBSZXR1cm5zIHsgb2ssIGNvZGUsIHJlYXNvbiwgc3RhdGUsIGRlYWRsaW5lVXRjIH06CiMgICBvayB0cnVlOiAgYXJtZWQ7IHRoZSBwcm9iZSByYW4gdW5kZXIgU1lTVEVNIGFuZCB0aGUgdGFzayBpcyBydW5uaW5nIGl0cyB3YXRjaC4KIyAgIHJldmVydF9wZW5kaW5nOiAgICAgYW5vdGhlciBjaGFuZ2UgaXMgb3BlbiAocmVhc29uIG5hbWVzIGl0cyBvcElkKS4KIyAgIHJldmVydF91bmF2YWlsYWJsZTogbm90aGluZyB3YXMgY2hhbmdlZDsgcmVhc29uIGlzIGFsbF9zaWduZWQsIGZpbGVzX2NoYW5nZWQsIGZvbGRlcl9hY2wsIG5vdF9hcm1lZCBvciBwcm9iZV9mYWlsZWQuCiMgICBhbHJlYWR5X3N0YXJ0ZWQ6ICAgIHRoaXMgb3BJZCBoYXMgYSByZWNvcmQuCmZ1bmN0aW9uIEluc3RhbGwtQ2hhbmdlUmV2ZXJ0KFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX01vZHVsZSwgW3N0cmluZ10kZm5fQWN0aW9uLCBbaW50XSRmbl9XaW5kb3csICRmbl9TYXZlZCwgW3N0cmluZ1tdXSRmbl9XYWl0U2VydmljZXMsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ1tdXSRmbl9TZXR0bGVkID0gQCgpKSB7CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdhbGxfc2lnbmVkJykgfQogICAgaWYgKChHZXQtU2hhMjU2VGV4dCAkZm5fUnVuVGV4dCkgLW5lICRmbl9SdW5TaGEpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnZmlsZXNfY2hhbmdlZCcpIH0KICAgICRmbl9uYW1lID0gR2V0LUNoYW5nZVJ1bm5lckZpbGUgJGZuX01vZHVsZSAkZm5fUnVuU2hhCiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLUNoYW5nZVJlZ2lzdHJ5CiAgICAgICAgJGZuX29sZCA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fb2xkKSB7CiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ2FscmVhZHlfc3RhcnRlZCcgJycKICAgICAgICAgICAgJGZuX3Iuc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fb2xkICdzdGF0ZScpCiAgICAgICAgICAgIHJldHVybiAkZm5fcgogICAgICAgIH0KICAgICAgICAkZm5fb3BlbiA9IEdldC1DaGFuZ2VPcGVuCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fb3BlbikgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfcGVuZGluZycgKFtzdHJpbmddJGZuX29wZW4ub3BJZCkpIH0KICAgICAgICAjIGhvdXNla2VlcGluZzogYSByZWNvcmQgdGhhdCBjYW5ub3QgYmUgY2xlYW5lZCBtdXN0IG5ldmVyIHN0b3AgYSBjaGFuZ2UgZnJvbSBiZWluZyBhcm1lZAogICAgICAgIHRyeSB7IENsZWFyLUNoYW5nZVJlY29yZHMgJGZuX1NldHRsZWQgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9zdGF0ZSA9IEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0NoYW5nZScKICAgICAgICAgICAgaWYgKCRmbl9zdGF0ZSAtZXEgJ21pc3NpbmcnKSB7IE5ldy1Ib3N0UnVuRm9sZGVyICdDaGFuZ2UnOyAkZm5fc3RhdGUgPSBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdDaGFuZ2UnIH0KICAgICAgICAgICAgaWYgKCRmbl9zdGF0ZSAtbmUgJ29rJykgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdmb2xkZXJfYWNsJykgfQogICAgICAgICAgICBXcml0ZS1Ib3N0UnVuRmlsZSAnQ2hhbmdlJyAkZm5fbmFtZSAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhCiAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ25vdF9hcm1lZCcKICAgICAgICAgICAgJGZuX3IuZGV0YWlsID0gJ3RoZSBydW5uZXIgZmlsZSBjb3VsZCBub3QgYmUgd3JpdHRlbjogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICAgICAgICAgIHJldHVybiAkZm5fcgogICAgICAgIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fYm9vdCA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX2Jvb3QgPSBDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpIH0gY2F0Y2ggeyAkZm5fYm9vdCA9ICRudWxsIH0KICAgICAgICAkZm5fZGVhZGxpbmUgPSBDb252ZXJ0VG8tVGltZVRleHQgKFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9XaW5kb3cpKQogICAgICAgICRmbl9lID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBvcElkID0gJGZuX09wSWQKICAgICAgICAgICAga2luZCA9ICdjaGFuZ2UnCiAgICAgICAgICAgIGFjdGlvbiA9ICRmbl9BY3Rpb24KICAgICAgICAgICAgc3RhdGUgPSAnYXJtaW5nJwogICAgICAgICAgICByZXZpc2lvbiA9IDAKICAgICAgICAgICAgYm9vdFRpbWUgPSAkZm5fYm9vdAogICAgICAgICAgICBjcmVhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIHVwZGF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcmV2ZXJ0ID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgICAgICBtb2R1bGUgPSAkZm5fTW9kdWxlCiAgICAgICAgICAgICAgICBkZWFkbGluZVV0YyA9ICRmbl9kZWFkbGluZQogICAgICAgICAgICAgICAgd2luZG93U2Vjb25kcyA9ICRmbl9XaW5kb3cKICAgICAgICAgICAgICAgIHRpY2tBdEFybSA9IChHZXQtQ2hhbmdlVGljaykKICAgICAgICAgICAgICAgIHRpY2tGcmVxdWVuY3kgPSBbU3lzdGVtLkRpYWdub3N0aWNzLlN0b3B3YXRjaF06OkZyZXF1ZW5jeQogICAgICAgICAgICAgICAgYm9vdEF0QXJtID0gJGZuX2Jvb3QKICAgICAgICAgICAgICAgIHNhdmVkID0gJGZuX1NhdmVkCiAgICAgICAgICAgICAgICB3YWl0U2VydmljZXMgPSBAKCRmbl9XYWl0U2VydmljZXMpCiAgICAgICAgICAgICAgICBydW5uZXJGaWxlID0gJGZuX25hbWUKICAgICAgICAgICAgICAgIHJ1bm5lclNoYSA9ICRmbl9SdW5TaGEKICAgICAgICAgICAgICAgIHByb2JlUmVxdWVzdGVkID0gJHRydWUKICAgICAgICAgICAgICAgIHByb2JlZEF0ID0gJG51bGwKICAgICAgICAgICAgICAgIGtlcHRBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBmb3JjZUF0ID0gJG51bGwKICAgICAgICAgICAgICAgIGR1ZUJ5ID0gJG51bGwKICAgICAgICAgICAgICAgIHJlc3VsdCA9ICRudWxsCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgICAgIFNldC1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgICAgIFJlZ2lzdGVyLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZuX25hbWUgJGZuX1J1blNoYSAkZm5fV2luZG93CiAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICRmbl93aHkgPSAkXy5FeGNlcHRpb24uTWVzc2FnZQogICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkdHJ1ZQogICAgICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgICAgIFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnbm90X2FybWVkJwogICAgICAgICAgICAkZm5fci5kZXRhaWwgPSAndGhlIHJlY29yZCBvciB0aGUgdGFzayBjb3VsZCBub3QgYmUgbWFkZTogJyArICRmbl93aHkKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQogICAgIyBUaGUgZHJ5IHJ1bjogdGhlIHRhc2sgaXMgc3RhcnRlZCBvbmNlIGFuZCBtdXN0IHJlY29yZCB0aGF0IGl0IHJhbiBhcyBTWVNURU0sIHJlYWQgdGhlIHJlY29yZCBhbmQgY291bGQgcmVzdG9yZS4KICAgICRmbl9wcm9iZWQgPSAkZmFsc2UKICAgIGlmIChTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkKSB7CiAgICAgICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMzApCiAgICAgICAgd2hpbGUgKFtkYXRldGltZV06OlV0Y05vdyAtbHQgJGZuX3VudGlsKSB7CiAgICAgICAgICAgICRmbl94ID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGZuX3ggPSBSZWFkLUNoYW5nZSAkZm5fT3BJZCB9IGNhdGNoIHsgJGZuX3ggPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3ggLWFuZCAkbnVsbCAtbmUgKEdldC1Qcm9wIChHZXQtUHJvcCAkZm5feCAncmV2ZXJ0JykgJ3Byb2JlZEF0JykpIHsgJGZuX3Byb2JlZCA9ICR0cnVlOyBicmVhayB9CiAgICAgICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICAgICAgfQogICAgfQogICAgaWYgKC1ub3QgJGZuX3Byb2JlZCkgewogICAgICAgIFJlbW92ZS1DaGFuZ2VBcm0gJGZuX09wSWQKICAgICAgICByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdwcm9iZV9mYWlsZWQnKQogICAgfQogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UgLW9yIFtzdHJpbmddJGZuX2Uuc3RhdGUgLW5lICdhcm1pbmcnKSB7CiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ25vdF9hcm1lZCcKICAgICAgICAgICAgJGZuX3IuZGV0YWlsID0gJ3RoZSByZWNvcmQgaXMgJyArICQoaWYgKCRudWxsIC1lcSAkZm5fZSkgeyAnZ29uZScgfSBlbHNlIHsgW3N0cmluZ10kZm5fZS5zdGF0ZSB9KQogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAnYXJtZWQnCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9CiAgICAjIFRoZSB3YXRjaDogYSBydW4gb2YgdGhlIHRhc2sgdGhhdCBzdGF5cyB1bnRpbCB0aGUgY2hhbmdlIGlzIG92ZXIsIG9uIHRoZSBjb21wdXRlcidzIG93biBjbG9jayBvZiBlbGFwc2VkIHRpbWUuCiAgICAkbnVsbCA9IFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQKICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAnJyAnJwogICAgJGZuX3Iuc3RhdGUgPSAnYXJtZWQnCiAgICAkZm5fci5kZWFkbGluZVV0YyA9ICRmbl9kZWFkbGluZQogICAgcmV0dXJuICRmbl9yCn0KCiMgLS0tLSBrZWVwLCByZXZlcnQgbm93LCBzdGF0dXMgLS0tLQojIFdoYXQgYSByZXF1ZXN0IGZvciBhIGNoYW5nZSB0aGF0IGlzIG5vdCBhcm1lZCBhbnN3ZXJzLgpmdW5jdGlvbiBHZXQtQ2hhbmdlQW5zd2VyKCRmbl9FKSB7CiAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9FICdzdGF0ZScpCiAgICAkZm5fY29kZSA9ICRmbl9zCiAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRlZCcpIHsgJGZuX2NvZGUgPSAnYWxyZWFkeV9yZXZlcnRlZCcgfQogICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAkZm5fY29kZSAnJwogICAgJGZuX3Iuc3RhdGUgPSAkZm5fcwogICAgcmV0dXJuICRmbl9yCn0KIyBLZWVwcyBhIGNoYW5nZTogdW5kZXIgdGhlIGxvY2ssIG9ubHkgd2hlbiBpdCBpcyBhcm1lZCBhbmQgbm90IHlldCBkdWUuIFNldHMga2VwdCwgcmVtb3ZlcyB0aGUgdGFzayBhbmQgdGhlIHJ1bm5lciBmaWxlLCB0aGVuIGNsZWFycwojICJjdXJyZW50IiBhbmQgbGV0cyBnbyBvZiB0aGUgbG9jay4gUmV0dXJucyB7IG9rLCBjb2RlIH06IGtlcHQsIGFscmVhZHlfcmV2ZXJ0ZWQgKHRoZSBob3N0IHB1dAojIGl0IGJhY2spLCByZXZlcnRpbmcsIHJldmVydF9mYWlsZWQsIHJldmVydF9kdWUgKHRoZSB0aW1lIHdhcyB1cCBmaXJzdDogdGhlIHJldmVydCBpcyBzdGFydGVkIG5vdyksIHVua25vd24gKG5vIHJlY29yZCkuCmZ1bmN0aW9uIEludm9rZS1DaGFuZ2VLZWVwKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3Vua25vd24nICcnKSB9CiAgICAgICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIGlmICgkZm5fcyAtZXEgJ2tlcHQnKSB7ICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAna2VwdCcgJyc7ICRmbl9yLnN0YXRlID0gJ2tlcHQnOyByZXR1cm4gJGZuX3IgfQogICAgICAgIGlmICgkZm5fcyAtbmUgJ2FybWVkJykgeyByZXR1cm4gKEdldC1DaGFuZ2VBbnN3ZXIgJGZuX2UpIH0KICAgICAgICBpZiAoKEdldC1DaGFuZ2VEdWUgJGZuX2UpIC1uZSAnJykgewogICAgICAgICAgICAkbnVsbCA9IFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQKICAgICAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X2R1ZScgJycKICAgICAgICAgICAgJGZuX3Iuc3RhdGUgPSAkZm5fcwogICAgICAgICAgICByZXR1cm4gJGZuX3IKICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UucmV2ZXJ0ICdrZXB0QXQnIChHZXQtTm93VGV4dCkKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdrZXB0JwogICAgICAgIFNldC1Qcm9wICRmbl9lICdlbmRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJHRydWUKICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgIENsZWFyLUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJ2tlcHQnICcnCiAgICAgICAgJGZuX3Iuc3RhdGUgPSAna2VwdCcKICAgICAgICByZXR1cm4gJGZuX3IKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KfQojIEFza3MgZm9yIHRoZSByZXZlcnQgbm93OiB0aGUgcmVjb3JkIGlzIG1hcmtlZCBhbmQgdGhlIHRhc2sgc3RhcnRlZCwgc28gdGhlIHJldmVydCBpcyB0aGUgdGFzaydzIGFuZCBkb2VzIG5vdCBkZXBlbmQgb24gdGhlCiMgY2FsbGVyLiBSZXR1cm5zIHsgb2ssIGNvZGUgfTogcmV2ZXJ0aW5nLCBvciB3aGF0IEludm9rZS1DaGFuZ2VLZWVwIGFuc3dlcnMgZm9yIGEgY2hhbmdlIHRoYXQgaXMgbm90IGFybWVkLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlUmV2ZXJ0Tm93KFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3Vua25vd24nICcnKSB9CiAgICAgICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIGlmICgkZm5fcyAtZXEgJ3JldmVydGluZycpIHsgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICdyZXZlcnRpbmcnICcnOyAkZm5fci5zdGF0ZSA9ICRmbl9zOyByZXR1cm4gJGZuX3IgfQogICAgICAgIGlmICgkZm5fcyAtbmUgJ2FybWVkJykgeyByZXR1cm4gKEdldC1DaGFuZ2VBbnN3ZXIgJGZuX2UpIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZS5yZXZlcnQgJ2ZvcmNlQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KICAgICRudWxsID0gU3RhcnQtQ2hhbmdlVGFzayAkZm5fT3BJZAogICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICdyZXZlcnRpbmcnICcnCiAgICAkZm5fci5zdGF0ZSA9ICdyZXZlcnRpbmcnCiAgICByZXR1cm4gJGZuX3IKfQojIFdoYXQgdGhlIHNlcnZlciBzZXR0bGVzIGEgY2hhbmdlIGZyb20gKGEgcmVhZDogaXQgY2hhbmdlcyBub3RoaW5nIGFuZCB0YWtlcyBubyBsb2NrKS4gc3RhdGUgaXMgYXJtZWQsIGtlcHQsIHJldmVydGluZywgcmV2ZXJ0ZWQsCiMgcmV2ZXJ0X2ZhaWxlZCBvciB1bmtub3duIChubyByZWNvcmQsIG9yIHN0aWxsIGFybWluZykuIFRoZSByZXN0IGlzIHRoZSByZWNvcmQncyBvd24gZmFjdHMsIHdpdGggdGhlIGhvc3QncyB0aW1lIGFuZCBib290IHRpbWUuCmZ1bmN0aW9uIEdldC1DaGFuZ2VTdGF0dXMoW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IG9wSWQgPSAkZm5fT3BJZDsgc3RhdGUgPSAndW5rbm93bic7IG5vd1V0YyA9ICRmbl9ub3cgfSB9CiAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9lICdyZXZlcnQnCiAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICBpZiAoJGZuX3MgLWVxICdhcm1pbmcnKSB7ICRmbl9zID0gJ3Vua25vd24nIH0KICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGZvdW5kID0gJHRydWUKICAgICAgICBvcElkID0gJGZuX09wSWQKICAgICAgICBzdGF0ZSA9ICRmbl9zCiAgICAgICAgbW9kdWxlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX3IgJ21vZHVsZScpCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ2FjdGlvbicpCiAgICAgICAgZGVhZGxpbmVVdGMgPSAoR2V0LVByb3AgJGZuX3IgJ2RlYWRsaW5lVXRjJykKICAgICAgICB3aW5kb3dTZWNvbmRzID0gKEdldC1Qcm9wICRmbl9yICd3aW5kb3dTZWNvbmRzJykKICAgICAgICBwcm9iZWRBdCA9IChHZXQtUHJvcCAkZm5fciAncHJvYmVkQXQnKQogICAgICAgIGtlcHRBdCA9IChHZXQtUHJvcCAkZm5fciAna2VwdEF0JykKICAgICAgICBkdWVCeSA9IChHZXQtUHJvcCAkZm5fciAnZHVlQnknKQogICAgICAgIHJlc3VsdCA9IChHZXQtUHJvcCAkZm5fciAncmVzdWx0JykKICAgICAgICByZXZpc2lvbiA9IChHZXQtUHJvcCAkZm5fZSAncmV2aXNpb24nKQogICAgICAgIGNyZWF0ZWRBdCA9IChHZXQtUHJvcCAkZm5fZSAnY3JlYXRlZEF0JykKICAgICAgICBlbmRlZEF0ID0gKEdldC1Qcm9wICRmbl9lICdlbmRlZEF0JykKICAgICAgICBib290VGltZSA9IChHZXQtUHJvcCAkZm5fZSAnYm9vdFRpbWUnKQogICAgICAgIG5vd1V0YyA9ICRmbl9ub3cKICAgICAgICB0YXNrUHJlc2VudCA9ICgkbnVsbCAtbmUgJGZuX3Rhc2spCiAgICAgICAgdGFza0VuYWJsZWQgPSAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICB9Cn0KCiMgLS0tLSB0aGUgcnVubmVyICh0aGUgbW9kdWxlJ3MgcnVubmVyIGZpbGUgY2FsbHMgdGhpcyBsYXN0KSAtLS0tCmZ1bmN0aW9uIFdhaXQtQ2hhbmdlU2VydmljZXMoJGZuX05hbWVzLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICRmbl91bnRpbCkgewogICAgICAgICRmbl9hbGwgPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJGZuX05hbWVzKSkgewogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fbiAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgKFtzdHJpbmddJGZuX24pIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3N2YyAtYW5kIFtzdHJpbmddJGZuX3N2Yy5TdGF0dXMgLW5lICdSdW5uaW5nJykgeyAkZm5fYWxsID0gJGZhbHNlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9hbGwpIHsgcmV0dXJuIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyA1CiAgICB9Cn0KIyBPbmUgbG9vayBhdCB0aGUgcmVjb3JkLCB1bmRlciB0aGUgbG9jay4gUmV0dXJucyAnc3RheScgKGFybWVkLCBub3QgZHVlKSwgJ2RvbmUnIChub3RoaW5nIGxlZnQgZm9yIHRoaXMgcnVuKSBvcgojICdmaW5pc2hlZCcgKGEgZHVlIGNoYW5nZSB3YXMgcHV0IGJhY2sgaGVyZSkuCmZ1bmN0aW9uIEludm9rZS1DaGFuZ2VTdGVwKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiAnZG9uZScgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICAkZm5fciA9IEdldC1Qcm9wICRmbl9lICdyZXZlcnQnCiAgICAgICAgaWYgKCRmbl9zIC1lcSAnYXJtaW5nJykgewogICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZm5fciAncHJvYmVSZXF1ZXN0ZWQnKSAtYW5kICRudWxsIC1lcSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JykpIHsKICAgICAgICAgICAgICAgICRmbl9vayA9ICR0cnVlCiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAnUmVzdG9yZS1DaGFuZ2VTdGF0ZScgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Db21tYW5kIC1OYW1lICdUZXN0LUNoYW5nZVByb2JlJyAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRmbl9vayA9IFtib29sXShUZXN0LUNoYW5nZVByb2JlICRmbl9lKSB9CiAgICAgICAgICAgICAgICB9IGVsc2UgeyAkZm5fb2sgPSAkZmFsc2UgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9vaykgeyBTZXQtUHJvcCAkZm5fciAncHJvYmVkQXQnIChHZXQtTm93VGV4dCk7IFdyaXRlLUNoYW5nZSAkZm5fZSB9CiAgICAgICAgICAgICAgICByZXR1cm4gJ2RvbmUnCiAgICAgICAgICAgIH0KICAgICAgICAgICAgIyBBbiBhcm0gdGhhdCBuZXZlciBmaW5pc2hlZDogdGhlIGNhbGxlciBkaWVkIGJlZm9yZSBhbnl0aGluZyB3YXMgY2hhbmdlZC4KICAgICAgICAgICAgJGZuX2F0ID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9lICdjcmVhdGVkQXQnKQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9hdCAtYW5kIChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fYXQpLlRvdGFsU2Vjb25kcyAtZ3QgMTIwKSB7CiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdyZXZlcnRlZCcKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRmbl9lICdlbmRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkZm5fciAncmVzdWx0JyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJHRydWU7IGVycm9ycyA9IEAoKTsgbm90ZSA9ICdhcm1fYWJhbmRvbmVkJzsgYXQgPSAoR2V0LU5vd1RleHQpIH0pCiAgICAgICAgICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICAgICAgICAgIENsZWFyLUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICAgICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkZmFsc2UKICAgICAgICAgICAgfQogICAgICAgICAgICByZXR1cm4gJ2RvbmUnCiAgICAgICAgfQogICAgICAgIGlmICgkZm5fcyAtbmUgJ2FybWVkJyAtYW5kICRmbl9zIC1uZSAncmV2ZXJ0aW5nJykgewogICAgICAgICAgICAjIG92ZXIgYWxyZWFkeSAoYSBrZWVwIHRoYXQgcmVtb3ZlZCB0aGUgdGFzayBiZWZvcmUgdGhpcyBydW4gYmVnYW4sIG9yIGEgcmV2ZXJ0IHRoYXQgd2FzIGludGVycnVwdGVkIGF0IGl0cyBlbmQpCiAgICAgICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICRmYWxzZQogICAgICAgICAgICByZXR1cm4gJ2RvbmUnCiAgICAgICAgfQogICAgICAgICRmbl9kdWUgPSAnJwogICAgICAgIGlmICgkZm5fcyAtZXEgJ3JldmVydGluZycpIHsgJGZuX2R1ZSA9ICdyZXN1bWVkJyB9IGVsc2UgeyAkZm5fZHVlID0gR2V0LUNoYW5nZUR1ZSAkZm5fZSB9CiAgICAgICAgaWYgKCRmbl9kdWUgLWVxICcnKSB7IHJldHVybiAnc3RheScgfQogICAgICAgIFdhaXQtQ2hhbmdlU2VydmljZXMgQChHZXQtUHJvcCAkZm5fciAnd2FpdFNlcnZpY2VzJykgMzAwCiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0aW5nJwogICAgICAgIFNldC1Qcm9wICRmbl9yICdkdWVCeScgJGZuX2R1ZQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgICRmbl9yZXMgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9yZXMgPSBSZXN0b3JlLUNoYW5nZVN0YXRlICRmbl9lIH0gY2F0Y2ggeyAkZm5fcmVzID0gW3BzY3VzdG9tb2JqZWN0XUB7IG9rID0gJGZhbHNlOyBlcnJvcnMgPSBAKFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0gfQogICAgICAgICRmbl9nb29kID0gKCRudWxsIC1uZSAkZm5fcmVzIC1hbmQgW2Jvb2xdKEdldC1Qcm9wICRmbl9yZXMgJ29rJykpCiAgICAgICAgJGZuX2VycnMgPSBAKCkKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9yZXMpIHsgJGZuX2VycnMgPSBAKEdldC1Qcm9wICRmbl9yZXMgJ2Vycm9ycycpIH0KICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgICAgIGlmICgkZm5fZ29vZCkgeyBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdyZXZlcnRlZCcgfSBlbHNlIHsgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0X2ZhaWxlZCcgfQogICAgICAgIFNldC1Qcm9wICRmbl9lICdlbmRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgU2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9nb29kOyBlcnJvcnMgPSAkZm5fZXJyczsgYXQgPSAoR2V0LU5vd1RleHQpIH0pCiAgICAgICAgaWYgKC1ub3QgJGZuX2dvb2QpIHsgU2V0LVByb3AgJGZuX2UgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAncmV2ZXJ0X2ZhaWxlZCc7IG1lc3NhZ2UgPSAnVGhlIGNoYW5nZSBjb3VsZCBub3QgYmUgcHV0IGJhY2sgY29tcGxldGVseS4nIH0pIH0KICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUgJGZuX09wSWQKICAgICAgICByZXR1cm4gJ2ZpbmlzaGVkJwogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQp9CiMgVGhlIHdob2xlIHJ1bjogbG9vaywgYW5kIHdoaWxlIHRoZSBjaGFuZ2UgaXMgYXJtZWQgYW5kIG5vdCBkdWUsIGxvb2sgYWdhaW4gZXZlcnkgNSBzZWNvbmRzIG9uIHRoZSBjb21wdXRlcidzIG93biBjbG9ja3MuIEEgZHVlCiMgY2hhbmdlIGlzIHB1dCBiYWNrOyB0aGUgdGFzayBpcyB0aGVuIHJlbW92ZWQgKHRoZSBsYXN0IHRoaW5nLCBzaW5jZSBpdCBtYXkgZW5kIHRoaXMgcHJvY2VzcykuCmZ1bmN0aW9uIEludm9rZS1DaGFuZ2VSdW5uZXIoW3N0cmluZ10kZm5fT3BJZCkgewogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX3doYXQgPSBJbnZva2UtQ2hhbmdlU3RlcCAkZm5fT3BJZAogICAgICAgIGlmICgkZm5fd2hhdCAtZXEgJ2ZpbmlzaGVkJykgewogICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkZmFsc2UKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgIGlmICgkZm5fd2hhdCAtZXEgJ2RvbmUnKSB7IHJldHVybiB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQp9CgojIFRoZSBmaXJld2FsbCdzIHJlc3RvcmUgZnVuY3Rpb25zIGZvciB0aGUga2VlcC1vci1yZXZlcnQgcnVubmVyIChob3N0cnVuL3NyYy9jaGFuZ2UudHh0IGFza3MgZm9yIFJlc3RvcmUtQ2hhbmdlU3RhdGUgYW5kLCBvcHRpb25hbGx5LAojIFRlc3QtQ2hhbmdlUHJvYmUpLiBXaGF0IGEgY2hhbmdlIGRpZCBpcyBpbiBpdHMgcmVjb3JkJ3MgInNhdmVkIjogdGhlIHByb2ZpbGVzIGFzIHRoZXkgd2VyZSwgdGhlIHJ1bGVzIHRoZSBwb2xpY3kgYWRkZWQgKHdob2xlKSwgdGhlIHJ1bGVzCiMgaXQgdHVybmVkIG9mZjsgYW4gdW5kbydzIHNhdmVkIGhvbGRzIHdoYXQgaXQgcmVtb3ZlZCBhbmQgdHVybmVkIG9uLCBhbmQgdGhlIHByb2ZpbGVzIGFzIHRoZXkgd2VyZSBiZWZvcmUgaXQuIFRoZSByZXN0b3JlIHB1dHMgdGhvc2UgYmFjaywKIyBSRUFEUyBUSEVNIEJBQ0ssIGFuZCBzYXlzIHdoYXQgaXMgc3RpbGwgd3JvbmcuIEl0IHJ1bnMgYXMgU1lTVEVNIGZyb20gdGhlIHJ1bm5lciBmaWxlLCB3aXRoIG5vIGhlbHAgZnJvbSB0aGUgYWdlbnQgb3IgdGhlIHNlcnZlci4KCmZ1bmN0aW9uIFRlc3QtUmVzdG9yZU5hbWUoW3N0cmluZ10kTmFtZSkgeyByZXR1cm4gKCROYW1lIC1tYXRjaCAnXkVhc3lSTU0tUC1bMC05YS1mXXs4fS1bMC05QS1aYS16XXsyfSQnKSB9CgpmdW5jdGlvbiBBZGQtUmVzdG9yZVJ1bGUoJERlZikgewogICAgJG5hbWUgPSBbc3RyaW5nXSREZWYubmFtZQogICAgaWYgKC1ub3QgKFRlc3QtUmVzdG9yZU5hbWUgJG5hbWUpKSB7IHRocm93ICdub3Qgb25lIG9mIHRoZSB3aXphcmQnJ3MgcnVsZSBuYW1lcycgfQogICAgaWYgKCRudWxsIC1uZSAoR2V0LU5ldEZpcmV3YWxsUnVsZSAtUG9saWN5U3RvcmUgUGVyc2lzdGVudFN0b3JlIC1OYW1lICRuYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyByZXR1cm4gfQogICAgJHJ1bGVTcGxhdCA9IEB7IE5hbWUgPSAkbmFtZTsgRGlzcGxheU5hbWUgPSBbc3RyaW5nXSREZWYuZGlzcGxheU5hbWU7IEdyb3VwID0gJ0Vhc3lSTU0gcG9saWN5JzsgRGVzY3JpcHRpb24gPSAnUHV0IGJhY2sgYnkgdGhlIEVhc3lSTU0gZmlyZXdhbGwgd2l6YXJkJwogICAgICAgIERpcmVjdGlvbiA9ICdJbmJvdW5kJzsgQWN0aW9uID0gJ0FsbG93JzsgUHJvZmlsZSA9ICdBbnknOyBFbmFibGVkID0gJ1RydWUnIH0KICAgICRwcm90byA9IFtzdHJpbmddJERlZi5wcm90b2NvbAogICAgaWYgKCRwcm90byAtaWVxICd0Y3AnKSB7ICRydWxlU3BsYXRbJ1Byb3RvY29sJ10gPSAnVENQJyB9IGVsc2VpZiAoJHByb3RvIC1pZXEgJ3VkcCcpIHsgJHJ1bGVTcGxhdFsnUHJvdG9jb2wnXSA9ICdVRFAnIH0gZWxzZWlmICgkcHJvdG8gLWllcSAnaWNtcCcgLW9yICRwcm90byAtaWVxICdpY21wdjQnKSB7ICRydWxlU3BsYXRbJ1Byb3RvY29sJ10gPSAnSUNNUHY0JyB9IGVsc2VpZiAoJHByb3RvIC1pZXEgJ2ljbXB2NicpIHsgJHJ1bGVTcGxhdFsnUHJvdG9jb2wnXSA9ICdJQ01QdjYnIH0KICAgICRscCA9IFtzdHJpbmddJERlZi5sb2NhbFBvcnQKICAgIGlmICgkbHAgLW5lICcnIC1hbmQgJGxwIC1pbmUgJ0FueScpIHsgJHJ1bGVTcGxhdFsnTG9jYWxQb3J0J10gPSAkbHAuU3BsaXQoJywnKSB9CiAgICAkaXQgPSBbc3RyaW5nXSREZWYuaWNtcFR5cGUKICAgIGlmICgkaXQgLW5lICcnKSB7ICRydWxlU3BsYXRbJ0ljbXBUeXBlJ10gPSAkaXQgfQogICAgJGlhID0gW3N0cmluZ10kRGVmLmludGVyZmFjZUFsaWFzCiAgICBpZiAoJGlhIC1uZSAnJykgeyAkcnVsZVNwbGF0WydJbnRlcmZhY2VBbGlhcyddID0gJGlhLlNwbGl0KCcsJykgfQogICAgJHJlbSA9IEAoKQogICAgaWYgKCRudWxsIC1uZSAkRGVmLnJlbW90ZSkgeyAkcmVtID0gQChAKCREZWYucmVtb3RlKSB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXyB9KSB9CiAgICBpZiAoJHJlbS5Db3VudCAtZ3QgMCkgeyAkcnVsZVNwbGF0WydSZW1vdGVBZGRyZXNzJ10gPSAkcmVtIH0KICAgICRudWxsID0gTmV3LU5ldEZpcmV3YWxsUnVsZSBAcnVsZVNwbGF0Cn0KZnVuY3Rpb24gU2V0LVJlc3RvcmVQcm9maWxlKFtzdHJpbmddJE5hbWUsIFtzdHJpbmddJEVuYWJsZWQsIFtzdHJpbmddJEluYm91bmQsIFtzdHJpbmddJEFsbG93SW5ib3VuZCkgewogICAgJHByb2ZpbGVTcGxhdCA9IEB7IE5hbWUgPSAkTmFtZTsgUG9saWN5U3RvcmUgPSAnUGVyc2lzdGVudFN0b3JlJyB9CiAgICBpZiAoJEVuYWJsZWQgLW5lICcnKSB7ICRwcm9maWxlU3BsYXRbJ0VuYWJsZWQnXSA9ICRFbmFibGVkIH0KICAgIGlmICgkSW5ib3VuZCAtbmUgJycpIHsgJHByb2ZpbGVTcGxhdFsnRGVmYXVsdEluYm91bmRBY3Rpb24nXSA9ICRJbmJvdW5kIH0KICAgIGlmICgkQWxsb3dJbmJvdW5kIC1uZSAnJykgeyAkcHJvZmlsZVNwbGF0WydBbGxvd0luYm91bmRSdWxlcyddID0gJEFsbG93SW5ib3VuZCB9CiAgICBTZXQtTmV0RmlyZXdhbGxQcm9maWxlIEBwcm9maWxlU3BsYXQKfQpmdW5jdGlvbiBUZXN0LVJlc3RvcmVQcm9maWxlKFtzdHJpbmddJE5hbWUsIFtzdHJpbmddJEVuYWJsZWQsIFtzdHJpbmddJEluYm91bmQsIFtzdHJpbmddJEFsbG93SW5ib3VuZCkgewogICAgJG5vdyA9IEdldC1OZXRGaXJld2FsbFByb2ZpbGUgLU5hbWUgJE5hbWUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZQogICAgaWYgKCRFbmFibGVkIC1uZSAnJyAtYW5kIFtzdHJpbmddJG5vdy5FbmFibGVkIC1uZSAkRW5hYmxlZCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgkSW5ib3VuZCAtbmUgJycgLWFuZCBbc3RyaW5nXSRub3cuRGVmYXVsdEluYm91bmRBY3Rpb24gLW5lICRJbmJvdW5kKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKCRBbGxvd0luYm91bmQgLW5lICcnIC1hbmQgW3N0cmluZ10kbm93LkFsbG93SW5ib3VuZFJ1bGVzIC1uZSAkQWxsb3dJbmJvdW5kKSB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCmZ1bmN0aW9uIFJlc3RvcmUtQ2hhbmdlU3RhdGUoJEUpIHsKICAgICRzID0gJEUucmV2ZXJ0LnNhdmVkCiAgICAkZXJycyA9IEAoKQogICAgJGtpbmQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcy5QU09iamVjdC5Qcm9wZXJ0aWVzWydraW5kJ10pIHsgJGtpbmQgPSBbc3RyaW5nXSRzLmtpbmQgfQogICAgaWYgKCRraW5kIC1lcSAndW5kbycpIHsKICAgICAgICAjIGFuIHVuZG8gaXMgcHV0IGJhY2s6IHRoZSBwb2xpY3kncyBydWxlcyBhZ2FpbiwgdGhlIHJ1bGVzIGl0IHR1cm5lZCBvbiBvZmYgYWdhaW4sIHRoZSBwcm9maWxlcyBhcyB0aGV5IHdlcmUgYmVmb3JlIGl0CiAgICAgICAgZm9yZWFjaCAoJGMgaW4gQCgkcy5yZW1vdmVkKSkgewogICAgICAgICAgICB0cnkgeyBBZGQtUmVzdG9yZVJ1bGUgJGMgfSBjYXRjaCB7ICRlcnJzICs9ICgncnVsZSAnICsgW3N0cmluZ10kYy5uYW1lICsgJzogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRuIGluIEAoJHMucmVlbmFibGVkKSkgewogICAgICAgICAgICB0cnkgeyBTZXQtTmV0RmlyZXdhbGxSdWxlIC1Qb2xpY3lTdG9yZSBQZXJzaXN0ZW50U3RvcmUgLU5hbWUgKFtzdHJpbmddJG4pIC1FbmFibGVkIEZhbHNlIH0gY2F0Y2ggeyAkZXJycyArPSAoJ3J1bGUgJyArIFtzdHJpbmddJG4gKyAnOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJHBwIGluIEAoJHMucHJvZmlsZXMpKSB7CiAgICAgICAgICAgIHRyeSB7IFNldC1SZXN0b3JlUHJvZmlsZSAoW3N0cmluZ10kcHAuZnJvbS5uYW1lKSAoW3N0cmluZ10kcHAuZnJvbS5lbmFibGVkKSAoW3N0cmluZ10kcHAuZnJvbS5kZWZhdWx0SW5ib3VuZCkgKFtzdHJpbmddJHBwLmZyb20uYWxsb3dJbmJvdW5kKSB9IGNhdGNoIHsgJGVycnMgKz0gKCdwcm9maWxlICcgKyBbc3RyaW5nXSRwcC5mcm9tLm5hbWUgKyAnOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICAgICB9CiAgICAgICAgIyByZWFkIGJhY2sKICAgICAgICBmb3JlYWNoICgkYyBpbiBAKCRzLnJlbW92ZWQpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgKEdldC1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAoW3N0cmluZ10kYy5uYW1lKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJGVycnMgKz0gKCdydWxlICcgKyBbc3RyaW5nXSRjLm5hbWUgKyAnIGlzIG5vdCBiYWNrJykgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkbiBpbiBAKCRzLnJlZW5hYmxlZCkpIHsKICAgICAgICAgICAgJHIgPSBHZXQtTmV0RmlyZXdhbGxSdWxlIC1Qb2xpY3lTdG9yZSBQZXJzaXN0ZW50U3RvcmUgLU5hbWUgKFtzdHJpbmddJG4pIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHIgLWFuZCBbc3RyaW5nXSRyLkVuYWJsZWQgLW5lICdGYWxzZScpIHsgJGVycnMgKz0gKCdydWxlICcgKyBbc3RyaW5nXSRuICsgJyBpcyBzdGlsbCBvbicpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJHBwIGluIEAoJHMucHJvZmlsZXMpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LVJlc3RvcmVQcm9maWxlIChbc3RyaW5nXSRwcC5mcm9tLm5hbWUpIChbc3RyaW5nXSRwcC5mcm9tLmVuYWJsZWQpIChbc3RyaW5nXSRwcC5mcm9tLmRlZmF1bHRJbmJvdW5kKSAoW3N0cmluZ10kcHAuZnJvbS5hbGxvd0luYm91bmQpKSkgeyAkZXJycyArPSAoJ3Byb2ZpbGUgJyArIFtzdHJpbmddJHBwLmZyb20ubmFtZSArICcgaXMgbm90IGFzIGl0IHdhcycpIH0KICAgICAgICB9CiAgICB9IGVsc2UgewogICAgICAgICMgYSBwb2xpY3kgaXMgcHV0IGJhY2s6IGl0cyBydWxlcyBhd2F5LCB0aGUgcnVsZXMgaXQgdHVybmVkIG9mZiBvbiBhZ2FpbiwgdGhlIHByb2ZpbGVzIGFzIHRoZXkgd2VyZQogICAgICAgIGZvcmVhY2ggKCRjIGluIEAoJHMuY3JlYXRlZCkpIHsKICAgICAgICAgICAgJG4gPSBbc3RyaW5nXSRjLm5hbWUKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtUmVzdG9yZU5hbWUgJG4pKSB7ICRlcnJzICs9ICdhIHJ1bGUgbmFtZSBpcyBub3QgdGhlIHdpemFyZCcncyc7IGNvbnRpbnVlIH0KICAgICAgICAgICAgdHJ5IHsgUmVtb3ZlLU5ldEZpcmV3YWxsUnVsZSAtUG9saWN5U3RvcmUgUGVyc2lzdGVudFN0b3JlIC1OYW1lICRuIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkZXJycyArPSAoJ3J1bGUgJyArICRuICsgJzogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRuIGluIEAoJHMuZGlzYWJsZWQpKSB7CiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtTmV0RmlyZXdhbGxSdWxlIC1Qb2xpY3lTdG9yZSBQZXJzaXN0ZW50U3RvcmUgLU5hbWUgKFtzdHJpbmddJG4pIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyBTZXQtTmV0RmlyZXdhbGxSdWxlIC1Qb2xpY3lTdG9yZSBQZXJzaXN0ZW50U3RvcmUgLU5hbWUgKFtzdHJpbmddJG4pIC1FbmFibGVkIFRydWUgfQogICAgICAgICAgICB9IGNhdGNoIHsgJGVycnMgKz0gKCdydWxlICcgKyBbc3RyaW5nXSRuICsgJzogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRzcCBpbiBAKCRzLnByb2ZpbGVzKSkgewogICAgICAgICAgICB0cnkgeyBTZXQtUmVzdG9yZVByb2ZpbGUgKFtzdHJpbmddJHNwLm5hbWUpIChbc3RyaW5nXSRzcC5lbmFibGVkKSAoW3N0cmluZ10kc3AuZGVmYXVsdEluYm91bmQpIChbc3RyaW5nXSRzcC5hbGxvd0luYm91bmQpIH0gY2F0Y2ggeyAkZXJycyArPSAoJ3Byb2ZpbGUgJyArIFtzdHJpbmddJHNwLm5hbWUgKyAnOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0KICAgICAgICB9CiAgICAgICAgIyByZWFkIGJhY2sKICAgICAgICBmb3JlYWNoICgkYyBpbiBAKCRzLmNyZWF0ZWQpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAoW3N0cmluZ10kYy5uYW1lKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJGVycnMgKz0gKCdydWxlICcgKyBbc3RyaW5nXSRjLm5hbWUgKyAnIGlzIHN0aWxsIHRoZXJlJykgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkbiBpbiBAKCRzLmRpc2FibGVkKSkgewogICAgICAgICAgICAkciA9IEdldC1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAoW3N0cmluZ10kbikgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkciAtYW5kIFtzdHJpbmddJHIuRW5hYmxlZCAtbmUgJ1RydWUnKSB7ICRlcnJzICs9ICgncnVsZSAnICsgW3N0cmluZ10kbiArICcgaXMgc3RpbGwgb2ZmJykgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkc3AgaW4gQCgkcy5wcm9maWxlcykpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtUmVzdG9yZVByb2ZpbGUgKFtzdHJpbmddJHNwLm5hbWUpIChbc3RyaW5nXSRzcC5lbmFibGVkKSAoW3N0cmluZ10kc3AuZGVmYXVsdEluYm91bmQpIChbc3RyaW5nXSRzcC5hbGxvd0luYm91bmQpKSkgeyAkZXJycyArPSAoJ3Byb2ZpbGUgJyArIFtzdHJpbmddJHNwLm5hbWUgKyAnIGlzIG5vdCBhcyBpdCB3YXMnKSB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBvayA9ICgkZXJycy5Db3VudCAtZXEgMCk7IGVycm9ycyA9ICRlcnJzIH0KfQojIFRoZSBkcnkgcnVuOiBjYW4gdGhpcyBjb21wdXRlcidzIGZpcmV3YWxsIGJlIHJlYWQgYW5kIGNoYW5nZWQsIGFuZCBpcyB0aGUgcmVjb3JkIG9uZSB0aGlzIHJlc3RvcmUgdW5kZXJzdGFuZHM/CmZ1bmN0aW9uIFRlc3QtQ2hhbmdlUHJvYmUoJEUpIHsKICAgIHRyeSB7CiAgICAgICAgJHMgPSAkRS5yZXZlcnQuc2F2ZWQKICAgICAgICBpZiAoJG51bGwgLWVxICRzKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIGlmICgkbnVsbCAtZXEgKEdldC1Db21tYW5kIC1OYW1lICdSZW1vdmUtTmV0RmlyZXdhbGxSdWxlJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgJG51bGwgPSBAKEdldC1OZXRGaXJld2FsbFByb2ZpbGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSkKICAgICAgICAkbnVsbCA9IEAoR2V0LU5ldEZpcmV3YWxsUnVsZSAtUG9saWN5U3RvcmUgUGVyc2lzdGVudFN0b3JlIC1Hcm91cCAnRWFzeVJNTSBwb2xpY3knIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgICAgIHJldHVybiAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CgojIFRoZSB0YXNrJ3MgY29tbWFuZCBzZXRzICRDaGFuZ2VPcElkIGJlZm9yZSB0aGlzIGZpbGUgcnVucy4KSW52b2tlLUNoYW5nZVJ1bm5lciAkQ2hhbmdlT3BJZAo='))
$FwRunSha = '027c893f7cf2bbba7c1df160654d3297daa978a80cd66cbaf84e58dc8ef9715f'

# @runner
# Takes a kept policy away, behind keep-or-revert like the policy itself: only what is still as the policy left it goes back, and the rest
# is named. The record of the kept change on the computer says what the policy did.
try {
    $id = [guid]::Parse([string]$p.opId).ToString()
    $window = [int]$p.windowSeconds
    if ($window -lt 60 -or $window -gt 1800) { Stop-With 'invalid' 'The window is 60 to 1800 seconds.' }
    $plan = Get-PolicyUndoPlan $p
    if (@($plan.refusals).Count -gt 0) {
        $first = @($plan.refusals)[0]
        Stop-With ([string]$first.code) ([string]$first.message)
    }
    $unsafe = Test-PolicyUndoSafe $plan
    if ($unsafe -ne '') { Stop-With 'would_cut_session' 'A session that is open now would be cut by taking the policy away. Nothing was changed.' }
    if (Test-ChangeBusy) { Stop-With 'revert_pending' 'This computer has a change that is not yet kept. Keep it or revert it first.' }
    $saved = New-PolicyUndoSaved $p $plan
    $arm = Install-ChangeRevert $id 'firewall' 'policy_undo' $window $saved @('MpsSvc', 'BFE') $FwRunText $FwRunSha @(Get-Prop $p 'clean')
    if (-not [bool]$arm.ok) { Stop-With ([string]$arm.code) (Get-PolicyChangeText ([string]$arm.code) ([string]$arm.reason)) }
    $failed = ''
    try {
        Invoke-PolicyUndo $plan
        $failed = Test-PolicyUndone $plan
    } catch {
        $failed = [string]$_.Exception.Message
    }
    if ($failed -ne '') {
        Invoke-ChangeRevertNow $id | Out-Null
        $final = Wait-PolicyRevert $id
        Stop-With 'probe_failed' (Get-PolicyFailText $failed $final)
    }
    $change = [ordered]@{ state = 'armed'; deadlineUtc = $arm.deadlineUtc; kind = 'undo'; saved = $saved; skipped = @($plan.skipped) }
    Write-Result $true ([ordered]@{ change = $change }) $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
