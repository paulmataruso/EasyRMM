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
    return [pscustomobject][ordered]@{ ok = $fn_Ok; code = $fn_Code; reason = $fn_Reason; state = $null; deadlineUtc = $null }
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
        } catch { return (New-ChangeResult $false 'revert_unavailable' 'not_armed') }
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
            $null = $_
            Remove-ChangeTask $fn_OpId $true
            Clear-ChangeCurrent $fn_OpId
            Remove-HostRunSubKey 'Change' ('Ops\' + $fn_OpId)
            return (New-ChangeResult $false 'revert_unavailable' 'not_armed')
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
        if ($null -eq $fn_e -or [string]$fn_e.state -ne 'arming') { return (New-ChangeResult $false 'revert_unavailable' 'not_armed') }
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

# The one rule a write is about. With a ruleId it is the rule of that exact Name in the local (persistent) store, so a Group
# Policy copy that shares the Name is never touched; without one it is the rule of that display name, as before.
function Find-WriteRule($fn_p) {
    if ($null -ne $fn_p.PSObject.Properties['ruleId']) {
        $fn_id = [string]$fn_p.ruleId
        $fn_found = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $fn_id -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $fn_id })
        if ($fn_found.Count -eq 0) {
            $fn_active = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name $fn_id -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $fn_id })
            if ($fn_active.Count -gt 0) { Stop-With 'managed_by_policy' 'Group Policy or Windows sets that rule, so it is not changed here.' }
            Stop-With 'not_found' 'No firewall rule has that name.'
        }
        if ($fn_found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }
        return $fn_found[0]
    }
    $fn_found = @(Get-NetFirewallRule -DisplayName ([string]$fn_p.displayName) -ErrorAction SilentlyContinue)
    if ($fn_found.Count -eq 0) { Stop-With 'not_found' 'No firewall rule has that name.' }
    if ($fn_found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }
    return $fn_found[0]
}

# Refuses a change to a rule this module does not change (Get-RuleAccess), and a change to a rule EasyRMM did not add (that
# goes through Assert-ForeignWritable). Turning a Core Networking rule on is allowed.
function Assert-Writable($fn_rule, $fn_op) {
    $fn_acc = Get-RuleAccess $fn_rule
    if ($fn_acc.change) { Stop-With 'foreign_change' 'EasyRMM did not add that rule, so it is changed with the safe change that goes back by itself unless you keep it. Nothing was changed.' }
    if ($fn_acc.editable) { return }
    if ($fn_acc.code -eq 'core_networking' -and $fn_op -eq 'enable') { return }
    Stop-With $fn_acc.code ('That rule is read-only here. ' + $fn_acc.why + ' Nothing was changed.')
}

# The allow rules EasyRMM adds while a profile blocks outbound traffic are what keep the agents connected.
function Assert-NotGuardRule($fn_rule) {
    if ([string]$fn_rule.Group -eq 'EasyRMM-AgentGuard') {
        $fn_blocked = @(Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object { [string]$_.DefaultOutboundAction -eq 'Block' })
        if ($fn_blocked.Count -gt 0) { Stop-With 'agent_guard_rule' 'EasyRMM keeps this rule so its agents stay connected while a firewall profile blocks outbound traffic. Allow outbound traffic on the profile first.' }
    }
}

