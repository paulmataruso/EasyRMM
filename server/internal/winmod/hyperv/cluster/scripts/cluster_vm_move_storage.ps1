Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
[System.AppDomain]::CurrentDomain.SetData('EasyRMM.HvStarted', $false)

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
    if (-not $fn_ok) {
        $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message }
        # Nothing has been started: no journal entry was about to be written, so the server need not wait for one.
        if ([System.AppDomain]::CurrentDomain.GetData('EasyRMM.HvStarted') -ne $true) { $fn_r.error.notStarted = $true }
    }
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
# Said before every write of the journal, so that a write that fails half-way counts as "may have started". A value of the application
# domain, as the lib's variables are renamed and a body's scope is not shared.
function Set-HvStarted { [System.AppDomain]::CurrentDomain.SetData('EasyRMM.HvStarted', $true) }
# Writes the entry: revision plus one, the boot time and the time of the write, flushed. The caller holds the journal mutex.
function Write-OpEntry($fn_E) {
    Set-HvStarted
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
        # An entry that is there already counts too: something was started under this ID.
        Set-HvStarted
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
            # A share's folder: a link is left alone, and a delete that is not recursive takes only an empty folder.
            try { if (([int][System.IO.File]::GetAttributes($fn_dir) -band [int][System.IO.FileAttributes]::ReparsePoint) -eq 0) { [System.IO.Directory]::Delete($fn_dir, $false) } } catch { $null = $_ }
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

# W3-8b: what the cluster package's scripts share (ADR-0115 section 7).

# ==== cluster (W3-8b): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument. The
# FailoverClusters cmdlets are used as Microsoft documents them; what was not seen on a real cluster is listed in ADR-0115 (W3-8b) for S12.
# This node's name, as the cluster names its nodes (a seam: the harness models two nodes on one computer).
function Get-ClNodeName { return [string][System.Environment]::MachineName }
function Test-ClSameNode([string]$fn_A, [string]$fn_B) { return ($fn_A -ne '' -and $fn_A.Equals($fn_B, [StringComparison]::OrdinalIgnoreCase)) }
# A virtual machine's clustered role by its group ID, or $null. The list is read whole and compared, so a role is never found by a name.
function Get-ClRole([string]$fn_GroupId) {
    $fn_want = ConvertTo-PlainGuid $fn_GroupId
    if ($fn_want -eq '') { return $null }
    foreach ($fn_g in @(Get-ClusterGroup -ErrorAction Stop)) {
        if ((ConvertTo-PlainGuid ([string]$fn_g.Id)) -eq $fn_want -and [string]$fn_g.GroupType -eq 'VirtualMachine') { return $fn_g }
    }
    return $null
}
# The ID of the virtual machine a role holds (its Virtual Machine resource's VmID), or ''.
function Get-ClRoleVmId($fn_Group) {
    foreach ($fn_r in @(Get-ClusterResource -InputObject $fn_Group -ErrorAction Stop | Where-Object { [string]$_.ResourceType -eq 'Virtual Machine' })) {
        try { return (ConvertTo-PlainGuid ([string](Get-ClusterParameter -InputObject $fn_r -Name VmID -ErrorAction Stop).Value)) } catch { return '' }
    }
    return ''
}
function Get-ClOwner($fn_Group) { return [string]$fn_Group.OwnerNode.Name }
function Get-ClState($fn_Group) { return (ConvertTo-EnumText $fn_Group.State) }
# Where a role is and in what state, or $null when the cluster does not list it: {owner, state, name}.
function Get-ClWhere([string]$fn_GroupId) {
    $fn_g = Get-ClRole $fn_GroupId
    if ($null -eq $fn_g) { return $null }
    return [pscustomobject]@{ owner = (Get-ClOwner $fn_g); state = (Get-ClState $fn_g); name = [string]$fn_g.Name }
}
# Whether a Cluster-Aware Updating run is in progress: $true, $false, or $null when this node cannot say. No answer is never "no".
function Get-ClCauRunning([string]$fn_ClusterName) {
    try {
        # As SYSTEM it warns that the other node refused its query: the warnings must never reach the script's output (P2).
        $fn_run = Get-CauRun -ClusterName $fn_ClusterName -ErrorAction Stop -WarningAction SilentlyContinue 3>$null
        if ($null -eq $fn_run -or [string]$fn_run -match 'RunNotInProgress|NotRunning') { return $false }
        if ($null -ne (Get-Prop $fn_run 'RunId')) { return $true }
    } catch { return $null }
    return $null
}
# Whether any node is being drained now. An updating run drains a node before it restarts it, and as SYSTEM a node cannot see a run that only
# another node coordinates (P2), so the drain is what shows one. A cluster that does not answer is an error, never "no".
function Test-ClDraining {
    return (@(Get-ClusterNode -ErrorAction Stop | Where-Object { (ConvertTo-EnumText (Get-Prop $_ 'DrainStatus')) -eq 'in_progress' }).Count -gt 0)
}
# ==== end of the shared block ====

# The failover cluster must be readable from this node before anything is asked of it.
function Assert-ClReady {
    $fn_svc = Get-Service -Name ClusSvc -ErrorAction SilentlyContinue
    if ($null -eq $fn_svc -or [string]$fn_svc.Status -ne 'Running') { Stop-With 'cluster_unavailable' 'The Cluster service of this computer is not running, so nothing is asked of the cluster from here.' }
    if (-not (Get-Module -ListAvailable -Name FailoverClusters)) { Stop-With 'cluster_unavailable' 'This node has no failover cluster PowerShell module. Add the Windows feature Failover Cluster Module for Windows PowerShell.' }
}
# No move is made while Cluster-Aware Updating drains and restarts nodes, or while this node cannot say whether it does.
function Assert-ClNoCau {
    if (Test-ClDraining) { Stop-With 'node_draining' 'A node of this cluster is being drained, by an updating run or a maintenance pause. Wait until the drain has finished.' }
    $fn_running = Get-ClCauRunning ([string](Get-Cluster -ErrorAction Stop).Name)
    if ($fn_running -eq $true) { Stop-With 'cau_running' 'A Cluster-Aware Updating run is in progress on this cluster. Wait until it has finished.' }
    if ($null -eq $fn_running) { Stop-With 'cau_unknown' 'This node cannot say whether a Cluster-Aware Updating run is in progress, so nothing is moved. Check Cluster-Aware Updating on the cluster.' }
}
# The role the request names, holding the virtual machine it names.
function Get-ClTargetRole([string]$fn_GroupId, [string]$fn_VmId) {
    $fn_g = Get-ClRole $fn_GroupId
    if ($null -eq $fn_g) { Stop-With 'role_not_here' 'The cluster has no virtual machine role with that ID. Read the cluster again.' }
    if ((Get-ClRoleVmId $fn_g) -ne (ConvertTo-PlainGuid $fn_VmId)) { Stop-With 'role_not_here' 'That role does not hold this virtual machine. Read the cluster again.' }
    return $fn_g
}
function Assert-ClOwnedHere($fn_Group) {
    if (-not (Test-ClSameNode (Get-ClOwner $fn_Group) (Get-ClNodeName))) { Stop-With 'role_not_here' 'Another node of the cluster owns this virtual machine now. Read the cluster again and start from that node.' }
}
function Assert-ClNodeUp([string]$fn_Node) {
    $fn_found = @(Get-ClusterNode -ErrorAction Stop | Where-Object { Test-ClSameNode ([string]$_.Name) $fn_Node })
    if ($fn_found.Count -ne 1 -or (ConvertTo-EnumText $fn_found[0].State) -ne 'up') { Stop-With 'node_not_up' 'The other node is down or paused, so nothing is moved to it.' }
}
# Each connected adapter must meet, on the other node, a switch of its own switch's name: the receive recorded the names it found there.
function Assert-ClSwitches($fn_Vm, $fn_Names) {
    foreach ($fn_a in @(Hyper-V\Get-VMNetworkAdapter -VM $fn_Vm)) {
        $fn_want = Get-Text $fn_a 'SwitchName'
        if ($fn_want -eq '') { continue }
        if (@($fn_Names | Where-Object { ([string]$_).Equals($fn_want, [StringComparison]::Ordinal) }).Count -eq 0) {
            Stop-With 'switch_missing' ('The other node has no virtual switch named "' + $fn_want + '" for the adapter "' + [string]$fn_a.Name + '". Create one there, or connect the adapter to a switch both nodes have.')
        }
    }
}
# A role that was stopped whole (its configuration resource is offline) is registered on no node, so Hyper-V lists no virtual machine for it and
# none of the checks of a move can be made (P2). A virtual machine that was only turned off keeps that resource online and is listed.
function Assert-ClListed($fn_Group) {
    if ((Get-ClState $fn_Group) -ne 'offline') { return }
    $fn_config = @(Get-ClusterResource -InputObject $fn_Group -ErrorAction Stop | Where-Object { [string]$_.ResourceType -eq 'Virtual Machine Configuration' })
    if (@($fn_config | Where-Object { (ConvertTo-EnumText $_.State) -ne 'online' }).Count -gt 0) {
        Stop-With 'role_stopped' 'The role is stopped as a whole, so Hyper-V does not list this virtual machine on any node and it cannot be checked. Start it from the Cluster section and move it while it runs, or move it with Failover Cluster Manager.'
    }
}
# The organization refuses unencrypted traffic: a live migration is encrypted only when this node sends memory over SMB and requires SMB
# encryption, and both nodes are asked (P2). A quick migration writes the memory to cluster storage, which is not shown to be encrypted.
function Assert-ClEncrypted([string]$fn_Type) {
    if ((Get-Prop $p '_requireEncryption') -ne $true) { return }
    $fn_refused = 'This organization refuses unencrypted migration traffic. A clustered virtual machine moves only by live migration, and only when both nodes send memory over SMB and require SMB encryption (their Migration cards).'
    if ($fn_Type -ne 'live') { Stop-With 'unencrypted_migration_refused' $fn_refused }
    $fn_opt = ConvertTo-EnumText (Hyper-V\Get-VMHost).VirtualMachineMigrationPerformanceOption
    if ($fn_opt -ne 'smb' -or (Get-SmbServerConfiguration).EncryptData -ne $true) { Stop-With 'unencrypted_migration_refused' $fn_refused }
}

# ==== planned virtual machines (WP-T): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
function ConvertTo-TxCimText($fn_Instance) {
    $fn_ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $fn_bytes = $fn_ser.Serialize($fn_Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($fn_bytes)
}
function Get-TxService {
    return @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemManagementService)[0]
}
# The system of a class (Msvm_ComputerSystem, or Msvm_PlannedComputerSystem for a planned VM) whose name is this ID, or $null.
function Get-TxSystem([string]$fn_Id, [string]$fn_Class) {
    $fn_want = $fn_Id.ToLowerInvariant()
    foreach ($fn_s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName $fn_Class)) {
        if (([string]$fn_s.Name).ToLowerInvariant() -eq $fn_want) { return $fn_s }
    }
    return $null
}
function Get-TxJobId($fn_Result) {
    $fn_job = Get-Prop $fn_Result 'Job'
    if ($null -eq $fn_job) { return '' }
    return [string](Get-Prop $fn_job 'InstanceID')
}
# The errors a failed or warned job lists (GetErrorEx): {code, message, source}. code is Hyper-V's own message number.
function Get-TxJobItems($fn_Job) {
    $fn_items = @()
    try {
        $fn_e = Invoke-CimMethod -InputObject $fn_Job -MethodName GetErrorEx -ErrorAction Stop
        foreach ($fn_t in @($fn_e.Errors)) {
            $fn_x = [xml]([string]$fn_t)
            $fn_code = 0
            $fn_msg = ''
            $fn_src = ''
            foreach ($fn_pr in @($fn_x.INSTANCE.PROPERTY)) {
                $fn_v = ''
                if ($null -ne $fn_pr.PSObject.Properties['VALUE']) { $fn_v = [string]$fn_pr.VALUE }
                $fn_n = [string]$fn_pr.NAME
                if ($fn_n -eq 'MessageID') { $fn_m = 0; if ([int]::TryParse($fn_v, [ref]$fn_m)) { $fn_code = $fn_m } }
                elseif ($fn_n -eq 'Message') { $fn_msg = $fn_v }
                elseif ($fn_n -eq 'ErrorSource') { $fn_src = $fn_v }
            }
            $fn_items += [pscustomobject][ordered]@{ code = $fn_code; message = $fn_msg; source = $fn_src }
        }
    } catch { $null = $_ }
    return @($fn_items)
}
# Waits at most $fn_Seconds for a job that a CIM method started, read by its ID. It only watches: nothing here cancels a job.
# {done, state, errorCode, text, items}: done is false when the job is still going or can no longer be found.
function Wait-TxJob([string]$fn_JobId, [int]$fn_Seconds) {
    $fn_until = [datetime]::UtcNow.AddSeconds($fn_Seconds)
    while ($true) {
        $fn_j = Get-JobById $fn_JobId
        if ($null -eq $fn_j) { return [pscustomobject]@{ done = $false; state = 0; errorCode = 0; text = ''; items = @() } }
        $fn_state = [int]$fn_j.JobState
        if (-not (Test-JobActive $fn_state)) {
            $fn_items = @()
            if ($fn_state -ne 7) { $fn_items = @(Get-TxJobItems $fn_j) }
            return [pscustomobject]@{ done = $true; state = $fn_state; errorCode = [int]$fn_j.ErrorCode; text = [string]$fn_j.ErrorDescription; items = $fn_items }
        }
        if ([datetime]::UtcNow -ge $fn_until) { return [pscustomobject]@{ done = $false; state = $fn_state; errorCode = 0; text = ''; items = @() } }
        Start-Sleep -Milliseconds 500
    }
}
# The answer of a CIM method that must finish within $fn_Seconds: 0 or a job that ended well is $null; anything else is the wait's result.
function Complete-TxCall($fn_Result, [int]$fn_Seconds) {
    $fn_rv = [int]$fn_Result.ReturnValue
    if ($fn_rv -eq 0) { return $null }
    if ($fn_rv -ne 4096) { Stop-ForCimCode $fn_rv }
    $fn_w = Wait-TxJob (Get-TxJobId $fn_Result) $fn_Seconds
    if ($fn_w.done -and $fn_w.state -eq 7) { return $null }
    return $fn_w
}
function Get-TxSettings($fn_Planned) {
    foreach ($fn_s in @(Get-CimAssociatedInstance -InputObject $fn_Planned -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)) { return $fn_s }
    return $null
}
function Get-TxParts($fn_Settings, [string]$fn_Class) {
    return @(Get-CimAssociatedInstance -InputObject $fn_Settings -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName $fn_Class)
}
# Changes one resource setting of a planned VM (a disk's file, an adapter's switch) and waits for Hyper-V to finish.
function Set-TxResource($fn_Instance) {
    $fn_r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-TxCimText $fn_Instance) } -ErrorAction Stop
    $fn_w = Complete-TxCall $fn_r 60
    if ($null -ne $fn_w) { Stop-With 'command_failed' 'Hyper-V could not change the planned virtual machine.' }
}
# Destroys a planned VM by its ID: only a Msvm_PlannedComputerSystem is ever looked at, never a registered VM. True when it is gone.
function Remove-TxPlanned([string]$fn_Id) {
    $fn_sys = Get-TxSystem $fn_Id 'Msvm_PlannedComputerSystem'
    if ($null -eq $fn_sys) { return $true }
    $fn_r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName DestroySystem -Arguments @{ AffectedSystem = $fn_sys } -ErrorAction Stop
    $fn_w = Complete-TxCall $fn_r 60
    return ($null -eq $fn_w)
}
function Test-TxInside([string]$fn_Path, [string]$fn_Root) {
    if ([string]::IsNullOrEmpty($fn_Path) -or [string]::IsNullOrEmpty($fn_Root)) { return $false }
    $fn_full = ''
    $fn_base = ''
    try {
        $fn_full = [System.IO.Path]::GetFullPath($fn_Path)
        $fn_base = [System.IO.Path]::GetFullPath($fn_Root).TrimEnd('\') + '\'
    } catch { return $false }
    return $fn_full.StartsWith($fn_base, [StringComparison]::OrdinalIgnoreCase)
}
# Why a folder on a cluster shared volume cannot be used ('' when it can). Every such volume is a mount point, so Get-PathReason refuses
# its paths: these are the same rules for what is below the volume's own folder, which Test-CsvPath (cluster package) has named.
function Get-CsvPathReason([string]$fn_Path, [string]$fn_Volume) {
    $fn_root = $fn_Volume.TrimEnd('\')
    if (-not (Test-TxInside $fn_root (Join-Path ([System.IO.Path]::GetPathRoot([Environment]::SystemDirectory)) 'ClusterStorage'))) { return 'That is not a cluster shared volume.' }
    if (-not (Test-TxInside $fn_Path $fn_root)) { return 'Pick a folder below the cluster shared volume, not the volume itself.' }
    if ($fn_Path.IndexOfAny([char[]]@('[', ']', '`', '*', '?', '"', '<', '>', '|')) -ge 0 -or $fn_Path.IndexOf(':', 2) -ge 0) { return 'The path has a character that is not allowed.' }
    $fn_full = [System.IO.Path]::GetFullPath($fn_Path).TrimEnd('\')
    $fn_walk = $fn_root
    foreach ($fn_seg in $fn_full.Substring($fn_root.Length).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries)) {
        if ($fn_seg -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
        if ($fn_seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'This folder holds a file that is still being written, and is not used.' }
        if ($fn_seg -match '^(EasyRMM|EasyPatch)') { return 'An EasyRMM folder is not used for virtual machines.' }
        $fn_walk = Join-Path $fn_walk $fn_seg
        $fn_item = Get-Item -LiteralPath $fn_walk -Force -ErrorAction SilentlyContinue
        if ($null -ne $fn_item -and ([int]$fn_item.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return 'The path goes through a link (a reparse point), which is not allowed.' }
    }
    return ''
}
# What a planned VM attaches: {setting, kind, path}. kind is disk (a virtual hard disk), passthrough (a physical disk) or removable (a DVD or floppy image).
function Get-TxDisks($fn_Settings) {
    $fn_rows = @()
    foreach ($fn_d in @(Get-TxParts $fn_Settings 'Msvm_StorageAllocationSettingData')) {
        $fn_sub = [string]$fn_d.ResourceSubType
        $fn_path = ''
        $fn_hr = @($fn_d.HostResource)
        if ($fn_hr.Count -gt 0 -and $null -ne $fn_hr[0]) { $fn_path = [string]$fn_hr[0] }
        $fn_kind = 'removable'
        if ($fn_sub.IndexOf('Virtual Hard Disk', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $fn_kind = 'disk' }
        elseif ($fn_sub.IndexOf('Physical Disk', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $fn_kind = 'passthrough' }
        $fn_rows += [pscustomobject]@{ setting = $fn_d; kind = $fn_kind; path = $fn_path }
    }
    return @($fn_rows)
}
# A disk file an export made: in the folder's "Virtual Hard Disks", or the one file of that name anywhere under the folder.
function Find-TxDiskFile([string]$fn_Root, [string]$fn_Name) {
    if ([string]::IsNullOrEmpty($fn_Name)) { return '' }
    $fn_direct = Join-Path (Join-Path $fn_Root 'Virtual Hard Disks') $fn_Name
    if (Test-Path -LiteralPath $fn_direct -PathType Leaf) { return $fn_direct }
    $fn_found = @(Get-ChildItem -LiteralPath $fn_Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name.Equals($fn_Name, [StringComparison]::OrdinalIgnoreCase) })
    if ($fn_found.Count -eq 1) { return [string]$fn_found[0].FullName }
    return ''
}
# Another VM, checkpoint or disk chain that uses the file ('in_use'), not counting the planned VM itself; '' when none does.
function Get-TxOtherUse($fn_Fu, [string]$fn_Path, [string]$fn_PlannedId) {
    $fn_c = $fn_Path.TrimEnd('\').ToLowerInvariant()
    foreach ($fn_key in @($fn_Fu.Roots.Keys)) {
        $fn_r = $fn_Fu.Roots[$fn_key]
        if ([string]$fn_r.kind -eq 'planned' -and [string]$fn_r.owner -eq $fn_PlannedId) { continue }
        if ($fn_key -eq $fn_c) { return 'in_use' }
    }
    if ($fn_Fu.Disk.Files.ContainsKey($fn_c)) { return 'in_use' }
    return ''
}
# Where each file the planned VM names really is. An export keeps the disks' old, absolute paths in its configuration, so a disk is
# taken from the import folder (the copy the export made), never from where the old VM kept it. Every disk must end up inside the
# folder, be a virtual hard disk file, pass the path rules and be no other VM's. A DVD or floppy image outside the folder is ejected.
# Returns rows {kind, name, path, state}; state is ok, repointed, ejected, missing, outside, in_use, not_a_disk or passthrough.
# $fn_Apply writes the repoints and ejects (ModifyResourceSettings on the planned VM); nothing else changes.
function Resolve-TxDisks($fn_Settings, [string]$fn_Root, $fn_Fu, [string]$fn_PlannedId, [bool]$fn_Apply) {
    $fn_out = @()
    foreach ($fn_d in @(Get-TxDisks $fn_Settings)) {
        $fn_name = ''
        if ($fn_d.path -ne '') { $fn_name = [System.IO.Path]::GetFileName($fn_d.path) }
        $fn_state = 'ok'
        $fn_want = $fn_d.path
        if ($fn_d.kind -eq 'passthrough') {
            $fn_state = 'passthrough'
        } elseif ($fn_d.kind -eq 'removable') {
            if ($fn_d.path -ne '' -and -not ((Test-TxInside $fn_d.path $fn_Root) -and (Test-Path -LiteralPath $fn_d.path -PathType Leaf))) {
                $fn_state = 'ejected'
                if ($fn_Apply) { $fn_d.setting.HostResource = @(); Set-TxResource $fn_d.setting }
            }
        } else {
            $fn_want = ''
            if ($fn_d.path -ne '' -and (Test-TxInside $fn_d.path $fn_Root) -and (Test-Path -LiteralPath $fn_d.path -PathType Leaf)) { $fn_want = $fn_d.path } else { $fn_want = Find-TxDiskFile $fn_Root $fn_name }
            if ($fn_want -eq '') {
                $fn_state = 'outside'
                if ($fn_d.path -ne '' -and (Test-TxInside $fn_d.path $fn_Root)) { $fn_state = 'missing' }
            } elseif ([System.IO.Path]::GetExtension($fn_want).ToLowerInvariant() -notmatch '^\.(vhd|vhdx|avhd|avhdx)$') {
                $fn_state = 'not_a_disk'
            } elseif ((Get-PathReason $fn_want) -ne '') {
                $fn_state = 'outside'
            } elseif ((Get-TxOtherUse $fn_Fu $fn_want $fn_PlannedId) -ne '') {
                $fn_state = 'in_use'
            } elseif (-not $fn_want.Equals($fn_d.path, [StringComparison]::OrdinalIgnoreCase)) {
                $fn_state = 'repointed'
                if ($fn_Apply) { $fn_d.setting.HostResource = @($fn_want); Set-TxResource $fn_d.setting }
            }
        }
        $fn_out += [pscustomobject][ordered]@{ kind = $fn_d.kind; name = $fn_name; path = $fn_want; state = $fn_state }
    }
    return @($fn_out)
}
# The adapters of a planned VM: {setting, name, switchId}; switchId is the GUID of the switch the adapter was connected to, or ''.
function Get-TxAdapters($fn_Settings) {
    $fn_rows = @()
    foreach ($fn_n in @(Get-TxParts $fn_Settings 'Msvm_EthernetPortAllocationSettingData')) {
        $fn_hr = @($fn_n.HostResource)
        $fn_ref = ''
        if ($fn_hr.Count -gt 0 -and $null -ne $fn_hr[0]) { $fn_ref = [string]$fn_hr[0] }
        $fn_sid = ''
        $fn_m = [regex]::Match($fn_ref, 'Name="([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})"')
        if ($fn_m.Success) { $fn_sid = $fn_m.Groups[1].Value.ToLowerInvariant() }
        $fn_rows += [pscustomobject]@{ setting = $fn_n; name = [string]$fn_n.ElementName; switchId = $fn_sid }
    }
    return @($fn_rows)
}
function Get-TxSwitchIds {
    $fn_set = @{}
    foreach ($fn_s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualEthernetSwitch)) { $fn_set[([string]$fn_s.Name).ToLowerInvariant()] = $true }
    return $fn_set
}
function Get-TxSwitchRef([string]$fn_SwitchId) {
    return ('\\' + [Environment]::MachineName + '\root\virtualization\v2:Msvm_VirtualEthernetSwitch.CreationClassName="Msvm_VirtualEthernetSwitch",Name="' + $fn_SwitchId.ToUpperInvariant() + '"')
}
# An adapter whose switch is not on this host is connected to $fn_SwitchId, or left disconnected when that is ''. Returns rows {name, switchId, switchMissing}.
function Set-TxAdapters($fn_Settings, [string]$fn_SwitchId, [bool]$fn_Apply) {
    $fn_known = Get-TxSwitchIds
    $fn_rows = @()
    foreach ($fn_a in @(Get-TxAdapters $fn_Settings)) {
        $fn_missing = ($fn_a.switchId -ne '' -and -not $fn_known.ContainsKey($fn_a.switchId))
        if ($fn_missing -and $fn_Apply) {
            # Left with no switch, the connection is turned off too (EnabledState 3, as Disconnect-VMNetworkAdapter leaves it): an
            # enabled connection to no switch is one Hyper-V refuses to register on a host that has no switch at all.
            if ($fn_SwitchId -ne '') { $fn_a.setting.HostResource = @(Get-TxSwitchRef $fn_SwitchId); $fn_a.setting.EnabledState = [uint16]2 } else { $fn_a.setting.HostResource = @(); $fn_a.setting.EnabledState = [uint16]3 }
            Set-TxResource $fn_a.setting
        }
        $fn_rows += [pscustomobject][ordered]@{ name = $fn_a.name; switchId = $fn_a.switchId; switchMissing = $fn_missing }
    }
    return @($fn_rows)
}
# Imports a configuration file as a planned VM (nothing is registered). $fn_NewId asks Hyper-V for a new identifier. Returns the planned
# system, or stops with the refusal; a planned VM that Hyper-V made and this cannot name is never left unknown: the caller journals first.
function Import-TxPlanned([string]$fn_Vmcx, [string]$fn_Snapshots, [bool]$fn_NewId) {
    $fn_r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $fn_Vmcx; SnapshotFolder = $fn_Snapshots; GenerateNewSystemIdentifier = $fn_NewId } -ErrorAction Stop
    $fn_w = Complete-TxCall $fn_r 120
    if ($null -ne $fn_w) {
        $fn_why = [string]$fn_w.text
        foreach ($fn_i in @($fn_w.items)) {
            $fn_first = [string]$fn_i.message
            if ($fn_first -ne '') { $fn_why = $fn_first; break }
        }
        if ($fn_why -eq '') { $fn_why = 'Hyper-V could not read that virtual machine.' }
        Stop-With 'command_failed' $fn_why
    }
    $fn_planned = Get-Prop $fn_r 'ImportedSystem'
    if ($null -eq $fn_planned -or [string](Get-Prop $fn_planned 'Name') -eq '') { Stop-With 'command_failed' 'Hyper-V did not say which planned virtual machine it made.' }
    $fn_found = Get-TxSystem ([string]$fn_planned.Name) 'Msvm_PlannedComputerSystem'
    if ($null -eq $fn_found) { Stop-With 'command_failed' 'The planned virtual machine is not there.' }
    return $fn_found
}
# Hyper-V's own check of a planned VM: the problems it lists, as {code, message, source}; none means it can be registered.
function Test-TxPlanned($fn_Planned) {
    $fn_r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $fn_Planned } -ErrorAction Stop
    $fn_rv = [int]$fn_r.ReturnValue
    if ($fn_rv -eq 0) { return @() }
    if ($fn_rv -ne 4096) { Stop-ForCimCode $fn_rv }
    $fn_w = Wait-TxJob (Get-TxJobId $fn_r) 120
    if (-not $fn_w.done) { Stop-With 'command_failed' 'Hyper-V did not finish checking the virtual machine. Follow it in Tasks.' }
    if ($fn_w.state -eq 7) { return @() }
    $fn_items = @($fn_w.items)
    if ($fn_items.Count -eq 0) { $fn_items = @([pscustomobject][ordered]@{ code = 0; message = [string]$fn_w.text; source = '' }) }
    return $fn_items
}
# The refusals of an import, in one place so the scripts and the steps say the same words.
function Get-TxBadDisk($fn_Rows) {
    foreach ($fn_row in @($fn_Rows)) {
        if (@('missing', 'outside', 'in_use', 'not_a_disk', 'passthrough') -contains [string]$fn_row.state) { return $fn_row }
    }
    return $null
}
function Stop-TxDiskOutside($fn_Row) {
    $fn_what = [string]$fn_Row.name
    if ($fn_what -eq '') { $fn_what = 'a disk' }
    Stop-With 'import_disk_outside' ('The configuration names a disk that is not in the folder you chose, or that another virtual machine uses (' + $fn_what + '). Nothing was registered.')
}
function Stop-TxIncompatible([string]$fn_Message) {
    if ($fn_Message -eq '') { $fn_Message = 'Hyper-V reports a problem with the configuration.' }
    Stop-With 'import_incompatible' $fn_Message
}
function Stop-TxChanged {
    Stop-With 'import_changed' 'The virtual machine in that folder is not the one that was checked. Check it again.'
}
# ==== end of the shared block ====
# Whether a folder holds folders only, however deep (at most eight levels): no file and no link. Hyper-V's own storage move leaves such a
# tree behind (an empty "Virtual Machines" folder), so a move may go into it again. What cannot be read is not empty.
function Test-TxNoFiles([string]$fn_Dir, [int]$fn_Depth) {
    if ($fn_Depth -gt 8) { return $false }
    try { $fn_items = @(Get-ChildItem -LiteralPath $fn_Dir -Force -ErrorAction Stop) } catch { return $false }
    foreach ($fn_i in $fn_items) {
        if (-not $fn_i.PSIsContainer -or ([int]$fn_i.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        if (-not (Test-TxNoFiles ([string]$fn_i.FullName) ($fn_Depth + 1))) { return $false }
    }
    return $true
}
# ==== share export and import with copy (W3-5): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# A share is reached as this computer's own account. Nothing here reads a parameter: every value comes in as an argument. Call these with
# positional arguments only. Get-PathReason and Remove-FileSafely are for local disks only; a path on a share has its own rules below.
# \\server\share\folder...: {server, share, segments}, or $null when the text is not such a path.
function Get-ShareParts([string]$fn_Path) {
    $fn_m = [regex]::Match($fn_Path, '^\\\\([A-Za-z0-9][A-Za-z0-9._-]*)\\([^\\]+)((?:\\[^\\]+)*)\\?$')
    if (-not $fn_m.Success) { return $null }
    $fn_segments = @($fn_m.Groups[3].Value.Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries))
    return [pscustomobject]@{ server = $fn_m.Groups[1].Value; share = $fn_m.Groups[2].Value; segments = $fn_segments }
}
# Why one name of a path cannot be used, or ''.
function Get-ShareNameReason([string]$fn_Name) {
    if ($fn_Name -eq '' -or $fn_Name -eq '.' -or $fn_Name -eq '..' -or $fn_Name.EndsWith('.') -or $fn_Name.EndsWith(' ')) { return 'The path has a part that is not a plain name.' }
    if ($fn_Name.IndexOfAny([char[]]@('[', ']', '`', '*', '?', '"', '<', '>', '|', ':', '/', '\')) -ge 0) { return 'The path has a character that is not allowed.' }
    foreach ($fn_c in $fn_Name.ToCharArray()) { if ([char]::IsControl($fn_c)) { return 'The path has a character that is not allowed.' } }
    if ($fn_Name -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
    return ''
}
# A folder on a share: a server name, a share that is not an administrative one, and at least one folder under it.
function Get-SharePathReason([string]$fn_Path, [bool]$fn_AllowStaging) {
    if ($fn_Path.Length -gt 260) { return 'The path is too long.' }
    $fn_parts = Get-ShareParts $fn_Path
    if ($null -eq $fn_parts) { return 'Use a folder on a share, as \\server\share\folder.' }
    if ($fn_parts.share -match '^([A-Za-z]|ADMIN|IPC|PRINT|FAX)\$$') { return 'An administrative share is not used.' }
    if ((Get-ShareNameReason $fn_parts.share) -ne '') { return 'The share name is not valid.' }
    if ($fn_parts.segments.Count -lt 1) { return 'Choose a folder inside the share, not the share itself.' }
    foreach ($fn_seg in $fn_parts.segments) {
        $fn_why = Get-ShareNameReason $fn_seg
        if ($fn_why -ne '') { return $fn_why }
        if (-not $fn_AllowStaging -and $fn_seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'This folder holds a file that is still being written, and is not used.' }
    }
    return ''
}
# Whether a folder of a share can be read; a share this computer's account may not open answers as one that is not there.
function Test-ShareFolder([string]$fn_Path) {
    try { return (Test-Path -LiteralPath $fn_Path -PathType Container -ErrorAction Stop) } catch { return $false }
}
# Whether the share a path is on can be read, whatever the folders under it.
function Test-ShareRoot([string]$fn_Path) {
    $fn_parts = Get-ShareParts $fn_Path
    return (Test-ShareFolder ('\\' + $fn_parts.server + '\' + $fn_parts.share))
}
function Open-ShareFolder([string]$fn_Path) {
    if (Test-ShareFolder $fn_Path) { return }
    $fn_parts = Get-ShareParts $fn_Path
    if (Test-ShareFolder ('\\' + $fn_parts.server + '\' + $fn_parts.share)) { Stop-With 'not_found' 'That folder is not on the share. Create it first, or check the name.' }
    Stop-With 'share_unreachable' 'The share could not be opened. This computer''s own account (the computer name followed by $) needs rights on the share and on its folder, and the computer that serves it must accept file sharing.'
}
# What the connection to the share's server is, as this computer's own SMB client reports it after the share was opened: encrypted, plain or
# unknown (no connection is listed, so nothing can be said).
function Get-ShareEncryption([string]$fn_Path) {
    $fn_parts = Get-ShareParts $fn_Path
    $fn_found = @()
    try { $fn_found = @(Get-SmbConnection -ErrorAction Stop | Where-Object { ([string]$_.ServerName).Equals($fn_parts.server, [StringComparison]::OrdinalIgnoreCase) -and ([string]$_.ShareName).Equals($fn_parts.share, [StringComparison]::OrdinalIgnoreCase) }) } catch { return 'unknown' }
    if ($fn_found.Count -eq 0) { return 'unknown' }
    foreach ($fn_c in $fn_found) { if ($fn_c.Encrypted -ne $true) { return 'plain' } }
    return 'encrypted'
}
function Assert-ShareEncryption([string]$fn_Path, [bool]$fn_Require) {
    if (-not $fn_Require) { return }
    $fn_state = Get-ShareEncryption $fn_Path
    if ($fn_state -eq 'encrypted') { return }
    Stop-With 'share_unencrypted' 'This organization does not allow unencrypted Hyper-V traffic, and the connection to the share is not encrypted. Turn on encryption for the share on the computer that serves it, then try again.'
}
function Test-LinkItem([string]$fn_Path) {
    try { return (([int][System.IO.File]::GetAttributes($fn_Path) -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) } catch { return $false }
}
# Whether any folder of a share path, below the share itself, is a link. The server follows a link, so a path through one is not what it says.
function Test-ShareLinkUnder([string]$fn_Path) {
    $fn_parts = Get-ShareParts $fn_Path
    if ($null -eq $fn_parts) { return $true }
    $fn_walk = '\\' + $fn_parts.server + '\' + $fn_parts.share
    foreach ($fn_seg in $fn_parts.segments) {
        $fn_walk = $fn_walk + '\' + $fn_seg
        if (Test-LinkItem $fn_walk) { return $true }
    }
    return $false
}
# The files and folders under a folder of a share, never going into a link: {files, folders, links}. At most 8 levels and 2,000 files.
function Add-ShareTree([string]$fn_Dir, $fn_Acc, [int]$fn_Depth) {
    if ($fn_Depth -gt 8 -or $fn_Acc.files.Count -gt 2000) { $fn_Acc.links.Add($fn_Dir) | Out-Null; return }
    foreach ($fn_f in [System.IO.Directory]::GetFiles($fn_Dir)) {
        if (Test-LinkItem $fn_f) { [void]$fn_Acc.links.Add($fn_f) } else { [void]$fn_Acc.files.Add($fn_f) }
    }
    foreach ($fn_d in [System.IO.Directory]::GetDirectories($fn_Dir)) {
        if (Test-LinkItem $fn_d) { [void]$fn_Acc.links.Add($fn_d); continue }
        [void]$fn_Acc.folders.Add($fn_d)
        Add-ShareTree $fn_d $fn_Acc ($fn_Depth + 1)
    }
}
function Get-ShareTree([string]$fn_Root) {
    $fn_acc = [pscustomobject]@{ files = (New-Object System.Collections.ArrayList); folders = (New-Object System.Collections.ArrayList); links = (New-Object System.Collections.ArrayList) }
    Add-ShareTree $fn_Root $fn_acc 0
    return $fn_acc
}
# The only kinds of file an export holds, and so the only ones copied or deleted.
function Test-ExportFileKind([string]$fn_Path) {
    return (@('.vmcx', '.vmrs', '.vmgs', '.vsv', '.bin', '.vhd', '.vhdx', '.avhd', '.avhdx', '.iso') -contains [System.IO.Path]::GetExtension($fn_Path).ToLowerInvariant())
}
# A file of a manifest, relative to the export's folder.
function Get-ShareRelativeReason([string]$fn_Rel) {
    if ($fn_Rel -eq '' -or $fn_Rel.Length -gt 200 -or $fn_Rel.StartsWith('\') -or $fn_Rel.EndsWith('\')) { return 'The list of files names a file that cannot be used.' }
    $fn_parts = $fn_Rel.Split([char[]]@('\'))
    if ($fn_parts.Count -gt 4) { return 'The list of files names a file that cannot be used.' }
    foreach ($fn_seg in $fn_parts) { if ((Get-ShareNameReason $fn_seg) -ne '' -or $fn_seg.StartsWith('.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase)) { return 'The list of files names a file that cannot be used.' } }
    if (-not (Test-ExportFileKind $fn_Rel)) { return 'The list of files names a kind of file that an export does not hold.' }
    return ''
}
function Stop-ShareManifest([string]$fn_Why) {
    Stop-With 'share_manifest_invalid' ('The list of files in that folder (easyrmm-export.json) is not valid: ' + $fn_Why + ' Nothing was copied.')
}
# The list of files that an export to a share writes beside itself: {vmId, vmName, generation, files: [{path, size, sha256}], totalBytes}.
# It is data from a share, so every value is checked before anything is done with it.
function Read-ShareManifest([string]$fn_Folder) {
    $fn_file = $fn_Folder.TrimEnd('\') + '\easyrmm-export.json'
    $fn_there = $false
    try { $fn_there = Test-Path -LiteralPath $fn_file -PathType Leaf -ErrorAction Stop } catch { $fn_there = $false }
    if (-not $fn_there) { Stop-With 'import_no_manifest' 'That folder has no list of files (easyrmm-export.json). Only an export that EasyRMM made to a share can be copied from it. Copy the folder to this computer yourself, then import it from there.' }
    if ((Test-LinkItem $fn_file) -or ([System.IO.FileInfo]$fn_file).Length -gt 1048576) { Stop-ShareManifest 'it is a link or too large.' }
    $fn_m = $null
    try { $fn_m = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($fn_file)) } catch { $fn_m = $null }
    if ($null -eq $fn_m -or [string](Get-Prop $fn_m 'version') -ne '1') { Stop-ShareManifest 'it cannot be read.' }
    $fn_id = ConvertTo-GuidText ([string](Get-Prop $fn_m 'vmId'))
    $fn_name = [string](Get-Prop $fn_m 'vmName')
    if ($fn_id -eq '' -or $fn_name -eq '' -or $fn_name.Length -gt 100 -or (Get-ShareNameReason $fn_name) -ne '') { Stop-ShareManifest 'the virtual machine''s ID or name is not valid.' }
    $fn_files = @()
    $fn_seen = @{}
    $fn_total = [long]0
    $fn_configs = 0
    foreach ($fn_f in @(Get-Prop $fn_m 'files')) {
        $fn_rel = [string](Get-Prop $fn_f 'path')
        if ((Get-ShareRelativeReason $fn_rel) -ne '') { Stop-ShareManifest (Get-ShareRelativeReason $fn_rel) }
        if ($fn_seen.ContainsKey($fn_rel.ToLowerInvariant())) { Stop-ShareManifest 'it names a file twice.' }
        $fn_seen[$fn_rel.ToLowerInvariant()] = $true
        $fn_size = [long]-1
        try { $fn_size = [long](Get-Prop $fn_f 'size') } catch { $fn_size = -1 }
        $fn_hash = ([string](Get-Prop $fn_f 'sha256')).ToLowerInvariant()
        if ($fn_size -lt 0 -or $fn_hash -notmatch '^[0-9a-f]{64}$') { Stop-ShareManifest 'a file has no size or checksum.' }
        $fn_total += $fn_size
        if ($fn_rel -match '^Virtual Machines\\[^\\]+\.vmcx$') { $fn_configs++ }
        $fn_files += [pscustomobject][ordered]@{ path = $fn_rel; size = $fn_size; sha256 = $fn_hash }
    }
    if ($fn_files.Count -lt 1 -or $fn_files.Count -gt 500 -or $fn_configs -ne 1) { Stop-ShareManifest 'it does not hold exactly one virtual machine.' }
    $fn_gen = 0
    try { $fn_gen = [int](Get-Prop $fn_m 'generation') } catch { $fn_gen = 0 }
    return [pscustomobject]@{ vmId = $fn_id; vmName = $fn_name; generation = $fn_gen; files = @($fn_files); totalBytes = $fn_total }
}
# The files of a manifest that are not there, or not of the size the manifest says: their relative paths.
function Get-ShareMissing([string]$fn_Folder, $fn_Files) {
    $fn_bad = @()
    foreach ($fn_f in @($fn_Files)) {
        $fn_p1 = $fn_Folder.TrimEnd('\') + '\' + [string]$fn_f.path
        $fn_item = $null
        try { $fn_item = Get-Item -LiteralPath $fn_p1 -Force -ErrorAction Stop } catch { $fn_item = $null }
        if ($null -eq $fn_item -or $fn_item.PSIsContainer -or [long]$fn_item.Length -ne [long]$fn_f.size) { $fn_bad += [string]$fn_f.path }
    }
    return ,($fn_bad)
}
# The only two places this feature deletes: a file strictly inside the operation's own folder (never through a link), and a folder that is
# empty. Roll back of an export to a share and of an import with copy, and nothing else, call them.
function Remove-TxOwnedFile([string]$fn_Path, [string]$fn_Folder) {
    $fn_full = [System.IO.Path]::GetFullPath($fn_Path)
    if (-not $fn_full.StartsWith($fn_Folder.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'share_path_refused' 'A file is not inside the operation''s own folder, so it was not deleted.' }
    if (Test-LinkItem $fn_full) { Stop-With 'share_path_refused' 'A file of the operation''s own folder is a link, so it was not deleted.' }
    [System.IO.File]::Delete($fn_full)
}
function Remove-TxEmptyFolder([string]$fn_Folder) {
    if ((Test-LinkItem $fn_Folder) -or -not (Test-ShareFolder $fn_Folder)) { return }
    try { [System.IO.Directory]::Delete($fn_Folder, $false) } catch { $null = $_ }
}
function Stop-ImportHashMismatch([string]$fn_Text) { Stop-With 'import_hash_mismatch' $fn_Text }
function Stop-VhdInvalid([string]$fn_Text) { Stop-With 'vhd_invalid' $fn_Text }
# Get-ShareNameRefusal and Get-ShareMissingRefusal: refusal texts that name a value from the request or the share. They are
# built here, not in a catalogue script, where the AST check's string-build rule allows no "+" on a parameter's value.
function Get-ShareNameRefusal([string]$fn_Why) {
    return 'The virtual machine''s name cannot be used as a folder name on a share. ' + $fn_Why
}

function Get-ShareMissingRefusal([string]$fn_File) {
    return 'A file of the export is missing or not the size the list says: ' + $fn_File + '.'
}

# ==== end of the share block ====
# ==== image downloads (WP-I): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The rules of an address a download may come from, the names of the partial files, and the records of the images EasyRMM fetched. The steps file runs in
# the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument. Call these with positional arguments only.
function Get-IsoLimits {
    return [pscustomobject]@{ maxBytes = [long]17179869184; maxRedirects = 3; maxUrl = 2048 }
}
# The two refusals only the steps of a download print: a file that is not the one asked for, and a job that cannot be found or has not finished. Each is one
# code with one text in the console's table (a function, so a code is written down once, where the checks of the scripts can read it).
function Stop-IsoHashMismatch([string]$fn_Text) { Stop-With 'iso_hash_mismatch' $fn_Text }
function Stop-IsoJobUnknown([string]$fn_Text) { Stop-With 'job_unknown' $fn_Text }
# Why an IPv4 address (its four bytes) is not a place a download may come from, or '' for a public one.
function Get-IsoV4Reason([byte[]]$fn_Bytes) {
    $fn_a = [int]$fn_Bytes[0]
    $fn_b = [int]$fn_Bytes[1]
    $fn_c = [int]$fn_Bytes[2]
    if ($fn_a -eq 0 -or $fn_a -eq 10 -or $fn_a -eq 127 -or $fn_a -ge 224) { return 'a private, loopback, multicast or reserved address' }
    if ($fn_a -eq 100 -and $fn_b -ge 64 -and $fn_b -le 127) { return 'a carrier-grade NAT address' }
    if ($fn_a -eq 169 -and $fn_b -eq 254) { return 'a link-local address' }
    if ($fn_a -eq 172 -and $fn_b -ge 16 -and $fn_b -le 31) { return 'a private address' }
    if ($fn_a -eq 192 -and $fn_b -eq 168) { return 'a private address' }
    if ($fn_a -eq 192 -and $fn_b -eq 0 -and ($fn_c -eq 0 -or $fn_c -eq 2)) { return 'a reserved address' }
    if ($fn_a -eq 192 -and $fn_b -eq 88 -and $fn_c -eq 99) { return 'a reserved address' }
    if ($fn_a -eq 198 -and ($fn_b -eq 18 -or $fn_b -eq 19)) { return 'a benchmarking address' }
    if ($fn_a -eq 198 -and $fn_b -eq 51 -and $fn_c -eq 100) { return 'a documentation address' }
    if ($fn_a -eq 203 -and $fn_b -eq 0 -and $fn_c -eq 113) { return 'a documentation address' }
    return ''
}
# Why an address is not a place a download may come from (the SSRF guard), or ''. Only a global unicast address passes: a name that resolves to the
# computer itself, to a private network, to a link-local, carrier-grade NAT, documentation, multicast or reserved range, or to a tunnelling or
# translation range is refused, so a download can never be made to read something inside the network.
function Get-IsoAddressReason([System.Net.IPAddress]$fn_Ip) {
    $fn_bytes = $fn_Ip.GetAddressBytes()
    if ($fn_Ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { return (Get-IsoV4Reason $fn_bytes) }
    if ($fn_Ip.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetworkV6) { return 'an address of a kind that is not allowed' }
    $fn_mapped = $true
    for ($fn_i = 0; $fn_i -lt 10; $fn_i++) { if ($fn_bytes[$fn_i] -ne 0) { $fn_mapped = $false } }
    if ($fn_mapped -and $fn_bytes[10] -eq 255 -and $fn_bytes[11] -eq 255) { return (Get-IsoV4Reason ([byte[]]@($fn_bytes[12], $fn_bytes[13], $fn_bytes[14], $fn_bytes[15]))) }
    if (($fn_bytes[0] -band 224) -ne 32) { return 'an address that is not a global internet address' }
    if ($fn_bytes[0] -eq 32 -and $fn_bytes[1] -eq 1 -and $fn_bytes[2] -eq 0 -and $fn_bytes[3] -eq 0) { return 'a tunnelling address' }
    if ($fn_bytes[0] -eq 32 -and $fn_bytes[1] -eq 1 -and $fn_bytes[2] -eq 13 -and $fn_bytes[3] -eq 184) { return 'a documentation address' }
    if ($fn_bytes[0] -eq 32 -and $fn_bytes[1] -eq 2) { return 'a tunnelling address' }
    if ($fn_bytes[0] -eq 63 -and $fn_bytes[1] -eq 255 -and ($fn_bytes[2] -band 240) -eq 0) { return 'a documentation address' }
    return ''
}
# Why a text is not an address a download may use, from the text alone: https only, no user name or password, port 443 only, a name in DNS and not a
# number, no name that is only valid inside a network. '' when it passes (the name is resolved apart, by Get-IsoHostReason).
function Get-IsoUrlReason([string]$fn_Url) {
    $fn_lim = Get-IsoLimits
    if ($fn_Url.Length -gt $fn_lim.maxUrl) { return 'The address is too long.' }
    $fn_u = $null
    if (-not [Uri]::TryCreate($fn_Url, [UriKind]::Absolute, [ref]$fn_u)) { return 'This is not an address.' }
    if ($fn_u.Scheme -ne 'https') { return 'Only https addresses are allowed.' }
    if ($fn_u.UserInfo -ne '') { return 'The address must not carry a user name or a password.' }
    if ($fn_u.Port -ne 443) { return 'Only the standard https port (443) is allowed.' }
    if ($fn_u.HostNameType -ne [System.UriHostNameType]::Dns) { return 'Give the address with a name, not a number.' }
    $fn_name = $fn_u.IdnHost.ToLowerInvariant().TrimEnd('.')
    if ($fn_name -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') { return 'The address must name a host on the internet.' }
    if ($fn_name -match '\.([0-9]+|0x[0-9a-f]*)$') { return 'Give the address with a name, not a number.' }
    foreach ($fn_suffix in @('.localhost', '.local', '.localdomain', '.internal', '.intranet', '.lan', '.home', '.corp', '.private', '.home.arpa', '.test', '.invalid', '.example')) {
        if ($fn_name.EndsWith($fn_suffix, [StringComparison]::Ordinal)) { return 'The address names a host inside a network, not on the internet.' }
    }
    return ''
}
# Why a host name is not one a download may come from: it must resolve, and every address it resolves to must pass Get-IsoAddressReason. '' when it does.
function Get-IsoHostReason([string]$fn_HostName) {
    $fn_found = @()
    try { $fn_found = @([System.Net.Dns]::GetHostAddresses($fn_HostName)) } catch { return 'The name of the host does not resolve.' }
    if ($fn_found.Count -eq 0) { return 'The name of the host does not resolve.' }
    foreach ($fn_ip in $fn_found) {
        $fn_why = Get-IsoAddressReason $fn_ip
        if ($fn_why -ne '') { return ('The name of the host resolves to ' + $fn_why + '.') }
    }
    return ''
}
# Both: the text, then the name.
function Get-IsoTargetReason([string]$fn_Url) {
    $fn_why = Get-IsoUrlReason $fn_Url
    if ($fn_why -ne '') { return $fn_why }
    return (Get-IsoHostReason ([Uri]$fn_Url).IdnHost)
}
# Why a file name may not be the name of a downloaded image, or ''.
function Get-IsoNameReason([string]$fn_Name) {
    if ($fn_Name -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,95}\.iso$') { return 'Use a plain file name ending in .iso.' }
    if ($fn_Name.EndsWith('.part.iso', [StringComparison]::OrdinalIgnoreCase)) { return 'A name ending in .part.iso is the name of a download that is not finished.' }
    if ($fn_Name.Contains('..') -or $fn_Name.TrimEnd().Length -ne $fn_Name.Length) { return 'The name must not contain .. or end with a space.' }
    return ''
}
# Where a download is written until it is checked: a staging folder of its own beside the final file (every other action refuses such a folder), and in it
# the name with .part before .iso. The final name is only ever made by a rename of this file.
function Get-IsoStage([string]$fn_FinalPath, [string]$fn_OpId) {
    return (Join-Path ([System.IO.Path]::GetDirectoryName($fn_FinalPath)) ('.easyrmm-partial-' + $fn_OpId.Substring(0, 8)))
}
function Get-IsoPartPath([string]$fn_FinalPath, [string]$fn_OpId) {
    return (Join-Path (Get-IsoStage $fn_FinalPath $fn_OpId) ([System.IO.Path]::GetFileNameWithoutExtension($fn_FinalPath) + '.part.iso'))
}
# The record of a checked image: kept in the journal key under Iso\<first 24 hex of the SHA-256 of the lower-case path>, and used only while the file still has the
# size and time it had when it was checked.
function Get-IsoRecordKey([string]$fn_Path) {
    $fn_sha = [System.Security.Cryptography.SHA256]::Create()
    $fn_hex = ''
    try { $fn_hex = [BitConverter]::ToString($fn_sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($fn_Path.ToLowerInvariant()))).Replace('-', '').ToLowerInvariant() } finally { $fn_sha.Dispose() }
    return ('Iso\' + $fn_hex.Substring(0, 24))
}
function Read-IsoRecord([string]$fn_Path) {
    if (-not (Test-OpSubKey (Get-IsoRecordKey $fn_Path))) { return $null }
    return (Read-OpJson (Get-IsoRecordKey $fn_Path) 'record')
}
function Write-IsoRecord([string]$fn_Path, $fn_Record) {
    $fn_mx = Lock-OpJournal
    try {
        New-OpSubKey (Get-IsoRecordKey $fn_Path)
        Set-OpValue (Get-IsoRecordKey $fn_Path) 'record' (ConvertTo-Json -InputObject $fn_Record -Compress -Depth 4)
    } finally { Unlock-OpJournal $fn_mx }
}
function Remove-IsoRecord([string]$fn_Path) {
    $fn_mx = Lock-OpJournal
    try { Remove-OpSubKey (Get-IsoRecordKey $fn_Path) } finally { Unlock-OpJournal $fn_mx }
}
# ==== end of the image block ====

# ---- helpers of the starting scripts (they are not in the steps file) ----
# A script that must clean up after its own failure (import_check destroys the planned VM it made) catches a refusal instead of ending at
# once: while the flag is set, Stop-With throws the way the runner's does. The flag is a value of the application domain, so no variable of
# this file's scope is shared with the body.
function Set-TxCatching([bool]$fn_On) { [System.AppDomain]::CurrentDomain.SetData('EasyRMM.TxCatching', $fn_On) }
function Stop-With($fn_code, $fn_message) {
    if ([System.AppDomain]::CurrentDomain.GetData('EasyRMM.TxCatching') -eq $true) { throw ('EASYRMM-STOP:' + [string]$fn_code + ':' + [string]$fn_message) }
    Write-Result $false $null $fn_code $fn_message
    exit 0
}
function Test-TxStaging([string]$fn_Path) {
    return ($fn_Path.IndexOf('\.easyrmm-partial-', [StringComparison]::OrdinalIgnoreCase) -ge 0)
}
# What an export or a move writes, at most: every disk of the VM and the disks its differencing disks sit on, plus the saved state of a
# running VM and the configuration. The console sends its own estimate; the larger one is reserved.
# A cluster shared volume's files belong to the cluster's own actions (ADR-0115 section 4): no move here reads from one or writes to one.
function Assert-TxNotClusterVolume([string]$fn_Path) {
    if ($fn_Path -eq '') { return }
    if (Test-TxInside $fn_Path (Join-Path ([System.IO.Path]::GetPathRoot([Environment]::SystemDirectory)) 'ClusterStorage')) { Stop-With 'csv_path_refused' 'Files on a cluster shared volume are moved by the cluster''s own move, not here.' }
}
# What a move of the configuration alone writes: the saved memory, the checkpoint settings and the paging file.
function Get-TxConfigBytes($fn_Vm) { return ([long]$fn_Vm.MemoryAssigned + 268435456) }
function Get-TxVmBytes($fn_Vm) {
    $fn_sum = [long]0
    $fn_seen = @{}
    foreach ($fn_d in @($fn_Vm.HardDrives)) {
        $fn_cur = [string]$fn_d.Path
        for ($fn_i = 0; $fn_i -lt 64 -and -not [string]::IsNullOrEmpty($fn_cur); $fn_i++) {
            $fn_key = $fn_cur.ToLowerInvariant()
            if ($fn_seen.ContainsKey($fn_key)) { break }
            $fn_seen[$fn_key] = $true
            $fn_info = $null
            try { $fn_info = Hyper-V\Get-VHD -Path $fn_cur -ErrorAction Stop } catch { $fn_info = $null }
            if ($null -eq $fn_info) { break }
            $fn_sum += [long]$fn_info.FileSize
            $fn_cur = [string]$fn_info.ParentPath
        }
    }
    return ($fn_sum + [long]$fn_Vm.MemoryAssigned + 268435456)
}
# The configuration file to import and the folder it came from: a .vmcx file, or the folder that holds Virtual Machines\<id>.vmcx.
function Resolve-TxImport([string]$fn_Path) {
    $fn_vmcx = ''
    $fn_root = ''
    if ($fn_Path.EndsWith('.vmcx', [StringComparison]::OrdinalIgnoreCase)) {
        if (-not (Test-Path -LiteralPath $fn_Path -PathType Leaf)) { Stop-With 'not_found' 'That configuration file does not exist.' }
        $fn_vmcx = $fn_Path
        $fn_dir = [System.IO.Path]::GetDirectoryName($fn_Path)
        if ([System.IO.Path]::GetFileName($fn_dir).Equals('Virtual Machines', [StringComparison]::OrdinalIgnoreCase)) { $fn_root = [System.IO.Path]::GetDirectoryName($fn_dir) } else { $fn_root = $fn_dir }
    } else {
        if (-not (Test-Path -LiteralPath $fn_Path -PathType Container)) { Stop-With 'not_found' 'That folder does not exist.' }
        $fn_found = @()
        $fn_sub = Join-Path $fn_Path 'Virtual Machines'
        if (Test-Path -LiteralPath $fn_sub -PathType Container) { $fn_found = @(Get-ChildItem -LiteralPath $fn_sub -File -Filter '*.vmcx' -ErrorAction SilentlyContinue) }
        if ($fn_found.Count -eq 0) { $fn_found = @(Get-ChildItem -LiteralPath $fn_Path -File -Filter '*.vmcx' -ErrorAction SilentlyContinue) }
        if ($fn_found.Count -eq 0) { Stop-With 'not_found' 'No exported virtual machine is in that folder.' }
        if ($fn_found.Count -gt 1) { Stop-With 'not_supported' 'That folder holds more than one virtual machine. Choose the configuration file of one.' }
        $fn_vmcx = [string]$fn_found[0].FullName
        $fn_root = $fn_Path
    }
    return [pscustomobject]@{ vmcx = $fn_vmcx; root = $fn_root }
}

# ---- import_check: the planned virtual machine is made, checked and destroyed by this script itself, which writes each step down before and
# after (the journal's inline entry, as the delete's). A stop at any point leaves the planned VM named in Leftovers. ----
function Set-CheckStep($fn_E, [int]$fn_Index, [string]$fn_State) {
    $fn_f = @{ state = $fn_State }
    if ($fn_State -eq 'running') { $fn_f.startedAt = (Get-NowText) }
    if ($fn_State -eq 'done') { $fn_f.endedAt = (Get-NowText); $fn_f.percent = 100 }
    $fn_progress = Set-OpStep $fn_E $fn_Index $fn_f
    $null = Save-OpEntry $fn_E $fn_progress
}
function Start-CheckJournal([string]$fn_OpId, [string]$fn_Vmcx, $fn_Limits) {
    $fn_steps = @(
        [pscustomobject]@{ name = 'define'; title = 'Make a planned virtual machine from the configuration'; atomic = $true; onFail = 'end' }
        [pscustomobject]@{ name = 'validate'; title = 'Ask Hyper-V whether it can be registered' }
        [pscustomobject]@{ name = 'destroy'; title = 'Remove the planned virtual machine'; atomic = $true }
    )
    $fn_params = [pscustomobject]@{ vmcx = $fn_Vmcx }
    $fn_r = New-OpJournal $fn_OpId 'check' 'import_check' '' '' @('import') $fn_params $fn_steps '' '' $fn_Limits 'Nothing is registered. A planned virtual machine may exist; Leftovers lists it.'
    if (-not $fn_r.created) { Stop-With 'already_started' 'This check was started already.' }
    $fn_e = $fn_r.entry
    $fn_me = Get-Process -Id $PID
    Set-Prop $fn_e 'inline' $true
    Set-Prop $fn_e 'runner' ([pscustomobject][ordered]@{ pid = $PID; startedAt = (ConvertTo-TimeText $fn_me.StartTime) })
    Set-Prop $fn_e 'state' 'running'
    Set-Prop $fn_e 'ackAt' (Get-NowText)
    Set-Prop $fn_e 'startedAt' (Get-NowText)
    $null = Save-OpEntry $fn_e $true
    return $fn_e
}
function Set-CheckEnded($fn_E, [string]$fn_State, [string]$fn_Code, [string]$fn_Message) {
    Set-Prop $fn_E 'state' $fn_State
    if ($fn_State -eq 'interrupted') {
        Set-Prop $fn_E 'endedAt' $null
    } else {
        Set-Prop $fn_E 'endedAt' (Get-NowText)
    }
    if ($fn_Code -ne '') { Set-Prop $fn_E 'error' ([pscustomobject][ordered]@{ code = $fn_Code; message = $fn_Message }) }
    $fn_mx = Lock-OpJournal
    try {
        $null = Write-OpEntry $fn_E
        if ($fn_State -eq 'interrupted') {
            $fn_h = Read-OpJson ('Hold\' + [string]$fn_E.opId) 'hold'
            if ($null -ne $fn_h) { Set-HostHoldFields ([string]$fn_E.opId) @{ stalledLimitSeconds = $fn_h.ceilingSeconds } }
        } else {
            Remove-HostHold ([string]$fn_E.opId)
        }
    } finally { Unlock-OpJournal $fn_mx }
}
# Where a problem Hyper-V listed is: an adapter, a disk or something else, from the object it names.
function Get-TxProblemKind([string]$fn_Source) {
    if ($fn_Source.IndexOf('Msvm_EthernetPortAllocationSettingData', [StringComparison]::Ordinal) -ge 0) { return 'adapter' }
    if ($fn_Source.IndexOf('Msvm_StorageAllocationSettingData', [StringComparison]::Ordinal) -ge 0) { return 'disk' }
    return 'other'
}
function Test-TxVersion([string]$fn_Version) {
    if ([string]::IsNullOrEmpty($fn_Version)) { return $true }
    foreach ($fn_v in @(Hyper-V\Get-VMHostSupportedVersion)) {
        if (([string]$fn_v.Version).Equals($fn_Version, [StringComparison]::Ordinal)) { return $true }
    }
    return $false
}
# The whole check. $fn_Mode is decided here: a configuration whose ID is registered already is read with a new ID, and the answer says so.
function Invoke-ImportCheck([string]$fn_Vmcx, [string]$fn_Root, [string]$fn_OpId, $fn_Limits) {
    $fn_g = [guid]::Empty
    $fn_expect = ''
    if ([guid]::TryParse([System.IO.Path]::GetFileNameWithoutExtension($fn_Vmcx), [ref]$fn_g)) { $fn_expect = $fn_g.ToString() }
    $fn_inUse = ($fn_expect -ne '' -and $null -ne (Get-TxSystem $fn_expect 'Msvm_ComputerSystem'))
    if ($fn_expect -ne '' -and $null -ne (Get-TxSystem $fn_expect 'Msvm_PlannedComputerSystem')) {
        Stop-With 'exists' 'A planned virtual machine with this ID is left from an earlier import or check. Delete it under Leftovers first.'
    }
    $fn_entry = Start-CheckJournal $fn_OpId $fn_Vmcx $fn_Limits
    $fn_planned = $null
    $fn_plannedId = ''
    $fn_result = $null
    $fn_failCode = ''
    $fn_failText = ''
    Set-TxCatching $true
    try {
        Set-CheckStep $fn_entry 0 'running'
        # A kept ID is the file's name, so the planned VM is written down before it is made; a new ID only once it exists.
        if (-not $fn_inUse -and $fn_expect -ne '') {
            $null = Add-OpOutput $fn_entry 'plannedVm' $fn_expect 0 $true $null
            $null = Save-OpEntry $fn_entry $false
        }
        $fn_planned = Import-TxPlanned $fn_Vmcx (Join-Path $fn_Root 'Snapshots') $fn_inUse
        $fn_plannedId = ConvertTo-GuidText ([string]$fn_planned.Name)
        if ($fn_plannedId -ne $fn_expect -or $fn_inUse) {
            $null = Add-OpOutput $fn_entry 'plannedVm' $fn_plannedId 0 $true $null
            $null = Save-OpEntry $fn_entry $false
        }
        Set-CheckStep $fn_entry 0 'done'
        Set-CheckStep $fn_entry 1 'running'
        $fn_settings = Get-TxSettings $fn_planned
        $version = [string](Get-Prop $fn_settings 'Version')
        if (-not (Test-TxVersion $version)) {
            $fn_failCode = 'version_unsupported'
            $fn_failText = 'This virtual machine has configuration version ' + $version + ', which this computer''s Hyper-V does not support.'
        } else {
            $fn_fu = Get-VmFileUse @($fn_Root)
            $fn_disks = @(Resolve-TxDisks $fn_settings $fn_Root $fn_fu $fn_plannedId $true)
            $fn_adapters = @(Set-TxAdapters $fn_settings '' $false)
            $fn_problems = @()
            foreach ($fn_i in @(Test-TxPlanned $fn_planned)) {
                $fn_problems += [pscustomobject][ordered]@{ code = [int]$fn_i.code; message = [string]$fn_i.message; kind = (Get-TxProblemKind ([string]$fn_i.source)) }
            }
            $fn_gen = 1
            if (([string](Get-Prop $fn_settings 'VirtualSystemSubType')).EndsWith(':2', [StringComparison]::Ordinal)) { $fn_gen = 2 }
            $fn_result = [ordered]@{
                opId = $fn_OpId
                name = [string]$fn_planned.ElementName
                id = $fn_plannedId
                generation = $fn_gen
                version = $version
                root = $fn_Root
                vmcx = $fn_Vmcx
                idInUse = $fn_inUse
                disks = @($fn_disks | ForEach-Object { [ordered]@{ kind = $_.kind; name = $_.name; path = $_.path; state = $_.state } })
                adapters = @($fn_adapters | ForEach-Object { [ordered]@{ name = $_.name; switchId = $_.switchId; switchMissing = $_.switchMissing } })
                problems = @($fn_problems)
            }
        }
        Set-CheckStep $fn_entry 1 'done'
    } catch {
        $fn_failCode = 'command_failed'
        $fn_failText = [string]$_.Exception.Message
        $fn_m = [regex]::Match($fn_failText, 'EASYRMM-STOP:([a-z][a-z0-9_]{0,39}):([^\r\n]*)')
        if ($fn_m.Success) { $fn_failCode = $fn_m.Groups[1].Value; $fn_failText = $fn_m.Groups[2].Value.Trim() }
    }
    # The planned VM goes in every case, whatever the check found.
    Set-CheckStep $fn_entry 2 'running'
    $fn_removed = $true
    foreach ($fn_o in @($fn_entry.outputs)) {
        if ([string]$fn_o.kind -ne 'plannedVm' -or [string]$fn_o.state -eq 'gone') { continue }
        $fn_one = $false
        try { $fn_one = Remove-TxPlanned ([string]$fn_o.value) } catch { $fn_one = $false }
        if ($fn_one) { Set-Prop $fn_o 'state' 'gone' } else { $fn_removed = $false }
    }
    Set-TxCatching $false
    if (-not $fn_removed) {
        Set-CheckEnded $fn_entry 'interrupted' 'command_failed' 'Hyper-V could not remove the planned virtual machine. Leftovers lists it.'
        Stop-With 'command_failed' 'The check ended, but Hyper-V could not remove the planned virtual machine. Delete it under Leftovers.'
    }
    Set-CheckStep $fn_entry 2 'done'
    if ($fn_failCode -ne '') {
        Set-CheckEnded $fn_entry 'failed' $fn_failCode $fn_failText
        if ($fn_failCode -eq 'version_unsupported') { Stop-With 'version_unsupported' $fn_failText }
        Stop-With $fn_failCode $fn_failText
    }
    Set-CheckEnded $fn_entry 'succeeded' '' ''
    return $fn_result
}

# ---- the image library (WP-I): helpers of the starting scripts (they are not in the steps file) ----
# One request, with no redirect followed: {status, location, length, error}. The only proxy used is the computer's own setting; no proxy, header or
# credential comes with a request. HEAD first; a server that refuses it is asked for the first byte, and says the whole size in Content-Range.
function Invoke-IsoRequest([string]$fn_Url, [string]$fn_Method) {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    $fn_req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($fn_Url)
    $fn_req.Method = $fn_Method
    $fn_req.AllowAutoRedirect = $false
    $fn_req.Timeout = 20000
    $fn_req.ReadWriteTimeout = 20000
    $fn_req.UserAgent = 'EasyRMM'
    $fn_req.Proxy = [System.Net.WebRequest]::GetSystemWebProxy()
    if ($fn_Method -eq 'GET') { $fn_req.AddRange(0, 0) }
    $fn_resp = $null
    $fn_why = ''
    try { $fn_resp = $fn_req.GetResponse() } catch [System.Net.WebException] {
        if ($null -ne $_.Exception.Response) { $fn_resp = $_.Exception.Response } else { $fn_why = [string]$_.Exception.Status }
    } catch { $fn_why = 'failed' }
    if ($null -eq $fn_resp) { return [pscustomobject][ordered]@{ status = 0; location = ''; length = [long]-1; error = $fn_why } }
    try {
        $fn_total = [long]$fn_resp.ContentLength
        $fn_range = [string]$fn_resp.Headers['Content-Range']
        if ($fn_range -match '/([0-9]+)$') { $fn_total = [long]$Matches[1] }
        return [pscustomobject][ordered]@{ status = [int]$fn_resp.StatusCode; location = [string]$fn_resp.Headers['Location']; length = $fn_total; error = '' }
    } finally { $fn_resp.Close() }
}
function New-IsoHead([bool]$fn_Ok, [string]$fn_Code, [string]$fn_Text, [string]$fn_Url, [long]$fn_Length) {
    return [pscustomobject][ordered]@{ ok = $fn_Ok; code = $fn_Code; text = $fn_Text; url = $fn_Url; length = $fn_Length }
}
# Reads an address before anything is downloaded: each hop (the address itself, then each redirect, at most three) must pass Get-IsoTargetReason, so a
# redirect to http, to another port or to a private name is refused as the address would be; the last answer must be 200 and say a size, which must not be
# above the cap. Returns {ok, code, text, url, length}; url is the last address, the one the download is started from.
function Read-IsoHead([string]$fn_Url) {
    $fn_lim = Get-IsoLimits
    $fn_cur = $fn_Url
    for ($fn_hop = 0; $fn_hop -le $fn_lim.maxRedirects; $fn_hop++) {
        $fn_why = Get-IsoTargetReason $fn_cur
        if ($fn_why -ne '') { return (New-IsoHead $false 'url_refused' $fn_why $fn_cur ([long]0)) }
        $fn_r = Invoke-IsoRequest $fn_cur 'HEAD'
        if ($fn_r.status -eq 403 -or $fn_r.status -eq 405 -or $fn_r.status -eq 501) { $fn_r = Invoke-IsoRequest $fn_cur 'GET' }
        if (@(301, 302, 303, 307, 308) -contains [int]$fn_r.status) {
            if ([string]$fn_r.location -eq '') { return (New-IsoHead $false 'url_unreachable' 'The server sent a redirect that says nowhere.' $fn_cur ([long]0)) }
            $fn_next = ''
            try { $fn_next = ([Uri]::new([Uri]$fn_cur, [string]$fn_r.location)).AbsoluteUri } catch { return (New-IsoHead $false 'url_refused' 'The server sent a redirect that is not an address.' $fn_cur ([long]0)) }
            $fn_cur = $fn_next
            continue
        }
        if ($fn_r.status -eq 200 -or $fn_r.status -eq 206) {
            if ([long]$fn_r.length -le 0) { return (New-IsoHead $false 'iso_size_unknown' 'The server did not say how large the file is.' $fn_cur ([long]0)) }
            if ([long]$fn_r.length -gt $fn_lim.maxBytes) { return (New-IsoHead $false 'iso_too_large' ('The file is ' + [string][long]$fn_r.length + ' bytes, more than the ' + [string]$fn_lim.maxBytes + ' allowed.') $fn_cur ([long]$fn_r.length)) }
            return (New-IsoHead $true '' '' $fn_cur ([long]$fn_r.length))
        }
        $fn_text = 'The server did not give the file.'
        if ([int]$fn_r.status -gt 0) { $fn_text = 'The server answered ' + [string][int]$fn_r.status + ' instead of the file.' } elseif ([string]$fn_r.error -ne '') { $fn_text = 'The server could not be reached (' + [string]$fn_r.error + ').' }
        return (New-IsoHead $false 'url_unreachable' $fn_text $fn_cur ([long]0))
    }
    return (New-IsoHead $false 'url_refused' ('The address redirects more than ' + [string]$fn_lim.maxRedirects + ' times.') $fn_cur ([long]0))
}
# The open operations of this computer (starting, running or interrupted), read from the journal.
function Get-IsoOpenEntries {
    $fn_rows = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_state = [string]$fn_e.state
        if ($fn_state -eq 'starting' -or $fn_state -eq 'running' -or $fn_state -eq 'interrupted') { $fn_rows += $fn_e }
    }
    return @($fn_rows)
}
# The open download that writes this image's path, or $null.
function Get-IsoFetchOpen([string]$fn_Path) {
    foreach ($fn_e in @(Get-IsoOpenEntries)) {
        if ([string]$fn_e.kind -ne 'iso_fetch') { continue }
        $fn_at = [string](Get-Prop (Get-Prop $fn_e 'params') 'path')
        if ($fn_at -ne '' -and $fn_at.Equals($fn_Path, [StringComparison]::OrdinalIgnoreCase)) { return $fn_e }
    }
    return $null
}
# The open operation of this computer that names this virtual machine (by ID), or $null.
function Get-IsoVmOpen([string]$fn_VmId) {
    foreach ($fn_e in @(Get-IsoOpenEntries)) {
        $fn_at = [string](Get-Prop $fn_e 'vmId')
        if ($fn_at -ne '' -and $fn_at.Equals($fn_VmId, [StringComparison]::OrdinalIgnoreCase)) { return $fn_e }
    }
    return $null
}
function Stop-IsoReadFailed { Stop-With 'command_failed' 'Hyper-V could not be read, so it is not known which virtual machines or checkpoints use this image. Nothing was changed.' }
# Every drive of every virtual machine, and of every checkpoint, that holds an image, by the machine's ID: a table from the lower-case path to
# [{vmId, vmName, kind}] where kind is drive or checkpoint.
function Get-IsoMountTable {
    $fn_table = @{}
    # A read that fails is never "not mounted": the machines, and each one's checkpoints, are read with errors that stop, and any error is a refusal
    # (a file is never given or deleted on a guess).
    $fn_vms = @()
    try { $fn_vms = @(Hyper-V\Get-VM -ErrorAction Stop) } catch { Stop-IsoReadFailed }
    foreach ($fn_vm in $fn_vms) {
        $fn_id = ConvertTo-GuidText $fn_vm.Id
        foreach ($fn_d in @($fn_vm.DVDDrives)) {
            $fn_at = ([string]$fn_d.Path).ToLowerInvariant()
            if ($fn_at -eq '') { continue }
            if (-not $fn_table.ContainsKey($fn_at)) { $fn_table[$fn_at] = @() }
            $fn_table[$fn_at] += [pscustomobject][ordered]@{ vmId = $fn_id; vmName = [string]$fn_vm.Name; kind = 'drive' }
        }
        $fn_snaps = @()
        try { $fn_snaps = @(Hyper-V\Get-VMSnapshot -VM $fn_vm -ErrorAction Stop) } catch { Stop-IsoReadFailed }
        foreach ($fn_s in $fn_snaps) {
            foreach ($fn_d in @($fn_s.DVDDrives)) {
                $fn_at = ([string]$fn_d.Path).ToLowerInvariant()
                if ($fn_at -eq '') { continue }
                if (-not $fn_table.ContainsKey($fn_at)) { $fn_table[$fn_at] = @() }
                $fn_table[$fn_at] += [pscustomobject][ordered]@{ vmId = $fn_id; vmName = [string]$fn_vm.Name; kind = 'checkpoint' }
            }
        }
    }
    return $fn_table
}
function Get-IsoMounts($fn_Table, [string]$fn_Path) {
    $fn_key = $fn_Path.ToLowerInvariant()
    if ($fn_Table.ContainsKey($fn_key)) { return @($fn_Table[$fn_key]) }
    return @()
}
# Stops unless the path is a finished image: a .iso file (never a .part.iso) of a place the path rules accept, a real file, not empty, and not what an open
# download is still writing to.
function Assert-IsoReady([string]$fn_Path) {
    Assert-HostPath $fn_Path
    if (-not $fn_Path.EndsWith('.iso', [StringComparison]::OrdinalIgnoreCase) -or $fn_Path.EndsWith('.part.iso', [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'file_type' 'A DVD image is a file that ends in .iso.' }
    if (-not (Test-Path -LiteralPath $fn_Path -PathType Leaf)) { Stop-With 'iso_missing' 'That image file is not there.' }
    # The file, and every folder above it: a link anywhere on the way (a junction, a mount point) could lead the image somewhere else.
    if (Test-ReparseUnder $fn_Path) { Stop-With 'path_refused' 'That file, or a folder it is in, is a link, which is not used.' }
    $fn_item = Get-Item -LiteralPath $fn_Path -Force
    if ([long]$fn_item.Length -le 0) { Stop-With 'iso_not_ready' 'That image file is empty.' }
    if ($null -ne (Get-IsoFetchOpen $fn_Path)) { Stop-With 'iso_not_ready' 'That image is still being downloaded. Wait for the download to finish.' }
}
# The last of the starting script of a download's errors, for what is safe to show: an error's own text is never copied (it may hold the address the image is
# fetched from, which is shown nowhere), only its kind.
function Stop-IsoFetchError($fn_Err) {
    $fn_t = $fn_Err.Exception.GetType().Name
    if ($fn_t -eq 'UnauthorizedAccessException') { Stop-With 'access_denied' 'The operation was refused: this computer is not allowed to make it.' }
    if ($fn_t -eq 'FileNotFoundException' -or $fn_t -eq 'DirectoryNotFoundException') { Stop-With 'not_found' 'The object was not found.' }
    Stop-With 'command_failed' ('The action failed (' + $fn_t + ').')
}
# The VM row after a change, as every change of a VM answers (the same as storage's).
function Get-IsoChangedVm($fn_Vm, $fn_Old, $fn_New) {
    $fn_fresh = Hyper-V\Get-VM -Id $fn_Vm.Id -ErrorAction Stop
    return [ordered]@{ done = $true; row = (ConvertTo-VmRow $fn_fresh (Get-VmIndex)); old = (ConvertTo-AuditText $fn_Old); new = (ConvertTo-AuditText $fn_New) }
}
# Whether this operation ID is already in the journal, open or closed: a request that carries it again is answered from the record, never started again.
function Test-IsoOpKnown([string]$fn_OpId) {
    return ((Test-OpSubKey ('Ops\' + $fn_OpId)) -or (Test-OpSubKey ('Tombstones\' + $fn_OpId)))
}
# Whether an operation kind moves a virtual machine's files (a storage move now, a live or storage migration later).
function Test-IsoMoveKind([string]$fn_Kind) {
    return ($fn_Kind -match 'move|migrat')
}
# The drive of a request. With a number or a location it is that drive (a drive that is not there is a refusal). Without either: when $fn_WantEmpty, the first
# drive that holds no image, else the first that holds one; $null when there is none.
function Get-IsoDriveFor($fn_Vm, $fn_Number, $fn_Location, [bool]$fn_WantEmpty) {
    $fn_drives = @($fn_Vm.DVDDrives)
    if ($null -ne $fn_Number -or $null -ne $fn_Location) {
        $fn_n = 0
        $fn_l = 0
        if ($null -ne $fn_Number) { $fn_n = [int]$fn_Number }
        if ($null -ne $fn_Location) { $fn_l = [int]$fn_Location }
        foreach ($fn_d in $fn_drives) { if ([int]$fn_d.ControllerNumber -eq $fn_n -and [int]$fn_d.ControllerLocation -eq $fn_l) { return $fn_d } }
        Stop-With 'not_found' 'That DVD drive is not on the virtual machine.'
    }
    foreach ($fn_d in $fn_drives) { if (([string]$fn_d.Path -eq '') -eq $fn_WantEmpty) { return $fn_d } }
    return $null
}

function Expand-HvText([string]$fn_packed) {
    $fn_gz = New-Object System.IO.Compression.GZipStream((New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($fn_packed))), [System.IO.Compression.CompressionMode]::Decompress)
    $fn_out = New-Object System.IO.MemoryStream
    try { $fn_gz.CopyTo($fn_out) } finally { $fn_gz.Dispose() }
    return [System.Text.Encoding]::UTF8.GetString($fn_out.ToArray())
}
$HvRunText = Expand-HvText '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'
$HvRunSha = 'e553407c949411da2ec026e6e069dd4bff4e32aca788ae10286aebea514126c0'
$HvStepsPrefix = 'transfer'
$HvStepsText = Expand-HvText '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'
$HvStepsSha = 'eae2e4455f5828162d16c5e821f42efa6fc4c5002ef61a0901fb14a874c455b3'

# @runner transfer
# A clustered virtual machine's storage to a folder on a cluster shared volume of the same cluster (ADR-0115 section 7, kind storage_move), on
# the node that owns it. The move is the transfer package's own storage move (its steps file), with one step more: the cluster reads the
# machine's configuration again.
# A cluster shared volume of this cluster that holds $Path, or a refusal: {path (the volume's folder), size, free}. The path must be below the
# volume, never the volume itself, and Get-CsvPathReason (the transfer package's block) has the other rules.
function Test-CsvPath([string]$Path) {
    foreach ($v in @(Get-ClusterSharedVolume -ErrorAction Stop)) {
        foreach ($i in @($v.SharedVolumeInfo)) {
            $root = [string]$i.FriendlyVolumeName
            if ($root -eq '' -or -not (Test-TxInside $Path $root)) { continue }
            $why = Get-CsvPathReason $Path $root
            if ($why -ne '') { Stop-With 'csv_path_refused' $why }
            if ((ConvertTo-EnumText $v.State) -ne 'online') { Stop-With 'csv_path_refused' 'That cluster shared volume is not online.' }
            $part = Get-Prop $i 'Partition'
            return [pscustomobject]@{ path = $root.TrimEnd('\'); size = [long](Get-Prop $part 'Size'); free = [long](Get-Prop $part 'FreeSpace') }
        }
    }
    Stop-With 'csv_path_refused' 'Pick a folder on a cluster shared volume of this cluster, below C:\ClusterStorage.'
}
# The space reserve on a cluster shared volume (the larger of 10 percent and 20 GiB stays free), less what this node's other open
# operations reserved on the same volume ($Reserved: the server's _reserved, by the volume's folder in lower case).
function Assert-CsvSpace($Volume, [long]$Bytes, $Reserved) {
    $other = [long]0
    if ($null -ne $Reserved) { $v = Get-Prop $Reserved $Volume.path.ToLowerInvariant(); if ($null -ne $v) { $other = [long]$v } }
    $reserve = [long][math]::Max([double]($Volume.size / 10), [double](20GB))
    if ($Volume.size -le 0 -or ($Volume.free - $other - $Bytes) -lt $reserve) { Stop-With 'insufficient_space' 'There is not enough free space on that cluster shared volume.' }
}
try {
    Import-HyperV
    if (-not (Test-Param 'vmId') -or -not (Test-Param 'groupId') -or -not (Test-Param 'path') -or -not (Test-Param 'opId')) { Stop-With 'invalid_params' 'The request does not name the virtual machine, the role, the folder and the operation.' }
    Assert-ClReady
    $gid = ConvertTo-PlainGuid (Get-Text $p 'groupId')
    $g = Get-ClTargetRole $gid (Get-Text $p 'vmId')
    Assert-ClOwnedHere $g
    Assert-ClNoCau
    Assert-ClListed $g
    $vm = Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')
    if ($vm.IsClustered -ne $true) { Stop-With 'role_not_here' 'This virtual machine is not clustered.' }
    if (Test-VmShielded $vm) { Stop-With 'shielded_vm' 'This virtual machine is shielded; EasyRMM does not change it.' }
    Assert-VmNotBusy $vm
    $dest = (Get-Text $p 'path').TrimEnd('\')
    $volume = Test-CsvPath $dest
    foreach ($d in @($vm.HardDrives)) {
        if ($null -ne (Get-Prop $d 'DiskNumber')) { Stop-With 'not_supported' 'This virtual machine uses a physical disk, which cannot be moved.' }
    }
    foreach ($here in @([string]$vm.Path, [string]$vm.ConfigurationLocation)) {
        if ($here -ne '' -and $here.TrimEnd('\').Equals($dest, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'same_folder' 'The virtual machine is stored in that folder already.' }
    }
    if (Test-Path -LiteralPath $dest) {
        if (-not (Test-Path -LiteralPath $dest -PathType Container)) { Stop-With 'exists' 'That is a file, not a folder.' }
        if (-not (Test-TxNoFiles $dest 0)) { Stop-With 'exists' 'That folder holds files. Pick a new folder, or one with no files in it.' }
    }
    $bytes = Get-TxVmBytes $vm
    $asked = [long](Get-Prop $p 'sizeMb') * 1MB
    if ($asked -gt $bytes) { $bytes = $asked }
    Assert-CsvSpace $volume $bytes (Get-Prop $p '_reserved')
    $steps = @(
        [pscustomobject]@{ name = 'move'; title = 'Move the virtual machine''s files to the cluster shared volume'; atomic = $true }
        [pscustomobject]@{ name = 'cluster_refresh'; title = 'Let the cluster read the configuration again'; atomic = $true }
    )
    $params = [pscustomobject]@{ vmId = (ConvertTo-GuidText $vm.Id); path = $dest; sizeBytes = $bytes; scope = 'all'; csvVolume = $volume.path }
    Write-Result $true (Start-HvOperation 'storage_move' 'cluster_vm_move_storage' (Get-Text $p 'opId') (Get-Prop $p '_hold') $vm @('vm', 'disk') $params $steps 'The virtual machine has not been changed yet.' $HvRunText $HvRunSha $HvStepsPrefix $HvStepsText $HvStepsSha) $null $null
} catch {
    Stop-ForHyperVError $_
}
