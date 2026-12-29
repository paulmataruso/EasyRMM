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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojIFByaW9yaXR5IDQ6IFRhc2sgU2NoZWR1bGVyJ3MgZGVmYXVsdCwgNywgZ2l2ZXMgdGhlIHByb2Nlc3MgYmVsb3ctbm9ybWFsIENQVSwgbG93IGRpc2sgYW5kIGxvdyBtZW1vcnkgcHJpb3JpdHksIGFuZCBhIGxhcmdlIGZpbGUgdGhlbgojIHRha2VzIGFib3V0IHRocmVlIHRpbWVzIGFzIGxvbmcgdG8gcmVhZCBhbmQgY2hlY2suCiMgJGZuX1RyaWdnZXJzIGlzIGEgbGlzdCBvZiB0cmlnZ2VycyAobm9uZTogdGhlIHRhc2sgcnVucyBvbmx5IHdoZW4gc3RhcnRlZCk7ICRmbl9XaGVuQXZhaWxhYmxlIHJ1bnMgYSBtaXNzZWQgc3RhcnQgYXMgc29vbiBhcyBpdCBjYW4uCmZ1bmN0aW9uIFJlZ2lzdGVyLUhvc3RSdW5UYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsICRmbl9UcmlnZ2VycywgW2Jvb2xdJGZuX1doZW5BdmFpbGFibGUpIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtUHJpb3JpdHkgNAogICAgaWYgKCRmbl9XaGVuQXZhaWxhYmxlKSB7ICRmbl9zZXR0aW5ncy5TdGFydFdoZW5BdmFpbGFibGUgPSAkdHJ1ZSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9UcmlnZ2VycyAtYW5kIEAoJGZuX1RyaWdnZXJzKS5Db3VudCAtZ3QgMCkgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX1RyaWdnZXJzKSAtRm9yY2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLUZvcmNlCiAgICB9Cn0KCiMgQSBCSVRTIGpvYiBieSBpdHMgSUQsIGFjcm9zcyBldmVyeSB1c2VyIGFuZCBzZXNzaW9uICh0aGUgcnVubmVyIGlzIFNZU1RFTSwgYW5kIGEgcmVzdW1lIG1heSBjb21lIGZyb20gYW5vdGhlciBzZXNzaW9uKS4gR2V0LUJpdHNUcmFuc2ZlciBjYW5ub3QgdGFrZSAtSm9iSWQKIyB3aXRoIC1BbGxVc2VycyBvbiBXaW5kb3dzIFBvd2VyU2hlbGwgNS4xICh0aGUgcGFyYW1ldGVyIHNldCBjYW5ub3QgYmUgcmVzb2x2ZWQpLCBzbyB0aGUgbGlzdCBpcyBmaWx0ZXJlZDsgbm90IGZvdW5kIGlzICRudWxsLCBuZXZlciBhbiBlcnJvci4KZnVuY3Rpb24gR2V0LUJpdHNKb2JCeUlkKCRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoW3N0cmluZ10kZm5fSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2hpdCA9IEAoR2V0LUJpdHNUcmFuc2ZlciAtQWxsVXNlcnMgLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5Kb2JJZCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9oaXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5faGl0WzBdCn0KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRmbl9vaywgJGZuX2RhdGEsICRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgJGZuX3IgPSBbb3JkZXJlZF1AeyBvayA9ICRmbl9vazsgdmVyc2lvbiA9ICR2ZXJzaW9uOyBkYXRhID0gJGZuX2RhdGE7IGVycm9yID0gJG51bGwgfQogICAgaWYgKC1ub3QgJGZuX29rKSB7ICRmbl9yLmVycm9yID0gW29yZGVyZWRdQHsgY29kZSA9ICRmbl9jb2RlOyBtZXNzYWdlID0gJGZuX21lc3NhZ2UgfSB9CiAgICBbQ29uc29sZV06Ok91dC5Xcml0ZUxpbmUoJ0VBU1lSTU0tV0lOTU9ELVJFU1VMVC1WMSAnICsgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fciAtQ29tcHJlc3MgLURlcHRoIDgpKQp9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgIFdyaXRlLVJlc3VsdCAkZmFsc2UgJG51bGwgJGZuX2NvZGUgJGZuX21lc3NhZ2UKICAgIGV4aXQgMAp9CmZ1bmN0aW9uIFRlc3QtUGFyYW0oJGZuX25hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lICRwLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKQp9CmZ1bmN0aW9uIEdldC1UZXh0KCRmbl9vLCAkZm5fbmFtZSkgewogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fbyAkZm5fbmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIFtzdHJpbmddJGZuX3YKfQpmdW5jdGlvbiBHZXQtVXRjVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX3YpLlRvVW5pdmVyc2FsVGltZSgpLlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzWicpCn0KIyBBbiBlbnVtJ3MgbmFtZSBhcyBzbmFrZV9jYXNlIHRleHQgKCJSdW5uaW5nQ3JpdGljYWwiIGlzICJydW5uaW5nX2NyaXRpY2FsIikuIFN0YXRlcywgaGVhbHRoIGFuZCBzdGF0dXNlcyBhcmUgcmVhZCBhcyBlbnVtcyBhbmQKIyBuZXZlciBhcyB0aGUgd29yZHMgYSBjbWRsZXQgcHJpbnRzLCB3aGljaCBhIGxhbmd1YWdlIHBhY2sgdHJhbnNsYXRlcyAoQURSLTAwOTkgc2VjdGlvbiA1LjEpLgpmdW5jdGlvbiBDb252ZXJ0VG8tRW51bVRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3JlZ2V4XTo6UmVwbGFjZSgkZm5fdi5Ub1N0cmluZygpLCAnKD88PVthLXowLTldKSg/PVtBLVpdKScsICdfJykpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1HdWlkVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbc3RyaW5nXSRmbl92KS5Ub0xvd2VySW52YXJpYW50KCkKfQojIEEgTUFDIGFzIGFhOmJiOmNjOmRkOmVlOmZmLCBvciAnJyBmb3IgYW4gdW5hc3NpZ25lZCBvbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1NYWNUZXh0KCRmbl92KSB7CiAgICAkZm5fcyA9IChbc3RyaW5nXSRmbl92KS5SZXBsYWNlKCctJywgJycpLlJlcGxhY2UoJzonLCAnJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX3MuTGVuZ3RoIC1uZSAxMiAtb3IgJGZuX3MgLWVxICcwMDAwMDAwMDAwMDAnKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKCRmbl9zIC1yZXBsYWNlICcoLi4pKD8hJCknLCAnJDE6JykKfQojIENvbXBhY3QgSlNPTiBvZiBhIHZhbHVlIGFzIHRleHQsIGF0IG1vc3QgMyw5MDAgY2hhcmFjdGVycywgZm9yIGEgcmVzdWx0J3Mgb2xkIGFuZCBuZXcgdmFsdWVzICh0aGUgYXVkaXQgY29waWVzIG9ubHkgdGV4dCkuCmZ1bmN0aW9uIENvbnZlcnRUby1BdWRpdFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl90ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl92IC1Db21wcmVzcyAtRGVwdGggNgogICAgaWYgKCRmbl90Lkxlbmd0aCAtZ3QgMzkwMCkgeyAkZm5fdCA9ICRmbl90LlN1YnN0cmluZygwLCAzODk3KSArICcuLi4nIH0KICAgIHJldHVybiAkZm5fdAp9CgojIEEgQ0lNIG1ldGhvZCdzIHJldHVybiBjb2RlOiAwIGlzIGRvbmUsIDQwOTYgc3RhcnRlZCBhIGpvYi4gVGhlIG90aGVycyBhcmUgSHlwZXItVidzIG93biwgbWFwcGVkIGJ5IG51bWJlciwgbmV2ZXIgYnkgdGV4dC4KZnVuY3Rpb24gU3RvcC1Gb3JDaW1Db2RlKFtpbnRdJGZuX0NvZGUpIHsKICAgIHN3aXRjaCAoJGZuX0NvZGUpIHsKICAgICAgICAzMjc2OCB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlcG9ydGVkIHRoYXQgdGhlIG9wZXJhdGlvbiBmYWlsZWQuJyB9CiAgICAgICAgMzI3NjkgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgICAgIDMyNzcwIHsgU3RvcC1XaXRoICdub3Rfc3VwcG9ydGVkJyAnVGhpcyBIeXBlci1WIHZlcnNpb24gZG9lcyBub3Qgc3VwcG9ydCB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzczIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVmdXNlZCBhIHBhcmFtZXRlciBvZiB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc0IHsgU3RvcC1XaXRoICd2bV9idXN5JyAnVGhlIG9iamVjdCBpcyBpbiB1c2UgYnkgYW5vdGhlciBIeXBlci1WIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9CiAgICAgICAgMzI3NzggeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9tZW1vcnknICdUaGUgaG9zdCBkb2VzIG5vdCBoYXZlIGVub3VnaCBtZW1vcnkgZm9yIHRoaXMuJyB9CiAgICAgICAgMzI3NzkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ0h5cGVyLVYgY291bGQgbm90IGZpbmQgdGhlIGZpbGUuJyB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ0h5cGVyLVYgcmV0dXJuZWQgY29kZSAnICsgW3N0cmluZ10kZm5fQ29kZSArICcuJykKfQojIEEgY2F1Z2h0IGVycm9yLCBtYXBwZWQgYnkgdGhlIGV4Y2VwdGlvbidzIHR5cGUsIGl0cyBlcnJvciBjYXRlZ29yeSAoYW4gZW51bSkgYW5kLCB3aGVyZSBpdCBjYXJyaWVzIG9uZSwgSHlwZXItVidzIG51bWVyaWMKIyBjb2RlLiBUaGUgbWVzc2FnZSBpcyBjb3BpZWQgYXMgZGlzcGxheSB0ZXh0IG9ubHkgYW5kIGlzIG5ldmVyIHJlYWQgdG8gZGVjaWRlIGFueXRoaW5nLgpmdW5jdGlvbiBTdG9wLUZvckh5cGVyVkVycm9yKCRmbl9lcnIpIHsKICAgICRmbl9leCA9ICRmbl9lcnIuRXhjZXB0aW9uCiAgICAkZm5fdCA9ICRmbl9leC5HZXRUeXBlKCkuTmFtZQogICAgJGZuX2NhdCA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9lcnIuQ2F0ZWdvcnlJbmZvKSB7ICRmbl9jYXQgPSAkZm5fZXJyLkNhdGVnb3J5SW5mby5DYXRlZ29yeS5Ub1N0cmluZygpIH0KICAgIGlmICgkZm5fdCAtZXEgJ1VuYXV0aG9yaXplZEFjY2Vzc0V4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdQZXJtaXNzaW9uRGVuaWVkJykgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgaWYgKCRmbl90IC1lcSAnRmlsZU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX3QgLWVxICdEaXJlY3RvcnlOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdPYmplY3ROb3RGb3VuZCcpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICBpZiAoJGZuX2NhdCAtZXEgJ1Jlc291cmNlRXhpc3RzJykgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0FuIG9iamVjdCB3aXRoIHRoYXQgbmFtZSBhbHJlYWR5IGV4aXN0cy4nIH0KICAgICRmbl9jb2RlID0gR2V0LVByb3AgJGZuX2V4ICdFcnJvckNvZGUnCiAgICBpZiAoJG51bGwgLW5lICRmbl9jb2RlKSB7CiAgICAgICAgJGZuX24gPSAwCiAgICAgICAgaWYgKFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9jb2RlLCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1nZSAzMjc2OCAtYW5kICRmbl9uIC1sZSAzMjc3OSkgeyBTdG9wLUZvckNpbUNvZGUgJGZuX24gfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgYWN0aW9uIGZhaWxlZDogJyArICRmbl90ICsgJzogJyArICRmbl9leC5NZXNzYWdlKQp9CgojIFRoZSBmaXJzdCBsaW5lIG9mIGV2ZXJ5IEh5cGVyLVYgc2NyaXB0IGV4Y2VwdCBzdGF0dXMgYW5kIHRvb2xzX2luc3RhbGw6IHJlZnVzZXMsIGluIHRoaXMgb3JkZXIsIGFuIE9TIG9sZGVyIHRoYW4gU2VydmVyIDIwMTYsCiMgbWlzc2luZyBQb3dlclNoZWxsIHRvb2xzIGFuZCBhIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgdGhhdCBkb2VzIG5vdCBydW4uCmZ1bmN0aW9uIEltcG9ydC1IeXBlclYgewogICAgJGZuX2J1aWxkID0gW2ludF0oR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfT3BlcmF0aW5nU3lzdGVtKS5CdWlsZE51bWJlcgogICAgaWYgKCRmbl9idWlsZCAtbHQgMTQzOTMpIHsgU3RvcC1XaXRoICdvc191bnN1cHBvcnRlZCcgJ0h5cGVyLVYgbWFuYWdlbWVudCBuZWVkcyBXaW5kb3dzIFNlcnZlciAyMDE2IG9yIGxhdGVyLicgfQogICAgaWYgKC1ub3QgKEdldC1Nb2R1bGUgLUxpc3RBdmFpbGFibGUgLU5hbWUgSHlwZXItVikpIHsKICAgICAgICBTdG9wLVdpdGggJ21vZHVsZV9taXNzaW5nJyAnVGhlIEh5cGVyLVYgUG93ZXJTaGVsbCB0b29scyBhcmUgbm90IGluc3RhbGxlZCBvbiB0aGlzIGNvbXB1dGVyLicKICAgIH0KICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSB2bW1zIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgU3RvcC1XaXRoICdoeXBlcnZfbm90X3J1bm5pbmcnICdUaGUgSHlwZXItViBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIGlzIG5vdCBydW5uaW5nLicgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSBIeXBlci1WIC1FcnJvckFjdGlvbiBTdG9wCn0KCiMgT2JqZWN0cyBhcmUgZm91bmQgYnkgdGhlaXIgSUQsIG5ldmVyIGJ5IGEgbmFtZSBhIGNtZGxldCBjb3VsZCByZWFkIGFzIGEgd2lsZGNhcmQ6IHRoZSBJRCBpcyBwYXJzZWQgYXMgYSBHVUlELCB0aGUgY21kbGV0IGdldHMKIyAtSWQsIGFuZCBleGFjdGx5IG9uZSBvYmplY3QgbXVzdCBjb21lIGJhY2suIEEgbmFtZSBpcyBvbmx5IGV2ZXIgY29tcGFyZWQgd2l0aCAtY2VxLgpmdW5jdGlvbiBDb252ZXJ0VG8tVGFyZ2V0R3VpZChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRmbl9JZCwgW3JlZl0kZm5fZykpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2cKfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Vm0oW3N0cmluZ10kZm5fSWQsIFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkZm5fdm0gPSAkZm5fZm91bmRbMF0KICAgIGlmICgkZm5fTmFtZSAtbmUgJycgLWFuZCAtbm90IChbc3RyaW5nXSRmbl92bS5OYW1lKS5FcXVhbHMoJGZuX05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsKICAgICAgICBTdG9wLVdpdGggJ3ZtX3JlbmFtZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIGhhcyBiZWVuIHJlbmFtZWQuIFJlYWQgdGhlIGxpc3QgYWdhaW4uJwogICAgfQogICAgcmV0dXJuICRmbl92bQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRTd2l0Y2goW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBzd2l0Y2ggd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Q2hlY2twb2ludChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNoZWNrcG9pbnQgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQojIEFuIGFkYXB0ZXIgb3IgYW4gaW50ZWdyYXRpb24gc2VydmljZSBvZiBvbmUgVk06IG1hdGNoZWQgd2l0aCAtZXEgb24gaXRzIElELCBvciBvbiB0aGUgR1VJRCBhdCB0aGUgZW5kIG9mIGl0cyBJRC4KZnVuY3Rpb24gR2V0LVRhcmdldEFkYXB0ZXIoJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG5ldHdvcmsgYWRhcHRlciB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRJbnRlZ3JhdGlvbigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGludGVncmF0aW9uIHNlcnZpY2Ugd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQoKIyBXaGF0IHRoZSBzZXJ2ZXIgYWxzbyBjaGVja3Mgb24gaXRzIGxhc3QgcmVhZCBvZiB0aGUgaG9zdDogYSBjaGFuZ2UgdG8gYSBjbHVzdGVyZWQgb3Igc2hpZWxkZWQgVk0gaXMgcmVmdXNlZCBoZXJlIHRvby4KIyBUaGUgY2hlY2twb2ludCB0aGUgbWFjaGluZSBpcyBhdCBub3cgKCJOb3ciOiB0aGUgcGFyZW50IG9mIGl0cyByZWFsaXplZCBzZXR0aW5ncyksIGFzIGEgR1VJRCB0ZXh0LCBvciAnJyBmb3Igbm9uZS4gTmV2ZXIgcmVhZCBpdCBmcm9tCiMgR2V0LVZNJ3MgUGFyZW50Q2hlY2twb2ludElkOiB0aGF0IGNhbiBzdGF5IGF0IHRoZSBvbGQgdmFsdWUgZm9yIGEgbG9uZyB0aW1lIGFmdGVyIGEgY2hlY2twb2ludCB3YXMgYXBwbGllZCAoc2VlbiAxNSBzZWNvbmRzIGFuZCBtb3JlLAojIHVudGlsIHNvbWV0aGluZyBsaXN0cyB0aGUgY2hlY2twb2ludHMpLCB3aGVyZSB0aGUgc2V0dGluZ3Mgb2JqZWN0IHNob3dzIHRoZSBuZXcgb25lIGF0IG9uY2UuCmZ1bmN0aW9uIEdldC1WbU5vd0NoZWNrcG9pbnQoJGZuX1ZtKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fZm91bmQgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLkNvbmZpZ3VyYXRpb25JRCAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxIC1vciAkbnVsbCAtZXEgJGZuX2ZvdW5kWzBdLlBhcmVudCkgeyByZXR1cm4gJycgfQogICAgJGZuX3BhcmVudFJlZiA9ICRmbl9mb3VuZFswXS5QYXJlbnQKICAgICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmCiAgICBpZiAoJGZuX3BhcmVudFJlZiAtaXMgW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLkNpbUluc3RhbmNlXSkgeyAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZi5JbnN0YW5jZUlEIH0KICAgICRmbl9pZE1hdGNoID0gW3JlZ2V4XTo6TWF0Y2goJGZuX3BhcmVudFRleHQsICdNaWNyb3NvZnQ6KFswLTlBLUZhLWZdezh9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezEyfSknKQogICAgaWYgKC1ub3QgJGZuX2lkTWF0Y2guU3VjY2VzcykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2lkTWF0Y2guR3JvdXBzWzFdLlZhbHVlKQp9CmZ1bmN0aW9uIFRlc3QtVm1TaGllbGRlZCgkZm5fVm0pIHsKICAgIHRyeSB7IHJldHVybiAoKEh5cGVyLVZcR2V0LVZNU2VjdXJpdHkgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU3RvcCkuU2hpZWxkZWQgLWVxICR0cnVlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtQ2hhbmdlYWJsZSgkZm5fVm0pIHsKICAgIGlmICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKSB7IFN0b3AtV2l0aCAnY2x1c3RlcmVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgY2x1c3RlcmVkLiBNYW5hZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLicgfQogICAgaWYgKFRlc3QtVm1TaGllbGRlZCAkZm5fVm0pIHsgU3RvcC1XaXRoICdzaGllbGRlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIHNoaWVsZGVkOyBFYXN5Uk1NIGRvZXMgbm90IGNoYW5nZSBpdC4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmdbXV0kZm5fQWxsb3dlZCkgewogICAgaWYgKCRmbl9BbGxvd2VkIC1ub3Rjb250YWlucyAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkpIHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1PZmYoJGZuX1ZtKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpIC1uZSAnb2ZmJykgeyBTdG9wLVdpdGggJ3ZtX211c3RfYmVfb2ZmJyAnVHVybiB0aGUgdmlydHVhbCBtYWNoaW5lIG9mZiBmaXJzdDsgSHlwZXItViBkb2VzIG5vdCBhbGxvdyB0aGlzIGNoYW5nZSB3aGlsZSBpdCBydW5zLicgfQp9CiMgVk1NUyBtYXkgYmUgbWVyZ2luZywgZXhwb3J0aW5nIG9yIHNuYXBzaG90dGluZzogaXRzIHNlY29uZGFyeSBvcGVyYXRpb25hbCBzdGF0dXMgKGFuIGVudW0pIHNheXMgc28sIEVhc3lSTU0ncyBvd24gcnVuIHRhYmxlIGRvZXMgbm90LgpmdW5jdGlvbiBUZXN0LVZtQnVzeSgkZm5fVm0pIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1ZtLlNlY29uZGFyeU9wZXJhdGlvbmFsU3RhdHVzKSkgewogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3MgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnTm9uZScgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnT2snKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQXNzZXJ0LVZtTm90QnVzeSgkZm5fVm0pIHsKICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fVm0pIHsgU3RvcC1XaXRoICd2bV9idXN5JyAnSHlwZXItViBpcyBzdGlsbCB3b3JraW5nIG9uIHRoaXMgdmlydHVhbCBtYWNoaW5lLiBGb2xsb3cgaXQgaW4gVGFza3MuJyB9Cn0KIyBBIFZNIHRoYXQgY3JlYXRpb24gbGVmdCBoYWxmLW1hZGUgY2FycmllcyB0aGUgbWFya2VyIGluIGl0cyBub3RlcyB1bnRpbCB0aGUgbGFzdCBzdGVwLgpmdW5jdGlvbiBUZXN0LVZtSW5jb21wbGV0ZSgkZm5fVm0pIHsKICAgIHJldHVybiAoW3N0cmluZ10kZm5fVm0uTm90ZXMpLlN0YXJ0c1dpdGgoJ0Vhc3lSTU06Y3JlYXRpbmc6JywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKQp9CiMgV2FpdHMgYXQgbW9zdCB0aGlzIG1hbnkgc2Vjb25kcyAoNjAgYXQgbW9zdCkgZm9yIGEgc3RhdGU7IHJldHVybnMgdGhlIFZNIGFzIGl0IGlzIHRoZW4uCmZ1bmN0aW9uIFdhaXQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmddJGZuX1dhbnQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgIGlmICgkZm5fU2Vjb25kcyAtZ3QgNjApIHsgJGZuX1NlY29uZHMgPSA2MCB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9jdXIgPSAkZm5fVm0KICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9jdXIgPSBIeXBlci1WXEdldC1WTSAtSWQgJGZuX1ZtLklkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX2N1ci5TdGF0ZSkgLWVxICRmbl9XYW50IC1vciBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZuX2N1ciB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KfQoKIyBBIENJTSBtZXRob2QgdGhhdCBzdGFydHMgYSBWTU1TIGpvYjogdGhlIHJldHVybiB2YWx1ZSAwIGlzIGRvbmUgYW5kIDQwOTYgaXMgYSBqb2IgdGhhdCBUYXNrcyBmb2xsb3dzLiBUaGUgcmVzdWx0IGlzCiMge2RvbmUsIGpvYklkfTsgYW55IG90aGVyIHZhbHVlIGlzIGEgcmVmdXNhbC4KZnVuY3Rpb24gR2V0LUpvYlJlc3VsdCgkZm5fUmVzdWx0KSB7CiAgICAkZm5fcnYgPSBbaW50XSRmbl9SZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkZm5fcnYgLWVxIDApIHsgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgam9iSWQgPSAnJyB9IH0KICAgIGlmICgkZm5fcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9ydiB9CiAgICAkZm5faWQgPSAnJwogICAgJGZuX2pvYiA9IEdldC1Qcm9wICRmbl9SZXN1bHQgJ0pvYicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2pvYikgeyAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9qb2IgJ0luc3RhbmNlSUQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICRmYWxzZTsgam9iSWQgPSAkZm5faWQgfQp9CmZ1bmN0aW9uIFN0YXJ0LVZtbXNKb2IoJGZuX1RhcmdldCwgW3N0cmluZ10kZm5fTWV0aG9kLCAkZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmbl9UYXJnZXQgLU1ldGhvZE5hbWUgJGZuX01ldGhvZCAtQXJndW1lbnRzICRmbl9Bcmd1bWVudHMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiAoR2V0LUpvYlJlc3VsdCAkZm5fcikKfQoKIyBQYXRoczogYSBmaXhlZCB2b2x1bWUsIG5vbmUgb2YgdGhlIHN5c3RlbSBmb2xkZXJzLCBubyA4LjMgc2hvcnQgbmFtZSBhbmQgbm8gcmVwYXJzZSBwb2ludCwgc28gdGhlIHBhdGggbWVhbnMgd2hhdCBpdCBzYXlzLgojIFBvd2VyU2hlbGwgNS4xIGhhcyBubyBmaW5hbC1wYXRoIGNhbGwgd2l0aG91dCBBZGQtVHlwZSwgc28gYSBzaG9ydCBuYW1lIG9yIGEgbGluayBpcyByZWZ1c2VkLCBub3QgcmVzb2x2ZWQuIFRoZSB0d28gZGVmYXVsdAojIGZvbGRlcnMgb2YgSHlwZXItViB1bmRlciBQcm9ncmFtRGF0YSBhcmUgYWxsb3dlZC4KZnVuY3Rpb24gR2V0LVBhdGhSZWFzb24oW3N0cmluZ10kZm5fUGF0aCwgW2Jvb2xdJGZuX0FsbG93U3RhZ2luZyA9ICRmYWxzZSkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtbHQgMyAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnVGhlIHBhdGggbXVzdCBzdGFydCB3aXRoIGEgZHJpdmUgbGV0dGVyLCBhcyBDOlwuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgICRmbl9mdWxsID0gJycKICAgIHRyeSB7ICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgcGF0aCBpcyBub3QgdmFsaWQuJyB9CiAgICAkZm5fZGkgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBkcml2ZSBpcyBub3QgdGhlcmUuJyB9CiAgICBpZiAoJGZuX2RpLkRyaXZlVHlwZS5Ub1N0cmluZygpIC1uZSAnRml4ZWQnKSB7IHJldHVybiAnT25seSBhIGZpeGVkIGRpc2sgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgdXNlZC4nIH0KICAgICRmbl9zZWdtZW50cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fc2VnbWVudHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgICMgQSBmb2xkZXIgdGhhdCBob2xkcyBhIHdyaXRlIGluIHByb2dyZXNzIGlzIG5ldmVyIGEgcGxhY2UgdG8gcmVhZCBmcm9tIG9yIGJ1aWxkIG9uIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpLgogICAgICAgIGlmICgtbm90ICRmbl9BbGxvd1N0YWdpbmcgLWFuZCAkZm5fc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICB9CiAgICAkZm5fZGF0YSA9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpCiAgICAkZm5fb3duID0gQCgoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xIeXBlci1WJyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXFZpcnR1YWwgSGFyZCBEaXNrcycpKQogICAgJGZuX2luT3duID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbyBpbiAkZm5fb3duKSB7IGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX28sICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9vICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyAkZm5faW5Pd24gPSAkdHJ1ZSB9IH0KICAgIGlmICgtbm90ICRmbl9pbk93bikgewogICAgICAgICRmbl9ibG9ja2VkID0gQChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdXaW5kb3dzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXNYODYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0JykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2IgaW4gJGZuX2Jsb2NrZWQpIHsKICAgICAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGJlbG9uZ3MgdG8gV2luZG93cyBvciB0byBhIHByb2dyYW0gYW5kIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ14oRWFzeVJNTXxFYXN5UGF0Y2gpJykgeyByZXR1cm4gJ0FuIEVhc3lSTU0gZm9sZGVyIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBBc3NlcnQtSG9zdFBhdGgoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1QYXRoUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQp9CgojIEZyZWUgc3BhY2UgYWZ0ZXIgYSB3cml0ZSBtdXN0IHN0YXkgYXQgb3IgYWJvdmUgdGhlIGxhcmdlciBvZiAxMCBwZXJjZW50IG9mIHRoZSB2b2x1bWUgYW5kIDIwIEdpQjogSHlwZXItViBwYXVzZXMgZXZlcnkgVk0gb24gYQojIGZ1bGwgdm9sdW1lLiAkZm5fQnl0ZXMgaXMgd2hhdCB0aGUgY2hhbmdlIHdpbGwgd3JpdGUuCiMgVGhlIHNpemUgYW5kIGZyZWUgc3BhY2Ugb2YgdGhlIHZvbHVtZSBvZiBhIHBhdGggKGEgc2VhbTogdGhlIGhhcm5lc3MgcmVwbGFjZXMgaXQgd2l0aCBhIGZpeGVkIHZvbHVtZSBzbyB0aGUgcmVzZXJ2ZSBpcyBhbHdheXMgY2hlY2tlZCkuCmZ1bmN0aW9uIEdldC1Wb2x1bWVTcGFjZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9QYXRoLlN1YnN0cmluZygwLCAxKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdG90YWwgPSBbbG9uZ10kZm5fZGkuVG90YWxTaXplOyBmcmVlID0gW2xvbmddJGZuX2RpLkF2YWlsYWJsZUZyZWVTcGFjZSB9Cn0KIyBXaGF0IHRoZSBvdGhlciBvcGVuIG9wZXJhdGlvbnMgaGF2ZSByZXNlcnZlZCBvbiB0aGUgdm9sdW1lIG9mIGEgcGF0aDogdGhlIHNlcnZlciBzZW5kcyBfcmVzZXJ2ZWQgYXMgeyI8bG93ZXItY2FzZSBkcml2ZSBsZXR0ZXI+IjogYnl0ZXN9CiMgKGNvbnRyYWN0IHNlY3Rpb24gNCk7IHRoZSBib2R5IHBhc3NlcyBpdCBpbiBhcyAkZm5fUmVzZXJ2ZWQgKEdldC1Qcm9wICRwICdfcmVzZXJ2ZWQnKSwgYmVjYXVzZSBhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHAgaXRzZWxmICh0aGUgQVNUIGNoZWNrCiMgZm9sbG93cyBhIHZhbHVlIG1hZGUgZnJvbSAkcCBieSB2YXJpYWJsZSBuYW1lIHRocm91Z2ggdGhlIHdob2xlIHNjcmlwdCkuIEEgJG51bGwsIGEgbWlzc2luZyBrZXkgb3IgYSB2YWx1ZSB0aGF0IGlzIG5vIG51bWJlciBpcyBub25lLgpmdW5jdGlvbiBHZXQtUmVzZXJ2ZWRCeXRlcyhbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVzZXJ2ZWQpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yICRudWxsIC1lcSAkZm5fUmVzZXJ2ZWQpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fUmVzZXJ2ZWQgJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fbiA9IFtsb25nXTAKICAgIGlmICgtbm90IFtsb25nXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLCBbcmVmXSRmbl9uKSAtb3IgJGZuX24gLWx0IDApIHsgcmV0dXJuIFtsb25nXTAgfQogICAgcmV0dXJuICRmbl9uCn0KZnVuY3Rpb24gR2V0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3ZvbCA9IEdldC1Wb2x1bWVTcGFjZSAkZm5fUGF0aAogICAgJGZuX3Jlc2VydmUgPSBbbG9uZ11bbWF0aF06Ok1heChbZG91YmxlXSgkZm5fdm9sLnRvdGFsIC8gMTApLCBbZG91YmxlXSgyMEdCKSkKICAgICRmbl9vdGhlciA9IEdldC1SZXNlcnZlZEJ5dGVzICRmbl9QYXRoICRmbl9SZXNlcnZlZAogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX290aGVyIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IHJlc2VydmVkQnl0ZXMgPSAkZm5fb3RoZXI7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl9zID0gR2V0LVNwYWNlUmVzZXJ2ZSAkZm5fUGF0aCAkZm5fQnl0ZXMgJGZuX1Jlc2VydmVkCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIGF3YWl0ID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXdhaXQnKSAtZXEgJHRydWUpCiAgICAgICAgb25GYWlsID0gJGZuX29uRmFpbAogICAgICAgIHJvbGxiYWNrID0gJGZuX3JvbGxiYWNrCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIGpvYktpbmQgPSAkbnVsbAogICAgICAgIHN0YXJ0aW5nQXQgPSAkbnVsbAogICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICBwcm9ncmVzcyA9ICRudWxsCiAgICAgICAgam9iID0gJG51bGwKICAgICAgICB3b3JrID0gJG51bGwKICAgICAgICBhdHRlbXB0ID0gMQogICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICBvdXRwdXRzID0gQCgpCiAgICB9Cn0KIyBDcmVhdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSBmb3Igb25lIG9wZXJhdGlvbiwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguIHtjcmVhdGVkLCBlbnRyeX06IGNyZWF0ZWQgaXMgZmFsc2Ugd2hlbiB0aGUKIyBvcGVyYXRpb24gSUQgaXMgYWxyZWFkeSB0aGVyZSAoYW4gZW50cnkgb3IgYSB0b21ic3RvbmUpLCBhbmQgbm90aGluZyBpcyBjaGFuZ2VkIHRoZW4uICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2YKIyB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja307ICRmbl9MaW1pdHMgaXMgdGhlIHNlcnZlcidzIF9ob2xkICh7c3RhbGxlZExpbWl0U2Vjb25kcywgY2VpbGluZ1NlY29uZHN9KSBvciAkbnVsbC4KZnVuY3Rpb24gTmV3LU9wSm91cm5hbChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TdGVwc1NoYSwgW3N0cmluZ10kZm5fUnVuU2hhLCAkZm5fTGltaXRzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCkgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgaWYgKChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkpIC1vciAoVGVzdC1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRmbl9PcElkKSkpIHsKICAgICAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJGZhbHNlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgICAgICB9CiAgICAgICAgJGZuX2hvbGQgPSBOZXctSG9zdEhvbGRPYmplY3QgJGZuX0tpbmQgJGZuX1ZtTmFtZSAkZm5fTGltaXRzCiAgICAgICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKICAgICAgICAkZm5fbGlzdCA9IEAoKQogICAgICAgICRmbl9pID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX1N0ZXBzKSkgeyAkZm5fbGlzdCArPSAoTmV3LU9wU3RlcE9iamVjdCAkZm5faSAkZm5fZCk7ICRmbl9pKysgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9lID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBydW5uZXJKb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHZtSWQgPSAkKGlmICgkZm5fVm1JZCAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtSWQgfSkKICAgICAgICAgICAgdm1OYW1lID0gJChpZiAoJGZuX1ZtTmFtZSAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtTmFtZSB9KQogICAgICAgICAgICBob3N0TmFtZSA9IFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lCiAgICAgICAgICAgIHBhcnRzID0gQCgkZm5fUGFydHMpCiAgICAgICAgICAgIHBhcmFtcyA9ICRmbl9QYXJhbXMKICAgICAgICAgICAgc3RhdGUgPSAnc3RhcnRpbmcnCiAgICAgICAgICAgIGRpcmVjdGlvbiA9ICdmb3J3YXJkJwogICAgICAgICAgICBzYWZlU3RhdGUgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICgkZm5fS2luZCArICcuc3RhcnQnKTsgdGV4dCA9ICRmbl9TYWZlVGV4dCB9CiAgICAgICAgICAgIGVwb2NoID0gMQogICAgICAgICAgICByZXZpc2lvbiA9IDAKICAgICAgICAgICAgYm9vdFRpbWUgPSAkbnVsbAogICAgICAgICAgICBzdGVwc1NoYSA9ICRmbl9TdGVwc1NoYQogICAgICAgICAgICBodnJ1blNoYSA9ICRmbl9SdW5TaGEKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBhY2tBdCA9ICRudWxsCiAgICAgICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHVwZGF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5faG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICAgICAgc3RlcHMgPSBAKCRmbl9saXN0KQogICAgICAgICAgICBvdXRwdXRzID0gQCgpCiAgICAgICAgICAgIGNsb3NlZEJ5ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICBydW5uZXIgPSAkbnVsbAogICAgICAgIH0KICAgICAgICBOZXctT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fZQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICR0cnVlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KfQojIENoYW5nZXMgZmllbGRzIG9mIG9uZSBzdGVwIChhIGhhc2h0YWJsZSBvZiBuYW1lIGFuZCB2YWx1ZSkuIEEgY2hhbmdlIG9mIHBlcmNlbnQsIHByb2dyZXNzIG9yIHN0YXRlIGlzIHByb2dyZXNzOiB0aGUgZW50cnkncyBsYXN0CiMgcHJvZ3Jlc3MgdGltZSBtb3ZlcywgYW5kIHRoZSBjYWxsZXIgdGhlbiBtb3ZlcyB0aGUgaG9sZCdzIChTYXZlLU9wRW50cnkgZG9lcyBib3RoKS4KZnVuY3Rpb24gU2V0LU9wU3RlcCgkZm5fRSwgW2ludF0kZm5fSW5kZXgsICRmbl9GaWVsZHMpIHsKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX0luZGV4XQogICAgJGZuX3Byb2dyZXNzID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX2sKICAgICAgICAjIEEgam9iJ3Mgb3duIHBlcmNlbnRhZ2UgY2FuIGZhbGwgYmV0d2VlbiB0d28gcmVhZHMgKDIwLCA3NiwgNDAgd2FzIHNlZW4gb24gYSBzYXZlKTsgYSBzdGVwJ3MgbmV2ZXIgZG9lcyB3aGlsZSBpdCBydW5zLiBBIGNoYW5nZQogICAgICAgICMgdGhhdCBhbHNvIHNldHMgdGhlIHN0ZXAncyBzdGF0ZSAoYSBzdGFydCwgYSByZXN0YXJ0IG9mIHRoZSBzdGVwKSBtYXkgc2V0IGFueSB2YWx1ZS4KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtYW5kIEAoJGZuX0ZpZWxkcy5LZXlzKSAtbm90Y29udGFpbnMgJ3N0YXRlJykgewogICAgICAgICAgICAkZm5fb2xkID0gR2V0LVByb3AgJGZuX3MgJ3BlcmNlbnQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCAtYW5kIFtpbnRdJGZuX0ZpZWxkc1skZm5fa10gLWx0IFtpbnRdJGZuX29sZCkgeyBjb250aW51ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1vciAkZm5fbmFtZSAtZXEgJ3Byb2dyZXNzJyAtb3IgJGZuX25hbWUgLWVxICdzdGF0ZScpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKEdldC1Qcm9wICRmbl9zICRmbl9uYW1lKSAtQ29tcHJlc3MgLURlcHRoIDQpIC1uZSAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9GaWVsZHNbJGZuX2tdIC1Db21wcmVzcyAtRGVwdGggNCkpIHsgJGZuX3Byb2dyZXNzID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSAkZm5fRmllbGRzWyRmbl9rXQogICAgfQogICAgaWYgKCRmbl9wcm9ncmVzcykgeyBTZXQtUHJvcCAkZm5fRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkgfQogICAgcmV0dXJuICRmbl9wcm9ncmVzcwp9CiMgQW4gb3V0cHV0IGlzIHdyaXR0ZW4gYmVmb3JlIHRoZSBzdGVwIHRoYXQgbWFrZXMgaXQgcnVucyAoc3RhdGUgcGxhbm5lZCkgYW5kIHNldCB0byBleGlzdHMgb25jZSB0aGUgZWZmZWN0IGlzIHNlZW4uCmZ1bmN0aW9uIEFkZC1PcE91dHB1dCgkZm5fRSwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVmFsdWUsIFtpbnRdJGZuX1N0ZXAsIFtib29sXSRmbl9DYW5kaWRhdGUsICRmbl9TaXplKSB7CiAgICAkZm5faW5kZXggPSBAKCRmbl9FLm91dHB1dHMpLkNvdW50CiAgICAkZm5fbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBpbmRleCA9ICRmbl9pbmRleDsga2luZCA9ICRmbl9LaW5kOyB2YWx1ZSA9ICRmbl9WYWx1ZTsgc3RlcCA9ICRmbl9TdGVwOyBzdGF0ZSA9ICdwbGFubmVkJzsgbGVmdG92ZXJDYW5kaWRhdGUgPSAkZm5fQ2FuZGlkYXRlOyBzaXplID0gJGZuX1NpemUgfQogICAgU2V0LVByb3AgJGZuX0UgJ291dHB1dHMnIEAoQCgkZm5fRS5vdXRwdXRzKSArICRmbl9vKQogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fU3RlcF0KICAgIFNldC1Qcm9wICRmbl9zICdvdXRwdXRzJyBAKEAoJGZuX3Mub3V0cHV0cykgKyAkZm5faW5kZXgpCiAgICByZXR1cm4gJGZuX2luZGV4Cn0KIyBXcml0ZXMgdGhlIGVudHJ5IHVuZGVyIHRoZSBtdXRleCBhbmQsIHdoZW4gcHJvZ3Jlc3Mgd2FzIG1hZGUsIG1vdmVzIHRoZSBob2xkJ3MgcHJvZ3Jlc3MgdGltZSB0byB0aGUgZW50cnkncy4gUmV0dXJucyB0aGUgZW50cnkuCmZ1bmN0aW9uIFNhdmUtT3BFbnRyeSgkZm5fRSwgW2Jvb2xdJGZuX1Byb2dyZXNzKSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX0UKICAgICAgICBpZiAoJGZuX1Byb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJGZuX0Uub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRmbl9FLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl9FCn0KIyAtLS0tIHRoZSBmb2xkZXJzIGEgbWFjaGluZSBsZWF2ZXMgZW1wdHkgKG9ubHkgUmVtb3ZlLUZvbGRlcklmRW1wdHkgcmVtb3ZlcyBvbmUsIGFuZCBpdCBuZXZlciB0YWtlcyBhIGZvbGRlciB0aGF0IGhvbGRzIGFueXRoaW5nKSAtLS0tCiMgVGhlIGZvbGRlcnMgSHlwZXItViBtYWtlcyBpbnNpZGUgYSBtYWNoaW5lJ3MgZm9sZGVyLiBBIG1vdmUgbGVhdmVzICJVbmRvTG9nIENvbmZpZ3VyYXRpb24iIGJlaGluZCwgZW1wdHkuCmZ1bmN0aW9uIEdldC1WbVN1YkZvbGRlck5hbWVzIHsgcmV0dXJuIEAoJ1ZpcnR1YWwgTWFjaGluZXMnLCAnU25hcHNob3RzJywgJ1ZpcnR1YWwgSGFyZCBEaXNrcycsICdVbmRvTG9nIENvbmZpZ3VyYXRpb24nLCAnUGxhbm5lZCBWaXJ0dWFsIE1hY2hpbmVzJykgfQoKIyBBIGZvbGRlciBnb2VzIG9ubHkgd2hlbiBpdCBpcyBlbXB0eSwgaXMgbm90IGEgZHJpdmUgcm9vdCBvciBhIGRlZmF1bHQgZm9sZGVyIG9mIHRoZSBob3N0LCBhbmQgcGFzc2VzIHRoZSBwYXRoIHJ1bGVzLgpmdW5jdGlvbiBSZW1vdmUtRW1wdHlGb2xkZXIoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluICRmbl9EZWZhdWx0cykgeyBpZiAoJGZuX2QgLWFuZCAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5FcXVhbHMoJGZuX2QuVHJpbUVuZCgnXCcpLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyByZXR1cm4gJGZhbHNlIH0gfQogICAgcmV0dXJuIChSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm5fRm9sZGVyKQp9CgojIEEgZm9sZGVyIGFuZCB0aGUgZm9sZGVycyBpbiBpdCwgZGVlcGVzdCBmaXJzdCwgZWFjaCBvbmx5IHdoZW4gaXQgaG9sZHMgbm90aGluZy4gTmV2ZXIgdGhyb3VnaCBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1FbXB0eVRyZWUoW3N0cmluZ10kZm5fRm9sZGVyLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgNCAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpIC1vciAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJGZuX0ZvbGRlcikpIHsgUmVtb3ZlLUVtcHR5VHJlZSAkZm5fZCAoJGZuX0RlcHRoICsgMSkgfQogICAgW3ZvaWRdKFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9Gb2xkZXIpCn0KCiMgVGhlIGZvbGRlcnMgdGhpcyBob3N0J3MgcmVjb3JkcywgYW5kIHRoZSB0b21ic3RvbmVzIG9mIGl0cyBvbGQgb25lcywga25vdyBhcyB0aGlzIHZpcnR1YWwgbWFjaGluZSdzIG93biAoR2V0LU9wRm9sZGVycykuCmZ1bmN0aW9uIEdldC1WbUtub3duRm9sZGVycyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5fZm91bmQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRmbl9lID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5faWQgfSBjYXRjaCB7ICRmbl9lID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAoW3N0cmluZ10kZm5fZS52bUlkIC1lcSAkZm5fVm1JZCAtb3IgKEdldC1JbXBvcnRlZFZtSWQgJGZuX2UpIC1lcSAkZm5fVm1JZCkpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LU9wRm9sZGVycyAkZm5fZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICRmbl90ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGZuX2lkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJGZuX3QgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdCAtYW5kIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fdCAndm1JZCcpIC1lcSAkZm5fVm1JZCAtb3IgW3N0cmluZ10oR2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkVm1JZCcpIC1lcSAkZm5fVm1JZCkpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LVByb3AgJGZuX3QgJ2ZvbGRlcnMnKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fZm91bmQgfCBXaGVyZS1PYmplY3QgeyAkbnVsbCAtbmUgJF8gfSkKfQoKIyBXaGV0aGVyIGFuIGVtcHR5IGZvbGRlciB0aGUgbWFjaGluZSdzIGZpbGVzIHdlcmUgaW4gbWF5IGdvOiBvbmx5IG9uZSBFYXN5Uk1NIG1hZGUgZm9yIGl0IChhIG1vdmUncyBuZXcgZm9sZGVyKSBvciBvbmUgd2l0aAojIHRoZSBtYWNoaW5lJ3MgbmFtZSwgYW5kIG5ldmVyIGEgZHJpdmUgcm9vdCwgYSBkZWZhdWx0IGZvbGRlciBvZiB0aGUgaG9zdCBvciBhIGZvbGRlciBhYm92ZSBvbmUuIEEgZm9sZGVyIHNvbWVvbmUgY2hvc2UKIyB0aGF0IGhlbGQgdGhpcyBtYWNoaW5lJ3MgZmlsZXMgYW5kIG5vdyBob2xkcyBub3RoaW5nIHN0YXlzOiBpdCBtYXkgYmUgd2hlcmUgb3RoZXJzIGdvIG5leHQuCmZ1bmN0aW9uIFRlc3QtVm1Pd25Gb2xkZXIoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtib29sXSRmbl9NYWRlLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICAkZm5fZGlyID0gJGZuX0ZvbGRlci5UcmltRW5kKCdcJykKICAgIGlmICgkZm5fZGlyLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluICRmbl9EZWZhdWx0cykgeyBpZiAoJGZuX2QgLWFuZCAoJGZuX2QuVHJpbUVuZCgnXCcpICsgJ1wnKS5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZmFsc2UgfSB9CiAgICByZXR1cm4gKCRmbl9NYWRlIC1vciAoJGZuX1ZtTmFtZSAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtTmFtZSkpCn0KCiMgUmVtb3ZlcyB0aGUgZm9sZGVycyBvZiBhIG1hY2hpbmUgdGhhdCBhcmUgbGVmdCBlbXB0eSBvbmNlIGl0LCBvciBpdHMgZmlsZXMsIGFyZSBnb25lLiBUd28ga2luZHMsIGJvdGggdGhlIG1hY2hpbmUncyBvd246CiMgICAqIHRoZSBmb2xkZXJzIG5hbWVkIGJ5IGl0cyBJRCB0aGF0IEh5cGVyLVYgbWFrZXMgKGEgcmVwbGljYSdzICJIeXBlci1WIFJlcGxpY2FcVmlydHVhbCBoYXJkIGRpc2tzXDxJRD4iIGFuZCBpdHMgbGlrZSksCiMgICAgIGJlbG93IHRoZSBtYWNoaW5lJ3Mgb3duIGZvbGRlcnMsIHRoZSBob3N0J3MgZGVmYXVsdCBmb2xkZXJzIGFuZCB0aGUgZm9sZGVycyBpdHMgZmlsZXMgd2VyZSBpbjsKIyAgICogdGhlIGZvbGRlcnMgaXRzIGZpbGVzIHdlcmUgaW46IG9uZSBhIG1vdmUgbWFkZSBvciBhIHJlY29yZCBuYW1lcywgb3Igb25lIHdpdGggdGhlIG1hY2hpbmUncyBuYW1lLgojICRmbl9GaWxlcyBhcmUgZmlsZXMgb2YgdGhlIG1hY2hpbmUgdGhhdCB3ZXJlIGRlbGV0ZWQgb3IgbGVmdCBiZWhpbmQsICRmbl9Sb290cyBpdHMgZm9sZGVycyBhcyBIeXBlci1WIGhhZCB0aGVtLgpmdW5jdGlvbiBSZW1vdmUtVm1FbXB0eUZvbGRlcnMoW3N0cmluZ10kZm5fVm1OYW1lLCBbc3RyaW5nXSRmbl9WbUlkLCAkZm5fRmlsZXMsIFtzdHJpbmdbXV0kZm5fUm9vdHMsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgICRmbl9ieUlkID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0CiAgICBpZiAoJGZuX1ZtSWQgLW5lICcnKSB7CiAgICAgICAgIyBBIGZvbGRlciBuYW1lZCBieSB0aGUgSUQgc2l0cyBpbiBvbmUgb2YgdGhvc2UgSHlwZXItViBtYWtlczogdGhlIG9uZSBhYm92ZSB0aGF0IGlzIHdoZXJlIGl0cyBvdGhlcnMgYXJlLgogICAgICAgICRmbl9iYXNlcyA9IEAoQCgkZm5fUm9vdHMpICsgQCgkZm5fRGVmYXVsdHMpKQogICAgICAgIGZvcmVhY2ggKCRmbl9hdCBpbiBAKEAoJGZuX1Jvb3RzKSArIEAoJGZuX0ZpbGVzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSB8IEZvckVhY2gtT2JqZWN0IHsgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXSRfKSB9KSB8IFdoZXJlLU9iamVjdCB7ICRfIH0pKSB7CiAgICAgICAgICAgICRmbl9kaXIgPSAoW3N0cmluZ10kZm5fYXQpLlRyaW1FbmQoJ1wnKQogICAgICAgICAgICBpZiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLW5lICRmbl9WbUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgW3ZvaWRdJGZuX2J5SWQuQWRkKCRmbl9kaXIpCiAgICAgICAgICAgICRmbl9iYXNlcyArPSBbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9kaXIpKQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fYmFzZSBpbiBAKCRmbl9iYXNlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0gfCBTZWxlY3QtT2JqZWN0IC1VbmlxdWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9yb290IGluIEAoJGZuX2Jhc2UsIChKb2luLVBhdGggJGZuX2Jhc2UgJ0h5cGVyLVYgUmVwbGljYScpKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3N1YiBpbiAoR2V0LVZtU3ViRm9sZGVyTmFtZXMpKSB7IFt2b2lkXSRmbl9ieUlkLkFkZCgoSm9pbi1QYXRoIChKb2luLVBhdGggJGZuX3Jvb3QgJGZuX3N1YikgJGZuX1ZtSWQpKSB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZm91bmQgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoR2V0LVZtS25vd25Gb2xkZXJzICRmbl9WbUlkKSkgewogICAgICAgICRmbl9kaXIgPSAoW3N0cmluZ10kZm5fay5wYXRoKS5UcmltRW5kKCdcJykKICAgICAgICBpZiAoJGZuX2RpciAtbmUgJycpIHsgJGZuX2ZvdW5kWyRmbl9kaXJdID0gKCRmbl9mb3VuZFskZm5fZGlyXSAtZXEgJHRydWUgLW9yICRmbl9rLm1hZGUgLWVxICR0cnVlKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9GaWxlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0pKSB7CiAgICAgICAgJGZuX2RpciA9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXSRmbl9mKQogICAgICAgIGlmICgkZm5fVm1JZCAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtSWQpIHsgY29udGludWUgfQogICAgICAgIGlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJ1ZpcnR1YWwgSGFyZCBEaXNrcycpIHsgJGZuX2RpciA9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fZGlyKSB9CiAgICAgICAgaWYgKCRmbl9WbU5hbWUgLW5lICcnIC1hbmQgJGZuX2RpciAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtTmFtZSAtYW5kIC1ub3QgJGZuX2ZvdW5kLkNvbnRhaW5zS2V5KCRmbl9kaXIpKSB7ICRmbl9mb3VuZFskZm5fZGlyXSA9ICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZGlyIGluICRmbl9ieUlkKSB7IFJlbW92ZS1FbXB0eVRyZWUgJGZuX2RpciAwIH0KICAgIGZvcmVhY2ggKCRmbl9kaXIgaW4gQCgkZm5fZm91bmQuS2V5cyB8IFNvcnQtT2JqZWN0IC1Qcm9wZXJ0eSBMZW5ndGggLURlc2NlbmRpbmcpKSB7CiAgICAgICAgaWYgKC1ub3QgKFRlc3QtVm1Pd25Gb2xkZXIgJGZuX2RpciAkZm5fVm1OYW1lICRmbl9mb3VuZFskZm5fZGlyXSAkZm5fRGVmYXVsdHMpKSB7IGNvbnRpbnVlIH0KICAgICAgICBmb3JlYWNoICgkZm5fc3ViIGluIChHZXQtVm1TdWJGb2xkZXJOYW1lcykpIHsgW3ZvaWRdKFJlbW92ZS1FbXB0eUZvbGRlciAoSm9pbi1QYXRoICRmbl9kaXIgJGZuX3N1YikgJGZuX0RlZmF1bHRzKSB9CiAgICAgICAgW3ZvaWRdKFJlbW92ZS1FbXB0eUZvbGRlciAkZm5fZGlyICRmbl9EZWZhdWx0cykKICAgIH0KfQoKIyBUaGUgZm9sZGVycyBhIHJlY29yZCBrbm93cyBhcyBpdHMgdmlydHVhbCBtYWNoaW5lJ3Mgb3duOiBvbmUgaXQgbWFkZSBmb3IgdGhlIG1hY2hpbmUncyBmaWxlcyAobWFkZSksIGFuZCB0aGUgb25lcyB0aGUKIyBtYWNoaW5lIHdhcyBtb3ZlZCBvciBjb3BpZWQgZnJvbSBvciB0by4KZnVuY3Rpb24gR2V0LU9wRm9sZGVycygkZm5fRSkgewogICAgJGZuX2ZvdW5kID0gQCgpCiAgICAkZm5fbW92ZXMgPSBAKCdzdG9yYWdlX21vdmUnLCAnbWlncmF0ZV9zZW5kJywgJ21pZ3JhdGVfcmVjZWl2ZScsICdpbXBvcnRfY29weScpCiAgICBmb3JlYWNoICgkZm5fbyBpbiBAKEdldC1Qcm9wICRmbl9FICdvdXRwdXRzJykpIHsKICAgICAgICAkZm5fayA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdraW5kJykKICAgICAgICAjIEEgZm9sZGVyIG1hZGUgb24gYSBzaGFyZSBpcyBub3QgYSBmb2xkZXIgb2YgdGhpcyBjb21wdXRlcjogbm8gbGF0ZXIgY2xlYW4tdXAgaGVyZSBnb2VzIHRvIGl0LgogICAgICAgIGlmICgkZm5fayAtZXEgJ21hZGVGb2xkZXInKSB7IGlmICgtbm90IChbc3RyaW5nXSRmbl9vLnZhbHVlKS5TdGFydHNXaXRoKCdcXCcpKSB7ICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9IFtzdHJpbmddJGZuX28udmFsdWU7IG1hZGUgPSAkdHJ1ZSB9IH0gfQogICAgICAgIGVsc2VpZiAoJGZuX2sgLWVxICdmb2xkZXInIC1hbmQgJGZuX21vdmVzIC1jb250YWlucyBbc3RyaW5nXSRmbl9FLmtpbmQpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICRmYWxzZSB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQpmdW5jdGlvbiBOZXctT3BUb21ic3RvbmUoJGZuX0UpIHsKICAgICRmbl90ID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgICAgIGtpbmQgPSBbc3RyaW5nXSRmbl9FLmtpbmQKICAgICAgICBhY3Rpb24gPSBbc3RyaW5nXSRmbl9FLmFjdGlvbgogICAgICAgIHZtSWQgPSAkZm5fRS52bUlkCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXSRmbl9FLnN0YXRlCiAgICAgICAgZW5kZWRBdCA9ICRmbl9FLmVuZGVkQXQKICAgICAgICBlcG9jaCA9IFtpbnRdJGZuX0UuZXBvY2gKICAgICAgICB0b21ic3RvbmVkQXQgPSAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9sZGVycyA9IEAoR2V0LU9wRm9sZGVycyAkZm5fRSkKICAgIH0KICAgICMgQW4gaW1wb3J0IGtlZXBzIHRoZSBJRCBvZiB0aGUgbWFjaGluZSBpdCByZWdpc3RlcmVkLCBhbmQgd2hhdCBpdCBjb3BpZWQgdW5kZXIgYW5vdGhlciBJRCwgc28gYm90aCBhcmUga25vd24gYWZ0ZXIgdGhlIHJlY29yZCBnb2VzLgogICAgJGZuX2lkID0gR2V0LUltcG9ydGVkVm1JZCAkZm5fRQogICAgaWYgKCRmbl9pZCAtbmUgJycpIHsgU2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkVm1JZCcgJGZuX2lkIH0KICAgICRmbl9jb3B5ID0gR2V0LUltcG9ydGVkQ29weSAkZm5fRQogICAgaWYgKCRudWxsIC1uZSAkZm5fY29weSAtYW5kIFtzdHJpbmddJGZuX0Uuc3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IFNldC1Qcm9wICRmbl90ICdpbXBvcnRlZCcgJGZuX2NvcHkgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgLS0tLSBhIGZvbGRlciBhIHJlcXVlc3QgYXNrcyB0byBoYXZlIG1hZGUgKGNyZWF0ZUZvbGRlcik6IG9ubHkgdGhlIGxldmVscyB0aGF0IGFyZSBtaXNzaW5nLCBuZXZlciBpbiBhIHN5c3RlbSBmb2xkZXIgb3IgdGhyb3VnaCBhIGxpbmsgLS0tLQojIFdoeSBhIGZvbGRlciBvZiB0aGlzIGNvbXB1dGVyIG1heSBub3QgYmUgbWFkZSAoJycgd2hlbiBpdCBtYXkpLgpmdW5jdGlvbiBHZXQtTmV3Rm9sZGVyUmVhc29uKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWd0IDI0OCAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnQSBuZXcgZm9sZGVyIG11c3QgYmUgb24gYSBkaXNrIG9mIHRoaXMgY29tcHV0ZXIsIGFzIEQ6XEV4cG9ydHMsIGFuZCBub3QgbG9uZ2VyIHRoYW4gMjQ4IGNoYXJhY3RlcnMuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX1BhdGguU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSkgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICBpZiAoJGZuX3NlZy5FbmRzV2l0aCgnLicpIC1vciAkZm5fc2VnLkVuZHNXaXRoKCcgJykpIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBwYXJ0IHRoYXQgaXMgbm90IGEgcGxhaW4gbmFtZS4nIH0KICAgIH0KICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJ0EgZHJpdmUgcm9vdCBpcyBub3QgbWFkZS4nIH0KICAgICRmbl9kcml2ZSA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX2Jsb2NrZWQgPSBAKCgkZm5fZHJpdmUgKyAnV2luZG93cycpLCAoJGZuX2RyaXZlICsgJ1Byb2dyYW0gRmlsZXMnKSwgKCRmbl9kcml2ZSArICdQcm9ncmFtIEZpbGVzICh4ODYpJyksICgkZm5fZHJpdmUgKyAnUHJvZ3JhbURhdGEnKSkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1dpbmRvd3MnLCAnUHJvZ3JhbUZpbGVzJywgJ1Byb2dyYW1GaWxlc1g4NicsICdDb21tb25BcHBsaWNhdGlvbkRhdGEnKSkgeyAkZm5fYmxvY2tlZCArPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCRmbl9uKSB9CiAgICBmb3JlYWNoICgkZm5fYiBpbiAkZm5fYmxvY2tlZCkgewogICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkpIHsgcmV0dXJuICdBIGZvbGRlciBpcyBub3QgbWFkZSBpbiBXaW5kb3dzLCBQcm9ncmFtIEZpbGVzIG9yIFByb2dyYW1EYXRhLicgfQogICAgfQogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9mdWxsKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBsZXZlbHMgb2YgYSBmb2xkZXIgdGhhdCBhcmUgbm90IHRoZXJlLCB0aGUgaGlnaGVzdCBmaXJzdC4gQSBsZXZlbCB0aGF0IGlzIGEgZmlsZSByZWZ1c2VzLgpmdW5jdGlvbiBHZXQtTWlzc2luZ0xldmVscyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fd2FsayA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKQogICAgJGZuX21pc3NpbmcgPSBAKCkKICAgIHdoaWxlICgtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl93YWxrKSAtYW5kICRmbl93YWxrLkxlbmd0aCAtZ3QgMiAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fd2FsaykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBoYXMgdGhlIG5hbWUgb2Ygb25lIG9mIHRoZSBmb2xkZXJzLCBzbyBpdCBjYW5ub3QgYmUgbWFkZS4nIH0KICAgICAgICAkZm5fbWlzc2luZyA9IEAoJGZuX3dhbGspICsgJGZuX21pc3NpbmcKICAgICAgICAkZm5fd2FsayA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX3dhbGspCiAgICB9CiAgICByZXR1cm4gJGZuX21pc3NpbmcKfQojIFdoYXQgYSBzY3JpcHQgYXNrcyBiZWZvcmUgaXQgc3RhcnRzOiBhIG1pc3NpbmcgZm9sZGVyIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIG1hZGUuIE5vdGhpbmcgaXMgbWFkZSBoZXJlLgpmdW5jdGlvbiBBc3NlcnQtTmV3Rm9sZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtTmV3Rm9sZGVyUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQogICAgJG51bGwgPSBAKEdldC1NaXNzaW5nTGV2ZWxzICRmbl9QYXRoKQp9CiMgTWFrZXMgYSByZXF1ZXN0ZWQgZm9sZGVyIGxldmVsIGJ5IGxldmVsLiBFdmVyeSBsZXZlbCBpcyB3cml0dGVuIGRvd24gKG1hZGVGb2xkZXIpIGJlZm9yZSBpdCBpcyBtYWRlLCBzbyB0aGF0IGEgUm9sbCBiYWNrIGFuZCBhIGxhdGVyCiMgY2xlYW4tdXAgY2FuIHRha2UgaXQgYXdheSBhZ2FpbiB3aGlsZSBpdCBpcyBlbXB0eS4gQSBzaGFyZSdzIGZvbGRlciBpcyBjaGVja2VkIGJ5IGl0cyBjYWxsZXIsIHdoaWNoIG9wZW5lZCB0aGUgc2hhcmUuCmZ1bmN0aW9uIE5ldy1SZXF1ZXN0ZWRGb2xkZXIoJGZuX0UsIFtzdHJpbmddJGZuX1BhdGgsIFtpbnRdJGZuX1N0ZXApIHsKICAgICRmbl9sb2NhbCA9IC1ub3QgJGZuX1BhdGguU3RhcnRzV2l0aCgnXFwnKQogICAgaWYgKCRmbl9sb2NhbCkgeyAkZm5fd2h5ID0gR2V0LU5ld0ZvbGRlclJlYXNvbiAkZm5fUGF0aDsgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0gfQogICAgJGZuX2xldmVscyA9IEAoR2V0LU1pc3NpbmdMZXZlbHMgJGZuX1BhdGgpCiAgICBpZiAoJGZuX2xldmVscy5Db3VudCAtZXEgMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2xldmVsIGluICRmbl9sZXZlbHMpIHsKICAgICAgICBpZiAoQCgkZm5fRS5vdXRwdXRzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnZhbHVlIC1lcSAkZm5fbGV2ZWwgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkuQ291bnQgLWVxIDApIHsgJG51bGwgPSBBZGQtT3BPdXRwdXQgJGZuX0UgJ21hZGVGb2xkZXInICRmbl9sZXZlbCAkZm5fU3RlcCAkZmFsc2UgJG51bGwgfQogICAgfQogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJGZuX0UgJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbGV2ZWwgaW4gJGZuX2xldmVscykgewogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2xldmVsKQogICAgICAgIGlmICgkZm5fbG9jYWwgLWFuZCAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX2xldmVsKSkgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQp9CiMgVGhlIGZvbGRlcnMgYW4gb3BlcmF0aW9uIG1hZGUgZ28gd2hlbiBpdCBkaWQgbm90IHN1Y2NlZWQsIGVhY2ggb25seSB3aGlsZSBpdCBob2xkcyBub3RoaW5nLCBkZWVwZXN0IGZpcnN0LgpmdW5jdGlvbiBSZW1vdmUtTWFkZUZvbGRlcnMoJGZuX0UpIHsKICAgICRmbl9tYWRlID0gQChAKCRmbl9FLm91dHB1dHMpIHwgV2hlcmUtT2JqZWN0IHsgJG51bGwgLW5lICRfIC1hbmQgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkKICAgIGZvcmVhY2ggKCRmbl9vIGluIEAoJGZuX21hZGUgfCBTb3J0LU9iamVjdCAtUHJvcGVydHkgeyAoW3N0cmluZ10kXy52YWx1ZSkuTGVuZ3RoIH0gLURlc2NlbmRpbmcpKSB7CiAgICAgICAgJGZuX2RpciA9IFtzdHJpbmddJGZuX28udmFsdWUKICAgICAgICBpZiAoJGZuX2Rpci5TdGFydHNXaXRoKCdcXCcpKSB7CiAgICAgICAgICAgICMgQSBzaGFyZSdzIGZvbGRlcjogYSBsaW5rIGlzIGxlZnQgYWxvbmUsIGFuZCBhIGRlbGV0ZSB0aGF0IGlzIG5vdCByZWN1cnNpdmUgdGFrZXMgb25seSBhbiBlbXB0eSBmb2xkZXIuCiAgICAgICAgICAgIHRyeSB7IGlmICgoW2ludF1bU3lzdGVtLklPLkZpbGVdOjpHZXRBdHRyaWJ1dGVzKCRmbl9kaXIpIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2RpciwgJGZhbHNlKSB9IH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9IGVsc2UgewogICAgICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9kaXIKICAgICAgICB9CiAgICB9Cn0KCiMgLS0tLSB3aGF0IGFuIGltcG9ydCB3aXRoIGEgbmV3IElEIGxlYXZlcyBvZiB0aGUgZXhwb3J0IGl0IGNvcGllZCAtLS0tCiMgVGhlIFNIQS0yNTYgb2YgYSBmaWxlLCByZWFkIGluIGxhcmdlIGJsb2NrczogR2V0LUZpbGVIYXNoIHJlYWRzIDQgS0IgYXQgYSB0aW1lLCBhbmQgaW4gYSBydW5uZXIgdGFzayB0b29rIG92ZXIgMTYgbWludXRlcyBmb3IgYSA0IEdCIGRpc2sKIyBvbiB0aGUgbGFiIGhvc3Q7IHRoaXMgdG9vayB1bmRlciAyICgyMDI2LTEyLTI2KS4KZnVuY3Rpb24gR2V0LVR4U2hhMjU2KFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9zdHJlYW0gPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5GaWxlU3RyZWFtKCRmbl9QYXRoLCBbU3lzdGVtLklPLkZpbGVNb2RlXTo6T3BlbiwgW1N5c3RlbS5JTy5GaWxlQWNjZXNzXTo6UmVhZCwgW1N5c3RlbS5JTy5GaWxlU2hhcmVdOjpSZWFkLCA0MTk0MzA0LCBbU3lzdGVtLklPLkZpbGVPcHRpb25zXTo6U2VxdWVudGlhbFNjYW4pCiAgICB0cnkgewogICAgICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9ibG9jayA9IE5ldy1PYmplY3QgYnl0ZVtdIDQxOTQzMDQKICAgICAgICAgICAgd2hpbGUgKCgkZm5fbiA9ICRmbl9zdHJlYW0uUmVhZCgkZm5fYmxvY2ssIDAsICRmbl9ibG9jay5MZW5ndGgpKSAtZ3QgMCkgeyAkbnVsbCA9ICRmbl9zaGEuVHJhbnNmb3JtQmxvY2soJGZuX2Jsb2NrLCAwLCAkZm5fbiwgJG51bGwsIDApIH0KICAgICAgICAgICAgJG51bGwgPSAkZm5fc2hhLlRyYW5zZm9ybUZpbmFsQmxvY2soJGZuX2Jsb2NrLCAwLCAwKQogICAgICAgICAgICByZXR1cm4gKFtTeXN0ZW0uQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5IYXNoKSAtcmVwbGFjZSAnLScsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9CiAgICB9IGZpbmFsbHkgeyAkZm5fc3RyZWFtLkRpc3Bvc2UoKSB9Cn0KIyBUaGUgSUQgb2YgdGhlIHZpcnR1YWwgbWFjaGluZSBhbiBpbXBvcnQgcmVjb3JkIHJlZ2lzdGVyZWQsIG9yICcnLgpmdW5jdGlvbiBHZXQtSW1wb3J0ZWRWbUlkKCRmbl9FKSB7CiAgICBpZiAoQCgnaW1wb3J0JywgJ2ltcG9ydF9jb3B5JykgLW5vdGNvbnRhaW5zIFtzdHJpbmddJGZuX0Uua2luZCkgeyByZXR1cm4gJycgfQogICAgZm9yZWFjaCAoJGZuX28gaW4gQChHZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycpKSB7IGlmIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fbyAna2luZCcpIC1lcSAndm0nKSB7IHJldHVybiBbc3RyaW5nXSRmbl9vLnZhbHVlIH0gfQogICAgcmV0dXJuICcnCn0KIyBXaGF0IGFuIGltcG9ydCB3aXRoIGEgY29weSBhbmQgYSBuZXcgSUQgY29waWVkIHVuZGVyIHRoZSBleHBvcnRlZCBtYWNoaW5lJ3MgSUQsIGFzIGl0cyByZWNvcmQga2VlcHMgaXQ6IHt2bUlkICh0aGUgbmV3IG9uZSksIG5hbWUsIHJvb3QsCiMgZmlsZXN9OyAkbnVsbCBmb3IgYW55dGhpbmcgZWxzZS4gT25seSBjb25maWd1cmF0aW9uLCBndWVzdCBzdGF0ZSBhbmQgcnVudGltZSBzdGF0ZSBmaWxlcyBvZiB0aGUgZXhwb3J0J3MgbWFuaWZlc3QgYXJlIGluIGl0LgpmdW5jdGlvbiBHZXQtSW1wb3J0ZWRDb3B5KCRmbl9FKSB7CiAgICBpZiAoW3N0cmluZ10kZm5fRS5raW5kIC1uZSAnaW1wb3J0X2NvcHknIC1vciBbc3RyaW5nXShHZXQtUHJvcCAoR2V0LVByb3AgJGZuX0UgJ3BhcmFtcycpICdtb2RlJykgLW5lICduZXdJZCcpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9pZCA9IEdldC1JbXBvcnRlZFZtSWQgJGZuX0UKICAgICRmbl9yb290ID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0UucGFyYW1zICdmaW5hbCcpCiAgICBpZiAoJGZuX2lkIC1lcSAnJyAtb3IgJGZuX3Jvb3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fZmlsZXMgPSBAKEdldC1Qcm9wICRmbl9FLnBhcmFtcyAnZmlsZXMnIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10oR2V0LVByb3AgJF8gJ3BhdGgnKSAtbWF0Y2ggJ14oVmlydHVhbCBNYWNoaW5lc3xTbmFwc2hvdHMpXFxbXlxcXStcLih2bWN4fHZtcnN8dm1nc3x2c3Z8YmluKSQnIH0pCiAgICBpZiAoJGZuX2ZpbGVzLkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHZtSWQgPSAkZm5faWQ7IG5hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRS5wYXJhbXMgJ3ZtTmFtZScpOyByb290ID0gJGZuX3Jvb3Q7IGZpbGVzID0gJGZuX2ZpbGVzIH0KfQojIFRoZSBmaW5pc2hlZCBpbXBvcnRzIHRoaXMgaG9zdCByZW1lbWJlcnMsIGZyb20gaXRzIHJlY29yZHMgYW5kIGZyb20gdGhlIHRvbWJzdG9uZXMgb2Ygb2xkIG9uZXM6IHtvcElkLCBjb3B5fS4KZnVuY3Rpb24gR2V0LUltcG9ydGVkQ29waWVzIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9pZCB9IGNhdGNoIHsgJGZuX2UgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSAtb3IgW3N0cmluZ10kZm5fZS5zdGF0ZSAtbmUgJ3N1Y2NlZWRlZCcpIHsgY29udGludWUgfQogICAgICAgICRmbl9jb3B5ID0gR2V0LUltcG9ydGVkQ29weSAkZm5fZQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvcHkpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1AeyBvcElkID0gJGZuX2lkOyBjb3B5ID0gJGZuX2NvcHkgfSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVG9tYnN0b25lcycpKSB7CiAgICAgICAgJGZuX3QgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl90ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkZm5faWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkZm5fdCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl90IC1hbmQgJG51bGwgLW5lIChHZXQtUHJvcCAkZm5fdCAnaW1wb3J0ZWQnKSkgeyAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IG9wSWQgPSAkZm5faWQ7IGNvcHkgPSAkZm5fdC5pbXBvcnRlZCB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQojIFdoaWNoIG9mIHRob3NlIGNvcGllZCBmaWxlcyBhcmUgc3RpbGwgdGhlcmUgYW5kIGFyZSBub2JvZHknczoge2luZGV4LCBwYXRoLCBzaXplfS4gQSBmaWxlIGlzIG9uZSBvbmx5IHdoZW4gaXQgaXMgc3RpbGwgd2hhdCB3YXMgY29waWVkCiMgKHNpemUgYW5kIFNIQS0yNTYpLCBpbiB0aGUgZm9sZGVyIHRoZSBpbXBvcnQgbWFkZSwgbmFtZWQgYnkgYW4gSUQgdGhhdCBpcyBuZWl0aGVyIHRoZSBuZXcgbWFjaGluZSdzIG5vciBvbmUgb2YgaXRzIGNoZWNrcG9pbnRzJywgYW5kIG5vdAojIG5hbWVkIGJ5IGFueSBvZiBpdHMgc2V0dGluZ3MuIE5vdGhpbmcgaXMgb25lIHdoaWxlIGFub3RoZXIgbWFjaGluZSB1c2VzIHRoZSBmb2xkZXIsIG9yIHdoaWxlIEh5cGVyLVYgY2Fubm90IGJlIHJlYWQuCmZ1bmN0aW9uIEdldC1JbXBvcnRTdHJheXMoJGZuX0NvcHkpIHsKICAgICRmbl9yb290ID0gKFtzdHJpbmddJGZuX0NvcHkucm9vdCkuVHJpbUVuZCgnXCcpCiAgICBpZiAoJGZuX3Jvb3QgLWVxICcnIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9yb290IC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiBAKCkgfQogICAgJGZuX2lkID0gKFtzdHJpbmddJGZuX0NvcHkudm1JZCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fa2VlcCA9IEB7ICRmbl9pZCA9ICR0cnVlIH0KICAgICRmbl9uYW1lZCA9IEB7fQogICAgdHJ5IHsKICAgICAgICAkZm5fZnUgPSBHZXQtVm1GaWxlVXNlIEAoKQogICAgICAgICRmbl90b3AgPSAkZm5fcm9vdC5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX2Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgICAgIGlmICgoJGZuX2tleSAtZXEgJGZuX3RvcCAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl90b3AgKyAnXCcpKSAtYW5kIFtzdHJpbmddJGZuX2Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5faWQpIHsgcmV0dXJuIEAoKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKENvbnZlcnRUby1HdWlkVGV4dCAkXy5JZCkgLWVxICRmbl9pZCB9KSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsgJGZuX2tlZXBbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCldID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpLlRvTG93ZXJJbnZhcmlhbnQoKSAtbmUgJGZuX2lkKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Byb3AgaW4gJGZuX3NldC5QU09iamVjdC5Qcm9wZXJ0aWVzKSB7CiAgICAgICAgICAgICAgICAkZm5fdGV4dCA9IFtzdHJpbmddJGZuX3Byb3AuVmFsdWUKICAgICAgICAgICAgICAgIGlmICgkZm5fdGV4dCAtbWF0Y2ggJ1wuKHZtY3h8dm1yc3x2bWdzfHZzdnxiaW4pJCcpIHsgJGZuX25hbWVkWygkZm5fdGV4dCAtc3BsaXQgJ1xcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkdHJ1ZSB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgcmV0dXJuIEAoKSB9CiAgICAkZm5fZm91bmQgPSBAKCkKICAgICRmbl9pbmRleCA9IC0xCiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9Db3B5LmZpbGVzKSkgewogICAgICAgICRmbl9pbmRleCsrCiAgICAgICAgJGZuX3BhcnRzID0gKFtzdHJpbmddJGZuX2YucGF0aCkuU3BsaXQoW2NoYXJbXV1AKCdcJykpCiAgICAgICAgJGZuX2xlYWYgPSBbc3RyaW5nXSRmbl9wYXJ0c1skZm5fcGFydHMuQ291bnQgLSAxXQogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoKCRmbl9sZWFmIC1yZXBsYWNlICdcLlteLl0qJCcsICcnKSwgW3JlZl0kZm5fZykpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fa2VlcC5Db250YWluc0tleSgkZm5fZy5Ub1N0cmluZygpKSAtb3IgJGZuX25hbWVkLkNvbnRhaW5zS2V5KCRmbl9sZWFmLlRvTG93ZXJJbnZhcmlhbnQoKSkpIHsgY29udGludWUgfQogICAgICAgICRmbl9wYXRoID0gSm9pbi1QYXRoICRmbl9yb290IChbc3RyaW5nXSRmbl9mLnBhdGgpCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhdGggLVBhdGhUeXBlIExlYWYpIC1vciAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX3BhdGgpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX3BhdGggJHRydWUpIC1uZSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3NpemUgPSBbbG9uZ10oW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fcGF0aCkuTGVuZ3RoCiAgICAgICAgICAgIGlmICgkZm5fc2l6ZSAtbmUgW2xvbmddJGZuX2Yuc2l6ZSAtb3IgKEdldC1UeFNoYTI1NiAkZm5fcGF0aCkgLW5lIFtzdHJpbmddJGZuX2Yuc2hhMjU2KSB7IGNvbnRpbnVlIH0KICAgICAgICB9IGNhdGNoIHsgY29udGludWUgfQogICAgICAgICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdQHsgaW5kZXggPSAkZm5faW5kZXg7IHBhdGggPSAkZm5fcGF0aDsgc2l6ZSA9ICRmbl9zaXplIH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQojIERlbGV0ZXMgd2hhdCBHZXQtSW1wb3J0U3RyYXlzIG5hbWVzIChhbGwgb2YgaXQsIG9yIHRoZSBvbmUgYXQgJGZuX09ubHkpIGFuZCByZXR1cm5zIHRoZSBwYXRocyB0aGF0IHdlbnQuIEEgZmlsZSBIeXBlci1WIGhvbGRzIG9wZW4gc3RheXMuCiMgVGhleSBjYXJyeSB0aGUgZXhwb3J0ZWQgbWFjaGluZSdzIElELCB3aGljaCB0aGUgc2VydmVyIG1heSBsaXN0IGFzIHJlZ2lzdGVyZWQgZWxzZXdoZXJlLCBzbyBSZW1vdmUtRmlsZVNhZmVseSB3b3VsZCBrZWVwIGV2ZXJ5IG9uZS4KZnVuY3Rpb24gUmVtb3ZlLUltcG9ydFN0cmF5cygkZm5fQ29weSwgW2ludF0kZm5fT25seSA9IC0xKSB7CiAgICAkZm5fZ29uZSA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtSW1wb3J0U3RyYXlzICRmbl9Db3B5KSkgewogICAgICAgIGlmICgkZm5fT25seSAtZ2UgMCAtYW5kIFtpbnRdJGZuX3MuaW5kZXggLW5lICRmbl9Pbmx5KSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoW3N0cmluZ10kZm5fcy5wYXRoKTsgJGZuX2dvbmUgKz0gW3N0cmluZ10kZm5fcy5wYXRoIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIH0KICAgIHJldHVybiAkZm5fZ29uZQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIEEgVk0gYnkgaXRzIElEIGFzIEh5cGVyLVYncyBXTUkgc2hvd3MgaXQgYXQgdGhpcyBtb21lbnQ6IHtzdGF0dXNlcyAoT3BlcmF0aW9uYWxTdGF0dXMpLCBlbmFibGVkU3RhdGUsIHJvb3QgKHdoZXJlIGl0cyBjb25maWd1cmF0aW9uIGlzKX0sCiMgb3IgJG51bGwgd2hlbiB0aGlzIGhvc3QgaGFzIG5vIHN1Y2ggVk0uIE5ldmVyIGZyb20gR2V0LVZNOiBpbiBhIHByb2Nlc3MgdGhhdCBsaXZlcyBvbiAodGhlIHJ1bm5lciksIEdldC1WTSBoYW5kcyBiYWNrIHRoZSBvYmplY3QgaXQgbWFkZQojIGJlZm9yZSwgYW5kIGEgVk0gdGhhdCBhcnJpdmVkIGR1cmluZyBhIG1vdmUga2VwdCAibWlncmF0aW5nIiB0aGVyZSBmb3IgZ29vZCAoc2VlbiBvbiB0aGUgbGFiLCBXMy0zKTsgTXN2bV9Db21wdXRlclN5c3RlbSBpcyByZWFkIGFuZXcuCmZ1bmN0aW9uIEdldC1WbUNpbU5vdyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkXyAnTmFtZScpKSAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9ICcnCiAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpIC1lcSAkZm5faWQpIHsgJGZuX3Jvb3QgPSBHZXQtVGV4dCAkZm5fc2V0ICdDb25maWd1cmF0aW9uRGF0YVJvb3QnIH0KICAgIH0KICAgICRmbl9zdGF0dXNlcyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3YgaW4gQChHZXQtUHJvcCAkZm5fY3NbMF0gJ09wZXJhdGlvbmFsU3RhdHVzJykpIHsgaWYgKCRudWxsIC1uZSAkZm5fdikgeyAkZm5fc3RhdHVzZXMgKz0gW2ludF0kZm5fdiB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc3RhdHVzZXMgPSAkZm5fc3RhdHVzZXM7IGVuYWJsZWRTdGF0ZSA9IFtpbnRdKEdldC1Qcm9wICRmbl9jc1swXSAnRW5hYmxlZFN0YXRlJyk7IHJvb3QgPSAkZm5fcm9vdCB9Cn0KIyBUaGUgYXdhaXQgc3RlcCBvZiBhIHJlY2VpdmU6ICdkb25lJyB3aGVuIGEgVk0gd2l0aCB0aGlzIElEIGlzIHJlZ2lzdGVyZWQgb24gdGhpcyBob3N0IGFuZCBzZXR0bGVkIChubyBzZWNvbmRhcnkgc3RhdHVzOiBIeXBlci1WIGlzIG5vdAojIHdvcmtpbmcgb24gaXQpLCBhbmQgaXRzIGNvbmZpZ3VyYXRpb24gaXMgaW4gdGhlIGZvbGRlciB0aGUgcmVjZWl2ZSBtYWRlOyAnbm90ZG9uZScgb3RoZXJ3aXNlOiBub3QgdGhlcmUgeWV0LCBzdGlsbCBhcnJpdmluZywgb3Igc29tZXdoZXJlCiMgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX25vdyA9IEdldC1WbUNpbU5vdyAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fbm93KSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fbm93LnN0YXR1c2VzKSkgeyBpZiAoJGZuX3MgLWdlIDMyNzY4KSB7IHJldHVybiAnbm90ZG9uZScgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoSW5zaWRlIChbc3RyaW5nXSRmbl9ub3cucm9vdCkgJGZuX0ZvbGRlcikpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KIyBUcnVlIHdoZW4gdGhpcyBob3N0IGhhcyB0aGUgVk0sIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCAoYSBWTSBIeXBlci1WIGlzIHN0aWxsIGJyaW5naW5nIGluIGlzIHBsYW5uZWQgZmlyc3QpOiBhIHJlY2VpdmUgaXMgdGhlbiBuZXZlcgojIHJlbGVhc2VkICh2bV9hcnJpdmVkKS4KZnVuY3Rpb24gVGVzdC1WbUhlcmVPclBsYW5uZWQoW3N0cmluZ10kZm5fVm1JZCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJG51bGwgLW5lIChHZXQtVm1DaW1Ob3cgJGZuX2lkKSkgeyByZXR1cm4gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9wY3MgJ05hbWUnKSkgLWVxICRmbl9pZCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIFZNIGEgbWlncmF0aW9uIGpvYiBtb3ZlczogaXRzIFZpcnR1YWxTeXN0ZW1OYW1lLCBlbHNlIHRoZSBjb21wdXRlciBzeXN0ZW0gdGhlIGpvYiBuYW1lcyBhcyBhZmZlY3RlZDsgJycgd2hlbiBuZWl0aGVyIHNheXMuCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25Kb2JWbSgkZm5fSikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX0ogJ1ZpcnR1YWxTeXN0ZW1OYW1lJykKICAgIGlmICgkZm5faWQgLW5lICcnKSB7IHJldHVybiAkZm5faWQgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fSiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScpIHsgcmV0dXJuIChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fYSAnTmFtZScpKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJbnN0YW5jZUlEIG9mIHRoZSBuZXdlc3QgbWlncmF0aW9uIGpvYiAoTXN2bV9NaWdyYXRpb25Kb2IpIG9mIHRoaXMgVk0gc3VibWl0dGVkIGF0IG9yIGFmdGVyICRmbl9BZnRlciwgb3IgJG51bGwuICRmbl9BZnRlciBpcyB0aGUgc3RlcCdzCiMgc3RhcnRpbmdBdCwgd2hpY2ggdGhlIGpvdXJuYWwgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgd2FzIHN0YXJ0ZWQsIHNvIGEgam9iIGZvdW5kIGhlcmUgaXMgdGhlIHN0ZXAncyBvd24gKHRoZSBjb250cmFjdCdzIGxvc3QtSUQgcnVsZSkuCiMgSHlwZXItViBnaXZlcyBUaW1lU3VibWl0dGVkIGluIHdob2xlIHNlY29uZHMgKGEgam9iIHN1Ym1pdHRlZCAwLjQgcyBhZnRlciBzdGFydGluZ0F0IHNob3dzIHRoZSBzZWNvbmQgYmVmb3JlIGl0KSwgc28gdGhlIHR3byBhcmUKIyBjb21wYXJlZCB0byB0aGUgc2Vjb25kLiBBIHN0ZXAgdXNlcyBpdCBpbiBpdHMgRmluZC1TdGVwIGZ1bmN0aW9uOyB0aGUgcnVubmVyIHRoZW4gd2F0Y2hlcyB0aGUgam9iIGJ5IHRoYXQgSUQgYW5kIG5ldmVyIHN0YXJ0cyBhIHNlY29uZCBvbmUuCmZ1bmN0aW9uIEZpbmQtTWlncmF0aW9uSm9iKFtzdHJpbmddJGZuX1ZtSWQsICRmbl9BZnRlcikgewogICAgJGZuX3NpbmNlID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0FmdGVyCiAgICAkZm5fd2FudCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX3NpbmNlIC1vciAkZm5fd2FudCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zaW5jZSA9ICRmbl9zaW5jZS5BZGRUaWNrcygtKCRmbl9zaW5jZS5UaWNrcyAlIFtUaW1lU3Bhbl06OlRpY2tzUGVyU2Vjb25kKSkKICAgICRmbl9iZXN0ID0gJG51bGwKICAgICRmbl9iZXN0QXQgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9NaWdyYXRpb25Kb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX2ogJ1RpbWVTdWJtaXR0ZWQnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYXQpIHsgY29udGludWUgfQogICAgICAgICRmbl9hdCA9IChbZGF0ZXRpbWVdJGZuX2F0KS5Ub1VuaXZlcnNhbFRpbWUoKQogICAgICAgIGlmICgkZm5fYXQgLWx0ICRmbl9zaW5jZSAtb3IgJGZuX2F0IC1sZSAkZm5fYmVzdEF0KSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKEdldC1NaWdyYXRpb25Kb2JWbSAkZm5faikgLW5lICRmbl93YW50KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYmVzdCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICRmbl9iZXN0QXQgPSAkZm5fYXQKICAgIH0KICAgIHJldHVybiAkZm5fYmVzdAp9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBFdmVyeSBmaWxlIHVuZGVyIGEgZm9sZGVyLCBhdCBtb3N0IGVpZ2h0IGxldmVscyBhbmQgMiwwMDAgZmlsZXMgZGVlcCAoYSBsZWZ0b3ZlcidzIG9yIGFuIGFycml2aW5nIFZNJ3MgZm9sZGVyLCBuZXZlciBhIHdob2xlIHZvbHVtZSkuCmZ1bmN0aW9uIEdldC1UcmVlRmlsZXMoW3N0cmluZ10kZm5fRGlyLCAkZm5fQWNjLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgOCAtb3IgJGZuX0FjYy5Db3VudCAtZ3QgMjAwMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkZm5fRGlyKSkgeyBbdm9pZF0kZm5fQWNjLkFkZCgkZm5fZikgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRGlyKSkgeyBHZXQtVHJlZUZpbGVzICRmbl9kICRmbl9BY2MgKCRmbl9EZXB0aCArIDEpIH0KfQojIFRoZSBieXRlcyBvZiB0aGUgZmlsZXMgdW5kZXIgYSBmb2xkZXIgKEdldC1UcmVlRmlsZXMnIGJvdW5kcykuCmZ1bmN0aW9uIEdldC1Gb2xkZXJCeXRlcyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZmlsZXMgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIEdldC1UcmVlRmlsZXMgJGZuX1BhdGggJGZuX2ZpbGVzIDAKICAgICRmbl9zdW0gPSBbbG9uZ10wCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsgJGZuX3N1bSArPSAoW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fZikuTGVuZ3RoIH0KICAgIHJldHVybiAkZm5fc3VtCn0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIHRoZSBzdGVwJ3Mgb3duIGpvYiB3aGVuIHRoZSBqb3VybmFsIGxvc3QgaXQgKGEgUmVzdW1lIG9mIGEgc3RlcCB0aGF0IGhhZCBzdGFydGVkIG9uZSksIG9yICRudWxsLgojICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIFRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoYXQgam9iIGJ5IGl0cyBJRCBpbnN0ZWFkIG9mIHN0YXJ0aW5nIHRoZSBzdGVwIGFnYWluIChGaW5kLU1pZ3JhdGlvbkpvYiwgaHZsaWIpLgojICAgUmVhZC1Kb2ItSy1OICAgICAkRSAkU3RlcCAgICAgZm9yIGEgc3RlcCB3aG9zZSBqb2IgaXMgbm90IGEgSHlwZXItViBvciBCSVRTIGpvYiAoam9iS2luZCBjbHVzdGVyKTogdGhlIGpvYiBhcyBSZWFkLUpvYkluZm8gc2hhcGVzIGl0LgojICAgR2V0LVByb2dyZXNzLUstTiAkRSAkU3RlcCAgICAgZm9yIGFuIGF3YWl0IHN0ZXA6IHtieXRlcywgdG90YWx9IG9mIHdoYXQgaGFzIGFycml2ZWQgc28gZmFyOyBncm93dGggaXMgcHJvZ3Jlc3MgYW5kIGtlZXBzIHRoZSBob2xkIGxpdmUuCiMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAge2FsaXZlOiB0cnVlfSBzYXlzIHRoZSB3b3JrIGdvZXMgb24gd2l0aCBub3RoaW5nIG5ldyB0byBjb3VudDogcHJvZ3Jlc3MgbW92ZXMgb25jZSBhIG1pbnV0ZSB0aGVuLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KIwojIEFuIGF3YWl0IHN0ZXAgKGEgc3RlcCBkZWZpbmVkIHdpdGggYXdhaXQsIEFEUi0wMTE1IHNlY3Rpb24gMS4yOiB0aGUgcmVjZWl2ZSBoYWxmIG9mIGEgbW92ZSBiZXR3ZWVuIHR3byBob3N0cykgc3RhcnRzIG5vIGpvYiBhbmQgbm8KIyB3b3JrLiBJdHMgSW52b2tlIGZ1bmN0aW9uIGlzIG9wdGlvbmFsOyB0aGUgcnVubmVyIGFza3MgaXRzIFRlc3QgZnVuY3Rpb24gZXZlcnkgcGFzcyB1bnRpbCBpdCBzYXlzIGRvbmUgKG9yIGZhaWxlZCksIGFuZCByZWFkcyBpdHMKIyBHZXQtUHJvZ3Jlc3MgZnVuY3Rpb24gZm9yIGdyb3d0aC4gTm90aGluZyBlbmRzIHRoZSB3YWl0IGJ1dCBpdHMgZWZmZWN0LCBhIGZhaWx1cmUsIG9wX3BhaXJfZW5kICh0aGUgc2VydmVyJ3MgcmVsZWFzZSwgb3BzL3NyYy9saWIudHh0KSwKIyBhIGJvb3Qgb3IgYSBzdG9wcGVkIHJ1bm5lciAoaW50ZXJydXB0ZWQsIGFzIGZvciBhbnkgc3RlcCkuCgpmdW5jdGlvbiBHZXQtUnVubmVyU2Vjb25kcyB7IHJldHVybiA1IH0KCiMgLS0tLSBjYWxsaW5nIGEgZnVuY3Rpb24gb2YgYSBzdGVwcyBmaWxlIGJ5IG5hbWUgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUsICRFLCAkU3RlcCwgJEV4dHJhKSB7CiAgICAkY21kID0gR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRjbWQpIHsgcmV0dXJuICRudWxsIH0KICAgICRvdXQgPSBAKCRjbWQuU2NyaXB0QmxvY2suSW52b2tlKCRFLCAkU3RlcCwgJEV4dHJhKSkKICAgIGlmICgkb3V0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICAkbGFzdCA9ICRvdXRbJG91dC5Db3VudCAtIDFdCiAgICAjIGEgaGFzaHRhYmxlIG9yIGEgc3RyaW5nIGNvbWVzIGJhY2sgd3JhcHBlZDsgYSBbcHNjdXN0b21vYmplY3RdIG11c3Qgc3RheSBhcyBpdCBpcyAoaXRzIEJhc2VPYmplY3QgaGFzIG5vIHByb3BlcnRpZXMpCiAgICBpZiAoJGxhc3QgLWlzIFtTeXN0ZW0uTWFuYWdlbWVudC5BdXRvbWF0aW9uLlBTT2JqZWN0XSkgewogICAgICAgICRiYXNlID0gJGxhc3QucHNvYmplY3QuQmFzZU9iamVjdAogICAgICAgIGlmICgkYmFzZSAtaXNub3QgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNDdXN0b21PYmplY3RdKSB7IHJldHVybiAkYmFzZSB9CiAgICB9CiAgICByZXR1cm4gJGxhc3QKfQpmdW5jdGlvbiBUZXN0LVN0ZXBGdW5jdGlvbihbc3RyaW5nXSROYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkKfQojIHtjb2RlLCBtZXNzYWdlfSBvZiBhbiBleGNlcHRpb24gcmFpc2VkIGJ5IFN0b3AtV2l0aCAoaXQgd3JhcHMgdGhyb3VnaCBJbnZva2UgaW50byBvdGhlciBleGNlcHRpb25zKSwgb3IgYSBnZW5lcmljIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVN0b3BFcnJvcigkRXJyKSB7CiAgICAkdGV4dCA9ICcnCiAgICAkZXggPSAkRXJyLkV4Y2VwdGlvbgogICAgd2hpbGUgKCRudWxsIC1uZSAkZXgpIHsgJHRleHQgKz0gJyAnICsgJGV4Lk1lc3NhZ2U7ICRleCA9ICRleC5Jbm5lckV4Y2VwdGlvbiB9CiAgICAkbSA9IFtyZWdleF06Ok1hdGNoKCR0ZXh0LCAnRUFTWVJNTS1TVE9QOihbYS16XVthLXowLTlfXXswLDM5fSk6KFteIl0qKScpCiAgICBpZiAoJG0uU3VjY2VzcykgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkbS5Hcm91cHNbMV0uVmFsdWU7IG1lc3NhZ2UgPSAkbS5Hcm91cHNbMl0uVmFsdWUuVHJpbSgpIH0gfQogICAgJG1zZyA9IFtzdHJpbmddJEVyci5FeGNlcHRpb24uTWVzc2FnZQogICAgIyBBbiBhZGRyZXNzIGluIGFuIGVycm9yIG9mIGEgY21kbGV0IGlzIG5ldmVyIHNob3duIChhIGRvd25sb2FkJ3Mgc291cmNlIG1heSBjYXJyeSBhIHRva2VuKTogYW55IG9uZSBpcyByZXBsYWNlZCBiZWZvcmUgdGhlIHRleHQgaXMga2VwdC4KICAgICRtc2cgPSBbcmVnZXhdOjpSZXBsYWNlKCRtc2csICcoP2kpXGJbYS16XVthLXowLTkrLi1dezEsOX06Ly9cUysnLCAnKGFkZHJlc3MgaGlkZGVuKScpCiAgICBpZiAoJG1zZy5MZW5ndGggLWd0IDQwMCkgeyAkbXNnID0gJG1zZy5TdWJzdHJpbmcoMCwgNDAwKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnY29tbWFuZF9mYWlsZWQnOyBtZXNzYWdlID0gJG1zZyB9Cn0KZnVuY3Rpb24gR2V0LVN0ZXBzTW9kdWxlUGF0aCgkRSkgewogICAgJHNoYSA9IFtzdHJpbmddJEUuc3RlcHNTaGEKICAgIGlmICgkc2hhLkxlbmd0aCAtbHQgOCkgeyByZXR1cm4gJG51bGwgfQogICAgJHRhaWwgPSAnLXN0ZXBzLScgKyAkc2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lLkVuZHNXaXRoKCR0YWlsLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZi5GdWxsTmFtZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIExvYWRzIHRoZSBzdGVwcyBmaWxlIGFuIGVudHJ5IHJ1bnMgb24sIGFmdGVyIGl0cyBTSEEtMjU2IG1hdGNoZWQgdGhlIGVudHJ5J3MuICRmYWxzZSB3aGVuIGl0IGlzIG5vdCB0aGVyZSBvciB3YXMgY2hhbmdlZC4KZnVuY3Rpb24gSW1wb3J0LVN0ZXBzRm9yKCRFKSB7CiAgICAkcGF0aCA9IEdldC1TdGVwc01vZHVsZVBhdGggJEUKICAgIGlmICgkbnVsbCAtZXEgJHBhdGgpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkdGV4dCA9IFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRwYXRoLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICR0ZXh0KSAtbmUgW3N0cmluZ10kRS5zdGVwc1NoYSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgJHBhdGggLUZvcmNlIC1HbG9iYWwgLURpc2FibGVOYW1lQ2hlY2tpbmcKICAgIHJldHVybiAkdHJ1ZQp9CgojIC0tLS0gZW50cnkgY2hhbmdlcyAoZXZlcnkgb25lIGlzIHJlYWQgYWdhaW4gdW5kZXIgdGhlIG11dGV4LCBzbyBhIHJlcXVlc3QgdGhhdCBjYW1lIGluIG1lYW53aGlsZSBpcyBuZXZlciBvdmVyd3JpdHRlbikgLS0tLQpmdW5jdGlvbiBHZXQtRW50cnlPcGVuKCRFKSB7IHJldHVybiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB9CmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVBlcmNlbnQoJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICBpZiAoJHN0ZXBzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICAkc3VtID0gMAogICAgZm9yZWFjaCAoJHMgaW4gJHN0ZXBzKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdkb25lJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3NraXBwZWQnKSB7ICRzdW0gKz0gMTAwIH0gZWxzZWlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsgJHN1bSArPSBbaW50XSRzLnBlcmNlbnQgfQogICAgfQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnIChbaW50XVttYXRoXTo6Rmxvb3IoJHN1bSAvICRzdGVwcy5Db3VudCkpCn0KZnVuY3Rpb24gU2V0LUVudHJ5U2FmZSgkRSwgJFNhZmUpIHsKICAgIGlmICgkbnVsbCAtZXEgJFNhZmUpIHsgcmV0dXJuIH0KICAgIFNldC1Qcm9wICRFICdzYWZlU3RhdGUnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IFtzdHJpbmddJFNhZmUuY29kZTsgdGV4dCA9IFtzdHJpbmddJFNhZmUudGV4dCB9KQp9CmZ1bmN0aW9uIEdldC1EZWZhdWx0U2FmZSgkRSwgJFN0ZXApIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsKICAgICAgICBjb2RlID0gKFtzdHJpbmddJEUua2luZCArICcuJyArIFtzdHJpbmddJFN0ZXAubmFtZSkKICAgICAgICB0ZXh0ID0gKCdUaGUgb3BlcmF0aW9uIGlzIHBhdXNlZCBhdCB0aGUgc3RlcCAiJyArIFtzdHJpbmddJFN0ZXAudGl0bGUgKyAnIi4gUmVzdW1lIGNvbnRpbnVlcyBpdDsgUm9sbCBiYWNrIHVuZG9lcyB3aGF0IGl0IGRpZC4nKQogICAgfQp9CiMgVGhlIHBsYWNlIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCBub3csIGZyb20gdGhlIHN0ZXBzIGZpbGUgd2hlbiBpdCBzYXlzLCBlbHNlIGdlbmVyaWMuCmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVNhZmUoJEUsICRTdGVwKSB7CiAgICAkc2FmZSA9ICRudWxsCiAgICAkbmFtZSA9ICdHZXQtU2FmZS0nICsgW3N0cmluZ10kRS5raW5kCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpIHsKICAgICAgICB0cnkgeyAkc2FmZSA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7ICRzYWZlID0gJG51bGwgfQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkc2FmZSkgeyAkc2FmZSA9IEdldC1EZWZhdWx0U2FmZSAkRSAkU3RlcCB9CiAgICBTZXQtRW50cnlTYWZlICRFICRzYWZlCn0KIyBTYXZlcyB0aGUgZW50cnkgb25seSBpZiBpdCBpcyBzdGlsbCB0aGUgb25lIHRoaXMgcGFzcyByZWFkOiBhIHJlcXVlc3QgKFJlc3VtZSwgQ2xvc2UpIHRoYXQgY2hhbmdlZCBpdCBtZWFud2hpbGUgd2lucy4gJHRydWUgd2hlbiBzYXZlZC4KZnVuY3Rpb24gU2F2ZS1SdW5uZXJFbnRyeSgkRSwgW2Jvb2xdJFByb2dyZXNzKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93IC1vciBbaW50XSRub3cucmV2aXNpb24gLW5lIFtpbnRdJEUucmV2aXNpb24gLW9yIFtpbnRdJG5vdy5lcG9jaCAtbmUgW2ludF0kRS5lcG9jaCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBTZXQtUHJvcCAkRSAncnVubmVyJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBpZCA9ICRQSUQ7IHN0YXJ0ZWRBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgKFtTeXN0ZW0uRGlhZ25vc3RpY3MuUHJvY2Vzc106OkdldEN1cnJlbnRQcm9jZXNzKCkuU3RhcnRUaW1lKSkgfSkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICBpZiAoJFByb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRFLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJEUub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQogICAgcmV0dXJuICR0cnVlCn0KIyBBbiBvcGVuIGVudHJ5IGVuZGVkIChzdWNjZWVkZWQsIGZhaWxlZCwgY2FuY2VsZWQsIHJvbGxlZF9iYWNrKTogaXRzIGVuZCB0aW1lLCBhbmQgaXRzIGhvbGQgZ29lcy4KZnVuY3Rpb24gU2V0LUVudHJ5RW5kZWQoJEUsIFtzdHJpbmddJFN0YXRlKSB7CiAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICRTdGF0ZQogICAgU2V0LVByb3AgJEUgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgIFNldC1Qcm9wICRFICdwZXJjZW50JyAkKGlmICgkU3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IDEwMCB9IGVsc2UgeyBbaW50XSRFLnBlcmNlbnQgfSkKICAgICMgQSBmb2xkZXIgdGhlIHJlcXVlc3QgaGFkIG1hZGUgZ29lcyBhZ2Fpbiwgd2hpbGUgaXQgaXMgZW1wdHkuCiAgICBpZiAoJFN0YXRlIC1uZSAnc3VjY2VlZGVkJykgeyB0cnkgeyBSZW1vdmUtTWFkZUZvbGRlcnMgJEUgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkbm93IC1hbmQgW2ludF0kbm93LmVwb2NoIC1lcSBbaW50XSRFLmVwb2NoIC1hbmQgW2ludF0kbm93LnJldmlzaW9uIC1lcSBbaW50XSRFLnJldmlzaW9uKSB7CiAgICAgICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgICAgICBSZW1vdmUtSG9zdEhvbGQgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyBUaGUgZW50cnkgaXMgaW50ZXJydXB0ZWQ6IHRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgbW9yZSBmb3IgaXQuIEl0cyBob2xkIGxhc3RzIHRvIHRoZSBjZWlsaW5nLCBub3QgdG8gYSBzdGFsbCAoY29udHJhY3QgMy4zKS4gVGhlCiMgc3RlcHMgdGhhdCB3ZXJlIHN0YXJ0aW5nIG9yIHJ1bm5pbmcgYXJlIGludGVycnVwdGVkIHRvby4gSXQgcmVhZHMgdGhlIGVudHJ5IGFnYWluIGZpcnN0LCBhbmQgbGVhdmVzIG9uZSBhIHJlcXVlc3QgaGFzIHRha2VuLgpmdW5jdGlvbiBTZXQtRW50cnlJbnRlcnJ1cHRlZChbc3RyaW5nXSRPcElkLCBbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRNZXNzYWdlKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJEUpKSB7IHJldHVybiB9CiAgICAgICAgIyBUaGUgc3RlcHMgZmlsZSBzYXlzIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZDsgd2l0aG91dCBpdCB0aGUgdGV4dCBpcyBnZW5lcmljLgogICAgICAgIHRyeSB7ICRudWxsID0gSW1wb3J0LVN0ZXBzRm9yICRFIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICBmb3JlYWNoICgkcyBpbiBAKCRFLnN0ZXBzKSkgewogICAgICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB7CiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkcyAnc3RhdGUnICdpbnRlcnJ1cHRlZCcKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9KQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgIFNldC1Qcm9wICRFICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9KQogICAgICAgIFNldC1Qcm9wICRFICdsYXN0UHJvZ3Jlc3NBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7IGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSB7IFVwZGF0ZS1FbnRyeVNhZmUgJEUgJHM7IGJyZWFrIH0gfQogICAgICAgICMgdGhlIGhvbGQgZmlyc3Q6IGFueW9uZSB3aG8gc2VlcyB0aGUgZW50cnkgaW50ZXJydXB0ZWQgZmluZHMgdGhlIGhvbGQgYWxyZWFkeSBhdCBpdHMgY2VpbGluZyAoYSByZWFkZXIgdGFrZXMgbm8gbG9jaykKICAgICAgICBpZiAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArICRPcElkKSkgewogICAgICAgICAgICAkaCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJE9wSWQpICdob2xkJwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRoKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAkT3BJZCBAeyBzdGFsbGVkTGltaXRTZWNvbmRzID0gJGguY2VpbGluZ1NlY29uZHM7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgICAgICB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSBhIHByb2Nlc3MgdGhlIGVudHJ5IG5hbWVzIGlzIHN0aWxsIHRoZSBvbmUgdGhhdCB3cm90ZSBpdCAoYW4gaW5saW5lIG9wZXJhdGlvbiwgc3VjaCBhcyB2bV9kZWxldGUsIGhhcyBubyBydW5uZXIpIC0tLS0KZnVuY3Rpb24gVGVzdC1Pd25lckFsaXZlKCRFKSB7CiAgICAkciA9IEdldC1Qcm9wICRFICdydW5uZXInCiAgICBpZiAoJG51bGwgLWVxICRyKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHByb2NJZCA9IFtpbnRdKEdldC1Qcm9wICRyICdwaWQnKQogICAgJHAgPSBHZXQtUHJvY2VzcyAtSWQgJHByb2NJZCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkcCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRzdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRyICdzdGFydGVkQXQnKQogICAgaWYgKCRudWxsIC1lcSAkc3RhcnRlZCkgeyByZXR1cm4gJHRydWUgfQogICAgcmV0dXJuIChbbWF0aF06OkFicygoJHAuU3RhcnRUaW1lLlRvVW5pdmVyc2FsVGltZSgpIC0gJHN0YXJ0ZWQpLlRvdGFsU2Vjb25kcykgLWx0IDUpCn0KCiMgLS0tLSBhdCBzdGFydDogYSBib290LCBvciBhIHJ1bm5lciB0aGF0IHN0b3BwZWQsIGludGVycnVwdHMgZXZlcnkgb3BlbiBlbnRyeTsgbm90aGluZyBpcyBzdGFydGVkIC0tLS0KZnVuY3Rpb24gSW52b2tlLVN0YXJ0dXBTY2FuIHsKICAgICRib290ID0gR2V0LUhvc3RCb290VGltZQogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkZSkpIHsgY29udGludWUgfQogICAgICAgICR3cml0dGVuID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRlICdib290VGltZScpCiAgICAgICAgJHJlYm9vdGVkID0gKCRudWxsIC1uZSAkd3JpdHRlbiAtYW5kICRib290IC1ndCAkd3JpdHRlbi5BZGRTZWNvbmRzKDMwKSkKICAgICAgICBpZiAoJHJlYm9vdGVkKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnaG9zdF9yZXN0YXJ0ZWQnICdUaGUgaG9zdCByZXN0YXJ0ZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJzsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZS5hY2tBdCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHJ1bm5lciBzdG9wcGVkIHdoaWxlIHRoaXMgb3BlcmF0aW9uIHdhcyBiZXR3ZWVuIHN0ZXBzLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIFVwIHRvIDUgbWludXRlcyBmb3IgdGhlIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgKGFuZCB0aGUgY2x1c3RlciBzZXJ2aWNlIG9uIGEgbm9kZSkgdG8gcnVuOiBubyBjaGVjayBpcyBtYWRlIGJlZm9yZS4KZnVuY3Rpb24gV2FpdC1IeXBlclZTZXJ2aWNlcyB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkTWludXRlcyg1KQogICAgd2hpbGUgKFtkYXRldGltZV06OlV0Y05vdyAtbHQgJHVudGlsKSB7CiAgICAgICAgJG9rID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkbiBpbiBAKCd2bW1zJywgJ0NsdXNTdmMnKSkgewogICAgICAgICAgICAkcyA9IEdldC1TZXJ2aWNlIC1OYW1lICRuIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHMgLWFuZCBbc3RyaW5nXSRzLlN0YXJ0VHlwZSAtbmUgJ0Rpc2FibGVkJyAtYW5kIFtpbnRdJHMuU3RhdHVzIC1uZSA0KSB7ICRvayA9ICRmYWxzZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkb2spIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyA1CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KCiMgLS0tLSBhIHN0ZXAgLS0tLQpmdW5jdGlvbiBDb21wbGV0ZS1TdGVwKCRFLCAkU3RlcCkgewogICAgZm9yZWFjaCAoJGkgaW4gQCgkU3RlcC5vdXRwdXRzKSkgewogICAgICAgICRvID0gQCgkRS5vdXRwdXRzKVtbaW50XSRpXQogICAgICAgIGlmIChbc3RyaW5nXSRvLnN0YXRlIC1lcSAncGxhbm5lZCcpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZXhpc3RzJyB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2RvbmUnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgcGVyY2VudCA9IDEwMCB9CiAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAkbmV4dCA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkbmV4dC5Db3VudCAtZ3QgMCkgeyBVcGRhdGUtRW50cnlTYWZlICRFICRuZXh0WzBdIH0KfQpmdW5jdGlvbiBTdG9wLVN0ZXBGYWlsZWQoJEUsICRTdGVwLCBbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRNZXNzYWdlKSB7CiAgICAkZXJyID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnZmFpbGVkJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IGVycm9yID0gJGVyciB9CiAgICBTZXQtUHJvcCAkRSAnZXJyb3InICRlcnIKICAgIGlmIChbc3RyaW5nXSRTdGVwLm9uRmFpbCAtZXEgJ2VuZCcpIHsKICAgICAgICAkc3RhdGUgPSAnZmFpbGVkJwogICAgICAgIGlmICgkQ29kZSAtZXEgJ2NhbmNlbGVkJykgeyAkc3RhdGUgPSAnY2FuY2VsZWQnIH0KICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICBTZXQtRW50cnlFbmRlZCAkRSAkc3RhdGUKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgVGhlIGVudHJ5IHN0YXlzIG9wZW4gYW5kIGludGVycnVwdGVkOiBSZXN1bWUgb3IgUm9sbCBiYWNrIGRlY2lkZSwgYW5kIHRoZSBob2xkIGxhc3RzIHRvIGl0cyBjZWlsaW5nLgogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkQ29kZSAkTWVzc2FnZQp9CmZ1bmN0aW9uIFRlc3QtU3RlcEF3YWl0KCRTdGVwKSB7IHJldHVybiAoKEdldC1Qcm9wICRTdGVwICdhd2FpdCcpIC1lcSAkdHJ1ZSkgfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICR0ZXN0ID0gJ1Rlc3QtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICRhd2FpdCA9IFRlc3QtU3RlcEF3YWl0ICRTdGVwCiAgICAjIEFuIGF3YWl0IHN0ZXAgaXMgaXRzIFRlc3QgZnVuY3Rpb247IGFueSBvdGhlciBzdGVwIGlzIGl0cyBJbnZva2UgZnVuY3Rpb24uCiAgICBpZiAoKCRhd2FpdCAtYW5kIC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICR0ZXN0KSkgLW9yICgtbm90ICRhd2FpdCAtYW5kIC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUsIGFuZCB0aGVuIHdoZXRoZXIgdGhlIGpvYiBpdCBoYWQgc3RhcnRlZAogICAgIyBpcyBzdGlsbCB0aGVyZSB1bmRlciBhbiBJRCB0aGUgam91cm5hbCBsb3N0OiB0aGF0IGpvYiBpcyB3YXRjaGVkLCBhbmQgdGhlIHN0ZXAgaXMgbm90IHN0YXJ0ZWQgYSBzZWNvbmQgdGltZS4KICAgIGlmIChbaW50XSRTdGVwLmF0dGVtcHQgLWd0IDEpIHsKICAgICAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJHRlc3QpIHsKICAgICAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICR0ZXN0ICRFICRTdGVwICRudWxsCiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZG9uZScpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIH0KICAgICAgICAkZmluZCA9ICdGaW5kLVN0ZXAtJyArICRraW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICAgICAgaWYgKC1ub3QgJGF3YWl0IC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICRmaW5kKSkgewogICAgICAgICAgICAkbG9zdCA9ICcnCiAgICAgICAgICAgIHRyeSB7ICRsb3N0ID0gW3N0cmluZ10oSW52b2tlLVN0ZXBGdW5jdGlvbiAkZmluZCAkRSAkU3RlcCAkbnVsbCkgfSBjYXRjaCB7ICRsb3N0ID0gJycgfQogICAgICAgICAgICBpZiAoJGxvc3QgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAjIEF0dGFjaGVkOiB0aGUgSUQgaXMgd3JpdHRlbiwgZmx1c2hlZCwgYmVmb3JlIHRoZSBzdGVwIGlzIGNhbGxlZCBydW5uaW5nLCBhcyBmb3IgYSBqb2IgdGhlIHN0ZXAgc3RhcnRlZCBpdHNlbGYuCiAgICAgICAgICAgICAgICAkbG9zdEtpbmQgPSAndm1tcycKICAgICAgICAgICAgICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAoJ1JlYWQtSm9iLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkpIHsgJGxvc3RLaW5kID0gJ2NsdXN0ZXInIH0KICAgICAgICAgICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBlcnJvciA9ICRudWxsOyBqb2JJZCA9ICRsb3N0OyBqb2JLaW5kID0gJGxvc3RLaW5kOyBhdHRhY2hlZCA9ICR0cnVlIH0KICAgICAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgICAgICAgICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgICAgICAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdydW5uaW5nJzsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICAgICAgICAgIHJldHVybgogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdzdGFydGluZyc7IHN0YXJ0aW5nQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgVXBkYXRlLUVudHJ5U2FmZSAkRSAkU3RlcAogICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUpKSB7IHJldHVybiB9CiAgICAkciA9ICRudWxsCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSB7CiAgICAgICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICR3aHkuY29kZSAkd2h5Lm1lc3NhZ2UKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgfQogICAgaWYgKCRhd2FpdCAtYW5kICRudWxsIC1uZSAkciAtYW5kIChbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgLW5lICcnIC1vciAkbnVsbCAtbmUgKEdldC1GaWVsZCAkciAnd29yaycpKSkgewogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ0Egd2FpdGluZyBzdGVwIHN0YXJ0cyBubyBqb2IuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKCRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ3NraXAnKSAtZXEgJHRydWUpIHsKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3NraXBwZWQnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgIHJldHVybgogICAgfQogICAgJGpvYklkID0gJycKICAgIGlmICgkbnVsbCAtbmUgJHIpIHsgJGpvYklkID0gW3N0cmluZ10oR2V0LUZpZWxkICRyICdqb2JJZCcpIH0KICAgICR3b3JrID0gJG51bGwKICAgIGlmICgkbnVsbCAtbmUgJHIpIHsgJHdvcmsgPSBHZXQtRmllbGQgJHIgJ3dvcmsnIH0KICAgIGlmICgkam9iSWQgLW5lICcnKSB7CiAgICAgICAgIyBUaGUgam9iJ3MgSUQgaXMgd3JpdHRlbiwgZmx1c2hlZCwgYmVmb3JlIHRoZSBzdGVwIGlzIGNhbGxlZCBydW5uaW5nLgogICAgICAgICRqb2JLaW5kID0gW3N0cmluZ10oR2V0LUZpZWxkICRyICdqb2JLaW5kJykKICAgICAgICBpZiAoJGpvYktpbmQgLW5lICdiaXRzJyAtYW5kICRqb2JLaW5kIC1uZSAnY2x1c3RlcicpIHsgJGpvYktpbmQgPSAndm1tcycgfQogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgam9iSWQgPSAkam9iSWQ7IGpvYktpbmQgPSAkam9iS2luZCB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdydW5uaW5nJzsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICBpZiAoJG51bGwgLW5lICR3b3JrKSB7IFN0YXJ0LVdvcmtUYXNrICRFICRTdGVwIH0KICAgIGlmICgkam9iSWQgLWVxICcnIC1hbmQgJG51bGwgLWVxICR3b3JrIC1hbmQgJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnZG9uZScpIC1lcSAkdHJ1ZSkgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwIH0KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gd29yayB0YXNrczogdGhlIGxvbmcgcGFydCBvZiBhIHN0ZXAgKGEgaGFzaCwgYSBsaXN0IGNoZWNrKSBydW5zIGluIGEgdGFzayBvZiBpdHMgb3duLCBhbmQgdGhlIGxvb3Agb25seSB3YXRjaGVzIGl0IC0tLS0KZnVuY3Rpb24gR2V0LVdvcmtUYXNrTmFtZShbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgeyByZXR1cm4gKCdFYXN5Uk1NIEh5cGVyLVYgd29yayAnICsgJE9wSWQgKyAnICcgKyBbc3RyaW5nXSRJbmRleCkgfQpmdW5jdGlvbiBTdGFydC1Xb3JrVGFzaygkRSwgJFN0ZXApIHsKICAgICRuYW1lID0gR2V0LVdvcmtUYXNrTmFtZSAoW3N0cmluZ10kRS5vcElkKSAoW2ludF0kU3RlcC5pbmRleCkKICAgICRwcmVmaXggPSAiYCRIdk1vZGU9J3dvcmsnO2AkSHZPcD0nIiArIFtzdHJpbmddJEUub3BJZCArICInO2AkSHZTdGVwPSIgKyBbc3RyaW5nXSRTdGVwLmluZGV4ICsgJzsnCiAgICBSZWdpc3Rlci1PcFRhc2sgJG5hbWUgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkSHZSdW5TaGEgJHByZWZpeCkgJGZhbHNlCiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHdvcmsgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgdGFzayA9ICRuYW1lOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBzdGF0ZSA9ICdydW5uaW5nJyB9IH0KICAgIFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRuYW1lCn0KZnVuY3Rpb24gUmVtb3ZlLVdvcmtUYXNrKFtzdHJpbmddJE5hbWUpIHsKICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJE5hbWUgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFJ1bnMgaW4gdGhlIHdvcmsgdGFzazogdGhlIHN0ZXBzIGZpbGUncyBXb3JrLUstTiBmdW5jdGlvbiwgdGhlbiB0aGUgcmVzdWx0IGludG8gdGhlIHN0ZXAsIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBJbnZva2UtT3BXb3JrKFtzdHJpbmddJE9wSWQsIFtpbnRdJEluZGV4KSB7CiAgICAkZSA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRlKSkgeyByZXR1cm4gfQogICAgJHN0ZXAgPSBAKCRlLnN0ZXBzKVskSW5kZXhdCiAgICAkc3RhdGUgPSAnZG9uZScKICAgICRyZXN1bHQgPSAkbnVsbAogICAgJGVyciA9ICRudWxsCiAgICB0cnkgeyAkcmVzdWx0ID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1dvcmstJyArIFtzdHJpbmddJGUua2luZCArICctJyArIFtzdHJpbmddJHN0ZXAubmFtZSkgJGUgJHN0ZXAgJG51bGwgfSBjYXRjaCB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICAkZXJyID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgfQogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJG5vdykgeyByZXR1cm4gfQogICAgICAgICRzID0gQCgkbm93LnN0ZXBzKVskSW5kZXhdCiAgICAgICAgJHcgPSBHZXQtUHJvcCAkcyAnd29yaycKICAgICAgICBpZiAoJG51bGwgLWVxICR3KSB7IHJldHVybiB9CiAgICAgICAgU2V0LVByb3AgJHcgJ3N0YXRlJyAkc3RhdGUKICAgICAgICBTZXQtUHJvcCAkcyAnd29ya1Jlc3VsdCcgJHJlc3VsdAogICAgICAgIGlmICgkbnVsbCAtbmUgJGVycikgeyBTZXQtUHJvcCAkcyAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRlcnIuY29kZTsgbWVzc2FnZSA9ICRlcnIubWVzc2FnZSB9KSB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRub3cKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQoKIyAtLS0tIHdhdGNoaW5nIGEgcnVubmluZyBzdGVwIC0tLS0KIyBCSVRTIHNheXMgYSBzaXplIGl0IGRvZXMgbm90IGtub3cgYXMgVUludDY0Lk1heFZhbHVlLCB3aGljaCBkb2VzIG5vdCBmaXQgYSBbbG9uZ106IGl0IGlzIC0xIGhlcmUsIG5ldmVyIGFuIGV4Y2VwdGlvbi4KZnVuY3Rpb24gQ29udmVydFRvLVN0ZXBCeXRlcygkVmFsdWUpIHsKICAgICR1ID0gW3VpbnQ2NF0wCiAgICB0cnkgeyAkdSA9IFt1aW50NjRdJFZhbHVlIH0gY2F0Y2ggeyByZXR1cm4gW2xvbmddLTEgfQogICAgaWYgKCR1IC1ndCBbdWludDY0XVtsb25nXTo6TWF4VmFsdWUpIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIHJldHVybiBbbG9uZ10kdQp9CiMgJEZhY3RzIChhIGhhc2h0YWJsZSB0aGUgY2FsbGVyIGhhbmRzIGluKSBnZXRzIHdoYXQgdGhlIGpvdXJuYWwncyBqb2IgcmVjb3JkIGRvZXMgbm90IGtlZXA6IHRoZSBCSVRTIHN0YXRlJ3MgbmFtZSBhbmQgdGhlIGJ5dGUgY291bnRzLgpmdW5jdGlvbiBSZWFkLVN0ZXBKb2IoJFN0ZXAsICRGYWN0cyA9ICRudWxsKSB7CiAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JLaW5kIC1lcSAnYml0cycpIHsKICAgICAgICAkaiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRqKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgICAgICAjIEJJVFMgc3RhdGVzIG1hcHBlZCB0byB0aGUgQ0lNIGpvYiBzdGF0ZXMgdGhlIGpvdXJuYWwga2VlcHM6IHRyYW5zZmVycmVkIGlzIDcsIGFuIGVycm9yIGlzIDEwLCBjYW5jZWxsZWQgaXMgOC4KICAgICAgICAkc3RhdGUgPSA0CiAgICAgICAgJG5hbWUgPSBbc3RyaW5nXSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKCRuYW1lIC1lcSAnVHJhbnNmZXJyZWQnKSB7ICRzdGF0ZSA9IDcgfSBlbHNlaWYgKCRuYW1lIC1lcSAnRXJyb3InKSB7ICRzdGF0ZSA9IDEwIH0gZWxzZWlmICgkbmFtZSAtZXEgJ0NhbmNlbGxlZCcpIHsgJHN0YXRlID0gOCB9CiAgICAgICAgJGdvdCA9IENvbnZlcnRUby1TdGVwQnl0ZXMgJGouQnl0ZXNUcmFuc2ZlcnJlZAogICAgICAgICR0b3RhbCA9IENvbnZlcnRUby1TdGVwQnl0ZXMgJGouQnl0ZXNUb3RhbAogICAgICAgIGlmICgkbnVsbCAtbmUgJEZhY3RzKSB7ICRGYWN0c1snc3RhdGVOYW1lJ10gPSAkbmFtZTsgJEZhY3RzWydieXRlcyddID0gJGdvdDsgJEZhY3RzWyd0b3RhbCddID0gJHRvdGFsIH0KICAgICAgICAkcGN0ID0gMAogICAgICAgIGlmICgkdG90YWwgLWd0IDAgLWFuZCAkZ290IC1nZSAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDEwMCwgW21hdGhdOjpGbG9vcigxMDAgKiBbZG91YmxlXSRnb3QgLyBbZG91YmxlXSR0b3RhbCkpIH0KICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJHRydWU7IGpvYlN0YXRlID0gJHN0YXRlOyBwZXJjZW50ID0gJHBjdDsgZXJyb3JDb2RlID0gJChpZiAoJHN0YXRlIC1lcSAxMCkgeyAxIH0gZWxzZSB7IDAgfSk7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICB9CiAgICByZXR1cm4gKFJlYWQtSm9iSW5mbyAoW3N0cmluZ10kU3RlcC5qb2JJZCkpCn0KIyBUaGUgYnl0ZSBjYXAgb2YgYSBzdGVwJ3MgQklUUyBqb2I6IG9wdC1pbiwgYW5kIG9ubHkgZm9yIGEgc3RlcCB3aG9zZSBzdGVwcyBmaWxlIGhhcyBhIEdldC1DYXAtPGtpbmQ+LTxzdGVwPiBmdW5jdGlvbi4gSXQgcmV0dXJucwojIHttYXgsIGNvZGUsIHRleHQsIHVua25vd25Db2RlLCB1bmtub3duVGV4dH0uIEEgc3RlcCB3aXRob3V0IG9uZSBpcyB3YXRjaGVkIGFzIGJlZm9yZTogbm8gY2FwLgpmdW5jdGlvbiBHZXQtU3RlcEJ5dGVDYXAoJEUsICRTdGVwKSB7CiAgICAkZm4gPSAnR2V0LUNhcC0nICsgW3N0cmluZ10kRS5raW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICBpZiAoLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkgeyByZXR1cm4gJG51bGwgfQogICAgJGNhcCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsCiAgICBpZiAoJG51bGwgLWVxICRjYXAgLW9yIFtsb25nXShHZXQtUHJvcCAkY2FwICdtYXgnKSAtbGUgMCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICRjYXAKfQojIFdoYXQgdGhlIGJ5dGUgY291bnRzIHNheSBhZ2FpbnN0IGEgY2FwOiAnJyAod2l0aGluIGl0KSwgJ292ZXInIChtb3JlIHdhcyBmZXRjaGVkLCBvciBhbm5vdW5jZWQsIHRoYW4gdGhlIGNhcCkgb3IgJ3Vua25vd24nIChieXRlcyBhcmUgY29taW5nIGFuZAojIHRoZSBzaXplIHdhcyBuZXZlciBzYWlkKS4gVGhlIGNvdW50cyBhcmUgcmVhZCB3aGlsZSB0aGUgam9iIHJ1bnMsIHNvIGEgam9iIGxhcmdlciB0aGFuIHRoZSBjYXAgaXMgc3RvcHBlZCwgbm90IG9ubHkgZm91bmQgb3V0IGF0IGl0cyBlbmQuCmZ1bmN0aW9uIEdldC1TdGVwQ2FwVmVyZGljdCgkRmFjdHMsICRDYXApIHsKICAgIGlmICgkbnVsbCAtZXEgJENhcCkgeyByZXR1cm4gJycgfQogICAgJG1heCA9IFtsb25nXShHZXQtUHJvcCAkQ2FwICdtYXgnKQogICAgaWYgKFtsb25nXSRGYWN0c1snYnl0ZXMnXSAtZ3QgJG1heCAtb3IgW2xvbmddJEZhY3RzWyd0b3RhbCddIC1ndCAkbWF4KSB7IHJldHVybiAnb3ZlcicgfQogICAgaWYgKFtsb25nXSRGYWN0c1snYnl0ZXMnXSAtZ3QgMCAtYW5kIFtsb25nXSRGYWN0c1sndG90YWwnXSAtbHQgMCAtYW5kIFtzdHJpbmddJEZhY3RzWydzdGF0ZU5hbWUnXSAtZXEgJ1RyYW5zZmVycmluZycpIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJRCBsaXN0IGEgc3RlcCdzIHJvbGxiYWNrIGdldHMgKHRoZSBJRHMgdGhlIGpvdXJuYWwga2VwdCBmb3IgdGhpcyBvcGVyYXRpb24pLCBvciAkbnVsbC4KZnVuY3Rpb24gR2V0LVN0ZXBSb2xsYmFja0lkcygkRSkgewogICAgJHJhdyA9IEdldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRFLm9wSWQpICdpZHMnCiAgICBpZiAoJG51bGwgLW5lICRyYXcgLWFuZCBbc3RyaW5nXSRyYXcgLW5lICcnKSB7IHJldHVybiBAKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRyYXcpKSB9CiAgICByZXR1cm4gJG51bGwKfQojIEEgQklUUyBqb2IgdGhhdCBicm9rZSBpdHMgY2FwOiB0aGUgam9iIGlzIGNhbmNlbGxlZCBieSBpdHMgSUQsIHRoZSBzdGVwJ3Mgb3duIHJvbGxiYWNrIHJlbW92ZXMgd2hhdCBpdCB3cm90ZSAodGhlIHBhcnRpYWwgZmlsZSksIGFuZCB0aGUgc3RlcCBmYWlscyB3aXRoCiMgdGhlIGNhcCdzIGNvZGUuIEEgcm9sbGJhY2sgdGhhdCBjYW5ub3QgZmluaXNoIGlzIGxlZnQgZm9yIFJvbGwgYmFjazsgdGhlIGZhaWx1cmUgaXMgdGhlIHNhbWUuCmZ1bmN0aW9uIFN0b3AtU3RlcE92ZXJDYXAoJEUsICRTdGVwLCAkQ2FwLCBbc3RyaW5nXSRWZXJkaWN0KSB7CiAgICAkY29kZSA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ2NvZGUnKQogICAgJHRleHQgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd0ZXh0JykKICAgIGlmICgkVmVyZGljdCAtZXEgJ3Vua25vd24nKSB7ICRjb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndW5rbm93bkNvZGUnKTsgJHRleHQgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd1bmtub3duVGV4dCcpIH0KICAgIHRyeSB7CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRyYiA9IEdldC1Qcm9wICRTdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVW5kby0nICsgW3N0cmluZ10kcmIpKSkgewogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1VuZG8tJyArIFtzdHJpbmddJHJiKSAkRSAkU3RlcCAoR2V0LVN0ZXBSb2xsYmFja0lkcyAkRSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgfQogICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICRjb2RlICR0ZXh0Cn0KIyBBIEJJVFMgam9iIHRoYXQgaXMgbm90IGdvaW5nOiBTdXNwZW5kZWQgKG5vYm9keSByZXN1bWVzIGEgam9iIG5vYm9keSBzdXNwZW5kZWQpIGlzIHJlc3VtZWQgb25jZTsgb25lIHRoYXQgc3RheXMgU3VzcGVuZGVkLCBvciBpbiBhIHRyYW5zaWVudCBlcnJvcgojIChCSVRTIHJldHJpZXMgYnkgaXRzZWxmKSwgZm9yIGxvbmdlciB0aGFuIGl0cyBncmFjZSBpcyBhIGZhaWx1cmUgb2YgdGhlIHN0ZXAsIG5vdCBhIHdhaXQgdG8gdGhlIGhvbGQncyBjZWlsaW5nLiBSZXR1cm5zICR0cnVlIHdoZW4gdGhlIHN0ZXAgd2FzIHN0b3BwZWQuCmZ1bmN0aW9uIFRlc3QtU3RlcEpvYlN0dWNrKCRFLCAkU3RlcCwgJEZhY3RzKSB7CiAgICAkaWR4ID0gW2ludF0kU3RlcC5pbmRleAogICAgJG5hbWUgPSBbc3RyaW5nXSRGYWN0c1snc3RhdGVOYW1lJ10KICAgIGlmICgkbmFtZSAtbmUgJ1N1c3BlbmRlZCcgLWFuZCAkbmFtZSAtbmUgJ1RyYW5zaWVudEVycm9yJykgewogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRTdGVwICdzdHVja1NpbmNlJykpIHsgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgc3R1Y2tTaW5jZSA9ICRudWxsOyBzdHVja1N0YXRlID0gJG51bGwgfSB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQogICAgJHNpbmNlID0gR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU2luY2UnCiAgICBpZiAoJG51bGwgLWVxICRzaW5jZSAtb3IgW3N0cmluZ10oR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU3RhdGUnKSAtbmUgJG5hbWUpIHsKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBzdHVja1NpbmNlID0gKEdldC1Ob3dUZXh0KTsgc3R1Y2tTdGF0ZSA9ICRuYW1lIH0KICAgICAgICBpZiAoJG5hbWUgLWVxICdTdXNwZW5kZWQnKSB7CiAgICAgICAgICAgIHRyeSB7ICRqID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKTsgaWYgKCRudWxsIC1lcSAkaikgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfTsgJG51bGwgPSBSZXN1bWUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqIC1Bc3luY2hyb25vdXMgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9CiAgICAkZ3JhY2UgPSAxMjAKICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zaWVudEVycm9yJykgeyAkZ3JhY2UgPSA5MDAgfQogICAgaWYgKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAoQ29udmVydFRvLVV0Y1RpbWUgJHNpbmNlKSkuVG90YWxTZWNvbmRzIC1sdCAkZ3JhY2UpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkd2hhdCA9ICdmYWlsaW5nIGFuZCByZXRyeWluZycKICAgIGlmICgkbmFtZSAtZXEgJ1N1c3BlbmRlZCcpIHsgJHdoYXQgPSAnc3VzcGVuZGVkJyB9CiAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgaGFzIGJlZW4gJyArICR3aGF0ICsgJyBmb3IgbW9yZSB0aGFuICcgKyBbc3RyaW5nXVtpbnRdKCRncmFjZSAvIDYwKSArICcgbWludXRlcy4gUmVzdW1lIHN0YXJ0cyBpdCBhZ2FpbjsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJykKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIFdhdGNoLVN0ZXAoJEUsICRTdGVwKSB7CiAgICAkaWR4ID0gW2ludF0kU3RlcC5pbmRleAogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lCiAgICAkdyA9IEdldC1Qcm9wICRTdGVwICd3b3JrJwogICAgaWYgKCRudWxsIC1uZSAkdykgewogICAgICAgICR3c3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAnc3RhdGUnKQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZG9uZScpIHsgUmVtb3ZlLVdvcmtUYXNrIChbc3RyaW5nXSR3LnRhc2spOyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgaWYgKCR3c3RhdGUgLWVxICdmYWlsZWQnKSB7CiAgICAgICAgICAgIFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKQogICAgICAgICAgICAkd2h5ID0gR2V0LVByb3AgJFN0ZXAgJ2Vycm9yJwogICAgICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgKFtzdHJpbmddKEdldC1Qcm9wICR3aHkgJ2NvZGUnKSkgKFtzdHJpbmddKEdldC1Qcm9wICR3aHkgJ21lc3NhZ2UnKSkKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgICR0ID0gR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChbc3RyaW5nXSR3LnRhc2spIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgJHlvdW5nID0gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAoQ29udmVydFRvLVV0Y1RpbWUgJHcuc3RhcnRlZEF0KSkuVG90YWxTZWNvbmRzIC1sdCAzMCkKICAgICAgICBpZiAoLW5vdCAkeW91bmcgLWFuZCAoJG51bGwgLWVxICR0IC1vciBbc3RyaW5nXSR0LlN0YXRlIC1uZSAnUnVubmluZycpKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICd3b3JrX3N0b3BwZWQnICdUaGUgd29yayB0YXNrIHN0b3BwZWQgYmVmb3JlIGl0IGZpbmlzaGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iSWQgLW5lICcnKSB7CiAgICAgICAgJGZhY3RzID0gQHt9CiAgICAgICAgIyBBIGNsdXN0ZXIncyBtb3ZlIGhhcyBubyBqb2Igb2JqZWN0OiB0aGUgc3RlcHMgZmlsZSByZWFkcyB0aGUgcm9sZSBhbmQgYW5zd2VycyBpbiBhIGpvYidzIHNoYXBlIChraW5kIGNsdXN0ZXIpLgogICAgICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdjbHVzdGVyJykgeyAkaW5mbyA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdSZWFkLUpvYi0nICsgJGtpbmQgKyAnLScgKyAkbmFtZSkgJEUgJFN0ZXAgJG51bGwgfSBlbHNlIHsgJGluZm8gPSBSZWFkLVN0ZXBKb2IgJFN0ZXAgJGZhY3RzIH0KICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBqb2IgPSAkaW5mbyB9CiAgICAgICAgaWYgKC1ub3QgJGluZm8uZm91bmQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ2pvYl92YW5pc2hlZCcgJ1RoZSBqb2IgY2Fubm90IGJlIGZvdW5kIGFueSBtb3JlLCBhbmQgd2FzIG5vdCBzZWVuIHRvIGZpbmlzaC4nOyByZXR1cm4gfQogICAgICAgICRzdGF0ZSA9IFtpbnRdJGluZm8uam9iU3RhdGUKICAgICAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JLaW5kIC1lcSAnYml0cycgLWFuZCAkZmFjdHMuQ29udGFpbnNLZXkoJ3N0YXRlTmFtZScpKSB7CiAgICAgICAgICAgICRjYXAgPSBHZXQtU3RlcEJ5dGVDYXAgJEUgJFN0ZXAKICAgICAgICAgICAgJHZlcmRpY3QgPSBHZXQtU3RlcENhcFZlcmRpY3QgJGZhY3RzICRjYXAKICAgICAgICAgICAgaWYgKCR2ZXJkaWN0IC1uZSAnJykgeyBTdG9wLVN0ZXBPdmVyQ2FwICRFICRTdGVwICRjYXAgJHZlcmRpY3Q7IHJldHVybiB9CiAgICAgICAgICAgIGlmICgoVGVzdC1Kb2JBY3RpdmUgJHN0YXRlKSAtYW5kIChUZXN0LVN0ZXBKb2JTdHVjayAkRSAkU3RlcCAkZmFjdHMpKSB7IHJldHVybiB9CiAgICAgICAgfQogICAgICAgIGlmIChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIHsKICAgICAgICAgICAgJHByb2dyZXNzID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHBlcmNlbnQgPSBbaW50XSRpbmZvLnBlcmNlbnQgfQogICAgICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkcHJvZ3Jlc3MKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgIGlmICgkc3RhdGUgLWVxIDcgLWFuZCBbaW50XSRpbmZvLmVycm9yQ29kZSAtZXEgMCkgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgOCkgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NhbmNlbGVkJyAnVGhlIGpvYiB3YXMgY2FuY2VsZWQuJzsgcmV0dXJuIH0KICAgICAgICAkdGV4dCA9IFtzdHJpbmddJGluZm8uZXJyb3JEZXNjcmlwdGlvbgogICAgICAgIGlmICgkdGV4dCAtZXEgJycpIHsgJHRleHQgPSAnVGhlIGpvYiBlbmRlZCB3aXRoIEh5cGVyLVYgZXJyb3IgY29kZSAnICsgW3N0cmluZ10kaW5mby5lcnJvckNvZGUgKyAnLicgfQogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICR0ZXh0CiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIEEgc3RlcCB3aXRoIG5vIGpvYjogYXNrIGZvciBpdHMgZWZmZWN0LgogICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArICRuYW1lKSAkRSAkU3RlcCAkbnVsbAogICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdkb25lJykgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2ZhaWxlZCcpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBzdGVwIGRpZCBub3QgaGF2ZSB0aGUgZWZmZWN0IGl0IHNob3VsZC4nOyByZXR1cm4gfQogICAgaWYgKFRlc3QtU3RlcEF3YWl0ICRTdGVwKSB7IFVwZGF0ZS1Bd2FpdFByb2dyZXNzICRFICRTdGVwIH0KfQojIEFuIGF3YWl0IHN0ZXAncyBwcm9ncmVzczogd2hhdCBoYXMgYXJyaXZlZCAoR2V0LVByb2dyZXNzLUstTiksIHNhdmVkIG9ubHkgd2hlbiBpdCBncmV3LCBzbyB0aGF0IGEgbG9uZyBjb3B5IGtlZXBzIHRoZSBob2xkIGxpdmUgYW5kIGEKIyB3YWl0IHdpdGggbm90aGluZyBhcnJpdmluZyBkb2VzIG5vdCAodGhlIGhvbGQgdGhlbiBzdGFsbHMsIGFzIGZvciBhbnkgc3RlcCB0aGF0IG1ha2VzIG5vIHByb2dyZXNzKS4KZnVuY3Rpb24gVXBkYXRlLUF3YWl0UHJvZ3Jlc3MoJEUsICRTdGVwKSB7CiAgICAkZm4gPSAnR2V0LVByb2dyZXNzLScgKyBbc3RyaW5nXSRFLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IHJldHVybiB9CiAgICAkZ290ID0gJG51bGwKICAgIHRyeSB7ICRnb3QgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgcmV0dXJuIH0KICAgIGlmICgkbnVsbCAtZXEgJGdvdCkgeyByZXR1cm4gfQogICAgJGJ5dGVzID0gW2xvbmddKEdldC1GaWVsZCAkZ290ICdieXRlcycpCiAgICAkdG90YWwgPSBbbG9uZ10oR2V0LUZpZWxkICRnb3QgJ3RvdGFsJykKICAgICRiZWZvcmUgPSBbbG9uZ10tMQogICAgJG9sZCA9IEdldC1Qcm9wICRTdGVwICdwcm9ncmVzcycKICAgIGlmICgkbnVsbCAtbmUgJG9sZCkgeyAkYmVmb3JlID0gW2xvbmddKEdldC1Qcm9wICRvbGQgJ2J5dGVzJykgfQogICAgaWYgKCRieXRlcyAtbGUgJGJlZm9yZSkgewogICAgICAgICMgTm90aGluZyBuZXcgYXJyaXZlZC4gQSBzdGVwIHRoYXQgc2F5cyBpdHMgd29yayBpcyBzdGlsbCBhbGl2ZSAoe2FsaXZlOiB0cnVlfTogYSBtb3ZlJ3MgbWVtb3J5IHBoYXNlIGNvcGllcyBubyBmaWxlLCBBRFItMDExNQogICAgICAgICMgVzMtM2EpIG1vdmVzIGl0cyBwcm9ncmVzcyB0aW1lIG9uY2UgYSBtaW51dGUsIHNvIHRoZSBob2xkIGRvZXMgbm90IHN0YWxsIHdoaWxlIEh5cGVyLVYgd29ya3MuCiAgICAgICAgaWYgKChHZXQtRmllbGQgJGdvdCAnYWxpdmUnKSAtbmUgJHRydWUpIHsgcmV0dXJuIH0KICAgICAgICAkYXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJG9sZCAnYXQnKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGF0IC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRhdCkuVG90YWxTZWNvbmRzIC1sdCA2MCkgeyByZXR1cm4gfQogICAgICAgICRieXRlcyA9ICRiZWZvcmUKICAgIH0KICAgICRwY3QgPSAwCiAgICBpZiAoJHRvdGFsIC1ndCAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDk5LCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGJ5dGVzIC8gW2RvdWJsZV0kdG90YWwpKSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHByb2dyZXNzID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGJ5dGVzID0gJGJ5dGVzOyB0b3RhbCA9ICR0b3RhbDsgYXQgPSAoR2V0LU5vd1RleHQpIH07IHBlcmNlbnQgPSAkcGN0IH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gcm9sbGluZyBiYWNrOiBlYWNoIHRvdWNoZWQgc3RlcCdzIHJvbGxiYWNrLCBuZXdlc3QgZmlyc3QsIGZyb20gdGhlIHNhZmUgc3RhdGU7IG5vdGhpbmcgaXMgZGVsZXRlZCBidXQgdGhyb3VnaCBSZW1vdmUtRmlsZVNhZmVseSAtLS0tCmZ1bmN0aW9uIFN0ZXAtUm9sbGJhY2soJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICAkcGVuZGluZyA9IEAoJHN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3BlbmRpbmcnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3JvbGxlZF9iYWNrJyB9KQogICAgaWYgKCRwZW5kaW5nLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdyb2xsZWRfYmFjayc7IHJldHVybiB9CiAgICAkc3RlcCA9ICRwZW5kaW5nWyRwZW5kaW5nLkNvdW50IC0gMV0KICAgICRyYiA9IEdldC1Qcm9wICRzdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnKSB7CiAgICAgICAgJGlkcyA9IEdldC1TdGVwUm9sbGJhY2tJZHMgJEUKICAgICAgICAkbmFtZSA9ICdVbmRvLScgKyBbc3RyaW5nXSRyYgogICAgICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ25vdF9zdXBwb3J0ZWQnICdUaGlzIHZlcnNpb24gb2YgdGhlIHJ1bm5lciBjYW5ub3QgdW5kbyB0aGF0IHN0ZXAuJzsgcmV0dXJuIH0KICAgICAgICB0cnkgeyAkbnVsbCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJHN0ZXAgJGlkcyB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJHN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3JvbGxlZF9iYWNrJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSBvbmUgcGFzcyBvdmVyIG9uZSBlbnRyeSAtLS0tCmZ1bmN0aW9uIFN0ZXAtT3BFbnRyeSgkRSkgewogICAgaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdzdGFydGluZycgLWFuZCAkbnVsbCAtZXEgJEUuYWNrQXQpIHsKICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdydW5uaW5nJwogICAgICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfSBlbHNlaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdydW5uaW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgICMgQSBSZXN1bWUgb3IgUm9sbCBiYWNrIHNldCB0aGUgc3RhdGUgYW5kIGNsZWFyZWQgdGhlIGFja25vd2xlZGdlbWVudC4KICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgIH0KICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIFtzdHJpbmddJEUuc3RhdGUgLW5lICdydW5uaW5nJykgeyByZXR1cm4gfQogICAgaWYgKC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkRSkpIHsKICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnZmlsZXNfY2hhbmdlZCcgJ1RoZSBzdGVwcyBmaWxlIG9mIHRoaXMgb3BlcmF0aW9uIGlzIG1pc3Npbmcgb3Igd2FzIGNoYW5nZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJEUuZGlyZWN0aW9uIC1lcSAncm9sbGJhY2snKSB7IFN0ZXAtUm9sbGJhY2sgJEU7IHJldHVybiB9CiAgICAkdG9kbyA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkdG9kby5Db3VudCAtZXEgMCkgeyBTZXQtRW50cnlFbmRlZCAkRSAnc3VjY2VlZGVkJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHRvZG9bMF0KICAgIHN3aXRjaCAoW3N0cmluZ10kc3RlcC5zdGF0ZSkgewogICAgICAgICdwZW5kaW5nJyB7IFN0YXJ0LVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgICdydW5uaW5nJyB7IFdhdGNoLVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgIGRlZmF1bHQgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAncnVubmVyX3N0b3BwZWQnICdBIHN0ZXAgd2FzIGxlZnQgaW4gYW4gdW5jbGVhciBzdGF0ZS4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyAtLS0tIGhvdXNla2VlcGluZzogdG9tYnN0b25lcywgb2xkIGZpbGVzLCBhIGhvbGQgd2hvc2UgZW50cnkgaXMgZ29uZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1QcnVuaW5nIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgY29udGludWUgfQogICAgICAgICAgICAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZS5lbmRlZEF0CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzApIHsKICAgICAgICAgICAgICAgIE5ldy1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkKICAgICAgICAgICAgICAgIFNldC1PcFZhbHVlICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChOZXctT3BUb21ic3RvbmUgJGUpIC1Db21wcmVzcykKICAgICAgICAgICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGlkKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUb21ic3RvbmVzJykpIHsKICAgICAgICAgICAgJHQgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJHQgPSAkbnVsbCB9CiAgICAgICAgICAgICRlbmRlZCA9ICRudWxsCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHQpIHsgJGVuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICR0ICdlbmRlZEF0JykgfQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlbmRlZCAtYW5kICgkbm93IC0gJGVuZGVkKS5Ub3RhbERheXMgLWdlIDM2NSkgeyBSZW1vdmUtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkaWQpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yICgtbm90IChHZXQtRW50cnlPcGVuICRlKSAtYW5kIFtzdHJpbmddJGUuc3RhdGUgLW5lICdpbnRlcnJ1cHRlZCcpKSB7IFJlbW92ZS1Ib3N0SG9sZCAkaWQgfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFN0ZXBzIGZpbGVzIGFuZCBvbGRlciBydW5uZXIgZmlsZXMgdGhhdCBubyBvcGVuIGVudHJ5IGFuZCBubyB0YXNrIG5hbWVzIGFyZSByZW1vdmVkIChvbmx5IHRocm91Z2ggUmVtb3ZlLU93bkZpbGUpLgpmdW5jdGlvbiBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyhbc3RyaW5nW11dJEtlZXBTdGVwcykgewogICAgJGRpciA9IEdldC1SdW5uZXJGb2xkZXIKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGRpciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGYuTmFtZSAtbWF0Y2ggJ15odnJ1bi0oWzAtOWEtZl17OH0pXC5wczEkJykgewogICAgICAgICAgICBpZiAoJGYuTmFtZSAtbmUgKCdodnJ1bi0nICsgKFtzdHJpbmddJEh2UnVuU2hhKS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgICAgIH0gZWxzZWlmICgkZi5OYW1lIC1tYXRjaCAnLXN0ZXBzLShbMC05YS1mXXs4fSlcLnBzbTEkJykgewogICAgICAgICAgICBpZiAoQCgkS2VlcFN0ZXBzKSAtbm90Y29udGFpbnMgJE1hdGNoZXNbMV0pIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfQogICAgfQp9CiMgTm90aGluZyBvZiBvdXJzIGlzIGtlcHQgb25jZSB0aGUgYWdlbnQgaXMgZ29uZSBhbmQgbm90aGluZyBpcyBvcGVuOiB0aGUgdGFza3MsIHRoZSBmaWxlcywgdGhlIGpvdXJuYWwsIHRoZSBob2xkcy4KZnVuY3Rpb24gSW52b2tlLVNlbGZDbGVhbiB7CiAgICBpZiAoJG51bGwgLW5lIChHZXQtU2VydmljZSAtTmFtZSBFYXN5Uk1NQWdlbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7IHJldHVybiAkZmFsc2UgfQogICAgIyBBIHRydXN0IHRoYXQgaGFzIG5vdCBlbmRlZCBpcyBzdGlsbCB0byBiZSB0YWtlbiBiYWNrIGJ5IGl0cyBvd24gdGFzayAoQURSLTAxMTUgc2VjdGlvbiAyLjMpLCB3aGljaCBuZWVkcyBpdHMgcmVjb3JkLgogICAgaWYgKEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RydXN0JykuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkdCBpbiBAKEdldC1TY2hlZHVsZWRUYXNrIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uVGFza05hbWUuU3RhcnRzV2l0aCgnRWFzeVJNTSBIeXBlci1WICcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkgfSkpIHsgUmVtb3ZlLVdvcmtUYXNrICR0LlRhc2tOYW1lIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICRudWxsID0gUmVtb3ZlLU93bkZpbGUgKEdldC1SdW5uZXJGb2xkZXIpCiAgICBSZW1vdmUtT3BSZWdpc3RyeQogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSB0aGUgbG9vcCAtLS0tCmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckluZm8gewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgJGluZm8gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgaHZydW5TaGEgPSBbc3RyaW5nXSRIdlJ1blNoYTsgam91cm5hbFZlcnNpb24gPSAxIH0KICAgICAgICBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRpbmZvIC1Db21wcmVzcykKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIE9uZSBwYXNzOiBldmVyeSBvcGVuIGVudHJ5IGdldHMgb25lIHN0ZXAgb2Ygd29yay4gUmV0dXJucyBob3cgbWFueSBlbnRyaWVzIGFyZSBvcGVuIChydW5uaW5nLCBvciB3YWl0aW5nIHRvIGJlIGFja25vd2xlZGdlZCkuCmZ1bmN0aW9uIEludm9rZS1SdW5uZXJQYXNzKCRTZWVuKSB7CiAgICAkb3BlbiA9IDAKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJFNlZW4uQ29udGFpbnNLZXkoJGlkKSAtYW5kIFtpbnRdJGUucmV2aXNpb24gLWx0IFtpbnRdJFNlZW5bJGlkXSkgewogICAgICAgICAgICBpZiAoR2V0LUVudHJ5T3BlbiAkZSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2pvdXJuYWxfcm9sbGVkX2JhY2snICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIHdlbnQgYmFjayB0byBhbiBlYXJsaWVyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICAkU2VlblskaWRdID0gW2ludF0kZS5yZXZpc2lvbgogICAgICAgIGlmICgtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJG9wZW4rKwogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgdHJ5IHsgU3RlcC1PcEVudHJ5ICRlIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkb3Blbgp9CmZ1bmN0aW9uIEludm9rZS1SdW5uZXJCb2R5IHsKICAgIFdyaXRlLVJ1bm5lckluZm8KICAgIEludm9rZS1TdGFydHVwU2NhbgogICAgJG51bGwgPSBXYWl0LUh5cGVyVlNlcnZpY2VzCiAgICAkc2VlbiA9IEB7fQogICAgJGlkbGUgPSAwCiAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRvcGVuID0gSW52b2tlLVJ1bm5lclBhc3MgJHNlZW4KICAgICAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRsYXN0UHJ1bmUpLlRvdGFsTWludXRlcyAtZ2UgNjApIHsKICAgICAgICAgICAgSW52b2tlLVBydW5pbmcKICAgICAgICAgICAgJGtlZXAgPSBAKCkKICAgICAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZSAtYW5kICgoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpKSB7ICRrZWVwICs9IChbc3RyaW5nXSRlLnN0ZXBzU2hhKS5TdWJzdHJpbmcoMCwgW21hdGhdOjpNaW4oOCwgKFtzdHJpbmddJGUuc3RlcHNTaGEpLkxlbmd0aCkpIH0KICAgICAgICAgICAgfQogICAgICAgICAgICBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyAka2VlcAogICAgICAgICAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgfQogICAgICAgIGlmICgkb3BlbiAtZ3QgMCkgeyAkaWRsZSA9IDAgfSBlbHNlIHsgJGlkbGUgKz0gKEdldC1SdW5uZXJTZWNvbmRzKSB9CiAgICAgICAgaWYgKCRpZGxlIC1nZSAzMCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICBpZiAoSW52b2tlLVNlbGZDbGVhbikgeyByZXR1cm4gfQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgKEdldC1SdW5uZXJTZWNvbmRzKQogICAgfQp9CmZ1bmN0aW9uIEludm9rZS1PcFJ1bm5lciB7CiAgICAkbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLVJ1bm5lcicKICAgICRnb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRnb3QgPSAkbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRnb3QgPSAkdHJ1ZSB9CiAgICBpZiAoLW5vdCAkZ290KSB7ICRteC5EaXNwb3NlKCk7IHJldHVybiB9CiAgICB0cnkgewogICAgICAgIHRyeSB7IEludm9rZS1SdW5uZXJCb2R5IH0gY2F0Y2ggewogICAgICAgICAgICAjIFRoZSBsb29wJ3Mgb3duIGZhaWx1cmUgaXMga2VwdCBmb3Igd2hvZXZlciBsb29rcywgYW5kIHRoZSBuZXh0IHN0YXJ0IG9mIHRoZSBydW5uZXIgYmVnaW5zIHdpdGggdGhlIHN0YXJ0dXAgc2Nhbi4KICAgICAgICAgICAgdHJ5IHsgU2V0LU9wVmFsdWUgJycgJ1J1bm5lckVycm9yJyAoKEdldC1Ob3dUZXh0KSArICcgJyArIFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgewogICAgICAgIHRyeSB7ICRteC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJG14LkRpc3Bvc2UoKQogICAgfQp9CiMgV2hhdCB0aGUgdGFzaydzIGNvbW1hbmQgc2V0IChIdiB2YXJpYWJsZXMpIHNheXMgdG8gZG86IHRoZSBydW5uZXIsIG9yIG9uZSB3b3JrIHRhc2suCmZ1bmN0aW9uIFN0YXJ0LUh2RW50cnkgewogICAgJG1vZGUgPSBHZXQtVmFyaWFibGUgLU5hbWUgSHZNb2RlIC1WYWx1ZU9ubHkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmIChbc3RyaW5nXSRtb2RlIC1lcSAnd29yaycpIHsKICAgICAgICBJbnZva2UtT3BXb3JrIChbc3RyaW5nXShHZXQtVmFyaWFibGUgLU5hbWUgSHZPcCAtVmFsdWVPbmx5KSkgKFtpbnRdKEdldC1WYXJpYWJsZSAtTmFtZSBIdlN0ZXAgLVZhbHVlT25seSkpCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBJbnZva2UtT3BSdW5uZXIKfQoKU3RhcnQtSHZFbnRyeQo='))
$HvRunSha = '3d7f8ff6f7c55116b60d5d565df0aa2c731a4cd692b0a7659d578f9a565932ea'
$HvStepsPrefix = 'transfer'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1UOiB0aGUgc3RlcHMgb2YgdGhlIHRyYW5zZmVyIHBhY2thZ2UncyBvcGVyYXRpb25zIChBRFItMDA5OSBzZWN0aW9uIDFiLjU7IGNvbnRyYWN0IHNlY3Rpb24gNi42KS4gVGhlIHJ1bm5lciBpbXBvcnRzIHRoaXMgZmlsZSBieSBpdHMgU0hBLTI1NiBhbmQgY2FsbHMKIyBJbnZva2UtU3RlcC08a2luZD4tPHN0ZXA+LCBUZXN0LVN0ZXAtLi4uLCBVbmRvLTxyb2xsYmFjaz4gYW5kIEdldC1TYWZlLTxraW5kPi4gSXQgcnVucyBhcyBTWVNURU0gaW4gdGhlIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSBwYXJhbWV0ZXIuCgojID09PT0gcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmVzIChXUC1UKTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIFRoZSBzdGVwcyBmaWxlIHJ1bnMgaW4gdGhlIHJ1bm5lciwgd2hlcmUgdGhlcmUgaXMgbm8gJHAsIHNvIG5vdGhpbmcgaGVyZSByZWFkcyBhIHBhcmFtZXRlcjogZXZlcnkgdmFsdWUgY29tZXMgaW4gYXMgYW4gYXJndW1lbnQuCmZ1bmN0aW9uIENvbnZlcnRUby1UeENpbVRleHQoJEluc3RhbmNlKSB7CiAgICAkc2VyID0gW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLlNlcmlhbGl6YXRpb24uQ2ltU2VyaWFsaXplcl06OkNyZWF0ZSgpCiAgICAkYnl0ZXMgPSAkc2VyLlNlcmlhbGl6ZSgkSW5zdGFuY2UsIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5TZXJpYWxpemF0aW9uLkluc3RhbmNlU2VyaWFsaXphdGlvbk9wdGlvbnNdOjpOb25lKQogICAgcmV0dXJuIFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVuaWNvZGUuR2V0U3RyaW5nKCRieXRlcykKfQpmdW5jdGlvbiBHZXQtVHhTZXJ2aWNlIHsKICAgIHJldHVybiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1hbmFnZW1lbnRTZXJ2aWNlKVswXQp9CiMgVGhlIHN5c3RlbSBvZiBhIGNsYXNzIChNc3ZtX0NvbXB1dGVyU3lzdGVtLCBvciBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBmb3IgYSBwbGFubmVkIFZNKSB3aG9zZSBuYW1lIGlzIHRoaXMgSUQsIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtVHhTeXN0ZW0oW3N0cmluZ10kSWQsIFtzdHJpbmddJENsYXNzKSB7CiAgICAkd2FudCA9ICRJZC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgJENsYXNzKSkgewogICAgICAgIGlmICgoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICR3YW50KSB7IHJldHVybiAkcyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhKb2JJZCgkUmVzdWx0KSB7CiAgICAkam9iID0gR2V0LVByb3AgJFJlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1lcSAkam9iKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10oR2V0LVByb3AgJGpvYiAnSW5zdGFuY2VJRCcpCn0KIyBUaGUgZXJyb3JzIGEgZmFpbGVkIG9yIHdhcm5lZCBqb2IgbGlzdHMgKEdldEVycm9yRXgpOiB7Y29kZSwgbWVzc2FnZSwgc291cmNlfS4gY29kZSBpcyBIeXBlci1WJ3Mgb3duIG1lc3NhZ2UgbnVtYmVyLgpmdW5jdGlvbiBHZXQtVHhKb2JJdGVtcygkSm9iKSB7CiAgICAkaXRlbXMgPSBAKCkKICAgIHRyeSB7CiAgICAgICAgJGUgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkSm9iIC1NZXRob2ROYW1lIEdldEVycm9yRXggLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBmb3JlYWNoICgkdCBpbiBAKCRlLkVycm9ycykpIHsKICAgICAgICAgICAgJHggPSBbeG1sXShbc3RyaW5nXSR0KQogICAgICAgICAgICAkY29kZSA9IDAKICAgICAgICAgICAgJG1zZyA9ICcnCiAgICAgICAgICAgICRzcmMgPSAnJwogICAgICAgICAgICBmb3JlYWNoICgkcHIgaW4gQCgkeC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICR2ID0gJycKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHByLlBTT2JqZWN0LlByb3BlcnRpZXNbJ1ZBTFVFJ10pIHsgJHYgPSBbc3RyaW5nXSRwci5WQUxVRSB9CiAgICAgICAgICAgICAgICAkbiA9IFtzdHJpbmddJHByLk5BTUUKICAgICAgICAgICAgICAgIGlmICgkbiAtZXEgJ01lc3NhZ2VJRCcpIHsgJG0gPSAwOyBpZiAoW2ludF06OlRyeVBhcnNlKCR2LCBbcmVmXSRtKSkgeyAkY29kZSA9ICRtIH0gfQogICAgICAgICAgICAgICAgZWxzZWlmICgkbiAtZXEgJ01lc3NhZ2UnKSB7ICRtc2cgPSAkdiB9CiAgICAgICAgICAgICAgICBlbHNlaWYgKCRuIC1lcSAnRXJyb3JTb3VyY2UnKSB7ICRzcmMgPSAkdiB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgJGl0ZW1zICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGNvZGU7IG1lc3NhZ2UgPSAkbXNnOyBzb3VyY2UgPSAkc3JjIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICByZXR1cm4gQCgkaXRlbXMpCn0KIyBXYWl0cyBhdCBtb3N0ICRTZWNvbmRzIGZvciBhIGpvYiB0aGF0IGEgQ0lNIG1ldGhvZCBzdGFydGVkLCByZWFkIGJ5IGl0cyBJRC4gSXQgb25seSB3YXRjaGVzOiBub3RoaW5nIGhlcmUgY2FuY2VscyBhIGpvYi4KIyB7ZG9uZSwgc3RhdGUsIGVycm9yQ29kZSwgdGV4dCwgaXRlbXN9OiBkb25lIGlzIGZhbHNlIHdoZW4gdGhlIGpvYiBpcyBzdGlsbCBnb2luZyBvciBjYW4gbm8gbG9uZ2VyIGJlIGZvdW5kLgpmdW5jdGlvbiBXYWl0LVR4Sm9iKFtzdHJpbmddJEpvYklkLCBbaW50XSRTZWNvbmRzKSB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkU2Vjb25kcykKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRqID0gR2V0LUpvYkJ5SWQgJEpvYklkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gMDsgZXJyb3JDb2RlID0gMDsgdGV4dCA9ICcnOyBpdGVtcyA9IEAoKSB9IH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkpIHsKICAgICAgICAgICAgJGl0ZW1zID0gQCgpCiAgICAgICAgICAgIGlmICgkc3RhdGUgLW5lIDcpIHsgJGl0ZW1zID0gQChHZXQtVHhKb2JJdGVtcyAkaikgfQogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkdHJ1ZTsgc3RhdGUgPSAkc3RhdGU7IGVycm9yQ29kZSA9IFtpbnRdJGouRXJyb3JDb2RlOyB0ZXh0ID0gW3N0cmluZ10kai5FcnJvckRlc2NyaXB0aW9uOyBpdGVtcyA9ICRpdGVtcyB9CiAgICAgICAgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICR1bnRpbCkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gJHN0YXRlOyBlcnJvckNvZGUgPSAwOyB0ZXh0ID0gJyc7IGl0ZW1zID0gQCgpIH0gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KIyBUaGUgYW5zd2VyIG9mIGEgQ0lNIG1ldGhvZCB0aGF0IG11c3QgZmluaXNoIHdpdGhpbiAkU2Vjb25kczogMCBvciBhIGpvYiB0aGF0IGVuZGVkIHdlbGwgaXMgJG51bGw7IGFueXRoaW5nIGVsc2UgaXMgdGhlIHdhaXQncyByZXN1bHQuCmZ1bmN0aW9uIENvbXBsZXRlLVR4Q2FsbCgkUmVzdWx0LCBbaW50XSRTZWNvbmRzKSB7CiAgICAkcnYgPSBbaW50XSRSZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9CiAgICAkdyA9IFdhaXQtVHhKb2IgKEdldC1UeEpvYklkICRSZXN1bHQpICRTZWNvbmRzCiAgICBpZiAoJHcuZG9uZSAtYW5kICR3LnN0YXRlIC1lcSA3KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJHcKfQpmdW5jdGlvbiBHZXQtVHhTZXR0aW5ncygkUGxhbm5lZCkgewogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkUGxhbm5lZCAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEpKSB7IHJldHVybiAkcyB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhQYXJ0cygkU2V0dGluZ3MsIFtzdHJpbmddJENsYXNzKSB7CiAgICByZXR1cm4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkU2V0dGluZ3MgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgJENsYXNzKQp9CiMgQ2hhbmdlcyBvbmUgcmVzb3VyY2Ugc2V0dGluZyBvZiBhIHBsYW5uZWQgVk0gKGEgZGlzaydzIGZpbGUsIGFuIGFkYXB0ZXIncyBzd2l0Y2gpIGFuZCB3YWl0cyBmb3IgSHlwZXItViB0byBmaW5pc2guCmZ1bmN0aW9uIFNldC1UeFJlc291cmNlKCRJbnN0YW5jZSkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgTW9kaWZ5UmVzb3VyY2VTZXR0aW5ncyAtQXJndW1lbnRzIEB7IFJlc291cmNlU2V0dGluZ3MgPSBAKENvbnZlcnRUby1UeENpbVRleHQgJEluc3RhbmNlKSB9IC1FcnJvckFjdGlvbiBTdG9wCiAgICAkdyA9IENvbXBsZXRlLVR4Q2FsbCAkciA2MAogICAgaWYgKCRudWxsIC1uZSAkdykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBjb3VsZCBub3QgY2hhbmdlIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZS4nIH0KfQojIERlc3Ryb3lzIGEgcGxhbm5lZCBWTSBieSBpdHMgSUQ6IG9ubHkgYSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBpcyBldmVyIGxvb2tlZCBhdCwgbmV2ZXIgYSByZWdpc3RlcmVkIFZNLiBUcnVlIHdoZW4gaXQgaXMgZ29uZS4KZnVuY3Rpb24gUmVtb3ZlLVR4UGxhbm5lZChbc3RyaW5nXSRJZCkgewogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkSWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBEZXN0cm95U3lzdGVtIC1Bcmd1bWVudHMgQHsgQWZmZWN0ZWRTeXN0ZW0gPSAkc3lzIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDYwCiAgICByZXR1cm4gKCRudWxsIC1lcSAkdykKfQpmdW5jdGlvbiBUZXN0LVR4SW5zaWRlKFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJFJvb3QpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRSb290KSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmdWxsID0gJycKICAgICRiYXNlID0gJycKICAgIHRyeSB7CiAgICAgICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkUGF0aCkKICAgICAgICAkYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRSb290KS5UcmltRW5kKCdcJykgKyAnXCcKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkZnVsbC5TdGFydHNXaXRoKCRiYXNlLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKQp9CiMgV2h5IGEgZm9sZGVyIG9uIGEgY2x1c3RlciBzaGFyZWQgdm9sdW1lIGNhbm5vdCBiZSB1c2VkICgnJyB3aGVuIGl0IGNhbikuIEV2ZXJ5IHN1Y2ggdm9sdW1lIGlzIGEgbW91bnQgcG9pbnQsIHNvIEdldC1QYXRoUmVhc29uIHJlZnVzZXMKIyBpdHMgcGF0aHM6IHRoZXNlIGFyZSB0aGUgc2FtZSBydWxlcyBmb3Igd2hhdCBpcyBiZWxvdyB0aGUgdm9sdW1lJ3Mgb3duIGZvbGRlciwgd2hpY2ggVGVzdC1Dc3ZQYXRoIChjbHVzdGVyIHBhY2thZ2UpIGhhcyBuYW1lZC4KZnVuY3Rpb24gR2V0LUNzdlBhdGhSZWFzb24oW3N0cmluZ10kUGF0aCwgW3N0cmluZ10kVm9sdW1lKSB7CiAgICAkcm9vdCA9ICRWb2x1bWUuVHJpbUVuZCgnXCcpCiAgICBpZiAoLW5vdCAoVGVzdC1UeEluc2lkZSAkcm9vdCAoSm9pbi1QYXRoIChbU3lzdGVtLklPLlBhdGhdOjpHZXRQYXRoUm9vdChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpKSAnQ2x1c3RlclN0b3JhZ2UnKSkpIHsgcmV0dXJuICdUaGF0IGlzIG5vdCBhIGNsdXN0ZXIgc2hhcmVkIHZvbHVtZS4nIH0KICAgIGlmICgtbm90IChUZXN0LVR4SW5zaWRlICRQYXRoICRyb290KSkgeyByZXR1cm4gJ1BpY2sgYSBmb2xkZXIgYmVsb3cgdGhlIGNsdXN0ZXIgc2hhcmVkIHZvbHVtZSwgbm90IHRoZSB2b2x1bWUgaXRzZWxmLicgfQogICAgaWYgKCRQYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJFBhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRQYXRoKS5UcmltRW5kKCdcJykKICAgICR3YWxrID0gJHJvb3QKICAgIGZvcmVhY2ggKCRzZWcgaW4gJGZ1bGwuU3Vic3RyaW5nKCRyb290Lkxlbmd0aCkuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpKSB7CiAgICAgICAgaWYgKCRzZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgIGlmICgkc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICAgICAgaWYgKCRzZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICAkd2FsayA9IEpvaW4tUGF0aCAkd2FsayAkc2VnCiAgICAgICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJHdhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1uZSAkaXRlbSAtYW5kIChbaW50XSRpdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBXaGF0IGEgcGxhbm5lZCBWTSBhdHRhY2hlczoge3NldHRpbmcsIGtpbmQsIHBhdGh9LiBraW5kIGlzIGRpc2sgKGEgdmlydHVhbCBoYXJkIGRpc2spLCBwYXNzdGhyb3VnaCAoYSBwaHlzaWNhbCBkaXNrKSBvciByZW1vdmFibGUgKGEgRFZEIG9yIGZsb3BweSBpbWFnZSkuCmZ1bmN0aW9uIEdldC1UeERpc2tzKCRTZXR0aW5ncykgewogICAgJHJvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LVR4UGFydHMgJFNldHRpbmdzICdNc3ZtX1N0b3JhZ2VBbGxvY2F0aW9uU2V0dGluZ0RhdGEnKSkgewogICAgICAgICRzdWIgPSBbc3RyaW5nXSRkLlJlc291cmNlU3ViVHlwZQogICAgICAgICRwYXRoID0gJycKICAgICAgICAkaHIgPSBAKCRkLkhvc3RSZXNvdXJjZSkKICAgICAgICBpZiAoJGhyLkNvdW50IC1ndCAwIC1hbmQgJG51bGwgLW5lICRoclswXSkgeyAkcGF0aCA9IFtzdHJpbmddJGhyWzBdIH0KICAgICAgICAka2luZCA9ICdyZW1vdmFibGUnCiAgICAgICAgaWYgKCRzdWIuSW5kZXhPZignVmlydHVhbCBIYXJkIERpc2snLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtZ2UgMCkgeyAka2luZCA9ICdkaXNrJyB9CiAgICAgICAgZWxzZWlmICgkc3ViLkluZGV4T2YoJ1BoeXNpY2FsIERpc2snLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtZ2UgMCkgeyAka2luZCA9ICdwYXNzdGhyb3VnaCcgfQogICAgICAgICRyb3dzICs9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXR0aW5nID0gJGQ7IGtpbmQgPSAka2luZDsgcGF0aCA9ICRwYXRoIH0KICAgIH0KICAgIHJldHVybiBAKCRyb3dzKQp9CiMgQSBkaXNrIGZpbGUgYW4gZXhwb3J0IG1hZGU6IGluIHRoZSBmb2xkZXIncyAiVmlydHVhbCBIYXJkIERpc2tzIiwgb3IgdGhlIG9uZSBmaWxlIG9mIHRoYXQgbmFtZSBhbnl3aGVyZSB1bmRlciB0aGUgZm9sZGVyLgpmdW5jdGlvbiBGaW5kLVR4RGlza0ZpbGUoW3N0cmluZ10kUm9vdCwgW3N0cmluZ10kTmFtZSkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCROYW1lKSkgeyByZXR1cm4gJycgfQogICAgJGRpcmVjdCA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoICRSb290ICdWaXJ0dWFsIEhhcmQgRGlza3MnKSAkTmFtZQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGRpcmVjdCAtUGF0aFR5cGUgTGVhZikgeyByZXR1cm4gJGRpcmVjdCB9CiAgICAkZm91bmQgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRSb290IC1SZWN1cnNlIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uTmFtZS5FcXVhbHMoJE5hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pCiAgICBpZiAoJGZvdW5kLkNvdW50IC1lcSAxKSB7IHJldHVybiBbc3RyaW5nXSRmb3VuZFswXS5GdWxsTmFtZSB9CiAgICByZXR1cm4gJycKfQojIEFub3RoZXIgVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiB0aGF0IHVzZXMgdGhlIGZpbGUgKCdpbl91c2UnKSwgbm90IGNvdW50aW5nIHRoZSBwbGFubmVkIFZNIGl0c2VsZjsgJycgd2hlbiBub25lIGRvZXMuCmZ1bmN0aW9uIEdldC1UeE90aGVyVXNlKCRGdSwgW3N0cmluZ10kUGF0aCwgW3N0cmluZ10kUGxhbm5lZElkKSB7CiAgICAkYyA9ICRQYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRrZXkgaW4gQCgkRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICAkciA9ICRGdS5Sb290c1ska2V5XQogICAgICAgIGlmIChbc3RyaW5nXSRyLmtpbmQgLWVxICdwbGFubmVkJyAtYW5kIFtzdHJpbmddJHIub3duZXIgLWVxICRQbGFubmVkSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgka2V5IC1lcSAkYykgeyByZXR1cm4gJ2luX3VzZScgfQogICAgfQogICAgaWYgKCRGdS5EaXNrLkZpbGVzLkNvbnRhaW5zS2V5KCRjKSkgeyByZXR1cm4gJ2luX3VzZScgfQogICAgcmV0dXJuICcnCn0KIyBXaGVyZSBlYWNoIGZpbGUgdGhlIHBsYW5uZWQgVk0gbmFtZXMgcmVhbGx5IGlzLiBBbiBleHBvcnQga2VlcHMgdGhlIGRpc2tzJyBvbGQsIGFic29sdXRlIHBhdGhzIGluIGl0cyBjb25maWd1cmF0aW9uLCBzbyBhIGRpc2sgaXMKIyB0YWtlbiBmcm9tIHRoZSBpbXBvcnQgZm9sZGVyICh0aGUgY29weSB0aGUgZXhwb3J0IG1hZGUpLCBuZXZlciBmcm9tIHdoZXJlIHRoZSBvbGQgVk0ga2VwdCBpdC4gRXZlcnkgZGlzayBtdXN0IGVuZCB1cCBpbnNpZGUgdGhlCiMgZm9sZGVyLCBiZSBhIHZpcnR1YWwgaGFyZCBkaXNrIGZpbGUsIHBhc3MgdGhlIHBhdGggcnVsZXMgYW5kIGJlIG5vIG90aGVyIFZNJ3MuIEEgRFZEIG9yIGZsb3BweSBpbWFnZSBvdXRzaWRlIHRoZSBmb2xkZXIgaXMgZWplY3RlZC4KIyBSZXR1cm5zIHJvd3Mge2tpbmQsIG5hbWUsIHBhdGgsIHN0YXRlfTsgc3RhdGUgaXMgb2ssIHJlcG9pbnRlZCwgZWplY3RlZCwgbWlzc2luZywgb3V0c2lkZSwgaW5fdXNlLCBub3RfYV9kaXNrIG9yIHBhc3N0aHJvdWdoLgojICRBcHBseSB3cml0ZXMgdGhlIHJlcG9pbnRzIGFuZCBlamVjdHMgKE1vZGlmeVJlc291cmNlU2V0dGluZ3Mgb24gdGhlIHBsYW5uZWQgVk0pOyBub3RoaW5nIGVsc2UgY2hhbmdlcy4KZnVuY3Rpb24gUmVzb2x2ZS1UeERpc2tzKCRTZXR0aW5ncywgW3N0cmluZ10kUm9vdCwgJEZ1LCBbc3RyaW5nXSRQbGFubmVkSWQsIFtib29sXSRBcHBseSkgewogICAgJG91dCA9IEAoKQogICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtVHhEaXNrcyAkU2V0dGluZ3MpKSB7CiAgICAgICAgJG5hbWUgPSAnJwogICAgICAgIGlmICgkZC5wYXRoIC1uZSAnJykgeyAkbmFtZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRkLnBhdGgpIH0KICAgICAgICAkc3RhdGUgPSAnb2snCiAgICAgICAgJHdhbnQgPSAkZC5wYXRoCiAgICAgICAgaWYgKCRkLmtpbmQgLWVxICdwYXNzdGhyb3VnaCcpIHsKICAgICAgICAgICAgJHN0YXRlID0gJ3Bhc3N0aHJvdWdoJwogICAgICAgIH0gZWxzZWlmICgkZC5raW5kIC1lcSAncmVtb3ZhYmxlJykgewogICAgICAgICAgICBpZiAoJGQucGF0aCAtbmUgJycgLWFuZCAtbm90ICgoVGVzdC1UeEluc2lkZSAkZC5wYXRoICRSb290KSAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRkLnBhdGggLVBhdGhUeXBlIExlYWYpKSkgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ2VqZWN0ZWQnCiAgICAgICAgICAgICAgICBpZiAoJEFwcGx5KSB7ICRkLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgpOyBTZXQtVHhSZXNvdXJjZSAkZC5zZXR0aW5nIH0KICAgICAgICAgICAgfQogICAgICAgIH0gZWxzZSB7CiAgICAgICAgICAgICR3YW50ID0gJycKICAgICAgICAgICAgaWYgKCRkLnBhdGggLW5lICcnIC1hbmQgKFRlc3QtVHhJbnNpZGUgJGQucGF0aCAkUm9vdCkgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZC5wYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyAkd2FudCA9ICRkLnBhdGggfSBlbHNlIHsgJHdhbnQgPSBGaW5kLVR4RGlza0ZpbGUgJFJvb3QgJG5hbWUgfQogICAgICAgICAgICBpZiAoJHdhbnQgLWVxICcnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnb3V0c2lkZScKICAgICAgICAgICAgICAgIGlmICgkZC5wYXRoIC1uZSAnJyAtYW5kIChUZXN0LVR4SW5zaWRlICRkLnBhdGggJFJvb3QpKSB7ICRzdGF0ZSA9ICdtaXNzaW5nJyB9CiAgICAgICAgICAgIH0gZWxzZWlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJHdhbnQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtbm90bWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnbm90X2FfZGlzaycKICAgICAgICAgICAgfSBlbHNlaWYgKChHZXQtUGF0aFJlYXNvbiAkd2FudCkgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnb3V0c2lkZScKICAgICAgICAgICAgfSBlbHNlaWYgKChHZXQtVHhPdGhlclVzZSAkRnUgJHdhbnQgJFBsYW5uZWRJZCkgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnaW5fdXNlJwogICAgICAgICAgICB9IGVsc2VpZiAoLW5vdCAkd2FudC5FcXVhbHMoJGQucGF0aCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgICAgICRzdGF0ZSA9ICdyZXBvaW50ZWQnCiAgICAgICAgICAgICAgICBpZiAoJEFwcGx5KSB7ICRkLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgkd2FudCk7IFNldC1UeFJlc291cmNlICRkLnNldHRpbmcgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRvdXQgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGtpbmQgPSAkZC5raW5kOyBuYW1lID0gJG5hbWU7IHBhdGggPSAkd2FudDsgc3RhdGUgPSAkc3RhdGUgfQogICAgfQogICAgcmV0dXJuIEAoJG91dCkKfQojIFRoZSBhZGFwdGVycyBvZiBhIHBsYW5uZWQgVk06IHtzZXR0aW5nLCBuYW1lLCBzd2l0Y2hJZH07IHN3aXRjaElkIGlzIHRoZSBHVUlEIG9mIHRoZSBzd2l0Y2ggdGhlIGFkYXB0ZXIgd2FzIGNvbm5lY3RlZCB0bywgb3IgJycuCmZ1bmN0aW9uIEdldC1UeEFkYXB0ZXJzKCRTZXR0aW5ncykgewogICAgJHJvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRuIGluIEAoR2V0LVR4UGFydHMgJFNldHRpbmdzICdNc3ZtX0V0aGVybmV0UG9ydEFsbG9jYXRpb25TZXR0aW5nRGF0YScpKSB7CiAgICAgICAgJGhyID0gQCgkbi5Ib3N0UmVzb3VyY2UpCiAgICAgICAgJHJlZiA9ICcnCiAgICAgICAgaWYgKCRoci5Db3VudCAtZ3QgMCAtYW5kICRudWxsIC1uZSAkaHJbMF0pIHsgJHJlZiA9IFtzdHJpbmddJGhyWzBdIH0KICAgICAgICAkc2lkID0gJycKICAgICAgICAkbSA9IFtyZWdleF06Ok1hdGNoKCRyZWYsICdOYW1lPSIoWzAtOUEtRmEtZl17OH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17MTJ9KSInKQogICAgICAgIGlmICgkbS5TdWNjZXNzKSB7ICRzaWQgPSAkbS5Hcm91cHNbMV0uVmFsdWUuVG9Mb3dlckludmFyaWFudCgpIH0KICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdQHsgc2V0dGluZyA9ICRuOyBuYW1lID0gW3N0cmluZ10kbi5FbGVtZW50TmFtZTsgc3dpdGNoSWQgPSAkc2lkIH0KICAgIH0KICAgIHJldHVybiBAKCRyb3dzKQp9CmZ1bmN0aW9uIEdldC1UeFN3aXRjaElkcyB7CiAgICAkc2V0ID0gQHt9CiAgICBmb3JlYWNoICgkcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbEV0aGVybmV0U3dpdGNoKSkgeyAkc2V0Wyhbc3RyaW5nXSRzLk5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkdHJ1ZSB9CiAgICByZXR1cm4gJHNldAp9CmZ1bmN0aW9uIEdldC1UeFN3aXRjaFJlZihbc3RyaW5nXSRTd2l0Y2hJZCkgewogICAgcmV0dXJuICgnXFwnICsgW0Vudmlyb25tZW50XTo6TWFjaGluZU5hbWUgKyAnXHJvb3RcdmlydHVhbGl6YXRpb25cdjI6TXN2bV9WaXJ0dWFsRXRoZXJuZXRTd2l0Y2guQ3JlYXRpb25DbGFzc05hbWU9Ik1zdm1fVmlydHVhbEV0aGVybmV0U3dpdGNoIixOYW1lPSInICsgJFN3aXRjaElkLlRvVXBwZXJJbnZhcmlhbnQoKSArICciJykKfQojIEFuIGFkYXB0ZXIgd2hvc2Ugc3dpdGNoIGlzIG5vdCBvbiB0aGlzIGhvc3QgaXMgY29ubmVjdGVkIHRvICRTd2l0Y2hJZCwgb3IgbGVmdCBkaXNjb25uZWN0ZWQgd2hlbiB0aGF0IGlzICcnLiBSZXR1cm5zIHJvd3Mge25hbWUsIHN3aXRjaElkLCBzd2l0Y2hNaXNzaW5nfS4KZnVuY3Rpb24gU2V0LVR4QWRhcHRlcnMoJFNldHRpbmdzLCBbc3RyaW5nXSRTd2l0Y2hJZCwgW2Jvb2xdJEFwcGx5KSB7CiAgICAka25vd24gPSBHZXQtVHhTd2l0Y2hJZHMKICAgICRyb3dzID0gQCgpCiAgICBmb3JlYWNoICgkYSBpbiBAKEdldC1UeEFkYXB0ZXJzICRTZXR0aW5ncykpIHsKICAgICAgICAkbWlzc2luZyA9ICgkYS5zd2l0Y2hJZCAtbmUgJycgLWFuZCAtbm90ICRrbm93bi5Db250YWluc0tleSgkYS5zd2l0Y2hJZCkpCiAgICAgICAgaWYgKCRtaXNzaW5nIC1hbmQgJEFwcGx5KSB7CiAgICAgICAgICAgICMgTGVmdCB3aXRoIG5vIHN3aXRjaCwgdGhlIGNvbm5lY3Rpb24gaXMgdHVybmVkIG9mZiB0b28gKEVuYWJsZWRTdGF0ZSAzLCBhcyBEaXNjb25uZWN0LVZNTmV0d29ya0FkYXB0ZXIgbGVhdmVzIGl0KTogYW4KICAgICAgICAgICAgIyBlbmFibGVkIGNvbm5lY3Rpb24gdG8gbm8gc3dpdGNoIGlzIG9uZSBIeXBlci1WIHJlZnVzZXMgdG8gcmVnaXN0ZXIgb24gYSBob3N0IHRoYXQgaGFzIG5vIHN3aXRjaCBhdCBhbGwuCiAgICAgICAgICAgIGlmICgkU3dpdGNoSWQgLW5lICcnKSB7ICRhLnNldHRpbmcuSG9zdFJlc291cmNlID0gQChHZXQtVHhTd2l0Y2hSZWYgJFN3aXRjaElkKTsgJGEuc2V0dGluZy5FbmFibGVkU3RhdGUgPSBbdWludDE2XTIgfSBlbHNlIHsgJGEuc2V0dGluZy5Ib3N0UmVzb3VyY2UgPSBAKCk7ICRhLnNldHRpbmcuRW5hYmxlZFN0YXRlID0gW3VpbnQxNl0zIH0KICAgICAgICAgICAgU2V0LVR4UmVzb3VyY2UgJGEuc2V0dGluZwogICAgICAgIH0KICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgbmFtZSA9ICRhLm5hbWU7IHN3aXRjaElkID0gJGEuc3dpdGNoSWQ7IHN3aXRjaE1pc3NpbmcgPSAkbWlzc2luZyB9CiAgICB9CiAgICByZXR1cm4gQCgkcm93cykKfQojIEltcG9ydHMgYSBjb25maWd1cmF0aW9uIGZpbGUgYXMgYSBwbGFubmVkIFZNIChub3RoaW5nIGlzIHJlZ2lzdGVyZWQpLiAkTmV3SWQgYXNrcyBIeXBlci1WIGZvciBhIG5ldyBpZGVudGlmaWVyLiBSZXR1cm5zIHRoZSBwbGFubmVkCiMgc3lzdGVtLCBvciBzdG9wcyB3aXRoIHRoZSByZWZ1c2FsOyBhIHBsYW5uZWQgVk0gdGhhdCBIeXBlci1WIG1hZGUgYW5kIHRoaXMgY2Fubm90IG5hbWUgaXMgbmV2ZXIgbGVmdCB1bmtub3duOiB0aGUgY2FsbGVyIGpvdXJuYWxzIGZpcnN0LgpmdW5jdGlvbiBJbXBvcnQtVHhQbGFubmVkKFtzdHJpbmddJFZtY3gsIFtzdHJpbmddJFNuYXBzaG90cywgW2Jvb2xdJE5ld0lkKSB7CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBJbXBvcnRTeXN0ZW1EZWZpbml0aW9uIC1Bcmd1bWVudHMgQHsgU3lzdGVtRGVmaW5pdGlvbkZpbGUgPSAkVm1jeDsgU25hcHNob3RGb2xkZXIgPSAkU25hcHNob3RzOyBHZW5lcmF0ZU5ld1N5c3RlbUlkZW50aWZpZXIgPSAkTmV3SWQgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgJHcgPSBDb21wbGV0ZS1UeENhbGwgJHIgMTIwCiAgICBpZiAoJG51bGwgLW5lICR3KSB7CiAgICAgICAgJHdoeSA9IFtzdHJpbmddJHcudGV4dAogICAgICAgIGZvcmVhY2ggKCRpIGluIEAoJHcuaXRlbXMpKSB7CiAgICAgICAgICAgICRmaXJzdCA9IFtzdHJpbmddJGkubWVzc2FnZQogICAgICAgICAgICBpZiAoJGZpcnN0IC1uZSAnJykgeyAkd2h5ID0gJGZpcnN0OyBicmVhayB9CiAgICAgICAgfQogICAgICAgIGlmICgkd2h5IC1lcSAnJykgeyAkd2h5ID0gJ0h5cGVyLVYgY291bGQgbm90IHJlYWQgdGhhdCB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJHdoeQogICAgfQogICAgJHBsYW5uZWQgPSBHZXQtUHJvcCAkciAnSW1wb3J0ZWRTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRwbGFubmVkIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkcGxhbm5lZCAnTmFtZScpIC1lcSAnJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBkaWQgbm90IHNheSB3aGljaCBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpdCBtYWRlLicgfQogICAgJGZvdW5kID0gR2V0LVR4U3lzdGVtIChbc3RyaW5nXSRwbGFubmVkLk5hbWUpICdNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJGZvdW5kKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IHRoZXJlLicgfQogICAgcmV0dXJuICRmb3VuZAp9CiMgSHlwZXItVidzIG93biBjaGVjayBvZiBhIHBsYW5uZWQgVk06IHRoZSBwcm9ibGVtcyBpdCBsaXN0cywgYXMge2NvZGUsIG1lc3NhZ2UsIHNvdXJjZX07IG5vbmUgbWVhbnMgaXQgY2FuIGJlIHJlZ2lzdGVyZWQuCmZ1bmN0aW9uIFRlc3QtVHhQbGFubmVkKCRQbGFubmVkKSB7CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBWYWxpZGF0ZVBsYW5uZWRTeXN0ZW0gLUFyZ3VtZW50cyBAeyBQbGFubmVkU3lzdGVtID0gJFBsYW5uZWQgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgJHJ2ID0gW2ludF0kci5SZXR1cm5WYWx1ZQogICAgaWYgKCRydiAtZXEgMCkgeyByZXR1cm4gQCgpIH0KICAgIGlmICgkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9CiAgICAkdyA9IFdhaXQtVHhKb2IgKEdldC1UeEpvYklkICRyKSAxMjAKICAgIGlmICgtbm90ICR3LmRvbmUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgZGlkIG5vdCBmaW5pc2ggY2hlY2tpbmcgdGhlIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQogICAgaWYgKCR3LnN0YXRlIC1lcSA3KSB7IHJldHVybiBAKCkgfQogICAgJGl0ZW1zID0gQCgkdy5pdGVtcykKICAgIGlmICgkaXRlbXMuQ291bnQgLWVxIDApIHsgJGl0ZW1zID0gQChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IDA7IG1lc3NhZ2UgPSBbc3RyaW5nXSR3LnRleHQ7IHNvdXJjZSA9ICcnIH0pIH0KICAgIHJldHVybiAkaXRlbXMKfQojIFRoZSByZWZ1c2FscyBvZiBhbiBpbXBvcnQsIGluIG9uZSBwbGFjZSBzbyB0aGUgc2NyaXB0cyBhbmQgdGhlIHN0ZXBzIHNheSB0aGUgc2FtZSB3b3Jkcy4KZnVuY3Rpb24gR2V0LVR4QmFkRGlzaygkUm93cykgewogICAgZm9yZWFjaCAoJHJvdyBpbiBAKCRSb3dzKSkgewogICAgICAgIGlmIChAKCdtaXNzaW5nJywgJ291dHNpZGUnLCAnaW5fdXNlJywgJ25vdF9hX2Rpc2snLCAncGFzc3Rocm91Z2gnKSAtY29udGFpbnMgW3N0cmluZ10kcm93LnN0YXRlKSB7IHJldHVybiAkcm93IH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIFN0b3AtVHhEaXNrT3V0c2lkZSgkUm93KSB7CiAgICAkd2hhdCA9IFtzdHJpbmddJFJvdy5uYW1lCiAgICBpZiAoJHdoYXQgLWVxICcnKSB7ICR3aGF0ID0gJ2EgZGlzaycgfQogICAgU3RvcC1XaXRoICdpbXBvcnRfZGlza19vdXRzaWRlJyAoJ1RoZSBjb25maWd1cmF0aW9uIG5hbWVzIGEgZGlzayB0aGF0IGlzIG5vdCBpbiB0aGUgZm9sZGVyIHlvdSBjaG9zZSwgb3IgdGhhdCBhbm90aGVyIHZpcnR1YWwgbWFjaGluZSB1c2VzICgnICsgJHdoYXQgKyAnKS4gTm90aGluZyB3YXMgcmVnaXN0ZXJlZC4nKQp9CmZ1bmN0aW9uIFN0b3AtVHhJbmNvbXBhdGlibGUoW3N0cmluZ10kTWVzc2FnZSkgewogICAgaWYgKCRNZXNzYWdlIC1lcSAnJykgeyAkTWVzc2FnZSA9ICdIeXBlci1WIHJlcG9ydHMgYSBwcm9ibGVtIHdpdGggdGhlIGNvbmZpZ3VyYXRpb24uJyB9CiAgICBTdG9wLVdpdGggJ2ltcG9ydF9pbmNvbXBhdGlibGUnICRNZXNzYWdlCn0KZnVuY3Rpb24gU3RvcC1UeENoYW5nZWQgewogICAgU3RvcC1XaXRoICdpbXBvcnRfY2hhbmdlZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaW4gdGhhdCBmb2xkZXIgaXMgbm90IHRoZSBvbmUgdGhhdCB3YXMgY2hlY2tlZC4gQ2hlY2sgaXQgYWdhaW4uJwp9CiMgPT09PSBlbmQgb2YgdGhlIHNoYXJlZCBibG9jayA9PT09CiMgPT09PSBzaGFyZSBleHBvcnQgYW5kIGltcG9ydCB3aXRoIGNvcHkgKFczLTUpOiB0aGUgYmxvY2sgYmV0d2VlbiB0aGUgdHdvICI9PT09IiBsaW5lcyBpcyB0aGUgc2FtZSBpbiBzcmMvbGliLnR4dCBhbmQgaW4gc3JjL3N0ZXBzLnBzbTEsIGFuZCBhIHRlc3QgY29tcGFyZXMgdGhlbSA9PT09CiMgQSBzaGFyZSBpcyByZWFjaGVkIGFzIHRoaXMgY29tcHV0ZXIncyBvd24gYWNjb3VudC4gTm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4gQ2FsbCB0aGVzZSB3aXRoCiMgcG9zaXRpb25hbCBhcmd1bWVudHMgb25seS4gR2V0LVBhdGhSZWFzb24gYW5kIFJlbW92ZS1GaWxlU2FmZWx5IGFyZSBmb3IgbG9jYWwgZGlza3Mgb25seTsgYSBwYXRoIG9uIGEgc2hhcmUgaGFzIGl0cyBvd24gcnVsZXMgYmVsb3cuCiMgXFxzZXJ2ZXJcc2hhcmVcZm9sZGVyLi4uOiB7c2VydmVyLCBzaGFyZSwgc2VnbWVudHN9LCBvciAkbnVsbCB3aGVuIHRoZSB0ZXh0IGlzIG5vdCBzdWNoIGEgcGF0aC4KZnVuY3Rpb24gR2V0LVNoYXJlUGFydHMoW3N0cmluZ10kUGF0aCkgewogICAgJG0gPSBbcmVnZXhdOjpNYXRjaCgkUGF0aCwgJ15cXFxcKFtBLVphLXowLTldW0EtWmEtejAtOS5fLV0qKVxcKFteXFxdKykoKD86XFxbXlxcXSspKilcXD8kJykKICAgIGlmICgtbm90ICRtLlN1Y2Nlc3MpIHsgcmV0dXJuICRudWxsIH0KICAgICRzZWdtZW50cyA9IEAoJG0uR3JvdXBzWzNdLlZhbHVlLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc2VydmVyID0gJG0uR3JvdXBzWzFdLlZhbHVlOyBzaGFyZSA9ICRtLkdyb3Vwc1syXS5WYWx1ZTsgc2VnbWVudHMgPSAkc2VnbWVudHMgfQp9CiMgV2h5IG9uZSBuYW1lIG9mIGEgcGF0aCBjYW5ub3QgYmUgdXNlZCwgb3IgJycuCmZ1bmN0aW9uIEdldC1TaGFyZU5hbWVSZWFzb24oW3N0cmluZ10kTmFtZSkgewogICAgaWYgKCROYW1lIC1lcSAnJyAtb3IgJE5hbWUgLWVxICcuJyAtb3IgJE5hbWUgLWVxICcuLicgLW9yICROYW1lLkVuZHNXaXRoKCcuJykgLW9yICROYW1lLkVuZHNXaXRoKCcgJykpIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBwYXJ0IHRoYXQgaXMgbm90IGEgcGxhaW4gbmFtZS4nIH0KICAgIGlmICgkTmFtZS5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnLCAnOicsICcvJywgJ1wnKSkgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIGZvcmVhY2ggKCRjIGluICROYW1lLlRvQ2hhckFycmF5KCkpIHsgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRjKSkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfSB9CiAgICBpZiAoJE5hbWUgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgcmV0dXJuICcnCn0KIyBBIGZvbGRlciBvbiBhIHNoYXJlOiBhIHNlcnZlciBuYW1lLCBhIHNoYXJlIHRoYXQgaXMgbm90IGFuIGFkbWluaXN0cmF0aXZlIG9uZSwgYW5kIGF0IGxlYXN0IG9uZSBmb2xkZXIgdW5kZXIgaXQuCmZ1bmN0aW9uIEdldC1TaGFyZVBhdGhSZWFzb24oW3N0cmluZ10kUGF0aCwgW2Jvb2xdJEFsbG93U3RhZ2luZykgewogICAgaWYgKCRQYXRoLkxlbmd0aCAtZ3QgMjYwKSB7IHJldHVybiAnVGhlIHBhdGggaXMgdG9vIGxvbmcuJyB9CiAgICAkcGFydHMgPSBHZXQtU2hhcmVQYXJ0cyAkUGF0aAogICAgaWYgKCRudWxsIC1lcSAkcGFydHMpIHsgcmV0dXJuICdVc2UgYSBmb2xkZXIgb24gYSBzaGFyZSwgYXMgXFxzZXJ2ZXJcc2hhcmVcZm9sZGVyLicgfQogICAgaWYgKCRwYXJ0cy5zaGFyZSAtbWF0Y2ggJ14oW0EtWmEtel18QURNSU58SVBDfFBSSU5UfEZBWClcJCQnKSB7IHJldHVybiAnQW4gYWRtaW5pc3RyYXRpdmUgc2hhcmUgaXMgbm90IHVzZWQuJyB9CiAgICBpZiAoKEdldC1TaGFyZU5hbWVSZWFzb24gJHBhcnRzLnNoYXJlKSAtbmUgJycpIHsgcmV0dXJuICdUaGUgc2hhcmUgbmFtZSBpcyBub3QgdmFsaWQuJyB9CiAgICBpZiAoJHBhcnRzLnNlZ21lbnRzLkNvdW50IC1sdCAxKSB7IHJldHVybiAnQ2hvb3NlIGEgZm9sZGVyIGluc2lkZSB0aGUgc2hhcmUsIG5vdCB0aGUgc2hhcmUgaXRzZWxmLicgfQogICAgZm9yZWFjaCAoJHNlZyBpbiAkcGFydHMuc2VnbWVudHMpIHsKICAgICAgICAkd2h5ID0gR2V0LVNoYXJlTmFtZVJlYXNvbiAkc2VnCiAgICAgICAgaWYgKCR3aHkgLW5lICcnKSB7IHJldHVybiAkd2h5IH0KICAgICAgICBpZiAoLW5vdCAkQWxsb3dTdGFnaW5nIC1hbmQgJHNlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBXaGV0aGVyIGEgZm9sZGVyIG9mIGEgc2hhcmUgY2FuIGJlIHJlYWQ7IGEgc2hhcmUgdGhpcyBjb21wdXRlcidzIGFjY291bnQgbWF5IG5vdCBvcGVuIGFuc3dlcnMgYXMgb25lIHRoYXQgaXMgbm90IHRoZXJlLgpmdW5jdGlvbiBUZXN0LVNoYXJlRm9sZGVyKFtzdHJpbmddJFBhdGgpIHsKICAgIHRyeSB7IHJldHVybiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkUGF0aCAtUGF0aFR5cGUgQ29udGFpbmVyIC1FcnJvckFjdGlvbiBTdG9wKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KIyBXaGV0aGVyIHRoZSBzaGFyZSBhIHBhdGggaXMgb24gY2FuIGJlIHJlYWQsIHdoYXRldmVyIHRoZSBmb2xkZXJzIHVuZGVyIGl0LgpmdW5jdGlvbiBUZXN0LVNoYXJlUm9vdChbc3RyaW5nXSRQYXRoKSB7CiAgICAkcGFydHMgPSBHZXQtU2hhcmVQYXJ0cyAkUGF0aAogICAgcmV0dXJuIChUZXN0LVNoYXJlRm9sZGVyICgnXFwnICsgJHBhcnRzLnNlcnZlciArICdcJyArICRwYXJ0cy5zaGFyZSkpCn0KZnVuY3Rpb24gT3Blbi1TaGFyZUZvbGRlcihbc3RyaW5nXSRQYXRoKSB7CiAgICBpZiAoVGVzdC1TaGFyZUZvbGRlciAkUGF0aCkgeyByZXR1cm4gfQogICAgJHBhcnRzID0gR2V0LVNoYXJlUGFydHMgJFBhdGgKICAgIGlmIChUZXN0LVNoYXJlRm9sZGVyICgnXFwnICsgJHBhcnRzLnNlcnZlciArICdcJyArICRwYXJ0cy5zaGFyZSkpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGF0IGZvbGRlciBpcyBub3Qgb24gdGhlIHNoYXJlLiBDcmVhdGUgaXQgZmlyc3QsIG9yIGNoZWNrIHRoZSBuYW1lLicgfQogICAgU3RvcC1XaXRoICdzaGFyZV91bnJlYWNoYWJsZScgJ1RoZSBzaGFyZSBjb3VsZCBub3QgYmUgb3BlbmVkLiBUaGlzIGNvbXB1dGVyJydzIG93biBhY2NvdW50ICh0aGUgY29tcHV0ZXIgbmFtZSBmb2xsb3dlZCBieSAkKSBuZWVkcyByaWdodHMgb24gdGhlIHNoYXJlIGFuZCBvbiBpdHMgZm9sZGVyLCBhbmQgdGhlIGNvbXB1dGVyIHRoYXQgc2VydmVzIGl0IG11c3QgYWNjZXB0IGZpbGUgc2hhcmluZy4nCn0KIyBXaGF0IHRoZSBjb25uZWN0aW9uIHRvIHRoZSBzaGFyZSdzIHNlcnZlciBpcywgYXMgdGhpcyBjb21wdXRlcidzIG93biBTTUIgY2xpZW50IHJlcG9ydHMgaXQgYWZ0ZXIgdGhlIHNoYXJlIHdhcyBvcGVuZWQ6IGVuY3J5cHRlZCwgcGxhaW4gb3IKIyB1bmtub3duIChubyBjb25uZWN0aW9uIGlzIGxpc3RlZCwgc28gbm90aGluZyBjYW4gYmUgc2FpZCkuCmZ1bmN0aW9uIEdldC1TaGFyZUVuY3J5cHRpb24oW3N0cmluZ10kUGF0aCkgewogICAgJHBhcnRzID0gR2V0LVNoYXJlUGFydHMgJFBhdGgKICAgICRmb3VuZCA9IEAoKQogICAgdHJ5IHsgJGZvdW5kID0gQChHZXQtU21iQ29ubmVjdGlvbiAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLlNlcnZlck5hbWUpLkVxdWFscygkcGFydHMuc2VydmVyLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtYW5kIChbc3RyaW5nXSRfLlNoYXJlTmFtZSkuRXF1YWxzKCRwYXJ0cy5zaGFyZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkgfSBjYXRjaCB7IHJldHVybiAndW5rbm93bicgfQogICAgaWYgKCRmb3VuZC5Db3VudCAtZXEgMCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgIGZvcmVhY2ggKCRjIGluICRmb3VuZCkgeyBpZiAoJGMuRW5jcnlwdGVkIC1uZSAkdHJ1ZSkgeyByZXR1cm4gJ3BsYWluJyB9IH0KICAgIHJldHVybiAnZW5jcnlwdGVkJwp9CmZ1bmN0aW9uIEFzc2VydC1TaGFyZUVuY3J5cHRpb24oW3N0cmluZ10kUGF0aCwgW2Jvb2xdJFJlcXVpcmUpIHsKICAgIGlmICgtbm90ICRSZXF1aXJlKSB7IHJldHVybiB9CiAgICAkc3RhdGUgPSBHZXQtU2hhcmVFbmNyeXB0aW9uICRQYXRoCiAgICBpZiAoJHN0YXRlIC1lcSAnZW5jcnlwdGVkJykgeyByZXR1cm4gfQogICAgU3RvcC1XaXRoICdzaGFyZV91bmVuY3J5cHRlZCcgJ1RoaXMgb3JnYW5pemF0aW9uIGRvZXMgbm90IGFsbG93IHVuZW5jcnlwdGVkIEh5cGVyLVYgdHJhZmZpYywgYW5kIHRoZSBjb25uZWN0aW9uIHRvIHRoZSBzaGFyZSBpcyBub3QgZW5jcnlwdGVkLiBUdXJuIG9uIGVuY3J5cHRpb24gZm9yIHRoZSBzaGFyZSBvbiB0aGUgY29tcHV0ZXIgdGhhdCBzZXJ2ZXMgaXQsIHRoZW4gdHJ5IGFnYWluLicKfQpmdW5jdGlvbiBUZXN0LUxpbmtJdGVtKFtzdHJpbmddJFBhdGgpIHsKICAgIHRyeSB7IHJldHVybiAoKFtpbnRdW1N5c3RlbS5JTy5GaWxlXTo6R2V0QXR0cmlidXRlcygkUGF0aCkgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CiMgV2hldGhlciBhbnkgZm9sZGVyIG9mIGEgc2hhcmUgcGF0aCwgYmVsb3cgdGhlIHNoYXJlIGl0c2VsZiwgaXMgYSBsaW5rLiBUaGUgc2VydmVyIGZvbGxvd3MgYSBsaW5rLCBzbyBhIHBhdGggdGhyb3VnaCBvbmUgaXMgbm90IHdoYXQgaXQgc2F5cy4KZnVuY3Rpb24gVGVzdC1TaGFyZUxpbmtVbmRlcihbc3RyaW5nXSRQYXRoKSB7CiAgICAkcGFydHMgPSBHZXQtU2hhcmVQYXJ0cyAkUGF0aAogICAgaWYgKCRudWxsIC1lcSAkcGFydHMpIHsgcmV0dXJuICR0cnVlIH0KICAgICR3YWxrID0gJ1xcJyArICRwYXJ0cy5zZXJ2ZXIgKyAnXCcgKyAkcGFydHMuc2hhcmUKICAgIGZvcmVhY2ggKCRzZWcgaW4gJHBhcnRzLnNlZ21lbnRzKSB7CiAgICAgICAgJHdhbGsgPSAkd2FsayArICdcJyArICRzZWcKICAgICAgICBpZiAoVGVzdC1MaW5rSXRlbSAkd2FsaykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIGZpbGVzIGFuZCBmb2xkZXJzIHVuZGVyIGEgZm9sZGVyIG9mIGEgc2hhcmUsIG5ldmVyIGdvaW5nIGludG8gYSBsaW5rOiB7ZmlsZXMsIGZvbGRlcnMsIGxpbmtzfS4gQXQgbW9zdCA4IGxldmVscyBhbmQgMiwwMDAgZmlsZXMuCmZ1bmN0aW9uIEFkZC1TaGFyZVRyZWUoW3N0cmluZ10kRGlyLCAkQWNjLCBbaW50XSREZXB0aCkgewogICAgaWYgKCREZXB0aCAtZ3QgOCAtb3IgJEFjYy5maWxlcy5Db3VudCAtZ3QgMjAwMCkgeyAkQWNjLmxpbmtzLkFkZCgkRGlyKSB8IE91dC1OdWxsOyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGYgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkRGlyKSkgewogICAgICAgIGlmIChUZXN0LUxpbmtJdGVtICRmKSB7IFt2b2lkXSRBY2MubGlua3MuQWRkKCRmKSB9IGVsc2UgeyBbdm9pZF0kQWNjLmZpbGVzLkFkZCgkZikgfQogICAgfQogICAgZm9yZWFjaCAoJGQgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkRGlyKSkgewogICAgICAgIGlmIChUZXN0LUxpbmtJdGVtICRkKSB7IFt2b2lkXSRBY2MubGlua3MuQWRkKCRkKTsgY29udGludWUgfQogICAgICAgIFt2b2lkXSRBY2MuZm9sZGVycy5BZGQoJGQpCiAgICAgICAgQWRkLVNoYXJlVHJlZSAkZCAkQWNjICgkRGVwdGggKyAxKQogICAgfQp9CmZ1bmN0aW9uIEdldC1TaGFyZVRyZWUoW3N0cmluZ10kUm9vdCkgewogICAgJGFjYyA9IFtwc2N1c3RvbW9iamVjdF1AeyBmaWxlcyA9IChOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QpOyBmb2xkZXJzID0gKE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdCk7IGxpbmtzID0gKE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdCkgfQogICAgQWRkLVNoYXJlVHJlZSAkUm9vdCAkYWNjIDAKICAgIHJldHVybiAkYWNjCn0KIyBUaGUgb25seSBraW5kcyBvZiBmaWxlIGFuIGV4cG9ydCBob2xkcywgYW5kIHNvIHRoZSBvbmx5IG9uZXMgY29waWVkIG9yIGRlbGV0ZWQuCmZ1bmN0aW9uIFRlc3QtRXhwb3J0RmlsZUtpbmQoW3N0cmluZ10kUGF0aCkgewogICAgcmV0dXJuIChAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nLCAnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1jb250YWlucyBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJFBhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKSkKfQojIEEgZmlsZSBvZiBhIG1hbmlmZXN0LCByZWxhdGl2ZSB0byB0aGUgZXhwb3J0J3MgZm9sZGVyLgpmdW5jdGlvbiBHZXQtU2hhcmVSZWxhdGl2ZVJlYXNvbihbc3RyaW5nXSRSZWwpIHsKICAgIGlmICgkUmVsIC1lcSAnJyAtb3IgJFJlbC5MZW5ndGggLWd0IDIwMCAtb3IgJFJlbC5TdGFydHNXaXRoKCdcJykgLW9yICRSZWwuRW5kc1dpdGgoJ1wnKSkgeyByZXR1cm4gJ1RoZSBsaXN0IG9mIGZpbGVzIG5hbWVzIGEgZmlsZSB0aGF0IGNhbm5vdCBiZSB1c2VkLicgfQogICAgJHBhcnRzID0gJFJlbC5TcGxpdChbY2hhcltdXUAoJ1wnKSkKICAgIGlmICgkcGFydHMuQ291bnQgLWd0IDQpIHsgcmV0dXJuICdUaGUgbGlzdCBvZiBmaWxlcyBuYW1lcyBhIGZpbGUgdGhhdCBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGZvcmVhY2ggKCRzZWcgaW4gJHBhcnRzKSB7IGlmICgoR2V0LVNoYXJlTmFtZVJlYXNvbiAkc2VnKSAtbmUgJycgLW9yICRzZWcuU3RhcnRzV2l0aCgnLmVhc3lybW0tcGFydGlhbC0nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ1RoZSBsaXN0IG9mIGZpbGVzIG5hbWVzIGEgZmlsZSB0aGF0IGNhbm5vdCBiZSB1c2VkLicgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1FeHBvcnRGaWxlS2luZCAkUmVsKSkgeyByZXR1cm4gJ1RoZSBsaXN0IG9mIGZpbGVzIG5hbWVzIGEga2luZCBvZiBmaWxlIHRoYXQgYW4gZXhwb3J0IGRvZXMgbm90IGhvbGQuJyB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBTdG9wLVNoYXJlTWFuaWZlc3QoW3N0cmluZ10kV2h5KSB7CiAgICBTdG9wLVdpdGggJ3NoYXJlX21hbmlmZXN0X2ludmFsaWQnICgnVGhlIGxpc3Qgb2YgZmlsZXMgaW4gdGhhdCBmb2xkZXIgKGVhc3lybW0tZXhwb3J0Lmpzb24pIGlzIG5vdCB2YWxpZDogJyArICRXaHkgKyAnIE5vdGhpbmcgd2FzIGNvcGllZC4nKQp9CiMgVGhlIGxpc3Qgb2YgZmlsZXMgdGhhdCBhbiBleHBvcnQgdG8gYSBzaGFyZSB3cml0ZXMgYmVzaWRlIGl0c2VsZjoge3ZtSWQsIHZtTmFtZSwgZ2VuZXJhdGlvbiwgZmlsZXM6IFt7cGF0aCwgc2l6ZSwgc2hhMjU2fV0sIHRvdGFsQnl0ZXN9LgojIEl0IGlzIGRhdGEgZnJvbSBhIHNoYXJlLCBzbyBldmVyeSB2YWx1ZSBpcyBjaGVja2VkIGJlZm9yZSBhbnl0aGluZyBpcyBkb25lIHdpdGggaXQuCmZ1bmN0aW9uIFJlYWQtU2hhcmVNYW5pZmVzdChbc3RyaW5nXSRGb2xkZXIpIHsKICAgICRmaWxlID0gJEZvbGRlci5UcmltRW5kKCdcJykgKyAnXGVhc3lybW0tZXhwb3J0Lmpzb24nCiAgICAkdGhlcmUgPSAkZmFsc2UKICAgIHRyeSB7ICR0aGVyZSA9IFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbGUgLVBhdGhUeXBlIExlYWYgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICR0aGVyZSA9ICRmYWxzZSB9CiAgICBpZiAoLW5vdCAkdGhlcmUpIHsgU3RvcC1XaXRoICdpbXBvcnRfbm9fbWFuaWZlc3QnICdUaGF0IGZvbGRlciBoYXMgbm8gbGlzdCBvZiBmaWxlcyAoZWFzeXJtbS1leHBvcnQuanNvbikuIE9ubHkgYW4gZXhwb3J0IHRoYXQgRWFzeVJNTSBtYWRlIHRvIGEgc2hhcmUgY2FuIGJlIGNvcGllZCBmcm9tIGl0LiBDb3B5IHRoZSBmb2xkZXIgdG8gdGhpcyBjb21wdXRlciB5b3Vyc2VsZiwgdGhlbiBpbXBvcnQgaXQgZnJvbSB0aGVyZS4nIH0KICAgIGlmICgoVGVzdC1MaW5rSXRlbSAkZmlsZSkgLW9yIChbU3lzdGVtLklPLkZpbGVJbmZvXSRmaWxlKS5MZW5ndGggLWd0IDEwNDg1NzYpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICdpdCBpcyBhIGxpbmsgb3IgdG9vIGxhcmdlLicgfQogICAgJG0gPSAkbnVsbAogICAgdHJ5IHsgJG0gPSBDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZpbGUpKSB9IGNhdGNoIHsgJG0gPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRtIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkbSAndmVyc2lvbicpIC1uZSAnMScpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICdpdCBjYW5ub3QgYmUgcmVhZC4nIH0KICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10oR2V0LVByb3AgJG0gJ3ZtSWQnKSkKICAgICRuYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJG0gJ3ZtTmFtZScpCiAgICBpZiAoJGlkIC1lcSAnJyAtb3IgJG5hbWUgLWVxICcnIC1vciAkbmFtZS5MZW5ndGggLWd0IDEwMCAtb3IgKEdldC1TaGFyZU5hbWVSZWFzb24gJG5hbWUpIC1uZSAnJykgeyBTdG9wLVNoYXJlTWFuaWZlc3QgJ3RoZSB2aXJ0dWFsIG1hY2hpbmUnJ3MgSUQgb3IgbmFtZSBpcyBub3QgdmFsaWQuJyB9CiAgICAkZmlsZXMgPSBAKCkKICAgICRzZWVuID0gQHt9CiAgICAkdG90YWwgPSBbbG9uZ10wCiAgICAkY29uZmlncyA9IDAKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LVByb3AgJG0gJ2ZpbGVzJykpIHsKICAgICAgICAkcmVsID0gW3N0cmluZ10oR2V0LVByb3AgJGYgJ3BhdGgnKQogICAgICAgIGlmICgoR2V0LVNoYXJlUmVsYXRpdmVSZWFzb24gJHJlbCkgLW5lICcnKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAoR2V0LVNoYXJlUmVsYXRpdmVSZWFzb24gJHJlbCkgfQogICAgICAgIGlmICgkc2Vlbi5Db250YWluc0tleSgkcmVsLlRvTG93ZXJJbnZhcmlhbnQoKSkpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICdpdCBuYW1lcyBhIGZpbGUgdHdpY2UuJyB9CiAgICAgICAgJHNlZW5bJHJlbC5Ub0xvd2VySW52YXJpYW50KCldID0gJHRydWUKICAgICAgICAkc2l6ZSA9IFtsb25nXS0xCiAgICAgICAgdHJ5IHsgJHNpemUgPSBbbG9uZ10oR2V0LVByb3AgJGYgJ3NpemUnKSB9IGNhdGNoIHsgJHNpemUgPSAtMSB9CiAgICAgICAgJGhhc2ggPSAoW3N0cmluZ10oR2V0LVByb3AgJGYgJ3NoYTI1NicpKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJHNpemUgLWx0IDAgLW9yICRoYXNoIC1ub3RtYXRjaCAnXlswLTlhLWZdezY0fSQnKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnYSBmaWxlIGhhcyBubyBzaXplIG9yIGNoZWNrc3VtLicgfQogICAgICAgICR0b3RhbCArPSAkc2l6ZQogICAgICAgIGlmICgkcmVsIC1tYXRjaCAnXlZpcnR1YWwgTWFjaGluZXNcXFteXFxdK1wudm1jeCQnKSB7ICRjb25maWdzKysgfQogICAgICAgICRmaWxlcyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9ICRyZWw7IHNpemUgPSAkc2l6ZTsgc2hhMjU2ID0gJGhhc2ggfQogICAgfQogICAgaWYgKCRmaWxlcy5Db3VudCAtbHQgMSAtb3IgJGZpbGVzLkNvdW50IC1ndCA1MDAgLW9yICRjb25maWdzIC1uZSAxKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnaXQgZG9lcyBub3QgaG9sZCBleGFjdGx5IG9uZSB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICAkZ2VuID0gMAogICAgdHJ5IHsgJGdlbiA9IFtpbnRdKEdldC1Qcm9wICRtICdnZW5lcmF0aW9uJykgfSBjYXRjaCB7ICRnZW4gPSAwIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdm1JZCA9ICRpZDsgdm1OYW1lID0gJG5hbWU7IGdlbmVyYXRpb24gPSAkZ2VuOyBmaWxlcyA9IEAoJGZpbGVzKTsgdG90YWxCeXRlcyA9ICR0b3RhbCB9Cn0KIyBUaGUgZmlsZXMgb2YgYSBtYW5pZmVzdCB0aGF0IGFyZSBub3QgdGhlcmUsIG9yIG5vdCBvZiB0aGUgc2l6ZSB0aGUgbWFuaWZlc3Qgc2F5czogdGhlaXIgcmVsYXRpdmUgcGF0aHMuCmZ1bmN0aW9uIEdldC1TaGFyZU1pc3NpbmcoW3N0cmluZ10kRm9sZGVyLCAkRmlsZXMpIHsKICAgICRiYWQgPSBAKCkKICAgIGZvcmVhY2ggKCRmIGluIEAoJEZpbGVzKSkgewogICAgICAgICRwMSA9ICRGb2xkZXIuVHJpbUVuZCgnXCcpICsgJ1wnICsgW3N0cmluZ10kZi5wYXRoCiAgICAgICAgJGl0ZW0gPSAkbnVsbAogICAgICAgIHRyeSB7ICRpdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRwMSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRpdGVtID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGl0ZW0gLW9yICRpdGVtLlBTSXNDb250YWluZXIgLW9yIFtsb25nXSRpdGVtLkxlbmd0aCAtbmUgW2xvbmddJGYuc2l6ZSkgeyAkYmFkICs9IFtzdHJpbmddJGYucGF0aCB9CiAgICB9CiAgICByZXR1cm4gLCgkYmFkKQp9CiMgVGhlIG9ubHkgdHdvIHBsYWNlcyB0aGlzIGZlYXR1cmUgZGVsZXRlczogYSBmaWxlIHN0cmljdGx5IGluc2lkZSB0aGUgb3BlcmF0aW9uJ3Mgb3duIGZvbGRlciAobmV2ZXIgdGhyb3VnaCBhIGxpbmspLCBhbmQgYSBmb2xkZXIgdGhhdCBpcwojIGVtcHR5LiBSb2xsIGJhY2sgb2YgYW4gZXhwb3J0IHRvIGEgc2hhcmUgYW5kIG9mIGFuIGltcG9ydCB3aXRoIGNvcHksIGFuZCBub3RoaW5nIGVsc2UsIGNhbGwgdGhlbS4KZnVuY3Rpb24gUmVtb3ZlLVR4T3duZWRGaWxlKFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJEZvbGRlcikgewogICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkUGF0aCkKICAgIGlmICgtbm90ICRmdWxsLlN0YXJ0c1dpdGgoJEZvbGRlci5UcmltRW5kKCdcJykgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnQSBmaWxlIGlzIG5vdCBpbnNpZGUgdGhlIG9wZXJhdGlvbicncyBvd24gZm9sZGVyLCBzbyBpdCB3YXMgbm90IGRlbGV0ZWQuJyB9CiAgICBpZiAoVGVzdC1MaW5rSXRlbSAkZnVsbCkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBvZiB0aGUgb3BlcmF0aW9uJydzIG93biBmb2xkZXIgaXMgYSBsaW5rLCBzbyBpdCB3YXMgbm90IGRlbGV0ZWQuJyB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZ1bGwpCn0KZnVuY3Rpb24gUmVtb3ZlLVR4RW1wdHlGb2xkZXIoW3N0cmluZ10kRm9sZGVyKSB7CiAgICBpZiAoKFRlc3QtTGlua0l0ZW0gJEZvbGRlcikgLW9yIC1ub3QgKFRlc3QtU2hhcmVGb2xkZXIgJEZvbGRlcikpIHsgcmV0dXJuIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRGb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CmZ1bmN0aW9uIFN0b3AtSW1wb3J0SGFzaE1pc21hdGNoKFtzdHJpbmddJFRleHQpIHsgU3RvcC1XaXRoICdpbXBvcnRfaGFzaF9taXNtYXRjaCcgJFRleHQgfQpmdW5jdGlvbiBTdG9wLVZoZEludmFsaWQoW3N0cmluZ10kVGV4dCkgeyBTdG9wLVdpdGggJ3ZoZF9pbnZhbGlkJyAkVGV4dCB9CiMgR2V0LVNoYXJlTmFtZVJlZnVzYWwgYW5kIEdldC1TaGFyZU1pc3NpbmdSZWZ1c2FsOiByZWZ1c2FsIHRleHRzIHRoYXQgbmFtZSBhIHZhbHVlIGZyb20gdGhlIHJlcXVlc3Qgb3IgdGhlIHNoYXJlLiBUaGV5IGFyZQojIGJ1aWx0IGhlcmUsIG5vdCBpbiBhIGNhdGFsb2d1ZSBzY3JpcHQsIHdoZXJlIHRoZSBBU1QgY2hlY2sncyBzdHJpbmctYnVpbGQgcnVsZSBhbGxvd3Mgbm8gIisiIG9uIGEgcGFyYW1ldGVyJ3MgdmFsdWUuCmZ1bmN0aW9uIEdldC1TaGFyZU5hbWVSZWZ1c2FsKFtzdHJpbmddJFdoeSkgewogICAgcmV0dXJuICdUaGUgdmlydHVhbCBtYWNoaW5lJydzIG5hbWUgY2Fubm90IGJlIHVzZWQgYXMgYSBmb2xkZXIgbmFtZSBvbiBhIHNoYXJlLiAnICsgJFdoeQp9CgpmdW5jdGlvbiBHZXQtU2hhcmVNaXNzaW5nUmVmdXNhbChbc3RyaW5nXSRGaWxlKSB7CiAgICByZXR1cm4gJ0EgZmlsZSBvZiB0aGUgZXhwb3J0IGlzIG1pc3Npbmcgb3Igbm90IHRoZSBzaXplIHRoZSBsaXN0IHNheXM6ICcgKyAkRmlsZSArICcuJwp9CgojID09PT0gZW5kIG9mIHRoZSBzaGFyZSBibG9jayA9PT09CiMgPT09PSBpbWFnZSBkb3dubG9hZHMgKFdQLUkpOiB0aGUgYmxvY2sgYmV0d2VlbiB0aGUgdHdvICI9PT09IiBsaW5lcyBpcyB0aGUgc2FtZSBpbiBzcmMvbGliLnR4dCBhbmQgaW4gc3JjL3N0ZXBzLnBzbTEsIGFuZCBhIHRlc3QgY29tcGFyZXMgdGhlbSA9PT09CiMgVGhlIHJ1bGVzIG9mIGFuIGFkZHJlc3MgYSBkb3dubG9hZCBtYXkgY29tZSBmcm9tLCB0aGUgbmFtZXMgb2YgdGhlIHBhcnRpYWwgZmlsZXMsIGFuZCB0aGUgcmVjb3JkcyBvZiB0aGUgaW1hZ2VzIEVhc3lSTU0gZmV0Y2hlZC4gVGhlIHN0ZXBzIGZpbGUgcnVucyBpbgojIHRoZSBydW5uZXIsIHdoZXJlIHRoZXJlIGlzIG5vICRwLCBzbyBub3RoaW5nIGhlcmUgcmVhZHMgYSBwYXJhbWV0ZXI6IGV2ZXJ5IHZhbHVlIGNvbWVzIGluIGFzIGFuIGFyZ3VtZW50LiBDYWxsIHRoZXNlIHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHMgb25seS4KZnVuY3Rpb24gR2V0LUlzb0xpbWl0cyB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IG1heEJ5dGVzID0gW2xvbmddMTcxNzk4NjkxODQ7IG1heFJlZGlyZWN0cyA9IDM7IG1heFVybCA9IDIwNDggfQp9CiMgVGhlIHR3byByZWZ1c2FscyBvbmx5IHRoZSBzdGVwcyBvZiBhIGRvd25sb2FkIHByaW50OiBhIGZpbGUgdGhhdCBpcyBub3QgdGhlIG9uZSBhc2tlZCBmb3IsIGFuZCBhIGpvYiB0aGF0IGNhbm5vdCBiZSBmb3VuZCBvciBoYXMgbm90IGZpbmlzaGVkLiBFYWNoIGlzIG9uZQojIGNvZGUgd2l0aCBvbmUgdGV4dCBpbiB0aGUgY29uc29sZSdzIHRhYmxlIChhIGZ1bmN0aW9uLCBzbyBhIGNvZGUgaXMgd3JpdHRlbiBkb3duIG9uY2UsIHdoZXJlIHRoZSBjaGVja3Mgb2YgdGhlIHNjcmlwdHMgY2FuIHJlYWQgaXQpLgpmdW5jdGlvbiBTdG9wLUlzb0hhc2hNaXNtYXRjaChbc3RyaW5nXSRUZXh0KSB7IFN0b3AtV2l0aCAnaXNvX2hhc2hfbWlzbWF0Y2gnICRUZXh0IH0KZnVuY3Rpb24gU3RvcC1Jc29Kb2JVbmtub3duKFtzdHJpbmddJFRleHQpIHsgU3RvcC1XaXRoICdqb2JfdW5rbm93bicgJFRleHQgfQojIFdoeSBhbiBJUHY0IGFkZHJlc3MgKGl0cyBmb3VyIGJ5dGVzKSBpcyBub3QgYSBwbGFjZSBhIGRvd25sb2FkIG1heSBjb21lIGZyb20sIG9yICcnIGZvciBhIHB1YmxpYyBvbmUuCmZ1bmN0aW9uIEdldC1Jc29WNFJlYXNvbihbYnl0ZVtdXSRCeXRlcykgewogICAgJGEgPSBbaW50XSRCeXRlc1swXQogICAgJGIgPSBbaW50XSRCeXRlc1sxXQogICAgJGMgPSBbaW50XSRCeXRlc1syXQogICAgaWYgKCRhIC1lcSAwIC1vciAkYSAtZXEgMTAgLW9yICRhIC1lcSAxMjcgLW9yICRhIC1nZSAyMjQpIHsgcmV0dXJuICdhIHByaXZhdGUsIGxvb3BiYWNrLCBtdWx0aWNhc3Qgb3IgcmVzZXJ2ZWQgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxMDAgLWFuZCAkYiAtZ2UgNjQgLWFuZCAkYiAtbGUgMTI3KSB7IHJldHVybiAnYSBjYXJyaWVyLWdyYWRlIE5BVCBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE2OSAtYW5kICRiIC1lcSAyNTQpIHsgcmV0dXJuICdhIGxpbmstbG9jYWwgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxNzIgLWFuZCAkYiAtZ2UgMTYgLWFuZCAkYiAtbGUgMzEpIHsgcmV0dXJuICdhIHByaXZhdGUgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxOTIgLWFuZCAkYiAtZXEgMTY4KSB7IHJldHVybiAnYSBwcml2YXRlIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTkyIC1hbmQgJGIgLWVxIDAgLWFuZCAoJGMgLWVxIDAgLW9yICRjIC1lcSAyKSkgeyByZXR1cm4gJ2EgcmVzZXJ2ZWQgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxOTIgLWFuZCAkYiAtZXEgODggLWFuZCAkYyAtZXEgOTkpIHsgcmV0dXJuICdhIHJlc2VydmVkIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTk4IC1hbmQgKCRiIC1lcSAxOCAtb3IgJGIgLWVxIDE5KSkgeyByZXR1cm4gJ2EgYmVuY2htYXJraW5nIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTk4IC1hbmQgJGIgLWVxIDUxIC1hbmQgJGMgLWVxIDEwMCkgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDIwMyAtYW5kICRiIC1lcSAwIC1hbmQgJGMgLWVxIDExMykgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICByZXR1cm4gJycKfQojIFdoeSBhbiBhZGRyZXNzIGlzIG5vdCBhIHBsYWNlIGEgZG93bmxvYWQgbWF5IGNvbWUgZnJvbSAodGhlIFNTUkYgZ3VhcmQpLCBvciAnJy4gT25seSBhIGdsb2JhbCB1bmljYXN0IGFkZHJlc3MgcGFzc2VzOiBhIG5hbWUgdGhhdCByZXNvbHZlcyB0byB0aGUKIyBjb21wdXRlciBpdHNlbGYsIHRvIGEgcHJpdmF0ZSBuZXR3b3JrLCB0byBhIGxpbmstbG9jYWwsIGNhcnJpZXItZ3JhZGUgTkFULCBkb2N1bWVudGF0aW9uLCBtdWx0aWNhc3Qgb3IgcmVzZXJ2ZWQgcmFuZ2UsIG9yIHRvIGEgdHVubmVsbGluZyBvcgojIHRyYW5zbGF0aW9uIHJhbmdlIGlzIHJlZnVzZWQsIHNvIGEgZG93bmxvYWQgY2FuIG5ldmVyIGJlIG1hZGUgdG8gcmVhZCBzb21ldGhpbmcgaW5zaWRlIHRoZSBuZXR3b3JrLgpmdW5jdGlvbiBHZXQtSXNvQWRkcmVzc1JlYXNvbihbU3lzdGVtLk5ldC5JUEFkZHJlc3NdJElwKSB7CiAgICAkYnl0ZXMgPSAkSXAuR2V0QWRkcmVzc0J5dGVzKCkKICAgIGlmICgkSXAuQWRkcmVzc0ZhbWlseSAtZXEgW1N5c3RlbS5OZXQuU29ja2V0cy5BZGRyZXNzRmFtaWx5XTo6SW50ZXJOZXR3b3JrKSB7IHJldHVybiAoR2V0LUlzb1Y0UmVhc29uICRieXRlcykgfQogICAgaWYgKCRJcC5BZGRyZXNzRmFtaWx5IC1uZSBbU3lzdGVtLk5ldC5Tb2NrZXRzLkFkZHJlc3NGYW1pbHldOjpJbnRlck5ldHdvcmtWNikgeyByZXR1cm4gJ2FuIGFkZHJlc3Mgb2YgYSBraW5kIHRoYXQgaXMgbm90IGFsbG93ZWQnIH0KICAgICRtYXBwZWQgPSAkdHJ1ZQogICAgZm9yICgkaSA9IDA7ICRpIC1sdCAxMDsgJGkrKykgeyBpZiAoJGJ5dGVzWyRpXSAtbmUgMCkgeyAkbWFwcGVkID0gJGZhbHNlIH0gfQogICAgaWYgKCRtYXBwZWQgLWFuZCAkYnl0ZXNbMTBdIC1lcSAyNTUgLWFuZCAkYnl0ZXNbMTFdIC1lcSAyNTUpIHsgcmV0dXJuIChHZXQtSXNvVjRSZWFzb24gKFtieXRlW11dQCgkYnl0ZXNbMTJdLCAkYnl0ZXNbMTNdLCAkYnl0ZXNbMTRdLCAkYnl0ZXNbMTVdKSkpIH0KICAgIGlmICgoJGJ5dGVzWzBdIC1iYW5kIDIyNCkgLW5lIDMyKSB7IHJldHVybiAnYW4gYWRkcmVzcyB0aGF0IGlzIG5vdCBhIGdsb2JhbCBpbnRlcm5ldCBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSAzMiAtYW5kICRieXRlc1sxXSAtZXEgMSAtYW5kICRieXRlc1syXSAtZXEgMCAtYW5kICRieXRlc1szXSAtZXEgMCkgeyByZXR1cm4gJ2EgdHVubmVsbGluZyBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSAzMiAtYW5kICRieXRlc1sxXSAtZXEgMSAtYW5kICRieXRlc1syXSAtZXEgMTMgLWFuZCAkYnl0ZXNbM10gLWVxIDE4NCkgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSAzMiAtYW5kICRieXRlc1sxXSAtZXEgMikgeyByZXR1cm4gJ2EgdHVubmVsbGluZyBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSA2MyAtYW5kICRieXRlc1sxXSAtZXEgMjU1IC1hbmQgKCRieXRlc1syXSAtYmFuZCAyNDApIC1lcSAwKSB7IHJldHVybiAnYSBkb2N1bWVudGF0aW9uIGFkZHJlc3MnIH0KICAgIHJldHVybiAnJwp9CiMgV2h5IGEgdGV4dCBpcyBub3QgYW4gYWRkcmVzcyBhIGRvd25sb2FkIG1heSB1c2UsIGZyb20gdGhlIHRleHQgYWxvbmU6IGh0dHBzIG9ubHksIG5vIHVzZXIgbmFtZSBvciBwYXNzd29yZCwgcG9ydCA0NDMgb25seSwgYSBuYW1lIGluIEROUyBhbmQgbm90IGEKIyBudW1iZXIsIG5vIG5hbWUgdGhhdCBpcyBvbmx5IHZhbGlkIGluc2lkZSBhIG5ldHdvcmsuICcnIHdoZW4gaXQgcGFzc2VzICh0aGUgbmFtZSBpcyByZXNvbHZlZCBhcGFydCwgYnkgR2V0LUlzb0hvc3RSZWFzb24pLgpmdW5jdGlvbiBHZXQtSXNvVXJsUmVhc29uKFtzdHJpbmddJFVybCkgewogICAgJGxpbSA9IEdldC1Jc29MaW1pdHMKICAgIGlmICgkVXJsLkxlbmd0aCAtZ3QgJGxpbS5tYXhVcmwpIHsgcmV0dXJuICdUaGUgYWRkcmVzcyBpcyB0b28gbG9uZy4nIH0KICAgICR1ID0gJG51bGwKICAgIGlmICgtbm90IFtVcmldOjpUcnlDcmVhdGUoJFVybCwgW1VyaUtpbmRdOjpBYnNvbHV0ZSwgW3JlZl0kdSkpIHsgcmV0dXJuICdUaGlzIGlzIG5vdCBhbiBhZGRyZXNzLicgfQogICAgaWYgKCR1LlNjaGVtZSAtbmUgJ2h0dHBzJykgeyByZXR1cm4gJ09ubHkgaHR0cHMgYWRkcmVzc2VzIGFyZSBhbGxvd2VkLicgfQogICAgaWYgKCR1LlVzZXJJbmZvIC1uZSAnJykgeyByZXR1cm4gJ1RoZSBhZGRyZXNzIG11c3Qgbm90IGNhcnJ5IGEgdXNlciBuYW1lIG9yIGEgcGFzc3dvcmQuJyB9CiAgICBpZiAoJHUuUG9ydCAtbmUgNDQzKSB7IHJldHVybiAnT25seSB0aGUgc3RhbmRhcmQgaHR0cHMgcG9ydCAoNDQzKSBpcyBhbGxvd2VkLicgfQogICAgaWYgKCR1Lkhvc3ROYW1lVHlwZSAtbmUgW1N5c3RlbS5VcmlIb3N0TmFtZVR5cGVdOjpEbnMpIHsgcmV0dXJuICdHaXZlIHRoZSBhZGRyZXNzIHdpdGggYSBuYW1lLCBub3QgYSBudW1iZXIuJyB9CiAgICAkbmFtZSA9ICR1Lklkbkhvc3QuVG9Mb3dlckludmFyaWFudCgpLlRyaW1FbmQoJy4nKQogICAgaWYgKCRuYW1lIC1ub3RtYXRjaCAnXlthLXowLTldKFthLXowLTktXSpbYS16MC05XSk/KFwuW2EtejAtOV0oW2EtejAtOS1dKlthLXowLTldKT8pKyQnKSB7IHJldHVybiAnVGhlIGFkZHJlc3MgbXVzdCBuYW1lIGEgaG9zdCBvbiB0aGUgaW50ZXJuZXQuJyB9CiAgICBpZiAoJG5hbWUgLW1hdGNoICdcLihbMC05XSt8MHhbMC05YS1mXSopJCcpIHsgcmV0dXJuICdHaXZlIHRoZSBhZGRyZXNzIHdpdGggYSBuYW1lLCBub3QgYSBudW1iZXIuJyB9CiAgICBmb3JlYWNoICgkc3VmZml4IGluIEAoJy5sb2NhbGhvc3QnLCAnLmxvY2FsJywgJy5sb2NhbGRvbWFpbicsICcuaW50ZXJuYWwnLCAnLmludHJhbmV0JywgJy5sYW4nLCAnLmhvbWUnLCAnLmNvcnAnLCAnLnByaXZhdGUnLCAnLmhvbWUuYXJwYScsICcudGVzdCcsICcuaW52YWxpZCcsICcuZXhhbXBsZScpKSB7CiAgICAgICAgaWYgKCRuYW1lLkVuZHNXaXRoKCRzdWZmaXgsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICdUaGUgYWRkcmVzcyBuYW1lcyBhIGhvc3QgaW5zaWRlIGEgbmV0d29yaywgbm90IG9uIHRoZSBpbnRlcm5ldC4nIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgV2h5IGEgaG9zdCBuYW1lIGlzIG5vdCBvbmUgYSBkb3dubG9hZCBtYXkgY29tZSBmcm9tOiBpdCBtdXN0IHJlc29sdmUsIGFuZCBldmVyeSBhZGRyZXNzIGl0IHJlc29sdmVzIHRvIG11c3QgcGFzcyBHZXQtSXNvQWRkcmVzc1JlYXNvbi4gJycgd2hlbiBpdCBkb2VzLgpmdW5jdGlvbiBHZXQtSXNvSG9zdFJlYXNvbihbc3RyaW5nXSRIb3N0TmFtZSkgewogICAgJGZvdW5kID0gQCgpCiAgICB0cnkgeyAkZm91bmQgPSBAKFtTeXN0ZW0uTmV0LkRuc106OkdldEhvc3RBZGRyZXNzZXMoJEhvc3ROYW1lKSkgfSBjYXRjaCB7IHJldHVybiAnVGhlIG5hbWUgb2YgdGhlIGhvc3QgZG9lcyBub3QgcmVzb2x2ZS4nIH0KICAgIGlmICgkZm91bmQuQ291bnQgLWVxIDApIHsgcmV0dXJuICdUaGUgbmFtZSBvZiB0aGUgaG9zdCBkb2VzIG5vdCByZXNvbHZlLicgfQogICAgZm9yZWFjaCAoJGlwIGluICRmb3VuZCkgewogICAgICAgICR3aHkgPSBHZXQtSXNvQWRkcmVzc1JlYXNvbiAkaXAKICAgICAgICBpZiAoJHdoeSAtbmUgJycpIHsgcmV0dXJuICgnVGhlIG5hbWUgb2YgdGhlIGhvc3QgcmVzb2x2ZXMgdG8gJyArICR3aHkgKyAnLicpIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgQm90aDogdGhlIHRleHQsIHRoZW4gdGhlIG5hbWUuCmZ1bmN0aW9uIEdldC1Jc29UYXJnZXRSZWFzb24oW3N0cmluZ10kVXJsKSB7CiAgICAkd2h5ID0gR2V0LUlzb1VybFJlYXNvbiAkVXJsCiAgICBpZiAoJHdoeSAtbmUgJycpIHsgcmV0dXJuICR3aHkgfQogICAgcmV0dXJuIChHZXQtSXNvSG9zdFJlYXNvbiAoW1VyaV0kVXJsKS5JZG5Ib3N0KQp9CiMgV2h5IGEgZmlsZSBuYW1lIG1heSBub3QgYmUgdGhlIG5hbWUgb2YgYSBkb3dubG9hZGVkIGltYWdlLCBvciAnJy4KZnVuY3Rpb24gR2V0LUlzb05hbWVSZWFzb24oW3N0cmluZ10kTmFtZSkgewogICAgaWYgKCROYW1lIC1ub3RtYXRjaCAnXltBLVphLXowLTldW0EtWmEtejAtOSAuXygpKy1dezAsOTV9XC5pc28kJykgeyByZXR1cm4gJ1VzZSBhIHBsYWluIGZpbGUgbmFtZSBlbmRpbmcgaW4gLmlzby4nIH0KICAgIGlmICgkTmFtZS5FbmRzV2l0aCgnLnBhcnQuaXNvJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdBIG5hbWUgZW5kaW5nIGluIC5wYXJ0LmlzbyBpcyB0aGUgbmFtZSBvZiBhIGRvd25sb2FkIHRoYXQgaXMgbm90IGZpbmlzaGVkLicgfQogICAgaWYgKCROYW1lLkNvbnRhaW5zKCcuLicpIC1vciAkTmFtZS5UcmltRW5kKCkuTGVuZ3RoIC1uZSAkTmFtZS5MZW5ndGgpIHsgcmV0dXJuICdUaGUgbmFtZSBtdXN0IG5vdCBjb250YWluIC4uIG9yIGVuZCB3aXRoIGEgc3BhY2UuJyB9CiAgICByZXR1cm4gJycKfQojIFdoZXJlIGEgZG93bmxvYWQgaXMgd3JpdHRlbiB1bnRpbCBpdCBpcyBjaGVja2VkOiBhIHN0YWdpbmcgZm9sZGVyIG9mIGl0cyBvd24gYmVzaWRlIHRoZSBmaW5hbCBmaWxlIChldmVyeSBvdGhlciBhY3Rpb24gcmVmdXNlcyBzdWNoIGEgZm9sZGVyKSwgYW5kIGluIGl0CiMgdGhlIG5hbWUgd2l0aCAucGFydCBiZWZvcmUgLmlzby4gVGhlIGZpbmFsIG5hbWUgaXMgb25seSBldmVyIG1hZGUgYnkgYSByZW5hbWUgb2YgdGhpcyBmaWxlLgpmdW5jdGlvbiBHZXQtSXNvU3RhZ2UoW3N0cmluZ10kRmluYWxQYXRoLCBbc3RyaW5nXSRPcElkKSB7CiAgICByZXR1cm4gKEpvaW4tUGF0aCAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkRmluYWxQYXRoKSkgKCcuZWFzeXJtbS1wYXJ0aWFsLScgKyAkT3BJZC5TdWJzdHJpbmcoMCwgOCkpKQp9CmZ1bmN0aW9uIEdldC1Jc29QYXJ0UGF0aChbc3RyaW5nXSRGaW5hbFBhdGgsIFtzdHJpbmddJE9wSWQpIHsKICAgIHJldHVybiAoSm9pbi1QYXRoIChHZXQtSXNvU3RhZ2UgJEZpbmFsUGF0aCAkT3BJZCkgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkRmluYWxQYXRoKSArICcucGFydC5pc28nKSkKfQojIFRoZSByZWNvcmQgb2YgYSBjaGVja2VkIGltYWdlOiBrZXB0IGluIHRoZSBqb3VybmFsIGtleSB1bmRlciBJc29cPGZpcnN0IDI0IGhleCBvZiB0aGUgU0hBLTI1NiBvZiB0aGUgbG93ZXItY2FzZSBwYXRoPiwgYW5kIHVzZWQgb25seSB3aGlsZSB0aGUgZmlsZSBzdGlsbCBoYXMgdGhlCiMgc2l6ZSBhbmQgdGltZSBpdCBoYWQgd2hlbiBpdCB3YXMgY2hlY2tlZC4KZnVuY3Rpb24gR2V0LUlzb1JlY29yZEtleShbc3RyaW5nXSRQYXRoKSB7CiAgICAkc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgICRoZXggPSAnJwogICAgdHJ5IHsgJGhleCA9IFtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZygkc2hhLkNvbXB1dGVIYXNoKFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVURjguR2V0Qnl0ZXMoJFBhdGguVG9Mb3dlckludmFyaWFudCgpKSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpIH0gZmluYWxseSB7ICRzaGEuRGlzcG9zZSgpIH0KICAgIHJldHVybiAoJ0lzb1wnICsgJGhleC5TdWJzdHJpbmcoMCwgMjQpKQp9CmZ1bmN0aW9uIFJlYWQtSXNvUmVjb3JkKFtzdHJpbmddJFBhdGgpIHsKICAgIGlmICgtbm90IChUZXN0LU9wU3ViS2V5IChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSkpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoUmVhZC1PcEpzb24gKEdldC1Jc29SZWNvcmRLZXkgJFBhdGgpICdyZWNvcmQnKQp9CmZ1bmN0aW9uIFdyaXRlLUlzb1JlY29yZChbc3RyaW5nXSRQYXRoLCAkUmVjb3JkKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBOZXctT3BTdWJLZXkgKEdldC1Jc29SZWNvcmRLZXkgJFBhdGgpCiAgICAgICAgU2V0LU9wVmFsdWUgKEdldC1Jc29SZWNvcmRLZXkgJFBhdGgpICdyZWNvcmQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJFJlY29yZCAtQ29tcHJlc3MgLURlcHRoIDQpCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KZnVuY3Rpb24gUmVtb3ZlLUlzb1JlY29yZChbc3RyaW5nXSRQYXRoKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsgUmVtb3ZlLU9wU3ViS2V5IChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyA9PT09IGVuZCBvZiB0aGUgaW1hZ2UgYmxvY2sgPT09PQoKIyAtLS0tIGhlbHBlcnMgb2YgdGhlIHN0ZXBzIC0tLS0KZnVuY3Rpb24gR2V0LVR4T3V0cHV0VmFsdWUoJEUsIFtzdHJpbmddJEtpbmQpIHsKICAgICR2YWx1ZSA9ICcnCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQgLWFuZCBbc3RyaW5nXSRvLnN0YXRlIC1uZSAnZ29uZScpIHsgJHZhbHVlID0gW3N0cmluZ10kby52YWx1ZSB9CiAgICB9CiAgICByZXR1cm4gJHZhbHVlCn0KZnVuY3Rpb24gU2V0LVR4T3V0cHV0c0dvbmUoJEUsIFtzdHJpbmddJEtpbmQpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAkS2luZCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJyB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LVR4UGFyYW0oJEUsIFtzdHJpbmddJE5hbWUpIHsKICAgIHJldHVybiBbc3RyaW5nXShHZXQtUHJvcCAkRS5wYXJhbXMgJE5hbWUpCn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGtpbmQgd3JpdGU6IHZtX2V4cG9ydCBhbmQgY2hlY2twb2ludF9leHBvcnQuIFN0ZXBzIGpvYiAod3JpdGVzIGludG8gYSBzdGFnaW5nIGZvbGRlciksIHByb21vdGUgKG1vdmVzIHRoZSBmaW5pc2hlZCBleHBvcnQgdG8gaXRzIG5hbWUpLgojIEh5cGVyLVYncyBFeHBvcnRTeXN0ZW1EZWZpbml0aW9uIGpvYiB3cml0ZXMgdGhlIGV4cG9ydDsgdGhpcyBmaWxlIHN0YXJ0cyBpdCBhbmQgdGhlIHJ1bm5lciB3YXRjaGVzIGl0LiBOb3RoaW5nIGNhbmNlbHMgaXQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtVHhTdGFnZSgkRSkgewogICAgcmV0dXJuIChKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdwYXRoJykgKCcuZWFzeXJtbS1wYXJ0aWFsLScgKyAoW3N0cmluZ10kRS5vcElkKS5TdWJzdHJpbmcoMCwgOCkpKQp9CmZ1bmN0aW9uIEdldC1UeENoZWNrcG9pbnRTZXR0aW5nKFtzdHJpbmddJElkKSB7CiAgICAkd2FudCA9ICgnTWljcm9zb2Z0OicgKyAkSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJHMuSW5zdGFuY2VJRCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkd2FudCkgeyByZXR1cm4gJHMgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtd3JpdGUtam9iKCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmIChbc3RyaW5nXSRFLmFjdGlvbiAtZXEgJ3ZtX2V4cG9ydF9zaGFyZScpIHsgcmV0dXJuIChJbnZva2UtVHhTaGFyZUV4cG9ydCAkRSAkU3RlcCkgfQogICAgJGZvbGRlciA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm9sZGVyKSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGlmICgoR2V0LVByb3AgJEUucGFyYW1zICdjcmVhdGVGb2xkZXInKSAtZXEgJHRydWUpIHsgTmV3LVJlcXVlc3RlZEZvbGRlciAkRSAkZm9sZGVyIChbaW50XSRTdGVwLmluZGV4KSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGV4cG9ydCBmb2xkZXIgaXMgbm90IHRoZXJlIGFueSBtb3JlLicgfQogICAgJHN0YWdlID0gR2V0LVR4U3RhZ2UgJEUKICAgICMgQSBzdGVwIHN0YXJ0ZWQgYWdhaW4gd3JpdGVzIGludG8gYSBmb2xkZXIgb2YgaXRzIG93bjogd2hhdCBhbiBlYXJsaWVyIHRyeSBsZWZ0IGlzIGEgbGVmdG92ZXIsIG5ldmVyIHJldXNlZC4KICAgICRpbnRvID0gSm9pbi1QYXRoICRzdGFnZSAoJ2EnICsgW3N0cmluZ10kU3RlcC5hdHRlbXB0KQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3N0YWdpbmdGb2xkZXInICRzdGFnZSAwICR0cnVlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGludG8pCiAgICByZXR1cm4gKFN0YXJ0LVR4RXhwb3J0ICRFICRpbnRvKQp9CiMgU3RhcnRzIEh5cGVyLVYncyBleHBvcnQgam9iIG9mIHRoZSB2aXJ0dWFsIG1hY2hpbmUgKG9yIG9mIG9uZSBvZiBpdHMgY2hlY2twb2ludHMpIGludG8gYSBmb2xkZXIuCmZ1bmN0aW9uIFN0YXJ0LVR4RXhwb3J0KCRFLCBbc3RyaW5nXSRJbnRvKSB7CiAgICAkdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKQogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkdm1JZCAnTXN2bV9Db21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJHN5cykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRwcm9wcyA9IEB7IENvcHlTbmFwc2hvdENvbmZpZ3VyYXRpb24gPSBbYnl0ZV0xOyBDb3B5Vm1SdW50aW1lSW5mb3JtYXRpb24gPSAkdHJ1ZTsgQ29weVZtU3RvcmFnZSA9ICR0cnVlOyBDcmVhdGVWbUV4cG9ydFN1YmRpcmVjdG9yeSA9ICR0cnVlOyBDYXB0dXJlTGl2ZVN0YXRlID0gW2J5dGVdMCB9CiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICdjaGVja3BvaW50X2V4cG9ydCcpIHsKICAgICAgICAkY2sgPSBHZXQtVHhDaGVja3BvaW50U2V0dGluZyAoR2V0LVR4UGFyYW0gJEUgJ2NoZWNrcG9pbnRJZCcpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkY2spIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgICAgICRwcm9wcy5Db3B5U25hcHNob3RDb25maWd1cmF0aW9uID0gW2J5dGVdMgogICAgICAgICRwcm9wcy5TbmFwc2hvdFZpcnR1YWxTeXN0ZW0gPSAoJ01zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhLkluc3RhbmNlSUQ9IicgKyBbc3RyaW5nXSRjay5JbnN0YW5jZUlEICsgJyInKQogICAgfSBlbHNlIHsKICAgICAgICAjIEEgcnVubmluZyBvciBwYXVzZWQgVk0gaXMgZXhwb3J0ZWQgd2l0aCBpdHMgc3RhdGUgY2FwdHVyZWQgd2hpbGUgaXQga2VlcHMgcnVubmluZyAoQ2FwdHVyZUxpdmVTdGF0ZSAxOyAwIGZhaWxzIGZvciBhIHJ1bm5pbmcgVk0pLgogICAgICAgICR2bSA9IEh5cGVyLVZcR2V0LVZNIC1JZCAoW2d1aWRdJHZtSWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1uZSAkdm0pIHsKICAgICAgICAgICAgJHN0YXRlID0gQ29udmVydFRvLUVudW1UZXh0ICR2bS5TdGF0ZQogICAgICAgICAgICBpZiAoJHN0YXRlIC1lcSAncnVubmluZycgLW9yICRzdGF0ZSAtZXEgJ3BhdXNlZCcpIHsgJHByb3BzLkNhcHR1cmVMaXZlU3RhdGUgPSBbYnl0ZV0xIH0KICAgICAgICB9CiAgICB9CiAgICAkc2QgPSBOZXctQ2ltSW5zdGFuY2UgLUNsaWVudE9ubHkgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1FeHBvcnRTZXR0aW5nRGF0YSAtUHJvcGVydHkgJHByb3BzCiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBFeHBvcnRTeXN0ZW1EZWZpbml0aW9uIC1Bcmd1bWVudHMgQHsgQ29tcHV0ZXJTeXN0ZW0gPSAkc3lzOyBFeHBvcnREaXJlY3RvcnkgPSAkSW50bzsgRXhwb3J0U2V0dGluZ0RhdGEgPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkc2QpIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbaW50XSRyLlJldHVyblZhbHVlIC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAoW2ludF0kci5SZXR1cm5WYWx1ZSkgfQogICAgcmV0dXJuIEB7IGpvYklkID0gKEdldC1UeEpvYklkICRyKTsgam9iS2luZCA9ICd2bW1zJyB9Cn0KIyBUaGUgZm9sZGVyIEh5cGVyLVYgbWFkZSBpbnNpZGUgdGhlIHN0YWdpbmcgdHJ5IHRoYXQgaG9sZHMgdGhlIGZpbmlzaGVkIGV4cG9ydC4KZnVuY3Rpb24gR2V0LVR4RXhwb3J0ZWQoJEUpIHsKICAgICRqb2IgPSBAKCRFLnN0ZXBzKVswXQogICAgJGludG8gPSBKb2luLVBhdGggKEdldC1UeFN0YWdlICRFKSAoJ2EnICsgW3N0cmluZ10kam9iLmF0dGVtcHQpCiAgICAkc3VicyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGludG8gLURpcmVjdG9yeSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkc3Vicy5Db3VudCAtZXEgMSkgeyByZXR1cm4gJHN1YnNbMF0gfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gVGVzdC1TdGVwLXdyaXRlLXByb21vdGUoJEUsICRTdGVwLCAkWCkgewogICAgJGZpbmFsID0gR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZvbGRlcicKICAgIGlmICgkZmluYWwgLW5lICcnIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsIC1QYXRoVHlwZSBDb250YWluZXIpIC1hbmQgJG51bGwgLWVxIChHZXQtVHhFeHBvcnRlZCAkRSkpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtd3JpdGUtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbWFkZSA9IEdldC1UeEV4cG9ydGVkICRFCiAgICBpZiAoJG51bGwgLWVxICRtYWRlKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgZmluaXNoZWQgZXhwb3J0IGlzIG5vdCBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9CiAgICAkZmluYWwgPSBKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdwYXRoJykgKFtzdHJpbmddJG1hZGUuTmFtZSkKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZm9sZGVyIG9mIHRoYXQgbmFtZSBhcHBlYXJlZCBpbiB0aGUgZXhwb3J0IGZvbGRlciwgc28gbm90aGluZyB3YXMgbW92ZWQuIFRoZSBmaW5pc2hlZCBleHBvcnQgc3RheXMgaW4gdGhlIHN0YWdpbmcgZm9sZGVyLicgfQogICAgIyBKb3VybmFsZWQgYmVmb3JlIGl0IGlzIHdyaXR0ZW4gKGl0IGlzIHRoZSBmaW5hbCBuYW1lIG9mIHRoZSBleHBvcnQpLgogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZvbGRlcicgJGZpbmFsIDEgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6TW92ZShbc3RyaW5nXSRtYWRlLkZ1bGxOYW1lLCAkZmluYWwpCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7IGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICdzdGFnaW5nRm9sZGVyJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgJGpvYiA9IEAoJEUuc3RlcHMpWzBdCiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICd2bV9leHBvcnRfc2hhcmUnKSB7CiAgICAgICAgUmVtb3ZlLVR4RW1wdHlGb2xkZXIgKEpvaW4tUGF0aCAkc3RhZ2UgKCdhJyArIFtzdHJpbmddJGpvYi5hdHRlbXB0KSkKICAgICAgICBSZW1vdmUtVHhFbXB0eUZvbGRlciAkc3RhZ2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoSm9pbi1QYXRoICRzdGFnZSAoJ2EnICsgW3N0cmluZ10kam9iLmF0dGVtcHQpKQogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgJHN0YWdlCiAgICB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQojIFJvbGwgYmFjazogdGhlIHN0YWdpbmcgZm9sZGVyIGFuZCB3aGF0IGEgdHJ5IHdyb3RlIGludG8gaXQsIHRocm91Z2ggUmVtb3ZlLUZpbGVTYWZlbHkgb25seS4gVGhlIGV4cG9ydCB0aGF0IHdhcyBtb3ZlZCB0byBpdHMgbmFtZSBzdGF5cy4KZnVuY3Rpb24gVW5kby1kZWxldGVfc3RhZ2VkKCRFLCAkU3RlcCwgJElkcykgewogICAgJHN0YWdlID0gR2V0LVR4U3RhZ2UgJEUKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRzdGFnZSAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkc3RhZ2UgJHRydWUpIC1uZSAnJykgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkc3RhZ2UgLVJlY3Vyc2UgLUZpbGUgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRyID0gUmVtb3ZlLUZpbGVTYWZlbHkgKFtzdHJpbmddJGYuRnVsbE5hbWUpICRJZHMKICAgICAgICBpZiAoLW5vdCAkci5vayAtYW5kIFtzdHJpbmddJHIucmVhc29uIC1uZSAnbWlzc2luZycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdBIGZpbGUgb2YgdGhlIHN0YWdpbmcgZm9sZGVyIHdhcyBrZXB0OiAnICsgW3N0cmluZ10kci5yZWFzb24gKyAnLicpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJHN0YWdlIC1SZWN1cnNlIC1EaXJlY3RvcnkgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgU29ydC1PYmplY3QgeyAkXy5GdWxsTmFtZS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsKICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChbc3RyaW5nXSRkLkZ1bGxOYW1lKQogICAgfQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkc3RhZ2UKfQpmdW5jdGlvbiBHZXQtU2FmZS13cml0ZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgJG5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkU3RlcCkgeyAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZSB9CiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICd2bV9leHBvcnRfc2hhcmUnKSB7CiAgICAgICAgaWYgKCRuYW1lIC1lcSAncHJvbW90ZScpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnNoYXJlLnByb21vdGUnOyB0ZXh0ID0gJ1RoZSBleHBvcnQgaXMgY29tcGxldGUsIHdpdGggaXRzIGxpc3Qgb2YgZmlsZXMsIGluIHRoZSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUsIGFuZCBpcyBnaXZlbiBpdHMgZmluYWwgbmFtZSBuZXh0LiBSZXN1bWUgZmluaXNoZXMgdGhhdDsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIHN0YWdpbmcgZm9sZGVyLicgfSB9CiAgICAgICAgaWYgKCRuYW1lIC1lcSAnbWFuaWZlc3QnKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICd3cml0ZS5zaGFyZS5tYW5pZmVzdCc7IHRleHQgPSAnVGhlIGV4cG9ydCBpcyBvbiB0aGUgc2hhcmUsIGluIGl0cyBzdGFnaW5nIGZvbGRlciwgYW5kIGl0cyBmaWxlcyBhcmUgYmVpbmcgbGlzdGVkIGFuZCBjaGVja3N1bW1lZC4gUmVzdW1lIGRvZXMgdGhhdCBhZ2FpbjsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIHN0YWdpbmcgZm9sZGVyLicgfSB9CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnNoYXJlLnN0YWdlZCc7IHRleHQgPSAnVGhlIGV4cG9ydCBtYXkgYmUgcGFydGx5IHdyaXR0ZW4gaW4gYSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUuIFJlc3VtZSB3cml0ZXMgaXQgYWdhaW47IFJvbGwgYmFjayBkZWxldGVzIHRoYXQgc3RhZ2luZyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSBvbiB0aGUgc2hhcmUuJyB9CiAgICB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgewogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICd3cml0ZS5wcm9tb3RlJzsgdGV4dCA9ICdUaGUgZXhwb3J0IGlzIGNvbXBsZXRlLCBpbiB0aGUgc3RhZ2luZyBmb2xkZXIsIGFuZCBpcyBtb3ZlZCB0byBpdHMgZmluYWwgbmFtZSBuZXh0LiBSZXN1bWUgZmluaXNoZXMgdGhlIG1vdmU7IFJvbGwgYmFjayBkZWxldGVzIHRoZSBzdGFnZWQgZXhwb3J0LicgfQogICAgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnN0YWdlZCc7IHRleHQgPSAnVGhlIGV4cG9ydCBtYXkgYmUgcGFydGx5IHdyaXR0ZW4gaW4gdGhlIHN0YWdpbmcgZm9sZGVyLiBSZXN1bWUgd3JpdGVzIGl0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgcGFydGlhbCBleHBvcnQuJyB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIHZtX2V4cG9ydF9zaGFyZSAoVzMtNSksIGtpbmQgd3JpdGU6IGpvYiAoYXMgYWJvdmUsIGludG8gYSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUpLCBtYW5pZmVzdCAoYSB3b3JrIHRhc2s6IHRoZSBzaXplIGFuZCBTSEEtMjU2IG9mIGV2ZXJ5CiMgZmlsZSwgd3JpdHRlbiBhcyBlYXN5cm1tLWV4cG9ydC5qc29uIGluc2lkZSB0aGUgZXhwb3J0KSwgcHJvbW90ZSAoYXMgYWJvdmUpLiBUaGUgb25seSB0aGluZyBFYXN5Uk1NIGV2ZXIgZGVsZXRlcyBvbiBhIHNoYXJlIGlzIGluc2lkZSB0aGUKIyBzdGFnaW5nIGZvbGRlciBvZiB0aGUgc2FtZSBvcGVyYXRpb24gKFVuZG8tZGVsZXRlX3NoYXJlX3N0YWdlZCkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVR4U2hhcmVSZXF1aXJlZCgkRSkgeyByZXR1cm4gKChHZXQtUHJvcCAkRS5wYXJhbXMgJ3JlcXVpcmVFbmNyeXB0aW9uJykgLWVxICR0cnVlKSB9CmZ1bmN0aW9uIEludm9rZS1UeFNoYXJlRXhwb3J0KCRFLCAkU3RlcCkgewogICAgJGZvbGRlciA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgJHdoeSA9IEdldC1TaGFyZVBhdGhSZWFzb24gJGZvbGRlciAkZmFsc2UKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJHdoeSB9CiAgICBpZiAoKEdldC1Qcm9wICRFLnBhcmFtcyAnY3JlYXRlRm9sZGVyJykgLWVxICR0cnVlIC1hbmQgLW5vdCAoVGVzdC1TaGFyZUZvbGRlciAkZm9sZGVyKSkgewogICAgICAgICRwYXJ0cyA9IEdldC1TaGFyZVBhcnRzICRmb2xkZXIKICAgICAgICBPcGVuLVNoYXJlRm9sZGVyICgnXFwnICsgJHBhcnRzLnNlcnZlciArICdcJyArICRwYXJ0cy5zaGFyZSkKICAgICAgICBBc3NlcnQtU2hhcmVFbmNyeXB0aW9uICRmb2xkZXIgKFRlc3QtVHhTaGFyZVJlcXVpcmVkICRFKQogICAgICAgIGlmIChUZXN0LVNoYXJlTGlua1VuZGVyICRmb2xkZXIpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdUaGUgcGF0aCBvbiB0aGUgc2hhcmUgZ29lcyB0aHJvdWdoIGEgbGluaywgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICAgICAgdHJ5IHsgTmV3LVJlcXVlc3RlZEZvbGRlciAkRSAkZm9sZGVyIChbaW50XSRTdGVwLmluZGV4KSB9IGNhdGNoIHsKICAgICAgICAgICAgU3RvcC1XaXRoICdzaGFyZV91bnJlYWNoYWJsZScgJ1RoZSBmb2xkZXIgY291bGQgbm90IGJlIG1hZGUgb24gdGhlIHNoYXJlLiBUaGlzIGNvbXB1dGVyJydzIG93biBhY2NvdW50ICh0aGUgY29tcHV0ZXIgbmFtZSBmb2xsb3dlZCBieSAkKSBuZWVkcyB0aGUgcmlnaHQgdG8gd3JpdGUgb24gdGhlIHNoYXJlIGFuZCBvbiB0aGUgZm9sZGVyLicKICAgICAgICB9CiAgICB9CiAgICBPcGVuLVNoYXJlRm9sZGVyICRmb2xkZXIKICAgIEFzc2VydC1TaGFyZUVuY3J5cHRpb24gJGZvbGRlciAoVGVzdC1UeFNoYXJlUmVxdWlyZWQgJEUpCiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgaWYgKChUZXN0LVNoYXJlTGlua1VuZGVyICRmb2xkZXIpIC1vciAoVGVzdC1MaW5rSXRlbSAkc3RhZ2UpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnVGhlIHBhdGggb24gdGhlIHNoYXJlIGdvZXMgdGhyb3VnaCBhIGxpbmssIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgJGludG8gPSAkc3RhZ2UgKyAnXGEnICsgW3N0cmluZ10kU3RlcC5hdHRlbXB0CiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnc3RhZ2luZ0ZvbGRlcicgJHN0YWdlIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgdHJ5IHsgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkaW50bykgfSBjYXRjaCB7CiAgICAgICAgU3RvcC1XaXRoICdzaGFyZV91bnJlYWNoYWJsZScgJ05vdGhpbmcgY291bGQgYmUgd3JpdHRlbiBvbiB0aGUgc2hhcmUuIFRoaXMgY29tcHV0ZXInJ3Mgb3duIGFjY291bnQgKHRoZSBjb21wdXRlciBuYW1lIGZvbGxvd2VkIGJ5ICQpIG5lZWRzIHRoZSByaWdodCB0byB3cml0ZSBvbiB0aGUgc2hhcmUgYW5kIG9uIHRoZSBmb2xkZXIuJwogICAgfQogICAgcmV0dXJuIChTdGFydC1UeEV4cG9ydCAkRSAkaW50bykKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC13cml0ZS1tYW5pZmVzdCgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiBAeyB3b3JrID0gQHsgbmFtZSA9ICdtYW5pZmVzdCcgfSB9IH0KIyBSdW5zIGluIGEgd29yayB0YXNrOiBldmVyeSBmaWxlIG9mIHRoZSBmaW5pc2hlZCBleHBvcnQgaXMgcmVhZCBiYWNrIGZyb20gdGhlIHNoYXJlLCBhbmQgaXRzIHNpemUgYW5kIFNIQS0yNTYgd3JpdHRlbiBiZXNpZGUgaXQuIEFuIGltcG9ydAojIHdpdGggY29weSBjb21wYXJlcyBpdHMgY29weSB3aXRoIHRoZXNlLgpmdW5jdGlvbiBXb3JrLXdyaXRlLW1hbmlmZXN0KCRFLCAkU3RlcCwgJFgpIHsKICAgICRtYWRlID0gR2V0LVR4RXhwb3J0ZWQgJEUKICAgIGlmICgkbnVsbCAtZXEgJG1hZGUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBmaW5pc2hlZCBleHBvcnQgaXMgbm90IGluIHRoZSBzdGFnaW5nIGZvbGRlci4nIH0KICAgICRyb290ID0gW3N0cmluZ10kbWFkZS5GdWxsTmFtZQogICAgJHRyZWUgPSBHZXQtU2hhcmVUcmVlICRyb290CiAgICBpZiAoJHRyZWUubGlua3MuQ291bnQgLWd0IDApIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdUaGUgZXhwb3J0IGZvbGRlciBvbiB0aGUgc2hhcmUgaG9sZHMgYSBsaW5rLCBzbyBpdCBpcyBub3QgdXNlZC4nIH0KICAgICRyb3dzID0gQCgpCiAgICAkYnl0ZXMgPSBbbG9uZ10wCiAgICBmb3JlYWNoICgkZiBpbiBAKCR0cmVlLmZpbGVzIHwgU29ydC1PYmplY3QpKSB7CiAgICAgICAgJHJlbCA9IChbc3RyaW5nXSRmKS5TdWJzdHJpbmcoJHJvb3QuVHJpbUVuZCgnXCcpLkxlbmd0aCArIDEpCiAgICAgICAgaWYgKCRyZWwgLWVxICdlYXN5cm1tLWV4cG9ydC5qc29uJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKChHZXQtU2hhcmVSZWxhdGl2ZVJlYXNvbiAkcmVsKSAtbmUgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZXhwb3J0IGhvbGRzIGEgZmlsZSB0aGF0IGlzIG5vdCBleHBlY3RlZDogJyArICRyZWwgKyAnLicpIH0KICAgICAgICAkc2l6ZSA9IFtsb25nXShHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGYgLUZvcmNlKS5MZW5ndGgKICAgICAgICAkaGFzaCA9IEdldC1UeFNoYTI1NiAoW3N0cmluZ10kZikKICAgICAgICAkYnl0ZXMgKz0gJHNpemUKICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9ICRyZWw7IHNpemUgPSAkc2l6ZTsgc2hhMjU2ID0gJGhhc2ggfQogICAgfQogICAgJG1hbmlmZXN0ID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHZlcnNpb24gPSAxOyBvcElkID0gW3N0cmluZ10kRS5vcElkOyB2bUlkID0gKEdldC1UeFBhcmFtICRFICd2bUlkJyk7IHZtTmFtZSA9IChHZXQtVHhQYXJhbSAkRSAndm1OYW1lJyk7IGdlbmVyYXRpb24gPSBbaW50XShHZXQtUHJvcCAkRS5wYXJhbXMgJ2dlbmVyYXRpb24nKTsgY3JlYXRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgZmlsZXMgPSBAKCRyb3dzKSB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpXcml0ZUFsbFRleHQoJHJvb3QuVHJpbUVuZCgnXCcpICsgJ1xlYXN5cm1tLWV4cG9ydC5qc29uJywgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkbWFuaWZlc3QgLURlcHRoIDUpKQogICAgcmV0dXJuIEB7IGZpbGVzID0gJHJvd3MuQ291bnQ7IGJ5dGVzID0gJGJ5dGVzIH0KfQojIFJvbGwgYmFjayBvZiBhbiBleHBvcnQgdG8gYSBzaGFyZS4gVGhlIHN0YWdpbmcgZm9sZGVyIGlzIHRoZSBvbmUgdGhpcyBvcGVyYXRpb24ncyBJRCBuYW1lcywgdW5kZXIgdGhlIGZvbGRlciBvZiB0aGUgcmVxdWVzdCwgYW5kIG5vdGhpbmcgb3V0c2lkZQojIGl0IGlzIGxvb2tlZCBhdC4gQSBsaW5rIGFueXdoZXJlIGluIGl0LCBvciBvbiB0aGUgd2F5IHRvIGl0LCByZWZ1c2VzIHRoZSB3aG9sZSByb2xsIGJhY2sgYmVmb3JlIGFueXRoaW5nIGlzIGRlbGV0ZWQ7IHNvIGRvZXMgYSBmaWxlIG9mIGEga2luZAojIGFuIGV4cG9ydCBkb2VzIG5vdCBob2xkLCBvciBvbmUgbmFtZWQgYnkgdGhlIElEIG9mIGFub3RoZXIgdmlydHVhbCBtYWNoaW5lIHRoZSBzZXJ2ZXIgbGlzdHMuCmZ1bmN0aW9uIFVuZG8tZGVsZXRlX3NoYXJlX3N0YWdlZCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRmb2xkZXIgPSBHZXQtVHhQYXJhbSAkRSAncGF0aCcKICAgICR3aHkgPSBHZXQtU2hhcmVQYXRoUmVhc29uICRmb2xkZXIgJGZhbHNlCiAgICBpZiAoJHdoeSAtbmUgJycpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICR3aHkgfQogICAgJHN0YWdlID0gR2V0LVR4U3RhZ2UgJEUKICAgIGlmICgkc3RhZ2UgLW5vdG1hdGNoICdcXFwuZWFzeXJtbS1wYXJ0aWFsLVswLTlhLWZdezh9JCcpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdUaGUgc3RhZ2luZyBmb2xkZXIgb2YgdGhpcyBvcGVyYXRpb24gaXMgbm90IHRoZSBvbmUgZXhwZWN0ZWQsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1TaGFyZUZvbGRlciAkZm9sZGVyKSkgeyBTdG9wLVdpdGggJ3NoYXJlX3VucmVhY2hhYmxlJyAnVGhlIHNoYXJlIGNhbm5vdCBiZSByZWFkLCBzbyBub3RoaW5nIGlzIGtub3duIGFib3V0IHRoZSBzdGFnaW5nIGZvbGRlci4gTm90aGluZyB3YXMgZGVsZXRlZDsgUm9sbCBiYWNrIGFnYWluIHdoZW4gdGhlIHNoYXJlIGFuc3dlcnMuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1TaGFyZUZvbGRlciAkc3RhZ2UpKSB7IHJldHVybiB9CiAgICBpZiAoKFRlc3QtU2hhcmVMaW5rVW5kZXIgJGZvbGRlcikgLW9yIChUZXN0LUxpbmtJdGVtICRzdGFnZSkpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdUaGUgc3RhZ2luZyBmb2xkZXIgb24gdGhlIHNoYXJlLCBvciBhIGZvbGRlciBvbiB0aGUgd2F5IHRvIGl0LCBpcyBhIGxpbmssIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuIFJlbW92ZSB0aGUgbGluayBvbiB0aGUgY29tcHV0ZXIgdGhhdCBzZXJ2ZXMgdGhlIHNoYXJlLCB0aGVuIFJvbGwgYmFjayBhZ2Fpbi4nIH0KICAgICR0cmVlID0gR2V0LVNoYXJlVHJlZSAkc3RhZ2UKICAgIGlmICgkdHJlZS5saW5rcy5Db3VudCAtZ3QgMCkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ1RoZSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUgaG9sZHMgYSBsaW5rLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLiBSZW1vdmUgdGhlIGxpbmsgb24gdGhlIGNvbXB1dGVyIHRoYXQgc2VydmVzIHRoZSBzaGFyZSwgdGhlbiBSb2xsIGJhY2sgYWdhaW4uJyB9CiAgICAkb3duID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtVHhQYXJhbSAkRSAndm1JZCcpCiAgICAkbGlzdGVkID0gJG51bGwKICAgIGlmICgkbnVsbCAtbmUgJElkcykgeyAkbGlzdGVkID0gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQgJElkcyB9CiAgICAkaW5zaWRlID0gJHN0YWdlICsgJ1wnCiAgICBmb3JlYWNoICgkZiBpbiBAKCR0cmVlLmZpbGVzKSkgewogICAgICAgICRmdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoW3N0cmluZ10kZikKICAgICAgICBpZiAoLW5vdCAkZnVsbC5TdGFydHNXaXRoKCRpbnNpZGUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnQSBmaWxlIGlzIG5vdCBpbnNpZGUgdGhlIHN0YWdpbmcgZm9sZGVyLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgICRsZWFmID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZ1bGwpCiAgICAgICAgaWYgKCRsZWFmIC1uZSAnZWFzeXJtbS1leHBvcnQuanNvbicgLWFuZCAtbm90IChUZXN0LUV4cG9ydEZpbGVLaW5kICRsZWFmKSkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgKCdUaGUgc3RhZ2luZyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgYW4gZXhwb3J0IGRvZXMgbm90ICgnICsgJGxlYWYgKyAnKSwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nKSB9CiAgICAgICAgJGcgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGxlYWYpLlRvTG93ZXJJbnZhcmlhbnQoKSAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRsZWFmKSwgW3JlZl0kZykgLWFuZCAkZy5Ub1N0cmluZygpIC1uZSAkb3duKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGxpc3RlZCAtb3IgJGxpc3RlZCAtY29udGFpbnMgJGcuVG9TdHJpbmcoKS5TdWJzdHJpbmcoMCwgOCkpIHsgU3RvcC1XaXRoICd2aGRfaW5fdXNlJyAoJ0EgZmlsZSBpbiB0aGUgc3RhZ2luZyBmb2xkZXIgaXMgbmFtZWQgYnkgYW5vdGhlciB2aXJ0dWFsIG1hY2hpbmUnJ3MgSUQgKCcgKyAkbGVhZiArICcpLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicpIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZiBpbiBAKCR0cmVlLmZpbGVzKSkgeyBSZW1vdmUtVHhPd25lZEZpbGUgKFtzdHJpbmddJGYpICRzdGFnZSB9CiAgICBmb3JlYWNoICgkZCBpbiBAKCR0cmVlLmZvbGRlcnMgfCBTb3J0LU9iamVjdCB7IChbc3RyaW5nXSRfKS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsgUmVtb3ZlLVR4RW1wdHlGb2xkZXIgKFtzdHJpbmddJGQpIH0KICAgIFJlbW92ZS1UeEVtcHR5Rm9sZGVyICRzdGFnZQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIGltcG9ydF9jb3B5ICh2bV9pbXBvcnQgbW9kZSBjb3B5LCBXMy01KTogY29weSAob25lIEJJVFMgam9iLCB0aGlzIGNvbXB1dGVyJ3Mgb3duIGFjY291bnQgcmVhZGluZyB0aGUgc2hhcmUpLCBjb21wbGV0ZSwgdmVyaWZ5IChhIHdvcmsKIyB0YXNrOiBzaXplLCBTSEEtMjU2IGFuZCBUZXN0LVZIRCBvZiBldmVyeSBmaWxlKSwgcHJvbW90ZSAodGhlIHN0YWdpbmcgZm9sZGVyIGlzIGdpdmVuIHRoZSBtYWNoaW5lJ3MgbmFtZSksIHRoZW4gdGhlIGltcG9ydCBvZiBraW5kIGltcG9ydCBvbgojIHRoZSBsb2NhbCBjb3B5LiBUaGUgc3RhZ2luZyBmb2xkZXIgaXMgPGRlc3RpbmF0aW9uPlwuZWFzeXJtbS1wYXJ0aWFsLTxvcElkOD4uCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtVHhDb3B5U3RhZ2UoJEUpIHsKICAgIHJldHVybiAoSm9pbi1QYXRoIChHZXQtVHhQYXJhbSAkRSAnZGVzdGluYXRpb24nKSAoJy5lYXN5cm1tLXBhcnRpYWwtJyArIChbc3RyaW5nXSRFLm9wSWQpLlN1YnN0cmluZygwLCA4KSkpCn0KZnVuY3Rpb24gR2V0LVR4Q29weUZpbGVzKCRFKSB7IHJldHVybiBAKEdldC1Qcm9wICRFLnBhcmFtcyAnZmlsZXMnKSB9CiMgVGFrZXMgdGhlIEJJVFMgam9icyB3cml0dGVuIGRvd24gZm9yIHRoaXMgb3BlcmF0aW9uIGF3YXksIGJ5IHRoZWlyIElEcy4KZnVuY3Rpb24gUmVtb3ZlLVR4Q29weUpvYnMoJEUpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAnYml0c0pvYicgLW9yIFtzdHJpbmddJG8uc3RhdGUgLWVxICdnb25lJykgeyBjb250aW51ZSB9CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kby52YWx1ZSkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJwogICAgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LWNvcHkoJEUsICRTdGVwLCAkWCkgewogICAgJHNvdXJjZSA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgJGRlc3QgPSBHZXQtVHhQYXJhbSAkRSAnZGVzdGluYXRpb24nCiAgICAkd2h5ID0gR2V0LVNoYXJlUGF0aFJlYXNvbiAkc291cmNlICRmYWxzZQogICAgaWYgKCR3aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAkd2h5IH0KICAgIE9wZW4tU2hhcmVGb2xkZXIgJHNvdXJjZQogICAgQXNzZXJ0LVNoYXJlRW5jcnlwdGlvbiAkc291cmNlIChUZXN0LVR4U2hhcmVSZXF1aXJlZCAkRSkKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGRlc3QpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgIyBBIGZvbGRlciB0aGUgcmVxdWVzdCBhc2tlZCBmb3IgaXMgbWFkZSBoZXJlLCBiZWZvcmUgdGhlIHN0ZXAgbG9va3MgZm9yIGl0LgogICAgaWYgKChHZXQtUHJvcCAkRS5wYXJhbXMgJ2NyZWF0ZUZvbGRlcicpIC1lcSAkdHJ1ZSkgeyBOZXctUmVxdWVzdGVkRm9sZGVyICRFIChHZXQtVHhQYXJhbSAkRSAnZGVzdGluYXRpb24nKSAoW2ludF0kU3RlcC5pbmRleCkgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGRlc3QgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgZGVzdGluYXRpb24gZm9sZGVyIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4nIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoIChHZXQtVHhQYXJhbSAkRSAnZmluYWwnKSkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZm9sZGVyIG9mIHRoZSBtYWNoaW5lJydzIG5hbWUgYXBwZWFyZWQgaW4gdGhlIGRlc3RpbmF0aW9uLCBzbyBub3RoaW5nIHdhcyBjb3BpZWQuJyB9CiAgICAkZmlsZXMgPSBHZXQtVHhDb3B5RmlsZXMgJEUKICAgICRiYWQgPSBHZXQtU2hhcmVNaXNzaW5nICRzb3VyY2UgJGZpbGVzCiAgICBpZiAoJGJhZC5Db3VudCAtZ3QgMCkgeyBTdG9wLVdpdGggJ2ltcG9ydF9zaXplX21pc21hdGNoJyAoR2V0LVNoYXJlTWlzc2luZ1JlZnVzYWwgKFtzdHJpbmddJGJhZFswXSkpIH0KICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAnYml0c0pvYicgLW9yIFtzdHJpbmddJG8uc3RhdGUgLWVxICdnb25lJykgeyBjb250aW51ZSB9CiAgICAgICAgJG9sZCA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kby52YWx1ZSkKICAgICAgICBpZiAoJG51bGwgLW5lICRvbGQgLWFuZCBbc3RyaW5nXSRvbGQuSm9iU3RhdGUgLW5lICdFcnJvcicgLWFuZCBbc3RyaW5nXSRvbGQuSm9iU3RhdGUgLW5lICdDYW5jZWxsZWQnKSB7IFN0b3AtV2l0aCAnam9iX3Vua25vd24nICdBIGNvcHkgam9iIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHN0aWxsIHRoZXJlIGFuZCBpcyBub3QgZmluaXNoZWQuIEl0IGlzIHdhdGNoZWQsIG5vdCByZXBsYWNlZC4nIH0KICAgIH0KICAgIFJlbW92ZS1UeENvcHlKb2JzICRFCiAgICAkc3RhZ2UgPSBHZXQtVHhDb3B5U3RhZ2UgJEUKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkc3RhZ2UpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGUgc3RhZ2luZyBmb2xkZXIgaXMgYSBsaW5rLCBzbyBub3RoaW5nIHdhcyBjb3BpZWQuJyB9CiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnc3RhZ2luZ0ZvbGRlcicgJHN0YWdlIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJHNvdXJjZXMgPSBAKCkKICAgICR0YXJnZXRzID0gQCgpCiAgICBmb3JlYWNoICgkZiBpbiAkZmlsZXMpIHsKICAgICAgICAkdGFyZ2V0ID0gSm9pbi1QYXRoICRzdGFnZSAoW3N0cmluZ10kZi5wYXRoKQogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkdGFyZ2V0KSkKICAgICAgICAjIFdoYXQgYW4gZWFybGllciB0cnkgbGVmdCBpbiBpdHMgb3duIHN0YWdpbmcgZm9sZGVyIGlzIHJlcGxhY2VkLgogICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICR0YXJnZXQgLVBhdGhUeXBlIExlYWYpIHsgUmVtb3ZlLVR4T3duZWRGaWxlICR0YXJnZXQgJHN0YWdlIH0KICAgICAgICAkc291cmNlcyArPSAoJHNvdXJjZS5UcmltRW5kKCdcJykgKyAnXCcgKyBbc3RyaW5nXSRmLnBhdGgpCiAgICAgICAgJHRhcmdldHMgKz0gJHRhcmdldAogICAgfQogICAgJGpvYiA9ICRudWxsCiAgICAka2luZCA9ICcnCiAgICB0cnkgewogICAgICAgICRqb2IgPSBTdGFydC1CaXRzVHJhbnNmZXIgLVNvdXJjZSAkc291cmNlcyAtRGVzdGluYXRpb24gJHRhcmdldHMgLUFzeW5jaHJvbm91cyAtVHJhbnNmZXJUeXBlIERvd25sb2FkIC1Qcmlvcml0eSBGb3JlZ3JvdW5kIC1SZXRyeUludGVydmFsIDYwIC1EaXNwbGF5TmFtZSAoJ0Vhc3lSTU0gaW1wb3J0ICcgKyAoW3N0cmluZ10kRS5vcElkKS5TdWJzdHJpbmcoMCwgOCkpIC1FcnJvckFjdGlvbiBTdG9wCiAgICB9IGNhdGNoIHsgJGtpbmQgPSAkXy5FeGNlcHRpb24uR2V0VHlwZSgpLk5hbWUgfQogICAgaWYgKCRudWxsIC1lcSAkam9iKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGNvcHkgam9iIGNvdWxkIG5vdCBiZSBzdGFydGVkICgnICsgJGtpbmQgKyAnKS4nKSB9CiAgICAkaWQgPSAoW2d1aWRdJGpvYi5Kb2JJZCkuVG9TdHJpbmcoKQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2JpdHNKb2InICRpZCAwICR0cnVlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgIHJldHVybiBAeyBqb2JJZCA9ICRpZDsgam9iS2luZCA9ICdiaXRzJyB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktY29tcGxldGUoJEUsICRTdGVwLCAkWCkgewogICAgJHN0YWdlID0gR2V0LVR4Q29weVN0YWdlICRFCiAgICAkaWQgPSBbc3RyaW5nXShHZXQtUHJvcCAoQCgkRS5zdGVwcylbMF0pICdqb2JJZCcpCiAgICBpZiAoJGlkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2pvYl91bmtub3duJyAnVGhlIElEIG9mIHRoZSBjb3B5IGpvYiB3YXMgbm90IHdyaXR0ZW4gZG93biwgc28gdGhlIGpvYiBjYW5ub3QgYmUgZm91bmQuIE5vdGhpbmcgaXMgYXNzdW1lZDogUm9sbCBiYWNrLCBvciBzdGFydCB0aGUgaW1wb3J0IGFnYWluLicgfQogICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgIGlmICgkbnVsbCAtbmUgJGpvYikgewogICAgICAgIGlmIChbc3RyaW5nXSRqb2IuSm9iU3RhdGUgLW5lICdUcmFuc2ZlcnJlZCcpIHsgU3RvcC1XaXRoICdqb2JfdW5rbm93bicgJ1RoZSBjb3B5IGpvYiBoYXMgbm90IGZpbmlzaGVkLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgICAgIHRyeSB7IENvbXBsZXRlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIGNvcHkgam9iIGNvdWxkIG5vdCBiZSBmaW5pc2hlZC4nIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LVR4Q29weUZpbGVzICRFKSkgewogICAgICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoIChKb2luLVBhdGggJHN0YWdlIChbc3RyaW5nXSRmLnBhdGgpKSAtUGF0aFR5cGUgTGVhZikpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBjb3B5IGpvYiBmaW5pc2hlZCwgYnV0IGEgZmlsZSBpcyBub3QgaW4gdGhlIHN0YWdpbmcgZm9sZGVyLicgfQogICAgfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktdmVyaWZ5KCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIEB7IHdvcmsgPSBAeyBuYW1lID0gJ3ZlcmlmeScgfSB9IH0KIyBSdW5zIGluIGEgd29yayB0YXNrOiBldmVyeSBjb3BpZWQgZmlsZSBoYXMgdGhlIHNpemUgYW5kIFNIQS0yNTYgdGhlIGV4cG9ydCBsaXN0ZWQsIGFuZCBldmVyeSBkaXNrIGlzIGEgc291bmQgdmlydHVhbCBoYXJkIGRpc2suCmZ1bmN0aW9uIFdvcmstaW1wb3J0X2NvcHktdmVyaWZ5KCRFLCAkU3RlcCwgJFgpIHsKICAgICRzdGFnZSA9IEdldC1UeENvcHlTdGFnZSAkRQogICAgJGNvdW50ID0gMAogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtVHhDb3B5RmlsZXMgJEUpKSB7CiAgICAgICAgJHJlbCA9IFtzdHJpbmddJGYucGF0aAogICAgICAgICRsb2NhbCA9IEpvaW4tUGF0aCAkc3RhZ2UgJHJlbAogICAgICAgICRpdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRsb2NhbCAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRpdGVtIC1vciBbbG9uZ10kaXRlbS5MZW5ndGggLW5lIFtsb25nXSRmLnNpemUpIHsgU3RvcC1XaXRoICdpbXBvcnRfc2l6ZV9taXNtYXRjaCcgKCdBIGNvcGllZCBmaWxlIGlzIG5vdCB0aGUgc2l6ZSB0aGUgZXhwb3J0IGxpc3RlZDogJyArICRyZWwgKyAnLiBOb3RoaW5nIHdhcyByZWdpc3RlcmVkLicpIH0KICAgICAgICBpZiAoKEdldC1UeFNoYTI1NiAkbG9jYWwpIC1uZSBbc3RyaW5nXSRmLnNoYTI1NikgeyBTdG9wLUltcG9ydEhhc2hNaXNtYXRjaCAoJ0EgY29waWVkIGZpbGUgaXMgbm90IHRoZSBmaWxlIHRoYXQgd2FzIGV4cG9ydGVkIChpdHMgY2hlY2tzdW0gZGlmZmVycyk6ICcgKyAkcmVsICsgJy4gTm90aGluZyB3YXMgcmVnaXN0ZXJlZC4nKSB9CiAgICAgICAgJGNvdW50KysKICAgIH0KICAgICMgQWZ0ZXIgZXZlcnkgZmlsZSBpcyBpbiBwbGFjZTogYSBkaWZmZXJlbmNpbmcgZGlzayBpcyB0ZXN0ZWQgd2l0aCBpdHMgcGFyZW50cy4KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LVR4Q29weUZpbGVzICRFKSkgewogICAgICAgICRyZWwgPSBbc3RyaW5nXSRmLnBhdGgKICAgICAgICBpZiAoQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnKSAtbm90Y29udGFpbnMgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRyZWwpLlRvTG93ZXJJbnZhcmlhbnQoKSkgeyBjb250aW51ZSB9CiAgICAgICAgJHNvdW5kID0gJGZhbHNlCiAgICAgICAgdHJ5IHsgJHNvdW5kID0gW2Jvb2xdKEh5cGVyLVZcVGVzdC1WSEQgLVBhdGggKEpvaW4tUGF0aCAkc3RhZ2UgJHJlbCkgLUVycm9yQWN0aW9uIFN0b3ApIH0gY2F0Y2ggeyAkc291bmQgPSAkZmFsc2UgfQogICAgICAgIGlmICgtbm90ICRzb3VuZCkgeyBTdG9wLVZoZEludmFsaWQgKCdBIGNvcGllZCBkaXNrIGlzIG5vdCBhIHNvdW5kIHZpcnR1YWwgaGFyZCBkaXNrOiAnICsgJHJlbCArICcuIE5vdGhpbmcgd2FzIHJlZ2lzdGVyZWQuJykgfQogICAgfQogICAgcmV0dXJuIEB7IGZpbGVzID0gJGNvdW50IH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0X2NvcHktcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtVHhQYXJhbSAkRSAnZmluYWwnCiAgICBpZiAoKEdldC1UeE91dHB1dFZhbHVlICRFICdmb2xkZXInKSAtZXEgJGZpbmFsIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsIC1QYXRoVHlwZSBDb250YWluZXIpIC1hbmQgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAoR2V0LVR4Q29weVN0YWdlICRFKSkpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc3RhZ2UgPSBHZXQtVHhDb3B5U3RhZ2UgJEUKICAgICRmaW5hbCA9IEdldC1UeFBhcmFtICRFICdmaW5hbCcKICAgIGlmICgkbnVsbCAtZXEgKEdldC1Qcm9wIChAKCRFLnN0ZXBzKVsyXSkgJ3dvcmtSZXN1bHQnKSkgeyBTdG9wLUltcG9ydEhhc2hNaXNtYXRjaCAnVGhlIGNvcHkgd2FzIG5vdCBjaGVja2VkLCBzbyBpdCBpcyBub3QgdXNlZC4nIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZm9sZGVyIG9mIHRoZSBtYWNoaW5lJydzIG5hbWUgYXBwZWFyZWQgaW4gdGhlIGRlc3RpbmF0aW9uLCBzbyBub3RoaW5nIHdhcyBtb3ZlZC4gVGhlIGNoZWNrZWQgY29weSBzdGF5cyBpbiBpdHMgc3RhZ2luZyBmb2xkZXIuJyB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmaW5hbCkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnZm9sZGVyJyAkZmluYWwgMyAkZmFsc2UgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpNb3ZlKCRzdGFnZSwgJGZpbmFsKQogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgeyBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAnc3RhZ2luZ0ZvbGRlcicpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAncHJvbW90ZWQnIH0gfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktZGVmaW5lKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIChJbnZva2UtU3RlcC1pbXBvcnQtZGVmaW5lICRFICRTdGVwICRYKSB9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pbXBvcnRfY29weS1kZWZpbmUoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gKFRlc3QtU3RlcC1pbXBvcnQtZGVmaW5lICRFICRTdGVwICRYKSB9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LWNoZWNrX2Rpc2tzKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIChJbnZva2UtU3RlcC1pbXBvcnQtY2hlY2tfZGlza3MgJEUgJFN0ZXAgJFgpIH0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktYWRhcHRlcnMoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gKEludm9rZS1TdGVwLWltcG9ydC1hZGFwdGVycyAkRSAkU3RlcCAkWCkgfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1yZWFsaXplKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIChJbnZva2UtU3RlcC1pbXBvcnQtcmVhbGl6ZSAkRSAkU3RlcCAkWCkgfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0X2NvcHktcmVhbGl6ZSgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAoVGVzdC1TdGVwLWltcG9ydC1yZWFsaXplICRFICRTdGVwICRYKSB9CiMgdGlkeSAoYSBuZXcgSUQgb25seSk6IHRoZSBtYWNoaW5lIGhhcyBpdHMgb3duIGNvbmZpZ3VyYXRpb24gbm93LCBzbyB3aGF0IHdhcyBjb3BpZWQgdW5kZXIgdGhlIGV4cG9ydGVkIG1hY2hpbmUncyBJRCBnb2VzLiBJdCBuZXZlciBmYWlscwojIHRoZSBpbXBvcnQ7IGEgZmlsZSB0aGF0IHN0YXlzIGlzIGxpc3RlZCBpbiBMZWZ0b3ZlcnMgb25jZSB0aGUgaW1wb3J0IGlzIGZpbmlzaGVkLgpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS10aWR5KCRFLCAkU3RlcCwgJFgpIHsKICAgIHRyeSB7ICRjb3B5ID0gR2V0LUltcG9ydGVkQ29weSAkRTsgaWYgKCRudWxsIC1uZSAkY29weSkgeyAkbnVsbCA9IEAoUmVtb3ZlLUltcG9ydFN0cmF5cyAkY29weSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0X2NvcHktdGlkeSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkY29weSA9IEdldC1JbXBvcnRlZENvcHkgJEUKICAgIGlmICgkbnVsbCAtZXEgJGNvcHkgLW9yIEAoR2V0LUltcG9ydFN0cmF5cyAkY29weSkuQ291bnQgLWVxIDApIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KIyBSb2xsIGJhY2sgb2YgdGhlIGNvcHk6IHRoZSBCSVRTIGpvYiwgdGhlbiB0aGUgZmlsZXMgb2YgdGhlIGV4cG9ydCB0aGF0IHRoaXMgb3BlcmF0aW9uIHB1dCBpbnRvIGl0cyBvd24gZm9sZGVyICh0aGUgc3RhZ2luZyBmb2xkZXIsIG9yIHRoZQojIGZvbGRlciBpdCBnYXZlIHRoZSBtYWNoaW5lJ3MgbmFtZSksIGFuZCB0aGUgZm9sZGVycyB0aGV5IGxlYXZlIGVtcHR5LiBUaGV5IGFyZSBjb3BpZXMgb2YgYW4gZXhwb3J0IG5hbWVkIGJ5IHRoZSBleHBvcnRpbmcgbWFjaGluZSdzIG93biBJRCwKIyB3aGljaCB0aGUgc2VydmVyIGxpc3RzLCBzbyB0aGUgbGlzdCBvZiByZWdpc3RlcmVkIElEcyBpcyBubyBndWlkZSBoZXJlOiBhIGZpbGUgaXMga2VwdCwgYW5kIG5vdGhpbmcgYXQgYWxsIGlzIGRlbGV0ZWQsIHdoZW4gYSB2aXJ0dWFsIG1hY2hpbmUsCiMgcGxhbm5lZCBtYWNoaW5lIG9yIGNoZWNrcG9pbnQgb2YgdGhpcyBjb21wdXRlciwgb3IgYSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlciwgdXNlcyBhbnkgb2YgdGhlbS4KZnVuY3Rpb24gVW5kby1kZWxldGVfY29weSgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIFJlbW92ZS1UeENvcHlKb2JzICRFCiAgICAkc3RhZ2UgPSBHZXQtVHhDb3B5U3RhZ2UgJEUKICAgICRmaW5hbCA9IEdldC1UeFBhcmFtICRFICdmaW5hbCcKICAgICRmb2xkZXJzID0gQCgpCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkc3RhZ2UgLVBhdGhUeXBlIENvbnRhaW5lcikgeyAkZm9sZGVycyArPSAkc3RhZ2UgfQogICAgZWxzZWlmICgoR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZvbGRlcicpIC1lcSAkZmluYWwgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgJGZvbGRlcnMgKz0gJGZpbmFsIH0KICAgIGZvcmVhY2ggKCRmb2xkZXIgaW4gJGZvbGRlcnMpIHsKICAgICAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmb2xkZXIgJHRydWUpIC1uZSAnJyAtb3IgKFRlc3QtUmVwYXJzZVVuZGVyICRmb2xkZXIpKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhlIGZvbGRlciBvZiB0aGUgY29weSBjYW5ub3QgYmUgdXNlZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAkZnUgPSBHZXQtVm1GaWxlVXNlIEAoJGZvbGRlcikKICAgICAgICAkaW5zaWRlID0gJGZvbGRlci5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpICsgJ1wnCiAgICAgICAgZm9yZWFjaCAoJGtleSBpbiBAKCRmdS5Sb290cy5LZXlzKSkgewogICAgICAgICAgICBpZiAoJGtleSAtZXEgJGZvbGRlci5Ub0xvd2VySW52YXJpYW50KCkgLW9yICRrZXkuU3RhcnRzV2l0aCgkaW5zaWRlKSkgeyBTdG9wLVdpdGggJ3ZoZF9pbl91c2UnICdBIHZpcnR1YWwgbWFjaGluZSBvZiB0aGlzIGNvbXB1dGVyIHVzZXMgdGhlIGNvcGllZCBmb2xkZXIsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgfQogICAgICAgICRtaW5lID0gQCgpCiAgICAgICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtVHhDb3B5RmlsZXMgJEUpKSB7CiAgICAgICAgICAgICRwYXRoID0gSm9pbi1QYXRoICRmb2xkZXIgKFtzdHJpbmddJGYucGF0aCkKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhdGggLVBhdGhUeXBlIExlYWYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRwYXRoKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhlIGNvcHkgZ29lcyB0aHJvdWdoIGEgbGluaywgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAgICAgZm9yZWFjaCAoJHUgaW4gQChHZXQtRGlza1VzZXJzICRmdS5EaXNrICRwYXRoKSkgewogICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJHUuaWQgLW5lICcnIC1vciAtbm90IChbc3RyaW5nXSR1Lm5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKS5TdGFydHNXaXRoKCRpbnNpZGUpKSB7IFN0b3AtV2l0aCAndmhkX2luX3VzZScgJ0EgdmlydHVhbCBtYWNoaW5lIG9yIGEgZGlzayBvZiB0aGlzIGNvbXB1dGVyIHVzZXMgYSBjb3BpZWQgZmlsZSwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAgICAgfQogICAgICAgICAgICAkbWluZSArPSAkcGF0aAogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkcGF0aCBpbiAkbWluZSkgeyBSZW1vdmUtVHhPd25lZEZpbGUgJHBhdGggJGZvbGRlciB9CiAgICAgICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1SZWN1cnNlIC1EaXJlY3RvcnkgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgU29ydC1PYmplY3QgeyAkXy5GdWxsTmFtZS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsKICAgICAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoW3N0cmluZ10kZC5GdWxsTmFtZSkKICAgICAgICB9CiAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm9sZGVyCiAgICB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtaW1wb3J0X2NvcHkoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgICRuYW1lID0gJycKICAgIGlmICgkbnVsbCAtbmUgJFN0ZXApIHsgJG5hbWUgPSBbc3RyaW5nXSRTdGVwLm5hbWUgfQogICAgJHRleHQgPSAnVGhlIGV4cG9ydCBpcyBiZWluZyBjb3BpZWQgZnJvbSB0aGUgc2hhcmUgaW50byBhIHN0YWdpbmcgZm9sZGVyLiBOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIFJlc3VtZSB3YXRjaGVzIHRoZSBzYW1lIGNvcHkgam9iLCBvciBzdGFydHMgaXQgYWdhaW47IFJvbGwgYmFjayByZW1vdmVzIHRoZSBqb2IgYW5kIHdoYXQgd2FzIGNvcGllZC4nCiAgICBpZiAoJG5hbWUgLWVxICdjb21wbGV0ZScgLW9yICRuYW1lIC1lcSAndmVyaWZ5JykgeyAkdGV4dCA9ICdUaGUgY29weSBpcyBpbiBpdHMgc3RhZ2luZyBmb2xkZXIgYW5kIGlzIGJlaW5nIGNoZWNrZWQuIE5vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gUmVzdW1lIGNoZWNrcyBpdCBhZ2FpbjsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIGNvcHkuJyB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgeyAkdGV4dCA9ICdUaGUgY29weSB3YXMgY2hlY2tlZCBhbmQgaXMgZ2l2ZW4gdGhlIG1hY2hpbmUnJ3MgbmFtZSBuZXh0LiBOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIFJlc3VtZSBnb2VzIG9uOyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgY29weS4nIH0KICAgIGlmICgkbmFtZSAtZXEgJ3RpZHknKSB7ICR0ZXh0ID0gJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgcmVnaXN0ZXJlZCB3aXRoIGl0cyBuZXcgSUQuIFJlc3VtZSB0YWtlcyBhd2F5IHRoZSBjb3BpZWQgZmlsZXMgb2YgdGhlIGV4cG9ydGVkIG1hY2hpbmUnJ3MgSUQgdGhhdCBhcmUgbGVmdC4nIH0KICAgIGlmIChAKCdkZWZpbmUnLCAnY2hlY2tfZGlza3MnLCAnYWRhcHRlcnMnLCAncmVhbGl6ZScpIC1jb250YWlucyAkbmFtZSkgeyAkdGV4dCA9ICdUaGUgY29weSBpcyBpbiBpdHMgZm9sZGVyIGFuZCBpcyBiZWluZyBpbXBvcnRlZC4gUmVzdW1lIGdvZXMgb247IFJvbGwgYmFjayByZW1vdmVzIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBhbmQgdGhlIGNvcHkuIElmIHRoZSBtYWNoaW5lIGlzIGFscmVhZHkgcmVnaXN0ZXJlZCwgbm90aGluZyBvZiBpdCBpcyBkZWxldGVkLicgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ2ltcG9ydF9jb3B5LicgKyAkbmFtZTsgdGV4dCA9ICR0ZXh0IH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBzdG9yYWdlX21vdmU6IHZtX21vdmVfc3RvcmFnZSBhbmQgdmhkX21vdmUuIFN0ZXAgbW92ZTogSHlwZXItVidzIHN0b3JhZ2UgbWlncmF0aW9uIHRvIHRoaXMgaG9zdCwgc3RhcnRlZCBhbmQgdGhlbiB3YXRjaGVkLgojIFRoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGNoYW5nZWQgdW50aWwgSHlwZXItViBzYXlzIHRoZSBtb3ZlIGlzIGRvbmUuIEJvdGggZW5kcyBhcmUgcmVjb3JkZWQgYmVmb3JlIGFueXRoaW5nIGlzIHdyaXR0ZW46IGZvbGRlcnMgZm9yCiMgYSBtb3ZlIG9mIHRoZSBtYWNoaW5lJ3MgZmlsZXMsIHRoZSB0d28gZGlzayBmaWxlcyAobmV2ZXIgdGhlaXIgZm9sZGVycywgd2hpY2ggbWF5IGhvbGQgb3RoZXIgZGlza3MpIGZvciBhIG1vdmUgb2Ygb25lIGRpc2suCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtVHhNaWdyYXRpb25TZXR0aW5ncyhbaW50XSRUeXBlKSB7CiAgICBmb3JlYWNoICgkaSBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1pZ3JhdGlvblNldHRpbmdEYXRhKSkgewogICAgICAgIGlmIChbaW50XSRpLk1pZ3JhdGlvblR5cGUgLWVxICRUeXBlKSB7IHJldHVybiAkaSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoZXJlIHRoZSBvbmUgZGlzayBvZiB2aGRfbW92ZSBpcyB0byBiZS4KZnVuY3Rpb24gR2V0LVR4RGlza1RhcmdldCgkRSkgewogICAgcmV0dXJuIChKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdwYXRoJykgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKChHZXQtVHhQYXJhbSAkRSAnZGlza1BhdGgnKSkpKQp9CiMgV2hldGhlciB0aGUgVk0gYWxyZWFkeSBpcyB3aGVyZSB0aGUgbW92ZSB3YXMgdG8gcHV0IGl0OiB0aGUgY29uZmlndXJhdGlvbiByb290IGFuZCwgdW5sZXNzIG9ubHkgdGhlIGNvbmZpZ3VyYXRpb24gbW92ZXMsIGV2ZXJ5IGRpc2sKIyB1bmRlciB0aGUgZGVzdGluYXRpb247IGZvciBvbmUgZGlzaywgdGhhdCBkaXNrIGF0dGFjaGVkIGZyb20gdGhlIGRlc3RpbmF0aW9uLgpmdW5jdGlvbiBUZXN0LVR4TW92ZWQoW3N0cmluZ10kVm1JZCwgW3N0cmluZ10kRGVzdCwgW3N0cmluZ10kU2NvcGUgPSAnYWxsJywgW3N0cmluZ10kRGlzayA9ICcnKSB7CiAgICAkc3lzID0gR2V0LVR4U3lzdGVtICRWbUlkICdNc3ZtX0NvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHNldHRpbmdzID0gR2V0LVR4U2V0dGluZ3MgJHN5cwogICAgaWYgKCRudWxsIC1lcSAkc2V0dGluZ3MpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJERpc2sgLW5lICcnKSB7IHJldHVybiAoQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MgfCBXaGVyZS1PYmplY3QgeyAkXy5wYXRoLkVxdWFscygkRGlzaywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkuQ291bnQgLWVxIDEpIH0KICAgIGlmICgtbm90IChbc3RyaW5nXSRzZXR0aW5ncy5Db25maWd1cmF0aW9uRGF0YVJvb3QpLlRyaW1FbmQoJ1wnKS5FcXVhbHMoJERlc3QuVHJpbUVuZCgnXCcpLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgkU2NvcGUgLWVxICdjb25maWcnKSB7IHJldHVybiAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZCBpbiBAKEdldC1UeERpc2tzICRzZXR0aW5ncykpIHsKICAgICAgICBpZiAoJGQua2luZCAtZXEgJ2Rpc2snIC1hbmQgLW5vdCAoVGVzdC1UeEluc2lkZSAkZC5wYXRoICREZXN0KSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgU3RhcnRzIEh5cGVyLVYncyBzdG9yYWdlIG1pZ3JhdGlvbiB3aXRoIHRoZSBzZXR0aW5ncyBhcyB0aGV5IGFyZSB0byBiZSAoJERpc2tzOiB0aGUgZGlzayBzZXR0aW5ncyB0aGF0IGNoYW5nZSwgbm9uZSB3aGVuIG5vIGRpc2sgbW92ZXMpLgpmdW5jdGlvbiBTdGFydC1UeFN0b3JhZ2VNb3ZlKCRTeXN0ZW0sICRTZXR0aW5ncywgW3N0cmluZ1tdXSREaXNrcykgewogICAgJG1zID0gR2V0LVR4TWlncmF0aW9uU2V0dGluZ3MgMzI3NjkKICAgIGlmICgkbnVsbCAtZXEgJG1zKSB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiBIeXBlci1WIGNhbm5vdCBtb3ZlIGEgdmlydHVhbCBtYWNoaW5lJydzIHN0b3JhZ2UgdGhpcyB3YXkuJyB9CiAgICAkbWlnID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1NaWdyYXRpb25TZXJ2aWNlKVswXQogICAgJGNhbGwgPSBAeyBDb21wdXRlclN5c3RlbSA9ICRTeXN0ZW07IE1pZ3JhdGlvblNldHRpbmdEYXRhID0gKENvbnZlcnRUby1UeENpbVRleHQgJG1zKTsgTmV3U3lzdGVtU2V0dGluZ0RhdGEgPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkU2V0dGluZ3MpIH0KICAgIGlmICgkRGlza3MuQ291bnQgLWd0IDApIHsgJGNhbGwuTmV3UmVzb3VyY2VTZXR0aW5nRGF0YSA9ICREaXNrcyB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRtaWcgLU1ldGhvZE5hbWUgTWlncmF0ZVZpcnR1YWxTeXN0ZW1Ub0hvc3QgLUFyZ3VtZW50cyAkY2FsbCAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtpbnRdJHIuUmV0dXJuVmFsdWUgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlIChbaW50XSRyLlJldHVyblZhbHVlKSB9CiAgICByZXR1cm4gQHsgam9iSWQgPSAoR2V0LVR4Sm9iSWQgJHIpOyBqb2JLaW5kID0gJ3ZtbXMnIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1zdG9yYWdlX21vdmUtbW92ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZGVzdCA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgIyBBIGNsdXN0ZXJlZCBtYWNoaW5lJ3Mgc3RvcmFnZSBnb2VzIHRvIGEgY2x1c3RlciBzaGFyZWQgdm9sdW1lIChjbHVzdGVyX3ZtX21vdmVfc3RvcmFnZSksIHdoaWNoIGhhcyBydWxlcyBvZiBpdHMgb3duLgogICAgJGNzdiA9IEdldC1UeFBhcmFtICRFICdjc3ZWb2x1bWUnCiAgICBpZiAoJGNzdiAtbmUgJycpIHsgaWYgKChHZXQtQ3N2UGF0aFJlYXNvbiAkZGVzdCAkY3N2KSAtbmUgJycpIHsgU3RvcC1XaXRoICdjc3ZfcGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9IH0KICAgIGVsc2VpZiAoKEdldC1QYXRoUmVhc29uICRkZXN0KSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgICR2bUlkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtVHhQYXJhbSAkRSAndm1JZCcpCiAgICAkc3lzID0gR2V0LVR4U3lzdGVtICR2bUlkICdNc3ZtX0NvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJHNldHRpbmdzID0gR2V0LVR4U2V0dGluZ3MgJHN5cwogICAgJGRpc2sgPSBHZXQtVHhQYXJhbSAkRSAnZGlza1BhdGgnCiAgICBpZiAoJGRpc2sgLW5lICcnKSB7CiAgICAgICAgJGZvdW5kID0gQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MgfCBXaGVyZS1PYmplY3QgeyAkXy5raW5kIC1lcSAnZGlzaycgLWFuZCAkXy5wYXRoLkVxdWFscygkZGlzaywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkKICAgICAgICBpZiAoJGZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnZGlza19jaGFuZ2VkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBubyBsb25nZXIgdXNlcyB0aGF0IGRpc2suJyB9CiAgICAgICAgJHRhcmdldCA9IEdldC1UeERpc2tUYXJnZXQgJEUKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkdGFyZ2V0KSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnVGhhdCBmb2xkZXIgYWxyZWFkeSBoYXMgYSBmaWxlIG9mIHRoZSBkaXNrJydzIG5hbWUuJyB9CiAgICAgICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZpbGUnICRkaXNrIDAgJHRydWUgJG51bGwKICAgICAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnZmlsZScgJHRhcmdldCAwICR0cnVlICRudWxsCiAgICAgICAgIyBBIGZvbGRlciB0aGlzIG1vdmUgbWFrZXMgZm9yIHRoZSBkaXNrIGlzIHRoZSBtYWNoaW5lJ3Mgb3duOiBhIGRlbGV0ZSBvZiB0aGUgbWFjaGluZSB0YWtlcyBpdCBvbmNlIGl0IGlzIGVtcHR5LgogICAgICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRkZXN0KSkgeyAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnbWFkZUZvbGRlcicgJGRlc3QgMCAkZmFsc2UgJG51bGwgfQogICAgICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGRlc3QpCiAgICAgICAgJGZvdW5kWzBdLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgkdGFyZ2V0KQogICAgICAgIHJldHVybiAoU3RhcnQtVHhTdG9yYWdlTW92ZSAkc3lzICRzZXR0aW5ncyBAKChDb252ZXJ0VG8tVHhDaW1UZXh0ICRmb3VuZFswXS5zZXR0aW5nKSkpCiAgICB9CiAgICAkY29uZmlnT25seSA9ICgoR2V0LVR4UGFyYW0gJEUgJ3Njb3BlJykgLWVxICdjb25maWcnKQogICAgJHNvdXJjZSA9IFtzdHJpbmddJHNldHRpbmdzLkNvbmZpZ3VyYXRpb25EYXRhUm9vdAogICAgIyBCb3RoIGZvbGRlcnMgYXJlIGxlZnRvdmVyIGNhbmRpZGF0ZXMgKHRoZSBzb3VyY2Uga2VlcHMgd2hhdCB0aGUgbW92ZSBkaWQgbm90IHRha2U7IHRoZSB0YXJnZXQgaG9sZHMgYSBoYWxmIG1vdmUpLiBUaGUgaG9zdCdzIHR3bwogICAgIyBkZWZhdWx0IGZvbGRlcnMgYXJlIG5ldmVyIG9mZmVyZWQsIGFuZCBuZWl0aGVyIGlzIGEgc291cmNlIHRoYXQga2VlcHMgZGlza3Mgb2YgdGhlIG1hY2hpbmUuCiAgICAkZGVmYXVsdHMgPSBAKCkKICAgICRoID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICBmb3JlYWNoICgkZiBpbiBAKFtzdHJpbmddJGguVmlydHVhbE1hY2hpbmVQYXRoLCBbc3RyaW5nXSRoLlZpcnR1YWxIYXJkRGlza1BhdGgpKSB7IGlmICgkZiAtbmUgJycpIHsgJGRlZmF1bHRzICs9ICRmLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkgfSB9CiAgICAka2VlcHNEaXNrcyA9ICRjb25maWdPbmx5IC1hbmQgQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MgfCBXaGVyZS1PYmplY3QgeyBUZXN0LVR4SW5zaWRlICRfLnBhdGggJHNvdXJjZSB9KS5Db3VudCAtZ3QgMAogICAgaWYgKCRzb3VyY2UgLW5lICcnIC1hbmQgLW5vdCAka2VlcHNEaXNrcyAtYW5kICRkZWZhdWx0cyAtbm90Y29udGFpbnMgJHNvdXJjZS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpKSB7ICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmb2xkZXInICRzb3VyY2UgMCAkdHJ1ZSAkbnVsbCB9CiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnZm9sZGVyJyAkZGVzdCAwICR0cnVlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRyZXMgPSBAKCkKICAgIGlmICgkY29uZmlnT25seSkgewogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGRlc3QpCiAgICB9IGVsc2UgewogICAgICAgICRkaXNrcyA9IEpvaW4tUGF0aCAkZGVzdCAnVmlydHVhbCBIYXJkIERpc2tzJwogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGRpc2tzKQogICAgICAgICR1c2VkID0gQHt9CiAgICAgICAgZm9yZWFjaCAoJGEgaW4gQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MpKSB7CiAgICAgICAgICAgIGlmICgkYS5raW5kIC1uZSAnZGlzaycpIHsgY29udGludWUgfQogICAgICAgICAgICAkbGVhZiA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRhLnBhdGgpCiAgICAgICAgICAgICR0cnkgPSAxCiAgICAgICAgICAgIHdoaWxlICgkdXNlZC5Db250YWluc0tleSgkbGVhZi5Ub0xvd2VySW52YXJpYW50KCkpKSB7CiAgICAgICAgICAgICAgICAkdHJ5KysKICAgICAgICAgICAgICAgICRsZWFmID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRhLnBhdGgpICsgJ18nICsgW3N0cmluZ10kdHJ5ICsgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRhLnBhdGgpCiAgICAgICAgICAgIH0KICAgICAgICAgICAgJHVzZWRbJGxlYWYuVG9Mb3dlckludmFyaWFudCgpXSA9ICR0cnVlCiAgICAgICAgICAgICRhLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgoSm9pbi1QYXRoICRkaXNrcyAkbGVhZikpCiAgICAgICAgICAgICRyZXMgKz0gKENvbnZlcnRUby1UeENpbVRleHQgJGEuc2V0dGluZykKICAgICAgICB9CiAgICB9CiAgICAkc2V0dGluZ3MuQ29uZmlndXJhdGlvbkRhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5TbmFwc2hvdERhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5Td2FwRmlsZURhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5HdWVzdFN0YXRlRGF0YVJvb3QgPSAkZGVzdAogICAgcmV0dXJuIChTdGFydC1UeFN0b3JhZ2VNb3ZlICRzeXMgJHNldHRpbmdzICRyZXMpCn0KZnVuY3Rpb24gVGVzdC1TdGVwLXN0b3JhZ2VfbW92ZS1tb3ZlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRkaXNrID0gJycKICAgIGlmICgoR2V0LVR4UGFyYW0gJEUgJ2Rpc2tQYXRoJykgLW5lICcnKSB7ICRkaXNrID0gR2V0LVR4RGlza1RhcmdldCAkRSB9CiAgICBpZiAoVGVzdC1UeE1vdmVkIChDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1UeFBhcmFtICRFICd2bUlkJykpIChHZXQtVHhQYXJhbSAkRSAncGF0aCcpIChHZXQtVHhQYXJhbSAkRSAnc2NvcGUnKSAkZGlzaykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQojIHZoZF9tb3ZlIG9ubHk6IHRoZSBkaXNrIGF0IGl0cyBuZXcgcGxhY2UgaXMgdGhlIG1hY2hpbmUncywgbm90IGEgbGVmdG92ZXIuIChVbnRpbCB0aGUgbW92ZSBzdWNjZWVkZWQgaXQgaXMgb25lLCBzbyB0aGlzIGlzIGEgc3RlcCBvZiBpdHMgb3duLikKZnVuY3Rpb24gSW52b2tlLVN0ZXAtc3RvcmFnZV9tb3ZlLWtlZXAoJEUsICRTdGVwLCAkWCkgewogICAgJHRhcmdldCA9IEdldC1UeERpc2tUYXJnZXQgJEUKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ2ZpbGUnIC1hbmQgW3N0cmluZ10kby52YWx1ZSAtZXEgJHRhcmdldCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtc3RvcmFnZV9tb3ZlLWtlZXAoJEUsICRTdGVwLCAkWCkgewogICAgJHRhcmdldCA9IEdldC1UeERpc2tUYXJnZXQgJEUKICAgIGlmIChAKCRFLm91dHB1dHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnZhbHVlIC1lcSAkdGFyZ2V0IC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtZXEgJ3Byb21vdGVkJyB9KS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQojIGNsdXN0ZXJfdm1fbW92ZV9zdG9yYWdlIG9ubHk6IHRoZSBjbHVzdGVyJ3MgY29uZmlndXJhdGlvbiByZXNvdXJjZSByZWFkcyB3aGVyZSB0aGUgbWFjaGluZSdzIGZpbGVzIGFyZSBub3cuCmZ1bmN0aW9uIEludm9rZS1TdGVwLXN0b3JhZ2VfbW92ZS1jbHVzdGVyX3JlZnJlc2goJEUsICRTdGVwLCAkWCkgewogICAgJG51bGwgPSBVcGRhdGUtQ2x1c3RlclZpcnR1YWxNYWNoaW5lQ29uZmlndXJhdGlvbiAtVk1JZCAoW2d1aWRdKEdldC1UeFBhcmFtICRFICd2bUlkJykpIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtc3RvcmFnZV9tb3ZlLWNsdXN0ZXJfcmVmcmVzaCgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAnbm90ZG9uZScgfQpmdW5jdGlvbiBHZXQtU2FmZS1zdG9yYWdlX21vdmUoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdzdG9yYWdlX21vdmUubW92ZSc7IHRleHQgPSAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgY2hhbmdlZCB1bnRpbCBIeXBlci1WIHJlcG9ydHMgdGhlIG1vdmUgZG9uZTogaXRzIGZpbGVzIGFyZSBpbiB0aGUgb2xkIGZvbGRlciBvciBpbiB0aGUgbmV3IG9uZS4gUmVzdW1lIGxvb2tzIGF0IHdoaWNoLCBhbmQgZmluaXNoZXMgdGhlIG1vdmUgaWYgaXQgaXMgbm90IHlldCBkb25lLicgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIGltcG9ydDogdm1faW1wb3J0LiBTdGVwcyBkZWZpbmUgKGEgcGxhbm5lZCBWTSBmcm9tIHRoZSBjb25maWd1cmF0aW9uKSwgY2hlY2tfZGlza3MsIGFkYXB0ZXJzLCByZWFsaXplLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4UGxhbm5lZE9mKCRFKSB7CiAgICAkaWQgPSBHZXQtVHhPdXRwdXRWYWx1ZSAkRSAncGxhbm5lZFZtJwogICAgaWYgKCRpZCAtZXEgJycpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGVyZSBpcyBubyBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBmb3IgdGhpcyBpbXBvcnQuJyB9CiAgICAkcGxhbm5lZCA9IEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkcGxhbm5lZCkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICByZXR1cm4gJHBsYW5uZWQKfQojIEdpdmVzIGEgcGxhbm5lZCBWTSB0aGUgZm9sZGVyIGl0IHdhcyBpbXBvcnRlZCBmcm9tIChvciBjb3BpZWQgaW50bykgZm9yIGl0cyBjb25maWd1cmF0aW9uLCBjaGVja3BvaW50cyBhbmQgcGFnaW5nIGZpbGUsIGFzIEltcG9ydC1WTQojIC1SZWdpc3RlciBkb2VzLiBIeXBlci1WIHB1dHMgdGhlbSBpbiB0aGUgY29tcHV0ZXIncyBkZWZhdWx0IGZvbGRlciBvdGhlcndpc2UsIGFuZCBrZWVwcyB0aGUgc291cmNlIGNvbXB1dGVyJ3MgcGF0aHMgZm9yIHRoZSBsYXN0IHR3by4KZnVuY3Rpb24gU2V0LVR4Um9vdHMoJFBsYW5uZWQsIFtzdHJpbmddJFJvb3QpIHsKICAgICRzZXR0aW5ncyA9IEdldC1UeFNldHRpbmdzICRQbGFubmVkCiAgICAkc2V0dGluZ3MuQ29uZmlndXJhdGlvbkRhdGFSb290ID0gJFJvb3QKICAgICRzZXR0aW5ncy5TbmFwc2hvdERhdGFSb290ID0gJFJvb3QKICAgICRzZXR0aW5ncy5Td2FwRmlsZURhdGFSb290ID0gJFJvb3QKICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgKEdldC1UeFNlcnZpY2UpIC1NZXRob2ROYW1lIE1vZGlmeVN5c3RlbVNldHRpbmdzIC1Bcmd1bWVudHMgQHsgU3lzdGVtU2V0dGluZ3MgPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkc2V0dGluZ3MpIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDYwCiAgICBpZiAoJG51bGwgLW5lICR3KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIGNvdWxkIG5vdCBnaXZlIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpdHMgZm9sZGVyLicgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pbXBvcnQtZGVmaW5lKCRFLCAkU3RlcCwgJFgpIHsKICAgICRpZCA9IEdldC1UeE91dHB1dFZhbHVlICRFICdwbGFubmVkVm0nCiAgICBpZiAoJGlkIC1uZSAnJyAtYW5kICRudWxsIC1uZSAoR2V0LVR4U3lzdGVtICRpZCAnTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0nKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnQtZGVmaW5lKCRFLCAkU3RlcCwgJFgpIHsKICAgICR2bWN4ID0gR2V0LVR4UGFyYW0gJEUgJ3ZtY3gnCiAgICAkcm9vdCA9IEdldC1UeFBhcmFtICRFICdyb290JwogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkdm1jeCkgLW5lICcnIC1vciAoR2V0LVBhdGhSZWFzb24gJHJvb3QpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHZtY3ggLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNvbmZpZ3VyYXRpb24gZmlsZSBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICAkbmV3SWQgPSAoKEdldC1UeFBhcmFtICRFICdtb2RlJykgLWVxICduZXdJZCcpCiAgICAjIEEga2VwdCBJRCBpcyB0aGUgY29uZmlndXJhdGlvbiBmaWxlJ3MgbmFtZSwgc28gdGhlIHBsYW5uZWQgVk0gaXMgam91cm5hbGVkIGJlZm9yZSBpdCBleGlzdHMuIEEgbmV3IElEIGlzIGtub3duIG9ubHkgb25jZSBpdCBkb2VzLgogICAgJGV4cGVjdCA9ICcnCiAgICBpZiAoLW5vdCAkbmV3SWQpIHsKICAgICAgICAkZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJHZtY3gpLCBbcmVmXSRnKSkgeyAkZXhwZWN0ID0gJGcuVG9TdHJpbmcoKSB9CiAgICB9CiAgICBpZiAoJGV4cGVjdCAtbmUgJycpIHsKICAgICAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAncGxhbm5lZFZtJyAkZXhwZWN0IDAgJHRydWUgJG51bGwKICAgICAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgIH0KICAgICRwbGFubmVkID0gSW1wb3J0LVR4UGxhbm5lZCAkdm1jeCAoSm9pbi1QYXRoICRyb290ICdTbmFwc2hvdHMnKSAkbmV3SWQKICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKQogICAgaWYgKCRpZCAtbmUgJGV4cGVjdCkgewogICAgICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdwbGFubmVkVm0nICRpZCAwICR0cnVlICRudWxsCiAgICAgICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICB9CiAgICBpZiAoLW5vdCAoW3N0cmluZ10kcGxhbm5lZC5FbGVtZW50TmFtZSkuRXF1YWxzKChHZXQtVHhQYXJhbSAkRSAndm1OYW1lJyksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsKICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAkaWQpIHsgU2V0LVR4T3V0cHV0c0dvbmUgJEUgJ3BsYW5uZWRWbScgfQogICAgICAgIFN0b3AtVHhDaGFuZ2VkCiAgICB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnQtY2hlY2tfZGlza3MoJEUsICRTdGVwLCAkWCkgewogICAgJHBsYW5uZWQgPSBHZXQtVHhQbGFubmVkT2YgJEUKICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKQogICAgJHJvb3QgPSBHZXQtVHhQYXJhbSAkRSAncm9vdCcKICAgICRzZXR0aW5ncyA9IEdldC1UeFNldHRpbmdzICRwbGFubmVkCiAgICAkZnUgPSBHZXQtVm1GaWxlVXNlIEAoJHJvb3QpCiAgICAkYmFkID0gR2V0LVR4QmFkRGlzayAoUmVzb2x2ZS1UeERpc2tzICRzZXR0aW5ncyAkcm9vdCAkZnUgJGlkICRmYWxzZSkKICAgIGlmICgkbnVsbCAtbmUgJGJhZCkgewogICAgICAgICMgQSBjb25maWd1cmF0aW9uIHRoYXQgbmFtZXMgYSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlciBpcyBuZXZlciB1c2VkOiB0aGUgcGxhbm5lZCBWTSBpcyBkZXN0cm95ZWQsIG5vdGhpbmcgaXMgcmVnaXN0ZXJlZC4KICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAkaWQpIHsgU2V0LVR4T3V0cHV0c0dvbmUgJEUgJ3BsYW5uZWRWbScgfQogICAgICAgIFN0b3AtVHhEaXNrT3V0c2lkZSAkYmFkCiAgICB9CiAgICAkbnVsbCA9IFJlc29sdmUtVHhEaXNrcyAkc2V0dGluZ3MgJHJvb3QgJGZ1ICRpZCAkdHJ1ZQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LWFkYXB0ZXJzKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwbGFubmVkID0gR2V0LVR4UGxhbm5lZE9mICRFCiAgICAkc2V0dGluZ3MgPSBHZXQtVHhTZXR0aW5ncyAkcGxhbm5lZAogICAgJG51bGwgPSBTZXQtVHhBZGFwdGVycyAkc2V0dGluZ3MgKEdldC1UeFBhcmFtICRFICdzd2l0Y2hJZCcpICR0cnVlCiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0LXJlYWxpemUoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ3BsYW5uZWRWbScKICAgIGlmICgkaWQgLW5lICcnIC1hbmQgJG51bGwgLW5lIChHZXQtVHhTeXN0ZW0gJGlkICdNc3ZtX0NvbXB1dGVyU3lzdGVtJykgLWFuZCAkbnVsbCAtZXEgKEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJykpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LXJlYWxpemUoJEUsICRTdGVwLCAkWCkgewogICAgJHBsYW5uZWQgPSBHZXQtVHhQbGFubmVkT2YgJEUKICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKQogICAgJGl0ZW1zID0gQChUZXN0LVR4UGxhbm5lZCAkcGxhbm5lZCkKICAgIGlmICgkaXRlbXMuQ291bnQgLWd0IDApIHsgU3RvcC1UeEluY29tcGF0aWJsZSAoW3N0cmluZ10kaXRlbXNbMF0ubWVzc2FnZSkgfQogICAgIyBMYXN0LCBzbyB0aGF0IHRoZSBmb2xkZXIgb2YgdGhlIGV4cG9ydCBpcyB3cml0dGVuIHRvIGJ5IHRoZSByZWdpc3RyYXRpb24gb25seTogYW4gaW1wb3J0IHRoYXQgaXMgc3RvcHBlZCBiZWZvcmUgdGhpcyBsZWF2ZXMgaXQgYXMgaXQgd2FzLgogICAgU2V0LVR4Um9vdHMgJHBsYW5uZWQgKEdldC1UeFBhcmFtICRFICdyb290JykKICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICd2bScgJGlkIDMgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgKEdldC1UeFNlcnZpY2UpIC1NZXRob2ROYW1lIFJlYWxpemVQbGFubmVkU3lzdGVtIC1Bcmd1bWVudHMgQHsgUGxhbm5lZFN5c3RlbSA9ICRwbGFubmVkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbaW50XSRyLlJldHVyblZhbHVlIC1lcSAwKSB7IHJldHVybiBAeyBkb25lID0gJHRydWUgfSB9CiAgICBpZiAoW2ludF0kci5SZXR1cm5WYWx1ZSAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgKFtpbnRdJHIuUmV0dXJuVmFsdWUpIH0KICAgIHJldHVybiBAeyBqb2JJZCA9IChHZXQtVHhKb2JJZCAkcik7IGpvYktpbmQgPSAndm1tcycgfQp9CiMgUm9sbCBiYWNrOiB0aGUgcGxhbm5lZCBWTSBpcyBkZXN0cm95ZWQgKG9ubHkgYSBwbGFubmVkIFZNLCBieSBpdHMgSUQpLiBBIHZpcnR1YWwgbWFjaGluZSB0aGF0IHdhcyByZWFsaXplZCBpcyBuZXZlciB0b3VjaGVkLgpmdW5jdGlvbiBVbmRvLWRlc3Ryb3lfcGxhbm5lZCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAncGxhbm5lZFZtJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAoW3N0cmluZ10kby52YWx1ZSkpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScgfSBlbHNlIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgY291bGQgbm90IHJlbW92ZSB0aGUgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtaW1wb3J0KCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICAkbmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRTdGVwKSB7ICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lIH0KICAgICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkICh1bnJlZ2lzdGVyZWQpIHZpcnR1YWwgbWFjaGluZSBtYXkgZXhpc3Q6IFJlc3VtZSBtYWtlcyBpdCBhZ2FpbiwgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJwogICAgaWYgKCRuYW1lIC1lcSAnY2hlY2tfZGlza3MnKSB7ICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBleGlzdHMsIGFuZCBpdHMgZGlza3MgYXJlIGJlaW5nIGNoZWNrZWQuIFJlc3VtZSBnb2VzIG9uOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgIGlmICgkbmFtZSAtZXEgJ2FkYXB0ZXJzJykgeyAkdGV4dCA9ICdOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIEEgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgZXhpc3RzIHdpdGggaXRzIGRpc2tzIGNoZWNrZWQsIGFuZCBpdHMgbmV0d29yayBhZGFwdGVycyBhcmUgYmVpbmcgc2V0LiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJyB9CiAgICBpZiAoJG5hbWUgLWVxICdyZWFsaXplJykgeyAkdGV4dCA9ICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIGJlaW5nIHJlZ2lzdGVyZWQuIFJlc3VtZSBjaGVja3Mgd2hldGhlciBpdCBpcyBhbmQgZmluaXNoZXM7IFJvbGwgYmFjayByZW1vdmVzIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpZiBpdCBpcyBub3QgcmVnaXN0ZXJlZCB5ZXQuJyB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaW1wb3J0LicgKyAkbmFtZTsgdGV4dCA9ICR0ZXh0IH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBpc29fZmV0Y2g6IGlzb19mZXRjaCAoV1AtSSkuIFN0ZXBzOiBkb3dubG9hZCAoYSBCSVRTIGpvYiB3cml0ZXMgdGhlIGltYWdlIGludG8gYSBwYXJ0aWFsIGZpbGUgaW4gYSBzdGFnaW5nIGZvbGRlciBvZiBpdHMgb3duKSwgY29tcGxldGUKIyAodGhlIGpvYiBpcyBmaW5pc2hlZCwgYnkgaXRzIElEKSwgaGFzaCAodGhlIFNIQS0yNTYgb2YgdGhlIHBhcnRpYWwgZmlsZSwgaW4gYSB3b3JrIHRhc2spLCBwcm9tb3RlICh0aGUgY2hlY2tlZCBmaWxlIGlzIHJlbmFtZWQgdG8gaXRzIG5hbWUpLgojIFRoZSBJRCBvZiB0aGUgQklUUyBqb2IgaXMgd3JpdHRlbiBkb3duLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcsIGFuZCBpdCBpcyB0aGUgb25seSB3YXkgdGhlIGpvYiBpcyBmb3VuZCBhZ2FpbjogbmV2ZXIgYnkKIyBuYW1lIG9yIGJ5IHBvc2l0aW9uLiBBIGpvYiB0aGF0IGNhbm5vdCBiZSBmb3VuZCBpcyBub3QgImZhaWxlZCIgYW5kIG5vdCAiZG9uZSI6IHRoZSBzdGVwIGlzIGludGVycnVwdGVkIGFuZCBhIHBlcnNvbiBkZWNpZGVzLiBUaGUgaW1hZ2UgaGFzCiMgaXRzIG5hbWUgb25seSBhZnRlciBpdHMgU0hBLTI1NiBtYXRjaGVkIHRoZSBvbmUgdGhlIHJlcXVlc3QgY2FycmllZDsgdGhlIHN0YXRlIG9mIGEgam9iIGFsb25lIG5ldmVyIG1ha2VzIGl0IHJlYWR5LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LUlzb0ZpbmFsKCRFKSB7IHJldHVybiAoR2V0LVR4UGFyYW0gJEUgJ3BhdGgnKSB9CmZ1bmN0aW9uIEdldC1Jc29QYXJ0T2YoJEUpIHsgcmV0dXJuIChHZXQtSXNvUGFydFBhdGggKEdldC1Jc29GaW5hbCAkRSkgKFtzdHJpbmddJEUub3BJZCkpIH0KZnVuY3Rpb24gQWRkLUlzb091dHB1dE9uY2UoJEUsIFtzdHJpbmddJEtpbmQsIFtzdHJpbmddJFZhbHVlLCBbaW50XSRTdGVwKSB7CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQgLWFuZCBbc3RyaW5nXSRvLnZhbHVlIC1lcSAkVmFsdWUgLWFuZCBbc3RyaW5nXSRvLnN0YXRlIC1uZSAnZ29uZScpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICRLaW5kICRWYWx1ZSAkU3RlcCAkdHJ1ZSAkbnVsbAp9CiMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZTsgdGhhdCBpcyAtMSBoZXJlLCBhbmQgbmV2ZXIgYW4gb3ZlcmZsb3cgb2YgYSBbbG9uZ10uCmZ1bmN0aW9uIENvbnZlcnRUby1Jc29CeXRlcygkVmFsdWUpIHsKICAgICR1ID0gW3VpbnQ2NF0wCiAgICB0cnkgeyAkdSA9IFt1aW50NjRdJFZhbHVlIH0gY2F0Y2ggeyByZXR1cm4gW2xvbmddLTEgfQogICAgaWYgKCR1IC1ndCBbdWludDY0XVtsb25nXTo6TWF4VmFsdWUpIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIHJldHVybiBbbG9uZ10kdQp9CiMgVGFrZXMgYXdheSB3aGF0IGFuIGltYWdlIGRvd25sb2FkIG1hZGUsIGJ5IHRoZSBJRCB3cml0dGVuIGRvd24gZm9yIGl0OiB0aGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFuZCBpdHMgZm9sZGVyICh0aGUgcm9sbGJhY2sgb2YgdGhlIGRvd25sb2FkIHN0ZXAsIHdpdGgKIyB0aGUgSURzIHRoZSBqb3VybmFsIGtlcHQpLiBBIGZhaWx1cmUgb2YgaXQgaXMgbm90IGhpZGRlbiBieSBhIHJlZnVzYWwgdGhhdCBmb2xsb3dzOiB0aGUgcmVmdXNhbCBpcyB0aGUgYW5zd2VyLCBSb2xsIGJhY2sgZmluaXNoZXMgdGhlIHJlc3QuCmZ1bmN0aW9uIFJlbW92ZS1Jc29QYXJ0aWFsKCRFKSB7CiAgICAkaWRzID0gJG51bGwKICAgICRyYXcgPSBHZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kRS5vcElkKSAnaWRzJwogICAgaWYgKCRudWxsIC1uZSAkcmF3IC1hbmQgW3N0cmluZ10kcmF3IC1uZSAnJykgeyAkaWRzID0gQChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW3N0cmluZ10kcmF3KSkgfQogICAgdHJ5IHsgVW5kby1kZWxldGVfaXNvX3BhcnQgJEUgJG51bGwgJGlkcyB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBUaGUgc2l6ZSBjYXAgb2YgdGhlIGRvd25sb2FkIHN0ZXAsIHJlYWQgYnkgdGhlIHJ1bm5lciB3aGlsZSB0aGUgam9iIGdvZXMgKG9wdC1pbjogb25seSBhIHN0ZXAgd2l0aCBhIEdldC1DYXAtPGtpbmQ+LTxzdGVwPiBmdW5jdGlvbiBoYXMgb25lKS4gQWJvdmUgaXQgdGhlCiMgam9iIGlzIGNhbmNlbGxlZCBhbmQgdGhlIHBhcnRpYWwgZmlsZSByZW1vdmVkIGF0IG9uY2UsIG5vdCBhdCB0aGUgZW5kOyBhIGpvYiB0aGF0IHNlbmRzIGJ5dGVzIGFuZCBuZXZlciBzYXlzIGhvdyBtYW55IHRoZXJlIHdpbGwgYmUgaXMgc3RvcHBlZCB0aGUgc2FtZSB3YXkuCmZ1bmN0aW9uIEdldC1DYXAtaXNvX2ZldGNoLWRvd25sb2FkKCRFLCAkU3RlcCwgJFgpIHsKICAgICRsaW0gPSBHZXQtSXNvTGltaXRzCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgbWF4ID0gW2xvbmddJGxpbS5tYXhCeXRlcwogICAgICAgIGNvZGUgPSAnaXNvX3Rvb19sYXJnZScKICAgICAgICB0ZXh0ID0gJ1RoZSBkb3dubG9hZCBpcyBsYXJnZXIgdGhhbiB0aGUgc2l6ZSBhbGxvd2VkLCBzbyBpdCB3YXMgc3RvcHBlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgICAgIHVua25vd25Db2RlID0gJ2lzb19zaXplX3Vua25vd24nCiAgICAgICAgdW5rbm93blRleHQgPSAnVGhlIHNlcnZlciBkaWQgbm90IHNheSBob3cgbGFyZ2UgdGhlIGZpbGUgaXMsIHNvIHRoZSBkb3dubG9hZCB3YXMgc3RvcHBlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQp9CiMgVGVsbHMgYSBCSVRTIGpvYiAoYnkgaXRzIElEKSB0byByZWZ1c2UgZXZlcnkgcmVkaXJlY3Q6IElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zOjpTZXRTZWN1cml0eUZsYWdzIHdpdGggQkdfSFRUUF9SRURJUkVDVF9QT0xJQ1lfRElTQUxMT1cgKDB4MjAwIG9mCiMgdGhlIHJlZGlyZWN0IG1hc2sgMHg3MDApLCB0aGVuIHJlYWRzIHRoZSBmbGFncyBiYWNrLiAkdHJ1ZSBvbmx5IHdoZW4gdGhlIHJlYWQtYmFjayBzYXlzIGl0IGlzIHNldC4gQklUUyBoYXMgbm8gY21kbGV0IGZvciB0aGlzOyB0aGUgaW50ZXJmYWNlIGlzIG5vdAojIElEaXNwYXRjaCwgc28gaXQgaXMgZGVjbGFyZWQgYmVsb3cgKHRoZSBvcmRlciBvZiB0aGUgbWV0aG9kcyBpcyB0aGUgb3JkZXIgb2YgdGhlIGludGVyZmFjZSdzIHRhYmxlLCBhbmQgdGhlIG9uZXMgYmVmb3JlIFNldFNlY3VyaXR5RmxhZ3MgYXJlIHBsYWNlaG9sZGVycykuCiMgQSBmYWlsdXJlIG9mIGFueSBjYWxsIGlzIGFuIGV4Y2VwdGlvbiwgd2hpY2ggdGhlIGRvd25sb2FkIHN0ZXAgdHJlYXRzIGFzICJub3Qgc2V0Ii4gTk9UIHByb3ZlbiBvbiBhIHJlYWwgaG9zdCB5ZXQgKHRoZSBzdGFuZC1pbnMgcmVwbGFjZSB0aGlzIGZ1bmN0aW9uKS4KZnVuY3Rpb24gU2V0LUlzb0JpdHNOb1JlZGlyZWN0KFtzdHJpbmddJEpvYklkKSB7CiAgICBpZiAoLW5vdCAoJ0Vhc3lSbW0uQml0c0h0dHAnIC1hcyBbdHlwZV0pKSB7CiAgICAgICAgQWRkLVR5cGUgLVR5cGVEZWZpbml0aW9uIEAnCnVzaW5nIFN5c3RlbTsKdXNpbmcgU3lzdGVtLlJ1bnRpbWUuSW50ZXJvcFNlcnZpY2VzOwpuYW1lc3BhY2UgRWFzeVJtbSB7CiAgICBbQ29tSW1wb3J0LCBHdWlkKCI1Q0UzNEMwRC0wREM5LTRDMUYtODk3Qy1EQUExQjc4Q0VFN0MiKSwgSW50ZXJmYWNlVHlwZShDb21JbnRlcmZhY2VUeXBlLkludGVyZmFjZUlzSVVua25vd24pXQogICAgaW50ZXJmYWNlIElCYWNrZ3JvdW5kQ29weU1hbmFnZXIgewogICAgICAgIHZvaWQgQ3JlYXRlSm9iKFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5MUFdTdHIpXSBzdHJpbmcgZGlzcGxheU5hbWUsIGludCB0eXBlLCBvdXQgR3VpZCBqb2JJZCwgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLklVbmtub3duKV0gb3V0IG9iamVjdCBqb2IpOwogICAgICAgIHZvaWQgR2V0Sm9iKHJlZiBHdWlkIGpvYklkLCBbTWFyc2hhbEFzKFVubWFuYWdlZFR5cGUuSVVua25vd24pXSBvdXQgb2JqZWN0IGpvYik7CiAgICAgICAgdm9pZCBFbnVtSm9icyhpbnQgZmxhZ3MsIFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5JVW5rbm93bildIG91dCBvYmplY3Qgam9icyk7CiAgICAgICAgdm9pZCBHZXRFcnJvckRlc2NyaXB0aW9uKGludCBocmVzdWx0LCBpbnQgbGFuZ3VhZ2VJZCwgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLkxQV1N0cildIG91dCBzdHJpbmcgdGV4dCk7CiAgICB9CiAgICBbQ29tSW1wb3J0LCBHdWlkKCJGMUJEMTA3OS05RjAxLTRCREMtODAzNi1GMDlCNzAwOTUwNjYiKSwgSW50ZXJmYWNlVHlwZShDb21JbnRlcmZhY2VUeXBlLkludGVyZmFjZUlzSVVua25vd24pXQogICAgaW50ZXJmYWNlIElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zIHsKICAgICAgICB2b2lkIFNldENsaWVudENlcnRpZmljYXRlQnlJRCgpOwogICAgICAgIHZvaWQgU2V0Q2xpZW50Q2VydGlmaWNhdGVCeU5hbWUoKTsKICAgICAgICB2b2lkIFJlbW92ZUNsaWVudENlcnRpZmljYXRlKCk7CiAgICAgICAgdm9pZCBHZXRDbGllbnRDZXJ0aWZpY2F0ZSgpOwogICAgICAgIHZvaWQgU2V0Q3VzdG9tSGVhZGVycygpOwogICAgICAgIHZvaWQgR2V0Q3VzdG9tSGVhZGVycygpOwogICAgICAgIHZvaWQgU2V0U2VjdXJpdHlGbGFncyh1aW50IGZsYWdzKTsKICAgICAgICB2b2lkIEdldFNlY3VyaXR5RmxhZ3Mob3V0IHVpbnQgZmxhZ3MpOwogICAgfQogICAgcHVibGljIHN0YXRpYyBjbGFzcyBCaXRzSHR0cCB7CiAgICAgICAgcHVibGljIHN0YXRpYyB1aW50IERpc2FsbG93UmVkaXJlY3RzKHN0cmluZyBqb2JJZCkgewogICAgICAgICAgICBUeXBlIHQgPSBUeXBlLkdldFR5cGVGcm9tQ0xTSUQobmV3IEd1aWQoIjQ5OTFEMzRCLTgwQTEtNDI5MS04M0I2LTMzMjgzNjZCOTA5NyIpKTsKICAgICAgICAgICAgSUJhY2tncm91bmRDb3B5TWFuYWdlciBtZ3IgPSAoSUJhY2tncm91bmRDb3B5TWFuYWdlcilBY3RpdmF0b3IuQ3JlYXRlSW5zdGFuY2UodCk7CiAgICAgICAgICAgIEd1aWQgaWQgPSBuZXcgR3VpZChqb2JJZCk7CiAgICAgICAgICAgIG9iamVjdCBqb2I7CiAgICAgICAgICAgIG1nci5HZXRKb2IocmVmIGlkLCBvdXQgam9iKTsKICAgICAgICAgICAgSUJhY2tncm91bmRDb3B5Sm9iSHR0cE9wdGlvbnMgaHR0cCA9IChJQmFja2dyb3VuZENvcHlKb2JIdHRwT3B0aW9ucylqb2I7CiAgICAgICAgICAgIHVpbnQgZmxhZ3M7CiAgICAgICAgICAgIGh0dHAuR2V0U2VjdXJpdHlGbGFncyhvdXQgZmxhZ3MpOwogICAgICAgICAgICBmbGFncyA9IChmbGFncyAmIH4weDA3MDB1KSB8IDB4MDIwMHU7CiAgICAgICAgICAgIGh0dHAuU2V0U2VjdXJpdHlGbGFncyhmbGFncyk7CiAgICAgICAgICAgIHVpbnQgbm93OwogICAgICAgICAgICBodHRwLkdldFNlY3VyaXR5RmxhZ3Mob3V0IG5vdyk7CiAgICAgICAgICAgIHJldHVybiBub3c7CiAgICAgICAgfQogICAgfQp9CidACiAgICB9CiAgICAkZmxhZ3MgPSBbdWludDMyXVtFYXN5Um1tLkJpdHNIdHRwXTo6RGlzYWxsb3dSZWRpcmVjdHMoJEpvYklkKQogICAgcmV0dXJuICgoJGZsYWdzIC1iYW5kIDB4MDcwMCkgLWVxIDB4MDIwMCkKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtZG93bmxvYWQoJEUsICRTdGVwLCAkWCkgewogICAgJGZpbmFsID0gR2V0LUlzb0ZpbmFsICRFCiAgICAkd2h5ID0gR2V0LUlzb1RhcmdldFJlYXNvbiAoR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsVXJsJykKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3VybF9yZWZ1c2VkJyAkd2h5IH0KICAgICR3aHkgPSBHZXQtSXNvTmFtZVJlYXNvbiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZpbmFsKSkKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAkd2h5IH0KICAgICRmb2xkZXIgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmaW5hbCkKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZvbGRlcikgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGZvbGRlciBmb3IgdGhlIGltYWdlIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4nIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZmlsZSBvZiB0aGF0IG5hbWUgaXMgdGhlcmUgYWxyZWFkeSwgc28gbm90aGluZyB3YXMgZG93bmxvYWRlZC4nIH0KICAgICRzdGFnZSA9IEdldC1Jc29TdGFnZSAkZmluYWwgKFtzdHJpbmddJEUub3BJZCkKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQpIHsgU3RvcC1XaXRoICdzdGFnaW5nX3BhdGgnICdBIHBhcnRpYWwgZmlsZSBvZiB0aGlzIGRvd25sb2FkIGlzIHN0aWxsIHRoZXJlLiBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgICMgQSBqb2Igb2YgYW4gZWFybGllciB0cnkgdGhhdCBlbmRlZCBpbiBhbiBlcnJvciBpcyByZW1vdmVkLCBieSB0aGUgSUQgd3JpdHRlbiBkb3duIGZvciBpdCwgYmVmb3JlIGFub3RoZXIgaXMgbWFkZS4gT25lIHRoYXQgc3RpbGwgZ29lcyBpcyBuZXZlcgogICAgIyByZXBsYWNlZDogYSByZXN1bWUgd2F0Y2hlcyBpdCAoUmVzZXQtU3RlcEZvclJlc3VtZSksIGFuZCByZWFjaGluZyB0aGlzIHBvaW50IHdpdGggaXQgdGhlcmUgaXMgYSByZWZ1c2FsLgogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdiaXRzSm9iJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb2xkID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRvLnZhbHVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJG9sZCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJzsgY29udGludWUgfQogICAgICAgIGlmIChbc3RyaW5nXSRvbGQuSm9iU3RhdGUgLWVxICdFcnJvcicgLW9yIFtzdHJpbmddJG9sZC5Kb2JTdGF0ZSAtZXEgJ0NhbmNlbGxlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkb2xkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgICAgIFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnCiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIFN0b3AtSXNvSm9iVW5rbm93biAnQSBkb3dubG9hZCBqb2Igb2YgdGhpcyBvcGVyYXRpb24gaXMgc3RpbGwgdGhlcmUgYW5kIGlzIG5vdCBmaW5pc2hlZC4gSXQgaXMgd2F0Y2hlZCwgbm90IHJlcGxhY2VkLicKICAgIH0KICAgICMgV3JpdHRlbiBkb3duLCBhbmQgc2F2ZWQsIGJlZm9yZSBhbnl0aGluZyBpcyBtYWRlLgogICAgQWRkLUlzb091dHB1dE9uY2UgJEUgJ3N0YWdpbmdGb2xkZXInICRzdGFnZSAwCiAgICBBZGQtSXNvT3V0cHV0T25jZSAkRSAnc3RhZ2VkRmlsZScgJHBhcnQgMAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRzdGFnZSkKICAgICMgQW4gZXJyb3Igb2YgdGhlIGNtZGxldCBpcyBuZXZlciBjb3BpZWQ6IGl0cyB0ZXh0IG1heSBob2xkIHRoZSBhZGRyZXNzICh3aGljaCBpcyBzaG93biBub3doZXJlKSwgc28gb25seSB0aGUga2luZCBvZiB0aGUgZXJyb3IgaXMgc2FpZC4KICAgICRqb2IgPSAkbnVsbAogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsKICAgICAgICAkam9iID0gU3RhcnQtQml0c1RyYW5zZmVyIC1Tb3VyY2UgKEdldC1UeFBhcmFtICRFICdmaW5hbFVybCcpIC1EZXN0aW5hdGlvbiAkcGFydCAtQXN5bmNocm9ub3VzIC1UcmFuc2ZlclR5cGUgRG93bmxvYWQgLVByaW9yaXR5IEZvcmVncm91bmQgLVJldHJ5SW50ZXJ2YWwgNjAgLVJldHJ5VGltZW91dCAzNjAwIC1Qcm94eVVzYWdlIFN5c3RlbURlZmF1bHQgLURpc3BsYXlOYW1lICgnRWFzeVJNTSBpbWFnZSAnICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgkbnVsbCAtZXEgJGpvYikgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHN0YXJ0ZWQgKCcgKyAka2luZCArICcpLicpIH0KICAgICRpZCA9IChbZ3VpZF0kam9iLkpvYklkKS5Ub1N0cmluZygpCiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnYml0c0pvYicgJGlkIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgIyBCSVRTIG1ha2VzIGl0cyBvd24gcmVxdWVzdCBhbmQgZm9sbG93cyBpdHMgb3duIHJlZGlyZWN0cywgb3V0c2lkZSB0aGUgY2hlY2tzIG9mIHRoaXMgc2NyaXB0LiBUaGUgYWRkcmVzcyBpdCB3YXMgZ2l2ZW4gd2FzIHJlYWQgYW5kIHBhc3NlZCB0aG9zZSBjaGVja3M7CiAgICAjIG5vdyB0aGUgam9iIGlzIHRvbGQgdG8gcmVmdXNlIGV2ZXJ5IHJlZGlyZWN0LCBzbyBpdCBjYW5ub3QgYmUgc2VudCBhbnl3aGVyZSBlbHNlLiBUaGUgam9iIGlzIGhlbGQgKHN1c3BlbmRlZCkgd2hpbGUgdGhhdCBpcyBzZXQgYW5kIHJlYWQgYmFjaywgYW5kIGdvZXMKICAgICMgb24gb25seSB3aGVuIGl0IGlzLiBBIGpvYiB0aGF0IGNhbm5vdCBiZSBzZXQgaXMgcmVtb3ZlZCBhbmQgbm90aGluZyBpcyBkb3dubG9hZGVkOiB0aGUgZG93bmxvYWQgbmV2ZXIgcnVucyB3aXRoIHJlZGlyZWN0cyBhbGxvd2VkLgogICAgJHNldCA9ICRmYWxzZQogICAgJHdoeSA9ICd0aGUgZmxhZyB3YXMgbm90IHNldCcKICAgIHRyeSB7CiAgICAgICAgJGhlbGQgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaGVsZCkgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfQogICAgICAgICRudWxsID0gU3VzcGVuZC1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGhlbGQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAkc2V0ID0gKFNldC1Jc29CaXRzTm9SZWRpcmVjdCAkaWQpIC1lcSAkdHJ1ZQogICAgICAgIGlmICgkc2V0KSB7CiAgICAgICAgICAgICRhZ2FpbiA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkYWdhaW4pIHsgdGhyb3cgJ1RoZSBkb3dubG9hZCBqb2Igd2FzIG5vdCBmb3VuZC4nIH0KICAgICAgICAgICAgJG51bGwgPSBSZXN1bWUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRhZ2FpbiAtQXN5bmNocm9ub3VzIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgfQogICAgfSBjYXRjaCB7ICRzZXQgPSAkZmFsc2U7ICR3aHkgPSAkXy5FeGNlcHRpb24uR2V0VHlwZSgpLk5hbWUgfQogICAgaWYgKC1ub3QgJHNldCkgewogICAgICAgICRnb25lID0gJGZhbHNlCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGJhZCA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkYmFkKSB7IFJlbW92ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGJhZCAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ2JpdHNKb2InIC1hbmQgW3N0cmluZ10kby52YWx1ZSAtZXEgJGlkKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnIH0gfQogICAgICAgICAgICAkZ29uZSA9ICR0cnVlCiAgICAgICAgfSBjYXRjaCB7ICRnb25lID0gJGZhbHNlIH0KICAgICAgICBpZiAoJGdvbmUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGNvdWxkIG5vdCBiZSB0b2xkIHRvIHJlZnVzZSByZWRpcmVjdHMsIHNvIGl0IHdhcyByZW1vdmVkIGFuZCBub3RoaW5nIHdhcyBkb3dubG9hZGVkICgnICsgJHdoeSArICcpLicpIH0KICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHRvbGQgdG8gcmVmdXNlIHJlZGlyZWN0cyBhbmQgY291bGQgbm90IGJlIHJlbW92ZWQgKCcgKyAkd2h5ICsgJykuIEl0IGlzIGhlbGQ7IFJvbGwgYmFjayByZW1vdmVzIGl0LicpCiAgICB9CiAgICAjIFRoZSBydW5uZXIgd3JpdGVzIHRoaXMgSUQgaW50byB0aGUgc3RlcCwgZmx1c2hlZCwgYmVmb3JlIGl0IGNhbGxzIHRoZSBzdGVwIHJ1bm5pbmcuCiAgICByZXR1cm4gQHsgam9iSWQgPSAkaWQ7IGpvYktpbmQgPSAnYml0cycgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWlzb19mZXRjaC1jb21wbGV0ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbGltID0gR2V0LUlzb0xpbWl0cwogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICAkaWQgPSBbc3RyaW5nXShHZXQtUHJvcCAoQCgkRS5zdGVwcylbMF0pICdqb2JJZCcpCiAgICBpZiAoJGlkIC1lcSAnJykgeyBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBJRCBvZiB0aGUgZG93bmxvYWQgam9iIHdhcyBub3Qgd3JpdHRlbiBkb3duLCBzbyB0aGUgam9iIGNhbm5vdCBiZSBmb3VuZC4gTm90aGluZyBpcyBhc3N1bWVkOiBSb2xsIGJhY2ssIG9yIHN0YXJ0IHRoZSBkb3dubG9hZCBhZ2Fpbi4nIH0KICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICBpZiAoJG51bGwgLWVxICRqb2IpIHsKICAgICAgICAjIFRoZSBqb2IgbWF5IGhhdmUgYmVlbiBmaW5pc2hlZCBieSBhbiBlYXJsaWVyIHRyeSBvZiB0aGlzIHN0ZXAgYmVmb3JlIHRoZSByZWNvcmQgb2YgaXQgd2FzIHNhdmVkOiB0aGUgZmlsZSBpcyB0aGVuIHRoZXJlLCBhbmQgdGhlIG5leHQgc3RlcCBzdGlsbCBjaGVja3MgaXQuCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpIHsgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9IH0KICAgICAgICBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBkb3dubG9hZCBqb2IgY2Fubm90IGJlIGZvdW5kLCBhbmQgdGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUuIE5vdGhpbmcgaXMgYXNzdW1lZDogUm9sbCBiYWNrLCBvciBzdGFydCB0aGUgZG93bmxvYWQgYWdhaW4uJwogICAgfQogICAgaWYgKFtzdHJpbmddJGpvYi5Kb2JTdGF0ZSAtbmUgJ1RyYW5zZmVycmVkJykgeyBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBkb3dubG9hZCBqb2IgaGFzIG5vdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZSwgd2hpY2ggZG9lcyBub3QgZml0IGEgW2xvbmddOiBpdCBpcyAtMSBoZXJlIChuZXZlciBhbiBleGNlcHRpb24pLCBhbmQgYSBzaXplIHRoYXQgd2FzIG5ldmVyIHNhaWQgaXMKICAgICMgbm90IGEgc2l6ZSB0aGF0IGNhbiBiZSBjaGVja2VkIGFnYWluc3QgdGhlIGNhcCwgc28gdGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSBhcmUgcmVtb3ZlZC4KICAgICR0b3RhbCA9IENvbnZlcnRUby1Jc29CeXRlcyAkam9iLkJ5dGVzVG90YWwKICAgICRnb3QgPSBDb252ZXJ0VG8tSXNvQnl0ZXMgJGpvYi5CeXRlc1RyYW5zZmVycmVkCiAgICBpZiAoJHRvdGFsIC1sdCAwIC1vciAkZ290IC1sdCAwKSB7CiAgICAgICAgUmVtb3ZlLUlzb1BhcnRpYWwgJEUKICAgICAgICBTdG9wLVdpdGggJ2lzb19zaXplX3Vua25vd24nICdUaGUgc2l6ZSBvZiB0aGUgZG93bmxvYWQgd2FzIG5ldmVyIHNhaWQsIHNvIGl0IGNhbm5vdCBiZSBjaGVja2VkIGFnYWluc3QgdGhlIHNpemUgYWxsb3dlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQogICAgaWYgKCR0b3RhbCAtZ3QgJGxpbS5tYXhCeXRlcyAtb3IgJGdvdCAtZ3QgJGxpbS5tYXhCeXRlcykgewogICAgICAgIFJlbW92ZS1Jc29QYXJ0aWFsICRFCiAgICAgICAgU3RvcC1XaXRoICdpc29fdG9vX2xhcmdlJyAnVGhlIGRvd25sb2FkIGlzIGxhcmdlciB0aGFuIHRoZSBzaXplIGFsbG93ZWQsIHNvIGl0IHdhcyBub3QgZmluaXNoZWQuIFRoZSBqb2IgYW5kIHRoZSBwYXJ0aWFsIGZpbGUgd2VyZSByZW1vdmVkLicKICAgIH0KICAgICMgVGhlIHRleHQgb2YgYW4gZXJyb3Igb2YgdGhpcyBjbWRsZXQgaXMgbm90IGNvcGllZCBlaXRoZXIgKHRoZSBqb2Iga25vd3MgdGhlIGFkZHJlc3MpLgogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsgQ29tcGxldGUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgka2luZCAtbmUgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGNvdWxkIG5vdCBiZSBmaW5pc2hlZCAoJyArICRraW5kICsgJykuJykgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgZG93bmxvYWQgam9iIGZpbmlzaGVkLCBidXQgdGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUuJyB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtaGFzaCgkRSwgJFN0ZXAsICRYKSB7CiAgICByZXR1cm4gQHsgd29yayA9IEB7IG5hbWUgPSAnaGFzaCcgfSB9Cn0KIyBSdW5zIGluIGEgd29yayB0YXNrOiB0aGUgU0hBLTI1NiBvZiB0aGUgd2hvbGUgcGFydGlhbCBmaWxlLCBjb21wYXJlZCB3aXRoIHRoZSBvbmUgdGhlIHJlcXVlc3QgY2FycmllZC4gQSBmaWxlIHRoYXQgaXMgbm90IHRoZSBvbmUgYXNrZWQgZm9yIGlzIG9mIG5vIHVzZQojIHRvIGFueW9uZSBhbmQgaXMgZGVsZXRlZCBhdCBvbmNlLCB0aHJvdWdoIHRoZSBtb2R1bGUncyBvbmUgZGVsZXRpbmcgaGVscGVyOyB0aGUgc3RlcCB0aGVuIGVuZHMgdGhlIG9wZXJhdGlvbiAob25GYWlsIGVuZCkuCmZ1bmN0aW9uIFdvcmstaXNvX2ZldGNoLWhhc2goJEUsICRTdGVwLCAkWCkgewogICAgJGxpbSA9IEdldC1Jc29MaW1pdHMKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUgdG8gYmUgY2hlY2tlZC4nIH0KICAgICRpdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRwYXJ0IC1Gb3JjZQogICAgaWYgKFtsb25nXSRpdGVtLkxlbmd0aCAtbGUgMCkgeyBTdG9wLUlzb0hhc2hNaXNtYXRjaCAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBlbXB0eS4nIH0KICAgIGlmIChbbG9uZ10kaXRlbS5MZW5ndGggLWd0ICRsaW0ubWF4Qnl0ZXMpIHsgU3RvcC1XaXRoICdpc29fdG9vX2xhcmdlJyAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBsYXJnZXIgdGhhbiB0aGUgc2l6ZSBhbGxvd2VkLicgfQogICAgJHdhbnQgPSAoR2V0LVR4UGFyYW0gJEUgJ3NoYTI1NicpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGdvdCA9IEdldC1UeFNoYTI1NiAkcGFydAogICAgaWYgKCRnb3QgLW5lICR3YW50KSB7CiAgICAgICAgJGdvbmUgPSBSZW1vdmUtRmlsZVNhZmVseSAkcGFydCAkbnVsbAogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgKEdldC1Jc29TdGFnZSAoR2V0LUlzb0ZpbmFsICRFKSAoW3N0cmluZ10kRS5vcElkKSkKICAgICAgICBpZiAoJGdvbmUub2spIHsgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZGVkIGZpbGUgaXMgbm90IHRoZSBvbmUgdGhhdCB3YXMgYXNrZWQgZm9yOiBpdHMgU0hBLTI1NiBpcyBkaWZmZXJlbnQuIFRoZSBmaWxlIHdhcyBkZWxldGVkLicgfQogICAgICAgIFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgZG93bmxvYWRlZCBmaWxlIGlzIG5vdCB0aGUgb25lIHRoYXQgd2FzIGFza2VkIGZvcjogaXRzIFNIQS0yNTYgaXMgZGlmZmVyZW50LiBUaGUgZmlsZSBpcyBrZXB0IGluIGl0cyBwYXJ0aWFsIGZvbGRlcjsgaXQgaXMgbmV2ZXIgdXNlZC4nCiAgICB9CiAgICByZXR1cm4gQHsgc2hhMjU2ID0gJGdvdDsgc2l6ZUJ5dGVzID0gW2xvbmddJGl0ZW0uTGVuZ3RoOyBsYXN0V3JpdGVUaWNrcyA9IFtsb25nXSRpdGVtLkxhc3RXcml0ZVRpbWVVdGMuVGlja3MgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pc29fZmV0Y2gtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgIGlmICgoR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZpbGUnKSAtZXEgJGZpbmFsIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsIC1QYXRoVHlwZSBMZWFmKSAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggKEdldC1Jc29QYXJ0T2YgJEUpKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgJHdhbnQgPSAoR2V0LVR4UGFyYW0gJEUgJ3NoYTI1NicpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgIyBOZXZlciByZWFkeSBmcm9tIHRoZSBqb2IncyBzdGF0ZTogb25seSBhIGhhc2ggdGhhdCB3YXMgY29tcHV0ZWQsIGFuZCB0aGF0IG1hdGNoZWQsIGFuZCBhIGZpbGUgdGhhdCBpcyB0aGUgb25lIGl0IHdhcyBjb21wdXRlZCBvbi4KICAgICRjaGVja2VkID0gR2V0LVByb3AgKEAoJEUuc3RlcHMpWzJdKSAnd29ya1Jlc3VsdCcKICAgIGlmICgkbnVsbCAtZXEgJGNoZWNrZWQgLW9yIFtzdHJpbmddKEdldC1Qcm9wICRjaGVja2VkICdzaGEyNTYnKSAtbmUgJHdhbnQpIHsgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZCB3YXMgbm90IGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicgfQogICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJHBhcnQgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRpdGVtKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIGNoZWNrZWQgcGFydGlhbCBmaWxlIGlzIG5vdCB0aGVyZS4nIH0KICAgIGlmIChbbG9uZ10kaXRlbS5MZW5ndGggLW5lIFtsb25nXShHZXQtUHJvcCAkY2hlY2tlZCAnc2l6ZUJ5dGVzJykgLW9yIFtsb25nXSRpdGVtLkxhc3RXcml0ZVRpbWVVdGMuVGlja3MgLW5lIFtsb25nXShHZXQtUHJvcCAkY2hlY2tlZCAnbGFzdFdyaXRlVGlja3MnKSkgewogICAgICAgIFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgcGFydGlhbCBmaWxlIGNoYW5nZWQgYWZ0ZXIgaXQgd2FzIGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicKICAgIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZmlsZSBvZiB0aGF0IG5hbWUgYXBwZWFyZWQsIHNvIG5vdGhpbmcgd2FzIG1vdmVkLiBUaGUgY2hlY2tlZCBkb3dubG9hZCBzdGF5cyBpbiBpdHMgcGFydGlhbCBmb2xkZXIuJyB9CiAgICAjIEpvdXJuYWxlZCBiZWZvcmUgaXQgaXMgbWFkZSAoaXQgaXMgdGhlIGZpbmFsIG5hbWUpLCBhbmQgdGhlIHJlY29yZCBvZiB0aGUgY2hlY2sgaXMga2VwdCBmb3IgdGhlIGxpc3QuIEEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIHdyaXR0ZW4gY29zdHMgb25seSB0aGUgc2hvd24gaGFzaC4KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmaWxlJyAkZmluYWwgMyAkZmFsc2UgKFtsb25nXSRpdGVtLkxlbmd0aCkKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgdHJ5IHsKICAgICAgICBXcml0ZS1Jc29SZWNvcmQgJGZpbmFsIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9ICRmaW5hbDsgc2hhMjU2ID0gJHdhbnQ7IHNpemVCeXRlcyA9IFtsb25nXSRpdGVtLkxlbmd0aDsgbGFzdFdyaXRlVXRjID0gJGl0ZW0uTGFzdFdyaXRlVGltZVV0Yy5Ub1N0cmluZygnbycpOyBmZXRjaGVkQXQgPSAoR2V0LU5vd1RleHQpOyBob3N0ID0gKFtVcmldKEdldC1UeFBhcmFtICRFICdmaW5hbFVybCcpKS5JZG5Ib3N0IH0pCiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpNb3ZlKCRwYXJ0LCAkZmluYWwpCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7IGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICdzdGFnZWRGaWxlJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChHZXQtSXNvU3RhZ2UgJGZpbmFsIChbc3RyaW5nXSRFLm9wSWQpKQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2s6IHRoZSBCSVRTIGpvYiwgYnkgdGhlIElEIHdyaXR0ZW4gZG93biBmb3IgaXQsIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFuZCBpdHMgZm9sZGVyLiBOb3RoaW5nIGVsc2UgaXMgdG91Y2hlZDsgYSBmaW5pc2hlZCBpbWFnZSBpcyBuZXZlciBoZXJlLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9pc29fcGFydCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAnYml0c0pvYicgLW9yIFtzdHJpbmddJG8uc3RhdGUgLWVxICdnb25lJykgeyBjb250aW51ZSB9CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kby52YWx1ZSkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJwogICAgfQogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRyID0gUmVtb3ZlLUZpbGVTYWZlbHkgJHBhcnQgJElkcwogICAgICAgIGlmICgtbm90ICRyLm9rIC1hbmQgW3N0cmluZ10kci5yZWFzb24gLW5lICdtaXNzaW5nJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBwYXJ0aWFsIGZpbGUgd2FzIGtlcHQ6ICcgKyBbc3RyaW5nXSRyLnJlYXNvbiArICcuJykgfQogICAgfQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoR2V0LUlzb1N0YWdlIChHZXQtSXNvRmluYWwgJEUpIChbc3RyaW5nXSRFLm9wSWQpKQp9CmZ1bmN0aW9uIEdldC1TYWZlLWlzb19mZXRjaCgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgJG5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkU3RlcCkgeyAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZSB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgewogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2gucHJvbW90ZSc7IHRleHQgPSAnVGhlIGltYWdlIGlzIGNvbXBsZXRlIGFuZCBpdHMgU0hBLTI1NiBtYXRjaGVkLiBJdCBpcyBpbiBpdHMgcGFydGlhbCBmb2xkZXIgYW5kIGlzIHJlbmFtZWQgdG8gaXRzIG5hbWUgbmV4dC4gUmVzdW1lIGZpbmlzaGVzIHRoYXQ7IFJvbGwgYmFjayBkZWxldGVzIGl0LicgfQogICAgfQogICAgaWYgKCRuYW1lIC1lcSAnaGFzaCcpIHsKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaXNvX2ZldGNoLmhhc2gnOyB0ZXh0ID0gJ1RoZSBpbWFnZSBpcyBkb3dubG9hZGVkIGFuZCBpcyBiZWluZyBjaGVja2VkLiBJdCBkb2VzIG5vdCBoYXZlIGl0cyBuYW1lIHlldCBhbmQgbm90aGluZyBjYW4gdXNlIGl0LiBSZXN1bWUgY2hlY2tzIGl0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyBpdC4nIH0KICAgIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2guZG93bmxvYWQnOyB0ZXh0ID0gJ1RoZSBpbWFnZSBpcyBiZWluZyBkb3dubG9hZGVkIGludG8gYSBwYXJ0aWFsIGZpbGUgaW4gYSBmb2xkZXIgb2YgaXRzIG93biwgYW5kIGhhcyBubyBuYW1lIHlldC4gUmVzdW1lIHdhdGNoZXMgdGhlIHNhbWUgZG93bmxvYWQgam9iIGJ5IGl0cyBJRCwgb3IgZG93bmxvYWRzIGFnYWluIGlmIGl0IGZhaWxlZDsgUm9sbCBiYWNrIHJlbW92ZXMgdGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZS4nIH0KfQo='))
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
        if (@(Get-ChildItem -LiteralPath $dest -Force -ErrorAction SilentlyContinue).Count -gt 0) { Stop-With 'exists' 'That folder is not empty. Pick an empty or a new folder.' }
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
