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
function Get-SpaceReserve([string]$fn_Path, [long]$fn_Bytes) {
    $fn_vol = Get-VolumeSpace $fn_Path
    $fn_reserve = [long][math]::Max([double]($fn_vol.total / 10), [double](20GB))
    $fn_after = [long]$fn_vol.free - $fn_Bytes
    return [ordered]@{ ok = ($fn_after -ge $fn_reserve); freeBytes = [long]$fn_vol.free; reserveBytes = $fn_reserve; afterBytes = $fn_after }
}
function Assert-SpaceReserve([string]$fn_Path, [long]$fn_Bytes) {
    $fn_s = Get-SpaceReserve $fn_Path $fn_Bytes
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
        if ($fn_fu.Ids.ContainsKey($fn_id) -or $fn_prefixes -contains $fn_id.Substring(0, 8)) { return (New-FileVerdict $false 'in_use') }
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

# The operations actions (ADR-0099 section 1b; docs/notes/hyperv-safety-contract.md section 7). They read and change the journal and the
# holds under the journal mutex, and the runner does the rest. Nothing here cancels a job unless a person asked for that job.

function Test-OpenEntries {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -ne $fn_e -and ([string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running')) { return $true }
    }
    return $false
}
function Get-RunnerReasonText([string]$fn_Reason) {
    switch ($fn_Reason) {
        'all_signed' { return 'Machine policy requires every script to be signed (AllSigned), so the Hyper-V runner cannot be started here.' }
        'folder_acl' { return 'The runner folder has an owner or access list other than SYSTEM and Administrators, so it is not used.' }
        'files_changed' { return 'The runner files are missing or do not match their pinned checksums.' }
        'task_disabled' { return 'The runner task is disabled.' }
        'no_ack' { return 'The runner did not answer within 15 seconds.' }
    }
    return 'The runner is not set up on this computer.'
}

# hold_release: the host's hold of one operation goes, under the journal mutex. The entry is not touched. False when there was none.
function Remove-HoldIfThere([string]$fn_OpId) {
    $fn_mx = Lock-OpJournal
    try {
        if (-not (Test-OpSubKey ('Hold\' + $fn_OpId))) { return $false }
        Remove-HostHold $fn_OpId
        return $true
    } finally { Unlock-OpJournal $fn_mx }
}

# ---- op_status ----
function ConvertTo-EntryView($fn_E, [bool]$fn_Full) {
    $fn_o = [ordered]@{}
    foreach ($fn_prop in $fn_E.PSObject.Properties) {
        if (-not $fn_Full -and ($fn_prop.Name -eq 'steps' -or $fn_prop.Name -eq 'outputs')) { continue }
        $fn_o[$fn_prop.Name] = $fn_prop.Value
    }
    if ($fn_Full) {
        $fn_o['detail'] = 'full'
        # Each step that names a job shows that job as it is now, read by its ID (the runner decides about it; this only reports).
        foreach ($fn_s in @($fn_E.steps)) {
            if ([string](Get-Prop $fn_s 'jobId') -ne '' -and [string](Get-Prop $fn_s 'jobKind') -ne 'bits') { Set-Prop $fn_s 'job' (Read-JobInfo ([string]$fn_s.jobId)) }
        }
    } else {
        $fn_o['detail'] = 'summary'
        $fn_o['stepCount'] = @($fn_E.steps).Count
    }
    return $fn_o
}
function Get-StatusText($fn_R) { return (ConvertTo-Json -InputObject $fn_R -Compress -Depth 14) }
function Get-OpStatus([string[]]$fn_Ids) {
    $fn_open = $false
    $fn_entries = @()
    $fn_now = [datetime]::UtcNow
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_state = [string]$fn_e.state
        $fn_isOpen = ($fn_state -eq 'starting' -or $fn_state -eq 'running' -or $fn_state -eq 'interrupted')
        if ($fn_state -eq 'starting' -or $fn_state -eq 'running') { $fn_open = $true }
        $fn_asked = (@($fn_Ids) -contains $fn_id)
        if (-not $fn_isOpen -and -not $fn_asked) {
            $fn_ended = ConvertTo-UtcTime $fn_e.endedAt
            if ($null -ne $fn_ended -and ($fn_now - $fn_ended).TotalDays -gt 30) { continue }
        }
        $fn_entries += [pscustomobject]@{ view = (ConvertTo-EntryView $fn_e ($fn_isOpen -or $fn_asked)); open = $fn_isOpen; at = [string]$fn_e.endedAt }
    }
    $fn_tombs = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone'; if ($null -ne $fn_t) { $fn_tombs += $fn_t } } catch { $null = $_ }
    }
    $fn_holds = @()
    foreach ($fn_h in @(Get-HostHolds)) {
        $fn_v = Get-Prop $fn_h 'hold'
        $fn_holds += [ordered]@{
            opId = $fn_h.opId
            startedAt = Get-Prop $fn_v 'startedAt'
            lastProgressAt = Get-Prop $fn_v 'lastProgressAt'
            stalledLimitSeconds = Get-Prop $fn_v 'stalledLimitSeconds'
            ceilingSeconds = Get-Prop $fn_v 'ceilingSeconds'
            kind = Get-Prop $fn_v 'kind'
            vm = Get-Prop $fn_v 'vm'
            live = $fn_h.live
            hasEntry = $fn_h.hasEntry
        }
    }
    $fn_runner = Get-OpRunnerState $fn_open
    $fn_cut = [ordered]@{ entries = 0; tombstones = 0 }
    # 56 KiB of the 64 KiB result: tombstones go first (oldest first), then ended summaries, then the jobs of ended entries. Never an open entry or a hold.
    $fn_tombs = @($fn_tombs | Sort-Object { [string]$_.endedAt } -Descending)
    $fn_ended = @($fn_entries | Where-Object { -not $_.open } | Sort-Object { $_.at } -Descending)
    $fn_keepOpen = @($fn_entries | Where-Object { $_.open })
    while ($true) {
        $fn_r = [ordered]@{
            schemaVersion = 1; generatedAt = (Get-NowText); hostName = [Environment]::MachineName
            bootTime = (ConvertTo-TimeText (Get-HostBootTime)); runner = $fn_runner
            entries = @(@($fn_keepOpen | ForEach-Object { $_.view }) + @($fn_ended | ForEach-Object { $_.view }))
            tombstones = @($fn_tombs); holds = @($fn_holds); truncated = $fn_cut
        }
        if ((Get-StatusText $fn_r).Length -le 57344) { return $fn_r }
        if ($fn_tombs.Count -gt 0) { $fn_n = [math]::Max(1, [int]($fn_tombs.Count / 4)); $fn_tombs = @($fn_tombs | Select-Object -First ($fn_tombs.Count - $fn_n)); $fn_cut.tombstones += $fn_n; continue }
        if ($fn_ended.Count -gt 0) { $fn_n = [math]::Max(1, [int]($fn_ended.Count / 4)); $fn_ended = @($fn_ended | Select-Object -First ($fn_ended.Count - $fn_n)); $fn_cut.entries += $fn_n; continue }
        return $fn_r
    }
}

# ---- requests that carry an epoch: found and checked under the mutex ----
function Get-RequestEntry([string]$fn_OpId, [int]$fn_Epoch) {
    $fn_e = Read-OpEntry $fn_OpId
    if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
    if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
    return $fn_e
}
# A step that was interrupted goes back to the start, unless its job still runs: then it is watched again, and the runner sees it end.
# A writing step first has its staged output deleted: a file it did not see finish is never used.
function Reset-StepForResume($fn_E, $fn_Step) {
    if ([string](Get-Prop $fn_Step 'jobId') -ne '' -and [string]$fn_Step.jobKind -ne 'bits') {
        $fn_info = Read-JobInfo ([string]$fn_Step.jobId)
        if ($fn_info.found -and (Test-JobActive ([int]$fn_info.jobState))) { Set-Prop $fn_Step 'state' 'running'; Set-Prop $fn_Step 'error' $null; return }
    }
    if ([string](Get-Prop $fn_Step 'jobId') -ne '' -and [string]$fn_Step.jobKind -eq 'bits') {
        $fn_j = Get-BitsTransfer -JobId ([string]$fn_Step.jobId) -AllUsers -ErrorAction SilentlyContinue
        if ($null -ne $fn_j -and [string]$fn_j.JobState -ne 'Error' -and [string]$fn_j.JobState -ne 'Cancelled') { Set-Prop $fn_Step 'state' 'running'; Set-Prop $fn_Step 'error' $null; return }
    }
    if ($fn_Step.writing -eq $true) {
        foreach ($fn_i in @($fn_Step.outputs)) {
            $fn_o = @($fn_E.outputs)[[int]$fn_i]
            if ([string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            if ([string]$fn_o.kind -eq 'stagedFile' -and (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf)) { $null = Remove-FileSafely ([string]$fn_o.value) $null }
            if ([string]$fn_o.kind -eq 'stagedFile') { Set-Prop $fn_o 'state' 'planned' }
        }
    }
    Set-Prop $fn_Step 'state' 'pending'
    Set-Prop $fn_Step 'attempt' ([int]$fn_Step.attempt + 1)
    Set-Prop $fn_Step 'jobId' $null
    Set-Prop $fn_Step 'jobKind' $null
    Set-Prop $fn_Step 'job' $null
    Set-Prop $fn_Step 'work' $null
    Set-Prop $fn_Step 'error' $null
}
# Resume or Roll back: the entry goes back to running with the next epoch and no acknowledgement, the runner is started, and the
# script waits for it. When no runner answers, the entry is put back as it was (interrupted) and nothing runs.
function Resume-OpEntry([string]$fn_OpId, [int]$fn_Epoch, [string]$fn_Direction, $fn_Ids, [string]$fn_RunText, [string]$fn_RunSha) {
    $fn_why = Install-OpRunner $fn_RunText $fn_RunSha '' '' ''
    if ($fn_why -ne '') { Stop-With 'runner_unavailable' (Get-RunnerReasonText $fn_why) }
    $fn_mx = Lock-OpJournal
    $fn_step = ''
    try {
        $fn_e = Get-RequestEntry $fn_OpId $fn_Epoch
        if ([string]$fn_e.state -ne 'interrupted') { Stop-With 'not_interrupted' 'This operation is not interrupted.' }
        $fn_touched = @($fn_e.steps | Where-Object { [string]$_.state -ne 'pending' -and [string]$_.state -ne 'skipped' })
        if ($fn_Direction -eq 'rollback') {
            if (@($fn_touched | Where-Object { [string](Get-Prop $_ 'rollback') -ne '' -and [string]$_.state -ne 'rolled_back' }).Count -eq 0) { Stop-With 'no_rollback' 'There is nothing to undo in this operation.' }
            Set-OpValue ('Ops\' + $fn_OpId) 'ids' (ConvertTo-Json -InputObject @($fn_Ids) -Compress)
        } else {
            $fn_todo = @($fn_e.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
            if ($fn_todo.Count -gt 0) { Reset-StepForResume $fn_e $fn_todo[0]; $fn_step = [string]$fn_todo[0].name }
        }
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        Set-Prop $fn_e 'state' 'running'
        Set-Prop $fn_e 'direction' $fn_Direction
        Set-Prop $fn_e 'ackAt' $null
        Set-Prop $fn_e 'error' $null
        Set-Prop $fn_e 'lastProgressAt' (Get-NowText)
        $null = Write-OpEntry $fn_e
        if (Test-OpSubKey ('Hold\' + $fn_OpId)) { Set-HostHoldFields $fn_OpId @{ lastProgressAt = [string]$fn_e.lastProgressAt } }
    } finally { Unlock-OpJournal $fn_mx }
    if ((Start-OpRunner) -and (Wait-OpAck $fn_OpId 15)) { return [ordered]@{ opId = $fn_OpId; epoch = ($fn_Epoch + 1); state = 'running'; step = $fn_step } }
    if (Test-OpRunnerRunning) { return [ordered]@{ opId = $fn_OpId; epoch = ($fn_Epoch + 1); state = 'running'; step = $fn_step } }
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -ne $fn_e -and $null -eq $fn_e.ackAt) { Set-Prop $fn_e 'state' 'interrupted'; $null = Write-OpEntry $fn_e }
    } finally { Unlock-OpJournal $fn_mx }
    Stop-With 'runner_unavailable' (Get-RunnerReasonText 'no_ack')
}
function Close-OpEntry([string]$fn_OpId, [int]$fn_Epoch, [bool]$fn_Housekeeping) {
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) {
            if (-not $fn_Housekeeping) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
            $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
            Remove-HostHold $fn_OpId
            return [ordered]@{ opId = $fn_OpId; epoch = $fn_Epoch; state = 'absent'; entry = 'absent'; holdDeleted = $fn_had }
        }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
        $fn_state = [string]$fn_e.state
        $fn_closable = ($fn_state -eq 'interrupted')
        if (-not $fn_closable -and ($fn_state -eq 'starting' -or $fn_state -eq 'running')) {
            $fn_last = ConvertTo-UtcTime $fn_e.lastProgressAt
            $fn_closable = ($null -eq $fn_last -or ([datetime]::UtcNow - $fn_last).TotalMinutes -ge 30)
        }
        if (-not $fn_closable) { Stop-With 'not_closable' 'This operation is still running and making progress.' }
        Set-Prop $fn_e 'state' 'abandoned'
        Set-Prop $fn_e 'endedAt' (Get-NowText)
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        Set-Prop $fn_e 'closedBy' ([pscustomobject][ordered]@{ at = (Get-NowText); housekeeping = $fn_Housekeeping })
        $null = Write-OpEntry $fn_e
        $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
        Remove-HostHold $fn_OpId
        return [ordered]@{ opId = $fn_OpId; epoch = [int]$fn_e.epoch; state = 'abandoned'; entry = 'closed'; holdDeleted = $fn_had }
    } finally { Unlock-OpJournal $fn_mx }
}

# ---- job_cancel ----
# Which jobs may be canceled. Only a job read by its ID and a class and type this table names: a merge, a Replica job, a job of a
# clustered VM and any type not named here are refused. The disk-job codes are what the real host's job types show (walking skeleton S15, S16).
function Get-JobCancelClass($fn_J) {
    $fn_class = [string]$fn_J.CimClass.CimClassName
    $fn_type = [int]$fn_J.JobType
    if ($fn_class -eq 'Msvm_StorageJob') {
        if (@(Get-CancelableStorageTypes) -contains $fn_type) { return 'allowed' }
        if (@(Get-MergeStorageTypes) -contains $fn_type) { return 'merge_job' }
        return 'not_allowed'
    }
    if ($fn_class -eq 'Msvm_MigrationJob') { return 'allowed' }
    if (@(Get-ReplicaJobTypes) -contains $fn_type) { return 'replica_job' }
    return 'not_allowed'
}
# Msvm_StorageJob.JobType values seen on a real Hyper-V host (hosted runner, proof 11): 1 is CreateVirtualHardDisk and 6 is
# ConvertVirtualHardDisk. Both write only a file that the operation staged, so canceling one is safe.
function Get-CancelableStorageTypes { return @(1, 6) }
# JobType 5 is MergeVirtualHardDisk (seen in proof 12b). A merge is never canceled: stopping it half-way can damage the disks.
function Get-MergeStorageTypes { return @(5) }
function Get-ReplicaJobTypes { return @() }
function Test-JobClustered($fn_J) {
    foreach ($fn_a in @(Get-CimAssociatedInstance -InputObject $fn_J -Association Msvm_AffectedJobElement -ErrorAction SilentlyContinue)) {
        $fn_g = [guid]::Empty
        if ([string]$fn_a.CimClass.CimClassName -eq 'Msvm_ComputerSystem' -and [guid]::TryParse([string]$fn_a.Name, [ref]$fn_g)) {
            $fn_vm = @(Hyper-V\Get-VM -Id $fn_g -ErrorAction SilentlyContinue)
            if ($fn_vm.Count -eq 1 -and $fn_vm[0].IsClustered -eq $true) { return $true }
        }
    }
    return $false
}
function Invoke-JobCancel([string]$fn_JobId, [string]$fn_OpId, [int]$fn_Epoch) {
    if ($fn_OpId -ne '') {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
    }
    $fn_j = Get-JobById $fn_JobId
    if ($null -eq $fn_j) { Stop-With 'not_found' 'The job was not found.' }
    if (-not (Test-JobActive ([int]$fn_j.JobState))) { Stop-With 'job_finished' 'The job had ended before the cancel.' }
    if (Test-JobClustered $fn_j) { Stop-With 'clustered_vm' 'This job belongs to a clustered virtual machine. Cancel it in Failover Cluster Manager.' }
    $fn_class = Get-JobCancelClass $fn_j
    if ($fn_class -ne 'allowed') {
        if ($fn_class -eq 'merge_job') { Stop-With 'merge_job' 'A merge is never canceled: stopping it half-way can damage the disks.' }
        if ($fn_class -eq 'replica_job') { Stop-With 'replica_job' 'A Replica job is not canceled here.' }
        Stop-With 'not_allowed' 'This kind of job is not canceled from here.'
    }
    if ($fn_j.Cancellable -ne $true) { Stop-With 'not_cancellable' 'Hyper-V says this job cannot be canceled now.' }
    $fn_r = Invoke-CimMethod -InputObject $fn_j -MethodName RequestStateChange -Arguments @{ RequestedState = [uint16]4 } -ErrorAction Stop
    $fn_rv = [int]$fn_r.ReturnValue
    if ($fn_rv -ne 0 -and $fn_rv -ne 4096) { Stop-With 'cancel_refused' ('Hyper-V refused the cancel with code ' + [string]$fn_rv + '.') }
    $fn_until = [datetime]::UtcNow.AddSeconds(30)
    $fn_info = $null
    while ($true) {
        $fn_info = Read-JobInfo $fn_JobId
        if (-not $fn_info.found -or -not (Test-JobActive ([int]$fn_info.jobState)) -or [datetime]::UtcNow -ge $fn_until) { break }
        Start-Sleep -Milliseconds 500
    }
    $fn_outcome = 'pending'
    if ($fn_info.found -and [int]$fn_info.jobState -eq 8) { $fn_outcome = 'canceled' }
    elseif ($fn_info.found -and [int]$fn_info.jobState -eq 7) { $fn_outcome = 'finished_first' }
    return [ordered]@{ jobId = $fn_JobId; outcome = $fn_outcome; jobState = [int]$fn_info.jobState; errorCode = [int]$fn_info.errorCode }
}

# ---- leftovers ----
function Get-TreeFiles([string]$fn_Dir, $fn_Acc, [int]$fn_Depth) {
    if ($fn_Depth -gt 8 -or $fn_Acc.Count -gt 2000) { return }
    foreach ($fn_f in [System.IO.Directory]::GetFiles($fn_Dir)) { [void]$fn_Acc.Add($fn_f) }
    foreach ($fn_d in [System.IO.Directory]::GetDirectories($fn_Dir)) { Get-TreeFiles $fn_d $fn_Acc ($fn_Depth + 1) }
}
# Why a folder may not be deleted ('' when it may): a link, a user, a share, an open file, a kind of file that is not ours.
function Get-FolderRefusal([string]$fn_Path, $fn_Fu, $fn_Ids) {
    if (Test-ReparseUnder $fn_Path) { return 'csv_delete_refused' }
    if ((Get-PathReason $fn_Path $true) -ne '') { return 'path_refused' }
    $fn_use = Get-UseReason $fn_Fu $fn_Path
    if ($fn_use -ne '') { return $fn_use }
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_v = Get-FileVerdict $fn_f $fn_Ids
        if (-not $fn_v.ok) { return [string]$fn_v.reason }
    }
    return (Get-SmbBlock $fn_Path)
}
function Get-FolderBytes([string]$fn_Path) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    $fn_sum = [long]0
    foreach ($fn_f in $fn_files) { $fn_sum += ([System.IO.FileInfo]$fn_f).Length }
    return $fn_sum
}
function Get-LeftoverList($fn_Ids) {
    $fn_fu = Get-VmFileUse @()
    $fn_planned = @{}
    foreach ($fn_s in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) { $fn_planned[(ConvertTo-GuidText $fn_s.Name)] = $true }
    $fn_items = @()
    $fn_cut = $false
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') { continue }
        foreach ($fn_o in @($fn_e.outputs)) {
            if ($fn_o.leftoverCandidate -ne $true -or [string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            $fn_row = [ordered]@{ opId = $fn_id; outputIndex = [int]$fn_o.index; kind = [string]$fn_o.kind; path = [string]$fn_o.value; sizeBytes = [long]0; reason = ''; deletable = $true; refusal = $null }
            $fn_k = [string]$fn_o.kind
            if ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf)) { continue }
                $fn_v = Get-FileVerdict ([string]$fn_o.value) $fn_Ids
                $fn_row.sizeBytes = ([System.IO.FileInfo]([string]$fn_o.value)).Length
                $fn_row.reason = 'A file of an operation that did not finish. No virtual machine uses it.'
                if (-not $fn_v.ok) { $fn_row.deletable = $false; $fn_row.refusal = [string]$fn_v.reason }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container)) { continue }
                $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                $fn_row.sizeBytes = Get-FolderBytes ([string]$fn_o.value)
                $fn_row.reason = 'A folder of an operation that did not finish. No virtual machine uses it.'
                if ($fn_why -ne '') { $fn_row.deletable = $false; $fn_row.refusal = $fn_why }
            } elseif ($fn_k -eq 'plannedVm') {
                if (-not $fn_planned.ContainsKey(([string]$fn_o.value).ToLowerInvariant())) { continue }
                $fn_row.reason = 'A planned virtual machine that an import check or an import left behind.'
            } elseif ($fn_k -eq 'bitsJob') {
                if ($null -eq (Get-BitsTransfer -JobId ([string]$fn_o.value) -AllUsers -ErrorAction SilentlyContinue)) { continue }
                $fn_row.reason = 'A download job that is still registered.'
            } else { continue }
            if ($fn_items.Count -ge 200) { $fn_cut = $true; break }
            $fn_items += $fn_row
        }
    }
    return [ordered]@{ leftovers = @($fn_items); truncated = $fn_cut }
}
function Remove-FolderTree([string]$fn_Path, $fn_Ids) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_r = Remove-FileSafely $fn_f $fn_Ids
        if (-not $fn_r.ok) { return [string]$fn_r.reason }
    }
    $fn_dirs = @([System.IO.Directory]::GetDirectories($fn_Path) | Sort-Object { $_.Length } -Descending)
    foreach ($fn_d in $fn_dirs) { [void](Remove-FolderIfEmpty $fn_d) }
    if (-not (Remove-FolderIfEmpty $fn_Path)) { return 'failed' }
    return ''
}
function Remove-Leftovers($fn_Items, $fn_Ids) {
    $fn_deleted = @()
    $fn_kept = @()
    foreach ($fn_it in @($fn_Items)) {
        $fn_opId = ([string]$fn_it.opId).ToLowerInvariant()
        $fn_idx = [int]$fn_it.outputIndex
        $fn_mx = Lock-OpJournal
        try {
            $fn_e = Read-OpEntry $fn_opId
            $fn_o = $null
            if ($null -ne $fn_e -and $fn_idx -ge 0 -and $fn_idx -lt @($fn_e.outputs).Count) { $fn_o = @($fn_e.outputs)[$fn_idx] }
            if ($null -eq $fn_o -or $fn_o.leftoverCandidate -ne $true -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = ''; reason = 'not_found' }
                continue
            }
            $fn_k = [string]$fn_o.kind
            $fn_why = ''
            if ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
                if (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf) { $fn_r = Remove-FileSafely ([string]$fn_o.value) $fn_Ids; if (-not $fn_r.ok) { $fn_why = [string]$fn_r.reason } }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container) {
                    $fn_fu = Get-VmFileUse @()
                    $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                    if ($fn_why -eq '') { $fn_why = Remove-FolderTree ([string]$fn_o.value) $fn_Ids }
                }
            } elseif ($fn_k -eq 'plannedVm') {
                $fn_svc = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService)[0]
                $fn_sys = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem | Where-Object { (ConvertTo-GuidText $_.Name) -eq ([string]$fn_o.value).ToLowerInvariant() })
                if ($fn_sys.Count -eq 1) { $fn_res = Invoke-CimMethod -InputObject $fn_svc -MethodName DestroySystem -Arguments @{ AffectedSystem = $fn_sys[0] } -ErrorAction Stop; if ([int]$fn_res.ReturnValue -ne 0 -and [int]$fn_res.ReturnValue -ne 4096) { $fn_why = 'failed' } }
            } elseif ($fn_k -eq 'bitsJob') {
                $fn_j = Get-BitsTransfer -JobId ([string]$fn_o.value) -AllUsers -ErrorAction SilentlyContinue
                if ($null -ne $fn_j) { Remove-BitsTransfer -BitsJob $fn_j -ErrorAction Stop }
            }
            if ($fn_why -eq '') {
                Set-Prop $fn_o 'state' 'gone'
                $null = Write-OpEntry $fn_e
                $fn_deleted += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_o.value }
            } else {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_o.value; reason = $fn_why }
            }
        } finally { Unlock-OpJournal $fn_mx }
    }
    return [ordered]@{ deleted = @($fn_deleted); kept = @($fn_kept) }
}

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgpmdW5jdGlvbiBXcml0ZS1SZXN1bHQoJGZuX29rLCAkZm5fZGF0YSwgJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICAkZm5fciA9IFtvcmRlcmVkXUB7IG9rID0gJGZuX29rOyB2ZXJzaW9uID0gJHZlcnNpb247IGRhdGEgPSAkZm5fZGF0YTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoLW5vdCAkZm5fb2spIHsgJGZuX3IuZXJyb3IgPSBbb3JkZXJlZF1AeyBjb2RlID0gJGZuX2NvZGU7IG1lc3NhZ2UgPSAkZm5fbWVzc2FnZSB9IH0KICAgIFtDb25zb2xlXTo6T3V0LldyaXRlTGluZSgnRUFTWVJNTS1XSU5NT0QtUkVTVUxULVYxICcgKyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9yIC1Db21wcmVzcyAtRGVwdGggOCkpCn0KZnVuY3Rpb24gU3RvcC1XaXRoKCRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgV3JpdGUtUmVzdWx0ICRmYWxzZSAkbnVsbCAkZm5fY29kZSAkZm5fbWVzc2FnZQogICAgZXhpdCAwCn0KZnVuY3Rpb24gVGVzdC1QYXJhbSgkZm5fbmFtZSkgewogICAgcmV0dXJuICgkbnVsbCAtbmUgJHAuUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pCn0KZnVuY3Rpb24gR2V0LVRleHQoJGZuX28sICRmbl9uYW1lKSB7CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9vICRmbl9uYW1lCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10kZm5fdgp9CmZ1bmN0aW9uIEdldC1VdGNUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFtkYXRldGltZV0kZm5fdikuVG9Vbml2ZXJzYWxUaW1lKCkuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3NaJykKfQojIEFuIGVudW0ncyBuYW1lIGFzIHNuYWtlX2Nhc2UgdGV4dCAoIlJ1bm5pbmdDcml0aWNhbCIgaXMgInJ1bm5pbmdfY3JpdGljYWwiKS4gU3RhdGVzLCBoZWFsdGggYW5kIHN0YXR1c2VzIGFyZSByZWFkIGFzIGVudW1zIGFuZAojIG5ldmVyIGFzIHRoZSB3b3JkcyBhIGNtZGxldCBwcmludHMsIHdoaWNoIGEgbGFuZ3VhZ2UgcGFjayB0cmFuc2xhdGVzIChBRFItMDA5OSBzZWN0aW9uIDUuMSkuCmZ1bmN0aW9uIENvbnZlcnRUby1FbnVtVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbcmVnZXhdOjpSZXBsYWNlKCRmbl92LlRvU3RyaW5nKCksICcoPzw9W2EtejAtOV0pKD89W0EtWl0pJywgJ18nKSkuVG9Mb3dlckludmFyaWFudCgpCn0KZnVuY3Rpb24gQ29udmVydFRvLUd1aWRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX3YpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CiMgQSBNQUMgYXMgYWE6YmI6Y2M6ZGQ6ZWU6ZmYsIG9yICcnIGZvciBhbiB1bmFzc2lnbmVkIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLU1hY1RleHQoJGZuX3YpIHsKICAgICRmbl9zID0gKFtzdHJpbmddJGZuX3YpLlJlcGxhY2UoJy0nLCAnJykuUmVwbGFjZSgnOicsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fcy5MZW5ndGggLW5lIDEyIC1vciAkZm5fcyAtZXEgJzAwMDAwMDAwMDAwMCcpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoJGZuX3MgLXJlcGxhY2UgJyguLikoPyEkKScsICckMTonKQp9CiMgQ29tcGFjdCBKU09OIG9mIGEgdmFsdWUgYXMgdGV4dCwgYXQgbW9zdCAzLDkwMCBjaGFyYWN0ZXJzLCBmb3IgYSByZXN1bHQncyBvbGQgYW5kIG5ldyB2YWx1ZXMgKHRoZSBhdWRpdCBjb3BpZXMgb25seSB0ZXh0KS4KZnVuY3Rpb24gQ29udmVydFRvLUF1ZGl0VGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3QgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3YgLUNvbXByZXNzIC1EZXB0aCA2CiAgICBpZiAoJGZuX3QuTGVuZ3RoIC1ndCAzOTAwKSB7ICRmbl90ID0gJGZuX3QuU3Vic3RyaW5nKDAsIDM4OTcpICsgJy4uLicgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgQSBDSU0gbWV0aG9kJ3MgcmV0dXJuIGNvZGU6IDAgaXMgZG9uZSwgNDA5NiBzdGFydGVkIGEgam9iLiBUaGUgb3RoZXJzIGFyZSBIeXBlci1WJ3Mgb3duLCBtYXBwZWQgYnkgbnVtYmVyLCBuZXZlciBieSB0ZXh0LgpmdW5jdGlvbiBTdG9wLUZvckNpbUNvZGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDMyNzY4IHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVwb3J0ZWQgdGhhdCB0aGUgb3BlcmF0aW9uIGZhaWxlZC4nIH0KICAgICAgICAzMjc2OSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICAgICAgMzI3NzAgeyBTdG9wLVdpdGggJ25vdF9zdXBwb3J0ZWQnICdUaGlzIEh5cGVyLVYgdmVyc2lvbiBkb2VzIG5vdCBzdXBwb3J0IHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzMgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZWZ1c2VkIGEgcGFyYW1ldGVyIG9mIHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzQgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdUaGUgb2JqZWN0IGlzIGluIHVzZSBieSBhbm90aGVyIEh5cGVyLVYgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc1IHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KICAgICAgICAzMjc3OCB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X21lbW9yeScgJ1RoZSBob3N0IGRvZXMgbm90IGhhdmUgZW5vdWdoIG1lbW9yeSBmb3IgdGhpcy4nIH0KICAgICAgICAzMjc3OSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnSHlwZXItViBjb3VsZCBub3QgZmluZCB0aGUgZmlsZS4nIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnSHlwZXItViByZXR1cm5lZCBjb2RlICcgKyBbc3RyaW5nXSRmbl9Db2RlICsgJy4nKQp9CiMgQSBjYXVnaHQgZXJyb3IsIG1hcHBlZCBieSB0aGUgZXhjZXB0aW9uJ3MgdHlwZSwgaXRzIGVycm9yIGNhdGVnb3J5IChhbiBlbnVtKSBhbmQsIHdoZXJlIGl0IGNhcnJpZXMgb25lLCBIeXBlci1WJ3MgbnVtZXJpYwojIGNvZGUuIFRoZSBtZXNzYWdlIGlzIGNvcGllZCBhcyBkaXNwbGF5IHRleHQgb25seSBhbmQgaXMgbmV2ZXIgcmVhZCB0byBkZWNpZGUgYW55dGhpbmcuCmZ1bmN0aW9uIFN0b3AtRm9ySHlwZXJWRXJyb3IoJGZuX2VycikgewogICAgJGZuX2V4ID0gJGZuX2Vyci5FeGNlcHRpb24KICAgICRmbl90ID0gJGZuX2V4LkdldFR5cGUoKS5OYW1lCiAgICAkZm5fY2F0ID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX2Vyci5DYXRlZ29yeUluZm8pIHsgJGZuX2NhdCA9ICRmbl9lcnIuQ2F0ZWdvcnlJbmZvLkNhdGVnb3J5LlRvU3RyaW5nKCkgfQogICAgaWYgKCRmbl90IC1lcSAnVW5hdXRob3JpemVkQWNjZXNzRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ1Blcm1pc3Npb25EZW5pZWQnKSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICBpZiAoJGZuX3QgLWVxICdGaWxlTm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fdCAtZXEgJ0RpcmVjdG9yeU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ09iamVjdE5vdEZvdW5kJykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIGlmICgkZm5fY2F0IC1lcSAnUmVzb3VyY2VFeGlzdHMnKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQW4gb2JqZWN0IHdpdGggdGhhdCBuYW1lIGFscmVhZHkgZXhpc3RzLicgfQogICAgJGZuX2NvZGUgPSBHZXQtUHJvcCAkZm5fZXggJ0Vycm9yQ29kZScKICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvZGUpIHsKICAgICAgICAkZm5fbiA9IDAKICAgICAgICBpZiAoW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX2NvZGUsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWdlIDMyNzY4IC1hbmQgJGZuX24gLWxlIDMyNzc5KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fbiB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBhY3Rpb24gZmFpbGVkOiAnICsgJGZuX3QgKyAnOiAnICsgJGZuX2V4Lk1lc3NhZ2UpCn0KCiMgVGhlIGZpcnN0IGxpbmUgb2YgZXZlcnkgSHlwZXItViBzY3JpcHQgZXhjZXB0IHN0YXR1cyBhbmQgdG9vbHNfaW5zdGFsbDogcmVmdXNlcywgaW4gdGhpcyBvcmRlciwgYW4gT1Mgb2xkZXIgdGhhbiBTZXJ2ZXIgMjAxNiwKIyBtaXNzaW5nIFBvd2VyU2hlbGwgdG9vbHMgYW5kIGEgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSB0aGF0IGRvZXMgbm90IHJ1bi4KZnVuY3Rpb24gSW1wb3J0LUh5cGVyViB7CiAgICAkZm5fYnVpbGQgPSBbaW50XShHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0pLkJ1aWxkTnVtYmVyCiAgICBpZiAoJGZuX2J1aWxkIC1sdCAxNDM5MykgeyBTdG9wLVdpdGggJ29zX3Vuc3VwcG9ydGVkJyAnSHlwZXItViBtYW5hZ2VtZW50IG5lZWRzIFdpbmRvd3MgU2VydmVyIDIwMTYgb3IgbGF0ZXIuJyB9CiAgICBpZiAoLW5vdCAoR2V0LU1vZHVsZSAtTGlzdEF2YWlsYWJsZSAtTmFtZSBIeXBlci1WKSkgewogICAgICAgIFN0b3AtV2l0aCAnbW9kdWxlX21pc3NpbmcnICdUaGUgSHlwZXItViBQb3dlclNoZWxsIHRvb2xzIGFyZSBub3QgaW5zdGFsbGVkIG9uIHRoaXMgY29tcHV0ZXIuJwogICAgfQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIHZtbXMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyBTdG9wLVdpdGggJ2h5cGVydl9ub3RfcnVubmluZycgJ1RoZSBIeXBlci1WIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgaXMgbm90IHJ1bm5pbmcuJyB9CiAgICBJbXBvcnQtTW9kdWxlIC1OYW1lIEh5cGVyLVYgLUVycm9yQWN0aW9uIFN0b3AKfQoKIyBPYmplY3RzIGFyZSBmb3VuZCBieSB0aGVpciBJRCwgbmV2ZXIgYnkgYSBuYW1lIGEgY21kbGV0IGNvdWxkIHJlYWQgYXMgYSB3aWxkY2FyZDogdGhlIElEIGlzIHBhcnNlZCBhcyBhIEdVSUQsIHRoZSBjbWRsZXQgZ2V0cwojIC1JZCwgYW5kIGV4YWN0bHkgb25lIG9iamVjdCBtdXN0IGNvbWUgYmFjay4gQSBuYW1lIGlzIG9ubHkgZXZlciBjb21wYXJlZCB3aXRoIC1jZXEuCmZ1bmN0aW9uIENvbnZlcnRUby1UYXJnZXRHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZwp9CmZ1bmN0aW9uIEdldC1UYXJnZXRWbShbc3RyaW5nXSRmbl9JZCwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmbl92bSA9ICRmbl9mb3VuZFswXQogICAgaWYgKCRmbl9OYW1lIC1uZSAnJyAtYW5kIC1ub3QgKFtzdHJpbmddJGZuX3ZtLk5hbWUpLkVxdWFscygkZm5fTmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgewogICAgICAgIFN0b3AtV2l0aCAndm1fcmVuYW1lZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaGFzIGJlZW4gcmVuYW1lZC4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nCiAgICB9CiAgICByZXR1cm4gJGZuX3ZtCn0KZnVuY3Rpb24gR2V0LVRhcmdldFN3aXRjaChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIHN3aXRjaCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRDaGVja3BvaW50KFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CiMgQW4gYWRhcHRlciBvciBhbiBpbnRlZ3JhdGlvbiBzZXJ2aWNlIG9mIG9uZSBWTTogbWF0Y2hlZCB3aXRoIC1lcSBvbiBpdHMgSUQsIG9yIG9uIHRoZSBHVUlEIGF0IHRoZSBlbmQgb2YgaXRzIElELgpmdW5jdGlvbiBHZXQtVGFyZ2V0QWRhcHRlcigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgbmV0d29yayBhZGFwdGVyIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldEludGVncmF0aW9uKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgaW50ZWdyYXRpb24gc2VydmljZSB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CgojIFdoYXQgdGhlIHNlcnZlciBhbHNvIGNoZWNrcyBvbiBpdHMgbGFzdCByZWFkIG9mIHRoZSBob3N0OiBhIGNoYW5nZSB0byBhIGNsdXN0ZXJlZCBvciBzaGllbGRlZCBWTSBpcyByZWZ1c2VkIGhlcmUgdG9vLgpmdW5jdGlvbiBUZXN0LVZtU2hpZWxkZWQoJGZuX1ZtKSB7CiAgICB0cnkgeyByZXR1cm4gKChIeXBlci1WXEdldC1WTVNlY3VyaXR5IC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFN0b3ApLlNoaWVsZGVkIC1lcSAkdHJ1ZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbUNoYW5nZWFibGUoJGZuX1ZtKSB7CiAgICBpZiAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGNsdXN0ZXJlZC4gTWFuYWdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4nIH0KICAgIGlmIChUZXN0LVZtU2hpZWxkZWQgJGZuX1ZtKSB7IFN0b3AtV2l0aCAnc2hpZWxkZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBzaGllbGRlZDsgRWFzeVJNTSBkb2VzIG5vdCBjaGFuZ2UgaXQuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nW11dJGZuX0FsbG93ZWQpIHsKICAgIGlmICgkZm5fQWxsb3dlZCAtbm90Y29udGFpbnMgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpKSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtT2ZmKCRmbl9WbSkgewogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1R1cm4gdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgZmlyc3Q7IEh5cGVyLVYgZG9lcyBub3QgYWxsb3cgdGhpcyBjaGFuZ2Ugd2hpbGUgaXQgcnVucy4nIH0KfQojIFZNTVMgbWF5IGJlIG1lcmdpbmcsIGV4cG9ydGluZyBvciBzbmFwc2hvdHRpbmc6IGl0cyBzZWNvbmRhcnkgb3BlcmF0aW9uYWwgc3RhdHVzIChhbiBlbnVtKSBzYXlzIHNvLCBFYXN5Uk1NJ3Mgb3duIHJ1biB0YWJsZSBkb2VzIG5vdC4KZnVuY3Rpb24gVGVzdC1WbUJ1c3koJGZuX1ZtKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9WbS5TZWNvbmRhcnlPcGVyYXRpb25hbFN0YXR1cykpIHsKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ05vbmUnIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ09rJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFzc2VydC1WbU5vdEJ1c3koJGZuX1ZtKSB7CiAgICBpZiAoVGVzdC1WbUJ1c3kgJGZuX1ZtKSB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ0h5cGVyLVYgaXMgc3RpbGwgd29ya2luZyBvbiB0aGlzIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQp9CiMgQSBWTSB0aGF0IGNyZWF0aW9uIGxlZnQgaGFsZi1tYWRlIGNhcnJpZXMgdGhlIG1hcmtlciBpbiBpdHMgbm90ZXMgdW50aWwgdGhlIGxhc3Qgc3RlcC4KZnVuY3Rpb24gVGVzdC1WbUluY29tcGxldGUoJGZuX1ZtKSB7CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX1ZtLk5vdGVzKS5TdGFydHNXaXRoKCdFYXN5Uk1NOmNyZWF0aW5nOicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkKfQojIFdhaXRzIGF0IG1vc3QgdGhpcyBtYW55IHNlY29uZHMgKDYwIGF0IG1vc3QpIGZvciBhIHN0YXRlOyByZXR1cm5zIHRoZSBWTSBhcyBpdCBpcyB0aGVuLgpmdW5jdGlvbiBXYWl0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nXSRmbl9XYW50LCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICBpZiAoJGZuX1NlY29uZHMgLWd0IDYwKSB7ICRmbl9TZWNvbmRzID0gNjAgfQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fY3VyID0gJGZuX1ZtCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fY3VyID0gSHlwZXItVlxHZXQtVk0gLUlkICRmbl9WbS5JZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9jdXIuU3RhdGUpIC1lcSAkZm5fV2FudCAtb3IgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmbl9jdXIgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KCiMgQSBDSU0gbWV0aG9kIHRoYXQgc3RhcnRzIGEgVk1NUyBqb2I6IHRoZSByZXR1cm4gdmFsdWUgMCBpcyBkb25lIGFuZCA0MDk2IGlzIGEgam9iIHRoYXQgVGFza3MgZm9sbG93cy4gVGhlIHJlc3VsdCBpcwojIHtkb25lLCBqb2JJZH07IGFueSBvdGhlciB2YWx1ZSBpcyBhIHJlZnVzYWwuCmZ1bmN0aW9uIEdldC1Kb2JSZXN1bHQoJGZuX1Jlc3VsdCkgewogICAgJGZuX3J2ID0gW2ludF0kZm5fUmVzdWx0LlJldHVyblZhbHVlCiAgICBpZiAoJGZuX3J2IC1lcSAwKSB7IHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGpvYklkID0gJycgfSB9CiAgICBpZiAoJGZuX3J2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fcnYgfQogICAgJGZuX2lkID0gJycKICAgICRmbl9qb2IgPSBHZXQtUHJvcCAkZm5fUmVzdWx0ICdKb2InCiAgICBpZiAoJG51bGwgLW5lICRmbl9qb2IpIHsgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fam9iICdJbnN0YW5jZUlEJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkZmFsc2U7IGpvYklkID0gJGZuX2lkIH0KfQpmdW5jdGlvbiBTdGFydC1WbW1zSm9iKCRmbl9UYXJnZXQsIFtzdHJpbmddJGZuX01ldGhvZCwgJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3IgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkZm5fVGFyZ2V0IC1NZXRob2ROYW1lICRmbl9NZXRob2QgLUFyZ3VtZW50cyAkZm5fQXJndW1lbnRzIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gKEdldC1Kb2JSZXN1bHQgJGZuX3IpCn0KCiMgUGF0aHM6IGEgZml4ZWQgdm9sdW1lLCBub25lIG9mIHRoZSBzeXN0ZW0gZm9sZGVycywgbm8gOC4zIHNob3J0IG5hbWUgYW5kIG5vIHJlcGFyc2UgcG9pbnQsIHNvIHRoZSBwYXRoIG1lYW5zIHdoYXQgaXQgc2F5cy4KIyBQb3dlclNoZWxsIDUuMSBoYXMgbm8gZmluYWwtcGF0aCBjYWxsIHdpdGhvdXQgQWRkLVR5cGUsIHNvIGEgc2hvcnQgbmFtZSBvciBhIGxpbmsgaXMgcmVmdXNlZCwgbm90IHJlc29sdmVkLiBUaGUgdHdvIGRlZmF1bHQKIyBmb2xkZXJzIG9mIEh5cGVyLVYgdW5kZXIgUHJvZ3JhbURhdGEgYXJlIGFsbG93ZWQuCmZ1bmN0aW9uIEdldC1QYXRoUmVhc29uKFtzdHJpbmddJGZuX1BhdGgsIFtib29sXSRmbl9BbGxvd1N0YWdpbmcgPSAkZmFsc2UpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWx0IDMgLW9yICRmbl9QYXRoIC1ub3RtYXRjaCAnXltBLVphLXpdOlxcJykgeyByZXR1cm4gJ1RoZSBwYXRoIG11c3Qgc3RhcnQgd2l0aCBhIGRyaXZlIGxldHRlciwgYXMgQzpcLicgfQogICAgaWYgKCRmbl9QYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJGZuX1BhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAnVGhlIHBhdGggaXMgbm90IHZhbGlkLicgfQogICAgJGZuX2RpID0gJG51bGwKICAgIHRyeSB7ICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDEpKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgZHJpdmUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKCRmbl9kaS5Ecml2ZVR5cGUuVG9TdHJpbmcoKSAtbmUgJ0ZpeGVkJykgeyByZXR1cm4gJ09ubHkgYSBmaXhlZCBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIHVzZWQuJyB9CiAgICAkZm5fc2VnbWVudHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3NlZ21lbnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICAjIEEgZm9sZGVyIHRoYXQgaG9sZHMgYSB3cml0ZSBpbiBwcm9ncmVzcyBpcyBuZXZlciBhIHBsYWNlIHRvIHJlYWQgZnJvbSBvciBidWlsZCBvbiAoQURSLTAwOTkgc2VjdGlvbiAxYi41KS4KICAgICAgICBpZiAoLW5vdCAkZm5fQWxsb3dTdGFnaW5nIC1hbmQgJGZuX3NlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgJGZuX2RhdGEgPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdDb21tb25BcHBsaWNhdGlvbkRhdGEnKQogICAgJGZuX293biA9IEAoKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcSHlwZXItVicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xWaXJ0dWFsIEhhcmQgRGlza3MnKSkKICAgICRmbl9pbk93biA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX28gaW4gJGZuX293bikgeyBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9vLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fbyArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpIHsgJGZuX2luT3duID0gJHRydWUgfSB9CiAgICBpZiAoLW5vdCAkZm5faW5Pd24pIHsKICAgICAgICAkZm5fYmxvY2tlZCA9IEAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnV2luZG93cycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzWDg2JyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdCcpKQogICAgICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBiZWxvbmdzIHRvIFdpbmRvd3Mgb3IgdG8gYSBwcm9ncmFtIGFuZCBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gQXNzZXJ0LUhvc3RQYXRoKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aAogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0KfQoKIyBGcmVlIHNwYWNlIGFmdGVyIGEgd3JpdGUgbXVzdCBzdGF5IGF0IG9yIGFib3ZlIHRoZSBsYXJnZXIgb2YgMTAgcGVyY2VudCBvZiB0aGUgdm9sdW1lIGFuZCAyMCBHaUI6IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IFZNIG9uIGEKIyBmdWxsIHZvbHVtZS4gJGZuX0J5dGVzIGlzIHdoYXQgdGhlIGNoYW5nZSB3aWxsIHdyaXRlLgojIFRoZSBzaXplIGFuZCBmcmVlIHNwYWNlIG9mIHRoZSB2b2x1bWUgb2YgYSBwYXRoIChhIHNlYW06IHRoZSBoYXJuZXNzIHJlcGxhY2VzIGl0IHdpdGggYSBmaXhlZCB2b2x1bWUgc28gdGhlIHJlc2VydmUgaXMgYWx3YXlzIGNoZWNrZWQpLgpmdW5jdGlvbiBHZXQtVm9sdW1lU3BhY2UoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHRvdGFsID0gW2xvbmddJGZuX2RpLlRvdGFsU2l6ZTsgZnJlZSA9IFtsb25nXSRmbl9kaS5BdmFpbGFibGVGcmVlU3BhY2UgfQp9CmZ1bmN0aW9uIEdldC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzKSB7CiAgICAkZm5fdm9sID0gR2V0LVZvbHVtZVNwYWNlICRmbl9QYXRoCiAgICAkZm5fcmVzZXJ2ZSA9IFtsb25nXVttYXRoXTo6TWF4KFtkb3VibGVdKCRmbl92b2wudG90YWwgLyAxMCksIFtkb3VibGVdKDIwR0IpKQogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzKSB7CiAgICAkZm5fcyA9IEdldC1TcGFjZVJlc2VydmUgJGZuX1BhdGggJGZuX0J5dGVzCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIG9wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICAgICBraW5kID0gW3N0cmluZ10kZm5fRS5raW5kCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10kZm5fRS5hY3Rpb24KICAgICAgICB2bUlkID0gJGZuX0Uudm1JZAogICAgICAgIHN0YXRlID0gW3N0cmluZ10kZm5fRS5zdGF0ZQogICAgICAgIGVuZGVkQXQgPSAkZm5fRS5lbmRlZEF0CiAgICAgICAgZXBvY2ggPSBbaW50XSRmbl9FLmVwb2NoCiAgICAgICAgdG9tYnN0b25lZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIG9uZSBmaWxlIG1heSBiZSBkZWxldGVkLCBhbmQgd2h5IG5vdC4gJGZuX1JlZ2lzdGVyZWRJZHMgaXMgdGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgKCRudWxsIHdoZW4gaXQgZGlkIG5vdCBzZW5kIG9uZToKIyB0aGUgZmlsZXMgbmFtZWQgYnkgYSBHVUlEIGFyZSB0aGVuIHJlZnVzZWQpLiBUaGUgdXNlIGlzIHJlYWQgYWdhaW4gaGVyZSwgYXQgdGhlIG1vbWVudCBvZiBhc2tpbmcuCmZ1bmN0aW9uIEdldC1GaWxlVmVyZGljdChbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9QYXRoKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnY3N2X2RlbGV0ZV9yZWZ1c2VkJykgfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aCAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAncGF0aF9yZWZ1c2VkJykgfQogICAgJGZuX2V4dCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEV4dGVuc2lvbigkZm5fUGF0aCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fYnlHdWlkID0gQCgnLnZtY3gnLCAnLnZtcnMnLCAnLnZtZ3MnLCAnLnZzdicsICcuYmluJykgLWNvbnRhaW5zICRmbl9leHQKICAgIGlmICgtbm90ICRmbl9ieUd1aWQgLWFuZCBAKCcudmhkJywgJy52aGR4JywgJy5hdmhkJywgJy5hdmhkeCcsICcuaXNvJykgLW5vdGNvbnRhaW5zICRmbl9leHQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgIyB0aGUgZmlsZSdzIG93biBmb2xkZXIgaXMgcmVhZCB0b286IGEgY2hpbGQgZGlzayBuZXh0IHRvIGl0cyBwYXJlbnQgaXMgdGhlIHVzdWFsIGNhc2UsIGFuZCBpdCBtYXkgYmUgYXR0YWNoZWQgbm93aGVyZQogICAgJGZuX2Z1ID0gR2V0LVZtRmlsZVVzZSBAKFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX1BhdGgpKQogICAgJGZuX3VzZSA9IEdldC1Vc2VSZWFzb24gJGZuX2Z1ICRmbl9QYXRoCiAgICBpZiAoJGZuX3VzZSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl91c2UpIH0KICAgIGlmICgkZm5fYnlHdWlkKSB7CiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fUmVnaXN0ZXJlZElkcyAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkZm5fUGF0aCksIFtyZWZdJGZuX2cpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICAgICAkZm5faWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgJGZuX3ByZWZpeGVzID0gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQgJGZuX1JlZ2lzdGVyZWRJZHMKICAgICAgICBpZiAoJGZuX2Z1Lklkcy5Db250YWluc0tleSgkZm5faWQpIC1vciAkZm5fcHJlZml4ZXMgLWNvbnRhaW5zICRmbl9pZC5TdWJzdHJpbmcoMCwgOCkpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICB9CiAgICAkZm5fc21iID0gR2V0LVNtYkJsb2NrICRmbl9QYXRoCiAgICBpZiAoJGZuX3NtYiAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl9zbWIpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgVGhlIG9uZSBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlIG9mIGEgVk0sIGEgZGlzayBvciBhIGxlZnRvdmVyOiB0aGUgY2hlY2tzIGFib3ZlLCB0aGVuIHRoZSBkZWxldGUuIHtvaywgcmVhc29ufTsgYSBmaWxlIHRoYXQKIyBpcyBub3QgdGhlcmUgaXMge2ZhbHNlLCBtaXNzaW5nfS4KZnVuY3Rpb24gUmVtb3ZlLUZpbGVTYWZlbHkoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgICRmbl92ID0gR2V0LUZpbGVWZXJkaWN0ICRmbl9QYXRoICRmbl9SZWdpc3RlcmVkSWRzCiAgICBpZiAoLW5vdCAkZm5fdi5vaykgeyByZXR1cm4gJGZuX3YgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVBhdGhUeXBlIExlYWYpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnbWlzc2luZycpIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fUGF0aCkgfSBjYXRjaCB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnZmFpbGVkJykgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBBbiBlbXB0eSBmb2xkZXIgZ29lcywgYW5kIG5vdGhpbmcgZWxzZTogbm90IGEgZHJpdmUgcm9vdCwgbm90IHRocm91Z2ggYSBsaW5rLCBub3Qgb25lIHRoZSBwYXRoIHJ1bGVzIHJlZnVzZS4KZnVuY3Rpb24gUmVtb3ZlLUZvbGRlcklmRW1wdHkoW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikgLW9yIChHZXQtUGF0aFJlYXNvbiAkZm5fRm9sZGVyICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1ndCAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX0ZvbGRlciwgJGZhbHNlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQoKIyBUaGUgb3RoZXIgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZTogRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciAlUHJvZ3JhbUZpbGVzJVxFYXN5Uk1NXEh5cGVyViBhbmQgbm90aGluZyBlbHNlIChob3N0cnVuJ3MKIyBSZW1vdmUtSG9zdFJ1bkZpbGUpOiB0aGUgcnVubmVyJ3MgZmlsZXMsIGFuZCB0aGUgZm9sZGVyIGl0c2VsZiBvbmNlIGl0IGlzIGVtcHR5LiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLU93bkZpbGUoW3N0cmluZ10kZm5fUGF0aCkgeyByZXR1cm4gKFJlbW92ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fUGF0aCkgfQojIFRoZSB3aG9sZSBqb3VybmFsIGtleSwgd2hlbiBub3RoaW5nIGlzIGxlZnQgdG8ga2VlcCAodGhlIHVuaW5zdGFsbCBydWxlKTogbmV2ZXIgd2hpbGUgYW55IGVudHJ5IGlzIG9wZW4uCmZ1bmN0aW9uIFJlbW92ZS1PcFJlZ2lzdHJ5IHsgUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyB9CgojIC0tLS0gdGhlIHJ1bm5lcidzIGZvbGRlciwgZmlsZXMgYW5kIHRhc2sgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlciAnSHlwZXJWJykgfQpmdW5jdGlvbiBHZXQtUnVubmVyQWNsVGV4dCB7IHJldHVybiAoR2V0LUhvc3RSdW5BY2xUZXh0KSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJUYXNrTmFtZSB7IHJldHVybiAnRWFzeVJNTSBIeXBlci1WIHJ1bm5lcicgfQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyU3RhdGUgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0h5cGVyVicpIH0KZnVuY3Rpb24gTmV3LVJ1bm5lckZvbGRlciB7IE5ldy1Ib3N0UnVuRm9sZGVyICdIeXBlclYnIH0KZnVuY3Rpb24gV3JpdGUtUnVubmVyRmlsZShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsgV3JpdGUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX05hbWUgJGZuX1RleHQgJGZuX1NoYSB9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb24gKGhvc3RydW4ncyBHZXQtSG9zdFJ1bkNvbW1hbmQpOiB0aGUgcnVubmVyIGZpbGUgaHZydW4tPHNoYTg+LnBzMSwgY2hlY2tlZCBpbmxpbmUuCmZ1bmN0aW9uIEdldC1SdW5uZXJDb21tYW5kKFtzdHJpbmddJGZuX0ZvbGRlciwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgpIHsKICAgIHJldHVybiAoR2V0LUhvc3RSdW5Db21tYW5kICRmbl9Gb2xkZXIgKCdodnJ1bi0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9TaGEgJGZuX1ByZWZpeCAnSHZSdW5TaGEnKQp9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgpmdW5jdGlvbiBSZWdpc3Rlci1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgW2Jvb2xdJGZuX0F0U3RhcnR1cCkgewogICAgJGZuX3RyaWdnZXJzID0gQCgpCiAgICBpZiAoJGZuX0F0U3RhcnR1cCkgeyAkZm5fdHJpZ2dlcnMgPSBAKE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwKSB9CiAgICBSZWdpc3Rlci1Ib3N0UnVuVGFzayAkZm5fTmFtZSAkZm5fQ29tbWFuZCAkZm5fdHJpZ2dlcnMgJGZhbHNlCn0KIyBUcnVlIHdoZW4gYSBwcm9jZXNzIGhvbGRzIHRoZSBydW5uZXIncyBtdXRleC4KZnVuY3Rpb24gVGVzdC1PcFJ1bm5lclJ1bm5pbmcgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blJ1bm5pbmcgJ0h5cGVyVicpIH0KIyBNYWtlcyB0aGUgcnVubmVyIHJlYWR5OiB0aGUgZm9sZGVyLCB0aGUgcGlubmVkIHJ1bm5lciBmaWxlIGFuZCB0aGUgc3RlcHMgZmlsZSwgYW5kIHRoZSB0YXNrLiBSZXR1cm5zICcnIHdoZW4gaXQgaXMsIGVsc2UgdGhlCiMgcmVhc29uIHRoZSBydW5uZXIgY2Fubm90IGJlIHVzZWQ6IGFsbF9zaWduZWQsIGZvbGRlcl9hY2wsIGZpbGVzX2NoYW5nZWQgb3Igbm90X2FybWVkLiBJdCBuZXZlciBzdGFydHMgdGhlIHJ1bm5lci4KZnVuY3Rpb24gSW5zdGFsbC1PcFJ1bm5lcihbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyByZXR1cm4gJ2FsbF9zaWduZWQnIH0KICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJGZuX1J1blRleHQpIC1uZSAkZm5fUnVuU2hhIC1vciAoJGZuX1N0ZXBzVGV4dCAtbmUgJycgLWFuZCAoR2V0LVNoYTI1NlRleHQgJGZuX1N0ZXBzVGV4dCkgLW5lICRmbl9TdGVwc1NoYSkpIHsgcmV0dXJuICdmaWxlc19jaGFuZ2VkJyB9CiAgICB0cnkgewogICAgICAgICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctUnVubmVyRm9sZGVyOyAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUgfQogICAgICAgIGlmICgkZm5fc3RhdGUgLW5lICdvaycpIHsgcmV0dXJuICdmb2xkZXJfYWNsJyB9CiAgICAgICAgV3JpdGUtUnVubmVyRmlsZSAoJ2h2cnVuLScgKyAkZm5fUnVuU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgICAgIGlmICgkZm5fU3RlcHNUZXh0IC1uZSAnJykgeyBXcml0ZS1SdW5uZXJGaWxlICgkZm5fU3RlcHNQcmVmaXggKyAnLXN0ZXBzLScgKyAkZm5fU3RlcHNTaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJykgJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEgfQogICAgICAgIFJlZ2lzdGVyLU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRmbl9SdW5TaGEgJycpICR0cnVlCiAgICB9IGNhdGNoIHsgcmV0dXJuICdub3RfYXJtZWQnIH0KICAgIHJldHVybiAnJwp9CiMgUnVucyB0aGUgcnVubmVyIHRhc2sgbm93LiBUaGUgcnVubmVyIGV4aXRzIGF0IG9uY2Ugd2hlbiBhbm90aGVyIHByb2Nlc3MgaG9sZHMgaXRzIG11dGV4LgpmdW5jdGlvbiBTdGFydC1PcFJ1bm5lciB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVJ1bm5lclRhc2tOYW1lKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFdhaXRzIHVwIHRvICRmbl9TZWNvbmRzIGZvciB0aGUgcnVubmVyIHRvIGFja25vd2xlZGdlIGFuIGVudHJ5IChpdCBzZXRzIGFja0F0KTsgdHJ1ZSB3aGVuIGl0IGRpZC4gQSBydW5uZXIgdGhhdCBpcyBmaW5pc2hpbmcgYXMgdGhlIGVudHJ5CiMgaXMgbWFkZSBkb2VzIG5vdCBzZWUgaXQsIHNvIHdoaWxlIG5vbmUgcnVucyB0aGUgdGFzayBpcyBzdGFydGVkIGFnYWluLgpmdW5jdGlvbiBXYWl0LU9wQWNrKFtzdHJpbmddJGZuX09wSWQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl9uZXh0KSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU9wUnVubmVyUnVubmluZykpIHsgJG51bGwgPSBTdGFydC1PcFJ1bm5lciB9CiAgICAgICAgICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyAyNTAKICAgIH0KfQojIFRoZSBzdGFydCBoYW5kc2hha2UgYWZ0ZXIgdGhlIGpvdXJuYWwgZW50cnkgZXhpc3RzIChjb250cmFjdCA2LjQpOiBhcm0gdGhlIHJ1bm5lciwgc3RhcnQgaXQsIHdhaXQgMTUgc2Vjb25kcyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBXaGVuIGl0IG5ldmVyIGNvbWVzIGFuZCB0aGUgcnVubmVyIGlzIG5vdCBydW5uaW5nLCB0aGUgc2NyaXB0IHJlbW92ZXMgaXRzIG93biBuZXZlci1hY2tub3dsZWRnZWQgZW50cnkgYW5kIGhvbGQKIyBhbmQgc2F5cyBzby4gUmV0dXJucyAnJyB3aGVuIHRoZSBvcGVyYXRpb24gaXMgc3RhcnRlZCwgZWxzZSB0aGUgcmVhc29uIChub3RoaW5nIHdhcyBzdGFydGVkKS4KZnVuY3Rpb24gU3RhcnQtT3BXaXRoUnVubmVyKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl93aHkgPSBJbnN0YWxsLU9wUnVubmVyICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICBpZiAoJGZuX3doeSAtZXEgJycpIHsKICAgICAgICBpZiAoLW5vdCAoU3RhcnQtT3BSdW5uZXIpKSB7ICRmbl93aHkgPSAnbm90X2FybWVkJyB9IGVsc2VpZiAoV2FpdC1PcEFjayAkZm5fT3BJZCAxNSkgeyByZXR1cm4gJycgfSBlbHNlIHsgJGZuX3doeSA9ICdub19hY2snIH0KICAgIH0KICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJycgfQogICAgICAgIGlmIChUZXN0LU9wUnVubmVyUnVubmluZykgeyByZXR1cm4gJycgfQogICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgUmVtb3ZlLUhvc3RIb2xkICRmbl9PcElkCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX3doeQp9CiMgV2hhdCB0aGUgcnVubmVyIGxvb2tzIGxpa2Ugbm93LCBmb3Igb3Bfc3RhdHVzIGFuZCBydW5uZXJfcmVwYWlyOiB7YXJtZWQsIGZvbGRlck9rLCB0YXNrUHJlc2VudCwgdGFza0VuYWJsZWQsIGZpbGVzT2ssIHJ1bm5pbmcsIHBpZCwKIyBodnJ1blNoYSwgam91cm5hbFZlcnNpb24sIHJlYXNvbn0uICRmbl9PcGVuIGlzIHdoZXRoZXIgYW4gZW50cnkgaXMgd2FpdGluZyBmb3IgdGhlIHJ1bm5lci4KZnVuY3Rpb24gR2V0LU9wUnVubmVyU3RhdGUoW2Jvb2xdJGZuX09wZW4pIHsKICAgICRmbl9mb2xkZXIgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKQogICAgJGZuX3ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgJGZuX2VuYWJsZWQgPSAoJGZuX3ByZXNlbnQgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSkKICAgICRmbl9zaGEgPSAkbnVsbAogICAgJGZuX2ZpbGVzT2sgPSAkZmFsc2UKICAgIGlmICgkZm5fcHJlc2VudCAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEpIHsKICAgICAgICAkZm5fbSA9IFtyZWdleF06Ok1hdGNoKFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMsICJIdlJ1blNoYT0nKFswLTlhLWZdezY0fSknIikKICAgICAgICBpZiAoJGZuX20uU3VjY2VzcykgewogICAgICAgICAgICAkZm5fc2hhID0gJGZuX20uR3JvdXBzWzFdLlZhbHVlCiAgICAgICAgICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChHZXQtUnVubmVyRm9sZGVyKSAoJ2h2cnVuLScgKyAkZm5fc2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykKICAgICAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2ZpbGUgLVBhdGhUeXBlIExlYWYpIHsKICAgICAgICAgICAgICAgICRmbl9maWxlc09rID0gKChHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX2ZpbGUsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpKSAtZXEgJGZuX3NoYSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9ydW5uaW5nID0gVGVzdC1PcFJ1bm5lclJ1bm5pbmcKICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gUmVhZC1PcEpzb24gJycgJ1J1bm5lcicgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX3Byb2NJZCA9ICRudWxsCiAgICBpZiAoJGZuX3J1bm5pbmcgLWFuZCAkbnVsbCAtbmUgJGZuX2luZm8pIHsgJGZuX3Byb2NJZCA9IEdldC1Qcm9wICRmbl9pbmZvICdwaWQnIH0KICAgICRmbl9yZWFzb24gPSAkbnVsbAogICAgaWYgKCRmbl9mb2xkZXIgLWVxICdhY2wnKSB7ICRmbl9yZWFzb24gPSAnZm9sZGVyX2FjbCcgfQogICAgZWxzZWlmICgkZm5fZm9sZGVyIC1lcSAnbWlzc2luZycgLW9yIC1ub3QgJGZuX3ByZXNlbnQpIHsgJGZuX3JlYXNvbiA9ICdub3RfYXJtZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZW5hYmxlZCkgeyAkZm5fcmVhc29uID0gJ3Rhc2tfZGlzYWJsZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZmlsZXNPaykgeyAkZm5fcmVhc29uID0gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIGVsc2VpZiAoJGZuX09wZW4gLWFuZCAtbm90ICRmbl9ydW5uaW5nKSB7ICRmbl9yZWFzb24gPSAncnVubmVyX2RlYWQnIH0KICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7ICRmbl9yZWFzb24gPSAnYWxsX3NpZ25lZCcgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgYXJtZWQgPSAoJGZuX2ZvbGRlciAtbmUgJ21pc3NpbmcnIC1hbmQgJGZuX3ByZXNlbnQpCiAgICAgICAgZm9sZGVyT2sgPSAoJGZuX2ZvbGRlciAtZXEgJ29rJykKICAgICAgICB0YXNrUHJlc2VudCA9ICRmbl9wcmVzZW50CiAgICAgICAgdGFza0VuYWJsZWQgPSAkZm5fZW5hYmxlZAogICAgICAgIGZpbGVzT2sgPSAkZm5fZmlsZXNPawogICAgICAgIHJ1bm5pbmcgPSAkZm5fcnVubmluZwogICAgICAgIHBpZCA9ICRmbl9wcm9jSWQKICAgICAgICBodnJ1blNoYSA9ICRmbl9zaGEKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICByZWFzb24gPSAkZm5fcmVhc29uCiAgICB9Cn0KCiMgV2hhdCBhIGd1ZXN0IHdyaXRlcyBpcyB1bnRydXN0ZWQgKEFEUi0wMTA0KTogdGV4dCBmcm9tIGEgZ3Vlc3QgaXMgY3V0IGFuZCBzdHJpcHBlZCwgYW5kIHRoZSBPUyBoaW50IGlzIGEgaGludCBvbmx5LgojIFRleHQgdGhhdCBjYW1lIGZyb20gYSBndWVzdCBvciBmcm9tIEh5cGVyLVYncyBvd24gd29yZHM6IGF0IG1vc3QgJGZuX01heCBjaGFyYWN0ZXJzLCBubyBjb250cm9sIGNoYXJhY3RlcnMuCmZ1bmN0aW9uIENvbnZlcnRUby1HdWVzdFRleHQoJGZuX3YsIFtpbnRdJGZuX01heCkgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3NiID0gTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5TdHJpbmdCdWlsZGVyCiAgICBmb3JlYWNoICgkZm5fY2ggaW4gKFtzdHJpbmddJGZuX3YpLlRvQ2hhckFycmF5KCkpIHsKICAgICAgICBpZiAoW2NoYXJdOjpJc0NvbnRyb2woJGZuX2NoKSAtb3IgW2NoYXJdOjpJc1N1cnJvZ2F0ZSgkZm5fY2gpKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3NiLkxlbmd0aCAtZ2UgJGZuX01heCkgeyBicmVhayB9CiAgICAgICAgW3ZvaWRdJGZuX3NiLkFwcGVuZCgkZm5fY2gpCiAgICB9CiAgICByZXR1cm4gJGZuX3NiLlRvU3RyaW5nKCkuVHJpbSgpCn0KCiMgVGhlIGd1ZXN0J3Mga2V5LXZhbHVlIGl0ZW1zIGFzIHtDb250YWN0LCBJbnRyaW5zaWMsIEd1ZXN0fTogbmFtZXMgdG8gZGF0YSwgYXQgbW9zdCA2NCBpdGVtcyBlYWNoLCBlYWNoIHZhbHVlIGN1dCBhdCAyNTYKIyBjaGFyYWN0ZXJzLiBDb250YWN0IGlzIHRydWUgb25seSB3aGVuIHRoZSBLZXktVmFsdWUgUGFpciBFeGNoYW5nZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIGlzIE9LOyBvdGhlcndpc2UgYm90aCBsaXN0cyBhcmUgZW1wdHkuCmZ1bmN0aW9uIEdldC1HdWVzdEt2cCgkZm5fVm0pIHsKICAgICRmbl9vdXQgPSBAeyBDb250YWN0ID0gJGZhbHNlOyBJbnRyaW5zaWMgPSBAe307IEd1ZXN0ID0gQHt9IH0KICAgICRmbl9zdmMgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKSAtY2VxICdLZXktVmFsdWUgUGFpciBFeGNoYW5nZScgfSkKICAgIGlmICgkZm5fc3ZjLkNvdW50IC1uZSAxIC1vciAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9zdmNbMF0uUHJpbWFyeU9wZXJhdGlvbmFsU3RhdHVzKSAtbmUgJ29rJykgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fbnMgPSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQpCiAgICAkZm5fY3MgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICRmbl9ucyAtQ2xhc3NOYW1lIE1zdm1fQ29tcHV0ZXJTeXN0ZW0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWNlcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9jcy5Db3VudCAtbmUgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fa3ZwID0gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fY3NbMF0gLVJlc3VsdENsYXNzTmFtZSBNc3ZtX0t2cEV4Y2hhbmdlQ29tcG9uZW50KQogICAgaWYgKCRmbl9rdnAuQ291bnQgLWx0IDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX291dC5Db250YWN0ID0gJHRydWUKICAgIGZvcmVhY2ggKCRmbl9wYWlyIGluIEAoQCgnR3Vlc3RJbnRyaW5zaWNFeGNoYW5nZUl0ZW1zJywgJ0ludHJpbnNpYycpLCBAKCdHdWVzdEV4Y2hhbmdlSXRlbXMnLCAnR3Vlc3QnKSkpIHsKICAgICAgICAkZm5fY291bnQgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX3htbCBpbiBAKCRmbl9rdnBbMF0uKCRmbl9wYWlyWzBdKSkpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5feG1sIC1vciAkZm5fY291bnQgLWdlIDY0KSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX2NvdW50KysKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9kID0gW3htbF0oW3N0cmluZ10kZm5feG1sKQogICAgICAgICAgICAgICAgJGZuX24gPSAnJwogICAgICAgICAgICAgICAgJGZuX3YgPSAnJwogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Byb3AgaW4gQCgkZm5fZC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ05hbWUnKSB7ICRmbl9uID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnRGF0YScpIHsgJGZuX3YgPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICB9CiAgICAgICAgICAgICAgICBpZiAoJGZuX24gLW5lICcnIC1hbmQgJGZuX24uTGVuZ3RoIC1sZSAyNTUpIHsgJGZuX291dFskZm5fcGFpclsxXV1bJGZuX25dID0gKENvbnZlcnRUby1HdWVzdFRleHQgJGZuX3YgMjU2KSB9CiAgICAgICAgICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX291dAp9CgojIHdpbmRvd3MsIGxpbnV4IG9yIHVua25vd246IGEgaGludCBmcm9tIHRoZSBndWVzdCdzIG93biBPUyBuYW1lLCBub3RoaW5nIG1vcmUuIE91dCBvZiBjb250YWN0LCBpdCBpcyB1bmtub3duLgpmdW5jdGlvbiBHZXQtR3Vlc3RPc0hpbnQoJGZuX0t2cCkgewogICAgaWYgKC1ub3QgJGZuX0t2cC5Db250YWN0KSB7IHJldHVybiAndW5rbm93bicgfQogICAgJGZuX25hbWUgPSAnJwogICAgaWYgKCRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdPU05hbWUnKSkgeyAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX0t2cC5JbnRyaW5zaWNbJ09TTmFtZSddIH0KICAgIGlmICgkZm5fbmFtZS5TdGFydHNXaXRoKCdXaW5kb3dzJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdQcm9kdWN0VHlwZScpKSB7IHJldHVybiAnd2luZG93cycgfQogICAgaWYgKCRmbl9uYW1lIC1uZSAnJykgeyByZXR1cm4gJ2xpbnV4JyB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KCiMgVGhlIHJ1bm5lciBoYXMgbm9ib2R5IHRvIGFuc3dlci4gVGhlc2UgdHdvIHJlcGxhY2UgaHZsaWInczogYSByZWZ1c2FsIGluc2lkZSBhIGZ1bmN0aW9uIGl0IGNhbGxzIGlzIGFuIGV4Y2VwdGlvbiB0aGF0IHRoZSBsb29wCiMgY2F0Y2hlcywgd2l0aCBpdHMgY29kZSBhbmQgdGV4dCBrZXB0OyBhbmQgYSByZXN1bHQgaXMgbmV2ZXIgcHJpbnRlZC4KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRvaywgJGRhdGEsICRjb2RlLCAkbWVzc2FnZSkgeyB9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkY29kZSwgJG1lc3NhZ2UpIHsgdGhyb3cgKCdFQVNZUk1NLVNUT1A6JyArIFtzdHJpbmddJGNvZGUgKyAnOicgKyBbc3RyaW5nXSRtZXNzYWdlKSB9CgojIFRoZSBIeXBlci1WIHJ1bm5lciAoQURSLTAwOTkgc2VjdGlvbiAxYi41LCBkb2NzL25vdGVzL2h5cGVydi1zYWZldHktY29udHJhY3QubWQpLiBJdCBydW5zIG9uIHRoZSBob3N0LCBhcyBTWVNURU0sIGZyb20gYSBzY2hlZHVsZWQgdGFzaywgYW5kCiMgaXQgb25seSB3YXRjaGVzOiBpdCBzdGFydHMgYSBzdGVwLCB3cml0ZXMgdGhlIGpvYidzIElELCBhbmQgcmVhZHMgdGhlIGpvYiBieSBJRC4gQW55dGhpbmcgdGhhdCB0YWtlcyB0aW1lIHJ1bnMgaW4gYSB3b3JrIHRhc2suCiMKIyBSdWxlcyBpdCBrZWVwcywgYW5kIHRoZSBwcm9vZnMgdGhhdCBzaG93IHRoZW0gKHNjcmlwdHMvY2kvdGVzdC1oeXBlcnYtcnVubmVyLnBzMSk6CiMgICAqIEEgYm9vdCBpcyBhbiBpbnRlcnJ1cHRpb24uIFRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgYWZ0ZXIgb25lLgojICAgKiBBIHJ1bm5lciB0aGF0IGZvdW5kIGFuIGVudHJ5IGl0cyBwcmVkZWNlc3NvciBoYWQgYWNrbm93bGVkZ2VkLCBiZXR3ZWVuIHN0ZXBzLCBtYXJrcyBpdCBpbnRlcnJ1cHRlZCBhbmQgc3RhcnRzIG5vdGhpbmcuCiMgICAqIEEgam9iIHRoYXQgdmFuaXNoZWQsIG9yIGVuZGVkIHdoaWxlIG5vIHJ1bm5lciB3YXRjaGVkLCBpcyBuZXZlciAiZG9uZSI6IHRoZSBzdGVwIGlzIGludGVycnVwdGVkLgojICAgKiBBIHdyaXRpbmcgc3RlcCBpcyBkb25lIG9ubHkgd2hlbiB0aGlzIHJ1bm5lciBzYXcgaXRzIGpvYiBhdCBKb2JTdGF0ZSA3IHdpdGggRXJyb3JDb2RlIDAuCiMgICAqIFRoZSBydW5uZXIgbmV2ZXIgY2FuY2VscyBhIGpvYiwgYW5kIG5ldmVyIG1vdmVzIGFuIGVudHJ5IG91dCBvZiBpbnRlcnJ1cHRlZDogb25seSBvcF9yZXN1bWUgYW5kIG9wX3JvbGxiYWNrIGRvLgojCiMgVGhpcyBmaWxlIGhvbGRzIGZ1bmN0aW9uIGRlZmluaXRpb25zIG9ubHkuIGdlbi5zaCBwdXRzIGh2bGliJ3MgZnVuY3Rpb25zIGluIGZyb250IG9mIGl0IGFuZCBvbmUgbGluZSBhZnRlciBpdCwgYW5kIHRoZSB3aG9sZSB0ZXh0IGlzCiMgcGlubmVkIGJ5IFNIQS0yNTYgaW4gdGhlIHRhc2sncyBjb21tYW5kLiBDYWxscyB0byB0aGUgZnVuY3Rpb25zIG9mIGEgc3RlcHMgZmlsZSBnbyB0aHJvdWdoIEludm9rZS1TdGVwRnVuY3Rpb24uCiMKIyBUaGUgc3RlcHMgZmlsZSBvZiBhIHBhY2thZ2UgKDxwYWNrYWdlPi1zdGVwcy08c2hhOD4ucHNtMSkgZGVmaW5lcywgZm9yIGEgc2VxdWVuY2Ugb2Yga2luZCBLIGFuZCBhIHN0ZXAgTiAobmFtZXMgYXMgaW4gY29udHJhY3Qgc2VjdGlvbiA2LjYpOgojICAgSW52b2tlLVN0ZXAtSy1OICAkRSAkU3RlcCAgICAgc3RhcnRzIHRoZSBzdGVwLiBSZXR1cm5zIHtza2lwLCBkb25lLCBqb2JJZCwgam9iS2luZCwgd29ya307IGEgcmVmdXNhbCBpcyBTdG9wLVdpdGguCiMgICBUZXN0LVN0ZXAtSy1OICAgICRFICRTdGVwICAgICBzYXlzICdkb25lJywgJ3J1bm5pbmcnLCAnZmFpbGVkJyBvciAnbm90ZG9uZScgd2l0aG91dCBjaGFuZ2luZyBhbnl0aGluZzogaXQgY2hlY2tzIHRoZSBlZmZlY3QuCiMgICBGaW5kLVN0ZXAtSy1OICAgICRFICRTdGVwICAgICB0aGUgSUQgb2YgYSBqb2IgdGhhdCBsb3N0IGl0cyBJRCwgb3IgJG51bGwuCiMgICBVbmRvLTxyb2xsYmFjaz4gICRFICRTdGVwICRJZHMgIHdoYXQgYSBzdGVwJ3Mgcm9sbGJhY2sgbmFtZSBzYXlzOyBJZHMgaXMgdGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMuCiMgICBXb3JrLUstTiAgICAgICAgICRFICRTdGVwICAgICB0aGUgbG9uZyBwYXJ0LCBydW4gaW4gYSB3b3JrIHRhc2suIFJldHVybnMgYSBoYXNodGFibGUgb2YgcmVzdWx0cy4KIyAgIEdldC1TYWZlLUsgICAgICAgJEUgICAgICAgICAgIHtjb2RlLCB0ZXh0fTogd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkLCBpbiBwbGFpbiBFbmdsaXNoLgoKZnVuY3Rpb24gR2V0LVJ1bm5lclNlY29uZHMgeyByZXR1cm4gNSB9CgojIC0tLS0gY2FsbGluZyBhIGZ1bmN0aW9uIG9mIGEgc3RlcHMgZmlsZSBieSBuYW1lIC0tLS0KZnVuY3Rpb24gSW52b2tlLVN0ZXBGdW5jdGlvbihbc3RyaW5nXSROYW1lLCAkRSwgJFN0ZXAsICRFeHRyYSkgewogICAgJGNtZCA9IEdldC1Db21tYW5kIC1OYW1lICROYW1lIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkY21kKSB7IHJldHVybiAkbnVsbCB9CiAgICAkb3V0ID0gQCgkY21kLlNjcmlwdEJsb2NrLkludm9rZSgkRSwgJFN0ZXAsICRFeHRyYSkpCiAgICBpZiAoJG91dC5Db3VudCAtZXEgMCkgeyByZXR1cm4gJG51bGwgfQogICAgJGxhc3QgPSAkb3V0WyRvdXQuQ291bnQgLSAxXQogICAgIyBhIGhhc2h0YWJsZSBvciBhIHN0cmluZyBjb21lcyBiYWNrIHdyYXBwZWQ7IGEgW3BzY3VzdG9tb2JqZWN0XSBtdXN0IHN0YXkgYXMgaXQgaXMgKGl0cyBCYXNlT2JqZWN0IGhhcyBubyBwcm9wZXJ0aWVzKQogICAgaWYgKCRsYXN0IC1pcyBbU3lzdGVtLk1hbmFnZW1lbnQuQXV0b21hdGlvbi5QU09iamVjdF0pIHsKICAgICAgICAkYmFzZSA9ICRsYXN0LnBzb2JqZWN0LkJhc2VPYmplY3QKICAgICAgICBpZiAoJGJhc2UgLWlzbm90IFtTeXN0ZW0uTWFuYWdlbWVudC5BdXRvbWF0aW9uLlBTQ3VzdG9tT2JqZWN0XSkgeyByZXR1cm4gJGJhc2UgfQogICAgfQogICAgcmV0dXJuICRsYXN0Cn0KZnVuY3Rpb24gVGVzdC1TdGVwRnVuY3Rpb24oW3N0cmluZ10kTmFtZSkgewogICAgcmV0dXJuICgkbnVsbCAtbmUgKEdldC1Db21tYW5kIC1OYW1lICROYW1lIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpCn0KIyB7Y29kZSwgbWVzc2FnZX0gb2YgYW4gZXhjZXB0aW9uIHJhaXNlZCBieSBTdG9wLVdpdGggKGl0IHdyYXBzIHRocm91Z2ggSW52b2tlIGludG8gb3RoZXIgZXhjZXB0aW9ucyksIG9yIGEgZ2VuZXJpYyBvbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1TdG9wRXJyb3IoJEVycikgewogICAgJHRleHQgPSAnJwogICAgJGV4ID0gJEVyci5FeGNlcHRpb24KICAgIHdoaWxlICgkbnVsbCAtbmUgJGV4KSB7ICR0ZXh0ICs9ICcgJyArICRleC5NZXNzYWdlOyAkZXggPSAkZXguSW5uZXJFeGNlcHRpb24gfQogICAgJG0gPSBbcmVnZXhdOjpNYXRjaCgkdGV4dCwgJ0VBU1lSTU0tU1RPUDooW2Etel1bYS16MC05X117MCwzOX0pOihbXiJdKiknKQogICAgaWYgKCRtLlN1Y2Nlc3MpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJG0uR3JvdXBzWzFdLlZhbHVlOyBtZXNzYWdlID0gJG0uR3JvdXBzWzJdLlZhbHVlLlRyaW0oKSB9IH0KICAgICRtc2cgPSBbc3RyaW5nXSRFcnIuRXhjZXB0aW9uLk1lc3NhZ2UKICAgIGlmICgkbXNnLkxlbmd0aCAtZ3QgNDAwKSB7ICRtc2cgPSAkbXNnLlN1YnN0cmluZygwLCA0MDApIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdjb21tYW5kX2ZhaWxlZCc7IG1lc3NhZ2UgPSAkbXNnIH0KfQpmdW5jdGlvbiBHZXQtU3RlcHNNb2R1bGVQYXRoKCRFKSB7CiAgICAkc2hhID0gW3N0cmluZ10kRS5zdGVwc1NoYQogICAgaWYgKCRzaGEuTGVuZ3RoIC1sdCA4KSB7IHJldHVybiAkbnVsbCB9CiAgICAkdGFpbCA9ICctc3RlcHMtJyArICRzaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJwogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmLk5hbWUuRW5kc1dpdGgoJHRhaWwsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmLkZ1bGxOYW1lIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgTG9hZHMgdGhlIHN0ZXBzIGZpbGUgYW4gZW50cnkgcnVucyBvbiwgYWZ0ZXIgaXRzIFNIQS0yNTYgbWF0Y2hlZCB0aGUgZW50cnkncy4gJGZhbHNlIHdoZW4gaXQgaXMgbm90IHRoZXJlIG9yIHdhcyBjaGFuZ2VkLgpmdW5jdGlvbiBJbXBvcnQtU3RlcHNGb3IoJEUpIHsKICAgICRwYXRoID0gR2V0LVN0ZXBzTW9kdWxlUGF0aCAkRQogICAgaWYgKCRudWxsIC1lcSAkcGF0aCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR0ZXh0ID0gW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJHBhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJHRleHQpIC1uZSBbc3RyaW5nXSRFLnN0ZXBzU2hhKSB7IHJldHVybiAkZmFsc2UgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSAkcGF0aCAtRm9yY2UgLUdsb2JhbCAtRGlzYWJsZU5hbWVDaGVja2luZwogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSBlbnRyeSBjaGFuZ2VzIChldmVyeSBvbmUgaXMgcmVhZCBhZ2FpbiB1bmRlciB0aGUgbXV0ZXgsIHNvIGEgcmVxdWVzdCB0aGF0IGNhbWUgaW4gbWVhbndoaWxlIGlzIG5ldmVyIG92ZXJ3cml0dGVuKSAtLS0tCmZ1bmN0aW9uIEdldC1FbnRyeU9wZW4oJEUpIHsgcmV0dXJuIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRFLnN0YXRlIC1lcSAncnVubmluZycpIH0KZnVuY3Rpb24gVXBkYXRlLUVudHJ5UGVyY2VudCgkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgIGlmICgkc3RlcHMuQ291bnQgLWVxIDApIHsgcmV0dXJuIH0KICAgICRzdW0gPSAwCiAgICBmb3JlYWNoICgkcyBpbiAkc3RlcHMpIHsKICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2RvbmUnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc2tpcHBlZCcpIHsgJHN1bSArPSAxMDAgfSBlbHNlaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgeyAkc3VtICs9IFtpbnRdJHMucGVyY2VudCB9CiAgICB9CiAgICBTZXQtUHJvcCAkRSAncGVyY2VudCcgKFtpbnRdW21hdGhdOjpGbG9vcigkc3VtIC8gJHN0ZXBzLkNvdW50KSkKfQpmdW5jdGlvbiBTZXQtRW50cnlTYWZlKCRFLCAkU2FmZSkgewogICAgaWYgKCRudWxsIC1lcSAkU2FmZSkgeyByZXR1cm4gfQogICAgU2V0LVByb3AgJEUgJ3NhZmVTdGF0ZScgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gW3N0cmluZ10kU2FmZS5jb2RlOyB0ZXh0ID0gW3N0cmluZ10kU2FmZS50ZXh0IH0pCn0KZnVuY3Rpb24gR2V0LURlZmF1bHRTYWZlKCRFLCAkU3RlcCkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AewogICAgICAgIGNvZGUgPSAoW3N0cmluZ10kRS5raW5kICsgJy4nICsgW3N0cmluZ10kU3RlcC5uYW1lKQogICAgICAgIHRleHQgPSAoJ1RoZSBvcGVyYXRpb24gaXMgcGF1c2VkIGF0IHRoZSBzdGVwICInICsgW3N0cmluZ10kU3RlcC50aXRsZSArICciLiBSZXN1bWUgY29udGludWVzIGl0OyBSb2xsIGJhY2sgdW5kb2VzIHdoYXQgaXQgZGlkLicpCiAgICB9Cn0KIyBUaGUgcGxhY2Ugd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkIG5vdywgZnJvbSB0aGUgc3RlcHMgZmlsZSB3aGVuIGl0IHNheXMsIGVsc2UgZ2VuZXJpYy4KZnVuY3Rpb24gVXBkYXRlLUVudHJ5U2FmZSgkRSwgJFN0ZXApIHsKICAgICRzYWZlID0gJG51bGwKICAgICRuYW1lID0gJ0dldC1TYWZlLScgKyBbc3RyaW5nXSRFLmtpbmQKICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkgewogICAgICAgIHRyeSB7ICRzYWZlID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgJHNhZmUgPSAkbnVsbCB9CiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRzYWZlKSB7ICRzYWZlID0gR2V0LURlZmF1bHRTYWZlICRFICRTdGVwIH0KICAgIFNldC1FbnRyeVNhZmUgJEUgJHNhZmUKfQojIFNhdmVzIHRoZSBlbnRyeSBvbmx5IGlmIGl0IGlzIHN0aWxsIHRoZSBvbmUgdGhpcyBwYXNzIHJlYWQ6IGEgcmVxdWVzdCAoUmVzdW1lLCBDbG9zZSkgdGhhdCBjaGFuZ2VkIGl0IG1lYW53aGlsZSB3aW5zLiAkdHJ1ZSB3aGVuIHNhdmVkLgpmdW5jdGlvbiBTYXZlLVJ1bm5lckVudHJ5KCRFLCBbYm9vbF0kUHJvZ3Jlc3MpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cgLW9yIFtpbnRdJG5vdy5yZXZpc2lvbiAtbmUgW2ludF0kRS5yZXZpc2lvbiAtb3IgW2ludF0kbm93LmVwb2NoIC1uZSBbaW50XSRFLmVwb2NoKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFNldC1Qcm9wICRFICdydW5uZXInIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKENvbnZlcnRUby1UaW1lVGV4dCAoW1N5c3RlbS5EaWFnbm9zdGljcy5Qcm9jZXNzXTo6R2V0Q3VycmVudFByb2Nlc3MoKS5TdGFydFRpbWUpKSB9KQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgIGlmICgkUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJEUub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9CiAgICByZXR1cm4gJHRydWUKfQojIEFuIG9wZW4gZW50cnkgZW5kZWQgKHN1Y2NlZWRlZCwgZmFpbGVkLCBjYW5jZWxlZCwgcm9sbGVkX2JhY2spOiBpdHMgZW5kIHRpbWUsIGFuZCBpdHMgaG9sZCBnb2VzLgpmdW5jdGlvbiBTZXQtRW50cnlFbmRlZCgkRSwgW3N0cmluZ10kU3RhdGUpIHsKICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJFN0YXRlCiAgICBTZXQtUHJvcCAkRSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnICQoaWYgKCRTdGF0ZSAtZXEgJ3N1Y2NlZWRlZCcpIHsgMTAwIH0gZWxzZSB7IFtpbnRdJEUucGVyY2VudCB9KQogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIGlmICgkbnVsbCAtbmUgJG5vdyAtYW5kIFtpbnRdJG5vdy5lcG9jaCAtZXEgW2ludF0kRS5lcG9jaCAtYW5kIFtpbnRdJG5vdy5yZXZpc2lvbiAtZXEgW2ludF0kRS5yZXZpc2lvbikgewogICAgICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICAgICAgUmVtb3ZlLUhvc3RIb2xkIChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgVGhlIGVudHJ5IGlzIGludGVycnVwdGVkOiB0aGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIG1vcmUgZm9yIGl0LiBJdHMgaG9sZCBsYXN0cyB0byB0aGUgY2VpbGluZywgbm90IHRvIGEgc3RhbGwgKGNvbnRyYWN0IDMuMykuIFRoZQojIHN0ZXBzIHRoYXQgd2VyZSBzdGFydGluZyBvciBydW5uaW5nIGFyZSBpbnRlcnJ1cHRlZCB0b28uIEl0IHJlYWRzIHRoZSBlbnRyeSBhZ2FpbiBmaXJzdCwgYW5kIGxlYXZlcyBvbmUgYSByZXF1ZXN0IGhhcyB0YWtlbi4KZnVuY3Rpb24gU2V0LUVudHJ5SW50ZXJydXB0ZWQoW3N0cmluZ10kT3BJZCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRFIC1vciAtbm90IChHZXQtRW50cnlPcGVuICRFKSkgeyByZXR1cm4gfQogICAgICAgICMgVGhlIHN0ZXBzIGZpbGUgc2F5cyB3aGVyZSB0aGUgb3BlcmF0aW9uIGlzIHNhZmVseSBwYXVzZWQ7IHdpdGhvdXQgaXQgdGhlIHRleHQgaXMgZ2VuZXJpYy4KICAgICAgICB0cnkgeyAkbnVsbCA9IEltcG9ydC1TdGVwc0ZvciAkRSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdzdGFydGluZycgLW9yIFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkcyAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdpbnRlcnJ1cHRlZCcKICAgICAgICBTZXQtUHJvcCAkRSAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfSkKICAgICAgICBTZXQtUHJvcCAkRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBmb3JlYWNoICgkcyBpbiBAKCRFLnN0ZXBzKSkgeyBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBVcGRhdGUtRW50cnlTYWZlICRFICRzOyBicmVhayB9IH0KICAgICAgICAjIHRoZSBob2xkIGZpcnN0OiBhbnlvbmUgd2hvIHNlZXMgdGhlIGVudHJ5IGludGVycnVwdGVkIGZpbmRzIHRoZSBob2xkIGFscmVhZHkgYXQgaXRzIGNlaWxpbmcgKGEgcmVhZGVyIHRha2VzIG5vIGxvY2spCiAgICAgICAgaWYgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyAkT3BJZCkpIHsKICAgICAgICAgICAgJGggPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRPcElkKSAnaG9sZCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkaCkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgJE9wSWQgQHsgc3RhbGxlZExpbWl0U2Vjb25kcyA9ICRoLmNlaWxpbmdTZWNvbmRzOyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICAgICAgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gYSBwcm9jZXNzIHRoZSBlbnRyeSBuYW1lcyBpcyBzdGlsbCB0aGUgb25lIHRoYXQgd3JvdGUgaXQgKGFuIGlubGluZSBvcGVyYXRpb24sIHN1Y2ggYXMgdm1fZGVsZXRlLCBoYXMgbm8gcnVubmVyKSAtLS0tCmZ1bmN0aW9uIFRlc3QtT3duZXJBbGl2ZSgkRSkgewogICAgJHIgPSBHZXQtUHJvcCAkRSAncnVubmVyJwogICAgaWYgKCRudWxsIC1lcSAkcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICRwcm9jSWQgPSBbaW50XShHZXQtUHJvcCAkciAncGlkJykKICAgICRwID0gR2V0LVByb2Nlc3MgLUlkICRwcm9jSWQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJHApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkciAnc3RhcnRlZEF0JykKICAgIGlmICgkbnVsbCAtZXEgJHN0YXJ0ZWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIHJldHVybiAoW21hdGhdOjpBYnMoKCRwLlN0YXJ0VGltZS5Ub1VuaXZlcnNhbFRpbWUoKSAtICRzdGFydGVkKS5Ub3RhbFNlY29uZHMpIC1sdCA1KQp9CgojIC0tLS0gYXQgc3RhcnQ6IGEgYm9vdCwgb3IgYSBydW5uZXIgdGhhdCBzdG9wcGVkLCBpbnRlcnJ1cHRzIGV2ZXJ5IG9wZW4gZW50cnk7IG5vdGhpbmcgaXMgc3RhcnRlZCAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGFydHVwU2NhbiB7CiAgICAkYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkd3JpdHRlbiA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZSAnYm9vdFRpbWUnKQogICAgICAgICRyZWJvb3RlZCA9ICgkbnVsbCAtbmUgJHdyaXR0ZW4gLWFuZCAkYm9vdCAtZ3QgJHdyaXR0ZW4uQWRkU2Vjb25kcygzMCkpCiAgICAgICAgaWYgKCRyZWJvb3RlZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2hvc3RfcmVzdGFydGVkJyAnVGhlIGhvc3QgcmVzdGFydGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLic7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZSAnaW5saW5lJykpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3duZXJBbGl2ZSAkZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBzY3JpcHQgdGhhdCByYW4gdGhpcyBvcGVyYXRpb24gc3RvcHBlZCBiZWZvcmUgaXQgZW5kZWQuJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUuYWNrQXQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBydW5uZXIgc3RvcHBlZCB3aGlsZSB0aGlzIG9wZXJhdGlvbiB3YXMgYmV0d2VlbiBzdGVwcy4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyBVcCB0byA1IG1pbnV0ZXMgZm9yIHRoZSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIChhbmQgdGhlIGNsdXN0ZXIgc2VydmljZSBvbiBhIG5vZGUpIHRvIHJ1bjogbm8gY2hlY2sgaXMgbWFkZSBiZWZvcmUuCmZ1bmN0aW9uIFdhaXQtSHlwZXJWU2VydmljZXMgewogICAgJHVudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZE1pbnV0ZXMoNSkKICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICR1bnRpbCkgewogICAgICAgICRvayA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJG4gaW4gQCgndm1tcycsICdDbHVzU3ZjJykpIHsKICAgICAgICAgICAgJHMgPSBHZXQtU2VydmljZSAtTmFtZSAkbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRzIC1hbmQgW3N0cmluZ10kcy5TdGFydFR5cGUgLW5lICdEaXNhYmxlZCcgLWFuZCBbaW50XSRzLlN0YXR1cyAtbmUgNCkgeyAkb2sgPSAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICBpZiAoJG9rKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIC0tLS0gYSBzdGVwIC0tLS0KZnVuY3Rpb24gQ29tcGxldGUtU3RlcCgkRSwgJFN0ZXApIHsKICAgIGZvcmVhY2ggKCRpIGluIEAoJFN0ZXAub3V0cHV0cykpIHsKICAgICAgICAkbyA9IEAoJEUub3V0cHV0cylbW2ludF0kaV0KICAgICAgICBpZiAoW3N0cmluZ10kby5zdGF0ZSAtZXEgJ3BsYW5uZWQnKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2V4aXN0cycgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdkb25lJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IHBlcmNlbnQgPSAxMDAgfQogICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgJG5leHQgPSBAKCRFLnN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ2RvbmUnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIH0pCiAgICBpZiAoJG5leHQuQ291bnQgLWd0IDApIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkbmV4dFswXSB9Cn0KZnVuY3Rpb24gU3RvcC1TdGVwRmFpbGVkKCRFLCAkU3RlcCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJGVyciA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2ZhaWxlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRlcnIgfQogICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAkZXJyCiAgICBpZiAoW3N0cmluZ10kU3RlcC5vbkZhaWwgLWVxICdlbmQnKSB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICBpZiAoJENvZGUgLWVxICdjYW5jZWxlZCcpIHsgJHN0YXRlID0gJ2NhbmNlbGVkJyB9CiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgU2V0LUVudHJ5RW5kZWQgJEUgJHN0YXRlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIFRoZSBlbnRyeSBzdGF5cyBvcGVuIGFuZCBpbnRlcnJ1cHRlZDogUmVzdW1lIG9yIFJvbGwgYmFjayBkZWNpZGUsIGFuZCB0aGUgaG9sZCBsYXN0cyB0byBpdHMgY2VpbGluZy4KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJENvZGUgJE1lc3NhZ2UKfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUuCiAgICBpZiAoW2ludF0kU3RlcC5hdHRlbXB0IC1ndCAxIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkpKSB7CiAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkgJEUgJFN0ZXAgJG51bGwKICAgICAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBzdGFydGluZ0F0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgJHIgPSAkbnVsbAogICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnc2tpcCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc2tpcHBlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAkam9iSWQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkam9iSWQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgfQogICAgJHdvcmsgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkd29yayA9IEdldC1GaWVsZCAkciAnd29yaycgfQogICAgaWYgKCRqb2JJZCAtbmUgJycpIHsKICAgICAgICAjIFRoZSBqb2IncyBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcuCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBqb2JJZCA9ICRqb2JJZDsgam9iS2luZCA9ICQoaWYgKChHZXQtRmllbGQgJHIgJ2pvYktpbmQnKSAtZXEgJ2JpdHMnKSB7ICdiaXRzJyB9IGVsc2UgeyAndm1tcycgfSkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncnVubmluZyc7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgaWYgKCRudWxsIC1uZSAkd29yaykgeyBTdGFydC1Xb3JrVGFzayAkRSAkU3RlcCB9CiAgICBpZiAoJGpvYklkIC1lcSAnJyAtYW5kICRudWxsIC1lcSAkd29yayAtYW5kICRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ2RvbmUnKSAtZXEgJHRydWUpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcCB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIHdvcmsgdGFza3M6IHRoZSBsb25nIHBhcnQgb2YgYSBzdGVwIChhIGhhc2gsIGEgbGlzdCBjaGVjaykgcnVucyBpbiBhIHRhc2sgb2YgaXRzIG93biwgYW5kIHRoZSBsb29wIG9ubHkgd2F0Y2hlcyBpdCAtLS0tCmZ1bmN0aW9uIEdldC1Xb3JrVGFza05hbWUoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsgcmV0dXJuICgnRWFzeVJNTSBIeXBlci1WIHdvcmsgJyArICRPcElkICsgJyAnICsgW3N0cmluZ10kSW5kZXgpIH0KZnVuY3Rpb24gU3RhcnQtV29ya1Rhc2soJEUsICRTdGVwKSB7CiAgICAkbmFtZSA9IEdldC1Xb3JrVGFza05hbWUgKFtzdHJpbmddJEUub3BJZCkgKFtpbnRdJFN0ZXAuaW5kZXgpCiAgICAkcHJlZml4ID0gImAkSHZNb2RlPSd3b3JrJztgJEh2T3A9JyIgKyBbc3RyaW5nXSRFLm9wSWQgKyAiJztgJEh2U3RlcD0iICsgW3N0cmluZ10kU3RlcC5pbmRleCArICc7JwogICAgUmVnaXN0ZXItT3BUYXNrICRuYW1lIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJEh2UnVuU2hhICRwcmVmaXgpICRmYWxzZQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyB3b3JrID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHRhc2sgPSAkbmFtZTsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgc3RhdGUgPSAncnVubmluZycgfSB9CiAgICBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZQp9CmZ1bmN0aW9uIFJlbW92ZS1Xb3JrVGFzayhbc3RyaW5nXSROYW1lKSB7CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICROYW1lIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBSdW5zIGluIHRoZSB3b3JrIHRhc2s6IHRoZSBzdGVwcyBmaWxlJ3MgV29yay1LLU4gZnVuY3Rpb24sIHRoZW4gdGhlIHJlc3VsdCBpbnRvIHRoZSBzdGVwLCB1bmRlciB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gSW52b2tlLU9wV29yayhbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgewogICAgJGUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkZSkpIHsgcmV0dXJuIH0KICAgICRzdGVwID0gQCgkZS5zdGVwcylbJEluZGV4XQogICAgJHN0YXRlID0gJ2RvbmUnCiAgICAkcmVzdWx0ID0gJG51bGwKICAgICRlcnIgPSAkbnVsbAogICAgdHJ5IHsgJHJlc3VsdCA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdXb3JrLScgKyBbc3RyaW5nXSRlLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRzdGVwLm5hbWUpICRlICRzdGVwICRudWxsIH0gY2F0Y2ggewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgJGVyciA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgIH0KICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cpIHsgcmV0dXJuIH0KICAgICAgICAkcyA9IEAoJG5vdy5zdGVwcylbJEluZGV4XQogICAgICAgICR3ID0gR2V0LVByb3AgJHMgJ3dvcmsnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkdykgeyByZXR1cm4gfQogICAgICAgIFNldC1Qcm9wICR3ICdzdGF0ZScgJHN0YXRlCiAgICAgICAgU2V0LVByb3AgJHMgJ3dvcmtSZXN1bHQnICRyZXN1bHQKICAgICAgICBpZiAoJG51bGwgLW5lICRlcnIpIHsgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkZXJyLmNvZGU7IG1lc3NhZ2UgPSAkZXJyLm1lc3NhZ2UgfSkgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkbm93CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSB3YXRjaGluZyBhIHJ1bm5pbmcgc3RlcCAtLS0tCmZ1bmN0aW9uIFJlYWQtU3RlcEpvYigkU3RlcCkgewogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2JpdHMnKSB7CiAgICAgICAgJGogPSBHZXQtQml0c1RyYW5zZmVyIC1Kb2JJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBqb2JTdGF0ZSA9IDA7IHBlcmNlbnQgPSAwOyBlcnJvckNvZGUgPSAwOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfSB9CiAgICAgICAgIyBCSVRTIHN0YXRlcyBtYXBwZWQgdG8gdGhlIENJTSBqb2Igc3RhdGVzIHRoZSBqb3VybmFsIGtlZXBzOiB0cmFuc2ZlcnJlZCBpcyA3LCBhbiBlcnJvciBpcyAxMCwgY2FuY2VsbGVkIGlzIDguCiAgICAgICAgJHN0YXRlID0gNAogICAgICAgICRuYW1lID0gW3N0cmluZ10kai5Kb2JTdGF0ZQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zZmVycmVkJykgeyAkc3RhdGUgPSA3IH0gZWxzZWlmICgkbmFtZSAtZXEgJ0Vycm9yJykgeyAkc3RhdGUgPSAxMCB9IGVsc2VpZiAoJG5hbWUgLWVxICdDYW5jZWxsZWQnKSB7ICRzdGF0ZSA9IDggfQogICAgICAgICRwY3QgPSAwCiAgICAgICAgaWYgKFtsb25nXSRqLkJ5dGVzVG90YWwgLWd0IDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpGbG9vcigxMDAgKiBbbG9uZ10kai5CeXRlc1RyYW5zZmVycmVkIC8gW2xvbmddJGouQnl0ZXNUb3RhbCkgfQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkdHJ1ZTsgam9iU3RhdGUgPSAkc3RhdGU7IHBlcmNlbnQgPSAkcGN0OyBlcnJvckNvZGUgPSAkKGlmICgkc3RhdGUgLWVxIDEwKSB7IDEgfSBlbHNlIHsgMCB9KTsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIH0KICAgIHJldHVybiAoUmVhZC1Kb2JJbmZvIChbc3RyaW5nXSRTdGVwLmpvYklkKSkKfQpmdW5jdGlvbiBXYXRjaC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGlkeCA9IFtpbnRdJFN0ZXAuaW5kZXgKICAgICRraW5kID0gW3N0cmluZ10kRS5raW5kCiAgICAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHcgPSBHZXQtUHJvcCAkU3RlcCAnd29yaycKICAgIGlmICgkbnVsbCAtbmUgJHcpIHsKICAgICAgICAkd3N0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJHcgJ3N0YXRlJykKICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2RvbmUnKSB7IFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKTsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZmFpbGVkJykgewogICAgICAgICAgICBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzaykKICAgICAgICAgICAgJHdoeSA9IEdldC1Qcm9wICRTdGVwICdlcnJvcicKICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdjb2RlJykpIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdtZXNzYWdlJykpCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICAkdCA9IEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoW3N0cmluZ10kdy50YXNrKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICR5b3VuZyA9ICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gKENvbnZlcnRUby1VdGNUaW1lICR3LnN0YXJ0ZWRBdCkpLlRvdGFsU2Vjb25kcyAtbHQgMzApCiAgICAgICAgaWYgKC1ub3QgJHlvdW5nIC1hbmQgKCRudWxsIC1lcSAkdCAtb3IgW3N0cmluZ10kdC5TdGF0ZSAtbmUgJ1J1bm5pbmcnKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnd29ya19zdG9wcGVkJyAnVGhlIHdvcmsgdGFzayBzdG9wcGVkIGJlZm9yZSBpdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYklkIC1uZSAnJykgewogICAgICAgICRpbmZvID0gUmVhZC1TdGVwSm9iICRTdGVwCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgam9iID0gJGluZm8gfQogICAgICAgIGlmICgtbm90ICRpbmZvLmZvdW5kKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdqb2JfdmFuaXNoZWQnICdUaGUgam9iIGNhbm5vdCBiZSBmb3VuZCBhbnkgbW9yZSwgYW5kIHdhcyBub3Qgc2VlbiB0byBmaW5pc2guJzsgcmV0dXJuIH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRpbmZvLmpvYlN0YXRlCiAgICAgICAgaWYgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgewogICAgICAgICAgICAkcHJvZ3Jlc3MgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgcGVyY2VudCA9IFtpbnRdJGluZm8ucGVyY2VudCB9CiAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICRwcm9ncmVzcwogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgNyAtYW5kIFtpbnRdJGluZm8uZXJyb3JDb2RlIC1lcSAwKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA4KSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY2FuY2VsZWQnICdUaGUgam9iIHdhcyBjYW5jZWxlZC4nOyByZXR1cm4gfQogICAgICAgICR0ZXh0ID0gW3N0cmluZ10kaW5mby5lcnJvckRlc2NyaXB0aW9uCiAgICAgICAgaWYgKCR0ZXh0IC1lcSAnJykgeyAkdGV4dCA9ICdUaGUgam9iIGVuZGVkIHdpdGggSHlwZXItViBlcnJvciBjb2RlICcgKyBbc3RyaW5nXSRpbmZvLmVycm9yQ29kZSArICcuJyB9CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJHRleHQKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgQSBzdGVwIHdpdGggbm8gam9iOiBhc2sgZm9yIGl0cyBlZmZlY3QuCiAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdUZXN0LVN0ZXAtJyArICRraW5kICsgJy0nICsgJG5hbWUpICRFICRTdGVwICRudWxsCiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZmFpbGVkJykgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHN0ZXAgZGlkIG5vdCBoYXZlIHRoZSBlZmZlY3QgaXQgc2hvdWxkLic7IHJldHVybiB9Cn0KCiMgLS0tLSByb2xsaW5nIGJhY2s6IGVhY2ggdG91Y2hlZCBzdGVwJ3Mgcm9sbGJhY2ssIG5ld2VzdCBmaXJzdCwgZnJvbSB0aGUgc2FmZSBzdGF0ZTsgbm90aGluZyBpcyBkZWxldGVkIGJ1dCB0aHJvdWdoIFJlbW92ZS1GaWxlU2FmZWx5IC0tLS0KZnVuY3Rpb24gU3RlcC1Sb2xsYmFjaygkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgICRwZW5kaW5nID0gQCgkc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncGVuZGluZycgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncm9sbGVkX2JhY2snIH0pCiAgICBpZiAoJHBlbmRpbmcuQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3JvbGxlZF9iYWNrJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHBlbmRpbmdbJHBlbmRpbmcuQ291bnQgLSAxXQogICAgJHJiID0gR2V0LVByb3AgJHN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycpIHsKICAgICAgICAkaWRzID0gJG51bGwKICAgICAgICAkcmF3ID0gR2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJEUub3BJZCkgJ2lkcycKICAgICAgICBpZiAoJG51bGwgLW5lICRyYXcgLWFuZCBbc3RyaW5nXSRyYXcgLW5lICcnKSB7ICRpZHMgPSBAKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRyYXcpKSB9CiAgICAgICAgJG5hbWUgPSAnVW5kby0nICsgW3N0cmluZ10kcmIKICAgICAgICBpZiAoLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdub3Rfc3VwcG9ydGVkJyAnVGhpcyB2ZXJzaW9uIG9mIHRoZSBydW5uZXIgY2Fubm90IHVuZG8gdGhhdCBzdGVwLic7IHJldHVybiB9CiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRuYW1lICRFICRzdGVwICRpZHMgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICR3aHkuY29kZSAkd2h5Lm1lc3NhZ2UKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRzdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdyb2xsZWRfYmFjayc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gb25lIHBhc3Mgb3ZlciBvbmUgZW50cnkgLS0tLQpmdW5jdGlvbiBTdGVwLU9wRW50cnkoJEUpIHsKICAgIGlmIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1hbmQgJG51bGwgLWVxICRFLmFja0F0KSB7CiAgICAgICAgU2V0LVByb3AgJEUgJ2Fja0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAncnVubmluZycKICAgICAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgIH0gZWxzZWlmIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAncnVubmluZycgLWFuZCAkbnVsbCAtZXEgJEUuYWNrQXQpIHsKICAgICAgICAjIEEgUmVzdW1lIG9yIFJvbGwgYmFjayBzZXQgdGhlIHN0YXRlIGFuZCBjbGVhcmVkIHRoZSBhY2tub3dsZWRnZW1lbnQuCiAgICAgICAgU2V0LVByb3AgJEUgJ2Fja0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgICAgICRFID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRFIC1vciBbc3RyaW5nXSRFLnN0YXRlIC1uZSAncnVubmluZycpIHsgcmV0dXJuIH0KICAgIGlmICgtbm90IChJbXBvcnQtU3RlcHNGb3IgJEUpKSB7CiAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ2ZpbGVzX2NoYW5nZWQnICdUaGUgc3RlcHMgZmlsZSBvZiB0aGlzIG9wZXJhdGlvbiBpcyBtaXNzaW5nIG9yIHdhcyBjaGFuZ2VkLiBOb3RoaW5nIHdhcyBzdGFydGVkLicKICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmIChbc3RyaW5nXSRFLmRpcmVjdGlvbiAtZXEgJ3JvbGxiYWNrJykgeyBTdGVwLVJvbGxiYWNrICRFOyByZXR1cm4gfQogICAgJHRvZG8gPSBAKCRFLnN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ2RvbmUnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIH0pCiAgICBpZiAoJHRvZG8uQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3N1Y2NlZWRlZCc7IHJldHVybiB9CiAgICAkc3RlcCA9ICR0b2RvWzBdCiAgICBzd2l0Y2ggKFtzdHJpbmddJHN0ZXAuc3RhdGUpIHsKICAgICAgICAncGVuZGluZycgeyBTdGFydC1TdGVwICRFICRzdGVwIH0KICAgICAgICAncnVubmluZycgeyBXYXRjaC1TdGVwICRFICRzdGVwIH0KICAgICAgICBkZWZhdWx0IHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ3J1bm5lcl9zdG9wcGVkJyAnQSBzdGVwIHdhcyBsZWZ0IGluIGFuIHVuY2xlYXIgc3RhdGUuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICB9Cn0KCiMgLS0tLSBob3VzZWtlZXBpbmc6IHRvbWJzdG9uZXMsIG9sZCBmaWxlcywgYSBob2xkIHdob3NlIGVudHJ5IGlzIGdvbmUgLS0tLQpmdW5jdGlvbiBJbnZva2UtUHJ1bmluZyB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGVuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgJGUuZW5kZWRBdAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlbmRlZCAtYW5kICgkbm93IC0gJGVuZGVkKS5Ub3RhbERheXMgLWdlIDMwKSB7CiAgICAgICAgICAgICAgICBOZXctT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkaWQpCiAgICAgICAgICAgICAgICBTZXQtT3BWYWx1ZSAoJ1RvbWJzdG9uZXNcJyArICRpZCkgJ3RvbWJzdG9uZScgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAoTmV3LU9wVG9tYnN0b25lICRlKSAtQ29tcHJlc3MpCiAgICAgICAgICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRpZCkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVG9tYnN0b25lcycpKSB7CiAgICAgICAgICAgICR0ID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJHQgPSBSZWFkLU9wSnNvbiAoJ1RvbWJzdG9uZXNcJyArICRpZCkgJ3RvbWJzdG9uZScgfSBjYXRjaCB7ICR0ID0gJG51bGwgfQogICAgICAgICAgICAkZW5kZWQgPSAkbnVsbAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICR0KSB7ICRlbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkdCAnZW5kZWRBdCcpIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZW5kZWQgLWFuZCAoJG5vdyAtICRlbmRlZCkuVG90YWxEYXlzIC1nZSAzNjUpIHsgUmVtb3ZlLU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGlkKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdIb2xkJykpIHsKICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAoLW5vdCAoR2V0LUVudHJ5T3BlbiAkZSkgLWFuZCBbc3RyaW5nXSRlLnN0YXRlIC1uZSAnaW50ZXJydXB0ZWQnKSkgeyBSZW1vdmUtSG9zdEhvbGQgJGlkIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyBTdGVwcyBmaWxlcyBhbmQgb2xkZXIgcnVubmVyIGZpbGVzIHRoYXQgbm8gb3BlbiBlbnRyeSBhbmQgbm8gdGFzayBuYW1lcyBhcmUgcmVtb3ZlZCAob25seSB0aHJvdWdoIFJlbW92ZS1Pd25GaWxlKS4KZnVuY3Rpb24gUmVtb3ZlLVN0YWxlUnVubmVyRmlsZXMoW3N0cmluZ1tdXSRLZWVwU3RlcHMpIHsKICAgICRkaXIgPSBHZXQtUnVubmVyRm9sZGVyCiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRkaXIgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmLk5hbWUgLW1hdGNoICdeaHZydW4tKFswLTlhLWZdezh9KVwucHMxJCcpIHsKICAgICAgICAgICAgaWYgKCRmLk5hbWUgLW5lICgnaHZydW4tJyArIChbc3RyaW5nXSRIdlJ1blNoYSkuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICAgICB9IGVsc2VpZiAoJGYuTmFtZSAtbWF0Y2ggJy1zdGVwcy0oWzAtOWEtZl17OH0pXC5wc20xJCcpIHsKICAgICAgICAgICAgaWYgKEAoJEtlZXBTdGVwcykgLW5vdGNvbnRhaW5zICRNYXRjaGVzWzFdKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgICAgIH0KICAgIH0KfQojIE5vdGhpbmcgb2Ygb3VycyBpcyBrZXB0IG9uY2UgdGhlIGFnZW50IGlzIGdvbmUgYW5kIG5vdGhpbmcgaXMgb3BlbjogdGhlIHRhc2tzLCB0aGUgZmlsZXMsIHRoZSBqb3VybmFsLCB0aGUgaG9sZHMuCmZ1bmN0aW9uIEludm9rZS1TZWxmQ2xlYW4gewogICAgaWYgKCRudWxsIC1uZSAoR2V0LVNlcnZpY2UgLU5hbWUgRWFzeVJNTUFnZW50IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUgLWFuZCAoKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIH0KICAgIGZvcmVhY2ggKCR0IGluIEAoR2V0LVNjaGVkdWxlZFRhc2sgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5UYXNrTmFtZS5TdGFydHNXaXRoKCdFYXN5Uk1NIEh5cGVyLVYgJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSB9KSkgeyBSZW1vdmUtV29ya1Rhc2sgJHQuVGFza05hbWUgfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAoR2V0LVJ1bm5lckZvbGRlcikKICAgIFJlbW92ZS1PcFJlZ2lzdHJ5CiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIHRoZSBsb29wIC0tLS0KZnVuY3Rpb24gV3JpdGUtUnVubmVySW5mbyB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgICAgICAkaW5mbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwaWQgPSAkUElEOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBodnJ1blNoYSA9IFtzdHJpbmddJEh2UnVuU2hhOyBqb3VybmFsVmVyc2lvbiA9IDEgfQogICAgICAgIFNldC1PcFZhbHVlICcnICdSdW5uZXInIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGluZm8gLUNvbXByZXNzKQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgT25lIHBhc3M6IGV2ZXJ5IG9wZW4gZW50cnkgZ2V0cyBvbmUgc3RlcCBvZiB3b3JrLiBSZXR1cm5zIGhvdyBtYW55IGVudHJpZXMgYXJlIG9wZW4gKHJ1bm5pbmcsIG9yIHdhaXRpbmcgdG8gYmUgYWNrbm93bGVkZ2VkKS4KZnVuY3Rpb24gSW52b2tlLVJ1bm5lclBhc3MoJFNlZW4pIHsKICAgICRvcGVuID0gMAogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUpIHsgY29udGludWUgfQogICAgICAgIGlmICgkU2Vlbi5Db250YWluc0tleSgkaWQpIC1hbmQgW2ludF0kZS5yZXZpc2lvbiAtbHQgW2ludF0kU2VlblskaWRdKSB7CiAgICAgICAgICAgIGlmIChHZXQtRW50cnlPcGVuICRlKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnam91cm5hbF9yb2xsZWRfYmFjaycgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gd2VudCBiYWNrIHRvIGFuIGVhcmxpZXIgc3RhdGUuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgICRTZWVuWyRpZF0gPSBbaW50XSRlLnJldmlzaW9uCiAgICAgICAgaWYgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb3BlbisrCiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICB0cnkgeyBTdGVwLU9wRW50cnkgJGUgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkICRpZCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRvcGVuCn0KZnVuY3Rpb24gSW52b2tlLVJ1bm5lckJvZHkgewogICAgV3JpdGUtUnVubmVySW5mbwogICAgSW52b2tlLVN0YXJ0dXBTY2FuCiAgICAkbnVsbCA9IFdhaXQtSHlwZXJWU2VydmljZXMKICAgICRzZWVuID0gQHt9CiAgICAkaWRsZSA9IDAKICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJG9wZW4gPSBJbnZva2UtUnVubmVyUGFzcyAkc2VlbgogICAgICAgIGlmICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGxhc3RQcnVuZSkuVG90YWxNaW51dGVzIC1nZSA2MCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICAka2VlcCA9IEAoKQogICAgICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgJGtlZXAgKz0gKFtzdHJpbmddJGUuc3RlcHNTaGEpLlN1YnN0cmluZygwLCBbbWF0aF06Ok1pbig4LCAoW3N0cmluZ10kZS5zdGVwc1NoYSkuTGVuZ3RoKSkgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzICRrZWVwCiAgICAgICAgICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICB9CiAgICAgICAgaWYgKCRvcGVuIC1ndCAwKSB7ICRpZGxlID0gMCB9IGVsc2UgeyAkaWRsZSArPSAoR2V0LVJ1bm5lclNlY29uZHMpIH0KICAgICAgICBpZiAoJGlkbGUgLWdlIDMwKSB7CiAgICAgICAgICAgIEludm9rZS1QcnVuaW5nCiAgICAgICAgICAgIGlmIChJbnZva2UtU2VsZkNsZWFuKSB7IHJldHVybiB9CiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyAoR2V0LVJ1bm5lclNlY29uZHMpCiAgICB9Cn0KZnVuY3Rpb24gSW52b2tlLU9wUnVubmVyIHsKICAgICRteCA9IE5ldy1OYW1lZE11dGV4ICdHbG9iYWxcRWFzeVJNTS1IeXBlclYtUnVubmVyJwogICAgJGdvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGdvdCA9ICRteC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGdvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRnb3QpIHsgJG14LkRpc3Bvc2UoKTsgcmV0dXJuIH0KICAgIHRyeSB7CiAgICAgICAgdHJ5IHsgSW52b2tlLVJ1bm5lckJvZHkgfSBjYXRjaCB7CiAgICAgICAgICAgICMgVGhlIGxvb3AncyBvd24gZmFpbHVyZSBpcyBrZXB0IGZvciB3aG9ldmVyIGxvb2tzLCBhbmQgdGhlIG5leHQgc3RhcnQgb2YgdGhlIHJ1bm5lciBiZWdpbnMgd2l0aCB0aGUgc3RhcnR1cCBzY2FuLgogICAgICAgICAgICB0cnkgeyBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyRXJyb3InICgoR2V0LU5vd1RleHQpICsgJyAnICsgW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7CiAgICAgICAgdHJ5IHsgJG14LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkbXguRGlzcG9zZSgpCiAgICB9Cn0KIyBXaGF0IHRoZSB0YXNrJ3MgY29tbWFuZCBzZXQgKEh2IHZhcmlhYmxlcykgc2F5cyB0byBkbzogdGhlIHJ1bm5lciwgb3Igb25lIHdvcmsgdGFzay4KZnVuY3Rpb24gU3RhcnQtSHZFbnRyeSB7CiAgICAkbW9kZSA9IEdldC1WYXJpYWJsZSAtTmFtZSBIdk1vZGUgLVZhbHVlT25seSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKFtzdHJpbmddJG1vZGUgLWVxICd3b3JrJykgewogICAgICAgIEludm9rZS1PcFdvcmsgKFtzdHJpbmddKEdldC1WYXJpYWJsZSAtTmFtZSBIdk9wIC1WYWx1ZU9ubHkpKSAoW2ludF0oR2V0LVZhcmlhYmxlIC1OYW1lIEh2U3RlcCAtVmFsdWVPbmx5KSkKICAgICAgICByZXR1cm4KICAgIH0KICAgIEludm9rZS1PcFJ1bm5lcgp9CgpTdGFydC1IdkVudHJ5Cg=='))
$HvRunSha = 'b9a69f69002c6abb237a113f3e101d9aa4d71fd2183c8367a69a6c3e7bafe18c'
$HvStepsPrefix = 'ops'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''))
$HvStepsSha = ''

# @runner
try {
    Import-HyperV
    if (-not (Test-Param 'opId') -or -not (Test-Param 'epoch')) { Stop-With 'invalid_params' 'The request does not name the operation and its epoch.' }
    # The server sends the IDs of every VM it knows. Without them nothing is undone: not deleting is always safe.
    if (-not (Test-Param '_registeredVmIds')) { Stop-With 'command_failed' 'The server did not send the list of virtual machines, so nothing was undone.' }
    $r = Resume-OpEntry (Get-Text $p 'opId') ([int]$p.epoch) 'rollback' (ConvertTo-RegisteredSet $p._registeredVmIds) $HvRunText $HvRunSha
    Write-Result $true ([ordered]@{ opId = $r.opId; epoch = $r.epoch; state = 'running'; direction = 'rollback' }) $null $null
} catch {
    Stop-ForHyperVError $_
}