# The servers the agents are connected to now: address and port of each established connection of their processes.
function Get-AgentPeers {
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

# Whether a list of ports ("Any", "443", "80,8000-9000") holds the port.
function Test-PortListHas($fn_list, $fn_port) {
    foreach ($fn_item in @($fn_list)) {
        $fn_text = ([string]$fn_item).Trim()
        if ($fn_text -ieq 'Any' -or $fn_text -eq '*' -or $fn_text -eq '') { return $true }
        foreach ($fn_part in $fn_text.Split(',')) {
            $fn_bounds = $fn_part.Trim().Split('-')
            if ($fn_bounds.Count -eq 1 -and $fn_bounds[0] -match '^\d+$' -and [int]$fn_bounds[0] -eq $fn_port) { return $true }
            if ($fn_bounds.Count -eq 2 -and $fn_bounds[0] -match '^\d+$' -and $fn_bounds[1] -match '^\d+$' -and [int]$fn_bounds[0] -le $fn_port -and [int]$fn_bounds[1] -ge $fn_port) { return $true }
        }
    }
    return $false
}

# Whether a list of addresses ("Any", "10.0.0.0/8", "203.0.113.5", a keyword such as Internet) holds the address. An IPv4
# item is compared exactly or by its prefix; anything else (a keyword, IPv6, a range) is taken as holding it.
function Test-AddressListHas($fn_list, $fn_address) {
    foreach ($fn_item in @($fn_list)) {
        $fn_text = ([string]$fn_item).Trim()
        if ($fn_text -ieq 'Any' -or $fn_text -eq '*' -or $fn_text -eq '') { return $true }
        if ($fn_text -notmatch '^\d{1,3}(\.\d{1,3}){3}(/\d{1,2}|/\d{1,3}(\.\d{1,3}){3})?$' -or $fn_address -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $true }
        $fn_bits = 32
        $fn_net = $fn_text
        if ($fn_text.Contains('/')) {
            $fn_net = $fn_text.Split('/')[0]
            $fn_mask = $fn_text.Split('/')[1]
            if ($fn_mask.Contains('.')) {
                $fn_bits = 0
                foreach ($fn_octet in $fn_mask.Split('.')) { $fn_bits += ([Convert]::ToString([int]$fn_octet, 2).ToCharArray() | Where-Object { $_ -eq '1' }).Count }
            } else {
                $fn_bits = [int]$fn_mask
            }
        }
        $fn_a = [System.Net.IPAddress]::Parse($fn_net).GetAddressBytes()
        $fn_b = [System.Net.IPAddress]::Parse($fn_address).GetAddressBytes()
        $fn_same = $true
        for ($fn_i = 0; $fn_i -lt 4 -and $fn_same; $fn_i++) {
            $fn_take = [Math]::Max(0, [Math]::Min(8, $fn_bits - 8 * $fn_i))
            if ($fn_take -gt 0) {
                $fn_m = (255 -shl (8 - $fn_take)) -band 255
                if (($fn_a[$fn_i] -band $fn_m) -ne ($fn_b[$fn_i] -band $fn_m)) { $fn_same = $false }
            }
        }
        if ($fn_same) { return $true }
    }
    return $false
}

# The rule as it would be after the change: would it stop the agents reaching the server? Windows applies a Block rule
# before any Allow rule, so only an enabled outbound Block rule can.
function Assert-NoAgentCut($fn_rule, $fn_splat) {
    $fn_direction = $(if ($fn_splat.ContainsKey('Direction')) { [string]$fn_splat['Direction'] } else { [string]$fn_rule.Direction })
    $fn_action = $(if ($fn_splat.ContainsKey('Action')) { [string]$fn_splat['Action'] } else { [string]$fn_rule.Action })
    $fn_enabled = $(if ($fn_splat.ContainsKey('Enabled')) { [string]$fn_splat['Enabled'] -eq 'True' } else { [string]$fn_rule.Enabled -eq 'True' })
    if (-not ($fn_direction -eq 'Outbound' -and $fn_action -eq 'Block' -and $fn_enabled)) { return }
    $fn_app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $fn_rule
    $fn_port = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $fn_rule
    $fn_addr = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $fn_rule
    $fn_program = $(if ($fn_splat.ContainsKey('Program')) { [string]$fn_splat['Program'] } else { [string]$fn_app.Program })
    $fn_protocol = $(if ($fn_splat.ContainsKey('Protocol')) { [string]$fn_splat['Protocol'] } else { [string]$fn_port.Protocol })
    $fn_remotePort = $(if ($fn_splat.ContainsKey('RemotePort')) { $fn_splat['RemotePort'] } else { $fn_port.RemotePort })
    $fn_remoteAddress = $(if ($fn_splat.ContainsKey('RemoteAddress')) { $fn_splat['RemoteAddress'] } else { $fn_addr.RemoteAddress })
    $fn_leaf = [System.IO.Path]::GetFileName($fn_program)
    $fn_agentProgram = ($fn_program -ieq 'Any' -or $fn_program -eq '' -or $fn_leaf -ieq 'easyrmm-agent.exe' -or $fn_leaf -ieq 'meshagent.exe' -or $fn_leaf -ieq 'EasyPatch.Agent.exe')
    if (-not ($fn_agentProgram -and ($fn_protocol -ieq 'Any' -or $fn_protocol -ieq 'TCP'))) { return }
    $fn_targets = @(Get-AgentPeers)
    if ($fn_targets.Count -eq 0) { $fn_targets = @('*:443') }
    foreach ($fn_target in $fn_targets) {
        $fn_i = $fn_target.LastIndexOf(':')
        $fn_targetAddress = $fn_target.Substring(0, $fn_i)
        $fn_targetPort = [int]$fn_target.Substring($fn_i + 1)
        if ((Test-PortListHas $fn_remotePort $fn_targetPort) -and ($fn_targetAddress -eq '*' -or (Test-AddressListHas $fn_remoteAddress $fn_targetAddress))) {
            Stop-With 'would_cut_agent' 'That change would stop the EasyRMM agents from reaching the server. Windows applies a Block rule before any allow rule. Nothing was changed. Name another program, or limit the rule to other addresses or ports.'
        }
    }
}

# Turning off or deleting an enabled inbound allow rule for TCP ports while someone is connected through one of them may
# cut that session (RDP, WinRM, SSH). Refused unless the caller says it is fine.
function Assert-NoOpenSession($fn_rule, $fn_allow) {
    if ($fn_allow) { return }
    if ([string]$fn_rule.Direction -ne 'Inbound' -or [string]$fn_rule.Action -ne 'Allow' -or [string]$fn_rule.Enabled -ne 'True') { return }
    $fn_filters = @(Get-NetFirewallPortFilter -AssociatedNetFirewallRule $fn_rule)
    if ($fn_filters.Count -eq 0 -or [string]$fn_filters[0].Protocol -ine 'TCP') { return }
    $fn_ports = @($fn_filters[0].LocalPort)
    foreach ($fn_item in $fn_ports) {
        if ([string]$fn_item -ieq 'Any') { return }
    }
    foreach ($fn_c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
        if ($fn_c.RemoteAddress -in @('127.0.0.1', '::1')) { continue }
        if (Test-PortListHas $fn_ports ([int]$fn_c.LocalPort)) {
            Stop-With 'session_open' ('Someone is connected to port ' + [string]$fn_c.LocalPort + ' from ' + [string]$fn_c.RemoteAddress + ' through this rule. Turning it off or deleting it may cut that connection. Nothing was changed. Confirm that the connection may be cut to go on.')
        }
    }
}

# The settings a rule is created or changed with, from the request into the cmdlet's parameters. Only what the request names.
function Add-RuleFields($fn_splat, $fn_p) {
    if ($null -ne $fn_p.PSObject.Properties['description']) { $fn_splat['Description'] = [string]$fn_p.description }
    if ($null -ne $fn_p.PSObject.Properties['profile']) { $fn_splat['Profile'] = ([string]$fn_p.profile).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['protocol']) { $fn_splat['Protocol'] = [string]$fn_p.protocol }
    if ($null -ne $fn_p.PSObject.Properties['localPort']) { $fn_splat['LocalPort'] = ([string]$fn_p.localPort).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['remotePort']) { $fn_splat['RemotePort'] = ([string]$fn_p.remotePort).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['program']) { $fn_splat['Program'] = [string]$fn_p.program }
    if ($null -ne $fn_p.PSObject.Properties['remoteAddress']) { $fn_splat['RemoteAddress'] = ([string]$fn_p.remoteAddress).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['localAddress']) { $fn_splat['LocalAddress'] = ([string]$fn_p.localAddress).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['service']) { $fn_splat['Service'] = [string]$fn_p.service }
    if ($null -ne $fn_p.PSObject.Properties['interfaceType']) { $fn_splat['InterfaceType'] = ([string]$fn_p.interfaceType).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['interfaceAlias']) { $fn_splat['InterfaceAlias'] = ([string]$fn_p.interfaceAlias).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['icmpType']) { $fn_splat['IcmpType'] = ([string]$fn_p.icmpType).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['edgeTraversalPolicy']) { $fn_splat['EdgeTraversalPolicy'] = [string]$fn_p.edgeTraversalPolicy }
}

# A rule as it is now, so it can be put back (FW1b, ADR-0101 section 2.4): the rule, its filters, and "unsupported", the reasons this
# restore could not reproduce it exactly. The rule is read from the persistent (local) store.
function Get-SnapList($fn_v) {
    if ($null -eq $fn_v) { return ,@() }
    return ,@($fn_v | ForEach-Object { [string]$_ })
}
function Get-SnapFilter($fn_found) {
    $fn_list = @($fn_found)
    if ($fn_list.Count -gt 0) { return $fn_list[0] }
    return $null
}
function Get-RuleSnapshot($fn_rule) {
    $fn_port = Get-SnapFilter (Get-NetFirewallPortFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_addr = Get-SnapFilter (Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_app = Get-SnapFilter (Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_svc = Get-SnapFilter (Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_itype = Get-SnapFilter (Get-NetFirewallInterfaceTypeFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_ifc = Get-SnapFilter (Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_sec = Get-SnapFilter (Get-NetFirewallSecurityFilter -AssociatedNetFirewallRule $fn_rule)
    $fn_why = @()
    if ($null -ne $fn_sec) {
        if ([string](Get-Prop $fn_sec 'Authentication') -notin @('', 'NotRequired')) { $fn_why += 'it needs IPsec authentication' }
        if ([string](Get-Prop $fn_sec 'Encryption') -notin @('', 'NotRequired')) { $fn_why += 'it needs IPsec encryption' }
        if ([string](Get-Prop $fn_sec 'OverrideBlockRules') -eq 'True') { $fn_why += 'it overrides block rules' }
        foreach ($fn_f in @('LocalUser', 'RemoteUser', 'RemoteMachine')) {
            $fn_v = Get-Prop $fn_sec $fn_f
            if ($null -ne $fn_v -and [string]$fn_v -notin @('', 'Any')) { $fn_why += 'it is limited to users or computers' }
        }
    }
    if ($null -ne $fn_app -and [string](Get-Prop $fn_app 'Package') -notin @('', 'Any')) { $fn_why += 'it belongs to a Store app' }
    if ([string](Get-Prop $fn_rule 'Owner') -ne '') { $fn_why += 'it has an owner' }
    if ([string](Get-Prop $fn_rule 'LocalOnlyMapping') -eq 'True' -or [string](Get-Prop $fn_rule 'LooseSourceMapping') -eq 'True') { $fn_why += 'it uses source mapping' }
    if ((Get-SnapList (Get-Prop $fn_rule 'Platform')).Count -gt 0) { $fn_why += 'it is limited to a Windows version' }
    $fn_prog = 'Any'
    if ($null -ne $fn_app) { $fn_prog = [string]$fn_app.Program }
    $fn_group = ''
    if ($null -ne $fn_rule.Group) { $fn_group = [string]$fn_rule.Group }
    $fn_desc = ''
    if ($null -ne $fn_rule.Description) { $fn_desc = [string]$fn_rule.Description }
    $fn_snap = [ordered]@{
        name          = [string]$fn_rule.Name
        displayName   = [string]$fn_rule.DisplayName
        description   = $fn_desc
        group         = $fn_group
        enabled       = ([string]$fn_rule.Enabled -eq 'True')
        direction     = [string]$fn_rule.Direction
        action        = [string]$fn_rule.Action
        profile       = ([string]$fn_rule.Profile).Replace(' ', '')
        edge          = [string]$fn_rule.EdgeTraversalPolicy
        protocol      = $(if ($null -ne $fn_port) { [string]$fn_port.Protocol } else { 'Any' })
        localPort     = $(if ($null -ne $fn_port) { Get-SnapList $fn_port.LocalPort } else { @('Any') })
        remotePort    = $(if ($null -ne $fn_port) { Get-SnapList $fn_port.RemotePort } else { @('Any') })
        icmpType      = $(if ($null -ne $fn_port) { Get-SnapList $fn_port.IcmpType } else { @('Any') })
        localAddress  = $(if ($null -ne $fn_addr) { Get-SnapList $fn_addr.LocalAddress } else { @('Any') })
        remoteAddress = $(if ($null -ne $fn_addr) { Get-SnapList $fn_addr.RemoteAddress } else { @('Any') })
        program       = $fn_prog
        service       = $(if ($null -ne $fn_svc) { [string]$fn_svc.Service } else { 'Any' })
        interfaceType = $(if ($null -ne $fn_itype) { ([string]$fn_itype.InterfaceType).Replace(' ', '') } else { 'Any' })
        interfaceAlias = $(if ($null -ne $fn_ifc) { Get-SnapList $fn_ifc.InterfaceAlias } else { @('Any') })
    }
    return [ordered]@{ rule = $fn_snap; unsupported = @($fn_why) }
}

# The foreign actions change a rule EasyRMM did not add, in the local store, and nothing else. A Group Policy or Windows rule, Core
# Networking, and a rule EasyRMM added (the plain actions change those) are refused.
function Assert-ForeignWritable($fn_rule) {
    $fn_acc = Get-RuleAccess $fn_rule
    if (-not $fn_acc.editable) { Stop-With $fn_acc.code ('That rule is read-only here. ' + $fn_acc.why + ' Nothing was changed.') }
    if (-not $fn_acc.change) { Stop-With 'not_foreign' 'EasyRMM added that rule, so it is changed directly, without the safe change. Nothing was changed.' }
}

# Removing or turning off an outbound allow rule, or changing what it allows, while a profile blocks outbound traffic by default can
# stop the EasyRMM agents reaching the server (ADR-0101 section 2.4). Refused before anything is armed.
function Assert-NoOutboundAllowLoss($fn_rule) {
    if ([string]$fn_rule.Direction -ne 'Outbound' -or [string]$fn_rule.Action -ne 'Allow' -or [string]$fn_rule.Enabled -ne 'True') { return }
    $fn_in = @(([string]$fn_rule.Profile).Replace(' ', '').Split(','))
    foreach ($fn_pr in @(Get-NetFirewallProfile -PolicyStore ActiveStore)) {
        if ([string]$fn_pr.DefaultOutboundAction -ne 'Block') { continue }
        if ($fn_in -contains 'Any' -or $fn_in -contains [string]$fn_pr.Name) {
            Stop-With 'would_cut_agent' ('The ' + [string]$fn_pr.Name + ' profile blocks outbound traffic unless a rule allows it, and this rule is one of those. Changing it may stop the EasyRMM agents reaching the server. Nothing was changed.')
        }
    }
}

# Arms the revert before anything is altered (hostrun Install-ChangeRevert): the rule is saved, a SYSTEM task is set to put it back at
# the deadline, and the dry run proves it can. Any refusal leaves the computer as it was. $fn_settled are the changes the server has
# settled: the host drops its records of them. Returns what the server needs to settle the change.
function Open-ForeignChange($fn_rule, [string]$fn_action, [string]$fn_opId, [int]$fn_window, [string[]]$fn_settled = @()) {
    $fn_snap = Get-RuleSnapshot $fn_rule
    if (@($fn_snap.unsupported).Count -gt 0) {
        Stop-With 'rule_not_restorable' ('That rule cannot be put back exactly if the change goes wrong (' + (@($fn_snap.unsupported) -join ', ') + '), so it is not changed here. Nothing was changed.')
    }
    $fn_saved = [ordered]@{ rules = @($fn_snap.rule) }
    $fn_r = Install-ChangeRevert $fn_opId 'firewall' $fn_action $fn_window $fn_saved @('MpsSvc', 'BFE') $ChangeRunText $ChangeRunSha $fn_settled
    if (-not $fn_r.ok) {
        if ($fn_r.code -eq 'revert_pending') { Stop-With 'revert_pending' 'This computer has a change that is not yet kept. Keep it or put it back first. Nothing was changed.' }
        if ($fn_r.code -eq 'already_started') { Stop-With 'already_started' 'This change was started already. Nothing was changed.' }
        Stop-With 'revert_unavailable' ('The change cannot be made safe on this computer (' + [string]$fn_r.reason + '), so it was not made. Nothing was changed.')
    }
    return [ordered]@{ opId = $fn_opId; state = 'armed'; deadlineUtc = [string]$fn_r.deadlineUtc; windowSeconds = $fn_window }
}
# A change that failed after it was armed is put back at once, without waiting for the deadline.
function Stop-ForeignFailed([string]$fn_opId, [string]$fn_message) {
    try { $null = Invoke-ChangeRevertNow $fn_opId } catch { $null = $_ }
    Stop-With 'change_failed' ('The change failed and is being put back: ' + $fn_message)
}
function Get-ForeignWindow($fn_p) {
    $fn_w = 180
    if ($null -ne $fn_p.PSObject.Properties['windowSeconds']) { $fn_w = [int]$fn_p.windowSeconds }
    if ($fn_w -lt 20) { $fn_w = 20 }
    if ($fn_w -gt 1800) { $fn_w = 1800 }
    return $fn_w
}
$ChangeRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKZnVuY3Rpb24gU3RvcC1XaXRoKCRjb2RlLCAkbWVzc2FnZSkgeyB0aHJvdyAoJ0VBU1lSTU0tU1RPUCAnICsgJGNvZGUgKyAnOiAnICsgJG1lc3NhZ2UpIH0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4gKEFEUi0wMTAxLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCk6IHdoYXQgYSBtb2R1bGUgbmVlZHMgdG8gcnVuIHNvbWV0aGluZyBvbiBhIGNvbXB1dGVyIHRoYXQgc3Vydml2ZXMgdGhlIGFnZW50LCB0aGUKIyBzZXJ2ZXIgYW5kIGEgcmVzdGFydC4gQSBqb3VybmFsIGluIHRoZSByZWdpc3RyeSAob25lIEpTT04gdmFsdWUgcGVyIGVudHJ5LCB3cml0dGVuIGFuZCBmbHVzaGVkIHVuZGVyIGEgbWFjaGluZS13aWRlIG11dGV4KSwgYQojIHByb3RlY3RlZCBmb2xkZXIgZm9yIHRoZSBmaWxlcyBhIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBydW5zLCBhbmQgdGhhdCB0YXNrLiBFYWNoIGhlbHBlciB0YWtlcyBhIFJPT1QgbmFtZTogSHlwZXJWICh0aGUgSHlwZXItVgojIHJ1bm5lciksIENoYW5nZSAoa2VlcC1vci1yZXZlcnQgb2YgYSBjaGFuZ2UsIGNoYW5nZS50eHQpIG9yIENBIChhbiBBRCBDUyByZXN0b3JlKS4gVGhlIHJvb3QgbmFtZXMgdGhlIHJlZ2lzdHJ5IGtleQojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cPFJvb3Q+IGFuZCB0aGUgZm9sZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cPFJvb3Q+LgojCiMgVGhlIG1vZHVsZSB0aGF0IGluY2x1ZGVzIHRoaXMgZmlsZSBwcm92aWRlcyBTdG9wLVdpdGggKGl0IGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCkuIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkIChob3N0cnVuL3ByZWZpeC5weSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKZnVuY3Rpb24gR2V0LVByb3AoJGZuX28sICRmbl9uYW1lKSB7CiAgICBpZiAoJG51bGwgLW5lICRmbl9vIC1hbmQgJG51bGwgLW5lICRmbl9vLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKSB7IHJldHVybiAkZm5fby4kZm5fbmFtZSB9CiAgICByZXR1cm4gJG51bGwKfQoKZnVuY3Rpb24gR2V0LU5vd1RleHQgewogICAgcmV0dXJuIFtkYXRldGltZV06OlV0Y05vdy5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQojIEEgdGltZSBmcm9tIHRoZSBqb3VybmFsICh0ZXh0LCBvciBhIGRhdGUgd2hlbiBQb3dlclNoZWxsIDcgYWxyZWFkeSBtYWRlIG9uZSkgYXMgVVRDLCBvciAkbnVsbCBmb3Igbm90aGluZy4KZnVuY3Rpb24gQ29udmVydFRvLVV0Y1RpbWUoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YgLW9yIFtzdHJpbmddJGZuX3YgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBpZiAoJGZuX3YgLWlzIFtkYXRldGltZV0pIHsgcmV0dXJuICRmbl92LlRvVW5pdmVyc2FsVGltZSgpIH0KICAgICRmbl9zdHlsZXMgPSBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbAogICAgcmV0dXJuIFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX3YsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsICRmbl9zdHlsZXMpCn0KZnVuY3Rpb24gQ29udmVydFRvLVRpbWVUZXh0KCRmbl92KSB7CiAgICAkZm5fdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl92CiAgICBpZiAoJG51bGwgLWVxICRmbl90KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX3QuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3MuZmZmWicsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUpCn0KZnVuY3Rpb24gR2V0LUhvc3RCb290VGltZSB7CiAgICAkZm5fb3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl9vcy5MYXN0Qm9vdFVwVGltZSkuVG9Vbml2ZXJzYWxUaW1lKCkKfQojIFNldHMgYSBwcm9wZXJ0eSwgYWRkaW5nIGl0IHRvIGFuIG9iamVjdCByZWFkIGZyb20gSlNPTiB0aGF0IGRvZXMgbm90IGhhdmUgaXQgeWV0ICh0aGUgc2NoZW1hIG9ubHkgZXZlciBncm93cykuCmZ1bmN0aW9uIFNldC1Qcm9wKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lLCAkZm5fVmFsdWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fTmFtZV0pIHsgJGZuX28uJGZuX05hbWUgPSAkZm5fVmFsdWUgfSBlbHNlIHsgQWRkLU1lbWJlciAtSW5wdXRPYmplY3QgJGZuX28gLU5vdGVQcm9wZXJ0eU5hbWUgJGZuX05hbWUgLU5vdGVQcm9wZXJ0eVZhbHVlICRmbl9WYWx1ZSAtRm9yY2UgfQp9CiMgQSBmaWVsZCBvZiBhbiBvYmplY3Qgb3Igb2YgYSBoYXNodGFibGUgKEdldC1Qcm9wIHJlYWRzIGFuIG9iamVjdCdzIHByb3BlcnRpZXMgb25seSkuCmZ1bmN0aW9uIEdldC1GaWVsZCgkZm5fbywgW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9vIC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fby5Db250YWlucygkZm5fTmFtZSkpIHsgcmV0dXJuICRmbl9vWyRmbl9OYW1lXSB9CiAgICAgICAgcmV0dXJuICRudWxsCiAgICB9CiAgICByZXR1cm4gKEdldC1Qcm9wICRmbl9vICRmbl9OYW1lKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1TZWNvbmRzTGltaXQoJGZuX3YsIFtpbnRdJGZuX0RlZmF1bHQpIHsKICAgICRmbl9uID0gMAogICAgaWYgKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl92LCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1ndCAwKSB7IHJldHVybiAkZm5fbiB9CiAgICByZXR1cm4gJGZuX0RlZmF1bHQKfQoKIyAtLS0tIHRoZSByZWdpc3RyeTogb25lIGtleSBwZXIgb3BlcmF0aW9uLCBvbmUgSlNPTiB2YWx1ZSBpbiBpdCAoYWxsIG9yIG5vdGhpbmcpIC0tLS0KIyBUaGUgd29yZHMgYSByZWZ1c2FsIHVzZXMgZm9yIGEgcm9vdC4KZnVuY3Rpb24gR2V0LUhvc3RSdW5MYWJlbChbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnSHlwZXItVicgfQogICAgaWYgKCRmbl9Sb290IC1lcSAnQ2hhbmdlJykgeyByZXR1cm4gJ2NoYW5nZScgfQogICAgcmV0dXJuICRmbl9Sb290Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5CYXNlIHsKICAgIHJldHVybiBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKfQojIFRoZSByb290IGtleSBpcyBtYWRlIHdpdGggYW4gYWNjZXNzIGxpc3Qgb2YgU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5LCBzbyBhIHVzZXIgY2Fubm90IHdyaXRlIGEgam91cm5hbCBlbnRyeSBvciBhIGhvbGQuCmZ1bmN0aW9uIEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmdbXV0kZm5fU3VicykgewogICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgewogICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkdHJ1ZSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9ycyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuUmVnaXN0cnlTZWN1cml0eQogICAgICAgICAgICAgICAgJGZuX3JzLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlBBSShBO0NJO0tBOzs7U1kpKEE7Q0k7S0E7OztCQSknKQogICAgICAgICAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLkNyZWF0ZVN1YktleSgkZm5fcGF0aCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleVBlcm1pc3Npb25DaGVja106OlJlYWRXcml0ZVN1YlRyZWUsICRmbl9ycykKICAgICAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1N1YnMpKSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX3MpOyAkZm5fay5DbG9zZSgpIH0KICAgICAgICAkZm5fa2V5LkNsb3NlKCkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIE9wZW4tSG9zdFJ1bktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgewogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICAgICBpZiAoJGZuX1N1YiAtbmUgJycpIHsgJGZuX3BhdGggPSAkZm5fcGF0aCArICdcJyArICRmbl9TdWIgfQogICAgICAgIHJldHVybiAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkZm5fV3JpdGUpCiAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBUZXN0LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9rLkNsb3NlKCkKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIE5ldy1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX1N1Yik7ICRmbl9rLkNsb3NlKCkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rZXkgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJycgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgeyByZXR1cm4gfQogICAgdHJ5IHsgJGZuX2tleS5EZWxldGVTdWJLZXlUcmVlKCRmbl9TdWIsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blN1YktleU5hbWVzKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuIEAoKSB9CiAgICB0cnkgeyByZXR1cm4gQCgkZm5fay5HZXRTdWJLZXlOYW1lcygpKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuICRudWxsIH0KICAgIHRyeSB7IHJldHVybiAkZm5fay5HZXRWYWx1ZSgkZm5fTmFtZSkgfSBmaW5hbGx5IHsgJGZuX2suQ2xvc2UoKSB9Cn0KIyBBIHZhbHVlIGlzIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdG8gZGlzayBiZWZvcmUgYW55dGhpbmcgZWxzZSBnb2VzIG9uLgpmdW5jdGlvbiBTZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIGlzIG5vdCB0aGVyZS4nKSB9CiAgICB0cnkgewogICAgICAgICRmbl9rLlNldFZhbHVlKCRmbl9OYW1lLCAkZm5fVGV4dCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZhbHVlS2luZF06OlN0cmluZykKICAgICAgICAkZm5fay5GbHVzaCgpCiAgICB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZWFkLUhvc3RSdW5Kc29uKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX3QgPSBHZXQtSG9zdFJ1blZhbHVlICRmbl9Sb290ICRmbl9TdWIgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QgLW9yIFtzdHJpbmddJGZuX3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRmbl90KSkKfQojIFRoZSB3aG9sZSBrZXkgb2YgYSByb290LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsgJGZuX2Jhc2UuRGVsZXRlU3ViS2V5VHJlZSgnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KCiMgLS0tLSB0aGUgbXV0ZXhlcyAoU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5KSAtLS0tCmZ1bmN0aW9uIE5ldy1OYW1lZE11dGV4KFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9jcmVhdGVkID0gJGZhbHNlCiAgICB0cnkgewogICAgICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4U2VjdXJpdHkKICAgICAgICBmb3JlYWNoICgkZm5fc2lkIGluIEAoJ1MtMS01LTE4JywgJ1MtMS01LTMyLTU0NCcpKSB7CiAgICAgICAgICAgICRmbl93aG8gPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyICRmbl9zaWQKICAgICAgICAgICAgJGZuX3J1bGUgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4QWNjZXNzUnVsZSAoJGZuX3dobywgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4UmlnaHRzXTo6RnVsbENvbnRyb2wsIFtTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5BY2Nlc3NDb250cm9sVHlwZV06OkFsbG93KQogICAgICAgICAgICAkZm5fc2VjLkFkZEFjY2Vzc1J1bGUoJGZuX3J1bGUpCiAgICAgICAgfQogICAgICAgIHJldHVybiAoTmV3LU9iamVjdCBTeXN0ZW0uVGhyZWFkaW5nLk11dGV4KCRmYWxzZSwgJGZuX05hbWUsIFtyZWZdJGZuX2NyZWF0ZWQsICRmbl9zZWMpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSkpCiAgICB9Cn0KIyBUaGUgam91cm5hbCdzIG11dGV4OiBHbG9iYWxcRWFzeVJNTS1IeXBlclYtSm91cm5hbCwgR2xvYmFsXEVhc3lSTU0tQ2hhbmdlLCBHbG9iYWxcRWFzeVJNTS1DQS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5NdXRleE5hbWUoW3N0cmluZ10kZm5fUm9vdCkgewogICAgaWYgKCRmbl9Sb290IC1lcSAnSHlwZXJWJykgeyByZXR1cm4gJ0dsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsJyB9CiAgICByZXR1cm4gKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QpCn0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1Ib3N0UnVuIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stSG9zdFJ1bihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoR2V0LUhvc3RSdW5NdXRleE5hbWUgJGZuX1Jvb3QpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMzAwMDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsKICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBvbiB0aGlzIGNvbXB1dGVyIGlzIGJ1c3kuIFRyeSBhZ2Fpbi4nKQogICAgfQogICAgcmV0dXJuICRmbl9teAp9CmZ1bmN0aW9uIFVubG9jay1Ib3N0UnVuKCRmbl9NeCkgewogICAgdHJ5IHsgJGZuX014LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRmbl9NeC5EaXNwb3NlKCkKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJvb3QncyBydW5uZXIgbXV0ZXg6IHRoZSBtdXRleCBpcyBhc2tlZCBmb3IsIGFuZCB0YWtlbiBvbmx5IGlmIG5vYm9keSBoYXMgaXQuCmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blJ1bm5pbmcoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX214ID0gTmV3LU5hbWVkTXV0ZXggKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QgKyAnLVJ1bm5lcicpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKCRmbl9nb3QpIHsgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgJGZuX214LkRpc3Bvc2UoKQogICAgcmV0dXJuICgtbm90ICRmbl9nb3QpCn0KCiMgLS0tLSB0aGUgZm9sZGVyIGFuZCBmaWxlcyBvZiBhIHJvb3QsIGFuZCB0aGUgc2NoZWR1bGVkIHRhc2sgdGhhdCBydW5zIHRoZW0gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtU2hhMjU2VGV4dChbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgIHRyeSB7IHJldHVybiAoW0JpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRmbl9zaGEuQ29tcHV0ZUhhc2goW1N5c3RlbS5UZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRCeXRlcygkZm5fVGV4dCkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSkgfSBmaW5hbGx5IHsgJGZuX3NoYS5EaXNwb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuRm9sZGVyKFtzdHJpbmddJGZuX1Jvb3QpIHsgcmV0dXJuIChKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpKSAoJ0Vhc3lSTU1cJyArICRmbl9Sb290KSkgfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkFjbFRleHQgeyByZXR1cm4gJ0Q6UChBO09JQ0k7RkE7OztTWSkoQTtPSUNJO0ZBOzs7QkEpJyB9CiMgJ29rJywgJ21pc3NpbmcnLCBvciAnYWNsJyAoYW4gb3duZXIgb3RoZXIgdGhhbiBTWVNURU0gb3IgQWRtaW5pc3RyYXRvcnMsIG9yIGFueSBvdGhlciBhY2Nlc3MgbGlzdDogbmV2ZXIgcmVwYWlyZWQgYnkgaXRzZWxmKS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZiAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJ21pc3NpbmcnIH0KICAgICRmbl9hY2wgPSBHZXQtQWNsIC1MaXRlcmFsUGF0aCAkZm5fZgogICAgJGZuX293bmVyID0gJGZuX2FjbC5HZXRPd25lcihbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZQogICAgaWYgKCRmbl9vd25lciAtbmUgJ1MtMS01LTE4JyAtYW5kICRmbl9vd25lciAtbmUgJ1MtMS01LTMyLTU0NCcpIHsgcmV0dXJuICdhY2wnIH0KICAgICMgV2luZG93cyBhZGRzIHRoZSBhdXRvLWluaGVyaXRlZCBmbGFnIChBSSkgd2hlbmV2ZXIgYW4gYWRtaW5pc3RyYXRvciBlZGl0cyBhIHByb3RlY3RlZCBsaXN0OyB3aG8gaGFzIGFjY2VzcyBkb2VzIG5vdCBjaGFuZ2UKICAgIGlmICgoJGZuX2FjbC5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnQWNjZXNzJykgLXJlcGxhY2UgJ15EOlBBSScsICdEOlAnKSAtbmUgKEdldC1Ib3N0UnVuQWNsVGV4dCkpIHsgcmV0dXJuICdhY2wnIH0KICAgIHJldHVybiAnb2snCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX2YgPSBHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdAogICAgJGZuX3BhcmVudCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhcmVudCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX3BhcmVudCB9CiAgICAkZm5fc2VjID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5EaXJlY3RvcnlTZWN1cml0eQogICAgJGZuX3NlYy5TZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgoR2V0LUhvc3RSdW5BY2xUZXh0KSkKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2YsICRmbl9zZWMpCn0KZnVuY3Rpb24gV3JpdGUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpICRmbl9OYW1lCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRmbl9ub3cgPSBHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX3BhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpCiAgICAgICAgaWYgKCRmbl9ub3cgLWVxICRmbl9TaGEpIHsgcmV0dXJuIH0KICAgIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06OldyaXRlQWxsVGV4dCgkZm5fcGF0aCwgJGZuX1RleHQsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKfQojIEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgdGhlIHJvb3QncyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSAoYSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHksIGFuZAojICVQcm9ncmFtRmlsZXMlXEVhc3lSTU0gd2hlbiB0aGF0IGlzIHRoZW4gZW1wdHkpLiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5GaWxlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaXIgPSAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpLlRyaW1FbmQoJ1wnKQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSAtb3IgKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9kaXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9mdWxsLCAkZmFsc2UpCiAgICAgICAgICAgICMgdGhlIGZvbGRlciBhYm92ZSBpdCwgbWFkZSBmb3IgdGhlIHJ1bm5lciwgZ29lcyB0b28gd2hlbiBub3RoaW5nIGVsc2UgKHRoZSBhZ2VudCdzIGZpbGVzKSBpcyBpbiBpdAogICAgICAgICAgICAkZm5fdXAgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2Z1bGwKICAgICAgICAgICAgdHJ5IHsgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3VwIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX3VwLCAkZmFsc2UpIH0gfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICByZXR1cm4gJHRydWUKICAgICAgICB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2l0ZW0uUFNJc0NvbnRhaW5lcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX2Z1bGwpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uOiBhIGZpeGVkIHRleHQsIHdyaXR0ZW4gaGVyZSBhbmQgbm93aGVyZSBlbHNlLiBCZWZvcmUgaXQgcnVucyB0aGUgZmlsZSBpdCBjaGVja3MgdGhlIGZvbGRlcidzIG93bmVyIGFuZAojIGFjY2VzcyBsaXN0IGFuZCB0aGUgZmlsZSdzIFNIQS0yNTYsIHJlYWRpbmcgdGhlIGJ5dGVzIG9uY2UgYW5kIHJ1bm5pbmcgdGhvc2UgYnl0ZXM7IGl0IGVuZHMgd2l0aCBleGl0IGNvZGUgOSBvbiBhbnkgZGlmZmVyZW5jZS4KIyBQcmVmaXggaXMgUG93ZXJTaGVsbCB0ZXh0IHRoYXQgc2V0cyB2YXJpYWJsZXMgZm9yIHRoZSBydW5uZXIgZmlyc3QgKGEgd29yayB0YXNrIG5hbWVzIGl0cyBvcGVyYXRpb24gYW5kIHN0ZXApOyBTaGFWYXIgaXMgdGhlIG5hbWUKIyBvZiB0aGUgdmFyaWFibGUgdGhlIGNvbW1hbmQgc2V0cyB0byB0aGUgcnVubmVyJ3MgU0hBLTI1NiAoSHZSdW5TaGEgZm9yIEh5cGVyLVYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9GaWxlTmFtZSwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgsIFtzdHJpbmddJGZuX1NoYVZhcikgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggJGZuX0ZvbGRlciAkZm5fRmlsZU5hbWUKICAgICMgV3JpdHRlbiB3aXRoIH4gZm9yIHRoZSBkb2xsYXIgc2lnbjogZ2VuLnNoIHJlbmFtZXMgZXZlcnkgZG9sbGFyLW5hbWUgb2YgdGhpcyBmaWxlLCBzdHJpbmdzIGluY2x1ZGVkLgogICAgJGZuX3QgPSAne1BSRUZJWH1+e1ZBUn09Jyd7U0hBfScnO35mPScne0ZJTEV9Jyc7fmE9R2V0LUFjbCAtTGl0ZXJhbFBhdGggKFNwbGl0LVBhdGggLUxpdGVyYWxQYXRoIH5mKTsnCiAgICAkZm5fdCArPSAnfm89fmEuR2V0T3duZXIoW1NlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZTtpZih+byAtbmUgJydTLTEtNS0xOCcnIC1hbmQgfm8gLW5lICcnUy0xLTUtMzItNTQ0Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ2lmKCh+YS5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnJ0FjY2VzcycnKSAtcmVwbGFjZSAnJ15EOlBBSScnLCcnRDpQJycpIC1uZSAnJ3tBQ0x9Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ35iPVtJTy5GaWxlXTo6UmVhZEFsbEJ5dGVzKH5mKTt+aD1bQml0Q29udmVydGVyXTo6VG9TdHJpbmcoW1NlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKS5Db21wdXRlSGFzaCh+YikpLlJlcGxhY2UoJyctJycsJycnJykuVG9Mb3dlcigpOycKICAgICRmbl90ICs9ICdpZih+aCAtbmUgJyd7U0hBfScnKXtleGl0IDl9Oy4gKFtzY3JpcHRibG9ja106OkNyZWF0ZShbVGV4dC5FbmNvZGluZ106OlVURjguR2V0U3RyaW5nKH5iKSkpJwogICAgcmV0dXJuICRmbl90LlJlcGxhY2UoJ3tQUkVGSVh9JywgJGZuX1ByZWZpeCkuUmVwbGFjZSgne1ZBUn0nLCAkZm5fU2hhVmFyKS5SZXBsYWNlKCd7U0hBfScsICRmbl9TaGEpLlJlcGxhY2UoJ3tGSUxFfScsICRmbl9maWxlKS5SZXBsYWNlKCd7QUNMfScsIChHZXQtSG9zdFJ1bkFjbFRleHQpKS5SZXBsYWNlKCd+JywgW3N0cmluZ11bY2hhcl0zNikKfQpmdW5jdGlvbiBHZXQtVGFza0FyZ3VtZW50cyhbc3RyaW5nXSRmbl9Db21tYW5kKSB7CiAgICByZXR1cm4gKCctTm9Qcm9maWxlIC1Ob25JbnRlcmFjdGl2ZSAtRXhlY3V0aW9uUG9saWN5IEJ5cGFzcyAtQ29tbWFuZCAiJyArICRmbl9Db21tYW5kICsgJyInKQp9CmZ1bmN0aW9uIEdldC1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KIyAkZm5fVHJpZ2dlcnMgaXMgYSBsaXN0IG9mIHRyaWdnZXJzIChub25lOiB0aGUgdGFzayBydW5zIG9ubHkgd2hlbiBzdGFydGVkKTsgJGZuX1doZW5BdmFpbGFibGUgcnVucyBhIG1pc3NlZCBzdGFydCBhcyBzb29uIGFzIGl0IGNhbi4KZnVuY3Rpb24gUmVnaXN0ZXItSG9zdFJ1blRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgJGZuX1RyaWdnZXJzLCBbYm9vbF0kZm5fV2hlbkF2YWlsYWJsZSkgewogICAgJGZuX3Rhc2tBcmdzID0gR2V0LVRhc2tBcmd1bWVudHMgJGZuX0NvbW1hbmQKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlIC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSAtYW5kIFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMgLWNlcSAkZm5fdGFza0FyZ3MpIHsgcmV0dXJuIH0KICAgICRmbl9leGUgPSBKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ1dpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAkZm5fYWN0aW9uID0gTmV3LVNjaGVkdWxlZFRhc2tBY3Rpb24gLUV4ZWN1dGUgJGZuX2V4ZSAtQXJndW1lbnQgJGZuX3Rhc2tBcmdzCiAgICAkZm5fcHJpbmNpcGFsID0gTmV3LVNjaGVkdWxlZFRhc2tQcmluY2lwYWwgLVVzZXJJZCAnUy0xLTUtMTgnIC1Mb2dvblR5cGUgU2VydmljZUFjY291bnQgLVJ1bkxldmVsIEhpZ2hlc3QKICAgICRmbl9zZXR0aW5ncyA9IE5ldy1TY2hlZHVsZWRUYXNrU2V0dGluZ3NTZXQgLU11bHRpcGxlSW5zdGFuY2VzIElnbm9yZU5ldyAtRXhlY3V0aW9uVGltZUxpbWl0IChbVGltZVNwYW5dOjpaZXJvKSAtQWxsb3dTdGFydElmT25CYXR0ZXJpZXMgLURvbnRTdG9wSWZHb2luZ09uQmF0dGVyaWVzCiAgICBpZiAoJGZuX1doZW5BdmFpbGFibGUpIHsgJGZuX3NldHRpbmdzLlN0YXJ0V2hlbkF2YWlsYWJsZSA9ICR0cnVlIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX1RyaWdnZXJzIC1hbmQgQCgkZm5fVHJpZ2dlcnMpLkNvdW50IC1ndCAwKSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLVRyaWdnZXIgQCgkZm5fVHJpZ2dlcnMpIC1Gb3JjZQogICAgfSBlbHNlIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtRm9yY2UKICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biwga2VlcCBvciByZXZlcnQgKE9XTkVSMTIwNSBwbGFuIHNlY3Rpb24gMi4xIGFuZCAyLjMsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKS4gQSBjaGFuZ2UgdG8gYSBjb21wdXRlciBpcyBhcm1lZCBvbiB0aGUKIyBjb21wdXRlciBiZWZvcmUgYW55dGhpbmcgaXMgYWx0ZXJlZDogd2hhdCB0byBwdXQgYmFjayBpcyBzYXZlZCwgYSBydW5uZXIgZmlsZSBpcyBwaW5uZWQgaW4gJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxDaGFuZ2UsIGFuZCBhCiMgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHB1dHMgdGhlIGNoYW5nZSBiYWNrIHVubGVzcyBzb21lYm9keSBrZWVwcyBpdC4gVGhlIHRhc2sgZG9lcyBub3QgZGVwZW5kIG9uIHRoZSBhZ2VudCwgdGhlIHNlcnZlciBvciB0aGUKIyBuZXR3b3JrOiBpdCBzdXJ2aXZlcyB0aGUgYWdlbnQgZHlpbmcsIGEgcmVzdGFydCBhbmQgYSBwb3dlci1vZmYgYWNyb3NzIHRoZSBkZWFkbGluZS4KIwojIE9uZSBvcGVuIGNoYW5nZSBwZXIgY29tcHV0ZXI6IHRoZSByb290IGtleSBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXENoYW5nZSBoYXMgYSB2YWx1ZSAiY3VycmVudCIgdGhhdCBuYW1lcyB0aGUgYXJtZWQgY2hhbmdlLCBhbmQKIyBldmVyeSB3cml0ZSBnb2VzIHVuZGVyIEdsb2JhbFxFYXN5Uk1NLUNoYW5nZS4gVGhlIHJlY29yZCBpcyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXENoYW5nZVxPcHNcPG9wSWQ+LCB2YWx1ZSAiZW50cnkiLCBvbmUgSlNPTgojIGRvY3VtZW50IGluIHRoZSBqb3VybmFsJ3MgZW52ZWxvcGUgKGpvdXJuYWxWZXJzaW9uLCBvcElkLCBraW5kLCBhY3Rpb24sIHN0YXRlLCByZXZpc2lvbiwgYm9vdFRpbWUsIGNyZWF0ZWRBdCwgdXBkYXRlZEF0LCBlbmRlZEF0LAojIGVycm9yKSBhbmQgYSAicmV2ZXJ0IiBvYmplY3Q6IG1vZHVsZSwgZGVhZGxpbmVVdGMsIHdpbmRvd1NlY29uZHMsIHRpY2tBdEFybSwgdGlja0ZyZXF1ZW5jeSwgYm9vdEF0QXJtLCBzYXZlZCwgd2FpdFNlcnZpY2VzLCBydW5uZXJGaWxlLAojIHJ1bm5lclNoYSwgcHJvYmVSZXF1ZXN0ZWQsIHByb2JlZEF0LCBrZXB0QXQsIGZvcmNlQXQsIGR1ZUJ5LCByZXN1bHQuIFN0YXRlczogYXJtaW5nLCBhcm1lZCwga2VwdCwgcmV2ZXJ0aW5nLCByZXZlcnRlZCwKIyByZXZlcnRfZmFpbGVkLgojCiMgQSBtb2R1bGUgaW5jbHVkZXMgdGhpcyBmaWxlIGFmdGVyIGxpYi50eHQgYW5kIHdyaXRlcywgaW4gaXRzIHJ1bm5lciBmaWxlLCB0aGUgZnVuY3Rpb25zCiMgICBSZXN0b3JlLUNoYW5nZVN0YXRlKCRmbl9FKSAgIHB1dHMgdGhlIGNoYW5nZSBiYWNrLCByZWFkcyBpdCBiYWNrLCByZXR1cm5zIHsgb2sgPSAkZm5fYm9vbDsgZXJyb3JzID0gQCgndGV4dCcpIH0KIyAgIFRlc3QtQ2hhbmdlUHJvYmUoJGZuX0UpICAgICAgKG9wdGlvbmFsKSB0aGUgZHJ5IHJ1bjogJHRydWUgd2hlbiB0aGUgcmVzdG9yZSBjb3VsZCBydW4gbm93CiMgYW5kIGVuZHMgdGhlIHJ1bm5lciB3aXRoOiBJbnZva2UtQ2hhbmdlUnVubmVyICRmbl9DaGFuZ2VPcElkICAgKCRmbl9DaGFuZ2VPcElkIGlzIHNldCBieSB0aGUgdGFzaydzIGNvbW1hbmQpLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgVHJ1ZSB3aGlsZSBhbnkgY2hhbmdlIGlzIG9wZW4gb24gdGhpcyBjb21wdXRlcjogYXJtZWQsIHJldmVydGluZywgb3IgYXJtaW5nIGZvciBsZXNzIHRoYW4gdHdvIG1pbnV0ZXMgKGEgY3Jhc2ggd2hpbGUgYXJtaW5nCiMgY2Fubm90IGJsb2NrIGEgY29tcHV0ZXIgZm9yIGdvb2QpLiBJdCBpcyBzZWxmLWNvbnRhaW5lZCwgdGFrZXMgbm8gbG9jaywgYW5kIGEgY29weSBvZiBpdCBpcyBpbiB0aGUgaGFyZGVuaW5nIHNjcmlwdCAoYSB0ZXN0CiMgY29tcGFyZXMgdGhlbSk6IGEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIHJlYWQgY291bnRzIGFzIG9wZW4sIHNvIG5vdGhpbmcgaXMgd3JpdHRlbiBvbiBhIGRvdWJ0LgpmdW5jdGlvbiBUZXN0LUNoYW5nZUJ1c3kgewogICAgdHJ5IHsKICAgICAgICAkZm5fYmFzZSA9IFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9yb290ID0gJGZuX2Jhc2UuT3BlblN1YktleSgnU09GVFdBUkVcRWFzeVJNTVxDaGFuZ2UnKQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9yb290KSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX2lkID0gW3N0cmluZ10kZm5fcm9vdC5HZXRWYWx1ZSgnY3VycmVudCcpCiAgICAgICAgICAgICAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgICAgICRmbl9vcHMgPSAkZm5fcm9vdC5PcGVuU3ViS2V5KCdPcHNcJyArICRmbl9pZCkKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX29wcykgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgICAgIHRyeSB7ICRmbl90ZXh0ID0gW3N0cmluZ10kZm5fb3BzLkdldFZhbHVlKCdlbnRyeScpIH0gZmluYWxseSB7ICRmbl9vcHMuQ2xvc2UoKSB9CiAgICAgICAgICAgIH0gZmluYWxseSB7ICRmbl9yb290LkNsb3NlKCkgfQogICAgICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQogICAgICAgICRmbl9lID0gQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3RleHQKICAgICAgICBpZiAoJGZuX2Uuc3RhdGUgLWVxICdhcm1lZCcgLW9yICRmbl9lLnN0YXRlIC1lcSAncmV2ZXJ0aW5nJykgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmICgkZm5fZS5zdGF0ZSAtZXEgJ2FybWluZycpIHsKICAgICAgICAgICAgJGZuX2F0ID0gJGZuX2UuY3JlYXRlZEF0CiAgICAgICAgICAgIGlmICgkZm5fYXQgLWlzbm90IFtkYXRldGltZV0pIHsgJGZuX2F0ID0gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fYXQsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsIChbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbCkpIH0KICAgICAgICAgICAgcmV0dXJuICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0LlRvVW5pdmVyc2FsVGltZSgpKS5Ub3RhbFNlY29uZHMgLWx0IDEyMCkKICAgICAgICB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfSBjYXRjaCB7IHJldHVybiAkdHJ1ZSB9Cn0KCmZ1bmN0aW9uIEdldC1DaGFuZ2VUYXNrTmFtZShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoJ0Vhc3lSTU0gY2hhbmdlIHJldmVydCAnICsgJGZuX09wSWQuU3Vic3RyaW5nKDAsIDgpKSB9CmZ1bmN0aW9uIEdldC1DaGFuZ2VSdW5uZXJGaWxlKFtzdHJpbmddJGZuX01vZHVsZSwgW3N0cmluZ10kZm5fU2hhKSB7IHJldHVybiAoJGZuX01vZHVsZSArICctcmV2ZXJ0LScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgfQpmdW5jdGlvbiBJbml0aWFsaXplLUNoYW5nZVJlZ2lzdHJ5IHsgSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkgJ0NoYW5nZScgQCgnT3BzJykgfQpmdW5jdGlvbiBMb2NrLUNoYW5nZSB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdDaGFuZ2UnKSB9CmZ1bmN0aW9uIFVubG9jay1DaGFuZ2UoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CmZ1bmN0aW9uIFJlYWQtQ2hhbmdlKFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyBhIHJlY29yZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgY2hhbmdlIGxvY2suIEV2ZXJ5IHdyaXRlIHJhaXNlcyB0aGUgcmV2aXNpb24gYW5kIHNldHMgdGhlIGhvc3QncyBib290IHRpbWUgYW5kIHRoZSB0aW1lLgpmdW5jdGlvbiBXcml0ZS1DaGFuZ2UoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdKEdldC1Qcm9wICRmbl9FICdyZXZpc2lvbicpICsgMSkKICAgIHRyeSB7IFNldC1Qcm9wICRmbl9FICdib290VGltZScgKENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl9zdWIgPSAnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQKICAgIE5ldy1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICRmbl9zdWIKICAgIFNldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJGZuX3N1YiAnZW50cnknIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMCkKfQpmdW5jdGlvbiBTZXQtQ2hhbmdlQ3VycmVudChbc3RyaW5nXSRmbl9PcElkKSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnICRmbl9PcElkIH0KIyBDbGVhcnMgImN1cnJlbnQiIHdoZW4gaXQgc3RpbGwgbmFtZXMgdGhpcyBjaGFuZ2UuCmZ1bmN0aW9uIENsZWFyLUNoYW5nZUN1cnJlbnQoW3N0cmluZ10kZm5fT3BJZCkgewogICAgaWYgKFtzdHJpbmddKEdldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnKSAtZXEgJGZuX09wSWQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcgJycgfQp9CiMgVGhlIG9wZW4gY2hhbmdlLCBvciAkbnVsbC4gVGhlIGNhbGxlciBtYXkgaG9sZCB0aGUgbG9jayBvciBub3QgKGEgcmVhZCkuCmZ1bmN0aW9uIEdldC1DaGFuZ2VPcGVuIHsKICAgICRmbl9pZCA9IFtzdHJpbmddKEdldC1Ib3N0UnVuVmFsdWUgJ0NoYW5nZScgJycgJ2N1cnJlbnQnKQogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX2lkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICBpZiAoJGZuX3MgLWVxICdhcm1lZCcgLW9yICRmbl9zIC1lcSAncmV2ZXJ0aW5nJykgeyByZXR1cm4gJGZuX2UgfQogICAgaWYgKCRmbl9zIC1lcSAnYXJtaW5nJykgewogICAgICAgICRmbl9hdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnY3JlYXRlZEF0JykKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9hdCAtYW5kIChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fYXQpLlRvdGFsU2Vjb25kcyAtbHQgMTIwKSB7IHJldHVybiAkZm5fZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBOZXctQ2hhbmdlUmVzdWx0KFtib29sXSRmbl9PaywgW3N0cmluZ10kZm5fQ29kZSwgW3N0cmluZ10kZm5fUmVhc29uKSB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX09rOyBjb2RlID0gJGZuX0NvZGU7IHJlYXNvbiA9ICRmbl9SZWFzb247IHN0YXRlID0gJG51bGw7IGRlYWRsaW5lVXRjID0gJG51bGwgfQp9CgojIC0tLS0gdGltZTogdHdvIGNsb2NrcywgYW5kIHdoaWNoZXZlciBjb21lcyBmaXJzdCAtLS0tCiMgVGhlIG1vbm90b25pYyBjbG9jazogU3RvcHdhdGNoLkdldFRpbWVzdGFtcCBpcyBhbiBJbnQ2NCBjb3VudCBvZiB0aWNrcyBvZiBhIGZpeGVkIGZyZXF1ZW5jeSwgbm90IGNoYW5nZWQgYnkgc2V0dGluZyB0aGUgY2xvY2ssIGFuZAojIHByZXNlbnQgb24gLk5FVCBGcmFtZXdvcmsgKFdpbmRvd3MgUG93ZXJTaGVsbCA1LjEpLiBFbnZpcm9ubWVudC5UaWNrQ291bnQgaXMgbm90IHVzZWQ6IGl0IGlzIGFuIEludDMyIHRoYXQgZ29lcyBuZWdhdGl2ZSBhZnRlciAyNC45CiMgZGF5cyBhbmQgd3JhcHMgYWZ0ZXIgNDkuNy4KZnVuY3Rpb24gR2V0LUNoYW5nZVRpY2sgeyByZXR1cm4gW1N5c3RlbS5EaWFnbm9zdGljcy5TdG9wd2F0Y2hdOjpHZXRUaW1lc3RhbXAoKSB9CiMgTWlsbGlzZWNvbmRzIHNpbmNlIGFybWluZyBvbiB0aGUgbW9ub3RvbmljIGNsb2NrLCBvciAtMSB3aGVuIGl0IGNhbm5vdCBiZSB0b2xkIChhbm90aGVyIHN0YXJ0IG9mIHRoZSBjb21wdXRlciwgd2hpY2ggcmVzdGFydHMgdGhlCiMgY291bnQpLiAkZm5fTm93IGlzIGEgdGltZXN0YW1wLCBvciAtMSBmb3IgdGhlIGNsb2NrJ3Mgb3duLgpmdW5jdGlvbiBHZXQtQ2hhbmdlRWxhcHNlZE1zKCRmbl9FLCBbaW50NjRdJGZuX05vdykgewogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fRSAncmV2ZXJ0JwogICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX3IgJ3RpY2tBdEFybScKICAgICRmbl9mcmVxID0gR2V0LVByb3AgJGZuX3IgJ3RpY2tGcmVxdWVuY3knCiAgICAkZm5fYm9vdEF0QXJtID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9yICdib290QXRBcm0nKQogICAgaWYgKCRudWxsIC1lcSAkZm5fYXQgLW9yICRudWxsIC1lcSAkZm5fZnJlcSAtb3IgJG51bGwgLWVxICRmbl9ib290QXRBcm0pIHsgcmV0dXJuIC0xIH0KICAgIGlmICgkZm5fTm93IC1sdCAwKSB7ICRmbl9Ob3cgPSBHZXQtQ2hhbmdlVGljayB9CiAgICBpZiAoJGZuX05vdyAtbHQgW2ludDY0XSRmbl9hdCAtb3IgW2ludDY0XSRmbl9mcmVxIC1sZSAwKSB7IHJldHVybiAtMSB9CiAgICAjIHRoZSBib290IHRpbWUgbW92ZXMgd2l0aCB0aGUgY2xvY2ssIHNvIGEgc3RlcCBvZiB0aGUgY2xvY2sgaXMgYWxsb3dlZCBmb3I7IGEgcmVzdGFydCBpcyBub3QKICAgIHRyeSB7IGlmIChbbWF0aF06OkFicygoKEdldC1Ib3N0Qm9vdFRpbWUpIC0gJGZuX2Jvb3RBdEFybSkuVG90YWxNaW51dGVzKSAtZ3QgNjApIHsgcmV0dXJuIC0xIH0gfSBjYXRjaCB7IHJldHVybiAtMSB9CiAgICByZXR1cm4gW2ludDY0XShbZG91YmxlXSgkZm5fTm93IC0gW2ludDY0XSRmbl9hdCkgKiAxMDAwLjAgLyBbZG91YmxlXVtpbnQ2NF0kZm5fZnJlcSkKfQojICcnIHdoZW4gdGhlIGNoYW5nZSBpcyBub3QgZHVlOyBlbHNlIHdoeSBpdCBpczogZm9yY2VkIChSZXZlcnQgbm93KSwgZGVhZGxpbmUgKFVUQyBjbG9jaykgb3IgZWxhcHNlZCAobW9ub3RvbmljIGNsb2NrKS4KZnVuY3Rpb24gR2V0LUNoYW5nZUR1ZSgkZm5fRSkgewogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fRSAncmV2ZXJ0JwogICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX3IgJ2ZvcmNlQXQnKSkgeyByZXR1cm4gJ2ZvcmNlZCcgfQogICAgJGZuX2RlYWRsaW5lID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9yICdkZWFkbGluZVV0YycpCiAgICBpZiAoJG51bGwgLW5lICRmbl9kZWFkbGluZSAtYW5kIFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX2RlYWRsaW5lKSB7IHJldHVybiAnZGVhZGxpbmUnIH0KICAgICRmbl93aW5kb3cgPSBbaW50XShHZXQtUHJvcCAkZm5fciAnd2luZG93U2Vjb25kcycpCiAgICBpZiAoJGZuX3dpbmRvdyAtZ3QgMCkgewogICAgICAgICRmbl9tcyA9IEdldC1DaGFuZ2VFbGFwc2VkTXMgJGZuX0UgKC0xKQogICAgICAgIGlmICgkZm5fbXMgLWdlIDAgLWFuZCAkZm5fbXMgLWdlIChbaW50NjRdJGZuX3dpbmRvdyAqIDEwMDApKSB7IHJldHVybiAnZWxhcHNlZCcgfQogICAgfQogICAgcmV0dXJuICcnCn0KCiMgLS0tLSB0aGUgdGFzayBhbmQgdGhlIHJ1bm5lciBmaWxlIC0tLS0KIyBSZW1vdmVzIHRoZSB0YXNrLiAkZm5fU3RvcCBlbmRzIGl0cyBydW5uaW5nIGluc3RhbmNlIGZpcnN0LCB3aGljaCBpcyB0aGUgd2F0Y2g6IGV2ZXJ5IGNhbGxlciBidXQgdGhlIHdhdGNoIGl0c2VsZiBwYXNzZXMgJHRydWUgKHRoZQojIHdhdGNoIHJlbW92ZXMgdGhlIHRhc2sgYXMgaXRzIGxhc3QgYWN0IGFuZCB0aGVuIGVuZHMsIHNvIGl0IG11c3Qgbm90IHN0b3AgaXRzZWxmKS4KZnVuY3Rpb24gUmVtb3ZlLUNoYW5nZVRhc2soW3N0cmluZ10kZm5fT3BJZCwgW2Jvb2xdJGZuX1N0b3ApIHsKICAgIGlmICgkZm5fU3RvcCkgeyB0cnkgeyBTdG9wLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2hhbmdlVGFza05hbWUgJGZuX09wSWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgVGhlIHJ1bm5lciBmaWxlIGdvZXMgd2hlbiBubyBvdGhlciByZWNvcmQgdGhhdCBpcyBub3Qgb3ZlciBuYW1lcyBpdCwgYW5kIHRoZSBmb2xkZXIgd2hlbiBpdCBpcyB0aGVuIGVtcHR5LgpmdW5jdGlvbiBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZShbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAkZm5fbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wIChHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JykgJ3J1bm5lckZpbGUnKQogICAgaWYgKCRmbl9uYW1lIC1lcSAnJykgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnQ2hhbmdlJyAnT3BzJykpIHsKICAgICAgICBpZiAoJGZuX2lkIC1lcSAkZm5fT3BJZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX28gPSBSZWFkLUNoYW5nZSAkZm5faWQKICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdzdGF0ZScpCiAgICAgICAgaWYgKCgkZm5fcyAtZXEgJ2FybWVkJyAtb3IgJGZuX3MgLWVxICdhcm1pbmcnIC1vciAkZm5fcyAtZXEgJ3JldmVydGluZycpIC1hbmQgW3N0cmluZ10oR2V0LVByb3AgKEdldC1Qcm9wICRmbl9vICdyZXZlcnQnKSAncnVubmVyRmlsZScpIC1lcSAkZm5fbmFtZSkgeyByZXR1cm4gfQogICAgfQogICAgJGZuX2ZvbGRlciA9IEdldC1Ib3N0UnVuRm9sZGVyICdDaGFuZ2UnCiAgICAkbnVsbCA9IFJlbW92ZS1Ib3N0UnVuRmlsZSAnQ2hhbmdlJyAoSm9pbi1QYXRoICRmbl9mb2xkZXIgJGZuX25hbWUpCiAgICAkbnVsbCA9IFJlbW92ZS1Ib3N0UnVuRmlsZSAnQ2hhbmdlJyAkZm5fZm9sZGVyCn0KIyBSZWNvcmRzIHRoYXQgYXJlIG92ZXIgZm9yIHNldmVuIGRheXMgZ28sIGFuZCBzbyBkbyB0aGUgb25lcyB0aGUgc2VydmVyIG5hbWVzIGFzIHNldHRsZWQgKCRmbl9TZXR0bGVkOiBvcGVyYXRpb24gSURzIG9mIGNoYW5nZXMgaXQgaGFzCiMgY2xvc2VkIGFuZCByZWFkIHRoZSBsYXN0IHdvcmQgb2YpLiBBIG5hbWVkIHJlY29yZCBnb2VzIG9ubHkgd2hlbiBpdCBpcyBrZXB0IG9yIHJldmVydGVkIChuZXZlciBvbmUgdGhhdCBpcyBvcGVuLCBiZWluZyBtYWRlIG9yIGJlaW5nIHB1dAojIGJhY2ssIG5ldmVyIGEgZmFpbGVkIHJldmVydCkgYW5kIGlzIG5vdCB0aGUgY3VycmVudCBvbmUuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGxvY2suCmZ1bmN0aW9uIENsZWFyLUNoYW5nZVJlY29yZHMoW3N0cmluZ1tdXSRmbl9TZXR0bGVkID0gQCgpKSB7CiAgICAkZm5fbmFtZWQgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1NldHRsZWQpKSB7CiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKFtndWlkXTo6VHJ5UGFyc2VFeGFjdChbc3RyaW5nXSRmbl9zLCAnRCcsIFtyZWZdJGZuX2cpKSB7ICRmbl9uYW1lZFskZm5fZy5Ub1N0cmluZygpXSA9ICR0cnVlIH0KICAgIH0KICAgICRmbl9jdXJyZW50ID0gR2V0LUhvc3RSdW5WYWx1ZSAnQ2hhbmdlJyAnJyAnY3VycmVudCcKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0NoYW5nZScgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX2lkIH0gY2F0Y2ggeyAkZm5fZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnKQogICAgICAgICRmbl9zdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgJGZuX29sZCA9ICgkbnVsbCAtbmUgJGZuX2VuZGVkIC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9lbmRlZCkuVG90YWxEYXlzIC1ndCA3KQogICAgICAgICRmbl9kcm9wID0gKCRmbl9uYW1lZC5Db250YWluc0tleSgkZm5faWQuVG9Mb3dlckludmFyaWFudCgpKSAtYW5kICgkZm5fc3RhdGUgLWVxICdrZXB0JyAtb3IgJGZuX3N0YXRlIC1lcSAncmV2ZXJ0ZWQnKSAtYW5kICRmbl9pZCAtbmUgJGZuX2N1cnJlbnQpCiAgICAgICAgaWYgKCRmbl9vbGQgLW9yICRmbl9kcm9wKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5faWQpIH0KICAgIH0KfQpmdW5jdGlvbiBSZWdpc3Rlci1DaGFuZ2VUYXNrKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtpbnRdJGZuX1dpbmRvdykgewogICAgJGZuX2NtZCA9IEdldC1Ib3N0UnVuQ29tbWFuZCAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0NoYW5nZScpICRmbl9GaWxlTmFtZSAkZm5fU2hhICgnfkNoYW5nZU9wSWQ9JycnICsgJGZuX09wSWQgKyAnJyc7JykgJ0NoYW5nZVJ1blNoYScKICAgICRmbl9hdFN0YXJ0ID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1BdFN0YXJ0dXAKICAgICRmbl9ldmVyeSA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtT25jZSAtQXQgKFtkYXRldGltZV06Ok5vdy5BZGRNaW51dGVzKDEpKSAtUmVwZXRpdGlvbkludGVydmFsIChbVGltZVNwYW5dOjpGcm9tTWludXRlcygxKSkgLVJlcGV0aXRpb25EdXJhdGlvbiAoW1RpbWVTcGFuXTo6RnJvbVNlY29uZHMoJGZuX1dpbmRvdyArIDkwMCkpCiAgICAkZm5fbGF0ZSA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtT25jZSAtQXQgKFtkYXRldGltZV06Ok5vdy5BZGRTZWNvbmRzKCRmbl9XaW5kb3cgKyA2MCkpCiAgICBSZWdpc3Rlci1Ib3N0UnVuVGFzayAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAkZm5fY21kIEAoJGZuX2F0U3RhcnQsICRmbl9ldmVyeSwgJGZuX2xhdGUpICR0cnVlCn0KZnVuY3Rpb24gU3RhcnQtQ2hhbmdlVGFzayhbc3RyaW5nXSRmbl9PcElkKSB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LUNoYW5nZVRhc2tOYW1lICRmbl9PcElkKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRha2VzIGV2ZXJ5dGhpbmcgb2YgYW4gYXJtIHRoYXQgZGlkIG5vdCBmaW5pc2ggYXdheSBhZ2Fpbjogbm90aGluZyBoYXMgYmVlbiBjaGFuZ2VkIGJ5IHRoZW4uCmZ1bmN0aW9uIFJlbW92ZS1DaGFuZ2VBcm0oW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX214ID0gTG9jay1DaGFuZ2UKICAgIHRyeSB7CiAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJHRydWUKICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgIENsZWFyLUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICBSZW1vdmUtSG9zdFJ1blN1YktleSAnQ2hhbmdlJyAoJ09wc1wnICsgJGZuX09wSWQpCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KCiMgLS0tLSBhcm1pbmcgLS0tLQojIEFybXMgYSBjaGFuZ2UgYmVmb3JlIGFueXRoaW5nIGlzIGFsdGVyZWQuICRmbl9TYXZlZCBpcyB3aGF0IHRoZSBtb2R1bGUncyByZXN0b3JlIG5lZWRzIChhbnkgSlNPTi1hYmxlIG9iamVjdDsgaXQgbXVzdCBiZSBzbWFsbCwgYW5kIGEKIyBtb2R1bGUga2VlcHMgYmlnIGZpbGVzIGluIHRoZSBmb2xkZXIpLiAkZm5fV2FpdFNlcnZpY2VzIGFyZSBzZXJ2aWNlcyB0aGUgcmVzdG9yZSB3YWl0cyBmb3IgYWZ0ZXIgYSBzdGFydC11cC4gVGhlIHJ1bm5lciBpcyB0aGUKIyBtb2R1bGUncyBydW5uZXIgZmlsZTogaXRzIHRleHQgYW5kIFNIQS0yNTYgKHRoZSBmdW5jdGlvbiBjaGVja3MgdGhlIFNIQS0yNTYsIHdyaXRlcyB0aGUgZmlsZSB3aXRoIHRoZSBmb2xkZXIncyBhY2Nlc3MgbGlzdCwgYW5kCiMgcmVnaXN0ZXJzIHRoZSB0YXNrIHdpdGggaXRzIGlubGluZSBjaGVjaykuIFJldHVybnMgeyBvaywgY29kZSwgcmVhc29uLCBzdGF0ZSwgZGVhZGxpbmVVdGMgfToKIyAgIG9rIHRydWU6ICBhcm1lZDsgdGhlIHByb2JlIHJhbiB1bmRlciBTWVNURU0gYW5kIHRoZSB0YXNrIGlzIHJ1bm5pbmcgaXRzIHdhdGNoLgojICAgcmV2ZXJ0X3BlbmRpbmc6ICAgICBhbm90aGVyIGNoYW5nZSBpcyBvcGVuIChyZWFzb24gbmFtZXMgaXRzIG9wSWQpLgojICAgcmV2ZXJ0X3VuYXZhaWxhYmxlOiBub3RoaW5nIHdhcyBjaGFuZ2VkOyByZWFzb24gaXMgYWxsX3NpZ25lZCwgZmlsZXNfY2hhbmdlZCwgZm9sZGVyX2FjbCwgbm90X2FybWVkIG9yIHByb2JlX2ZhaWxlZC4KIyAgIGFscmVhZHlfc3RhcnRlZDogICAgdGhpcyBvcElkIGhhcyBhIHJlY29yZC4KZnVuY3Rpb24gSW5zdGFsbC1DaGFuZ2VSZXZlcnQoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fTW9kdWxlLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtpbnRdJGZuX1dpbmRvdywgJGZuX1NhdmVkLCBbc3RyaW5nW11dJGZuX1dhaXRTZXJ2aWNlcywgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nW11dJGZuX1NldHRsZWQgPSBAKCkpIHsKICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ2FsbF9zaWduZWQnKSB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICdyZXZlcnRfdW5hdmFpbGFibGUnICdmaWxlc19jaGFuZ2VkJykgfQogICAgJGZuX25hbWUgPSBHZXQtQ2hhbmdlUnVubmVyRmlsZSAkZm5fTW9kdWxlICRmbl9SdW5TaGEKICAgICRmbl9teCA9IExvY2stQ2hhbmdlCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtQ2hhbmdlUmVnaXN0cnkKICAgICAgICAkZm5fb2xkID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQpIHsKICAgICAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAnYWxyZWFkeV9zdGFydGVkJyAnJwogICAgICAgICAgICAkZm5fci5zdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vbGQgJ3N0YXRlJykKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgICRmbl9vcGVuID0gR2V0LUNoYW5nZU9wZW4KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vcGVuKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF9wZW5kaW5nJyAoW3N0cmluZ10kZm5fb3Blbi5vcElkKSkgfQogICAgICAgICMgaG91c2VrZWVwaW5nOiBhIHJlY29yZCB0aGF0IGNhbm5vdCBiZSBjbGVhbmVkIG11c3QgbmV2ZXIgc3RvcCBhIGNoYW5nZSBmcm9tIGJlaW5nIGFybWVkCiAgICAgICAgdHJ5IHsgQ2xlYXItQ2hhbmdlUmVjb3JkcyAkZm5fU2V0dGxlZCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3N0YXRlID0gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnQ2hhbmdlJwogICAgICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LUhvc3RSdW5Gb2xkZXIgJ0NoYW5nZSc7ICRmbl9zdGF0ZSA9IEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0NoYW5nZScgfQogICAgICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ2ZvbGRlcl9hY2wnKSB9CiAgICAgICAgICAgIFdyaXRlLUhvc3RSdW5GaWxlICdDaGFuZ2UnICRmbl9uYW1lICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICB9IGNhdGNoIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnbm90X2FybWVkJykgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9ib290ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fYm9vdCA9IENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkgfSBjYXRjaCB7ICRmbl9ib290ID0gJG51bGwgfQogICAgICAgICRmbl9kZWFkbGluZSA9IENvbnZlcnRUby1UaW1lVGV4dCAoW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1dpbmRvdykpCiAgICAgICAgJGZuX2UgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJ2NoYW5nZScKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICBzdGF0ZSA9ICdhcm1pbmcnCiAgICAgICAgICAgIHJldmlzaW9uID0gMAogICAgICAgICAgICBib290VGltZSA9ICRmbl9ib290CiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgdXBkYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICByZXZlcnQgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgICAgIG1vZHVsZSA9ICRmbl9Nb2R1bGUKICAgICAgICAgICAgICAgIGRlYWRsaW5lVXRjID0gJGZuX2RlYWRsaW5lCiAgICAgICAgICAgICAgICB3aW5kb3dTZWNvbmRzID0gJGZuX1dpbmRvdwogICAgICAgICAgICAgICAgdGlja0F0QXJtID0gKEdldC1DaGFuZ2VUaWNrKQogICAgICAgICAgICAgICAgdGlja0ZyZXF1ZW5jeSA9IFtTeXN0ZW0uRGlhZ25vc3RpY3MuU3RvcHdhdGNoXTo6RnJlcXVlbmN5CiAgICAgICAgICAgICAgICBib290QXRBcm0gPSAkZm5fYm9vdAogICAgICAgICAgICAgICAgc2F2ZWQgPSAkZm5fU2F2ZWQKICAgICAgICAgICAgICAgIHdhaXRTZXJ2aWNlcyA9IEAoJGZuX1dhaXRTZXJ2aWNlcykKICAgICAgICAgICAgICAgIHJ1bm5lckZpbGUgPSAkZm5fbmFtZQogICAgICAgICAgICAgICAgcnVubmVyU2hhID0gJGZuX1J1blNoYQogICAgICAgICAgICAgICAgcHJvYmVSZXF1ZXN0ZWQgPSAkdHJ1ZQogICAgICAgICAgICAgICAgcHJvYmVkQXQgPSAkbnVsbAogICAgICAgICAgICAgICAga2VwdEF0ID0gJG51bGwKICAgICAgICAgICAgICAgIGZvcmNlQXQgPSAkbnVsbAogICAgICAgICAgICAgICAgZHVlQnkgPSAkbnVsbAogICAgICAgICAgICAgICAgcmVzdWx0ID0gJG51bGwKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICB0cnkgewogICAgICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICAgICAgU2V0LUNoYW5nZUN1cnJlbnQgJGZuX09wSWQKICAgICAgICAgICAgUmVnaXN0ZXItQ2hhbmdlVGFzayAkZm5fT3BJZCAkZm5fbmFtZSAkZm5fUnVuU2hhICRmbl9XaW5kb3cKICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgJG51bGwgPSAkXwogICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkdHJ1ZQogICAgICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgICAgIFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdDaGFuZ2UnICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAgICAgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnbm90X2FybWVkJykKICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9CiAgICAjIFRoZSBkcnkgcnVuOiB0aGUgdGFzayBpcyBzdGFydGVkIG9uY2UgYW5kIG11c3QgcmVjb3JkIHRoYXQgaXQgcmFuIGFzIFNZU1RFTSwgcmVhZCB0aGUgcmVjb3JkIGFuZCBjb3VsZCByZXN0b3JlLgogICAgJGZuX3Byb2JlZCA9ICRmYWxzZQogICAgaWYgKFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQpIHsKICAgICAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygzMCkKICAgICAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkZm5fdW50aWwpIHsKICAgICAgICAgICAgJGZuX3ggPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZm5feCA9IFJlYWQtQ2hhbmdlICRmbl9PcElkIH0gY2F0Y2ggeyAkZm5feCA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5feCAtYW5kICRudWxsIC1uZSAoR2V0LVByb3AgKEdldC1Qcm9wICRmbl94ICdyZXZlcnQnKSAncHJvYmVkQXQnKSkgeyAkZm5fcHJvYmVkID0gJHRydWU7IGJyZWFrIH0KICAgICAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgICAgICB9CiAgICB9CiAgICBpZiAoLW5vdCAkZm5fcHJvYmVkKSB7CiAgICAgICAgUmVtb3ZlLUNoYW5nZUFybSAkZm5fT3BJZAogICAgICAgIHJldHVybiAoTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF91bmF2YWlsYWJsZScgJ3Byb2JlX2ZhaWxlZCcpCiAgICB9CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSAtb3IgW3N0cmluZ10kZm5fZS5zdGF0ZSAtbmUgJ2FybWluZycpIHsgcmV0dXJuIChOZXctQ2hhbmdlUmVzdWx0ICRmYWxzZSAncmV2ZXJ0X3VuYXZhaWxhYmxlJyAnbm90X2FybWVkJykgfQogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ2FybWVkJwogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNoYW5nZSAkZm5fbXggfQogICAgIyBUaGUgd2F0Y2g6IGEgcnVuIG9mIHRoZSB0YXNrIHRoYXQgc3RheXMgdW50aWwgdGhlIGNoYW5nZSBpcyBvdmVyLCBvbiB0aGUgY29tcHV0ZXIncyBvd24gY2xvY2sgb2YgZWxhcHNlZCB0aW1lLgogICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJycgJycKICAgICRmbl9yLnN0YXRlID0gJ2FybWVkJwogICAgJGZuX3IuZGVhZGxpbmVVdGMgPSAkZm5fZGVhZGxpbmUKICAgIHJldHVybiAkZm5fcgp9CgojIC0tLS0ga2VlcCwgcmV2ZXJ0IG5vdywgc3RhdHVzIC0tLS0KIyBXaGF0IGEgcmVxdWVzdCBmb3IgYSBjaGFuZ2UgdGhhdCBpcyBub3QgYXJtZWQgYW5zd2Vycy4KZnVuY3Rpb24gR2V0LUNoYW5nZUFuc3dlcigkZm5fRSkgewogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRSAnc3RhdGUnKQogICAgJGZuX2NvZGUgPSAkZm5fcwogICAgaWYgKCRmbl9zIC1lcSAncmV2ZXJ0ZWQnKSB7ICRmbl9jb2RlID0gJ2FscmVhZHlfcmV2ZXJ0ZWQnIH0KICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJGZuX2NvZGUgJycKICAgICRmbl9yLnN0YXRlID0gJGZuX3MKICAgIHJldHVybiAkZm5fcgp9CiMgS2VlcHMgYSBjaGFuZ2U6IHVuZGVyIHRoZSBsb2NrLCBvbmx5IHdoZW4gaXQgaXMgYXJtZWQgYW5kIG5vdCB5ZXQgZHVlLiBTZXRzIGtlcHQsIHJlbW92ZXMgdGhlIHRhc2sgYW5kIHRoZSBydW5uZXIgZmlsZSwgdGhlbiBjbGVhcnMKIyAiY3VycmVudCIgYW5kIGxldHMgZ28gb2YgdGhlIGxvY2suIFJldHVybnMgeyBvaywgY29kZSB9OiBrZXB0LCBhbHJlYWR5X3JldmVydGVkICh0aGUgaG9zdCBwdXQKIyBpdCBiYWNrKSwgcmV2ZXJ0aW5nLCByZXZlcnRfZmFpbGVkLCByZXZlcnRfZHVlICh0aGUgdGltZSB3YXMgdXAgZmlyc3Q6IHRoZSByZXZlcnQgaXMgc3RhcnRlZCBub3cpLCB1bmtub3duIChubyByZWNvcmQpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlS2VlcChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICd1bmtub3duJyAnJykgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICBpZiAoJGZuX3MgLWVxICdrZXB0JykgeyAkZm5fciA9IE5ldy1DaGFuZ2VSZXN1bHQgJHRydWUgJ2tlcHQnICcnOyAkZm5fci5zdGF0ZSA9ICdrZXB0JzsgcmV0dXJuICRmbl9yIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcpIHsgcmV0dXJuIChHZXQtQ2hhbmdlQW5zd2VyICRmbl9lKSB9CiAgICAgICAgaWYgKChHZXQtQ2hhbmdlRHVlICRmbl9lKSAtbmUgJycpIHsKICAgICAgICAgICAgJG51bGwgPSBTdGFydC1DaGFuZ2VUYXNrICRmbl9PcElkCiAgICAgICAgICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkZmFsc2UgJ3JldmVydF9kdWUnICcnCiAgICAgICAgICAgICRmbl9yLnN0YXRlID0gJGZuX3MKICAgICAgICAgICAgcmV0dXJuICRmbl9yCiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9lLnJldmVydCAna2VwdEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAna2VwdCcKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFdyaXRlLUNoYW5nZSAkZm5fZQogICAgICAgIFJlbW92ZS1DaGFuZ2VUYXNrICRmbl9PcElkICR0cnVlCiAgICAgICAgUmVtb3ZlLUNoYW5nZVJ1bm5lckZpbGUgJGZuX09wSWQKICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgJGZuX3IgPSBOZXctQ2hhbmdlUmVzdWx0ICR0cnVlICdrZXB0JyAnJwogICAgICAgICRmbl9yLnN0YXRlID0gJ2tlcHQnCiAgICAgICAgcmV0dXJuICRmbl9yCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9Cn0KIyBBc2tzIGZvciB0aGUgcmV2ZXJ0IG5vdzogdGhlIHJlY29yZCBpcyBtYXJrZWQgYW5kIHRoZSB0YXNrIHN0YXJ0ZWQsIHNvIHRoZSByZXZlcnQgaXMgdGhlIHRhc2sncyBhbmQgZG9lcyBub3QgZGVwZW5kIG9uIHRoZQojIGNhbGxlci4gUmV0dXJucyB7IG9rLCBjb2RlIH06IHJldmVydGluZywgb3Igd2hhdCBJbnZva2UtQ2hhbmdlS2VlcCBhbnN3ZXJzIGZvciBhIGNoYW5nZSB0aGF0IGlzIG5vdCBhcm1lZC4KZnVuY3Rpb24gSW52b2tlLUNoYW5nZVJldmVydE5vdyhbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gKE5ldy1DaGFuZ2VSZXN1bHQgJGZhbHNlICd1bmtub3duJyAnJykgfQogICAgICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7ICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAncmV2ZXJ0aW5nJyAnJzsgJGZuX3Iuc3RhdGUgPSAkZm5fczsgcmV0dXJuICRmbl9yIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcpIHsgcmV0dXJuIChHZXQtQ2hhbmdlQW5zd2VyICRmbl9lKSB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UucmV2ZXJ0ICdmb3JjZUF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2hhbmdlICRmbl9teCB9CiAgICAkbnVsbCA9IFN0YXJ0LUNoYW5nZVRhc2sgJGZuX09wSWQKICAgICRmbl9yID0gTmV3LUNoYW5nZVJlc3VsdCAkdHJ1ZSAncmV2ZXJ0aW5nJyAnJwogICAgJGZuX3Iuc3RhdGUgPSAncmV2ZXJ0aW5nJwogICAgcmV0dXJuICRmbl9yCn0KIyBXaGF0IHRoZSBzZXJ2ZXIgc2V0dGxlcyBhIGNoYW5nZSBmcm9tIChhIHJlYWQ6IGl0IGNoYW5nZXMgbm90aGluZyBhbmQgdGFrZXMgbm8gbG9jaykuIHN0YXRlIGlzIGFybWVkLCBrZXB0LCByZXZlcnRpbmcsIHJldmVydGVkLAojIHJldmVydF9mYWlsZWQgb3IgdW5rbm93biAobm8gcmVjb3JkLCBvciBzdGlsbCBhcm1pbmcpLiBUaGUgcmVzdCBpcyB0aGUgcmVjb3JkJ3Mgb3duIGZhY3RzLCB3aXRoIHRoZSBob3N0J3MgdGltZSBhbmQgYm9vdCB0aW1lLgpmdW5jdGlvbiBHZXQtQ2hhbmdlU3RhdHVzKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DaGFuZ2UgJGZuX09wSWQKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBvcElkID0gJGZuX09wSWQ7IHN0YXRlID0gJ3Vua25vd24nOyBub3dVdGMgPSAkZm5fbm93IH0gfQogICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKCRmbl9zIC1lcSAnYXJtaW5nJykgeyAkZm5fcyA9ICd1bmtub3duJyB9CiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1DaGFuZ2VUYXNrTmFtZSAkZm5fT3BJZCkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgc3RhdGUgPSAkZm5fcwogICAgICAgIG1vZHVsZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9yICdtb2R1bGUnKQogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdhY3Rpb24nKQogICAgICAgIGRlYWRsaW5lVXRjID0gKEdldC1Qcm9wICRmbl9yICdkZWFkbGluZVV0YycpCiAgICAgICAgd2luZG93U2Vjb25kcyA9IChHZXQtUHJvcCAkZm5fciAnd2luZG93U2Vjb25kcycpCiAgICAgICAgcHJvYmVkQXQgPSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JykKICAgICAgICBrZXB0QXQgPSAoR2V0LVByb3AgJGZuX3IgJ2tlcHRBdCcpCiAgICAgICAgZHVlQnkgPSAoR2V0LVByb3AgJGZuX3IgJ2R1ZUJ5JykKICAgICAgICByZXN1bHQgPSAoR2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcpCiAgICAgICAgcmV2aXNpb24gPSAoR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBjcmVhdGVkQXQgPSAoR2V0LVByb3AgJGZuX2UgJ2NyZWF0ZWRBdCcpCiAgICAgICAgZW5kZWRBdCA9IChHZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcpCiAgICAgICAgYm9vdFRpbWUgPSAoR2V0LVByb3AgJGZuX2UgJ2Jvb3RUaW1lJykKICAgICAgICBub3dVdGMgPSAkZm5fbm93CiAgICAgICAgdGFza1ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgICAgIHRhc2tFbmFibGVkID0gKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlKQogICAgfQp9CgojIC0tLS0gdGhlIHJ1bm5lciAodGhlIG1vZHVsZSdzIHJ1bm5lciBmaWxlIGNhbGxzIHRoaXMgbGFzdCkgLS0tLQpmdW5jdGlvbiBXYWl0LUNoYW5nZVNlcnZpY2VzKCRmbl9OYW1lcywgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkZm5fdW50aWwpIHsKICAgICAgICAkZm5fYWxsID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCRmbl9OYW1lcykpIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX24gLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIChbc3RyaW5nXSRmbl9uKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zdmMgLWFuZCBbc3RyaW5nXSRmbl9zdmMuU3RhdHVzIC1uZSAnUnVubmluZycpIHsgJGZuX2FsbCA9ICRmYWxzZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fYWxsKSB7IHJldHVybiB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQp9CiMgT25lIGxvb2sgYXQgdGhlIHJlY29yZCwgdW5kZXIgdGhlIGxvY2suIFJldHVybnMgJ3N0YXknIChhcm1lZCwgbm90IGR1ZSksICdkb25lJyAobm90aGluZyBsZWZ0IGZvciB0aGlzIHJ1bikgb3IKIyAnZmluaXNoZWQnIChhIGR1ZSBjaGFuZ2Ugd2FzIHB1dCBiYWNrIGhlcmUpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlU3RlcChbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBMb2NrLUNoYW5nZQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2hhbmdlICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgICAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgJGZuX3IgPSBHZXQtUHJvcCAkZm5fZSAncmV2ZXJ0JwogICAgICAgIGlmICgkZm5fcyAtZXEgJ2FybWluZycpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX3IgJ3Byb2JlUmVxdWVzdGVkJykgLWFuZCAkbnVsbCAtZXEgKEdldC1Qcm9wICRmbl9yICdwcm9iZWRBdCcpKSB7CiAgICAgICAgICAgICAgICAkZm5fb2sgPSAkdHJ1ZQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJ1Jlc3RvcmUtQ2hhbmdlU3RhdGUnIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAnVGVzdC1DaGFuZ2VQcm9iZScgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkZm5fb2sgPSBbYm9vbF0oVGVzdC1DaGFuZ2VQcm9iZSAkZm5fZSkgfQogICAgICAgICAgICAgICAgfSBlbHNlIHsgJGZuX29rID0gJGZhbHNlIH0KICAgICAgICAgICAgICAgIGlmICgkZm5fb2spIHsgU2V0LVByb3AgJGZuX3IgJ3Byb2JlZEF0JyAoR2V0LU5vd1RleHQpOyBXcml0ZS1DaGFuZ2UgJGZuX2UgfQogICAgICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgICAgICB9CiAgICAgICAgICAgICMgQW4gYXJtIHRoYXQgbmV2ZXIgZmluaXNoZWQ6IHRoZSBjYWxsZXIgZGllZCBiZWZvcmUgYW55dGhpbmcgd2FzIGNoYW5nZWQuCiAgICAgICAgICAgICRmbl9hdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZSAnY3JlYXRlZEF0JykKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGZuX2F0KS5Ub3RhbFNlY29uZHMgLWd0IDEyMCkgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0ZWQnCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX3IgJ3Jlc3VsdCcgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICR0cnVlOyBlcnJvcnMgPSBAKCk7IG5vdGUgPSAnYXJtX2FiYW5kb25lZCc7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgICAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgICAgICAgICBDbGVhci1DaGFuZ2VDdXJyZW50ICRmbl9PcElkCiAgICAgICAgICAgICAgICBSZW1vdmUtQ2hhbmdlUnVubmVyRmlsZSAkZm5fT3BJZAogICAgICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgIH0KICAgICAgICBpZiAoJGZuX3MgLW5lICdhcm1lZCcgLWFuZCAkZm5fcyAtbmUgJ3JldmVydGluZycpIHsKICAgICAgICAgICAgIyBvdmVyIGFscmVhZHkgKGEga2VlcCB0aGF0IHJlbW92ZWQgdGhlIHRhc2sgYmVmb3JlIHRoaXMgcnVuIGJlZ2FuLCBvciBhIHJldmVydCB0aGF0IHdhcyBpbnRlcnJ1cHRlZCBhdCBpdHMgZW5kKQogICAgICAgICAgICBSZW1vdmUtQ2hhbmdlVGFzayAkZm5fT3BJZCAkZmFsc2UKICAgICAgICAgICAgcmV0dXJuICdkb25lJwogICAgICAgIH0KICAgICAgICAkZm5fZHVlID0gJycKICAgICAgICBpZiAoJGZuX3MgLWVxICdyZXZlcnRpbmcnKSB7ICRmbl9kdWUgPSAncmVzdW1lZCcgfSBlbHNlIHsgJGZuX2R1ZSA9IEdldC1DaGFuZ2VEdWUgJGZuX2UgfQogICAgICAgIGlmICgkZm5fZHVlIC1lcSAnJykgeyByZXR1cm4gJ3N0YXknIH0KICAgICAgICBXYWl0LUNoYW5nZVNlcnZpY2VzIEAoR2V0LVByb3AgJGZuX3IgJ3dhaXRTZXJ2aWNlcycpIDMwMAogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydGluZycKICAgICAgICBTZXQtUHJvcCAkZm5fciAnZHVlQnknICRmbl9kdWUKICAgICAgICBXcml0ZS1DaGFuZ2UgJGZuX2UKICAgICAgICAkZm5fcmVzID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fcmVzID0gUmVzdG9yZS1DaGFuZ2VTdGF0ZSAkZm5fZSB9IGNhdGNoIHsgJGZuX3JlcyA9IFtwc2N1c3RvbW9iamVjdF1AeyBvayA9ICRmYWxzZTsgZXJyb3JzID0gQChbc3RyaW5nXSRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9IH0KICAgICAgICAkZm5fZ29vZCA9ICgkbnVsbCAtbmUgJGZuX3JlcyAtYW5kIFtib29sXShHZXQtUHJvcCAkZm5fcmVzICdvaycpKQogICAgICAgICRmbl9lcnJzID0gQCgpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fcmVzKSB7ICRmbl9lcnJzID0gQChHZXQtUHJvcCAkZm5fcmVzICdlcnJvcnMnKSB9CiAgICAgICAgJGZuX2UgPSBSZWFkLUNoYW5nZSAkZm5fT3BJZAogICAgICAgICRmbl9yID0gR2V0LVByb3AgJGZuX2UgJ3JldmVydCcKICAgICAgICBpZiAoJGZuX2dvb2QpIHsgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAncmV2ZXJ0ZWQnIH0gZWxzZSB7IFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3JldmVydF9mYWlsZWQnIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRmbl9yICdyZXN1bHQnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fZ29vZDsgZXJyb3JzID0gJGZuX2VycnM7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgIGlmICgtbm90ICRmbl9nb29kKSB7IFNldC1Qcm9wICRmbl9lICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJ3JldmVydF9mYWlsZWQnOyBtZXNzYWdlID0gJ1RoZSBjaGFuZ2UgY291bGQgbm90IGJlIHB1dCBiYWNrIGNvbXBsZXRlbHkuJyB9KSB9CiAgICAgICAgV3JpdGUtQ2hhbmdlICRmbl9lCiAgICAgICAgQ2xlYXItQ2hhbmdlQ3VycmVudCAkZm5fT3BJZAogICAgICAgIFJlbW92ZS1DaGFuZ2VSdW5uZXJGaWxlICRmbl9PcElkCiAgICAgICAgcmV0dXJuICdmaW5pc2hlZCcKICAgIH0gZmluYWxseSB7IFVubG9jay1DaGFuZ2UgJGZuX214IH0KfQojIFRoZSB3aG9sZSBydW46IGxvb2ssIGFuZCB3aGlsZSB0aGUgY2hhbmdlIGlzIGFybWVkIGFuZCBub3QgZHVlLCBsb29rIGFnYWluIGV2ZXJ5IDUgc2Vjb25kcyBvbiB0aGUgY29tcHV0ZXIncyBvd24gY2xvY2tzLiBBIGR1ZQojIGNoYW5nZSBpcyBwdXQgYmFjazsgdGhlIHRhc2sgaXMgdGhlbiByZW1vdmVkICh0aGUgbGFzdCB0aGluZywgc2luY2UgaXQgbWF5IGVuZCB0aGlzIHByb2Nlc3MpLgpmdW5jdGlvbiBJbnZva2UtQ2hhbmdlUnVubmVyKFtzdHJpbmddJGZuX09wSWQpIHsKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl93aGF0ID0gSW52b2tlLUNoYW5nZVN0ZXAgJGZuX09wSWQKICAgICAgICBpZiAoJGZuX3doYXQgLWVxICdmaW5pc2hlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLUNoYW5nZVRhc2sgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBpZiAoJGZuX3doYXQgLWVxICdkb25lJykgeyByZXR1cm4gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KfQoKCiMgQSBydWxlIGFzIGl0IGlzIG5vdywgc28gaXQgY2FuIGJlIHB1dCBiYWNrIChGVzFiLCBBRFItMDEwMSBzZWN0aW9uIDIuNCk6IHRoZSBydWxlLCBpdHMgZmlsdGVycywgYW5kICJ1bnN1cHBvcnRlZCIsIHRoZSByZWFzb25zIHRoaXMKIyByZXN0b3JlIGNvdWxkIG5vdCByZXByb2R1Y2UgaXQgZXhhY3RseS4gVGhlIHJ1bGUgaXMgcmVhZCBmcm9tIHRoZSBwZXJzaXN0ZW50IChsb2NhbCkgc3RvcmUuCmZ1bmN0aW9uIEdldC1TbmFwTGlzdCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gLEAoKSB9CiAgICByZXR1cm4gLEAoJGZuX3YgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkKfQpmdW5jdGlvbiBHZXQtU25hcEZpbHRlcigkZm5fZm91bmQpIHsKICAgICRmbl9saXN0ID0gQCgkZm5fZm91bmQpCiAgICBpZiAoJGZuX2xpc3QuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmbl9saXN0WzBdIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIEdldC1SdWxlU25hcHNob3QoJGZuX3J1bGUpIHsKICAgICRmbl9wb3J0ID0gR2V0LVNuYXBGaWx0ZXIgKEdldC1OZXRGaXJld2FsbFBvcnRGaWx0ZXIgLUFzc29jaWF0ZWROZXRGaXJld2FsbFJ1bGUgJGZuX3J1bGUpCiAgICAkZm5fYWRkciA9IEdldC1TbmFwRmlsdGVyIChHZXQtTmV0RmlyZXdhbGxBZGRyZXNzRmlsdGVyIC1Bc3NvY2lhdGVkTmV0RmlyZXdhbGxSdWxlICRmbl9ydWxlKQogICAgJGZuX2FwcCA9IEdldC1TbmFwRmlsdGVyIChHZXQtTmV0RmlyZXdhbGxBcHBsaWNhdGlvbkZpbHRlciAtQXNzb2NpYXRlZE5ldEZpcmV3YWxsUnVsZSAkZm5fcnVsZSkKICAgICRmbl9zdmMgPSBHZXQtU25hcEZpbHRlciAoR2V0LU5ldEZpcmV3YWxsU2VydmljZUZpbHRlciAtQXNzb2NpYXRlZE5ldEZpcmV3YWxsUnVsZSAkZm5fcnVsZSkKICAgICRmbl9pdHlwZSA9IEdldC1TbmFwRmlsdGVyIChHZXQtTmV0RmlyZXdhbGxJbnRlcmZhY2VUeXBlRmlsdGVyIC1Bc3NvY2lhdGVkTmV0RmlyZXdhbGxSdWxlICRmbl9ydWxlKQogICAgJGZuX2lmYyA9IEdldC1TbmFwRmlsdGVyIChHZXQtTmV0RmlyZXdhbGxJbnRlcmZhY2VGaWx0ZXIgLUFzc29jaWF0ZWROZXRGaXJld2FsbFJ1bGUgJGZuX3J1bGUpCiAgICAkZm5fc2VjID0gR2V0LVNuYXBGaWx0ZXIgKEdldC1OZXRGaXJld2FsbFNlY3VyaXR5RmlsdGVyIC1Bc3NvY2lhdGVkTmV0RmlyZXdhbGxSdWxlICRmbl9ydWxlKQogICAgJGZuX3doeSA9IEAoKQogICAgaWYgKCRudWxsIC1uZSAkZm5fc2VjKSB7CiAgICAgICAgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zZWMgJ0F1dGhlbnRpY2F0aW9uJykgLW5vdGluIEAoJycsICdOb3RSZXF1aXJlZCcpKSB7ICRmbl93aHkgKz0gJ2l0IG5lZWRzIElQc2VjIGF1dGhlbnRpY2F0aW9uJyB9CiAgICAgICAgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zZWMgJ0VuY3J5cHRpb24nKSAtbm90aW4gQCgnJywgJ05vdFJlcXVpcmVkJykpIHsgJGZuX3doeSArPSAnaXQgbmVlZHMgSVBzZWMgZW5jcnlwdGlvbicgfQogICAgICAgIGlmIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fc2VjICdPdmVycmlkZUJsb2NrUnVsZXMnKSAtZXEgJ1RydWUnKSB7ICRmbl93aHkgKz0gJ2l0IG92ZXJyaWRlcyBibG9jayBydWxlcycgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJ0xvY2FsVXNlcicsICdSZW1vdGVVc2VyJywgJ1JlbW90ZU1hY2hpbmUnKSkgewogICAgICAgICAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9zZWMgJGZuX2YKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtzdHJpbmddJGZuX3YgLW5vdGluIEAoJycsICdBbnknKSkgeyAkZm5fd2h5ICs9ICdpdCBpcyBsaW1pdGVkIHRvIHVzZXJzIG9yIGNvbXB1dGVycycgfQogICAgICAgIH0KICAgIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX2FwcCAtYW5kIFtzdHJpbmddKEdldC1Qcm9wICRmbl9hcHAgJ1BhY2thZ2UnKSAtbm90aW4gQCgnJywgJ0FueScpKSB7ICRmbl93aHkgKz0gJ2l0IGJlbG9uZ3MgdG8gYSBTdG9yZSBhcHAnIH0KICAgIGlmIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fcnVsZSAnT3duZXInKSAtbmUgJycpIHsgJGZuX3doeSArPSAnaXQgaGFzIGFuIG93bmVyJyB9CiAgICBpZiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX3J1bGUgJ0xvY2FsT25seU1hcHBpbmcnKSAtZXEgJ1RydWUnIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkZm5fcnVsZSAnTG9vc2VTb3VyY2VNYXBwaW5nJykgLWVxICdUcnVlJykgeyAkZm5fd2h5ICs9ICdpdCB1c2VzIHNvdXJjZSBtYXBwaW5nJyB9CiAgICBpZiAoKEdldC1TbmFwTGlzdCAoR2V0LVByb3AgJGZuX3J1bGUgJ1BsYXRmb3JtJykpLkNvdW50IC1ndCAwKSB7ICRmbl93aHkgKz0gJ2l0IGlzIGxpbWl0ZWQgdG8gYSBXaW5kb3dzIHZlcnNpb24nIH0KICAgICRmbl9wcm9nID0gJ0FueScKICAgIGlmICgkbnVsbCAtbmUgJGZuX2FwcCkgeyAkZm5fcHJvZyA9IFtzdHJpbmddJGZuX2FwcC5Qcm9ncmFtIH0KICAgICRmbl9ncm91cCA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9ydWxlLkdyb3VwKSB7ICRmbl9ncm91cCA9IFtzdHJpbmddJGZuX3J1bGUuR3JvdXAgfQogICAgJGZuX2Rlc2MgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fcnVsZS5EZXNjcmlwdGlvbikgeyAkZm5fZGVzYyA9IFtzdHJpbmddJGZuX3J1bGUuRGVzY3JpcHRpb24gfQogICAgJGZuX3NuYXAgPSBbb3JkZXJlZF1AewogICAgICAgIG5hbWUgICAgICAgICAgPSBbc3RyaW5nXSRmbl9ydWxlLk5hbWUKICAgICAgICBkaXNwbGF5TmFtZSAgID0gW3N0cmluZ10kZm5fcnVsZS5EaXNwbGF5TmFtZQogICAgICAgIGRlc2NyaXB0aW9uICAgPSAkZm5fZGVzYwogICAgICAgIGdyb3VwICAgICAgICAgPSAkZm5fZ3JvdXAKICAgICAgICBlbmFibGVkICAgICAgID0gKFtzdHJpbmddJGZuX3J1bGUuRW5hYmxlZCAtZXEgJ1RydWUnKQogICAgICAgIGRpcmVjdGlvbiAgICAgPSBbc3RyaW5nXSRmbl9ydWxlLkRpcmVjdGlvbgogICAgICAgIGFjdGlvbiAgICAgICAgPSBbc3RyaW5nXSRmbl9ydWxlLkFjdGlvbgogICAgICAgIHByb2ZpbGUgICAgICAgPSAoW3N0cmluZ10kZm5fcnVsZS5Qcm9maWxlKS5SZXBsYWNlKCcgJywgJycpCiAgICAgICAgZWRnZSAgICAgICAgICA9IFtzdHJpbmddJGZuX3J1bGUuRWRnZVRyYXZlcnNhbFBvbGljeQogICAgICAgIHByb3RvY29sICAgICAgPSAkKGlmICgkbnVsbCAtbmUgJGZuX3BvcnQpIHsgW3N0cmluZ10kZm5fcG9ydC5Qcm90b2NvbCB9IGVsc2UgeyAnQW55JyB9KQogICAgICAgIGxvY2FsUG9ydCAgICAgPSAkKGlmICgkbnVsbCAtbmUgJGZuX3BvcnQpIHsgR2V0LVNuYXBMaXN0ICRmbl9wb3J0LkxvY2FsUG9ydCB9IGVsc2UgeyBAKCdBbnknKSB9KQogICAgICAgIHJlbW90ZVBvcnQgICAgPSAkKGlmICgkbnVsbCAtbmUgJGZuX3BvcnQpIHsgR2V0LVNuYXBMaXN0ICRmbl9wb3J0LlJlbW90ZVBvcnQgfSBlbHNlIHsgQCgnQW55JykgfSkKICAgICAgICBpY21wVHlwZSAgICAgID0gJChpZiAoJG51bGwgLW5lICRmbl9wb3J0KSB7IEdldC1TbmFwTGlzdCAkZm5fcG9ydC5JY21wVHlwZSB9IGVsc2UgeyBAKCdBbnknKSB9KQogICAgICAgIGxvY2FsQWRkcmVzcyAgPSAkKGlmICgkbnVsbCAtbmUgJGZuX2FkZHIpIHsgR2V0LVNuYXBMaXN0ICRmbl9hZGRyLkxvY2FsQWRkcmVzcyB9IGVsc2UgeyBAKCdBbnknKSB9KQogICAgICAgIHJlbW90ZUFkZHJlc3MgPSAkKGlmICgkbnVsbCAtbmUgJGZuX2FkZHIpIHsgR2V0LVNuYXBMaXN0ICRmbl9hZGRyLlJlbW90ZUFkZHJlc3MgfSBlbHNlIHsgQCgnQW55JykgfSkKICAgICAgICBwcm9ncmFtICAgICAgID0gJGZuX3Byb2cKICAgICAgICBzZXJ2aWNlICAgICAgID0gJChpZiAoJG51bGwgLW5lICRmbl9zdmMpIHsgW3N0cmluZ10kZm5fc3ZjLlNlcnZpY2UgfSBlbHNlIHsgJ0FueScgfSkKICAgICAgICBpbnRlcmZhY2VUeXBlID0gJChpZiAoJG51bGwgLW5lICRmbl9pdHlwZSkgeyAoW3N0cmluZ10kZm5faXR5cGUuSW50ZXJmYWNlVHlwZSkuUmVwbGFjZSgnICcsICcnKSB9IGVsc2UgeyAnQW55JyB9KQogICAgICAgIGludGVyZmFjZUFsaWFzID0gJChpZiAoJG51bGwgLW5lICRmbl9pZmMpIHsgR2V0LVNuYXBMaXN0ICRmbl9pZmMuSW50ZXJmYWNlQWxpYXMgfSBlbHNlIHsgQCgnQW55JykgfSkKICAgIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBydWxlID0gJGZuX3NuYXA7IHVuc3VwcG9ydGVkID0gQCgkZm5fd2h5KSB9Cn0KCiMgVGhlIGZpZWxkcyBpbiB3aGljaCB0d28gc25hcHNob3RzIGRpZmZlciAoYSBzbmFwc2hvdCByZWFkIGZyb20gdGhlIGpvdXJuYWwgYWdhaW5zdCBvbmUgcmVhZCBub3cpOiBhbiBlbXB0eSBsaXN0IG1lYW5zIHRoZQojIHJ1bGUgaXMgYXMgaXQgd2FzLiBBIGxpc3QgaXMgY29tcGFyZWQgd2l0aG91dCByZWdhcmQgdG8gb3JkZXIgb3IgY2FzZS4KZnVuY3Rpb24gRm9ybWF0LVNuYXBWYWx1ZSgkZm5fdikgewogICAgaWYgKCRmbl92IC1pcyBbU3lzdGVtLkFycmF5XSkgeyByZXR1cm4gKChAKCRmbl92IHwgRm9yRWFjaC1PYmplY3QgeyAoW3N0cmluZ10kXykuVG9Mb3dlckludmFyaWFudCgpIH0pIHwgU29ydC1PYmplY3QpIC1qb2luICd8JykgfQogICAgaWYgKCRmbl92IC1pcyBbYm9vbF0pIHsgcmV0dXJuICRmbl92LlRvU3RyaW5nKCkuVG9Mb3dlckludmFyaWFudCgpIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KZnVuY3Rpb24gRm9ybWF0LVNuYXBQcm9maWxlKCRmbl92KSB7CiAgICByZXR1cm4gKChAKChbc3RyaW5nXSRmbl92KS5SZXBsYWNlKCcgJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKS5TcGxpdCgnLCcpKSB8IFNvcnQtT2JqZWN0KSAtam9pbiAnfCcpCn0KZnVuY3Rpb24gQ29tcGFyZS1SdWxlU25hcHNob3QoJGZuX2EsICRmbl9iKSB7CiAgICAkZm5fZGlmZiA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgnZGlzcGxheU5hbWUnLCAnZGVzY3JpcHRpb24nLCAnZW5hYmxlZCcsICdkaXJlY3Rpb24nLCAnYWN0aW9uJywgJ2VkZ2UnLCAncHJvdG9jb2wnLCAnbG9jYWxQb3J0JywgJ3JlbW90ZVBvcnQnLCAnaWNtcFR5cGUnLCAnbG9jYWxBZGRyZXNzJywgJ3JlbW90ZUFkZHJlc3MnLCAncHJvZ3JhbScsICdzZXJ2aWNlJywgJ2ludGVyZmFjZUFsaWFzJykpIHsKICAgICAgICBpZiAoKEZvcm1hdC1TbmFwVmFsdWUgKEdldC1GaWVsZCAkZm5fYSAkZm5fZikpIC1uZSAoRm9ybWF0LVNuYXBWYWx1ZSAoR2V0LUZpZWxkICRmbl9iICRmbl9mKSkpIHsgJGZuX2RpZmYgKz0gJGZuX2YgfQogICAgfQogICAgaWYgKChGb3JtYXQtU25hcFByb2ZpbGUgKEdldC1GaWVsZCAkZm5fYSAncHJvZmlsZScpKSAtbmUgKEZvcm1hdC1TbmFwUHJvZmlsZSAoR2V0LUZpZWxkICRmbl9iICdwcm9maWxlJykpKSB7ICRmbl9kaWZmICs9ICdwcm9maWxlJyB9CiAgICBpZiAoKEZvcm1hdC1TbmFwUHJvZmlsZSAoR2V0LUZpZWxkICRmbl9hICdpbnRlcmZhY2VUeXBlJykpIC1uZSAoRm9ybWF0LVNuYXBQcm9maWxlIChHZXQtRmllbGQgJGZuX2IgJ2ludGVyZmFjZVR5cGUnKSkpIHsgJGZuX2RpZmYgKz0gJ2ludGVyZmFjZVR5cGUnIH0KICAgIHJldHVybiBAKCRmbl9kaWZmKQp9CgojIFB1dHMgYSBydWxlIGJhY2sgYXMgYSBzbmFwc2hvdCBzYXlzOiBjaGFuZ2VkIGluIHBsYWNlIHdoZW4gdGhlIHJ1bGUgc3RpbGwgaGFzIGl0cyBOYW1lLCBtYWRlIGFnYWluIHdpdGggdGhhdCBOYW1lIHdoZW4gaXQgaXMgZ29uZS4KIyBQb3J0cyBhbmQgYW4gSUNNUCB0eXBlIGdvIGluIG9ubHkgd2hlcmUgdGhlIHByb3RvY29sIGFsbG93cyB0aGVtLCBzbyBhIHJ1bGUgdGhhdCB3YXMgIkFueSIgZ29lcyBiYWNrIHRvICJBbnkiLgpmdW5jdGlvbiBSZXN0b3JlLVJ1bGVTbmFwc2hvdCgkZm5fcykgewogICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9zLm5hbWUKICAgICRmbl9oYXZlID0gQChHZXQtTmV0RmlyZXdhbGxSdWxlIC1Qb2xpY3lTdG9yZSBQZXJzaXN0ZW50U3RvcmUgLU5hbWUgJGZuX25hbWUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLk5hbWUgLWllcSAkZm5fbmFtZSB9KQogICAgJGZuX3NldCA9IEB7fQogICAgJGZuX3NldFsnRGVzY3JpcHRpb24nXSA9IFtzdHJpbmddJGZuX3MuZGVzY3JpcHRpb24KICAgICRmbl9zZXRbJ0VuYWJsZWQnXSA9ICQoaWYgKFtib29sXSRmbl9zLmVuYWJsZWQpIHsgJ1RydWUnIH0gZWxzZSB7ICdGYWxzZScgfSkKICAgICRmbl9zZXRbJ0RpcmVjdGlvbiddID0gW3N0cmluZ10kZm5fcy5kaXJlY3Rpb24KICAgICRmbl9zZXRbJ0FjdGlvbiddID0gW3N0cmluZ10kZm5fcy5hY3Rpb24KICAgICRmbl9zZXRbJ1Byb2ZpbGUnXSA9IChbc3RyaW5nXSRmbl9zLnByb2ZpbGUpLlNwbGl0KCcsJykKICAgICRmbl9zZXRbJ0VkZ2VUcmF2ZXJzYWxQb2xpY3knXSA9IFtzdHJpbmddJGZuX3MuZWRnZQogICAgJGZuX3NldFsnUHJvdG9jb2wnXSA9IFtzdHJpbmddJGZuX3MucHJvdG9jb2wKICAgICRmbl9wcm90byA9IChbc3RyaW5nXSRmbl9zLnByb3RvY29sKS5Ub1VwcGVySW52YXJpYW50KCkKICAgIGlmICgkZm5fcHJvdG8gLWVxICdUQ1AnIC1vciAkZm5fcHJvdG8gLWVxICdVRFAnKSB7CiAgICAgICAgJGZuX3NldFsnTG9jYWxQb3J0J10gPSBAKCRmbl9zLmxvY2FsUG9ydCB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXyB9KQogICAgICAgICRmbl9zZXRbJ1JlbW90ZVBvcnQnXSA9IEAoJGZuX3MucmVtb3RlUG9ydCB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXyB9KQogICAgfSBlbHNlaWYgKCRmbl9oYXZlLkNvdW50IC1ndCAwKSB7CiAgICAgICAgJGZuX3NldFsnTG9jYWxQb3J0J10gPSAnQW55JwogICAgICAgICRmbl9zZXRbJ1JlbW90ZVBvcnQnXSA9ICdBbnknCiAgICB9CiAgICBpZiAoJGZuX3Byb3RvIC1lcSAnSUNNUFY0JyAtb3IgJGZuX3Byb3RvIC1lcSAnSUNNUFY2JykgewogICAgICAgICRmbl9zZXRbJ0ljbXBUeXBlJ10gPSBAKCRmbl9zLmljbXBUeXBlIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfIH0pCiAgICB9IGVsc2VpZiAoJGZuX2hhdmUuQ291bnQgLWd0IDApIHsKICAgICAgICAkZm5fc2V0WydJY21wVHlwZSddID0gJ0FueScKICAgIH0KICAgICRmbl9zZXRbJ0xvY2FsQWRkcmVzcyddID0gQCgkZm5fcy5sb2NhbEFkZHJlc3MgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkKICAgICRmbl9zZXRbJ1JlbW90ZUFkZHJlc3MnXSA9IEAoJGZuX3MucmVtb3RlQWRkcmVzcyB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXyB9KQogICAgJGZuX3NldFsnUHJvZ3JhbSddID0gW3N0cmluZ10kZm5fcy5wcm9ncmFtCiAgICAkZm5fc2V0WydTZXJ2aWNlJ10gPSBbc3RyaW5nXSRmbl9zLnNlcnZpY2UKICAgICRmbl9zZXRbJ0ludGVyZmFjZVR5cGUnXSA9IChbc3RyaW5nXSRmbl9zLmludGVyZmFjZVR5cGUpLlNwbGl0KCcsJykKICAgICRmbl9hbGlhcyA9IEAoJGZuX3MuaW50ZXJmYWNlQWxpYXMgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkKICAgIGlmICgkZm5fYWxpYXMuQ291bnQgLWd0IDAgLWFuZCAkZm5fYWxpYXNbMF0gLWluZSAnQW55JykgeyAkZm5fc2V0WydJbnRlcmZhY2VBbGlhcyddID0gJGZuX2FsaWFzIH0KICAgIGlmICgkZm5faGF2ZS5Db3VudCAtZ3QgMCkgewogICAgICAgIFNldC1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAkZm5fbmFtZSAtTmV3RGlzcGxheU5hbWUgKFtzdHJpbmddJGZuX3MuZGlzcGxheU5hbWUpIEBmbl9zZXQKICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmICgoW3N0cmluZ10kZm5fcy5ncm91cCkgLW5lICcnKSB7ICRmbl9zZXRbJ0dyb3VwJ10gPSBbc3RyaW5nXSRmbl9zLmdyb3VwIH0KICAgIE5ldy1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAkZm5fbmFtZSAtRGlzcGxheU5hbWUgKFtzdHJpbmddJGZuX3MuZGlzcGxheU5hbWUpIEBmbl9zZXQgfCBPdXQtTnVsbAp9CgojIFRoZSBydW5uZXIncyB0d28gZnVuY3Rpb25zIChob3N0cnVuIGNoYW5nZS50eHQpOiB0aGUgcmVzdG9yZSByZWFkcyBldmVyeSBydWxlIGJhY2sgYW5kIHNheXMgd2hhdCBkaWZmZXJzLCBhbmQgdGhlIGRyeSBydW4gcHJvdmVzIHRoZQojIGZpcmV3YWxsIGNhbiBiZSByZWFkIGJ5IHRoZSB0YXNrIHVuZGVyIFNZU1RFTSBhbmQgdGhhdCBub3RoaW5nIGl0IG5lZWRzIGlzIG1pc3NpbmcuCmZ1bmN0aW9uIFJlc3RvcmUtQ2hhbmdlU3RhdGUoJEUpIHsKICAgICRmbl9lcnJvcnMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJEUucmV2ZXJ0LnNhdmVkLnJ1bGVzKSkgewogICAgICAgIHRyeSB7CiAgICAgICAgICAgIFJlc3RvcmUtUnVsZVNuYXBzaG90ICRmbl9zCiAgICAgICAgICAgICRmbl9ub3cgPSBAKEdldC1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAoW3N0cmluZ10kZm5fcy5uYW1lKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uTmFtZSAtaWVxIFtzdHJpbmddJGZuX3MubmFtZSB9KQogICAgICAgICAgICBpZiAoJGZuX25vdy5Db3VudCAtbmUgMSkgewogICAgICAgICAgICAgICAgJGZuX2Vycm9ycyArPSAoJ3J1bGUgJyArIFtzdHJpbmddJGZuX3MubmFtZSArICcgaXMgbm90IHRoZXJlIGFmdGVyIHRoZSByZXN0b3JlJykKICAgICAgICAgICAgfSBlbHNlIHsKICAgICAgICAgICAgICAgICRmbl9kaWZmID0gQChDb21wYXJlLVJ1bGVTbmFwc2hvdCAkZm5fcyAoKEdldC1SdWxlU25hcHNob3QgJGZuX25vd1swXSkucnVsZSkpCiAgICAgICAgICAgICAgICBpZiAoJGZuX2RpZmYuQ291bnQgLWd0IDApIHsgJGZuX2Vycm9ycyArPSAoJ3J1bGUgJyArIFtzdHJpbmddJGZuX3MubmFtZSArICcgZGlmZmVycyBpbiAnICsgKCRmbl9kaWZmIC1qb2luICcsJykpIH0KICAgICAgICAgICAgfQogICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAkZm5fZXJyb3JzICs9ICgncnVsZSAnICsgW3N0cmluZ10kZm5fcy5uYW1lICsgJzogJyArICRfLkV4Y2VwdGlvbi5NZXNzYWdlKQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgb2sgPSAoJGZuX2Vycm9ycy5Db3VudCAtZXEgMCk7IGVycm9ycyA9IEAoJGZuX2Vycm9ycykgfQp9CmZ1bmN0aW9uIFRlc3QtQ2hhbmdlUHJvYmUoJEUpIHsKICAgIHRyeSB7CiAgICAgICAgaWYgKEAoJEUucmV2ZXJ0LnNhdmVkLnJ1bGVzKS5Db3VudCAtZXEgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdNcHNTdmMnLCAnQkZFJykpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAoR2V0LVNlcnZpY2UgLU5hbWUgJGZuX24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICAkbnVsbCA9IEdldC1OZXRGaXJld2FsbFJ1bGUgLVBvbGljeVN0b3JlIFBlcnNpc3RlbnRTdG9yZSAtTmFtZSAnRWFzeVJNTS1wcm9iZS1ub25lJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICRudWxsID0gR2V0LU5ldEZpcmV3YWxsUHJvZmlsZSAtUG9saWN5U3RvcmUgUGVyc2lzdGVudFN0b3JlCiAgICAgICAgcmV0dXJuICR0cnVlCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9Cn0KCgojIFRoZSB0YXNrJ3MgY29tbWFuZCBzZXRzICRDaGFuZ2VPcElkIGJlZm9yZSB0aGlzIGZpbGUgcnVucy4KSW52b2tlLUNoYW5nZVJ1bm5lciAkQ2hhbmdlT3BJZAo='))
$ChangeRunSha = '1e37c9563faa4ef56b8cb287928206ea7fd2dd011aa32d2c101989e5740f8039'

try {
    $name = [string]$p.displayName
    $found = Find-WriteRule $p
    Assert-ForeignWritable $found
    Assert-NotGuardRule $found

    $splat = @{}
    $newName = $name
    if ($null -ne $p.PSObject.Properties['newDisplayName']) {
        $newName = [string]$p.newDisplayName
        if ($newName -ne [string]$found.DisplayName) {
            $clash = @(Get-NetFirewallRule -DisplayName $newName -ErrorAction SilentlyContinue)
            if ($clash.Count -gt 0) { Stop-With 'already_exists' 'A firewall rule with the new name already exists.' }
            $splat['NewDisplayName'] = $newName
        }
    }
    if ($null -ne $p.PSObject.Properties['direction']) { $splat['Direction'] = [string]$p.direction }
    if ($null -ne $p.PSObject.Properties['action']) { $splat['Action'] = [string]$p.action }
    if ($null -ne $p.PSObject.Properties['enabled']) { $splat['Enabled'] = $(if ([bool]$p.enabled) { 'True' } else { 'False' }) }
    Add-RuleFields $splat $p
    if ($splat.Count -eq 0) { Stop-With 'nothing_to_change' 'The request changes nothing.' }

    Assert-NoAgentCut $found $splat
    $allowCut = ($null -ne $p.PSObject.Properties['allowSessionCut'] -and [bool]$p.allowSessionCut)
    if ($splat.ContainsKey('Enabled') -and [string]$splat['Enabled'] -eq 'False') { Assert-NoOpenSession $found $allowCut }
    $narrows = $false
    foreach ($key in @($splat.Keys)) { if ($key -ne 'Description' -and $key -ne 'NewDisplayName') { $narrows = $true } }
    if ($narrows) { Assert-NoOutboundAllowLoss $found }

    $change = Open-ForeignChange $found 'foreign_update' ([string]$p.opId) (Get-ForeignWindow $p) @(Get-Prop $p '_clean')
    try {
        Set-NetFirewallRule -InputObject $found @splat
    } catch {
        Stop-ForeignFailed ([string]$p.opId) $_.Exception.Message
    }
    $data = [ordered]@{ summary = 'Firewall rule changed. It goes back by itself unless you keep it.'; name = $newName; ruleId = [string]$found.Name; change = $change }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
