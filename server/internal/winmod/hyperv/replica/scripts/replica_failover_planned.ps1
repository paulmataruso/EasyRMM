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

# Replica helpers (WP-R, ADR-0117). The scripts of this package read a VM's replication from Hyper-V by the VM's ID and allow only the
# transitions of one table. The block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1 (the runner's file has
# no $p and cannot see this one), and a test compares it, and its table with table.go.

# ==== replica rules (WP-R): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares it ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
# One row is "<action>|<mode>|<state>": the action may start when the VM's replication mode and state are these (enum names in snake
# case). Anything not listed is refused. The same rows are in table.go.
function Get-RpTable {
    return @(
        'enable|none|disabled',
        'failover_test_start|replica|replicating',
        'failover_test_stop|replica|replicating',
        'failover_prepare|primary|replicating',
        'failover_cancel|primary|prepared_for_failover',
        'failover_switch|replica|replicating',
        'failover_unplanned|replica|replicating',
        'failover_complete|replica|failed_over_waiting_completion',
        'failover_rollback|replica|failed_over_waiting_completion',
        'reverse|replica|failed_over_waiting_completion',
        'reverse|replica|failed_over',
        'suspend|primary|replicating',
        'resume|primary|suspended',
        'resume|primary|error',
        'resync|primary|resynchronize_suspended',
        'remove|primary|ready_for_initial_replication',
        'remove|primary|initial_replication_in_progress',
        'remove|primary|waiting_for_initial_replication',
        'remove|primary|replicating',
        'remove|primary|suspended',
        'remove|primary|error',
        'remove|primary|resynchronize_suspended',
        'remove|replica|waiting_for_initial_replication',
        'remove|replica|replicating',
        'remove|replica|suspended',
        'remove|replica|error',
        'remove|replica|resynchronize_suspended',
        'remove|replica|failed_over'
    )
}
# The VM's REAL replication, read from Hyper-V now by the VM's ID (a fresh read each time): {vm, id, state, mode, health}.
function Get-RpSnapshot([string]$fn_VmId) {
    $fn_g = [guid]::Empty
    if (-not [guid]::TryParse($fn_VmId, [ref]$fn_g)) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $fn_found = @(Hyper-V\Get-VM -Id $fn_g -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $fn_v = $fn_found[0]
    return [pscustomobject][ordered]@{
        vm = $fn_v
        id = (ConvertTo-GuidText $fn_v.Id)
        state = (ConvertTo-EnumText (Get-Prop $fn_v 'ReplicationState'))
        mode = (ConvertTo-EnumText (Get-Prop $fn_v 'ReplicationMode'))
        health = (ConvertTo-EnumText (Get-Prop $fn_v 'ReplicationHealth'))
    }
}
function Test-RpAllowed([string]$fn_Action, $fn_Snap) {
    return (@(Get-RpTable) -contains ($fn_Action + '|' + [string]$fn_Snap.mode + '|' + [string]$fn_Snap.state))
}
function Assert-RpAllowed([string]$fn_Action, $fn_Snap) {
    if (-not (Test-RpAllowed $fn_Action $fn_Snap)) {
        Stop-With 'replica_state' ('The replication of this virtual machine is in mode "' + [string]$fn_Snap.mode + '", state "' + [string]$fn_Snap.state + '", which does not allow this.')
    }
}
# The actions that may start on this snapshot, sorted.
function Get-RpAllowedList($fn_Snap) {
    $fn_out = @()
    foreach ($fn_row in @(Get-RpTable)) {
        $fn_part = $fn_row.Split('|')
        if ($fn_part[1] -eq [string]$fn_Snap.mode -and $fn_part[2] -eq [string]$fn_Snap.state -and $fn_out -notcontains $fn_part[0]) { $fn_out += $fn_part[0] }
    }
    return @($fn_out | Sort-Object)
}
# Hyper-V's own rule for the Kerberos (HTTP) listener, found by its internal name, never by its (translated) display name.
function Get-RpFirewallRule {
    return (@(Get-NetFirewallRule -Name 'VIRT-HVRHTTPL-In-TCP-NoScope' -ErrorAction SilentlyContinue) | Select-Object -First 1)
}
function Test-RpRuleEnabled($fn_Rule) {
    $fn_e = Get-Prop $fn_Rule 'Enabled'
    return ($null -ne $fn_e -and $fn_e.ToString() -eq 'True')
}
# The planned switch-over reverses the replication, which makes THIS host (the old primary) the receiver of the new primary's replication. Hyper-V
# lets it do that only when this host is a replication server that accepts the new primary (Kerberos over HTTP port 80, the listener's firewall
# rule, an authorization entry for the new primary) AND the virtual machine itself names the new primary as allowed (its AllowedPrimaryServer).
# The entry for the new primary, found the way Hyper-V names it (the full name, or the same first label), or $null.
function Find-RpReverseEntry([string]$fn_Server) {
    $fn_short = $fn_Server.Split('.')[0]
    foreach ($fn_e in @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue)) {
        $fn_n = [string](Get-Prop $fn_e 'AllowedPrimaryServer')
        if ($fn_n -ne '' -and ($fn_n.Equals($fn_Server, [StringComparison]::OrdinalIgnoreCase) -or $fn_n.Split('.')[0].Equals($fn_short, [StringComparison]::OrdinalIgnoreCase))) { return $fn_e }
    }
    return $null
}
# Refuses (replica_reverse_not_ready) unless this host can receive the reversed replication from $fn_NewPrimary; returns the authorization entry.
function Assert-RpReverseReady([string]$fn_NewPrimary) {
    if ($fn_NewPrimary -eq '') { Stop-With 'replica_reverse_not_ready' 'The replica server of this virtual machine is not known, so the reversed replication cannot be prepared.' }
    $fn_srv = Hyper-V\Get-VMReplicationServer
    $fn_ok = ((Get-Prop $fn_srv 'ReplicationEnabled') -eq $true -and [int](Get-Prop $fn_srv 'KerberosAuthenticationPort') -eq 80 -and (ConvertTo-EnumText (Get-Prop $fn_srv 'AllowedAuthenticationType')).Contains('kerberos'))
    if (-not $fn_ok) { Stop-With 'replica_reverse_not_ready' ('This computer cannot receive the reversed replication: it is not set up as a replication server for Kerberos over HTTP (port 80). Use "Allow this host to receive replicas" on this computer, naming ' + $fn_NewPrimary + ' as the primary, and try again. Nothing was changed.') }
    $fn_rule = Get-RpFirewallRule
    if ($null -eq $fn_rule -or -not (Test-RpRuleEnabled $fn_rule)) { Stop-With 'replica_reverse_not_ready' ('This computer cannot receive the reversed replication: the firewall rule for the Hyper-V Replica HTTP listener is missing or off. Use "Allow this host to receive replicas" on this computer, naming ' + $fn_NewPrimary + ' as the primary, and try again. Nothing was changed.') }
    $fn_entry = Find-RpReverseEntry $fn_NewPrimary
    if ($null -eq $fn_entry) { Stop-With 'replica_reverse_not_ready' ('This computer does not allow ' + $fn_NewPrimary + ' as a primary server, so it cannot receive the reversed replication. Use "Allow this host to receive replicas" on this computer, naming ' + $fn_NewPrimary + ' as the primary, and try again. Nothing was changed.') }
    return $fn_entry
}
# The unplanned failover (ADR-0115 section 6.2): the replica's own primary server, as Hyper-V names it, must be the host the server found to be
# down (the same first label). Otherwise the host named is not this replica's primary, and raising the replica could run a second copy while
# its real primary still runs.
function Assert-RpPrimaryIs($fn_Vm, [string]$fn_Primary) {
    $fn_have = [string](Get-Prop (Hyper-V\Get-VMReplication -VM $fn_Vm -ErrorAction Stop | Select-Object -First 1) 'PrimaryServerName')
    if ($fn_Primary -eq '' -or $fn_have -eq '' -or -not $fn_have.Split('.')[0].Equals($fn_Primary.Split('.')[0], [StringComparison]::OrdinalIgnoreCase)) {
        Stop-With 'replica_peer_mismatch' 'This replica''s primary server is not the host that was found to be down, so nothing was started. Name the host this virtual machine replicates from.'
    }
}
# A recovery point of this replica, by its ID: a checkpoint of one of the three Replica types. Hyper-V keeps only the newest ones, so a point
# that was read a while ago may be gone.
function Get-RpRecoveryPoint($fn_Vm, [string]$fn_Id) {
    $fn_g = [guid]::Empty
    if ([guid]::TryParse($fn_Id, [ref]$fn_g)) {
        $fn_want = ConvertTo-GuidText $fn_g
        $fn_types = @('replica', 'app_consistent_replica', 'synced_replica')
        foreach ($fn_s in @(Hyper-V\Get-VMSnapshot -VM $fn_Vm -ErrorAction Stop)) {
            if ((ConvertTo-GuidText $fn_s.Id) -eq $fn_want -and $fn_types -contains (ConvertTo-EnumText (Get-Prop $fn_s 'SnapshotType'))) { return $fn_s }
        }
    }
    Stop-With 'recovery_point_missing' 'The recovery point that was chosen is not on this host any more: Hyper-V keeps only the newest ones. Read the recovery points again and choose one. Nothing was started.'
}
# The virtual machines that still need this computer as a replica server: its replicas, and a primary prepared for a planned failover (the
# switch-over reverses the replication back to this computer).
function Get-RpReceiving {
    $fn_out = @()
    foreach ($fn_v in @(Hyper-V\Get-VM | Sort-Object -Property Name)) {
        $fn_mode = ConvertTo-EnumText (Get-Prop $fn_v 'ReplicationMode')
        $fn_prepared = ($fn_mode -eq 'primary' -and (ConvertTo-EnumText (Get-Prop $fn_v 'ReplicationState')) -eq 'prepared_for_failover')
        if ($fn_mode -eq 'replica' -or $fn_mode -eq 'extended_replica' -or $fn_prepared) { $fn_out += [string]$fn_v.Name }
    }
    return @($fn_out)
}
function Assert-RpNothingReceives {
    $fn_names = @(Get-RpReceiving)
    if ($fn_names.Count -eq 0) { return }
    $fn_shown = (@($fn_names | Select-Object -First 10) -join ', ')
    if ($fn_names.Count -gt 10) { $fn_shown = $fn_shown + ' and ' + [string]($fn_names.Count - 10) + ' more' }
    Stop-With 'replica_vms_receiving' ('This computer still receives replication for: ' + $fn_shown + '. Remove replication from these virtual machines first (finish or cancel a failover that is under way). Nothing was changed.')
}
# The primaries the replication server allows: {primary, storage, trustGroup}. Hyper-V names the folder in one of two properties.
function Get-RpEntryRows {
    $fn_out = @()
    foreach ($fn_a in @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue)) {
        $fn_storage = [string](Get-Prop $fn_a 'ReplicaStorageLocation')
        if ($fn_storage -eq '') { $fn_storage = [string](Get-Prop $fn_a 'ReplicaServerStorageLocation') }
        $fn_out += [pscustomobject]@{ primary = [string](Get-Prop $fn_a 'AllowedPrimaryServer'); storage = $fn_storage; trustGroup = [string](Get-Prop $fn_a 'TrustGroup') }
    }
    return @($fn_out)
}
# ==== end of the shared block ====

# A failover cluster node is refused: the replica broker of a cluster is wave 3's.
function Test-RpClusterNode {
    $fn_svc = Get-Service -Name ClusSvc -ErrorAction SilentlyContinue
    return ($null -ne $fn_svc -and [string]$fn_svc.StartType -ne 'Disabled' -and [int]$fn_svc.Status -eq 4)
}
# The other server must not be this one: the first label of its name is not this computer's name.
function Assert-RpOtherServer([string]$fn_Server) {
    $fn_first = $fn_Server.Split('.')[0]
    if ($fn_first.Equals([Environment]::MachineName, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-With 'replica_same_host' 'The other server is this computer. Name the other Hyper-V host.'
    }
}
# The VM must not be named by an operation of this computer that is still open (running, or interrupted and waiting for a person).
function Assert-RpNoOpen([string]$fn_VmId) {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_s = [string]$fn_e.state
        if ($fn_s -ne 'starting' -and $fn_s -ne 'running' -and $fn_s -ne 'interrupted') { continue }
        if (([string](Get-Prop $fn_e 'vmId')).ToLowerInvariant() -eq $fn_VmId) {
            Stop-With 'vm_busy' 'An operation on this virtual machine is still open on this computer. Finish, resume or close it first.'
        }
    }
}
# The guest can only be asked to shut down when its Shutdown service (by its GUID) is enabled and answers.
function Assert-RpShutdown($fn_Vm) {
    $fn_want = '9f8233ac-be49-4c79-8ee3-e7e1985b2077'
    $fn_svc = @(Hyper-V\Get-VMIntegrationService -VM $fn_Vm | Where-Object { ([string]$_.Id).Split('\')[-1].ToLowerInvariant() -eq $fn_want })
    if ($fn_svc.Count -ne 1 -or (Get-Prop $fn_svc[0] 'Enabled') -ne $true -or (ConvertTo-EnumText (Get-Prop $fn_svc[0] 'PrimaryOperationalStatus')) -ne 'ok') {
        Stop-With 'no_integration' 'The virtual machine cannot be asked to shut down: its Shutdown integration service is off or not answering.'
    }
}
# Rule 7: what shields the replica VM's configuration and its virtual TPM. A VM with this ID that is registered or planned on this computer,
# or a virtual TPM of it, makes them protected; nothing in this package deletes either, and none of its operations records a file as a
# leftover. {protected, reasons}.
function Get-RpProtection([string]$fn_VmId) {
    $fn_reasons = @()
    $fn_reg = @(Hyper-V\Get-VM -Id ([guid]$fn_VmId) -ErrorAction SilentlyContinue)
    if ($fn_reg.Count -gt 0) {
        $fn_reasons += 'registered'
        try { if ((Hyper-V\Get-VMSecurity -VM $fn_reg[0] -ErrorAction Stop).TpmEnabled -eq $true) { $fn_reasons += 'vtpm' } } catch { $null = $_ }
    }
    foreach ($fn_pcs in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) {
        if ((ConvertTo-GuidText $fn_pcs.Name) -eq $fn_VmId) { $fn_reasons += 'planned'; break }
    }
    return [ordered]@{ protected = ($fn_reasons.Count -gt 0); reasons = @($fn_reasons) }
}
# The state of a VM as the compact text a result's old and new carry.
function ConvertTo-RpAudit($fn_Snap) {
    return (ConvertTo-AuditText ([ordered]@{ state = [string]$fn_Snap.state; mode = [string]$fn_Snap.mode; health = [string]$fn_Snap.health }))
}
function New-RpDone($fn_Old, $fn_Snap) {
    return [ordered]@{
        done = $true
        old = (ConvertTo-RpAudit $fn_Old)
        new = (ConvertTo-RpAudit $fn_Snap)
        state = [string]$fn_Snap.state
        mode = [string]$fn_Snap.mode
        health = [string]$fn_Snap.health
        protection = (Get-RpProtection $fn_Snap.id)
    }
}

# This computer's own full name, as it reports it (the server compares it with a replica server's name that has dots in it).
function Get-RpFqdn {
    $fn_cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
    if ($null -eq $fn_cs) { return '' }
    $fn_name = [string]$fn_cs.DNSHostName
    if ($fn_name -eq '') { return '' }
    if ($fn_cs.PartOfDomain -eq $true -and [string]$fn_cs.Domain -ne '') { return ($fn_name + '.' + [string]$fn_cs.Domain).ToLowerInvariant() }
    return $fn_name.ToLowerInvariant()
}
# What may leave a copy unbootable on another host: a virtual TPM or a shielded VM (the key protector belongs to the host), Secure Boot.
function Get-RpRisks($fn_Vm) {
    $fn_out = @()
    try {
        $fn_sec = Hyper-V\Get-VMSecurity -VM $fn_Vm -ErrorAction Stop
        if ((Get-Prop $fn_sec 'TpmEnabled') -eq $true) { $fn_out += 'vtpm' }
        if ((Get-Prop $fn_sec 'Shielded') -eq $true) { $fn_out += 'shielded' }
    } catch { $null = $_ }
    try {
        $fn_fw = Hyper-V\Get-VMFirmware -VM $fn_Vm -ErrorAction Stop
        if ((ConvertTo-EnumText (Get-Prop $fn_fw 'SecureBoot')) -eq 'on') { $fn_out += 'secure_boot' }
    } catch { $null = $_ }
    return @($fn_out)
}

# What was on this computer before EasyRMM made it a replica server, as replica_configure_host recorded it in the journal ({enabled,
# authentication, port, entryExisted, firewallEnabled}), or $null. Only set-ups after the last finished stop count. Of those, the latest one
# that found the server off began what is there now; when none did, the oldest one.
function Get-RpOriginal {
    $fn_sets = @()
    $fn_stopped = [datetime]::MinValue
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_kind = [string]$fn_e.kind
        if ($fn_kind -ne 'replica_configure' -and $fn_kind -ne 'replica_unconfigure') { continue }
        $fn_at = ConvertTo-UtcTime (Get-Prop $fn_e 'createdAt')
        if ($null -eq $fn_at) { continue }
        $fn_state = [string]$fn_e.state
        if ($fn_kind -eq 'replica_unconfigure') {
            if ($fn_state -eq 'succeeded' -and $fn_at -gt $fn_stopped) { $fn_stopped = $fn_at }
            continue
        }
        $fn_before = Get-Prop $fn_e.params 'before'
        if ($fn_state -ne 'rolled_back' -and $null -ne $fn_before) { $fn_sets += [pscustomobject]@{ at = $fn_at; before = $fn_before } }
    }
    $fn_sets = @($fn_sets | Where-Object { $_.at -gt $fn_stopped } | Sort-Object -Property at)
    if ($fn_sets.Count -eq 0) { return $null }
    $fn_fresh = @($fn_sets | Where-Object { (Get-Prop $_.before 'enabled') -ne $true })
    if ($fn_fresh.Count -gt 0) { return $fn_fresh[$fn_fresh.Count - 1].before }
    return $fn_sets[0].before
}
# What replica_unconfigure_host is to do: {before, plan}. before is what is there now, for Roll back. plan is {remove, serverOff, ruleOff,
# authentication}: only what EasyRMM's set-up changed. A computer that does not receive gets an empty plan. A primary EasyRMM did not
# authorize, "any server", and certificate replication are somebody else's settings and keep the server on.
# The server is EasyRMM's only while it has a primary in the trust group EasyRMM, whatever the journal says: an old record may be of a set-up
# that was turned off by hand since. Without one it is refused until the operator says to turn it off anyway ($fn_NotOurs), and then only the
# server is turned off (plan.notOurs). The journal only says what to put back on a server that is EasyRMM's.
function New-RpStopPlan([bool]$fn_NotOurs) {
    $fn_srv = Hyper-V\Get-VMReplicationServer
    $fn_rule = Get-RpFirewallRule
    $fn_ruleOn = ($null -ne $fn_rule -and (Test-RpRuleEnabled $fn_rule))
    $fn_auth = ConvertTo-EnumText (Get-Prop $fn_srv 'AllowedAuthenticationType')
    $fn_before = [pscustomobject]@{
        enabled = ((Get-Prop $fn_srv 'ReplicationEnabled') -eq $true); authentication = $fn_auth; port = [int](Get-Prop $fn_srv 'KerberosAuthenticationPort'); firewallEnabled = $fn_ruleOn
        certificatePort = [int](Get-Prop $fn_srv 'CertificateAuthenticationPort'); certificateThumbprint = [string](Get-Prop $fn_srv 'CertificateThumbprint')
    }
    $fn_plan = [pscustomobject]@{ remove = @(); serverOff = $false; ruleOff = $false; authentication = ''; notOurs = $false }
    $fn_out = [pscustomobject]@{ before = $fn_before; plan = $fn_plan }
    if (-not $fn_before.enabled) { return $fn_out }
    Assert-RpNothingReceives
    $fn_entries = @(Get-RpEntryRows)
    $fn_ours = @($fn_entries | Where-Object { $_.trustGroup -ceq 'EasyRMM' })
    if ($fn_ours.Count -eq 0) {
        if (-not $fn_NotOurs) { Stop-With 'replica_not_ours' 'EasyRMM did not set up replication on this computer. Confirm that the replication server is to be turned off anyway. Nothing was changed.' }
        $fn_plan.notOurs = $true
        $fn_plan.serverOff = $true
        return $fn_out
    }
    $fn_plan.remove = @($fn_ours)
    $fn_original = Get-RpOriginal
    if ($fn_entries.Count -gt $fn_ours.Count -or (Get-Prop $fn_srv 'ReplicationAllowedFromAnyServer') -eq $true) { return $fn_out }
    if ($null -ne $fn_original -and (Get-Prop $fn_original 'enabled') -eq $true) {
        # The server was on before: it stays on. The set-up only ever added Kerberos to certificate replication.
        if ([string](Get-Prop $fn_original 'authentication') -eq 'certificate' -and $fn_auth -eq 'certificate_and_kerberos') { $fn_plan.authentication = 'certificate' }
        $fn_plan.ruleOff = ($fn_ruleOn -and (Get-Prop $fn_original 'firewallEnabled') -ne $true)
        return $fn_out
    }
    # Certificate replication set up since then stays, without Kerberos.
    if ($fn_auth -eq 'certificate_and_kerberos') { $fn_plan.authentication = 'certificate' }
    elseif ($fn_auth -ne 'certificate') { $fn_plan.serverOff = $true }
    $fn_plan.ruleOff = ($fn_ruleOn -and (Get-Prop $fn_original 'firewallEnabled') -ne $true)
    return $fn_out
}

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojIFByaW9yaXR5IDQ6IFRhc2sgU2NoZWR1bGVyJ3MgZGVmYXVsdCwgNywgZ2l2ZXMgdGhlIHByb2Nlc3MgYmVsb3ctbm9ybWFsIENQVSwgbG93IGRpc2sgYW5kIGxvdyBtZW1vcnkgcHJpb3JpdHksIGFuZCBhIGxhcmdlIGZpbGUgdGhlbgojIHRha2VzIGFib3V0IHRocmVlIHRpbWVzIGFzIGxvbmcgdG8gcmVhZCBhbmQgY2hlY2suCiMgJGZuX1RyaWdnZXJzIGlzIGEgbGlzdCBvZiB0cmlnZ2VycyAobm9uZTogdGhlIHRhc2sgcnVucyBvbmx5IHdoZW4gc3RhcnRlZCk7ICRmbl9XaGVuQXZhaWxhYmxlIHJ1bnMgYSBtaXNzZWQgc3RhcnQgYXMgc29vbiBhcyBpdCBjYW4uCmZ1bmN0aW9uIFJlZ2lzdGVyLUhvc3RSdW5UYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsICRmbl9UcmlnZ2VycywgW2Jvb2xdJGZuX1doZW5BdmFpbGFibGUpIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtUHJpb3JpdHkgNAogICAgaWYgKCRmbl9XaGVuQXZhaWxhYmxlKSB7ICRmbl9zZXR0aW5ncy5TdGFydFdoZW5BdmFpbGFibGUgPSAkdHJ1ZSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9UcmlnZ2VycyAtYW5kIEAoJGZuX1RyaWdnZXJzKS5Db3VudCAtZ3QgMCkgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX1RyaWdnZXJzKSAtRm9yY2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLUZvcmNlCiAgICB9Cn0KCiMgQSBCSVRTIGpvYiBieSBpdHMgSUQsIGFjcm9zcyBldmVyeSB1c2VyIGFuZCBzZXNzaW9uICh0aGUgcnVubmVyIGlzIFNZU1RFTSwgYW5kIGEgcmVzdW1lIG1heSBjb21lIGZyb20gYW5vdGhlciBzZXNzaW9uKS4gR2V0LUJpdHNUcmFuc2ZlciBjYW5ub3QgdGFrZSAtSm9iSWQKIyB3aXRoIC1BbGxVc2VycyBvbiBXaW5kb3dzIFBvd2VyU2hlbGwgNS4xICh0aGUgcGFyYW1ldGVyIHNldCBjYW5ub3QgYmUgcmVzb2x2ZWQpLCBzbyB0aGUgbGlzdCBpcyBmaWx0ZXJlZDsgbm90IGZvdW5kIGlzICRudWxsLCBuZXZlciBhbiBlcnJvci4KZnVuY3Rpb24gR2V0LUJpdHNKb2JCeUlkKCRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoW3N0cmluZ10kZm5fSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2hpdCA9IEAoR2V0LUJpdHNUcmFuc2ZlciAtQWxsVXNlcnMgLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5Kb2JJZCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9oaXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5faGl0WzBdCn0KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRmbl9vaywgJGZuX2RhdGEsICRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgJGZuX3IgPSBbb3JkZXJlZF1AeyBvayA9ICRmbl9vazsgdmVyc2lvbiA9ICR2ZXJzaW9uOyBkYXRhID0gJGZuX2RhdGE7IGVycm9yID0gJG51bGwgfQogICAgaWYgKC1ub3QgJGZuX29rKSB7ICRmbl9yLmVycm9yID0gW29yZGVyZWRdQHsgY29kZSA9ICRmbl9jb2RlOyBtZXNzYWdlID0gJGZuX21lc3NhZ2UgfSB9CiAgICBbQ29uc29sZV06Ok91dC5Xcml0ZUxpbmUoJ0VBU1lSTU0tV0lOTU9ELVJFU1VMVC1WMSAnICsgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fciAtQ29tcHJlc3MgLURlcHRoIDgpKQp9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgIFdyaXRlLVJlc3VsdCAkZmFsc2UgJG51bGwgJGZuX2NvZGUgJGZuX21lc3NhZ2UKICAgIGV4aXQgMAp9CmZ1bmN0aW9uIFRlc3QtUGFyYW0oJGZuX25hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lICRwLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKQp9CmZ1bmN0aW9uIEdldC1UZXh0KCRmbl9vLCAkZm5fbmFtZSkgewogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fbyAkZm5fbmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIFtzdHJpbmddJGZuX3YKfQpmdW5jdGlvbiBHZXQtVXRjVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX3YpLlRvVW5pdmVyc2FsVGltZSgpLlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzWicpCn0KIyBBbiBlbnVtJ3MgbmFtZSBhcyBzbmFrZV9jYXNlIHRleHQgKCJSdW5uaW5nQ3JpdGljYWwiIGlzICJydW5uaW5nX2NyaXRpY2FsIikuIFN0YXRlcywgaGVhbHRoIGFuZCBzdGF0dXNlcyBhcmUgcmVhZCBhcyBlbnVtcyBhbmQKIyBuZXZlciBhcyB0aGUgd29yZHMgYSBjbWRsZXQgcHJpbnRzLCB3aGljaCBhIGxhbmd1YWdlIHBhY2sgdHJhbnNsYXRlcyAoQURSLTAwOTkgc2VjdGlvbiA1LjEpLgpmdW5jdGlvbiBDb252ZXJ0VG8tRW51bVRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3JlZ2V4XTo6UmVwbGFjZSgkZm5fdi5Ub1N0cmluZygpLCAnKD88PVthLXowLTldKSg/PVtBLVpdKScsICdfJykpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1HdWlkVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbc3RyaW5nXSRmbl92KS5Ub0xvd2VySW52YXJpYW50KCkKfQojIEEgTUFDIGFzIGFhOmJiOmNjOmRkOmVlOmZmLCBvciAnJyBmb3IgYW4gdW5hc3NpZ25lZCBvbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1NYWNUZXh0KCRmbl92KSB7CiAgICAkZm5fcyA9IChbc3RyaW5nXSRmbl92KS5SZXBsYWNlKCctJywgJycpLlJlcGxhY2UoJzonLCAnJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX3MuTGVuZ3RoIC1uZSAxMiAtb3IgJGZuX3MgLWVxICcwMDAwMDAwMDAwMDAnKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKCRmbl9zIC1yZXBsYWNlICcoLi4pKD8hJCknLCAnJDE6JykKfQojIENvbXBhY3QgSlNPTiBvZiBhIHZhbHVlIGFzIHRleHQsIGF0IG1vc3QgMyw5MDAgY2hhcmFjdGVycywgZm9yIGEgcmVzdWx0J3Mgb2xkIGFuZCBuZXcgdmFsdWVzICh0aGUgYXVkaXQgY29waWVzIG9ubHkgdGV4dCkuCmZ1bmN0aW9uIENvbnZlcnRUby1BdWRpdFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl90ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl92IC1Db21wcmVzcyAtRGVwdGggNgogICAgaWYgKCRmbl90Lkxlbmd0aCAtZ3QgMzkwMCkgeyAkZm5fdCA9ICRmbl90LlN1YnN0cmluZygwLCAzODk3KSArICcuLi4nIH0KICAgIHJldHVybiAkZm5fdAp9CgojIEEgQ0lNIG1ldGhvZCdzIHJldHVybiBjb2RlOiAwIGlzIGRvbmUsIDQwOTYgc3RhcnRlZCBhIGpvYi4gVGhlIG90aGVycyBhcmUgSHlwZXItVidzIG93biwgbWFwcGVkIGJ5IG51bWJlciwgbmV2ZXIgYnkgdGV4dC4KZnVuY3Rpb24gU3RvcC1Gb3JDaW1Db2RlKFtpbnRdJGZuX0NvZGUpIHsKICAgIHN3aXRjaCAoJGZuX0NvZGUpIHsKICAgICAgICAzMjc2OCB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlcG9ydGVkIHRoYXQgdGhlIG9wZXJhdGlvbiBmYWlsZWQuJyB9CiAgICAgICAgMzI3NjkgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgICAgIDMyNzcwIHsgU3RvcC1XaXRoICdub3Rfc3VwcG9ydGVkJyAnVGhpcyBIeXBlci1WIHZlcnNpb24gZG9lcyBub3Qgc3VwcG9ydCB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzczIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVmdXNlZCBhIHBhcmFtZXRlciBvZiB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc0IHsgU3RvcC1XaXRoICd2bV9idXN5JyAnVGhlIG9iamVjdCBpcyBpbiB1c2UgYnkgYW5vdGhlciBIeXBlci1WIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9CiAgICAgICAgMzI3NzggeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9tZW1vcnknICdUaGUgaG9zdCBkb2VzIG5vdCBoYXZlIGVub3VnaCBtZW1vcnkgZm9yIHRoaXMuJyB9CiAgICAgICAgMzI3NzkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ0h5cGVyLVYgY291bGQgbm90IGZpbmQgdGhlIGZpbGUuJyB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ0h5cGVyLVYgcmV0dXJuZWQgY29kZSAnICsgW3N0cmluZ10kZm5fQ29kZSArICcuJykKfQojIEEgY2F1Z2h0IGVycm9yLCBtYXBwZWQgYnkgdGhlIGV4Y2VwdGlvbidzIHR5cGUsIGl0cyBlcnJvciBjYXRlZ29yeSAoYW4gZW51bSkgYW5kLCB3aGVyZSBpdCBjYXJyaWVzIG9uZSwgSHlwZXItVidzIG51bWVyaWMKIyBjb2RlLiBUaGUgbWVzc2FnZSBpcyBjb3BpZWQgYXMgZGlzcGxheSB0ZXh0IG9ubHkgYW5kIGlzIG5ldmVyIHJlYWQgdG8gZGVjaWRlIGFueXRoaW5nLgpmdW5jdGlvbiBTdG9wLUZvckh5cGVyVkVycm9yKCRmbl9lcnIpIHsKICAgICRmbl9leCA9ICRmbl9lcnIuRXhjZXB0aW9uCiAgICAkZm5fdCA9ICRmbl9leC5HZXRUeXBlKCkuTmFtZQogICAgJGZuX2NhdCA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9lcnIuQ2F0ZWdvcnlJbmZvKSB7ICRmbl9jYXQgPSAkZm5fZXJyLkNhdGVnb3J5SW5mby5DYXRlZ29yeS5Ub1N0cmluZygpIH0KICAgIGlmICgkZm5fdCAtZXEgJ1VuYXV0aG9yaXplZEFjY2Vzc0V4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdQZXJtaXNzaW9uRGVuaWVkJykgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgaWYgKCRmbl90IC1lcSAnRmlsZU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX3QgLWVxICdEaXJlY3RvcnlOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdPYmplY3ROb3RGb3VuZCcpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICBpZiAoJGZuX2NhdCAtZXEgJ1Jlc291cmNlRXhpc3RzJykgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0FuIG9iamVjdCB3aXRoIHRoYXQgbmFtZSBhbHJlYWR5IGV4aXN0cy4nIH0KICAgICRmbl9jb2RlID0gR2V0LVByb3AgJGZuX2V4ICdFcnJvckNvZGUnCiAgICBpZiAoJG51bGwgLW5lICRmbl9jb2RlKSB7CiAgICAgICAgJGZuX24gPSAwCiAgICAgICAgaWYgKFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9jb2RlLCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1nZSAzMjc2OCAtYW5kICRmbl9uIC1sZSAzMjc3OSkgeyBTdG9wLUZvckNpbUNvZGUgJGZuX24gfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgYWN0aW9uIGZhaWxlZDogJyArICRmbl90ICsgJzogJyArICRmbl9leC5NZXNzYWdlKQp9CgojIFRoZSBmaXJzdCBsaW5lIG9mIGV2ZXJ5IEh5cGVyLVYgc2NyaXB0IGV4Y2VwdCBzdGF0dXMgYW5kIHRvb2xzX2luc3RhbGw6IHJlZnVzZXMsIGluIHRoaXMgb3JkZXIsIGFuIE9TIG9sZGVyIHRoYW4gU2VydmVyIDIwMTYsCiMgbWlzc2luZyBQb3dlclNoZWxsIHRvb2xzIGFuZCBhIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgdGhhdCBkb2VzIG5vdCBydW4uCmZ1bmN0aW9uIEltcG9ydC1IeXBlclYgewogICAgJGZuX2J1aWxkID0gW2ludF0oR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfT3BlcmF0aW5nU3lzdGVtKS5CdWlsZE51bWJlcgogICAgaWYgKCRmbl9idWlsZCAtbHQgMTQzOTMpIHsgU3RvcC1XaXRoICdvc191bnN1cHBvcnRlZCcgJ0h5cGVyLVYgbWFuYWdlbWVudCBuZWVkcyBXaW5kb3dzIFNlcnZlciAyMDE2IG9yIGxhdGVyLicgfQogICAgaWYgKC1ub3QgKEdldC1Nb2R1bGUgLUxpc3RBdmFpbGFibGUgLU5hbWUgSHlwZXItVikpIHsKICAgICAgICBTdG9wLVdpdGggJ21vZHVsZV9taXNzaW5nJyAnVGhlIEh5cGVyLVYgUG93ZXJTaGVsbCB0b29scyBhcmUgbm90IGluc3RhbGxlZCBvbiB0aGlzIGNvbXB1dGVyLicKICAgIH0KICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSB2bW1zIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgU3RvcC1XaXRoICdoeXBlcnZfbm90X3J1bm5pbmcnICdUaGUgSHlwZXItViBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIGlzIG5vdCBydW5uaW5nLicgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSBIeXBlci1WIC1FcnJvckFjdGlvbiBTdG9wCn0KCiMgT2JqZWN0cyBhcmUgZm91bmQgYnkgdGhlaXIgSUQsIG5ldmVyIGJ5IGEgbmFtZSBhIGNtZGxldCBjb3VsZCByZWFkIGFzIGEgd2lsZGNhcmQ6IHRoZSBJRCBpcyBwYXJzZWQgYXMgYSBHVUlELCB0aGUgY21kbGV0IGdldHMKIyAtSWQsIGFuZCBleGFjdGx5IG9uZSBvYmplY3QgbXVzdCBjb21lIGJhY2suIEEgbmFtZSBpcyBvbmx5IGV2ZXIgY29tcGFyZWQgd2l0aCAtY2VxLgpmdW5jdGlvbiBDb252ZXJ0VG8tVGFyZ2V0R3VpZChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRmbl9JZCwgW3JlZl0kZm5fZykpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2cKfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Vm0oW3N0cmluZ10kZm5fSWQsIFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkZm5fdm0gPSAkZm5fZm91bmRbMF0KICAgIGlmICgkZm5fTmFtZSAtbmUgJycgLWFuZCAtbm90IChbc3RyaW5nXSRmbl92bS5OYW1lKS5FcXVhbHMoJGZuX05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsKICAgICAgICBTdG9wLVdpdGggJ3ZtX3JlbmFtZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIGhhcyBiZWVuIHJlbmFtZWQuIFJlYWQgdGhlIGxpc3QgYWdhaW4uJwogICAgfQogICAgcmV0dXJuICRmbl92bQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRTd2l0Y2goW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBzd2l0Y2ggd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Q2hlY2twb2ludChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNoZWNrcG9pbnQgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQojIEFuIGFkYXB0ZXIgb3IgYW4gaW50ZWdyYXRpb24gc2VydmljZSBvZiBvbmUgVk06IG1hdGNoZWQgd2l0aCAtZXEgb24gaXRzIElELCBvciBvbiB0aGUgR1VJRCBhdCB0aGUgZW5kIG9mIGl0cyBJRC4KZnVuY3Rpb24gR2V0LVRhcmdldEFkYXB0ZXIoJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG5ldHdvcmsgYWRhcHRlciB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRJbnRlZ3JhdGlvbigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGludGVncmF0aW9uIHNlcnZpY2Ugd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQoKIyBXaGF0IHRoZSBzZXJ2ZXIgYWxzbyBjaGVja3Mgb24gaXRzIGxhc3QgcmVhZCBvZiB0aGUgaG9zdDogYSBjaGFuZ2UgdG8gYSBjbHVzdGVyZWQgb3Igc2hpZWxkZWQgVk0gaXMgcmVmdXNlZCBoZXJlIHRvby4KIyBUaGUgY2hlY2twb2ludCB0aGUgbWFjaGluZSBpcyBhdCBub3cgKCJOb3ciOiB0aGUgcGFyZW50IG9mIGl0cyByZWFsaXplZCBzZXR0aW5ncyksIGFzIGEgR1VJRCB0ZXh0LCBvciAnJyBmb3Igbm9uZS4gTmV2ZXIgcmVhZCBpdCBmcm9tCiMgR2V0LVZNJ3MgUGFyZW50Q2hlY2twb2ludElkOiB0aGF0IGNhbiBzdGF5IGF0IHRoZSBvbGQgdmFsdWUgZm9yIGEgbG9uZyB0aW1lIGFmdGVyIGEgY2hlY2twb2ludCB3YXMgYXBwbGllZCAoc2VlbiAxNSBzZWNvbmRzIGFuZCBtb3JlLAojIHVudGlsIHNvbWV0aGluZyBsaXN0cyB0aGUgY2hlY2twb2ludHMpLCB3aGVyZSB0aGUgc2V0dGluZ3Mgb2JqZWN0IHNob3dzIHRoZSBuZXcgb25lIGF0IG9uY2UuCmZ1bmN0aW9uIEdldC1WbU5vd0NoZWNrcG9pbnQoJGZuX1ZtKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fZm91bmQgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLkNvbmZpZ3VyYXRpb25JRCAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxIC1vciAkbnVsbCAtZXEgJGZuX2ZvdW5kWzBdLlBhcmVudCkgeyByZXR1cm4gJycgfQogICAgJGZuX3BhcmVudFJlZiA9ICRmbl9mb3VuZFswXS5QYXJlbnQKICAgICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmCiAgICBpZiAoJGZuX3BhcmVudFJlZiAtaXMgW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLkNpbUluc3RhbmNlXSkgeyAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZi5JbnN0YW5jZUlEIH0KICAgICRmbl9pZE1hdGNoID0gW3JlZ2V4XTo6TWF0Y2goJGZuX3BhcmVudFRleHQsICdNaWNyb3NvZnQ6KFswLTlBLUZhLWZdezh9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezEyfSknKQogICAgaWYgKC1ub3QgJGZuX2lkTWF0Y2guU3VjY2VzcykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2lkTWF0Y2guR3JvdXBzWzFdLlZhbHVlKQp9CmZ1bmN0aW9uIFRlc3QtVm1TaGllbGRlZCgkZm5fVm0pIHsKICAgIHRyeSB7IHJldHVybiAoKEh5cGVyLVZcR2V0LVZNU2VjdXJpdHkgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU3RvcCkuU2hpZWxkZWQgLWVxICR0cnVlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtQ2hhbmdlYWJsZSgkZm5fVm0pIHsKICAgIGlmICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKSB7IFN0b3AtV2l0aCAnY2x1c3RlcmVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgY2x1c3RlcmVkLiBNYW5hZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLicgfQogICAgaWYgKFRlc3QtVm1TaGllbGRlZCAkZm5fVm0pIHsgU3RvcC1XaXRoICdzaGllbGRlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIHNoaWVsZGVkOyBFYXN5Uk1NIGRvZXMgbm90IGNoYW5nZSBpdC4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmdbXV0kZm5fQWxsb3dlZCkgewogICAgaWYgKCRmbl9BbGxvd2VkIC1ub3Rjb250YWlucyAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkpIHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1PZmYoJGZuX1ZtKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpIC1uZSAnb2ZmJykgeyBTdG9wLVdpdGggJ3ZtX211c3RfYmVfb2ZmJyAnVHVybiB0aGUgdmlydHVhbCBtYWNoaW5lIG9mZiBmaXJzdDsgSHlwZXItViBkb2VzIG5vdCBhbGxvdyB0aGlzIGNoYW5nZSB3aGlsZSBpdCBydW5zLicgfQp9CiMgVk1NUyBtYXkgYmUgbWVyZ2luZywgZXhwb3J0aW5nIG9yIHNuYXBzaG90dGluZzogaXRzIHNlY29uZGFyeSBvcGVyYXRpb25hbCBzdGF0dXMgKGFuIGVudW0pIHNheXMgc28sIEVhc3lSTU0ncyBvd24gcnVuIHRhYmxlIGRvZXMgbm90LgpmdW5jdGlvbiBUZXN0LVZtQnVzeSgkZm5fVm0pIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1ZtLlNlY29uZGFyeU9wZXJhdGlvbmFsU3RhdHVzKSkgewogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3MgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnTm9uZScgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnT2snKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQXNzZXJ0LVZtTm90QnVzeSgkZm5fVm0pIHsKICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fVm0pIHsgU3RvcC1XaXRoICd2bV9idXN5JyAnSHlwZXItViBpcyBzdGlsbCB3b3JraW5nIG9uIHRoaXMgdmlydHVhbCBtYWNoaW5lLiBGb2xsb3cgaXQgaW4gVGFza3MuJyB9Cn0KIyBBIFZNIHRoYXQgY3JlYXRpb24gbGVmdCBoYWxmLW1hZGUgY2FycmllcyB0aGUgbWFya2VyIGluIGl0cyBub3RlcyB1bnRpbCB0aGUgbGFzdCBzdGVwLgpmdW5jdGlvbiBUZXN0LVZtSW5jb21wbGV0ZSgkZm5fVm0pIHsKICAgIHJldHVybiAoW3N0cmluZ10kZm5fVm0uTm90ZXMpLlN0YXJ0c1dpdGgoJ0Vhc3lSTU06Y3JlYXRpbmc6JywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKQp9CiMgV2FpdHMgYXQgbW9zdCB0aGlzIG1hbnkgc2Vjb25kcyAoNjAgYXQgbW9zdCkgZm9yIGEgc3RhdGU7IHJldHVybnMgdGhlIFZNIGFzIGl0IGlzIHRoZW4uCmZ1bmN0aW9uIFdhaXQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmddJGZuX1dhbnQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgIGlmICgkZm5fU2Vjb25kcyAtZ3QgNjApIHsgJGZuX1NlY29uZHMgPSA2MCB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9jdXIgPSAkZm5fVm0KICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9jdXIgPSBIeXBlci1WXEdldC1WTSAtSWQgJGZuX1ZtLklkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX2N1ci5TdGF0ZSkgLWVxICRmbl9XYW50IC1vciBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZuX2N1ciB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KfQoKIyBBIENJTSBtZXRob2QgdGhhdCBzdGFydHMgYSBWTU1TIGpvYjogdGhlIHJldHVybiB2YWx1ZSAwIGlzIGRvbmUgYW5kIDQwOTYgaXMgYSBqb2IgdGhhdCBUYXNrcyBmb2xsb3dzLiBUaGUgcmVzdWx0IGlzCiMge2RvbmUsIGpvYklkfTsgYW55IG90aGVyIHZhbHVlIGlzIGEgcmVmdXNhbC4KZnVuY3Rpb24gR2V0LUpvYlJlc3VsdCgkZm5fUmVzdWx0KSB7CiAgICAkZm5fcnYgPSBbaW50XSRmbl9SZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkZm5fcnYgLWVxIDApIHsgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgam9iSWQgPSAnJyB9IH0KICAgIGlmICgkZm5fcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9ydiB9CiAgICAkZm5faWQgPSAnJwogICAgJGZuX2pvYiA9IEdldC1Qcm9wICRmbl9SZXN1bHQgJ0pvYicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2pvYikgeyAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9qb2IgJ0luc3RhbmNlSUQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICRmYWxzZTsgam9iSWQgPSAkZm5faWQgfQp9CmZ1bmN0aW9uIFN0YXJ0LVZtbXNKb2IoJGZuX1RhcmdldCwgW3N0cmluZ10kZm5fTWV0aG9kLCAkZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmbl9UYXJnZXQgLU1ldGhvZE5hbWUgJGZuX01ldGhvZCAtQXJndW1lbnRzICRmbl9Bcmd1bWVudHMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiAoR2V0LUpvYlJlc3VsdCAkZm5fcikKfQoKIyBQYXRoczogYSBmaXhlZCB2b2x1bWUsIG5vbmUgb2YgdGhlIHN5c3RlbSBmb2xkZXJzLCBubyA4LjMgc2hvcnQgbmFtZSBhbmQgbm8gcmVwYXJzZSBwb2ludCwgc28gdGhlIHBhdGggbWVhbnMgd2hhdCBpdCBzYXlzLgojIFBvd2VyU2hlbGwgNS4xIGhhcyBubyBmaW5hbC1wYXRoIGNhbGwgd2l0aG91dCBBZGQtVHlwZSwgc28gYSBzaG9ydCBuYW1lIG9yIGEgbGluayBpcyByZWZ1c2VkLCBub3QgcmVzb2x2ZWQuIFRoZSB0d28gZGVmYXVsdAojIGZvbGRlcnMgb2YgSHlwZXItViB1bmRlciBQcm9ncmFtRGF0YSBhcmUgYWxsb3dlZC4KZnVuY3Rpb24gR2V0LVBhdGhSZWFzb24oW3N0cmluZ10kZm5fUGF0aCwgW2Jvb2xdJGZuX0FsbG93U3RhZ2luZyA9ICRmYWxzZSkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtbHQgMyAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnVGhlIHBhdGggbXVzdCBzdGFydCB3aXRoIGEgZHJpdmUgbGV0dGVyLCBhcyBDOlwuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgICRmbl9mdWxsID0gJycKICAgIHRyeSB7ICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgcGF0aCBpcyBub3QgdmFsaWQuJyB9CiAgICAkZm5fZGkgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBkcml2ZSBpcyBub3QgdGhlcmUuJyB9CiAgICBpZiAoJGZuX2RpLkRyaXZlVHlwZS5Ub1N0cmluZygpIC1uZSAnRml4ZWQnKSB7IHJldHVybiAnT25seSBhIGZpeGVkIGRpc2sgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgdXNlZC4nIH0KICAgICRmbl9zZWdtZW50cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fc2VnbWVudHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgICMgQSBmb2xkZXIgdGhhdCBob2xkcyBhIHdyaXRlIGluIHByb2dyZXNzIGlzIG5ldmVyIGEgcGxhY2UgdG8gcmVhZCBmcm9tIG9yIGJ1aWxkIG9uIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpLgogICAgICAgIGlmICgtbm90ICRmbl9BbGxvd1N0YWdpbmcgLWFuZCAkZm5fc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICB9CiAgICAkZm5fZGF0YSA9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpCiAgICAkZm5fb3duID0gQCgoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xIeXBlci1WJyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXFZpcnR1YWwgSGFyZCBEaXNrcycpKQogICAgJGZuX2luT3duID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbyBpbiAkZm5fb3duKSB7IGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX28sICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9vICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyAkZm5faW5Pd24gPSAkdHJ1ZSB9IH0KICAgIGlmICgtbm90ICRmbl9pbk93bikgewogICAgICAgICRmbl9ibG9ja2VkID0gQChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdXaW5kb3dzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXNYODYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0JykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2IgaW4gJGZuX2Jsb2NrZWQpIHsKICAgICAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGJlbG9uZ3MgdG8gV2luZG93cyBvciB0byBhIHByb2dyYW0gYW5kIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ14oRWFzeVJNTXxFYXN5UGF0Y2gpJykgeyByZXR1cm4gJ0FuIEVhc3lSTU0gZm9sZGVyIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBBc3NlcnQtSG9zdFBhdGgoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1QYXRoUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQp9CgojIEZyZWUgc3BhY2UgYWZ0ZXIgYSB3cml0ZSBtdXN0IHN0YXkgYXQgb3IgYWJvdmUgdGhlIGxhcmdlciBvZiAxMCBwZXJjZW50IG9mIHRoZSB2b2x1bWUgYW5kIDIwIEdpQjogSHlwZXItViBwYXVzZXMgZXZlcnkgVk0gb24gYQojIGZ1bGwgdm9sdW1lLiAkZm5fQnl0ZXMgaXMgd2hhdCB0aGUgY2hhbmdlIHdpbGwgd3JpdGUuCiMgVGhlIHNpemUgYW5kIGZyZWUgc3BhY2Ugb2YgdGhlIHZvbHVtZSBvZiBhIHBhdGggKGEgc2VhbTogdGhlIGhhcm5lc3MgcmVwbGFjZXMgaXQgd2l0aCBhIGZpeGVkIHZvbHVtZSBzbyB0aGUgcmVzZXJ2ZSBpcyBhbHdheXMgY2hlY2tlZCkuCmZ1bmN0aW9uIEdldC1Wb2x1bWVTcGFjZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9QYXRoLlN1YnN0cmluZygwLCAxKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdG90YWwgPSBbbG9uZ10kZm5fZGkuVG90YWxTaXplOyBmcmVlID0gW2xvbmddJGZuX2RpLkF2YWlsYWJsZUZyZWVTcGFjZSB9Cn0KIyBXaGF0IHRoZSBvdGhlciBvcGVuIG9wZXJhdGlvbnMgaGF2ZSByZXNlcnZlZCBvbiB0aGUgdm9sdW1lIG9mIGEgcGF0aDogdGhlIHNlcnZlciBzZW5kcyBfcmVzZXJ2ZWQgYXMgeyI8bG93ZXItY2FzZSBkcml2ZSBsZXR0ZXI+IjogYnl0ZXN9CiMgKGNvbnRyYWN0IHNlY3Rpb24gNCk7IHRoZSBib2R5IHBhc3NlcyBpdCBpbiBhcyAkZm5fUmVzZXJ2ZWQgKEdldC1Qcm9wICRwICdfcmVzZXJ2ZWQnKSwgYmVjYXVzZSBhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHAgaXRzZWxmICh0aGUgQVNUIGNoZWNrCiMgZm9sbG93cyBhIHZhbHVlIG1hZGUgZnJvbSAkcCBieSB2YXJpYWJsZSBuYW1lIHRocm91Z2ggdGhlIHdob2xlIHNjcmlwdCkuIEEgJG51bGwsIGEgbWlzc2luZyBrZXkgb3IgYSB2YWx1ZSB0aGF0IGlzIG5vIG51bWJlciBpcyBub25lLgpmdW5jdGlvbiBHZXQtUmVzZXJ2ZWRCeXRlcyhbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVzZXJ2ZWQpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yICRudWxsIC1lcSAkZm5fUmVzZXJ2ZWQpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fUmVzZXJ2ZWQgJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fbiA9IFtsb25nXTAKICAgIGlmICgtbm90IFtsb25nXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLCBbcmVmXSRmbl9uKSAtb3IgJGZuX24gLWx0IDApIHsgcmV0dXJuIFtsb25nXTAgfQogICAgcmV0dXJuICRmbl9uCn0KZnVuY3Rpb24gR2V0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3ZvbCA9IEdldC1Wb2x1bWVTcGFjZSAkZm5fUGF0aAogICAgJGZuX3Jlc2VydmUgPSBbbG9uZ11bbWF0aF06Ok1heChbZG91YmxlXSgkZm5fdm9sLnRvdGFsIC8gMTApLCBbZG91YmxlXSgyMEdCKSkKICAgICRmbl9vdGhlciA9IEdldC1SZXNlcnZlZEJ5dGVzICRmbl9QYXRoICRmbl9SZXNlcnZlZAogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX290aGVyIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IHJlc2VydmVkQnl0ZXMgPSAkZm5fb3RoZXI7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl9zID0gR2V0LVNwYWNlUmVzZXJ2ZSAkZm5fUGF0aCAkZm5fQnl0ZXMgJGZuX1Jlc2VydmVkCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIGF3YWl0ID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXdhaXQnKSAtZXEgJHRydWUpCiAgICAgICAgb25GYWlsID0gJGZuX29uRmFpbAogICAgICAgIHJvbGxiYWNrID0gJGZuX3JvbGxiYWNrCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIGpvYktpbmQgPSAkbnVsbAogICAgICAgIHN0YXJ0aW5nQXQgPSAkbnVsbAogICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICBwcm9ncmVzcyA9ICRudWxsCiAgICAgICAgam9iID0gJG51bGwKICAgICAgICB3b3JrID0gJG51bGwKICAgICAgICBhdHRlbXB0ID0gMQogICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICBvdXRwdXRzID0gQCgpCiAgICB9Cn0KIyBDcmVhdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSBmb3Igb25lIG9wZXJhdGlvbiwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguIHtjcmVhdGVkLCBlbnRyeX06IGNyZWF0ZWQgaXMgZmFsc2Ugd2hlbiB0aGUKIyBvcGVyYXRpb24gSUQgaXMgYWxyZWFkeSB0aGVyZSAoYW4gZW50cnkgb3IgYSB0b21ic3RvbmUpLCBhbmQgbm90aGluZyBpcyBjaGFuZ2VkIHRoZW4uICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2YKIyB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja307ICRmbl9MaW1pdHMgaXMgdGhlIHNlcnZlcidzIF9ob2xkICh7c3RhbGxlZExpbWl0U2Vjb25kcywgY2VpbGluZ1NlY29uZHN9KSBvciAkbnVsbC4KZnVuY3Rpb24gTmV3LU9wSm91cm5hbChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TdGVwc1NoYSwgW3N0cmluZ10kZm5fUnVuU2hhLCAkZm5fTGltaXRzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCkgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgaWYgKChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkpIC1vciAoVGVzdC1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRmbl9PcElkKSkpIHsKICAgICAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJGZhbHNlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgICAgICB9CiAgICAgICAgJGZuX2hvbGQgPSBOZXctSG9zdEhvbGRPYmplY3QgJGZuX0tpbmQgJGZuX1ZtTmFtZSAkZm5fTGltaXRzCiAgICAgICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKICAgICAgICAkZm5fbGlzdCA9IEAoKQogICAgICAgICRmbl9pID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX1N0ZXBzKSkgeyAkZm5fbGlzdCArPSAoTmV3LU9wU3RlcE9iamVjdCAkZm5faSAkZm5fZCk7ICRmbl9pKysgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9lID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBydW5uZXJKb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHZtSWQgPSAkKGlmICgkZm5fVm1JZCAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtSWQgfSkKICAgICAgICAgICAgdm1OYW1lID0gJChpZiAoJGZuX1ZtTmFtZSAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtTmFtZSB9KQogICAgICAgICAgICBob3N0TmFtZSA9IFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lCiAgICAgICAgICAgIHBhcnRzID0gQCgkZm5fUGFydHMpCiAgICAgICAgICAgIHBhcmFtcyA9ICRmbl9QYXJhbXMKICAgICAgICAgICAgc3RhdGUgPSAnc3RhcnRpbmcnCiAgICAgICAgICAgIGRpcmVjdGlvbiA9ICdmb3J3YXJkJwogICAgICAgICAgICBzYWZlU3RhdGUgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICgkZm5fS2luZCArICcuc3RhcnQnKTsgdGV4dCA9ICRmbl9TYWZlVGV4dCB9CiAgICAgICAgICAgIGVwb2NoID0gMQogICAgICAgICAgICByZXZpc2lvbiA9IDAKICAgICAgICAgICAgYm9vdFRpbWUgPSAkbnVsbAogICAgICAgICAgICBzdGVwc1NoYSA9ICRmbl9TdGVwc1NoYQogICAgICAgICAgICBodnJ1blNoYSA9ICRmbl9SdW5TaGEKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBhY2tBdCA9ICRudWxsCiAgICAgICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHVwZGF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5faG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICAgICAgc3RlcHMgPSBAKCRmbl9saXN0KQogICAgICAgICAgICBvdXRwdXRzID0gQCgpCiAgICAgICAgICAgIGNsb3NlZEJ5ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICBydW5uZXIgPSAkbnVsbAogICAgICAgIH0KICAgICAgICBOZXctT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fZQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICR0cnVlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KfQojIENoYW5nZXMgZmllbGRzIG9mIG9uZSBzdGVwIChhIGhhc2h0YWJsZSBvZiBuYW1lIGFuZCB2YWx1ZSkuIEEgY2hhbmdlIG9mIHBlcmNlbnQsIHByb2dyZXNzIG9yIHN0YXRlIGlzIHByb2dyZXNzOiB0aGUgZW50cnkncyBsYXN0CiMgcHJvZ3Jlc3MgdGltZSBtb3ZlcywgYW5kIHRoZSBjYWxsZXIgdGhlbiBtb3ZlcyB0aGUgaG9sZCdzIChTYXZlLU9wRW50cnkgZG9lcyBib3RoKS4KZnVuY3Rpb24gU2V0LU9wU3RlcCgkZm5fRSwgW2ludF0kZm5fSW5kZXgsICRmbl9GaWVsZHMpIHsKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX0luZGV4XQogICAgJGZuX3Byb2dyZXNzID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX2sKICAgICAgICAjIEEgam9iJ3Mgb3duIHBlcmNlbnRhZ2UgY2FuIGZhbGwgYmV0d2VlbiB0d28gcmVhZHMgKDIwLCA3NiwgNDAgd2FzIHNlZW4gb24gYSBzYXZlKTsgYSBzdGVwJ3MgbmV2ZXIgZG9lcyB3aGlsZSBpdCBydW5zLiBBIGNoYW5nZQogICAgICAgICMgdGhhdCBhbHNvIHNldHMgdGhlIHN0ZXAncyBzdGF0ZSAoYSBzdGFydCwgYSByZXN0YXJ0IG9mIHRoZSBzdGVwKSBtYXkgc2V0IGFueSB2YWx1ZS4KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtYW5kIEAoJGZuX0ZpZWxkcy5LZXlzKSAtbm90Y29udGFpbnMgJ3N0YXRlJykgewogICAgICAgICAgICAkZm5fb2xkID0gR2V0LVByb3AgJGZuX3MgJ3BlcmNlbnQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCAtYW5kIFtpbnRdJGZuX0ZpZWxkc1skZm5fa10gLWx0IFtpbnRdJGZuX29sZCkgeyBjb250aW51ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1vciAkZm5fbmFtZSAtZXEgJ3Byb2dyZXNzJyAtb3IgJGZuX25hbWUgLWVxICdzdGF0ZScpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKEdldC1Qcm9wICRmbl9zICRmbl9uYW1lKSAtQ29tcHJlc3MgLURlcHRoIDQpIC1uZSAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9GaWVsZHNbJGZuX2tdIC1Db21wcmVzcyAtRGVwdGggNCkpIHsgJGZuX3Byb2dyZXNzID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSAkZm5fRmllbGRzWyRmbl9rXQogICAgfQogICAgaWYgKCRmbl9wcm9ncmVzcykgeyBTZXQtUHJvcCAkZm5fRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkgfQogICAgcmV0dXJuICRmbl9wcm9ncmVzcwp9CiMgQW4gb3V0cHV0IGlzIHdyaXR0ZW4gYmVmb3JlIHRoZSBzdGVwIHRoYXQgbWFrZXMgaXQgcnVucyAoc3RhdGUgcGxhbm5lZCkgYW5kIHNldCB0byBleGlzdHMgb25jZSB0aGUgZWZmZWN0IGlzIHNlZW4uCmZ1bmN0aW9uIEFkZC1PcE91dHB1dCgkZm5fRSwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVmFsdWUsIFtpbnRdJGZuX1N0ZXAsIFtib29sXSRmbl9DYW5kaWRhdGUsICRmbl9TaXplKSB7CiAgICAkZm5faW5kZXggPSBAKCRmbl9FLm91dHB1dHMpLkNvdW50CiAgICAkZm5fbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBpbmRleCA9ICRmbl9pbmRleDsga2luZCA9ICRmbl9LaW5kOyB2YWx1ZSA9ICRmbl9WYWx1ZTsgc3RlcCA9ICRmbl9TdGVwOyBzdGF0ZSA9ICdwbGFubmVkJzsgbGVmdG92ZXJDYW5kaWRhdGUgPSAkZm5fQ2FuZGlkYXRlOyBzaXplID0gJGZuX1NpemUgfQogICAgU2V0LVByb3AgJGZuX0UgJ291dHB1dHMnIEAoQCgkZm5fRS5vdXRwdXRzKSArICRmbl9vKQogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fU3RlcF0KICAgIFNldC1Qcm9wICRmbl9zICdvdXRwdXRzJyBAKEAoJGZuX3Mub3V0cHV0cykgKyAkZm5faW5kZXgpCiAgICByZXR1cm4gJGZuX2luZGV4Cn0KIyBXcml0ZXMgdGhlIGVudHJ5IHVuZGVyIHRoZSBtdXRleCBhbmQsIHdoZW4gcHJvZ3Jlc3Mgd2FzIG1hZGUsIG1vdmVzIHRoZSBob2xkJ3MgcHJvZ3Jlc3MgdGltZSB0byB0aGUgZW50cnkncy4gUmV0dXJucyB0aGUgZW50cnkuCmZ1bmN0aW9uIFNhdmUtT3BFbnRyeSgkZm5fRSwgW2Jvb2xdJGZuX1Byb2dyZXNzKSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX0UKICAgICAgICBpZiAoJGZuX1Byb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJGZuX0Uub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRmbl9FLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl9FCn0KIyAtLS0tIHRoZSBmb2xkZXJzIGEgbWFjaGluZSBsZWF2ZXMgZW1wdHkgKG9ubHkgUmVtb3ZlLUZvbGRlcklmRW1wdHkgcmVtb3ZlcyBvbmUsIGFuZCBpdCBuZXZlciB0YWtlcyBhIGZvbGRlciB0aGF0IGhvbGRzIGFueXRoaW5nKSAtLS0tCiMgVGhlIGZvbGRlcnMgSHlwZXItViBtYWtlcyBpbnNpZGUgYSBtYWNoaW5lJ3MgZm9sZGVyLiBBIG1vdmUgbGVhdmVzICJVbmRvTG9nIENvbmZpZ3VyYXRpb24iIGJlaGluZCwgZW1wdHkuCmZ1bmN0aW9uIEdldC1WbVN1YkZvbGRlck5hbWVzIHsgcmV0dXJuIEAoJ1ZpcnR1YWwgTWFjaGluZXMnLCAnU25hcHNob3RzJywgJ1ZpcnR1YWwgSGFyZCBEaXNrcycsICdVbmRvTG9nIENvbmZpZ3VyYXRpb24nLCAnUGxhbm5lZCBWaXJ0dWFsIE1hY2hpbmVzJykgfQoKIyBBIGZvbGRlciBnb2VzIG9ubHkgd2hlbiBpdCBpcyBlbXB0eSwgaXMgbm90IGEgZHJpdmUgcm9vdCBvciBhIGRlZmF1bHQgZm9sZGVyIG9mIHRoZSBob3N0LCBhbmQgcGFzc2VzIHRoZSBwYXRoIHJ1bGVzLgpmdW5jdGlvbiBSZW1vdmUtRW1wdHlGb2xkZXIoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluICRmbl9EZWZhdWx0cykgeyBpZiAoJGZuX2QgLWFuZCAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5FcXVhbHMoJGZuX2QuVHJpbUVuZCgnXCcpLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyByZXR1cm4gJGZhbHNlIH0gfQogICAgcmV0dXJuIChSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm5fRm9sZGVyKQp9CgojIEEgZm9sZGVyIGFuZCB0aGUgZm9sZGVycyBpbiBpdCwgZGVlcGVzdCBmaXJzdCwgZWFjaCBvbmx5IHdoZW4gaXQgaG9sZHMgbm90aGluZy4gTmV2ZXIgdGhyb3VnaCBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1FbXB0eVRyZWUoW3N0cmluZ10kZm5fRm9sZGVyLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgNCAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpIC1vciAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJGZuX0ZvbGRlcikpIHsgUmVtb3ZlLUVtcHR5VHJlZSAkZm5fZCAoJGZuX0RlcHRoICsgMSkgfQogICAgW3ZvaWRdKFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9Gb2xkZXIpCn0KCiMgVGhlIGZvbGRlcnMgdGhpcyBob3N0J3MgcmVjb3JkcywgYW5kIHRoZSB0b21ic3RvbmVzIG9mIGl0cyBvbGQgb25lcywga25vdyBhcyB0aGlzIHZpcnR1YWwgbWFjaGluZSdzIG93biAoR2V0LU9wRm9sZGVycykuCmZ1bmN0aW9uIEdldC1WbUtub3duRm9sZGVycyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5fZm91bmQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRmbl9lID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5faWQgfSBjYXRjaCB7ICRmbl9lID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAoW3N0cmluZ10kZm5fZS52bUlkIC1lcSAkZm5fVm1JZCAtb3IgKEdldC1JbXBvcnRlZFZtSWQgJGZuX2UpIC1lcSAkZm5fVm1JZCkpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LU9wRm9sZGVycyAkZm5fZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICRmbl90ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGZuX2lkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJGZuX3QgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdCAtYW5kIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fdCAndm1JZCcpIC1lcSAkZm5fVm1JZCAtb3IgW3N0cmluZ10oR2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkVm1JZCcpIC1lcSAkZm5fVm1JZCkpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LVByb3AgJGZuX3QgJ2ZvbGRlcnMnKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fZm91bmQgfCBXaGVyZS1PYmplY3QgeyAkbnVsbCAtbmUgJF8gfSkKfQoKIyBXaGV0aGVyIGFuIGVtcHR5IGZvbGRlciB0aGUgbWFjaGluZSdzIGZpbGVzIHdlcmUgaW4gbWF5IGdvOiBvbmx5IG9uZSBFYXN5Uk1NIG1hZGUgZm9yIGl0IChhIG1vdmUncyBuZXcgZm9sZGVyKSBvciBvbmUgd2l0aAojIHRoZSBtYWNoaW5lJ3MgbmFtZSwgYW5kIG5ldmVyIGEgZHJpdmUgcm9vdCwgYSBkZWZhdWx0IGZvbGRlciBvZiB0aGUgaG9zdCBvciBhIGZvbGRlciBhYm92ZSBvbmUuIEEgZm9sZGVyIHNvbWVvbmUgY2hvc2UKIyB0aGF0IGhlbGQgdGhpcyBtYWNoaW5lJ3MgZmlsZXMgYW5kIG5vdyBob2xkcyBub3RoaW5nIHN0YXlzOiBpdCBtYXkgYmUgd2hlcmUgb3RoZXJzIGdvIG5leHQuCmZ1bmN0aW9uIFRlc3QtVm1Pd25Gb2xkZXIoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtib29sXSRmbl9NYWRlLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICAkZm5fZGlyID0gJGZuX0ZvbGRlci5UcmltRW5kKCdcJykKICAgIGlmICgkZm5fZGlyLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluICRmbl9EZWZhdWx0cykgeyBpZiAoJGZuX2QgLWFuZCAoJGZuX2QuVHJpbUVuZCgnXCcpICsgJ1wnKS5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZmFsc2UgfSB9CiAgICByZXR1cm4gKCRmbl9NYWRlIC1vciAoJGZuX1ZtTmFtZSAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtTmFtZSkpCn0KCiMgUmVtb3ZlcyB0aGUgZm9sZGVycyBvZiBhIG1hY2hpbmUgdGhhdCBhcmUgbGVmdCBlbXB0eSBvbmNlIGl0LCBvciBpdHMgZmlsZXMsIGFyZSBnb25lLiBUd28ga2luZHMsIGJvdGggdGhlIG1hY2hpbmUncyBvd246CiMgICAqIHRoZSBmb2xkZXJzIG5hbWVkIGJ5IGl0cyBJRCB0aGF0IEh5cGVyLVYgbWFrZXMgKGEgcmVwbGljYSdzICJIeXBlci1WIFJlcGxpY2FcVmlydHVhbCBoYXJkIGRpc2tzXDxJRD4iIGFuZCBpdHMgbGlrZSksCiMgICAgIGJlbG93IHRoZSBtYWNoaW5lJ3Mgb3duIGZvbGRlcnMsIHRoZSBob3N0J3MgZGVmYXVsdCBmb2xkZXJzIGFuZCB0aGUgZm9sZGVycyBpdHMgZmlsZXMgd2VyZSBpbjsKIyAgICogdGhlIGZvbGRlcnMgaXRzIGZpbGVzIHdlcmUgaW46IG9uZSBhIG1vdmUgbWFkZSBvciBhIHJlY29yZCBuYW1lcywgb3Igb25lIHdpdGggdGhlIG1hY2hpbmUncyBuYW1lLgojICRmbl9GaWxlcyBhcmUgZmlsZXMgb2YgdGhlIG1hY2hpbmUgdGhhdCB3ZXJlIGRlbGV0ZWQgb3IgbGVmdCBiZWhpbmQsICRmbl9Sb290cyBpdHMgZm9sZGVycyBhcyBIeXBlci1WIGhhZCB0aGVtLgpmdW5jdGlvbiBSZW1vdmUtVm1FbXB0eUZvbGRlcnMoW3N0cmluZ10kZm5fVm1OYW1lLCBbc3RyaW5nXSRmbl9WbUlkLCAkZm5fRmlsZXMsIFtzdHJpbmdbXV0kZm5fUm9vdHMsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgICRmbl9ieUlkID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0CiAgICBpZiAoJGZuX1ZtSWQgLW5lICcnKSB7CiAgICAgICAgIyBBIGZvbGRlciBuYW1lZCBieSB0aGUgSUQgc2l0cyBpbiBvbmUgb2YgdGhvc2UgSHlwZXItViBtYWtlczogdGhlIG9uZSBhYm92ZSB0aGF0IGlzIHdoZXJlIGl0cyBvdGhlcnMgYXJlLgogICAgICAgICRmbl9iYXNlcyA9IEAoQCgkZm5fUm9vdHMpICsgQCgkZm5fRGVmYXVsdHMpKQogICAgICAgIGZvcmVhY2ggKCRmbl9hdCBpbiBAKEAoJGZuX1Jvb3RzKSArIEAoJGZuX0ZpbGVzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSB8IEZvckVhY2gtT2JqZWN0IHsgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXSRfKSB9KSB8IFdoZXJlLU9iamVjdCB7ICRfIH0pKSB7CiAgICAgICAgICAgICRmbl9kaXIgPSAoW3N0cmluZ10kZm5fYXQpLlRyaW1FbmQoJ1wnKQogICAgICAgICAgICBpZiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLW5lICRmbl9WbUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgW3ZvaWRdJGZuX2J5SWQuQWRkKCRmbl9kaXIpCiAgICAgICAgICAgICRmbl9iYXNlcyArPSBbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9kaXIpKQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fYmFzZSBpbiBAKCRmbl9iYXNlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0gfCBTZWxlY3QtT2JqZWN0IC1VbmlxdWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9yb290IGluIEAoJGZuX2Jhc2UsIChKb2luLVBhdGggJGZuX2Jhc2UgJ0h5cGVyLVYgUmVwbGljYScpKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3N1YiBpbiAoR2V0LVZtU3ViRm9sZGVyTmFtZXMpKSB7IFt2b2lkXSRmbl9ieUlkLkFkZCgoSm9pbi1QYXRoIChKb2luLVBhdGggJGZuX3Jvb3QgJGZuX3N1YikgJGZuX1ZtSWQpKSB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZm91bmQgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoR2V0LVZtS25vd25Gb2xkZXJzICRmbl9WbUlkKSkgewogICAgICAgICRmbl9kaXIgPSAoW3N0cmluZ10kZm5fay5wYXRoKS5UcmltRW5kKCdcJykKICAgICAgICBpZiAoJGZuX2RpciAtbmUgJycpIHsgJGZuX2ZvdW5kWyRmbl9kaXJdID0gKCRmbl9mb3VuZFskZm5fZGlyXSAtZXEgJHRydWUgLW9yICRmbl9rLm1hZGUgLWVxICR0cnVlKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9GaWxlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0pKSB7CiAgICAgICAgJGZuX2RpciA9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXSRmbl9mKQogICAgICAgIGlmICgkZm5fVm1JZCAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtSWQpIHsgY29udGludWUgfQogICAgICAgIGlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJ1ZpcnR1YWwgSGFyZCBEaXNrcycpIHsgJGZuX2RpciA9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fZGlyKSB9CiAgICAgICAgaWYgKCRmbl9WbU5hbWUgLW5lICcnIC1hbmQgJGZuX2RpciAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtTmFtZSAtYW5kIC1ub3QgJGZuX2ZvdW5kLkNvbnRhaW5zS2V5KCRmbl9kaXIpKSB7ICRmbl9mb3VuZFskZm5fZGlyXSA9ICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZGlyIGluICRmbl9ieUlkKSB7IFJlbW92ZS1FbXB0eVRyZWUgJGZuX2RpciAwIH0KICAgIGZvcmVhY2ggKCRmbl9kaXIgaW4gQCgkZm5fZm91bmQuS2V5cyB8IFNvcnQtT2JqZWN0IC1Qcm9wZXJ0eSBMZW5ndGggLURlc2NlbmRpbmcpKSB7CiAgICAgICAgaWYgKC1ub3QgKFRlc3QtVm1Pd25Gb2xkZXIgJGZuX2RpciAkZm5fVm1OYW1lICRmbl9mb3VuZFskZm5fZGlyXSAkZm5fRGVmYXVsdHMpKSB7IGNvbnRpbnVlIH0KICAgICAgICBmb3JlYWNoICgkZm5fc3ViIGluIChHZXQtVm1TdWJGb2xkZXJOYW1lcykpIHsgW3ZvaWRdKFJlbW92ZS1FbXB0eUZvbGRlciAoSm9pbi1QYXRoICRmbl9kaXIgJGZuX3N1YikgJGZuX0RlZmF1bHRzKSB9CiAgICAgICAgW3ZvaWRdKFJlbW92ZS1FbXB0eUZvbGRlciAkZm5fZGlyICRmbl9EZWZhdWx0cykKICAgIH0KfQoKIyBUaGUgZm9sZGVycyBhIHJlY29yZCBrbm93cyBhcyBpdHMgdmlydHVhbCBtYWNoaW5lJ3Mgb3duOiBvbmUgaXQgbWFkZSBmb3IgdGhlIG1hY2hpbmUncyBmaWxlcyAobWFkZSksIGFuZCB0aGUgb25lcyB0aGUKIyBtYWNoaW5lIHdhcyBtb3ZlZCBvciBjb3BpZWQgZnJvbSBvciB0by4KZnVuY3Rpb24gR2V0LU9wRm9sZGVycygkZm5fRSkgewogICAgJGZuX2ZvdW5kID0gQCgpCiAgICAkZm5fbW92ZXMgPSBAKCdzdG9yYWdlX21vdmUnLCAnbWlncmF0ZV9zZW5kJywgJ21pZ3JhdGVfcmVjZWl2ZScsICdpbXBvcnRfY29weScpCiAgICBmb3JlYWNoICgkZm5fbyBpbiBAKEdldC1Qcm9wICRmbl9FICdvdXRwdXRzJykpIHsKICAgICAgICAkZm5fayA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdraW5kJykKICAgICAgICAjIEEgZm9sZGVyIG1hZGUgb24gYSBzaGFyZSBpcyBub3QgYSBmb2xkZXIgb2YgdGhpcyBjb21wdXRlcjogbm8gbGF0ZXIgY2xlYW4tdXAgaGVyZSBnb2VzIHRvIGl0LgogICAgICAgIGlmICgkZm5fayAtZXEgJ21hZGVGb2xkZXInKSB7IGlmICgtbm90IChbc3RyaW5nXSRmbl9vLnZhbHVlKS5TdGFydHNXaXRoKCdcXCcpKSB7ICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9IFtzdHJpbmddJGZuX28udmFsdWU7IG1hZGUgPSAkdHJ1ZSB9IH0gfQogICAgICAgIGVsc2VpZiAoJGZuX2sgLWVxICdmb2xkZXInIC1hbmQgJGZuX21vdmVzIC1jb250YWlucyBbc3RyaW5nXSRmbl9FLmtpbmQpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICRmYWxzZSB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQpmdW5jdGlvbiBOZXctT3BUb21ic3RvbmUoJGZuX0UpIHsKICAgICRmbl90ID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgICAgIGtpbmQgPSBbc3RyaW5nXSRmbl9FLmtpbmQKICAgICAgICBhY3Rpb24gPSBbc3RyaW5nXSRmbl9FLmFjdGlvbgogICAgICAgIHZtSWQgPSAkZm5fRS52bUlkCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXSRmbl9FLnN0YXRlCiAgICAgICAgZW5kZWRBdCA9ICRmbl9FLmVuZGVkQXQKICAgICAgICBlcG9jaCA9IFtpbnRdJGZuX0UuZXBvY2gKICAgICAgICB0b21ic3RvbmVkQXQgPSAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9sZGVycyA9IEAoR2V0LU9wRm9sZGVycyAkZm5fRSkKICAgIH0KICAgICMgQW4gaW1wb3J0IGtlZXBzIHRoZSBJRCBvZiB0aGUgbWFjaGluZSBpdCByZWdpc3RlcmVkLCBhbmQgd2hhdCBpdCBjb3BpZWQgdW5kZXIgYW5vdGhlciBJRCwgc28gYm90aCBhcmUga25vd24gYWZ0ZXIgdGhlIHJlY29yZCBnb2VzLgogICAgJGZuX2lkID0gR2V0LUltcG9ydGVkVm1JZCAkZm5fRQogICAgaWYgKCRmbl9pZCAtbmUgJycpIHsgU2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkVm1JZCcgJGZuX2lkIH0KICAgICRmbl9jb3B5ID0gR2V0LUltcG9ydGVkQ29weSAkZm5fRQogICAgaWYgKCRudWxsIC1uZSAkZm5fY29weSAtYW5kIFtzdHJpbmddJGZuX0Uuc3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IFNldC1Qcm9wICRmbl90ICdpbXBvcnRlZCcgJGZuX2NvcHkgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgLS0tLSBhIGZvbGRlciBhIHJlcXVlc3QgYXNrcyB0byBoYXZlIG1hZGUgKGNyZWF0ZUZvbGRlcik6IG9ubHkgdGhlIGxldmVscyB0aGF0IGFyZSBtaXNzaW5nLCBuZXZlciBpbiBhIHN5c3RlbSBmb2xkZXIgb3IgdGhyb3VnaCBhIGxpbmsgLS0tLQojIFdoeSBhIGZvbGRlciBvZiB0aGlzIGNvbXB1dGVyIG1heSBub3QgYmUgbWFkZSAoJycgd2hlbiBpdCBtYXkpLgpmdW5jdGlvbiBHZXQtTmV3Rm9sZGVyUmVhc29uKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWd0IDI0OCAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnQSBuZXcgZm9sZGVyIG11c3QgYmUgb24gYSBkaXNrIG9mIHRoaXMgY29tcHV0ZXIsIGFzIEQ6XEV4cG9ydHMsIGFuZCBub3QgbG9uZ2VyIHRoYW4gMjQ4IGNoYXJhY3RlcnMuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX1BhdGguU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSkgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICBpZiAoJGZuX3NlZy5FbmRzV2l0aCgnLicpIC1vciAkZm5fc2VnLkVuZHNXaXRoKCcgJykpIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBwYXJ0IHRoYXQgaXMgbm90IGEgcGxhaW4gbmFtZS4nIH0KICAgIH0KICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJ0EgZHJpdmUgcm9vdCBpcyBub3QgbWFkZS4nIH0KICAgICRmbl9kcml2ZSA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX2Jsb2NrZWQgPSBAKCgkZm5fZHJpdmUgKyAnV2luZG93cycpLCAoJGZuX2RyaXZlICsgJ1Byb2dyYW0gRmlsZXMnKSwgKCRmbl9kcml2ZSArICdQcm9ncmFtIEZpbGVzICh4ODYpJyksICgkZm5fZHJpdmUgKyAnUHJvZ3JhbURhdGEnKSkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1dpbmRvd3MnLCAnUHJvZ3JhbUZpbGVzJywgJ1Byb2dyYW1GaWxlc1g4NicsICdDb21tb25BcHBsaWNhdGlvbkRhdGEnKSkgeyAkZm5fYmxvY2tlZCArPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCRmbl9uKSB9CiAgICBmb3JlYWNoICgkZm5fYiBpbiAkZm5fYmxvY2tlZCkgewogICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkpIHsgcmV0dXJuICdBIGZvbGRlciBpcyBub3QgbWFkZSBpbiBXaW5kb3dzLCBQcm9ncmFtIEZpbGVzIG9yIFByb2dyYW1EYXRhLicgfQogICAgfQogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9mdWxsKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBsZXZlbHMgb2YgYSBmb2xkZXIgdGhhdCBhcmUgbm90IHRoZXJlLCB0aGUgaGlnaGVzdCBmaXJzdC4gQSBsZXZlbCB0aGF0IGlzIGEgZmlsZSByZWZ1c2VzLgpmdW5jdGlvbiBHZXQtTWlzc2luZ0xldmVscyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fd2FsayA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKQogICAgJGZuX21pc3NpbmcgPSBAKCkKICAgIHdoaWxlICgtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl93YWxrKSAtYW5kICRmbl93YWxrLkxlbmd0aCAtZ3QgMiAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fd2FsaykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBoYXMgdGhlIG5hbWUgb2Ygb25lIG9mIHRoZSBmb2xkZXJzLCBzbyBpdCBjYW5ub3QgYmUgbWFkZS4nIH0KICAgICAgICAkZm5fbWlzc2luZyA9IEAoJGZuX3dhbGspICsgJGZuX21pc3NpbmcKICAgICAgICAkZm5fd2FsayA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX3dhbGspCiAgICB9CiAgICByZXR1cm4gJGZuX21pc3NpbmcKfQojIFdoYXQgYSBzY3JpcHQgYXNrcyBiZWZvcmUgaXQgc3RhcnRzOiBhIG1pc3NpbmcgZm9sZGVyIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIG1hZGUuIE5vdGhpbmcgaXMgbWFkZSBoZXJlLgpmdW5jdGlvbiBBc3NlcnQtTmV3Rm9sZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtTmV3Rm9sZGVyUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQogICAgJG51bGwgPSBAKEdldC1NaXNzaW5nTGV2ZWxzICRmbl9QYXRoKQp9CiMgTWFrZXMgYSByZXF1ZXN0ZWQgZm9sZGVyIGxldmVsIGJ5IGxldmVsLiBFdmVyeSBsZXZlbCBpcyB3cml0dGVuIGRvd24gKG1hZGVGb2xkZXIpIGJlZm9yZSBpdCBpcyBtYWRlLCBzbyB0aGF0IGEgUm9sbCBiYWNrIGFuZCBhIGxhdGVyCiMgY2xlYW4tdXAgY2FuIHRha2UgaXQgYXdheSBhZ2FpbiB3aGlsZSBpdCBpcyBlbXB0eS4gQSBzaGFyZSdzIGZvbGRlciBpcyBjaGVja2VkIGJ5IGl0cyBjYWxsZXIsIHdoaWNoIG9wZW5lZCB0aGUgc2hhcmUuCmZ1bmN0aW9uIE5ldy1SZXF1ZXN0ZWRGb2xkZXIoJGZuX0UsIFtzdHJpbmddJGZuX1BhdGgsIFtpbnRdJGZuX1N0ZXApIHsKICAgICRmbl9sb2NhbCA9IC1ub3QgJGZuX1BhdGguU3RhcnRzV2l0aCgnXFwnKQogICAgaWYgKCRmbl9sb2NhbCkgeyAkZm5fd2h5ID0gR2V0LU5ld0ZvbGRlclJlYXNvbiAkZm5fUGF0aDsgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0gfQogICAgJGZuX2xldmVscyA9IEAoR2V0LU1pc3NpbmdMZXZlbHMgJGZuX1BhdGgpCiAgICBpZiAoJGZuX2xldmVscy5Db3VudCAtZXEgMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2xldmVsIGluICRmbl9sZXZlbHMpIHsKICAgICAgICBpZiAoQCgkZm5fRS5vdXRwdXRzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnZhbHVlIC1lcSAkZm5fbGV2ZWwgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkuQ291bnQgLWVxIDApIHsgJG51bGwgPSBBZGQtT3BPdXRwdXQgJGZuX0UgJ21hZGVGb2xkZXInICRmbl9sZXZlbCAkZm5fU3RlcCAkZmFsc2UgJG51bGwgfQogICAgfQogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJGZuX0UgJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbGV2ZWwgaW4gJGZuX2xldmVscykgewogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2xldmVsKQogICAgICAgIGlmICgkZm5fbG9jYWwgLWFuZCAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX2xldmVsKSkgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQp9CiMgVGhlIGZvbGRlcnMgYW4gb3BlcmF0aW9uIG1hZGUgZ28gd2hlbiBpdCBkaWQgbm90IHN1Y2NlZWQsIGVhY2ggb25seSB3aGlsZSBpdCBob2xkcyBub3RoaW5nLCBkZWVwZXN0IGZpcnN0LgpmdW5jdGlvbiBSZW1vdmUtTWFkZUZvbGRlcnMoJGZuX0UpIHsKICAgICRmbl9tYWRlID0gQChAKCRmbl9FLm91dHB1dHMpIHwgV2hlcmUtT2JqZWN0IHsgJG51bGwgLW5lICRfIC1hbmQgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkKICAgIGZvcmVhY2ggKCRmbl9vIGluIEAoJGZuX21hZGUgfCBTb3J0LU9iamVjdCAtUHJvcGVydHkgeyAoW3N0cmluZ10kXy52YWx1ZSkuTGVuZ3RoIH0gLURlc2NlbmRpbmcpKSB7CiAgICAgICAgJGZuX2RpciA9IFtzdHJpbmddJGZuX28udmFsdWUKICAgICAgICBpZiAoJGZuX2Rpci5TdGFydHNXaXRoKCdcXCcpKSB7CiAgICAgICAgICAgICMgQSBzaGFyZSdzIGZvbGRlcjogYSBsaW5rIGlzIGxlZnQgYWxvbmUsIGFuZCBhIGRlbGV0ZSB0aGF0IGlzIG5vdCByZWN1cnNpdmUgdGFrZXMgb25seSBhbiBlbXB0eSBmb2xkZXIuCiAgICAgICAgICAgIHRyeSB7IGlmICgoW2ludF1bU3lzdGVtLklPLkZpbGVdOjpHZXRBdHRyaWJ1dGVzKCRmbl9kaXIpIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2RpciwgJGZhbHNlKSB9IH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9IGVsc2UgewogICAgICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9kaXIKICAgICAgICB9CiAgICB9Cn0KCiMgLS0tLSB3aGF0IGFuIGltcG9ydCB3aXRoIGEgbmV3IElEIGxlYXZlcyBvZiB0aGUgZXhwb3J0IGl0IGNvcGllZCAtLS0tCiMgVGhlIFNIQS0yNTYgb2YgYSBmaWxlLCByZWFkIGluIGxhcmdlIGJsb2NrczogR2V0LUZpbGVIYXNoIHJlYWRzIDQgS0IgYXQgYSB0aW1lLCBhbmQgaW4gYSBydW5uZXIgdGFzayB0b29rIG92ZXIgMTYgbWludXRlcyBmb3IgYSA0IEdCIGRpc2sKIyBvbiB0aGUgbGFiIGhvc3Q7IHRoaXMgdG9vayB1bmRlciAyICgyMDI2LTEyLTI2KS4KZnVuY3Rpb24gR2V0LVR4U2hhMjU2KFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9zdHJlYW0gPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5GaWxlU3RyZWFtKCRmbl9QYXRoLCBbU3lzdGVtLklPLkZpbGVNb2RlXTo6T3BlbiwgW1N5c3RlbS5JTy5GaWxlQWNjZXNzXTo6UmVhZCwgW1N5c3RlbS5JTy5GaWxlU2hhcmVdOjpSZWFkLCA0MTk0MzA0LCBbU3lzdGVtLklPLkZpbGVPcHRpb25zXTo6U2VxdWVudGlhbFNjYW4pCiAgICB0cnkgewogICAgICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9ibG9jayA9IE5ldy1PYmplY3QgYnl0ZVtdIDQxOTQzMDQKICAgICAgICAgICAgd2hpbGUgKCgkZm5fbiA9ICRmbl9zdHJlYW0uUmVhZCgkZm5fYmxvY2ssIDAsICRmbl9ibG9jay5MZW5ndGgpKSAtZ3QgMCkgeyAkbnVsbCA9ICRmbl9zaGEuVHJhbnNmb3JtQmxvY2soJGZuX2Jsb2NrLCAwLCAkZm5fbiwgJG51bGwsIDApIH0KICAgICAgICAgICAgJG51bGwgPSAkZm5fc2hhLlRyYW5zZm9ybUZpbmFsQmxvY2soJGZuX2Jsb2NrLCAwLCAwKQogICAgICAgICAgICByZXR1cm4gKFtTeXN0ZW0uQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5IYXNoKSAtcmVwbGFjZSAnLScsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9CiAgICB9IGZpbmFsbHkgeyAkZm5fc3RyZWFtLkRpc3Bvc2UoKSB9Cn0KIyBUaGUgSUQgb2YgdGhlIHZpcnR1YWwgbWFjaGluZSBhbiBpbXBvcnQgcmVjb3JkIHJlZ2lzdGVyZWQsIG9yICcnLgpmdW5jdGlvbiBHZXQtSW1wb3J0ZWRWbUlkKCRmbl9FKSB7CiAgICBpZiAoQCgnaW1wb3J0JywgJ2ltcG9ydF9jb3B5JykgLW5vdGNvbnRhaW5zIFtzdHJpbmddJGZuX0Uua2luZCkgeyByZXR1cm4gJycgfQogICAgZm9yZWFjaCAoJGZuX28gaW4gQChHZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycpKSB7IGlmIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fbyAna2luZCcpIC1lcSAndm0nKSB7IHJldHVybiBbc3RyaW5nXSRmbl9vLnZhbHVlIH0gfQogICAgcmV0dXJuICcnCn0KIyBXaGF0IGFuIGltcG9ydCB3aXRoIGEgY29weSBhbmQgYSBuZXcgSUQgY29waWVkIHVuZGVyIHRoZSBleHBvcnRlZCBtYWNoaW5lJ3MgSUQsIGFzIGl0cyByZWNvcmQga2VlcHMgaXQ6IHt2bUlkICh0aGUgbmV3IG9uZSksIG5hbWUsIHJvb3QsCiMgZmlsZXN9OyAkbnVsbCBmb3IgYW55dGhpbmcgZWxzZS4gT25seSBjb25maWd1cmF0aW9uLCBndWVzdCBzdGF0ZSBhbmQgcnVudGltZSBzdGF0ZSBmaWxlcyBvZiB0aGUgZXhwb3J0J3MgbWFuaWZlc3QgYXJlIGluIGl0LgpmdW5jdGlvbiBHZXQtSW1wb3J0ZWRDb3B5KCRmbl9FKSB7CiAgICBpZiAoW3N0cmluZ10kZm5fRS5raW5kIC1uZSAnaW1wb3J0X2NvcHknIC1vciBbc3RyaW5nXShHZXQtUHJvcCAoR2V0LVByb3AgJGZuX0UgJ3BhcmFtcycpICdtb2RlJykgLW5lICduZXdJZCcpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9pZCA9IEdldC1JbXBvcnRlZFZtSWQgJGZuX0UKICAgICRmbl9yb290ID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0UucGFyYW1zICdmaW5hbCcpCiAgICBpZiAoJGZuX2lkIC1lcSAnJyAtb3IgJGZuX3Jvb3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fZmlsZXMgPSBAKEdldC1Qcm9wICRmbl9FLnBhcmFtcyAnZmlsZXMnIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10oR2V0LVByb3AgJF8gJ3BhdGgnKSAtbWF0Y2ggJ14oVmlydHVhbCBNYWNoaW5lc3xTbmFwc2hvdHMpXFxbXlxcXStcLih2bWN4fHZtcnN8dm1nc3x2c3Z8YmluKSQnIH0pCiAgICBpZiAoJGZuX2ZpbGVzLkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHZtSWQgPSAkZm5faWQ7IG5hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRS5wYXJhbXMgJ3ZtTmFtZScpOyByb290ID0gJGZuX3Jvb3Q7IGZpbGVzID0gJGZuX2ZpbGVzIH0KfQojIFRoZSBmaW5pc2hlZCBpbXBvcnRzIHRoaXMgaG9zdCByZW1lbWJlcnMsIGZyb20gaXRzIHJlY29yZHMgYW5kIGZyb20gdGhlIHRvbWJzdG9uZXMgb2Ygb2xkIG9uZXM6IHtvcElkLCBjb3B5fS4KZnVuY3Rpb24gR2V0LUltcG9ydGVkQ29waWVzIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9pZCB9IGNhdGNoIHsgJGZuX2UgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSAtb3IgW3N0cmluZ10kZm5fZS5zdGF0ZSAtbmUgJ3N1Y2NlZWRlZCcpIHsgY29udGludWUgfQogICAgICAgICRmbl9jb3B5ID0gR2V0LUltcG9ydGVkQ29weSAkZm5fZQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvcHkpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1AeyBvcElkID0gJGZuX2lkOyBjb3B5ID0gJGZuX2NvcHkgfSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVG9tYnN0b25lcycpKSB7CiAgICAgICAgJGZuX3QgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl90ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkZm5faWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkZm5fdCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl90IC1hbmQgJG51bGwgLW5lIChHZXQtUHJvcCAkZm5fdCAnaW1wb3J0ZWQnKSkgeyAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IG9wSWQgPSAkZm5faWQ7IGNvcHkgPSAkZm5fdC5pbXBvcnRlZCB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQojIFdoaWNoIG9mIHRob3NlIGNvcGllZCBmaWxlcyBhcmUgc3RpbGwgdGhlcmUgYW5kIGFyZSBub2JvZHknczoge2luZGV4LCBwYXRoLCBzaXplfS4gQSBmaWxlIGlzIG9uZSBvbmx5IHdoZW4gaXQgaXMgc3RpbGwgd2hhdCB3YXMgY29waWVkCiMgKHNpemUgYW5kIFNIQS0yNTYpLCBpbiB0aGUgZm9sZGVyIHRoZSBpbXBvcnQgbWFkZSwgbmFtZWQgYnkgYW4gSUQgdGhhdCBpcyBuZWl0aGVyIHRoZSBuZXcgbWFjaGluZSdzIG5vciBvbmUgb2YgaXRzIGNoZWNrcG9pbnRzJywgYW5kIG5vdAojIG5hbWVkIGJ5IGFueSBvZiBpdHMgc2V0dGluZ3MuIE5vdGhpbmcgaXMgb25lIHdoaWxlIGFub3RoZXIgbWFjaGluZSB1c2VzIHRoZSBmb2xkZXIsIG9yIHdoaWxlIEh5cGVyLVYgY2Fubm90IGJlIHJlYWQuCmZ1bmN0aW9uIEdldC1JbXBvcnRTdHJheXMoJGZuX0NvcHkpIHsKICAgICRmbl9yb290ID0gKFtzdHJpbmddJGZuX0NvcHkucm9vdCkuVHJpbUVuZCgnXCcpCiAgICBpZiAoJGZuX3Jvb3QgLWVxICcnIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9yb290IC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiBAKCkgfQogICAgJGZuX2lkID0gKFtzdHJpbmddJGZuX0NvcHkudm1JZCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fa2VlcCA9IEB7ICRmbl9pZCA9ICR0cnVlIH0KICAgICRmbl9uYW1lZCA9IEB7fQogICAgdHJ5IHsKICAgICAgICAkZm5fZnUgPSBHZXQtVm1GaWxlVXNlIEAoKQogICAgICAgICRmbl90b3AgPSAkZm5fcm9vdC5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX2Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgICAgIGlmICgoJGZuX2tleSAtZXEgJGZuX3RvcCAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl90b3AgKyAnXCcpKSAtYW5kIFtzdHJpbmddJGZuX2Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5faWQpIHsgcmV0dXJuIEAoKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKENvbnZlcnRUby1HdWlkVGV4dCAkXy5JZCkgLWVxICRmbl9pZCB9KSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsgJGZuX2tlZXBbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCldID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoKFtzdHJpbmddKEdldC1Qcm9wICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpLlRvTG93ZXJJbnZhcmlhbnQoKSAtbmUgJGZuX2lkKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Byb3AgaW4gJGZuX3NldC5QU09iamVjdC5Qcm9wZXJ0aWVzKSB7CiAgICAgICAgICAgICAgICAkZm5fdGV4dCA9IFtzdHJpbmddJGZuX3Byb3AuVmFsdWUKICAgICAgICAgICAgICAgIGlmICgkZm5fdGV4dCAtbWF0Y2ggJ1wuKHZtY3h8dm1yc3x2bWdzfHZzdnxiaW4pJCcpIHsgJGZuX25hbWVkWygkZm5fdGV4dCAtc3BsaXQgJ1xcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkdHJ1ZSB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgcmV0dXJuIEAoKSB9CiAgICAkZm5fZm91bmQgPSBAKCkKICAgICRmbl9pbmRleCA9IC0xCiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9Db3B5LmZpbGVzKSkgewogICAgICAgICRmbl9pbmRleCsrCiAgICAgICAgJGZuX3BhcnRzID0gKFtzdHJpbmddJGZuX2YucGF0aCkuU3BsaXQoW2NoYXJbXV1AKCdcJykpCiAgICAgICAgJGZuX2xlYWYgPSBbc3RyaW5nXSRmbl9wYXJ0c1skZm5fcGFydHMuQ291bnQgLSAxXQogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoKCRmbl9sZWFmIC1yZXBsYWNlICdcLlteLl0qJCcsICcnKSwgW3JlZl0kZm5fZykpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fa2VlcC5Db250YWluc0tleSgkZm5fZy5Ub1N0cmluZygpKSAtb3IgJGZuX25hbWVkLkNvbnRhaW5zS2V5KCRmbl9sZWFmLlRvTG93ZXJJbnZhcmlhbnQoKSkpIHsgY29udGludWUgfQogICAgICAgICRmbl9wYXRoID0gSm9pbi1QYXRoICRmbl9yb290IChbc3RyaW5nXSRmbl9mLnBhdGgpCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhdGggLVBhdGhUeXBlIExlYWYpIC1vciAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX3BhdGgpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX3BhdGggJHRydWUpIC1uZSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3NpemUgPSBbbG9uZ10oW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fcGF0aCkuTGVuZ3RoCiAgICAgICAgICAgIGlmICgkZm5fc2l6ZSAtbmUgW2xvbmddJGZuX2Yuc2l6ZSAtb3IgKEdldC1UeFNoYTI1NiAkZm5fcGF0aCkgLW5lIFtzdHJpbmddJGZuX2Yuc2hhMjU2KSB7IGNvbnRpbnVlIH0KICAgICAgICB9IGNhdGNoIHsgY29udGludWUgfQogICAgICAgICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdQHsgaW5kZXggPSAkZm5faW5kZXg7IHBhdGggPSAkZm5fcGF0aDsgc2l6ZSA9ICRmbl9zaXplIH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQojIERlbGV0ZXMgd2hhdCBHZXQtSW1wb3J0U3RyYXlzIG5hbWVzIChhbGwgb2YgaXQsIG9yIHRoZSBvbmUgYXQgJGZuX09ubHkpIGFuZCByZXR1cm5zIHRoZSBwYXRocyB0aGF0IHdlbnQuIEEgZmlsZSBIeXBlci1WIGhvbGRzIG9wZW4gc3RheXMuCiMgVGhleSBjYXJyeSB0aGUgZXhwb3J0ZWQgbWFjaGluZSdzIElELCB3aGljaCB0aGUgc2VydmVyIG1heSBsaXN0IGFzIHJlZ2lzdGVyZWQgZWxzZXdoZXJlLCBzbyBSZW1vdmUtRmlsZVNhZmVseSB3b3VsZCBrZWVwIGV2ZXJ5IG9uZS4KZnVuY3Rpb24gUmVtb3ZlLUltcG9ydFN0cmF5cygkZm5fQ29weSwgW2ludF0kZm5fT25seSA9IC0xKSB7CiAgICAkZm5fZ29uZSA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtSW1wb3J0U3RyYXlzICRmbl9Db3B5KSkgewogICAgICAgIGlmICgkZm5fT25seSAtZ2UgMCAtYW5kIFtpbnRdJGZuX3MuaW5kZXggLW5lICRmbl9Pbmx5KSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoW3N0cmluZ10kZm5fcy5wYXRoKTsgJGZuX2dvbmUgKz0gW3N0cmluZ10kZm5fcy5wYXRoIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIH0KICAgIHJldHVybiAkZm5fZ29uZQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIEEgVk0gYnkgaXRzIElEIGFzIEh5cGVyLVYncyBXTUkgc2hvd3MgaXQgYXQgdGhpcyBtb21lbnQ6IHtzdGF0dXNlcyAoT3BlcmF0aW9uYWxTdGF0dXMpLCBlbmFibGVkU3RhdGUsIHJvb3QgKHdoZXJlIGl0cyBjb25maWd1cmF0aW9uIGlzKX0sCiMgb3IgJG51bGwgd2hlbiB0aGlzIGhvc3QgaGFzIG5vIHN1Y2ggVk0uIE5ldmVyIGZyb20gR2V0LVZNOiBpbiBhIHByb2Nlc3MgdGhhdCBsaXZlcyBvbiAodGhlIHJ1bm5lciksIEdldC1WTSBoYW5kcyBiYWNrIHRoZSBvYmplY3QgaXQgbWFkZQojIGJlZm9yZSwgYW5kIGEgVk0gdGhhdCBhcnJpdmVkIGR1cmluZyBhIG1vdmUga2VwdCAibWlncmF0aW5nIiB0aGVyZSBmb3IgZ29vZCAoc2VlbiBvbiB0aGUgbGFiLCBXMy0zKTsgTXN2bV9Db21wdXRlclN5c3RlbSBpcyByZWFkIGFuZXcuCmZ1bmN0aW9uIEdldC1WbUNpbU5vdyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkXyAnTmFtZScpKSAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9ICcnCiAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpIC1lcSAkZm5faWQpIHsgJGZuX3Jvb3QgPSBHZXQtVGV4dCAkZm5fc2V0ICdDb25maWd1cmF0aW9uRGF0YVJvb3QnIH0KICAgIH0KICAgICRmbl9zdGF0dXNlcyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3YgaW4gQChHZXQtUHJvcCAkZm5fY3NbMF0gJ09wZXJhdGlvbmFsU3RhdHVzJykpIHsgaWYgKCRudWxsIC1uZSAkZm5fdikgeyAkZm5fc3RhdHVzZXMgKz0gW2ludF0kZm5fdiB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc3RhdHVzZXMgPSAkZm5fc3RhdHVzZXM7IGVuYWJsZWRTdGF0ZSA9IFtpbnRdKEdldC1Qcm9wICRmbl9jc1swXSAnRW5hYmxlZFN0YXRlJyk7IHJvb3QgPSAkZm5fcm9vdCB9Cn0KIyBUaGUgYXdhaXQgc3RlcCBvZiBhIHJlY2VpdmU6ICdkb25lJyB3aGVuIGEgVk0gd2l0aCB0aGlzIElEIGlzIHJlZ2lzdGVyZWQgb24gdGhpcyBob3N0IGFuZCBzZXR0bGVkIChubyBzZWNvbmRhcnkgc3RhdHVzOiBIeXBlci1WIGlzIG5vdAojIHdvcmtpbmcgb24gaXQpLCBhbmQgaXRzIGNvbmZpZ3VyYXRpb24gaXMgaW4gdGhlIGZvbGRlciB0aGUgcmVjZWl2ZSBtYWRlOyAnbm90ZG9uZScgb3RoZXJ3aXNlOiBub3QgdGhlcmUgeWV0LCBzdGlsbCBhcnJpdmluZywgb3Igc29tZXdoZXJlCiMgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX25vdyA9IEdldC1WbUNpbU5vdyAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fbm93KSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fbm93LnN0YXR1c2VzKSkgeyBpZiAoJGZuX3MgLWdlIDMyNzY4KSB7IHJldHVybiAnbm90ZG9uZScgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoSW5zaWRlIChbc3RyaW5nXSRmbl9ub3cucm9vdCkgJGZuX0ZvbGRlcikpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KIyBUcnVlIHdoZW4gdGhpcyBob3N0IGhhcyB0aGUgVk0sIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCAoYSBWTSBIeXBlci1WIGlzIHN0aWxsIGJyaW5naW5nIGluIGlzIHBsYW5uZWQgZmlyc3QpOiBhIHJlY2VpdmUgaXMgdGhlbiBuZXZlcgojIHJlbGVhc2VkICh2bV9hcnJpdmVkKS4KZnVuY3Rpb24gVGVzdC1WbUhlcmVPclBsYW5uZWQoW3N0cmluZ10kZm5fVm1JZCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJG51bGwgLW5lIChHZXQtVm1DaW1Ob3cgJGZuX2lkKSkgeyByZXR1cm4gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9wY3MgJ05hbWUnKSkgLWVxICRmbl9pZCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIFZNIGEgbWlncmF0aW9uIGpvYiBtb3ZlczogaXRzIFZpcnR1YWxTeXN0ZW1OYW1lLCBlbHNlIHRoZSBjb21wdXRlciBzeXN0ZW0gdGhlIGpvYiBuYW1lcyBhcyBhZmZlY3RlZDsgJycgd2hlbiBuZWl0aGVyIHNheXMuCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25Kb2JWbSgkZm5fSikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX0ogJ1ZpcnR1YWxTeXN0ZW1OYW1lJykKICAgIGlmICgkZm5faWQgLW5lICcnKSB7IHJldHVybiAkZm5faWQgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fSiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScpIHsgcmV0dXJuIChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fYSAnTmFtZScpKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJbnN0YW5jZUlEIG9mIHRoZSBuZXdlc3QgbWlncmF0aW9uIGpvYiAoTXN2bV9NaWdyYXRpb25Kb2IpIG9mIHRoaXMgVk0gc3VibWl0dGVkIGF0IG9yIGFmdGVyICRmbl9BZnRlciwgb3IgJG51bGwuICRmbl9BZnRlciBpcyB0aGUgc3RlcCdzCiMgc3RhcnRpbmdBdCwgd2hpY2ggdGhlIGpvdXJuYWwgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgd2FzIHN0YXJ0ZWQsIHNvIGEgam9iIGZvdW5kIGhlcmUgaXMgdGhlIHN0ZXAncyBvd24gKHRoZSBjb250cmFjdCdzIGxvc3QtSUQgcnVsZSkuCiMgSHlwZXItViBnaXZlcyBUaW1lU3VibWl0dGVkIGluIHdob2xlIHNlY29uZHMgKGEgam9iIHN1Ym1pdHRlZCAwLjQgcyBhZnRlciBzdGFydGluZ0F0IHNob3dzIHRoZSBzZWNvbmQgYmVmb3JlIGl0KSwgc28gdGhlIHR3byBhcmUKIyBjb21wYXJlZCB0byB0aGUgc2Vjb25kLiBBIHN0ZXAgdXNlcyBpdCBpbiBpdHMgRmluZC1TdGVwIGZ1bmN0aW9uOyB0aGUgcnVubmVyIHRoZW4gd2F0Y2hlcyB0aGUgam9iIGJ5IHRoYXQgSUQgYW5kIG5ldmVyIHN0YXJ0cyBhIHNlY29uZCBvbmUuCmZ1bmN0aW9uIEZpbmQtTWlncmF0aW9uSm9iKFtzdHJpbmddJGZuX1ZtSWQsICRmbl9BZnRlcikgewogICAgJGZuX3NpbmNlID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0FmdGVyCiAgICAkZm5fd2FudCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX3NpbmNlIC1vciAkZm5fd2FudCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zaW5jZSA9ICRmbl9zaW5jZS5BZGRUaWNrcygtKCRmbl9zaW5jZS5UaWNrcyAlIFtUaW1lU3Bhbl06OlRpY2tzUGVyU2Vjb25kKSkKICAgICRmbl9iZXN0ID0gJG51bGwKICAgICRmbl9iZXN0QXQgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9NaWdyYXRpb25Kb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX2ogJ1RpbWVTdWJtaXR0ZWQnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYXQpIHsgY29udGludWUgfQogICAgICAgICRmbl9hdCA9IChbZGF0ZXRpbWVdJGZuX2F0KS5Ub1VuaXZlcnNhbFRpbWUoKQogICAgICAgIGlmICgkZm5fYXQgLWx0ICRmbl9zaW5jZSAtb3IgJGZuX2F0IC1sZSAkZm5fYmVzdEF0KSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKEdldC1NaWdyYXRpb25Kb2JWbSAkZm5faikgLW5lICRmbl93YW50KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYmVzdCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICRmbl9iZXN0QXQgPSAkZm5fYXQKICAgIH0KICAgIHJldHVybiAkZm5fYmVzdAp9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBFdmVyeSBmaWxlIHVuZGVyIGEgZm9sZGVyLCBhdCBtb3N0IGVpZ2h0IGxldmVscyBhbmQgMiwwMDAgZmlsZXMgZGVlcCAoYSBsZWZ0b3ZlcidzIG9yIGFuIGFycml2aW5nIFZNJ3MgZm9sZGVyLCBuZXZlciBhIHdob2xlIHZvbHVtZSkuCmZ1bmN0aW9uIEdldC1UcmVlRmlsZXMoW3N0cmluZ10kZm5fRGlyLCAkZm5fQWNjLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgOCAtb3IgJGZuX0FjYy5Db3VudCAtZ3QgMjAwMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkZm5fRGlyKSkgeyBbdm9pZF0kZm5fQWNjLkFkZCgkZm5fZikgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRGlyKSkgeyBHZXQtVHJlZUZpbGVzICRmbl9kICRmbl9BY2MgKCRmbl9EZXB0aCArIDEpIH0KfQojIFRoZSBieXRlcyBvZiB0aGUgZmlsZXMgdW5kZXIgYSBmb2xkZXIgKEdldC1UcmVlRmlsZXMnIGJvdW5kcykuCmZ1bmN0aW9uIEdldC1Gb2xkZXJCeXRlcyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZmlsZXMgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIEdldC1UcmVlRmlsZXMgJGZuX1BhdGggJGZuX2ZpbGVzIDAKICAgICRmbl9zdW0gPSBbbG9uZ10wCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsgJGZuX3N1bSArPSAoW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fZikuTGVuZ3RoIH0KICAgIHJldHVybiAkZm5fc3VtCn0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIHRoZSBzdGVwJ3Mgb3duIGpvYiB3aGVuIHRoZSBqb3VybmFsIGxvc3QgaXQgKGEgUmVzdW1lIG9mIGEgc3RlcCB0aGF0IGhhZCBzdGFydGVkIG9uZSksIG9yICRudWxsLgojICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIFRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoYXQgam9iIGJ5IGl0cyBJRCBpbnN0ZWFkIG9mIHN0YXJ0aW5nIHRoZSBzdGVwIGFnYWluIChGaW5kLU1pZ3JhdGlvbkpvYiwgaHZsaWIpLgojICAgUmVhZC1Kb2ItSy1OICAgICAkRSAkU3RlcCAgICAgZm9yIGEgc3RlcCB3aG9zZSBqb2IgaXMgbm90IGEgSHlwZXItViBvciBCSVRTIGpvYiAoam9iS2luZCBjbHVzdGVyKTogdGhlIGpvYiBhcyBSZWFkLUpvYkluZm8gc2hhcGVzIGl0LgojICAgR2V0LVByb2dyZXNzLUstTiAkRSAkU3RlcCAgICAgZm9yIGFuIGF3YWl0IHN0ZXA6IHtieXRlcywgdG90YWx9IG9mIHdoYXQgaGFzIGFycml2ZWQgc28gZmFyOyBncm93dGggaXMgcHJvZ3Jlc3MgYW5kIGtlZXBzIHRoZSBob2xkIGxpdmUuCiMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAge2FsaXZlOiB0cnVlfSBzYXlzIHRoZSB3b3JrIGdvZXMgb24gd2l0aCBub3RoaW5nIG5ldyB0byBjb3VudDogcHJvZ3Jlc3MgbW92ZXMgb25jZSBhIG1pbnV0ZSB0aGVuLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KIwojIEFuIGF3YWl0IHN0ZXAgKGEgc3RlcCBkZWZpbmVkIHdpdGggYXdhaXQsIEFEUi0wMTE1IHNlY3Rpb24gMS4yOiB0aGUgcmVjZWl2ZSBoYWxmIG9mIGEgbW92ZSBiZXR3ZWVuIHR3byBob3N0cykgc3RhcnRzIG5vIGpvYiBhbmQgbm8KIyB3b3JrLiBJdHMgSW52b2tlIGZ1bmN0aW9uIGlzIG9wdGlvbmFsOyB0aGUgcnVubmVyIGFza3MgaXRzIFRlc3QgZnVuY3Rpb24gZXZlcnkgcGFzcyB1bnRpbCBpdCBzYXlzIGRvbmUgKG9yIGZhaWxlZCksIGFuZCByZWFkcyBpdHMKIyBHZXQtUHJvZ3Jlc3MgZnVuY3Rpb24gZm9yIGdyb3d0aC4gTm90aGluZyBlbmRzIHRoZSB3YWl0IGJ1dCBpdHMgZWZmZWN0LCBhIGZhaWx1cmUsIG9wX3BhaXJfZW5kICh0aGUgc2VydmVyJ3MgcmVsZWFzZSwgb3BzL3NyYy9saWIudHh0KSwKIyBhIGJvb3Qgb3IgYSBzdG9wcGVkIHJ1bm5lciAoaW50ZXJydXB0ZWQsIGFzIGZvciBhbnkgc3RlcCkuCgpmdW5jdGlvbiBHZXQtUnVubmVyU2Vjb25kcyB7IHJldHVybiA1IH0KCiMgLS0tLSBjYWxsaW5nIGEgZnVuY3Rpb24gb2YgYSBzdGVwcyBmaWxlIGJ5IG5hbWUgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUsICRFLCAkU3RlcCwgJEV4dHJhKSB7CiAgICAkY21kID0gR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRjbWQpIHsgcmV0dXJuICRudWxsIH0KICAgICRvdXQgPSBAKCRjbWQuU2NyaXB0QmxvY2suSW52b2tlKCRFLCAkU3RlcCwgJEV4dHJhKSkKICAgIGlmICgkb3V0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICAkbGFzdCA9ICRvdXRbJG91dC5Db3VudCAtIDFdCiAgICAjIGEgaGFzaHRhYmxlIG9yIGEgc3RyaW5nIGNvbWVzIGJhY2sgd3JhcHBlZDsgYSBbcHNjdXN0b21vYmplY3RdIG11c3Qgc3RheSBhcyBpdCBpcyAoaXRzIEJhc2VPYmplY3QgaGFzIG5vIHByb3BlcnRpZXMpCiAgICBpZiAoJGxhc3QgLWlzIFtTeXN0ZW0uTWFuYWdlbWVudC5BdXRvbWF0aW9uLlBTT2JqZWN0XSkgewogICAgICAgICRiYXNlID0gJGxhc3QucHNvYmplY3QuQmFzZU9iamVjdAogICAgICAgIGlmICgkYmFzZSAtaXNub3QgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNDdXN0b21PYmplY3RdKSB7IHJldHVybiAkYmFzZSB9CiAgICB9CiAgICByZXR1cm4gJGxhc3QKfQpmdW5jdGlvbiBUZXN0LVN0ZXBGdW5jdGlvbihbc3RyaW5nXSROYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkKfQojIHtjb2RlLCBtZXNzYWdlfSBvZiBhbiBleGNlcHRpb24gcmFpc2VkIGJ5IFN0b3AtV2l0aCAoaXQgd3JhcHMgdGhyb3VnaCBJbnZva2UgaW50byBvdGhlciBleGNlcHRpb25zKSwgb3IgYSBnZW5lcmljIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVN0b3BFcnJvcigkRXJyKSB7CiAgICAkdGV4dCA9ICcnCiAgICAkZXggPSAkRXJyLkV4Y2VwdGlvbgogICAgd2hpbGUgKCRudWxsIC1uZSAkZXgpIHsgJHRleHQgKz0gJyAnICsgJGV4Lk1lc3NhZ2U7ICRleCA9ICRleC5Jbm5lckV4Y2VwdGlvbiB9CiAgICAkbSA9IFtyZWdleF06Ok1hdGNoKCR0ZXh0LCAnRUFTWVJNTS1TVE9QOihbYS16XVthLXowLTlfXXswLDM5fSk6KFteIl0qKScpCiAgICBpZiAoJG0uU3VjY2VzcykgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkbS5Hcm91cHNbMV0uVmFsdWU7IG1lc3NhZ2UgPSAkbS5Hcm91cHNbMl0uVmFsdWUuVHJpbSgpIH0gfQogICAgJG1zZyA9IFtzdHJpbmddJEVyci5FeGNlcHRpb24uTWVzc2FnZQogICAgIyBBbiBhZGRyZXNzIGluIGFuIGVycm9yIG9mIGEgY21kbGV0IGlzIG5ldmVyIHNob3duIChhIGRvd25sb2FkJ3Mgc291cmNlIG1heSBjYXJyeSBhIHRva2VuKTogYW55IG9uZSBpcyByZXBsYWNlZCBiZWZvcmUgdGhlIHRleHQgaXMga2VwdC4KICAgICRtc2cgPSBbcmVnZXhdOjpSZXBsYWNlKCRtc2csICcoP2kpXGJbYS16XVthLXowLTkrLi1dezEsOX06Ly9cUysnLCAnKGFkZHJlc3MgaGlkZGVuKScpCiAgICBpZiAoJG1zZy5MZW5ndGggLWd0IDQwMCkgeyAkbXNnID0gJG1zZy5TdWJzdHJpbmcoMCwgNDAwKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnY29tbWFuZF9mYWlsZWQnOyBtZXNzYWdlID0gJG1zZyB9Cn0KZnVuY3Rpb24gR2V0LVN0ZXBzTW9kdWxlUGF0aCgkRSkgewogICAgJHNoYSA9IFtzdHJpbmddJEUuc3RlcHNTaGEKICAgIGlmICgkc2hhLkxlbmd0aCAtbHQgOCkgeyByZXR1cm4gJG51bGwgfQogICAgJHRhaWwgPSAnLXN0ZXBzLScgKyAkc2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lLkVuZHNXaXRoKCR0YWlsLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZi5GdWxsTmFtZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIExvYWRzIHRoZSBzdGVwcyBmaWxlIGFuIGVudHJ5IHJ1bnMgb24sIGFmdGVyIGl0cyBTSEEtMjU2IG1hdGNoZWQgdGhlIGVudHJ5J3MuICRmYWxzZSB3aGVuIGl0IGlzIG5vdCB0aGVyZSBvciB3YXMgY2hhbmdlZC4KZnVuY3Rpb24gSW1wb3J0LVN0ZXBzRm9yKCRFKSB7CiAgICAkcGF0aCA9IEdldC1TdGVwc01vZHVsZVBhdGggJEUKICAgIGlmICgkbnVsbCAtZXEgJHBhdGgpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkdGV4dCA9IFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRwYXRoLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICR0ZXh0KSAtbmUgW3N0cmluZ10kRS5zdGVwc1NoYSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgJHBhdGggLUZvcmNlIC1HbG9iYWwgLURpc2FibGVOYW1lQ2hlY2tpbmcKICAgIHJldHVybiAkdHJ1ZQp9CgojIC0tLS0gZW50cnkgY2hhbmdlcyAoZXZlcnkgb25lIGlzIHJlYWQgYWdhaW4gdW5kZXIgdGhlIG11dGV4LCBzbyBhIHJlcXVlc3QgdGhhdCBjYW1lIGluIG1lYW53aGlsZSBpcyBuZXZlciBvdmVyd3JpdHRlbikgLS0tLQpmdW5jdGlvbiBHZXQtRW50cnlPcGVuKCRFKSB7IHJldHVybiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB9CmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVBlcmNlbnQoJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICBpZiAoJHN0ZXBzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICAkc3VtID0gMAogICAgZm9yZWFjaCAoJHMgaW4gJHN0ZXBzKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdkb25lJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3NraXBwZWQnKSB7ICRzdW0gKz0gMTAwIH0gZWxzZWlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsgJHN1bSArPSBbaW50XSRzLnBlcmNlbnQgfQogICAgfQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnIChbaW50XVttYXRoXTo6Rmxvb3IoJHN1bSAvICRzdGVwcy5Db3VudCkpCn0KZnVuY3Rpb24gU2V0LUVudHJ5U2FmZSgkRSwgJFNhZmUpIHsKICAgIGlmICgkbnVsbCAtZXEgJFNhZmUpIHsgcmV0dXJuIH0KICAgIFNldC1Qcm9wICRFICdzYWZlU3RhdGUnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IFtzdHJpbmddJFNhZmUuY29kZTsgdGV4dCA9IFtzdHJpbmddJFNhZmUudGV4dCB9KQp9CmZ1bmN0aW9uIEdldC1EZWZhdWx0U2FmZSgkRSwgJFN0ZXApIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsKICAgICAgICBjb2RlID0gKFtzdHJpbmddJEUua2luZCArICcuJyArIFtzdHJpbmddJFN0ZXAubmFtZSkKICAgICAgICB0ZXh0ID0gKCdUaGUgb3BlcmF0aW9uIGlzIHBhdXNlZCBhdCB0aGUgc3RlcCAiJyArIFtzdHJpbmddJFN0ZXAudGl0bGUgKyAnIi4gUmVzdW1lIGNvbnRpbnVlcyBpdDsgUm9sbCBiYWNrIHVuZG9lcyB3aGF0IGl0IGRpZC4nKQogICAgfQp9CiMgVGhlIHBsYWNlIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCBub3csIGZyb20gdGhlIHN0ZXBzIGZpbGUgd2hlbiBpdCBzYXlzLCBlbHNlIGdlbmVyaWMuCmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVNhZmUoJEUsICRTdGVwKSB7CiAgICAkc2FmZSA9ICRudWxsCiAgICAkbmFtZSA9ICdHZXQtU2FmZS0nICsgW3N0cmluZ10kRS5raW5kCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpIHsKICAgICAgICB0cnkgeyAkc2FmZSA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7ICRzYWZlID0gJG51bGwgfQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkc2FmZSkgeyAkc2FmZSA9IEdldC1EZWZhdWx0U2FmZSAkRSAkU3RlcCB9CiAgICBTZXQtRW50cnlTYWZlICRFICRzYWZlCn0KIyBTYXZlcyB0aGUgZW50cnkgb25seSBpZiBpdCBpcyBzdGlsbCB0aGUgb25lIHRoaXMgcGFzcyByZWFkOiBhIHJlcXVlc3QgKFJlc3VtZSwgQ2xvc2UpIHRoYXQgY2hhbmdlZCBpdCBtZWFud2hpbGUgd2lucy4gJHRydWUgd2hlbiBzYXZlZC4KZnVuY3Rpb24gU2F2ZS1SdW5uZXJFbnRyeSgkRSwgW2Jvb2xdJFByb2dyZXNzKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93IC1vciBbaW50XSRub3cucmV2aXNpb24gLW5lIFtpbnRdJEUucmV2aXNpb24gLW9yIFtpbnRdJG5vdy5lcG9jaCAtbmUgW2ludF0kRS5lcG9jaCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBTZXQtUHJvcCAkRSAncnVubmVyJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBpZCA9ICRQSUQ7IHN0YXJ0ZWRBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgKFtTeXN0ZW0uRGlhZ25vc3RpY3MuUHJvY2Vzc106OkdldEN1cnJlbnRQcm9jZXNzKCkuU3RhcnRUaW1lKSkgfSkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICBpZiAoJFByb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRFLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJEUub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQogICAgcmV0dXJuICR0cnVlCn0KIyBBbiBvcGVuIGVudHJ5IGVuZGVkIChzdWNjZWVkZWQsIGZhaWxlZCwgY2FuY2VsZWQsIHJvbGxlZF9iYWNrKTogaXRzIGVuZCB0aW1lLCBhbmQgaXRzIGhvbGQgZ29lcy4KZnVuY3Rpb24gU2V0LUVudHJ5RW5kZWQoJEUsIFtzdHJpbmddJFN0YXRlKSB7CiAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICRTdGF0ZQogICAgU2V0LVByb3AgJEUgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgIFNldC1Qcm9wICRFICdwZXJjZW50JyAkKGlmICgkU3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IDEwMCB9IGVsc2UgeyBbaW50XSRFLnBlcmNlbnQgfSkKICAgICMgQSBmb2xkZXIgdGhlIHJlcXVlc3QgaGFkIG1hZGUgZ29lcyBhZ2Fpbiwgd2hpbGUgaXQgaXMgZW1wdHkuCiAgICBpZiAoJFN0YXRlIC1uZSAnc3VjY2VlZGVkJykgeyB0cnkgeyBSZW1vdmUtTWFkZUZvbGRlcnMgJEUgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkbm93IC1hbmQgW2ludF0kbm93LmVwb2NoIC1lcSBbaW50XSRFLmVwb2NoIC1hbmQgW2ludF0kbm93LnJldmlzaW9uIC1lcSBbaW50XSRFLnJldmlzaW9uKSB7CiAgICAgICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgICAgICBSZW1vdmUtSG9zdEhvbGQgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyBUaGUgZW50cnkgaXMgaW50ZXJydXB0ZWQ6IHRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgbW9yZSBmb3IgaXQuIEl0cyBob2xkIGxhc3RzIHRvIHRoZSBjZWlsaW5nLCBub3QgdG8gYSBzdGFsbCAoY29udHJhY3QgMy4zKS4gVGhlCiMgc3RlcHMgdGhhdCB3ZXJlIHN0YXJ0aW5nIG9yIHJ1bm5pbmcgYXJlIGludGVycnVwdGVkIHRvby4gSXQgcmVhZHMgdGhlIGVudHJ5IGFnYWluIGZpcnN0LCBhbmQgbGVhdmVzIG9uZSBhIHJlcXVlc3QgaGFzIHRha2VuLgpmdW5jdGlvbiBTZXQtRW50cnlJbnRlcnJ1cHRlZChbc3RyaW5nXSRPcElkLCBbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRNZXNzYWdlKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJEUpKSB7IHJldHVybiB9CiAgICAgICAgIyBUaGUgc3RlcHMgZmlsZSBzYXlzIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZDsgd2l0aG91dCBpdCB0aGUgdGV4dCBpcyBnZW5lcmljLgogICAgICAgIHRyeSB7ICRudWxsID0gSW1wb3J0LVN0ZXBzRm9yICRFIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICBmb3JlYWNoICgkcyBpbiBAKCRFLnN0ZXBzKSkgewogICAgICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB7CiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkcyAnc3RhdGUnICdpbnRlcnJ1cHRlZCcKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9KQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgIFNldC1Qcm9wICRFICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9KQogICAgICAgIFNldC1Qcm9wICRFICdsYXN0UHJvZ3Jlc3NBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7IGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSB7IFVwZGF0ZS1FbnRyeVNhZmUgJEUgJHM7IGJyZWFrIH0gfQogICAgICAgICMgdGhlIGhvbGQgZmlyc3Q6IGFueW9uZSB3aG8gc2VlcyB0aGUgZW50cnkgaW50ZXJydXB0ZWQgZmluZHMgdGhlIGhvbGQgYWxyZWFkeSBhdCBpdHMgY2VpbGluZyAoYSByZWFkZXIgdGFrZXMgbm8gbG9jaykKICAgICAgICBpZiAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArICRPcElkKSkgewogICAgICAgICAgICAkaCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJE9wSWQpICdob2xkJwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRoKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAkT3BJZCBAeyBzdGFsbGVkTGltaXRTZWNvbmRzID0gJGguY2VpbGluZ1NlY29uZHM7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgICAgICB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSBhIHByb2Nlc3MgdGhlIGVudHJ5IG5hbWVzIGlzIHN0aWxsIHRoZSBvbmUgdGhhdCB3cm90ZSBpdCAoYW4gaW5saW5lIG9wZXJhdGlvbiwgc3VjaCBhcyB2bV9kZWxldGUsIGhhcyBubyBydW5uZXIpIC0tLS0KZnVuY3Rpb24gVGVzdC1Pd25lckFsaXZlKCRFKSB7CiAgICAkciA9IEdldC1Qcm9wICRFICdydW5uZXInCiAgICBpZiAoJG51bGwgLWVxICRyKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHByb2NJZCA9IFtpbnRdKEdldC1Qcm9wICRyICdwaWQnKQogICAgJHAgPSBHZXQtUHJvY2VzcyAtSWQgJHByb2NJZCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkcCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRzdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRyICdzdGFydGVkQXQnKQogICAgaWYgKCRudWxsIC1lcSAkc3RhcnRlZCkgeyByZXR1cm4gJHRydWUgfQogICAgcmV0dXJuIChbbWF0aF06OkFicygoJHAuU3RhcnRUaW1lLlRvVW5pdmVyc2FsVGltZSgpIC0gJHN0YXJ0ZWQpLlRvdGFsU2Vjb25kcykgLWx0IDUpCn0KCiMgLS0tLSBhdCBzdGFydDogYSBib290LCBvciBhIHJ1bm5lciB0aGF0IHN0b3BwZWQsIGludGVycnVwdHMgZXZlcnkgb3BlbiBlbnRyeTsgbm90aGluZyBpcyBzdGFydGVkIC0tLS0KZnVuY3Rpb24gSW52b2tlLVN0YXJ0dXBTY2FuIHsKICAgICRib290ID0gR2V0LUhvc3RCb290VGltZQogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkZSkpIHsgY29udGludWUgfQogICAgICAgICR3cml0dGVuID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRlICdib290VGltZScpCiAgICAgICAgJHJlYm9vdGVkID0gKCRudWxsIC1uZSAkd3JpdHRlbiAtYW5kICRib290IC1ndCAkd3JpdHRlbi5BZGRTZWNvbmRzKDMwKSkKICAgICAgICBpZiAoJHJlYm9vdGVkKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnaG9zdF9yZXN0YXJ0ZWQnICdUaGUgaG9zdCByZXN0YXJ0ZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJzsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZS5hY2tBdCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHJ1bm5lciBzdG9wcGVkIHdoaWxlIHRoaXMgb3BlcmF0aW9uIHdhcyBiZXR3ZWVuIHN0ZXBzLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIFVwIHRvIDUgbWludXRlcyBmb3IgdGhlIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgKGFuZCB0aGUgY2x1c3RlciBzZXJ2aWNlIG9uIGEgbm9kZSkgdG8gcnVuOiBubyBjaGVjayBpcyBtYWRlIGJlZm9yZS4KZnVuY3Rpb24gV2FpdC1IeXBlclZTZXJ2aWNlcyB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkTWludXRlcyg1KQogICAgd2hpbGUgKFtkYXRldGltZV06OlV0Y05vdyAtbHQgJHVudGlsKSB7CiAgICAgICAgJG9rID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkbiBpbiBAKCd2bW1zJywgJ0NsdXNTdmMnKSkgewogICAgICAgICAgICAkcyA9IEdldC1TZXJ2aWNlIC1OYW1lICRuIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHMgLWFuZCBbc3RyaW5nXSRzLlN0YXJ0VHlwZSAtbmUgJ0Rpc2FibGVkJyAtYW5kIFtpbnRdJHMuU3RhdHVzIC1uZSA0KSB7ICRvayA9ICRmYWxzZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkb2spIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyA1CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KCiMgLS0tLSBhIHN0ZXAgLS0tLQpmdW5jdGlvbiBDb21wbGV0ZS1TdGVwKCRFLCAkU3RlcCkgewogICAgZm9yZWFjaCAoJGkgaW4gQCgkU3RlcC5vdXRwdXRzKSkgewogICAgICAgICRvID0gQCgkRS5vdXRwdXRzKVtbaW50XSRpXQogICAgICAgIGlmIChbc3RyaW5nXSRvLnN0YXRlIC1lcSAncGxhbm5lZCcpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZXhpc3RzJyB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2RvbmUnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgcGVyY2VudCA9IDEwMCB9CiAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAkbmV4dCA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkbmV4dC5Db3VudCAtZ3QgMCkgeyBVcGRhdGUtRW50cnlTYWZlICRFICRuZXh0WzBdIH0KfQpmdW5jdGlvbiBTdG9wLVN0ZXBGYWlsZWQoJEUsICRTdGVwLCBbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRNZXNzYWdlKSB7CiAgICAkZXJyID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnZmFpbGVkJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IGVycm9yID0gJGVyciB9CiAgICBTZXQtUHJvcCAkRSAnZXJyb3InICRlcnIKICAgIGlmIChbc3RyaW5nXSRTdGVwLm9uRmFpbCAtZXEgJ2VuZCcpIHsKICAgICAgICAkc3RhdGUgPSAnZmFpbGVkJwogICAgICAgIGlmICgkQ29kZSAtZXEgJ2NhbmNlbGVkJykgeyAkc3RhdGUgPSAnY2FuY2VsZWQnIH0KICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICBTZXQtRW50cnlFbmRlZCAkRSAkc3RhdGUKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgVGhlIGVudHJ5IHN0YXlzIG9wZW4gYW5kIGludGVycnVwdGVkOiBSZXN1bWUgb3IgUm9sbCBiYWNrIGRlY2lkZSwgYW5kIHRoZSBob2xkIGxhc3RzIHRvIGl0cyBjZWlsaW5nLgogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkQ29kZSAkTWVzc2FnZQp9CmZ1bmN0aW9uIFRlc3QtU3RlcEF3YWl0KCRTdGVwKSB7IHJldHVybiAoKEdldC1Qcm9wICRTdGVwICdhd2FpdCcpIC1lcSAkdHJ1ZSkgfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICR0ZXN0ID0gJ1Rlc3QtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICRhd2FpdCA9IFRlc3QtU3RlcEF3YWl0ICRTdGVwCiAgICAjIEFuIGF3YWl0IHN0ZXAgaXMgaXRzIFRlc3QgZnVuY3Rpb247IGFueSBvdGhlciBzdGVwIGlzIGl0cyBJbnZva2UgZnVuY3Rpb24uCiAgICBpZiAoKCRhd2FpdCAtYW5kIC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICR0ZXN0KSkgLW9yICgtbm90ICRhd2FpdCAtYW5kIC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUsIGFuZCB0aGVuIHdoZXRoZXIgdGhlIGpvYiBpdCBoYWQgc3RhcnRlZAogICAgIyBpcyBzdGlsbCB0aGVyZSB1bmRlciBhbiBJRCB0aGUgam91cm5hbCBsb3N0OiB0aGF0IGpvYiBpcyB3YXRjaGVkLCBhbmQgdGhlIHN0ZXAgaXMgbm90IHN0YXJ0ZWQgYSBzZWNvbmQgdGltZS4KICAgIGlmIChbaW50XSRTdGVwLmF0dGVtcHQgLWd0IDEpIHsKICAgICAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJHRlc3QpIHsKICAgICAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICR0ZXN0ICRFICRTdGVwICRudWxsCiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZG9uZScpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIH0KICAgICAgICAkZmluZCA9ICdGaW5kLVN0ZXAtJyArICRraW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICAgICAgaWYgKC1ub3QgJGF3YWl0IC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICRmaW5kKSkgewogICAgICAgICAgICAkbG9zdCA9ICcnCiAgICAgICAgICAgIHRyeSB7ICRsb3N0ID0gW3N0cmluZ10oSW52b2tlLVN0ZXBGdW5jdGlvbiAkZmluZCAkRSAkU3RlcCAkbnVsbCkgfSBjYXRjaCB7ICRsb3N0ID0gJycgfQogICAgICAgICAgICBpZiAoJGxvc3QgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAjIEF0dGFjaGVkOiB0aGUgSUQgaXMgd3JpdHRlbiwgZmx1c2hlZCwgYmVmb3JlIHRoZSBzdGVwIGlzIGNhbGxlZCBydW5uaW5nLCBhcyBmb3IgYSBqb2IgdGhlIHN0ZXAgc3RhcnRlZCBpdHNlbGYuCiAgICAgICAgICAgICAgICAkbG9zdEtpbmQgPSAndm1tcycKICAgICAgICAgICAgICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAoJ1JlYWQtSm9iLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkpIHsgJGxvc3RLaW5kID0gJ2NsdXN0ZXInIH0KICAgICAgICAgICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBlcnJvciA9ICRudWxsOyBqb2JJZCA9ICRsb3N0OyBqb2JLaW5kID0gJGxvc3RLaW5kOyBhdHRhY2hlZCA9ICR0cnVlIH0KICAgICAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgICAgICAgICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgICAgICAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdydW5uaW5nJzsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICAgICAgICAgIHJldHVybgogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdzdGFydGluZyc7IHN0YXJ0aW5nQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgVXBkYXRlLUVudHJ5U2FmZSAkRSAkU3RlcAogICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUpKSB7IHJldHVybiB9CiAgICAkciA9ICRudWxsCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSB7CiAgICAgICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICR3aHkuY29kZSAkd2h5Lm1lc3NhZ2UKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgfQogICAgaWYgKCRhd2FpdCAtYW5kICRudWxsIC1uZSAkciAtYW5kIChbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgLW5lICcnIC1vciAkbnVsbCAtbmUgKEdldC1GaWVsZCAkciAnd29yaycpKSkgewogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ0Egd2FpdGluZyBzdGVwIHN0YXJ0cyBubyBqb2IuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKCRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ3NraXAnKSAtZXEgJHRydWUpIHsKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3NraXBwZWQnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgIHJldHVybgogICAgfQogICAgJGpvYklkID0gJycKICAgIGlmICgkbnVsbCAtbmUgJHIpIHsgJGpvYklkID0gW3N0cmluZ10oR2V0LUZpZWxkICRyICdqb2JJZCcpIH0KICAgICR3b3JrID0gJG51bGwKICAgIGlmICgkbnVsbCAtbmUgJHIpIHsgJHdvcmsgPSBHZXQtRmllbGQgJHIgJ3dvcmsnIH0KICAgIGlmICgkam9iSWQgLW5lICcnKSB7CiAgICAgICAgIyBUaGUgam9iJ3MgSUQgaXMgd3JpdHRlbiwgZmx1c2hlZCwgYmVmb3JlIHRoZSBzdGVwIGlzIGNhbGxlZCBydW5uaW5nLgogICAgICAgICRqb2JLaW5kID0gW3N0cmluZ10oR2V0LUZpZWxkICRyICdqb2JLaW5kJykKICAgICAgICBpZiAoJGpvYktpbmQgLW5lICdiaXRzJyAtYW5kICRqb2JLaW5kIC1uZSAnY2x1c3RlcicpIHsgJGpvYktpbmQgPSAndm1tcycgfQogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgam9iSWQgPSAkam9iSWQ7IGpvYktpbmQgPSAkam9iS2luZCB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdydW5uaW5nJzsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICBpZiAoJG51bGwgLW5lICR3b3JrKSB7IFN0YXJ0LVdvcmtUYXNrICRFICRTdGVwIH0KICAgIGlmICgkam9iSWQgLWVxICcnIC1hbmQgJG51bGwgLWVxICR3b3JrIC1hbmQgJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnZG9uZScpIC1lcSAkdHJ1ZSkgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwIH0KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gd29yayB0YXNrczogdGhlIGxvbmcgcGFydCBvZiBhIHN0ZXAgKGEgaGFzaCwgYSBsaXN0IGNoZWNrKSBydW5zIGluIGEgdGFzayBvZiBpdHMgb3duLCBhbmQgdGhlIGxvb3Agb25seSB3YXRjaGVzIGl0IC0tLS0KZnVuY3Rpb24gR2V0LVdvcmtUYXNrTmFtZShbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgeyByZXR1cm4gKCdFYXN5Uk1NIEh5cGVyLVYgd29yayAnICsgJE9wSWQgKyAnICcgKyBbc3RyaW5nXSRJbmRleCkgfQpmdW5jdGlvbiBTdGFydC1Xb3JrVGFzaygkRSwgJFN0ZXApIHsKICAgICRuYW1lID0gR2V0LVdvcmtUYXNrTmFtZSAoW3N0cmluZ10kRS5vcElkKSAoW2ludF0kU3RlcC5pbmRleCkKICAgICRwcmVmaXggPSAiYCRIdk1vZGU9J3dvcmsnO2AkSHZPcD0nIiArIFtzdHJpbmddJEUub3BJZCArICInO2AkSHZTdGVwPSIgKyBbc3RyaW5nXSRTdGVwLmluZGV4ICsgJzsnCiAgICBSZWdpc3Rlci1PcFRhc2sgJG5hbWUgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkSHZSdW5TaGEgJHByZWZpeCkgJGZhbHNlCiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHdvcmsgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgdGFzayA9ICRuYW1lOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBzdGF0ZSA9ICdydW5uaW5nJyB9IH0KICAgIFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRuYW1lCn0KZnVuY3Rpb24gUmVtb3ZlLVdvcmtUYXNrKFtzdHJpbmddJE5hbWUpIHsKICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJE5hbWUgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFJ1bnMgaW4gdGhlIHdvcmsgdGFzazogdGhlIHN0ZXBzIGZpbGUncyBXb3JrLUstTiBmdW5jdGlvbiwgdGhlbiB0aGUgcmVzdWx0IGludG8gdGhlIHN0ZXAsIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBJbnZva2UtT3BXb3JrKFtzdHJpbmddJE9wSWQsIFtpbnRdJEluZGV4KSB7CiAgICAkZSA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRlKSkgeyByZXR1cm4gfQogICAgJHN0ZXAgPSBAKCRlLnN0ZXBzKVskSW5kZXhdCiAgICAkc3RhdGUgPSAnZG9uZScKICAgICRyZXN1bHQgPSAkbnVsbAogICAgJGVyciA9ICRudWxsCiAgICB0cnkgeyAkcmVzdWx0ID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1dvcmstJyArIFtzdHJpbmddJGUua2luZCArICctJyArIFtzdHJpbmddJHN0ZXAubmFtZSkgJGUgJHN0ZXAgJG51bGwgfSBjYXRjaCB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICAkZXJyID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgfQogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJG5vdykgeyByZXR1cm4gfQogICAgICAgICRzID0gQCgkbm93LnN0ZXBzKVskSW5kZXhdCiAgICAgICAgJHcgPSBHZXQtUHJvcCAkcyAnd29yaycKICAgICAgICBpZiAoJG51bGwgLWVxICR3KSB7IHJldHVybiB9CiAgICAgICAgU2V0LVByb3AgJHcgJ3N0YXRlJyAkc3RhdGUKICAgICAgICBTZXQtUHJvcCAkcyAnd29ya1Jlc3VsdCcgJHJlc3VsdAogICAgICAgIGlmICgkbnVsbCAtbmUgJGVycikgeyBTZXQtUHJvcCAkcyAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRlcnIuY29kZTsgbWVzc2FnZSA9ICRlcnIubWVzc2FnZSB9KSB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRub3cKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQoKIyAtLS0tIHdhdGNoaW5nIGEgcnVubmluZyBzdGVwIC0tLS0KIyBCSVRTIHNheXMgYSBzaXplIGl0IGRvZXMgbm90IGtub3cgYXMgVUludDY0Lk1heFZhbHVlLCB3aGljaCBkb2VzIG5vdCBmaXQgYSBbbG9uZ106IGl0IGlzIC0xIGhlcmUsIG5ldmVyIGFuIGV4Y2VwdGlvbi4KZnVuY3Rpb24gQ29udmVydFRvLVN0ZXBCeXRlcygkVmFsdWUpIHsKICAgICR1ID0gW3VpbnQ2NF0wCiAgICB0cnkgeyAkdSA9IFt1aW50NjRdJFZhbHVlIH0gY2F0Y2ggeyByZXR1cm4gW2xvbmddLTEgfQogICAgaWYgKCR1IC1ndCBbdWludDY0XVtsb25nXTo6TWF4VmFsdWUpIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIHJldHVybiBbbG9uZ10kdQp9CiMgJEZhY3RzIChhIGhhc2h0YWJsZSB0aGUgY2FsbGVyIGhhbmRzIGluKSBnZXRzIHdoYXQgdGhlIGpvdXJuYWwncyBqb2IgcmVjb3JkIGRvZXMgbm90IGtlZXA6IHRoZSBCSVRTIHN0YXRlJ3MgbmFtZSBhbmQgdGhlIGJ5dGUgY291bnRzLgpmdW5jdGlvbiBSZWFkLVN0ZXBKb2IoJFN0ZXAsICRGYWN0cyA9ICRudWxsKSB7CiAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JLaW5kIC1lcSAnYml0cycpIHsKICAgICAgICAkaiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRqKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgICAgICAjIEJJVFMgc3RhdGVzIG1hcHBlZCB0byB0aGUgQ0lNIGpvYiBzdGF0ZXMgdGhlIGpvdXJuYWwga2VlcHM6IHRyYW5zZmVycmVkIGlzIDcsIGFuIGVycm9yIGlzIDEwLCBjYW5jZWxsZWQgaXMgOC4KICAgICAgICAkc3RhdGUgPSA0CiAgICAgICAgJG5hbWUgPSBbc3RyaW5nXSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKCRuYW1lIC1lcSAnVHJhbnNmZXJyZWQnKSB7ICRzdGF0ZSA9IDcgfSBlbHNlaWYgKCRuYW1lIC1lcSAnRXJyb3InKSB7ICRzdGF0ZSA9IDEwIH0gZWxzZWlmICgkbmFtZSAtZXEgJ0NhbmNlbGxlZCcpIHsgJHN0YXRlID0gOCB9CiAgICAgICAgJGdvdCA9IENvbnZlcnRUby1TdGVwQnl0ZXMgJGouQnl0ZXNUcmFuc2ZlcnJlZAogICAgICAgICR0b3RhbCA9IENvbnZlcnRUby1TdGVwQnl0ZXMgJGouQnl0ZXNUb3RhbAogICAgICAgIGlmICgkbnVsbCAtbmUgJEZhY3RzKSB7ICRGYWN0c1snc3RhdGVOYW1lJ10gPSAkbmFtZTsgJEZhY3RzWydieXRlcyddID0gJGdvdDsgJEZhY3RzWyd0b3RhbCddID0gJHRvdGFsIH0KICAgICAgICAkcGN0ID0gMAogICAgICAgIGlmICgkdG90YWwgLWd0IDAgLWFuZCAkZ290IC1nZSAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDEwMCwgW21hdGhdOjpGbG9vcigxMDAgKiBbZG91YmxlXSRnb3QgLyBbZG91YmxlXSR0b3RhbCkpIH0KICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJHRydWU7IGpvYlN0YXRlID0gJHN0YXRlOyBwZXJjZW50ID0gJHBjdDsgZXJyb3JDb2RlID0gJChpZiAoJHN0YXRlIC1lcSAxMCkgeyAxIH0gZWxzZSB7IDAgfSk7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICB9CiAgICByZXR1cm4gKFJlYWQtSm9iSW5mbyAoW3N0cmluZ10kU3RlcC5qb2JJZCkpCn0KIyBUaGUgYnl0ZSBjYXAgb2YgYSBzdGVwJ3MgQklUUyBqb2I6IG9wdC1pbiwgYW5kIG9ubHkgZm9yIGEgc3RlcCB3aG9zZSBzdGVwcyBmaWxlIGhhcyBhIEdldC1DYXAtPGtpbmQ+LTxzdGVwPiBmdW5jdGlvbi4gSXQgcmV0dXJucwojIHttYXgsIGNvZGUsIHRleHQsIHVua25vd25Db2RlLCB1bmtub3duVGV4dH0uIEEgc3RlcCB3aXRob3V0IG9uZSBpcyB3YXRjaGVkIGFzIGJlZm9yZTogbm8gY2FwLgpmdW5jdGlvbiBHZXQtU3RlcEJ5dGVDYXAoJEUsICRTdGVwKSB7CiAgICAkZm4gPSAnR2V0LUNhcC0nICsgW3N0cmluZ10kRS5raW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICBpZiAoLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkgeyByZXR1cm4gJG51bGwgfQogICAgJGNhcCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsCiAgICBpZiAoJG51bGwgLWVxICRjYXAgLW9yIFtsb25nXShHZXQtUHJvcCAkY2FwICdtYXgnKSAtbGUgMCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICRjYXAKfQojIFdoYXQgdGhlIGJ5dGUgY291bnRzIHNheSBhZ2FpbnN0IGEgY2FwOiAnJyAod2l0aGluIGl0KSwgJ292ZXInIChtb3JlIHdhcyBmZXRjaGVkLCBvciBhbm5vdW5jZWQsIHRoYW4gdGhlIGNhcCkgb3IgJ3Vua25vd24nIChieXRlcyBhcmUgY29taW5nIGFuZAojIHRoZSBzaXplIHdhcyBuZXZlciBzYWlkKS4gVGhlIGNvdW50cyBhcmUgcmVhZCB3aGlsZSB0aGUgam9iIHJ1bnMsIHNvIGEgam9iIGxhcmdlciB0aGFuIHRoZSBjYXAgaXMgc3RvcHBlZCwgbm90IG9ubHkgZm91bmQgb3V0IGF0IGl0cyBlbmQuCmZ1bmN0aW9uIEdldC1TdGVwQ2FwVmVyZGljdCgkRmFjdHMsICRDYXApIHsKICAgIGlmICgkbnVsbCAtZXEgJENhcCkgeyByZXR1cm4gJycgfQogICAgJG1heCA9IFtsb25nXShHZXQtUHJvcCAkQ2FwICdtYXgnKQogICAgaWYgKFtsb25nXSRGYWN0c1snYnl0ZXMnXSAtZ3QgJG1heCAtb3IgW2xvbmddJEZhY3RzWyd0b3RhbCddIC1ndCAkbWF4KSB7IHJldHVybiAnb3ZlcicgfQogICAgaWYgKFtsb25nXSRGYWN0c1snYnl0ZXMnXSAtZ3QgMCAtYW5kIFtsb25nXSRGYWN0c1sndG90YWwnXSAtbHQgMCAtYW5kIFtzdHJpbmddJEZhY3RzWydzdGF0ZU5hbWUnXSAtZXEgJ1RyYW5zZmVycmluZycpIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJRCBsaXN0IGEgc3RlcCdzIHJvbGxiYWNrIGdldHMgKHRoZSBJRHMgdGhlIGpvdXJuYWwga2VwdCBmb3IgdGhpcyBvcGVyYXRpb24pLCBvciAkbnVsbC4KZnVuY3Rpb24gR2V0LVN0ZXBSb2xsYmFja0lkcygkRSkgewogICAgJHJhdyA9IEdldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRFLm9wSWQpICdpZHMnCiAgICBpZiAoJG51bGwgLW5lICRyYXcgLWFuZCBbc3RyaW5nXSRyYXcgLW5lICcnKSB7IHJldHVybiBAKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRyYXcpKSB9CiAgICByZXR1cm4gJG51bGwKfQojIEEgQklUUyBqb2IgdGhhdCBicm9rZSBpdHMgY2FwOiB0aGUgam9iIGlzIGNhbmNlbGxlZCBieSBpdHMgSUQsIHRoZSBzdGVwJ3Mgb3duIHJvbGxiYWNrIHJlbW92ZXMgd2hhdCBpdCB3cm90ZSAodGhlIHBhcnRpYWwgZmlsZSksIGFuZCB0aGUgc3RlcCBmYWlscyB3aXRoCiMgdGhlIGNhcCdzIGNvZGUuIEEgcm9sbGJhY2sgdGhhdCBjYW5ub3QgZmluaXNoIGlzIGxlZnQgZm9yIFJvbGwgYmFjazsgdGhlIGZhaWx1cmUgaXMgdGhlIHNhbWUuCmZ1bmN0aW9uIFN0b3AtU3RlcE92ZXJDYXAoJEUsICRTdGVwLCAkQ2FwLCBbc3RyaW5nXSRWZXJkaWN0KSB7CiAgICAkY29kZSA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ2NvZGUnKQogICAgJHRleHQgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd0ZXh0JykKICAgIGlmICgkVmVyZGljdCAtZXEgJ3Vua25vd24nKSB7ICRjb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndW5rbm93bkNvZGUnKTsgJHRleHQgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd1bmtub3duVGV4dCcpIH0KICAgIHRyeSB7CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRyYiA9IEdldC1Qcm9wICRTdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVW5kby0nICsgW3N0cmluZ10kcmIpKSkgewogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1VuZG8tJyArIFtzdHJpbmddJHJiKSAkRSAkU3RlcCAoR2V0LVN0ZXBSb2xsYmFja0lkcyAkRSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgfQogICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICRjb2RlICR0ZXh0Cn0KIyBBIEJJVFMgam9iIHRoYXQgaXMgbm90IGdvaW5nOiBTdXNwZW5kZWQgKG5vYm9keSByZXN1bWVzIGEgam9iIG5vYm9keSBzdXNwZW5kZWQpIGlzIHJlc3VtZWQgb25jZTsgb25lIHRoYXQgc3RheXMgU3VzcGVuZGVkLCBvciBpbiBhIHRyYW5zaWVudCBlcnJvcgojIChCSVRTIHJldHJpZXMgYnkgaXRzZWxmKSwgZm9yIGxvbmdlciB0aGFuIGl0cyBncmFjZSBpcyBhIGZhaWx1cmUgb2YgdGhlIHN0ZXAsIG5vdCBhIHdhaXQgdG8gdGhlIGhvbGQncyBjZWlsaW5nLiBSZXR1cm5zICR0cnVlIHdoZW4gdGhlIHN0ZXAgd2FzIHN0b3BwZWQuCmZ1bmN0aW9uIFRlc3QtU3RlcEpvYlN0dWNrKCRFLCAkU3RlcCwgJEZhY3RzKSB7CiAgICAkaWR4ID0gW2ludF0kU3RlcC5pbmRleAogICAgJG5hbWUgPSBbc3RyaW5nXSRGYWN0c1snc3RhdGVOYW1lJ10KICAgIGlmICgkbmFtZSAtbmUgJ1N1c3BlbmRlZCcgLWFuZCAkbmFtZSAtbmUgJ1RyYW5zaWVudEVycm9yJykgewogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRTdGVwICdzdHVja1NpbmNlJykpIHsgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgc3R1Y2tTaW5jZSA9ICRudWxsOyBzdHVja1N0YXRlID0gJG51bGwgfSB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQogICAgJHNpbmNlID0gR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU2luY2UnCiAgICBpZiAoJG51bGwgLWVxICRzaW5jZSAtb3IgW3N0cmluZ10oR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU3RhdGUnKSAtbmUgJG5hbWUpIHsKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBzdHVja1NpbmNlID0gKEdldC1Ob3dUZXh0KTsgc3R1Y2tTdGF0ZSA9ICRuYW1lIH0KICAgICAgICBpZiAoJG5hbWUgLWVxICdTdXNwZW5kZWQnKSB7CiAgICAgICAgICAgIHRyeSB7ICRqID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKTsgaWYgKCRudWxsIC1lcSAkaikgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfTsgJG51bGwgPSBSZXN1bWUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqIC1Bc3luY2hyb25vdXMgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9CiAgICAkZ3JhY2UgPSAxMjAKICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zaWVudEVycm9yJykgeyAkZ3JhY2UgPSA5MDAgfQogICAgaWYgKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAoQ29udmVydFRvLVV0Y1RpbWUgJHNpbmNlKSkuVG90YWxTZWNvbmRzIC1sdCAkZ3JhY2UpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkd2hhdCA9ICdmYWlsaW5nIGFuZCByZXRyeWluZycKICAgIGlmICgkbmFtZSAtZXEgJ1N1c3BlbmRlZCcpIHsgJHdoYXQgPSAnc3VzcGVuZGVkJyB9CiAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgaGFzIGJlZW4gJyArICR3aGF0ICsgJyBmb3IgbW9yZSB0aGFuICcgKyBbc3RyaW5nXVtpbnRdKCRncmFjZSAvIDYwKSArICcgbWludXRlcy4gUmVzdW1lIHN0YXJ0cyBpdCBhZ2FpbjsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJykKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIFdhdGNoLVN0ZXAoJEUsICRTdGVwKSB7CiAgICAkaWR4ID0gW2ludF0kU3RlcC5pbmRleAogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lCiAgICAkdyA9IEdldC1Qcm9wICRTdGVwICd3b3JrJwogICAgaWYgKCRudWxsIC1uZSAkdykgewogICAgICAgICR3c3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAnc3RhdGUnKQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZG9uZScpIHsgUmVtb3ZlLVdvcmtUYXNrIChbc3RyaW5nXSR3LnRhc2spOyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgaWYgKCR3c3RhdGUgLWVxICdmYWlsZWQnKSB7CiAgICAgICAgICAgIFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKQogICAgICAgICAgICAkd2h5ID0gR2V0LVByb3AgJFN0ZXAgJ2Vycm9yJwogICAgICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgKFtzdHJpbmddKEdldC1Qcm9wICR3aHkgJ2NvZGUnKSkgKFtzdHJpbmddKEdldC1Qcm9wICR3aHkgJ21lc3NhZ2UnKSkKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgICR0ID0gR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChbc3RyaW5nXSR3LnRhc2spIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgJHlvdW5nID0gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAoQ29udmVydFRvLVV0Y1RpbWUgJHcuc3RhcnRlZEF0KSkuVG90YWxTZWNvbmRzIC1sdCAzMCkKICAgICAgICBpZiAoLW5vdCAkeW91bmcgLWFuZCAoJG51bGwgLWVxICR0IC1vciBbc3RyaW5nXSR0LlN0YXRlIC1uZSAnUnVubmluZycpKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICd3b3JrX3N0b3BwZWQnICdUaGUgd29yayB0YXNrIHN0b3BwZWQgYmVmb3JlIGl0IGZpbmlzaGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iSWQgLW5lICcnKSB7CiAgICAgICAgJGZhY3RzID0gQHt9CiAgICAgICAgIyBBIGNsdXN0ZXIncyBtb3ZlIGhhcyBubyBqb2Igb2JqZWN0OiB0aGUgc3RlcHMgZmlsZSByZWFkcyB0aGUgcm9sZSBhbmQgYW5zd2VycyBpbiBhIGpvYidzIHNoYXBlIChraW5kIGNsdXN0ZXIpLgogICAgICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdjbHVzdGVyJykgeyAkaW5mbyA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdSZWFkLUpvYi0nICsgJGtpbmQgKyAnLScgKyAkbmFtZSkgJEUgJFN0ZXAgJG51bGwgfSBlbHNlIHsgJGluZm8gPSBSZWFkLVN0ZXBKb2IgJFN0ZXAgJGZhY3RzIH0KICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBqb2IgPSAkaW5mbyB9CiAgICAgICAgaWYgKC1ub3QgJGluZm8uZm91bmQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ2pvYl92YW5pc2hlZCcgJ1RoZSBqb2IgY2Fubm90IGJlIGZvdW5kIGFueSBtb3JlLCBhbmQgd2FzIG5vdCBzZWVuIHRvIGZpbmlzaC4nOyByZXR1cm4gfQogICAgICAgICRzdGF0ZSA9IFtpbnRdJGluZm8uam9iU3RhdGUKICAgICAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JLaW5kIC1lcSAnYml0cycgLWFuZCAkZmFjdHMuQ29udGFpbnNLZXkoJ3N0YXRlTmFtZScpKSB7CiAgICAgICAgICAgICRjYXAgPSBHZXQtU3RlcEJ5dGVDYXAgJEUgJFN0ZXAKICAgICAgICAgICAgJHZlcmRpY3QgPSBHZXQtU3RlcENhcFZlcmRpY3QgJGZhY3RzICRjYXAKICAgICAgICAgICAgaWYgKCR2ZXJkaWN0IC1uZSAnJykgeyBTdG9wLVN0ZXBPdmVyQ2FwICRFICRTdGVwICRjYXAgJHZlcmRpY3Q7IHJldHVybiB9CiAgICAgICAgICAgIGlmICgoVGVzdC1Kb2JBY3RpdmUgJHN0YXRlKSAtYW5kIChUZXN0LVN0ZXBKb2JTdHVjayAkRSAkU3RlcCAkZmFjdHMpKSB7IHJldHVybiB9CiAgICAgICAgfQogICAgICAgIGlmIChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIHsKICAgICAgICAgICAgJHByb2dyZXNzID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHBlcmNlbnQgPSBbaW50XSRpbmZvLnBlcmNlbnQgfQogICAgICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkcHJvZ3Jlc3MKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgIGlmICgkc3RhdGUgLWVxIDcgLWFuZCBbaW50XSRpbmZvLmVycm9yQ29kZSAtZXEgMCkgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgOCkgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NhbmNlbGVkJyAnVGhlIGpvYiB3YXMgY2FuY2VsZWQuJzsgcmV0dXJuIH0KICAgICAgICAkdGV4dCA9IFtzdHJpbmddJGluZm8uZXJyb3JEZXNjcmlwdGlvbgogICAgICAgIGlmICgkdGV4dCAtZXEgJycpIHsgJHRleHQgPSAnVGhlIGpvYiBlbmRlZCB3aXRoIEh5cGVyLVYgZXJyb3IgY29kZSAnICsgW3N0cmluZ10kaW5mby5lcnJvckNvZGUgKyAnLicgfQogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICR0ZXh0CiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIEEgc3RlcCB3aXRoIG5vIGpvYjogYXNrIGZvciBpdHMgZWZmZWN0LgogICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArICRuYW1lKSAkRSAkU3RlcCAkbnVsbAogICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdkb25lJykgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2ZhaWxlZCcpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBzdGVwIGRpZCBub3QgaGF2ZSB0aGUgZWZmZWN0IGl0IHNob3VsZC4nOyByZXR1cm4gfQogICAgaWYgKFRlc3QtU3RlcEF3YWl0ICRTdGVwKSB7IFVwZGF0ZS1Bd2FpdFByb2dyZXNzICRFICRTdGVwIH0KfQojIEFuIGF3YWl0IHN0ZXAncyBwcm9ncmVzczogd2hhdCBoYXMgYXJyaXZlZCAoR2V0LVByb2dyZXNzLUstTiksIHNhdmVkIG9ubHkgd2hlbiBpdCBncmV3LCBzbyB0aGF0IGEgbG9uZyBjb3B5IGtlZXBzIHRoZSBob2xkIGxpdmUgYW5kIGEKIyB3YWl0IHdpdGggbm90aGluZyBhcnJpdmluZyBkb2VzIG5vdCAodGhlIGhvbGQgdGhlbiBzdGFsbHMsIGFzIGZvciBhbnkgc3RlcCB0aGF0IG1ha2VzIG5vIHByb2dyZXNzKS4KZnVuY3Rpb24gVXBkYXRlLUF3YWl0UHJvZ3Jlc3MoJEUsICRTdGVwKSB7CiAgICAkZm4gPSAnR2V0LVByb2dyZXNzLScgKyBbc3RyaW5nXSRFLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IHJldHVybiB9CiAgICAkZ290ID0gJG51bGwKICAgIHRyeSB7ICRnb3QgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgcmV0dXJuIH0KICAgIGlmICgkbnVsbCAtZXEgJGdvdCkgeyByZXR1cm4gfQogICAgJGJ5dGVzID0gW2xvbmddKEdldC1GaWVsZCAkZ290ICdieXRlcycpCiAgICAkdG90YWwgPSBbbG9uZ10oR2V0LUZpZWxkICRnb3QgJ3RvdGFsJykKICAgICRiZWZvcmUgPSBbbG9uZ10tMQogICAgJG9sZCA9IEdldC1Qcm9wICRTdGVwICdwcm9ncmVzcycKICAgIGlmICgkbnVsbCAtbmUgJG9sZCkgeyAkYmVmb3JlID0gW2xvbmddKEdldC1Qcm9wICRvbGQgJ2J5dGVzJykgfQogICAgaWYgKCRieXRlcyAtbGUgJGJlZm9yZSkgewogICAgICAgICMgTm90aGluZyBuZXcgYXJyaXZlZC4gQSBzdGVwIHRoYXQgc2F5cyBpdHMgd29yayBpcyBzdGlsbCBhbGl2ZSAoe2FsaXZlOiB0cnVlfTogYSBtb3ZlJ3MgbWVtb3J5IHBoYXNlIGNvcGllcyBubyBmaWxlLCBBRFItMDExNQogICAgICAgICMgVzMtM2EpIG1vdmVzIGl0cyBwcm9ncmVzcyB0aW1lIG9uY2UgYSBtaW51dGUsIHNvIHRoZSBob2xkIGRvZXMgbm90IHN0YWxsIHdoaWxlIEh5cGVyLVYgd29ya3MuCiAgICAgICAgaWYgKChHZXQtRmllbGQgJGdvdCAnYWxpdmUnKSAtbmUgJHRydWUpIHsgcmV0dXJuIH0KICAgICAgICAkYXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJG9sZCAnYXQnKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGF0IC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRhdCkuVG90YWxTZWNvbmRzIC1sdCA2MCkgeyByZXR1cm4gfQogICAgICAgICRieXRlcyA9ICRiZWZvcmUKICAgIH0KICAgICRwY3QgPSAwCiAgICBpZiAoJHRvdGFsIC1ndCAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDk5LCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGJ5dGVzIC8gW2RvdWJsZV0kdG90YWwpKSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHByb2dyZXNzID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGJ5dGVzID0gJGJ5dGVzOyB0b3RhbCA9ICR0b3RhbDsgYXQgPSAoR2V0LU5vd1RleHQpIH07IHBlcmNlbnQgPSAkcGN0IH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gcm9sbGluZyBiYWNrOiBlYWNoIHRvdWNoZWQgc3RlcCdzIHJvbGxiYWNrLCBuZXdlc3QgZmlyc3QsIGZyb20gdGhlIHNhZmUgc3RhdGU7IG5vdGhpbmcgaXMgZGVsZXRlZCBidXQgdGhyb3VnaCBSZW1vdmUtRmlsZVNhZmVseSAtLS0tCmZ1bmN0aW9uIFN0ZXAtUm9sbGJhY2soJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICAkcGVuZGluZyA9IEAoJHN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3BlbmRpbmcnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3JvbGxlZF9iYWNrJyB9KQogICAgaWYgKCRwZW5kaW5nLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdyb2xsZWRfYmFjayc7IHJldHVybiB9CiAgICAkc3RlcCA9ICRwZW5kaW5nWyRwZW5kaW5nLkNvdW50IC0gMV0KICAgICRyYiA9IEdldC1Qcm9wICRzdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnKSB7CiAgICAgICAgJGlkcyA9IEdldC1TdGVwUm9sbGJhY2tJZHMgJEUKICAgICAgICAkbmFtZSA9ICdVbmRvLScgKyBbc3RyaW5nXSRyYgogICAgICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ25vdF9zdXBwb3J0ZWQnICdUaGlzIHZlcnNpb24gb2YgdGhlIHJ1bm5lciBjYW5ub3QgdW5kbyB0aGF0IHN0ZXAuJzsgcmV0dXJuIH0KICAgICAgICB0cnkgeyAkbnVsbCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJHN0ZXAgJGlkcyB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJHN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3JvbGxlZF9iYWNrJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSBvbmUgcGFzcyBvdmVyIG9uZSBlbnRyeSAtLS0tCmZ1bmN0aW9uIFN0ZXAtT3BFbnRyeSgkRSkgewogICAgaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdzdGFydGluZycgLWFuZCAkbnVsbCAtZXEgJEUuYWNrQXQpIHsKICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdydW5uaW5nJwogICAgICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfSBlbHNlaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdydW5uaW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgICMgQSBSZXN1bWUgb3IgUm9sbCBiYWNrIHNldCB0aGUgc3RhdGUgYW5kIGNsZWFyZWQgdGhlIGFja25vd2xlZGdlbWVudC4KICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgIH0KICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIFtzdHJpbmddJEUuc3RhdGUgLW5lICdydW5uaW5nJykgeyByZXR1cm4gfQogICAgaWYgKC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkRSkpIHsKICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnZmlsZXNfY2hhbmdlZCcgJ1RoZSBzdGVwcyBmaWxlIG9mIHRoaXMgb3BlcmF0aW9uIGlzIG1pc3Npbmcgb3Igd2FzIGNoYW5nZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJEUuZGlyZWN0aW9uIC1lcSAncm9sbGJhY2snKSB7IFN0ZXAtUm9sbGJhY2sgJEU7IHJldHVybiB9CiAgICAkdG9kbyA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkdG9kby5Db3VudCAtZXEgMCkgeyBTZXQtRW50cnlFbmRlZCAkRSAnc3VjY2VlZGVkJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHRvZG9bMF0KICAgIHN3aXRjaCAoW3N0cmluZ10kc3RlcC5zdGF0ZSkgewogICAgICAgICdwZW5kaW5nJyB7IFN0YXJ0LVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgICdydW5uaW5nJyB7IFdhdGNoLVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgIGRlZmF1bHQgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAncnVubmVyX3N0b3BwZWQnICdBIHN0ZXAgd2FzIGxlZnQgaW4gYW4gdW5jbGVhciBzdGF0ZS4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyAtLS0tIGhvdXNla2VlcGluZzogdG9tYnN0b25lcywgb2xkIGZpbGVzLCBhIGhvbGQgd2hvc2UgZW50cnkgaXMgZ29uZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1QcnVuaW5nIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgY29udGludWUgfQogICAgICAgICAgICAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZS5lbmRlZEF0CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzApIHsKICAgICAgICAgICAgICAgIE5ldy1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkKICAgICAgICAgICAgICAgIFNldC1PcFZhbHVlICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChOZXctT3BUb21ic3RvbmUgJGUpIC1Db21wcmVzcykKICAgICAgICAgICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGlkKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUb21ic3RvbmVzJykpIHsKICAgICAgICAgICAgJHQgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJHQgPSAkbnVsbCB9CiAgICAgICAgICAgICRlbmRlZCA9ICRudWxsCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHQpIHsgJGVuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICR0ICdlbmRlZEF0JykgfQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlbmRlZCAtYW5kICgkbm93IC0gJGVuZGVkKS5Ub3RhbERheXMgLWdlIDM2NSkgeyBSZW1vdmUtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkaWQpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yICgtbm90IChHZXQtRW50cnlPcGVuICRlKSAtYW5kIFtzdHJpbmddJGUuc3RhdGUgLW5lICdpbnRlcnJ1cHRlZCcpKSB7IFJlbW92ZS1Ib3N0SG9sZCAkaWQgfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFN0ZXBzIGZpbGVzIGFuZCBvbGRlciBydW5uZXIgZmlsZXMgdGhhdCBubyBvcGVuIGVudHJ5IGFuZCBubyB0YXNrIG5hbWVzIGFyZSByZW1vdmVkIChvbmx5IHRocm91Z2ggUmVtb3ZlLU93bkZpbGUpLgpmdW5jdGlvbiBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyhbc3RyaW5nW11dJEtlZXBTdGVwcykgewogICAgJGRpciA9IEdldC1SdW5uZXJGb2xkZXIKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGRpciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGYuTmFtZSAtbWF0Y2ggJ15odnJ1bi0oWzAtOWEtZl17OH0pXC5wczEkJykgewogICAgICAgICAgICBpZiAoJGYuTmFtZSAtbmUgKCdodnJ1bi0nICsgKFtzdHJpbmddJEh2UnVuU2hhKS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgICAgIH0gZWxzZWlmICgkZi5OYW1lIC1tYXRjaCAnLXN0ZXBzLShbMC05YS1mXXs4fSlcLnBzbTEkJykgewogICAgICAgICAgICBpZiAoQCgkS2VlcFN0ZXBzKSAtbm90Y29udGFpbnMgJE1hdGNoZXNbMV0pIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfQogICAgfQp9CiMgTm90aGluZyBvZiBvdXJzIGlzIGtlcHQgb25jZSB0aGUgYWdlbnQgaXMgZ29uZSBhbmQgbm90aGluZyBpcyBvcGVuOiB0aGUgdGFza3MsIHRoZSBmaWxlcywgdGhlIGpvdXJuYWwsIHRoZSBob2xkcy4KZnVuY3Rpb24gSW52b2tlLVNlbGZDbGVhbiB7CiAgICBpZiAoJG51bGwgLW5lIChHZXQtU2VydmljZSAtTmFtZSBFYXN5Uk1NQWdlbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7IHJldHVybiAkZmFsc2UgfQogICAgIyBBIHRydXN0IHRoYXQgaGFzIG5vdCBlbmRlZCBpcyBzdGlsbCB0byBiZSB0YWtlbiBiYWNrIGJ5IGl0cyBvd24gdGFzayAoQURSLTAxMTUgc2VjdGlvbiAyLjMpLCB3aGljaCBuZWVkcyBpdHMgcmVjb3JkLgogICAgaWYgKEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RydXN0JykuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkdCBpbiBAKEdldC1TY2hlZHVsZWRUYXNrIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uVGFza05hbWUuU3RhcnRzV2l0aCgnRWFzeVJNTSBIeXBlci1WICcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkgfSkpIHsgUmVtb3ZlLVdvcmtUYXNrICR0LlRhc2tOYW1lIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICRudWxsID0gUmVtb3ZlLU93bkZpbGUgKEdldC1SdW5uZXJGb2xkZXIpCiAgICBSZW1vdmUtT3BSZWdpc3RyeQogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSB0aGUgbG9vcCAtLS0tCmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckluZm8gewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgJGluZm8gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgaHZydW5TaGEgPSBbc3RyaW5nXSRIdlJ1blNoYTsgam91cm5hbFZlcnNpb24gPSAxIH0KICAgICAgICBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRpbmZvIC1Db21wcmVzcykKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIE9uZSBwYXNzOiBldmVyeSBvcGVuIGVudHJ5IGdldHMgb25lIHN0ZXAgb2Ygd29yay4gUmV0dXJucyBob3cgbWFueSBlbnRyaWVzIGFyZSBvcGVuIChydW5uaW5nLCBvciB3YWl0aW5nIHRvIGJlIGFja25vd2xlZGdlZCkuCmZ1bmN0aW9uIEludm9rZS1SdW5uZXJQYXNzKCRTZWVuKSB7CiAgICAkb3BlbiA9IDAKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJFNlZW4uQ29udGFpbnNLZXkoJGlkKSAtYW5kIFtpbnRdJGUucmV2aXNpb24gLWx0IFtpbnRdJFNlZW5bJGlkXSkgewogICAgICAgICAgICBpZiAoR2V0LUVudHJ5T3BlbiAkZSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2pvdXJuYWxfcm9sbGVkX2JhY2snICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIHdlbnQgYmFjayB0byBhbiBlYXJsaWVyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICAkU2VlblskaWRdID0gW2ludF0kZS5yZXZpc2lvbgogICAgICAgIGlmICgtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJG9wZW4rKwogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgdHJ5IHsgU3RlcC1PcEVudHJ5ICRlIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkb3Blbgp9CmZ1bmN0aW9uIEludm9rZS1SdW5uZXJCb2R5IHsKICAgIFdyaXRlLVJ1bm5lckluZm8KICAgIEludm9rZS1TdGFydHVwU2NhbgogICAgJG51bGwgPSBXYWl0LUh5cGVyVlNlcnZpY2VzCiAgICAkc2VlbiA9IEB7fQogICAgJGlkbGUgPSAwCiAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRvcGVuID0gSW52b2tlLVJ1bm5lclBhc3MgJHNlZW4KICAgICAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRsYXN0UHJ1bmUpLlRvdGFsTWludXRlcyAtZ2UgNjApIHsKICAgICAgICAgICAgSW52b2tlLVBydW5pbmcKICAgICAgICAgICAgJGtlZXAgPSBAKCkKICAgICAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZSAtYW5kICgoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpKSB7ICRrZWVwICs9IChbc3RyaW5nXSRlLnN0ZXBzU2hhKS5TdWJzdHJpbmcoMCwgW21hdGhdOjpNaW4oOCwgKFtzdHJpbmddJGUuc3RlcHNTaGEpLkxlbmd0aCkpIH0KICAgICAgICAgICAgfQogICAgICAgICAgICBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyAka2VlcAogICAgICAgICAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgfQogICAgICAgIGlmICgkb3BlbiAtZ3QgMCkgeyAkaWRsZSA9IDAgfSBlbHNlIHsgJGlkbGUgKz0gKEdldC1SdW5uZXJTZWNvbmRzKSB9CiAgICAgICAgaWYgKCRpZGxlIC1nZSAzMCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICBpZiAoSW52b2tlLVNlbGZDbGVhbikgeyByZXR1cm4gfQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgKEdldC1SdW5uZXJTZWNvbmRzKQogICAgfQp9CmZ1bmN0aW9uIEludm9rZS1PcFJ1bm5lciB7CiAgICAkbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLVJ1bm5lcicKICAgICRnb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRnb3QgPSAkbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRnb3QgPSAkdHJ1ZSB9CiAgICBpZiAoLW5vdCAkZ290KSB7ICRteC5EaXNwb3NlKCk7IHJldHVybiB9CiAgICB0cnkgewogICAgICAgIHRyeSB7IEludm9rZS1SdW5uZXJCb2R5IH0gY2F0Y2ggewogICAgICAgICAgICAjIFRoZSBsb29wJ3Mgb3duIGZhaWx1cmUgaXMga2VwdCBmb3Igd2hvZXZlciBsb29rcywgYW5kIHRoZSBuZXh0IHN0YXJ0IG9mIHRoZSBydW5uZXIgYmVnaW5zIHdpdGggdGhlIHN0YXJ0dXAgc2Nhbi4KICAgICAgICAgICAgdHJ5IHsgU2V0LU9wVmFsdWUgJycgJ1J1bm5lckVycm9yJyAoKEdldC1Ob3dUZXh0KSArICcgJyArIFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgewogICAgICAgIHRyeSB7ICRteC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJG14LkRpc3Bvc2UoKQogICAgfQp9CiMgV2hhdCB0aGUgdGFzaydzIGNvbW1hbmQgc2V0IChIdiB2YXJpYWJsZXMpIHNheXMgdG8gZG86IHRoZSBydW5uZXIsIG9yIG9uZSB3b3JrIHRhc2suCmZ1bmN0aW9uIFN0YXJ0LUh2RW50cnkgewogICAgJG1vZGUgPSBHZXQtVmFyaWFibGUgLU5hbWUgSHZNb2RlIC1WYWx1ZU9ubHkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmIChbc3RyaW5nXSRtb2RlIC1lcSAnd29yaycpIHsKICAgICAgICBJbnZva2UtT3BXb3JrIChbc3RyaW5nXShHZXQtVmFyaWFibGUgLU5hbWUgSHZPcCAtVmFsdWVPbmx5KSkgKFtpbnRdKEdldC1WYXJpYWJsZSAtTmFtZSBIdlN0ZXAgLVZhbHVlT25seSkpCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBJbnZva2UtT3BSdW5uZXIKfQoKU3RhcnQtSHZFbnRyeQo='))
$HvRunSha = '3d7f8ff6f7c55116b60d5d565df0aa2c731a4cd692b0a7659d578f9a565932ea'
$HvStepsPrefix = 'replica'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1SOiB0aGUgc3RlcHMgb2YgdGhlIHJlcGxpY2EgcGFja2FnZSdzIGZvdXIgb3BlcmF0aW9ucyAoQURSLTAwOTkgc2VjdGlvbiAxYi41OyBjb250cmFjdCBzZWN0aW9uIDYuNjsgQURSLTAxMTcpLiBUaGUgcnVubmVyIGltcG9ydHMgdGhpcyBmaWxlIGJ5CiMgaXRzIFNIQS0yNTYgYW5kIGNhbGxzIEludm9rZS1TdGVwLTxraW5kPi08c3RlcD4sIFRlc3QtU3RlcC0uLi4sIFdvcmstPGtpbmQ+LTxzdGVwPiwgVW5kby08cm9sbGJhY2s+IGFuZCBHZXQtU2FmZS08a2luZD4uIEl0IHJ1bnMgYXMgU1lTVEVNIGluIHRoZQojIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSByZXF1ZXN0IHBhcmFtZXRlcjsgdGhlIHZhbHVlcyB0aGUgcmVxdWVzdCBjYXJyaWVkIGFyZSBpbiB0aGUgZW50cnkncyBwYXJhbXMuCiMKIyBXaGF0IHRoZXNlIHN0ZXBzIGtlZXAgdG86CiMgICAqIHRoZSBWTSBpcyBmb3VuZCBieSBpdHMgSUQgYW5kIGl0cyBSRUFMIHJlcGxpY2F0aW9uIGlzIHJlYWQgYWdhaW4gYmVmb3JlIGV2ZXJ5IGNoYW5nZSwgYW5kIG9ubHkgdGhlIHRhYmxlJ3MgdHJhbnNpdGlvbnMgYXJlIG1hZGU7CiMgICAqIGEgcmVzdGFydCBvZiB0aGUgaG9zdCBpcyBhbiBpbnRlcnJ1cHRpb246IHRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgYWZ0ZXIgaXQsIGFuZCBSZXN1bWUgYXNrcyBlYWNoIHN0ZXAncyBUZXN0LVN0ZXAgZmlyc3Q7CiMgICAqIHRoZSBsb25nIGNhbGxzICh0aGUgbGFzdCBkZWx0YSBvZiBhIHBsYW5uZWQgZmFpbG92ZXIsIHRoZSBmYWlsb3ZlciBpdHNlbGYpIHJ1biBpbiBhIHdvcmsgdGFzayBvZiB0aGUgcnVubmVyLCBuZXZlciBpbiBpdHMgbG9vcDsKIyAgICogbm90aGluZyBpcyBkZWxldGVkLCBubyBmaWxlIGlzIHJlY29yZGVkIGFzIGEgbGVmdG92ZXIsIGFuZCBhIFZNIGlzIG5ldmVyIHJlbW92ZWQ6IHRoZSBvbmx5IHJlbW92YWwgaXMgUmVtb3ZlLVZNUmVwbGljYXRpb24sIGFuZAojICAgICBTdG9wLVZNRmFpbG92ZXIgKHdoaWNoIEh5cGVyLVYgaXRzZWxmIHVzZXMgdG8gZW5kIGEgdGVzdCBmYWlsb3ZlciBvciBhIHByZXBhcmVkIG9uZSkuCgojID09PT0gcmVwbGljYSBydWxlcyAoV1AtUik6IHRoZSBibG9jayBiZXR3ZWVuIHRoZSB0d28gIj09PT0iIGxpbmVzIGlzIHRoZSBzYW1lIGluIHNyYy9saWIudHh0IGFuZCBpbiBzcmMvc3RlcHMucHNtMSwgYW5kIGEgdGVzdCBjb21wYXJlcyBpdCA9PT09CiMgVGhlIHN0ZXBzIGZpbGUgcnVucyBpbiB0aGUgcnVubmVyLCB3aGVyZSB0aGVyZSBpcyBubyAkcCwgc28gbm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4KIyBPbmUgcm93IGlzICI8YWN0aW9uPnw8bW9kZT58PHN0YXRlPiI6IHRoZSBhY3Rpb24gbWF5IHN0YXJ0IHdoZW4gdGhlIFZNJ3MgcmVwbGljYXRpb24gbW9kZSBhbmQgc3RhdGUgYXJlIHRoZXNlIChlbnVtIG5hbWVzIGluIHNuYWtlCiMgY2FzZSkuIEFueXRoaW5nIG5vdCBsaXN0ZWQgaXMgcmVmdXNlZC4gVGhlIHNhbWUgcm93cyBhcmUgaW4gdGFibGUuZ28uCmZ1bmN0aW9uIEdldC1ScFRhYmxlIHsKICAgIHJldHVybiBAKAogICAgICAgICdlbmFibGV8bm9uZXxkaXNhYmxlZCcsCiAgICAgICAgJ2ZhaWxvdmVyX3Rlc3Rfc3RhcnR8cmVwbGljYXxyZXBsaWNhdGluZycsCiAgICAgICAgJ2ZhaWxvdmVyX3Rlc3Rfc3RvcHxyZXBsaWNhfHJlcGxpY2F0aW5nJywKICAgICAgICAnZmFpbG92ZXJfcHJlcGFyZXxwcmltYXJ5fHJlcGxpY2F0aW5nJywKICAgICAgICAnZmFpbG92ZXJfY2FuY2VsfHByaW1hcnl8cHJlcGFyZWRfZm9yX2ZhaWxvdmVyJywKICAgICAgICAnZmFpbG92ZXJfc3dpdGNofHJlcGxpY2F8cmVwbGljYXRpbmcnLAogICAgICAgICdmYWlsb3Zlcl91bnBsYW5uZWR8cmVwbGljYXxyZXBsaWNhdGluZycsCiAgICAgICAgJ2ZhaWxvdmVyX2NvbXBsZXRlfHJlcGxpY2F8ZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywKICAgICAgICAnZmFpbG92ZXJfcm9sbGJhY2t8cmVwbGljYXxmYWlsZWRfb3Zlcl93YWl0aW5nX2NvbXBsZXRpb24nLAogICAgICAgICdyZXZlcnNlfHJlcGxpY2F8ZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywKICAgICAgICAncmV2ZXJzZXxyZXBsaWNhfGZhaWxlZF9vdmVyJywKICAgICAgICAnc3VzcGVuZHxwcmltYXJ5fHJlcGxpY2F0aW5nJywKICAgICAgICAncmVzdW1lfHByaW1hcnl8c3VzcGVuZGVkJywKICAgICAgICAncmVzdW1lfHByaW1hcnl8ZXJyb3InLAogICAgICAgICdyZXN5bmN8cHJpbWFyeXxyZXN5bmNocm9uaXplX3N1c3BlbmRlZCcsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHJlYWR5X2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8aW5pdGlhbF9yZXBsaWNhdGlvbl9pbl9wcm9ncmVzcycsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHdhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLAogICAgICAgICdyZW1vdmV8cHJpbWFyeXxyZXBsaWNhdGluZycsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHN1c3BlbmRlZCcsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fGVycm9yJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8cmVzeW5jaHJvbml6ZV9zdXNwZW5kZWQnLAogICAgICAgICdyZW1vdmV8cmVwbGljYXx3YWl0aW5nX2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywKICAgICAgICAncmVtb3ZlfHJlcGxpY2F8cmVwbGljYXRpbmcnLAogICAgICAgICdyZW1vdmV8cmVwbGljYXxzdXNwZW5kZWQnLAogICAgICAgICdyZW1vdmV8cmVwbGljYXxlcnJvcicsCiAgICAgICAgJ3JlbW92ZXxyZXBsaWNhfHJlc3luY2hyb25pemVfc3VzcGVuZGVkJywKICAgICAgICAncmVtb3ZlfHJlcGxpY2F8ZmFpbGVkX292ZXInCiAgICApCn0KIyBUaGUgVk0ncyBSRUFMIHJlcGxpY2F0aW9uLCByZWFkIGZyb20gSHlwZXItViBub3cgYnkgdGhlIFZNJ3MgSUQgKGEgZnJlc2ggcmVhZCBlYWNoIHRpbWUpOiB7dm0sIGlkLCBzdGF0ZSwgbW9kZSwgaGVhbHRofS4KZnVuY3Rpb24gR2V0LVJwU25hcHNob3QoW3N0cmluZ10kVm1JZCkgewogICAgJGcgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRWbUlkLCBbcmVmXSRnKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICR2ID0gJGZvdW5kWzBdCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgdm0gPSAkdgogICAgICAgIGlkID0gKENvbnZlcnRUby1HdWlkVGV4dCAkdi5JZCkKICAgICAgICBzdGF0ZSA9IChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICR2ICdSZXBsaWNhdGlvblN0YXRlJykpCiAgICAgICAgbW9kZSA9IChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICR2ICdSZXBsaWNhdGlvbk1vZGUnKSkKICAgICAgICBoZWFsdGggPSAoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkdiAnUmVwbGljYXRpb25IZWFsdGgnKSkKICAgIH0KfQpmdW5jdGlvbiBUZXN0LVJwQWxsb3dlZChbc3RyaW5nXSRBY3Rpb24sICRTbmFwKSB7CiAgICByZXR1cm4gKEAoR2V0LVJwVGFibGUpIC1jb250YWlucyAoJEFjdGlvbiArICd8JyArIFtzdHJpbmddJFNuYXAubW9kZSArICd8JyArIFtzdHJpbmddJFNuYXAuc3RhdGUpKQp9CmZ1bmN0aW9uIEFzc2VydC1ScEFsbG93ZWQoW3N0cmluZ10kQWN0aW9uLCAkU25hcCkgewogICAgaWYgKC1ub3QgKFRlc3QtUnBBbGxvd2VkICRBY3Rpb24gJFNuYXApKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgW3N0cmluZ10kU25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgW3N0cmluZ10kU25hcC5zdGF0ZSArICciLCB3aGljaCBkb2VzIG5vdCBhbGxvdyB0aGlzLicpCiAgICB9Cn0KIyBUaGUgYWN0aW9ucyB0aGF0IG1heSBzdGFydCBvbiB0aGlzIHNuYXBzaG90LCBzb3J0ZWQuCmZ1bmN0aW9uIEdldC1ScEFsbG93ZWRMaXN0KCRTbmFwKSB7CiAgICAkb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkcm93IGluIEAoR2V0LVJwVGFibGUpKSB7CiAgICAgICAgJHBhcnQgPSAkcm93LlNwbGl0KCd8JykKICAgICAgICBpZiAoJHBhcnRbMV0gLWVxIFtzdHJpbmddJFNuYXAubW9kZSAtYW5kICRwYXJ0WzJdIC1lcSBbc3RyaW5nXSRTbmFwLnN0YXRlIC1hbmQgJG91dCAtbm90Y29udGFpbnMgJHBhcnRbMF0pIHsgJG91dCArPSAkcGFydFswXSB9CiAgICB9CiAgICByZXR1cm4gQCgkb3V0IHwgU29ydC1PYmplY3QpCn0KIyBIeXBlci1WJ3Mgb3duIHJ1bGUgZm9yIHRoZSBLZXJiZXJvcyAoSFRUUCkgbGlzdGVuZXIsIGZvdW5kIGJ5IGl0cyBpbnRlcm5hbCBuYW1lLCBuZXZlciBieSBpdHMgKHRyYW5zbGF0ZWQpIGRpc3BsYXkgbmFtZS4KZnVuY3Rpb24gR2V0LVJwRmlyZXdhbGxSdWxlIHsKICAgIHJldHVybiAoQChHZXQtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICdWSVJULUhWUkhUVFBMLUluLVRDUC1Ob1Njb3BlJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAxKQp9CmZ1bmN0aW9uIFRlc3QtUnBSdWxlRW5hYmxlZCgkUnVsZSkgewogICAgJGUgPSBHZXQtUHJvcCAkUnVsZSAnRW5hYmxlZCcKICAgIHJldHVybiAoJG51bGwgLW5lICRlIC1hbmQgJGUuVG9TdHJpbmcoKSAtZXEgJ1RydWUnKQp9CiMgVGhlIHBsYW5uZWQgc3dpdGNoLW92ZXIgcmV2ZXJzZXMgdGhlIHJlcGxpY2F0aW9uLCB3aGljaCBtYWtlcyBUSElTIGhvc3QgKHRoZSBvbGQgcHJpbWFyeSkgdGhlIHJlY2VpdmVyIG9mIHRoZSBuZXcgcHJpbWFyeSdzIHJlcGxpY2F0aW9uLiBIeXBlci1WCiMgbGV0cyBpdCBkbyB0aGF0IG9ubHkgd2hlbiB0aGlzIGhvc3QgaXMgYSByZXBsaWNhdGlvbiBzZXJ2ZXIgdGhhdCBhY2NlcHRzIHRoZSBuZXcgcHJpbWFyeSAoS2VyYmVyb3Mgb3ZlciBIVFRQIHBvcnQgODAsIHRoZSBsaXN0ZW5lcidzIGZpcmV3YWxsCiMgcnVsZSwgYW4gYXV0aG9yaXphdGlvbiBlbnRyeSBmb3IgdGhlIG5ldyBwcmltYXJ5KSBBTkQgdGhlIHZpcnR1YWwgbWFjaGluZSBpdHNlbGYgbmFtZXMgdGhlIG5ldyBwcmltYXJ5IGFzIGFsbG93ZWQgKGl0cyBBbGxvd2VkUHJpbWFyeVNlcnZlcikuCiMgVGhlIGVudHJ5IGZvciB0aGUgbmV3IHByaW1hcnksIGZvdW5kIHRoZSB3YXkgSHlwZXItViBuYW1lcyBpdCAodGhlIGZ1bGwgbmFtZSwgb3IgdGhlIHNhbWUgZmlyc3QgbGFiZWwpLCBvciAkbnVsbC4KZnVuY3Rpb24gRmluZC1ScFJldmVyc2VFbnRyeShbc3RyaW5nXSRTZXJ2ZXIpIHsKICAgICRzaG9ydCA9ICRTZXJ2ZXIuU3BsaXQoJy4nKVswXQogICAgZm9yZWFjaCAoJGUgaW4gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRuID0gW3N0cmluZ10oR2V0LVByb3AgJGUgJ0FsbG93ZWRQcmltYXJ5U2VydmVyJykKICAgICAgICBpZiAoJG4gLW5lICcnIC1hbmQgKCRuLkVxdWFscygkU2VydmVyLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJG4uU3BsaXQoJy4nKVswXS5FcXVhbHMoJHNob3J0LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkpIHsgcmV0dXJuICRlIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgUmVmdXNlcyAocmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeSkgdW5sZXNzIHRoaXMgaG9zdCBjYW4gcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb24gZnJvbSAkTmV3UHJpbWFyeTsgcmV0dXJucyB0aGUgYXV0aG9yaXphdGlvbiBlbnRyeS4KZnVuY3Rpb24gQXNzZXJ0LVJwUmV2ZXJzZVJlYWR5KFtzdHJpbmddJE5ld1ByaW1hcnkpIHsKICAgIGlmICgkTmV3UHJpbWFyeSAtZXEgJycpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3JldmVyc2Vfbm90X3JlYWR5JyAnVGhlIHJlcGxpY2Egc2VydmVyIG9mIHRoaXMgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBrbm93biwgc28gdGhlIHJldmVyc2VkIHJlcGxpY2F0aW9uIGNhbm5vdCBiZSBwcmVwYXJlZC4nIH0KICAgICRzcnYgPSBIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uU2VydmVyCiAgICAkb2sgPSAoKEdldC1Qcm9wICRzcnYgJ1JlcGxpY2F0aW9uRW5hYmxlZCcpIC1lcSAkdHJ1ZSAtYW5kIFtpbnRdKEdldC1Qcm9wICRzcnYgJ0tlcmJlcm9zQXV0aGVudGljYXRpb25Qb3J0JykgLWVxIDgwIC1hbmQgKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJHNydiAnQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZScpKS5Db250YWlucygna2VyYmVyb3MnKSkKICAgIGlmICgtbm90ICRvaykgeyBTdG9wLVdpdGggJ3JlcGxpY2FfcmV2ZXJzZV9ub3RfcmVhZHknICgnVGhpcyBjb21wdXRlciBjYW5ub3QgcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb246IGl0IGlzIG5vdCBzZXQgdXAgYXMgYSByZXBsaWNhdGlvbiBzZXJ2ZXIgZm9yIEtlcmJlcm9zIG92ZXIgSFRUUCAocG9ydCA4MCkuIFVzZSAiQWxsb3cgdGhpcyBob3N0IHRvIHJlY2VpdmUgcmVwbGljYXMiIG9uIHRoaXMgY29tcHV0ZXIsIG5hbWluZyAnICsgJE5ld1ByaW1hcnkgKyAnIGFzIHRoZSBwcmltYXJ5LCBhbmQgdHJ5IGFnYWluLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoJG51bGwgLWVxICRydWxlIC1vciAtbm90IChUZXN0LVJwUnVsZUVuYWJsZWQgJHJ1bGUpKSB7IFN0b3AtV2l0aCAncmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeScgKCdUaGlzIGNvbXB1dGVyIGNhbm5vdCByZWNlaXZlIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbjogdGhlIGZpcmV3YWxsIHJ1bGUgZm9yIHRoZSBIeXBlci1WIFJlcGxpY2EgSFRUUCBsaXN0ZW5lciBpcyBtaXNzaW5nIG9yIG9mZi4gVXNlICJBbGxvdyB0aGlzIGhvc3QgdG8gcmVjZWl2ZSByZXBsaWNhcyIgb24gdGhpcyBjb21wdXRlciwgbmFtaW5nICcgKyAkTmV3UHJpbWFyeSArICcgYXMgdGhlIHByaW1hcnksIGFuZCB0cnkgYWdhaW4uIE5vdGhpbmcgd2FzIGNoYW5nZWQuJykgfQogICAgJGVudHJ5ID0gRmluZC1ScFJldmVyc2VFbnRyeSAkTmV3UHJpbWFyeQogICAgaWYgKCRudWxsIC1lcSAkZW50cnkpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3JldmVyc2Vfbm90X3JlYWR5JyAoJ1RoaXMgY29tcHV0ZXIgZG9lcyBub3QgYWxsb3cgJyArICROZXdQcmltYXJ5ICsgJyBhcyBhIHByaW1hcnkgc2VydmVyLCBzbyBpdCBjYW5ub3QgcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb24uIFVzZSAiQWxsb3cgdGhpcyBob3N0IHRvIHJlY2VpdmUgcmVwbGljYXMiIG9uIHRoaXMgY29tcHV0ZXIsIG5hbWluZyAnICsgJE5ld1ByaW1hcnkgKyAnIGFzIHRoZSBwcmltYXJ5LCBhbmQgdHJ5IGFnYWluLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpIH0KICAgIHJldHVybiAkZW50cnkKfQojIFRoZSB1bnBsYW5uZWQgZmFpbG92ZXIgKEFEUi0wMTE1IHNlY3Rpb24gNi4yKTogdGhlIHJlcGxpY2EncyBvd24gcHJpbWFyeSBzZXJ2ZXIsIGFzIEh5cGVyLVYgbmFtZXMgaXQsIG11c3QgYmUgdGhlIGhvc3QgdGhlIHNlcnZlciBmb3VuZCB0byBiZQojIGRvd24gKHRoZSBzYW1lIGZpcnN0IGxhYmVsKS4gT3RoZXJ3aXNlIHRoZSBob3N0IG5hbWVkIGlzIG5vdCB0aGlzIHJlcGxpY2EncyBwcmltYXJ5LCBhbmQgcmFpc2luZyB0aGUgcmVwbGljYSBjb3VsZCBydW4gYSBzZWNvbmQgY29weSB3aGlsZQojIGl0cyByZWFsIHByaW1hcnkgc3RpbGwgcnVucy4KZnVuY3Rpb24gQXNzZXJ0LVJwUHJpbWFyeUlzKCRWbSwgW3N0cmluZ10kUHJpbWFyeSkgewogICAgJGhhdmUgPSBbc3RyaW5nXShHZXQtUHJvcCAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbiAtVk0gJFZtIC1FcnJvckFjdGlvbiBTdG9wIHwgU2VsZWN0LU9iamVjdCAtRmlyc3QgMSkgJ1ByaW1hcnlTZXJ2ZXJOYW1lJykKICAgIGlmICgkUHJpbWFyeSAtZXEgJycgLW9yICRoYXZlIC1lcSAnJyAtb3IgLW5vdCAkaGF2ZS5TcGxpdCgnLicpWzBdLkVxdWFscygkUHJpbWFyeS5TcGxpdCgnLicpWzBdLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9wZWVyX21pc21hdGNoJyAnVGhpcyByZXBsaWNhJydzIHByaW1hcnkgc2VydmVyIGlzIG5vdCB0aGUgaG9zdCB0aGF0IHdhcyBmb3VuZCB0byBiZSBkb3duLCBzbyBub3RoaW5nIHdhcyBzdGFydGVkLiBOYW1lIHRoZSBob3N0IHRoaXMgdmlydHVhbCBtYWNoaW5lIHJlcGxpY2F0ZXMgZnJvbS4nCiAgICB9Cn0KIyBBIHJlY292ZXJ5IHBvaW50IG9mIHRoaXMgcmVwbGljYSwgYnkgaXRzIElEOiBhIGNoZWNrcG9pbnQgb2Ygb25lIG9mIHRoZSB0aHJlZSBSZXBsaWNhIHR5cGVzLiBIeXBlci1WIGtlZXBzIG9ubHkgdGhlIG5ld2VzdCBvbmVzLCBzbyBhIHBvaW50CiMgdGhhdCB3YXMgcmVhZCBhIHdoaWxlIGFnbyBtYXkgYmUgZ29uZS4KZnVuY3Rpb24gR2V0LVJwUmVjb3ZlcnlQb2ludCgkVm0sIFtzdHJpbmddJElkKSB7CiAgICAkZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmIChbZ3VpZF06OlRyeVBhcnNlKCRJZCwgW3JlZl0kZykpIHsKICAgICAgICAkd2FudCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZwogICAgICAgICR0eXBlcyA9IEAoJ3JlcGxpY2EnLCAnYXBwX2NvbnNpc3RlbnRfcmVwbGljYScsICdzeW5jZWRfcmVwbGljYScpCiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkVm0gLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUd1aWRUZXh0ICRzLklkKSAtZXEgJHdhbnQgLWFuZCAkdHlwZXMgLWNvbnRhaW5zIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRzICdTbmFwc2hvdFR5cGUnKSkpIHsgcmV0dXJuICRzIH0KICAgICAgICB9CiAgICB9CiAgICBTdG9wLVdpdGggJ3JlY292ZXJ5X3BvaW50X21pc3NpbmcnICdUaGUgcmVjb3ZlcnkgcG9pbnQgdGhhdCB3YXMgY2hvc2VuIGlzIG5vdCBvbiB0aGlzIGhvc3QgYW55IG1vcmU6IEh5cGVyLVYga2VlcHMgb25seSB0aGUgbmV3ZXN0IG9uZXMuIFJlYWQgdGhlIHJlY292ZXJ5IHBvaW50cyBhZ2FpbiBhbmQgY2hvb3NlIG9uZS4gTm90aGluZyB3YXMgc3RhcnRlZC4nCn0KIyBUaGUgdmlydHVhbCBtYWNoaW5lcyB0aGF0IHN0aWxsIG5lZWQgdGhpcyBjb21wdXRlciBhcyBhIHJlcGxpY2Egc2VydmVyOiBpdHMgcmVwbGljYXMsIGFuZCBhIHByaW1hcnkgcHJlcGFyZWQgZm9yIGEgcGxhbm5lZCBmYWlsb3ZlciAodGhlCiMgc3dpdGNoLW92ZXIgcmV2ZXJzZXMgdGhlIHJlcGxpY2F0aW9uIGJhY2sgdG8gdGhpcyBjb21wdXRlcikuCmZ1bmN0aW9uIEdldC1ScFJlY2VpdmluZyB7CiAgICAkb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkdiBpbiBAKEh5cGVyLVZcR2V0LVZNIHwgU29ydC1PYmplY3QgLVByb3BlcnR5IE5hbWUpKSB7CiAgICAgICAgJG1vZGUgPSBDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICR2ICdSZXBsaWNhdGlvbk1vZGUnKQogICAgICAgICRwcmVwYXJlZCA9ICgkbW9kZSAtZXEgJ3ByaW1hcnknIC1hbmQgKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJHYgJ1JlcGxpY2F0aW9uU3RhdGUnKSkgLWVxICdwcmVwYXJlZF9mb3JfZmFpbG92ZXInKQogICAgICAgIGlmICgkbW9kZSAtZXEgJ3JlcGxpY2EnIC1vciAkbW9kZSAtZXEgJ2V4dGVuZGVkX3JlcGxpY2EnIC1vciAkcHJlcGFyZWQpIHsgJG91dCArPSBbc3RyaW5nXSR2Lk5hbWUgfQogICAgfQogICAgcmV0dXJuIEAoJG91dCkKfQpmdW5jdGlvbiBBc3NlcnQtUnBOb3RoaW5nUmVjZWl2ZXMgewogICAgJG5hbWVzID0gQChHZXQtUnBSZWNlaXZpbmcpCiAgICBpZiAoJG5hbWVzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICAkc2hvd24gPSAoQCgkbmFtZXMgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAxMCkgLWpvaW4gJywgJykKICAgIGlmICgkbmFtZXMuQ291bnQgLWd0IDEwKSB7ICRzaG93biA9ICRzaG93biArICcgYW5kICcgKyBbc3RyaW5nXSgkbmFtZXMuQ291bnQgLSAxMCkgKyAnIG1vcmUnIH0KICAgIFN0b3AtV2l0aCAncmVwbGljYV92bXNfcmVjZWl2aW5nJyAoJ1RoaXMgY29tcHV0ZXIgc3RpbGwgcmVjZWl2ZXMgcmVwbGljYXRpb24gZm9yOiAnICsgJHNob3duICsgJy4gUmVtb3ZlIHJlcGxpY2F0aW9uIGZyb20gdGhlc2UgdmlydHVhbCBtYWNoaW5lcyBmaXJzdCAoZmluaXNoIG9yIGNhbmNlbCBhIGZhaWxvdmVyIHRoYXQgaXMgdW5kZXIgd2F5KS4gTm90aGluZyB3YXMgY2hhbmdlZC4nKQp9CiMgVGhlIHByaW1hcmllcyB0aGUgcmVwbGljYXRpb24gc2VydmVyIGFsbG93czoge3ByaW1hcnksIHN0b3JhZ2UsIHRydXN0R3JvdXB9LiBIeXBlci1WIG5hbWVzIHRoZSBmb2xkZXIgaW4gb25lIG9mIHR3byBwcm9wZXJ0aWVzLgpmdW5jdGlvbiBHZXQtUnBFbnRyeVJvd3MgewogICAgJG91dCA9IEAoKQogICAgZm9yZWFjaCAoJGEgaW4gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRzdG9yYWdlID0gW3N0cmluZ10oR2V0LVByb3AgJGEgJ1JlcGxpY2FTdG9yYWdlTG9jYXRpb24nKQogICAgICAgIGlmICgkc3RvcmFnZSAtZXEgJycpIHsgJHN0b3JhZ2UgPSBbc3RyaW5nXShHZXQtUHJvcCAkYSAnUmVwbGljYVNlcnZlclN0b3JhZ2VMb2NhdGlvbicpIH0KICAgICAgICAkb3V0ICs9IFtwc2N1c3RvbW9iamVjdF1AeyBwcmltYXJ5ID0gW3N0cmluZ10oR2V0LVByb3AgJGEgJ0FsbG93ZWRQcmltYXJ5U2VydmVyJyk7IHN0b3JhZ2UgPSAkc3RvcmFnZTsgdHJ1c3RHcm91cCA9IFtzdHJpbmddKEdldC1Qcm9wICRhICdUcnVzdEdyb3VwJykgfQogICAgfQogICAgcmV0dXJuIEAoJG91dCkKfQojID09PT0gZW5kIG9mIHRoZSBzaGFyZWQgYmxvY2sgPT09PQoKZnVuY3Rpb24gR2V0LVJwUGFyYW0oJEUsIFtzdHJpbmddJE5hbWUpIHsgcmV0dXJuIChHZXQtUHJvcCAkRS5wYXJhbXMgJE5hbWUpIH0KZnVuY3Rpb24gR2V0LVJwVm1JZCgkRSkgeyByZXR1cm4gKENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVJwUGFyYW0gJEUgJ3ZtSWQnKSkgfQojIFdoZXRoZXIgdGhlIFZNIChieSBJRCkgaXMgaW4gdGhpcyBIeXBlci1WIHN0YXRlLCB0aGUgbnVtZXJpYy1mcmVlIHdheTogdGhlIGVudW0ncyBuYW1lIGFzIHNuYWtlIGNhc2UgdGV4dC4KZnVuY3Rpb24gR2V0LVJwVm1SdW4oW3N0cmluZ10kVm1JZCkgeyByZXR1cm4gKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVJwU25hcHNob3QgJFZtSWQpLnZtLlN0YXRlKSB9CiMgVGhlIFZNJ3MgTXN2bV9Db21wdXRlclN5c3RlbSwgcGlja2VkIG91dCBvZiB0aGUgYW5zd2VyIGJ5IGl0cyBJRCAoYSBDSU0gZmlsdGVyIGlzIGEgbGl0ZXJhbCBvbmx5KS4KZnVuY3Rpb24gR2V0LVJwVm1TeXN0ZW0oW3N0cmluZ10kVm1JZCkgewogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIC1GaWx0ZXIgIkNhcHRpb249J1ZpcnR1YWwgTWFjaGluZSciKSkgewogICAgICAgIGlmICgoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRWbUlkKSB7IHJldHVybiAkcyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFN0YXJ0cyB0aGUgVk06IHRoZSByZXF1ZXN0IGdvZXMgdG8gSHlwZXItViBhbmQgcmV0dXJuczsgdGhlIHN0ZXAncyBUZXN0LVN0ZXAgc2VlcyB0aGUgc3RhdGUuCmZ1bmN0aW9uIFN0YXJ0LVJwVm0oW3N0cmluZ10kVm1JZCkgewogICAgJHN5cyA9IEdldC1ScFZtU3lzdGVtICRWbUlkCiAgICBpZiAoJG51bGwgLWVxICRzeXMpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRzeXMgLU1ldGhvZE5hbWUgUmVxdWVzdFN0YXRlQ2hhbmdlIC1Bcmd1bWVudHMgQHsgUmVxdWVzdGVkU3RhdGUgPSBbdWludDE2XTIgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgJHJ2ID0gW2ludF0kci5SZXR1cm5WYWx1ZQogICAgaWYgKCRydiAtbmUgMCAtYW5kICRydiAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgJHJ2IH0KfQojIEFza3MgdGhlIGd1ZXN0IHRvIHNodXQgZG93biAoaXQgbmV2ZXIgdHVybnMgdGhlIFZNIG9mZiwgYW5kIG5vdGhpbmcgaGVyZSBlc2NhbGF0ZXMgdG8gaXQpLCBhbmQgcmV0dXJucyBhdCBvbmNlLgpmdW5jdGlvbiBTdGFydC1ScEd1ZXN0U2h1dGRvd24oW3N0cmluZ10kVm1JZCkgewogICAgJGZvdW5kID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9TaHV0ZG93bkNvbXBvbmVudCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLlN5c3RlbU5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJFZtSWQgfSkKICAgIGlmICgkZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub19pbnRlZ3JhdGlvbicgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgY2Fubm90IGJlIGFza2VkIHRvIHNodXQgZG93bjogaXRzIFNodXRkb3duIGludGVncmF0aW9uIHNlcnZpY2UgaXMgbm90IGFuc3dlcmluZy4nIH0KICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgJGZvdW5kWzBdIC1NZXRob2ROYW1lIEluaXRpYXRlU2h1dGRvd24gLUFyZ3VtZW50cyBAeyBGb3JjZSA9ICR0cnVlOyBSZWFzb24gPSAnRWFzeVJNTScgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgJHJ2ID0gW2ludF0kci5SZXR1cm5WYWx1ZQogICAgaWYgKCRydiAtbmUgMCAtYW5kICRydiAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgJHJ2IH0KfQpmdW5jdGlvbiBHZXQtUnBNaW51dGVzU2luY2UoJFRpbWUpIHsKICAgICR0ID0gQ29udmVydFRvLVV0Y1RpbWUgJFRpbWUKICAgIGlmICgkbnVsbCAtZXEgJHQpIHsgcmV0dXJuIDAgfQogICAgcmV0dXJuIChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkdCkuVG90YWxNaW51dGVzCn0KZnVuY3Rpb24gR2V0LVJwU2FmZShbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRUZXh0KSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICRDb2RlOyB0ZXh0ID0gJFRleHQgfSB9CgojIE01OiBhIHJvbGxiYWNrIHRoYXQgY29tZXMgd2hpbGUgdGhlIHN0ZXAncyB3b3JrIHRhc2sgc3RpbGwgcnVucyBtdXN0IG5vdCBsZXQgdGhlIGxhdGUgdGFzayBmaW5pc2ggYSBmYWlsb3Zlci4gVGhlIHRhc2sgaXMgc3RvcHBlZCBhbmQgcmVtb3ZlZCwKIyBhbmQgdGhlIHN0ZXAncyB3b3JrIGlzIG1hcmtlZCBzdG9wcGVkIHdpdGggdGhlIHRpbWU7IHRoZSByb2xsYmFjayBpcyB0aGVuIGludGVycnVwdGVkLCBiZWNhdXNlIEh5cGVyLVYgZ29lcyBvbiB3aXRoIHdoYXQgdGhlIHRhc2sgYmVnYW4gZm9yIGEKIyBtb21lbnQgYWZ0ZXIgdGhlIHRhc2sgaXMgZ29uZSBhbmQgdGhlIHJ1bm5lcidzIGxvb3AgbmV2ZXIgd2FpdHMuIEEgcGVyc29uIHJvbGxzIGJhY2sgYWdhaW4gYWZ0ZXIgYSBtaW51dGUsIGFuZCBvbmx5IHRoZW4gaXMgdGhlIFZNJ3MgcmVwbGljYXRpb24KIyByZWFkIGFuZCBhY3RlZCBvbi4gQSB0YXNrIHRoYXQgd2lsbCBub3Qgc3RvcCBpcyBhbiBpbnRlcnJ1cHRpb24gdG9vLiBOb3RoaW5nIGhlcmUgc2xlZXBzLgpmdW5jdGlvbiBTdG9wLVJwV29yaygkRSwgJFN0ZXApIHsKICAgICR3ID0gR2V0LVByb3AgJFN0ZXAgJ3dvcmsnCiAgICBpZiAoJG51bGwgLWVxICR3KSB7IHJldHVybiB9CiAgICAkbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wICR3ICd0YXNrJykKICAgICRzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICR3ICdzdGF0ZScpCiAgICBpZiAoJHN0YXRlIC1lcSAncnVubmluZycgLWFuZCAkbmFtZSAtbmUgJycpIHsKICAgICAgICB0cnkgeyBTdG9wLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRuYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkdCA9IEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtbmUgJHQgLWFuZCBbc3RyaW5nXSR0LlN0YXRlIC1lcSAnUnVubmluZycpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3dvcmtfcnVubmluZycgJ1RoZSB3b3JrIHRhc2sgb2YgdGhpcyBzdGVwIGlzIHN0aWxsIHJ1bm5pbmcgYW5kIGRpZCBub3Qgc3RvcC4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2suIFRyeSBhZ2FpbiBpbiBhIG1pbnV0ZS4nIH0KICAgICAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRuYW1lIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyB3b3JrID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHRhc2sgPSAkbmFtZTsgc3RhcnRlZEF0ID0gKEdldC1Qcm9wICR3ICdzdGFydGVkQXQnKTsgc3RhdGUgPSAnc3RvcHBlZCc7IHN0b3BwZWRBdCA9IChHZXQtTm93VGV4dCkgfSB9CiAgICAgICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX25vdF9zZXR0bGVkJyAnVGhlIGZhaWxvdmVyIHRhc2sgd2FzIHN0b3BwZWQsIGFuZCBIeXBlci1WIG5lZWRzIGEgbWludXRlIHRvIGZpbmlzaCB3aGF0IGl0IGJlZ2FuLiBOb3RoaW5nIHdhcyByb2xsZWQgYmFjayB5ZXQ6IHJvbGwgYmFjayBhZ2FpbiBpbiBhIG1pbnV0ZS4nCiAgICB9CiAgICBpZiAoJHN0YXRlIC1lcSAnc3RvcHBlZCcgLWFuZCAoR2V0LVJwTWludXRlc1NpbmNlIChHZXQtUHJvcCAkdyAnc3RvcHBlZEF0JykpIC1sdCAxKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX25vdF9zZXR0bGVkJyAnVGhlIGZhaWxvdmVyIHRhc2sgd2FzIHN0b3BwZWQgYSBtb21lbnQgYWdvLiBOb3RoaW5nIHdhcyByb2xsZWQgYmFjayB5ZXQ6IHJvbGwgYmFjayBhZ2FpbiBpbiBhIG1pbnV0ZS4nCiAgICB9Cn0KCiMgRjQ6IHRoZSByZXBsaWNhdGlvbiBzdGF0ZXMgdGhhdCBhcmUgU0VUVExFRCAoSHlwZXItViBpcyBub3QgaW4gdGhlIG1pZGRsZSBvZiBjaGFuZ2luZyB0aGVtKS4gQSByb2xsYmFjayBvZiBhIGZhaWxvdmVyLCBhIHJldmVyc2FsIG9yIGEKIyBwcmVwYXJhdGlvbiBhY3RzIG9ubHkgb24gYSBzZXR0bGVkIHN0YXRlOyBvbiBhbnl0aGluZyBlbHNlIC0tIGEgdHJhbnNpdGlvbmFsIHN0YXRlIHN1Y2ggYXMgcmVjb3ZlcnlfaW5fcHJvZ3Jlc3MsIG9yIG9uZSB0aGlzIHJ1bm5lciBkb2VzIG5vdAojIGtub3cgLS0gaXQgcmVmdXNlcyByZXBsaWNhX25vdF9zZXR0bGVkIGFuZCB0aGUgc3RlcCBzdGF5cyBpbnRlcnJ1cHRlZCwgc28gYSBsYXRlIGNoYW5nZSBjYW4gbmV2ZXIgc2xpcCBwYXN0IGEgbm8tb3Agcm9sbGJhY2sgYW5kIGZpbmlzaCBhCiMgZmFpbG92ZXIgYmVoaW5kIGl0ICh3aGljaCB3b3VsZCByYWlzZSBhIGNvcHkgaGVyZSB3aGlsZSB0aGUgcHJpbWFyeSBpcyBjYW5jZWxsZWQpLiBBIFdISVRFTElTVCwgc28gYSBuZXcgb3IgdW5rbm93biBzdGF0ZSBmYWlscyBzYWZlIChyZWZ1c2VkKS4KZnVuY3Rpb24gR2V0LVJwU2V0dGxlZFN0YXRlcyB7CiAgICByZXR1cm4gQCgnZGlzYWJsZWQnLCAncmVhZHlfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnLCAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJywKICAgICAgICAnZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywgJ2ZhaWxlZF9vdmVyJywgJ3N1c3BlbmRlZCcsICdlcnJvcicsICdyZXN5bmNocm9uaXplX3N1c3BlbmRlZCcpCn0KZnVuY3Rpb24gVGVzdC1ScFNldHRsZWQoJFNuYXApIHsgcmV0dXJuICgoR2V0LVJwU2V0dGxlZFN0YXRlcykgLWNvbnRhaW5zIFtzdHJpbmddJFNuYXAuc3RhdGUpIH0KZnVuY3Rpb24gQXNzZXJ0LVJwU2V0dGxlZCgkU25hcCkgewogICAgaWYgKC1ub3QgKFRlc3QtUnBTZXR0bGVkICRTbmFwKSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9ub3Rfc2V0dGxlZCcgKCdUaGUgcmVwbGljYXRpb24gaXMgaW4gc3RhdGUgIicgKyBbc3RyaW5nXSRTbmFwLnN0YXRlICsgJyIsIHdoaWNoIGlzIHN0aWxsIGNoYW5naW5nLiBOb3RoaW5nIHdhcyByb2xsZWQgYmFjayB5ZXQ6IHRyeSBhZ2FpbiBpbiBhIG1pbnV0ZSwgd2hlbiBpdCBoYXMgc2V0dGxlZC4nKQogICAgfQp9CiMgVGhlIGxhc3QgdGltZSBhIHJlcGxpY2F0aW9uIHdhcyBhcHBsaWVkIHRvIHRoaXMgdmlydHVhbCBtYWNoaW5lIGFzIGEgcmVwbGljYSwgb3IgJG51bGwgd2hlbiBpdCBjYW5ub3QgYmUgcmVhZC4KZnVuY3Rpb24gR2V0LVJwTGFzdFJlcGxpY2F0aW9uKCRWbSkgewogICAgJG0gPSAkbnVsbAogICAgdHJ5IHsgJG0gPSBIeXBlci1WXE1lYXN1cmUtVk1SZXBsaWNhdGlvbiAtVk0gJFZtIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJG51bGwgfQogICAgZm9yZWFjaCAoJG4gaW4gQCgnTGFzdFJlcGxpY2F0aW9uVGltZScsICdMUmVwbFRpbWUnKSkgewogICAgICAgICR2ID0gR2V0LVByb3AgJG0gJG4KICAgICAgICBpZiAoJG51bGwgLW5lICR2KSB7CiAgICAgICAgICAgICR0ID0gQ29udmVydFRvLVV0Y1RpbWUgJHYKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkdCAtYW5kICR0LlllYXIgLWd0IDIwMDApIHsgcmV0dXJuICR0IH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIEEgcmVwbGljYXRpb24gdGhhdCBhcnJpdmVkIGFmdGVyIHRoaXMgc3RlcCBiZWdhbiAoaXRzIHN0YXJ0aW5nQXQpIG1lYW5zIHRoZSBwcmltYXJ5IHN0aWxsIHNlbmRzOiBpdCBpcyBsaXZlLiBBIGJlc3QtZWZmb3J0IGxvY2FsIGNoZWNrLCBub3QgdGhlCiMgc3BsaXQtYnJhaW4gZ3VhcmQgKHRoYXQgaXMgdGhlIHNlcnZlcidzIHJlYWQgb2YgdGhlIHByaW1hcnksIEFEUi0wMTE3KTogaXQgY2F0Y2hlcyBhIGxpdmUgcHJpbWFyeSBvbmx5IGlmIGl0cyByZXBsaWNhdGlvbiBjeWNsZSBmaXJlcyBpbiB0aGlzCiMgd2luZG93LCBhbmQgb25seSB3aGVuIHRoZSB0aW1lIGNhbiBiZSByZWFkLiBBIHByaW1hcnkgdGhhdCBpcyBvZmYgb3IgcHJlcGFyZWQgc2VuZHMgbm90aGluZyBtb3JlLCBzbyBpdCBuZXZlciByZWZ1c2VzIGEgZ2VudWluZSBmYWlsb3Zlci4KZnVuY3Rpb24gQXNzZXJ0LVJwTm9MYXRlUmVwbGljYXRpb24oJFZtLCAkU3RlcCkgewogICAgJHN0YXJ0ZWRBdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkU3RlcCAnc3RhcnRpbmdBdCcpCiAgICBpZiAoJG51bGwgLWVxICRzdGFydGVkQXQpIHsgcmV0dXJuIH0KICAgICRsYXN0ID0gR2V0LVJwTGFzdFJlcGxpY2F0aW9uICRWbQogICAgaWYgKCRudWxsIC1uZSAkbGFzdCAtYW5kICRsYXN0IC1ndCAkc3RhcnRlZEF0LkFkZFNlY29uZHMoNSkpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2FfcHJpbWFyeV9saXZlJyAnVGhlIHByaW1hcnkgaXMgc3RpbGwgcmVwbGljYXRpbmcgdG8gdGhpcyBob3N0IChhIHJlcGxpY2F0aW9uIGFycml2ZWQgYWZ0ZXIgdGhlIGZhaWxvdmVyIGJlZ2FuKSwgc28gaXQgaXMgc3RpbGwgbGl2ZS4gRmFpbGluZyBvdmVyIG5vdyB3b3VsZCByYWlzZSBhbiBvdXQtb2YtZGF0ZSBjb3B5LiBDYW5jZWwgdGhlIHByZXBhcmF0aW9uIG9uIHRoZSBwcmltYXJ5IChvciBzaHV0IHRoZSBwcmltYXJ5IGRvd24pIGFuZCB0cnkgYWdhaW4uJwogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfY29uZmlndXJlOiByZXBsaWNhX2NvbmZpZ3VyZV9ob3N0LiBPbmUgc3RlcCwgY29uZmlndXJlOiB0aGUgcmVwbGljYXRpb24gc2VydmVyIGFjY2VwdHMgS2VyYmVyb3Mgb3ZlciBIVFRQIChwb3J0IDgwKSwgdGhlCiMgcHJpbWFyeSBpcyBhdXRob3JpemVkLCBIeXBlci1WJ3MgZmlyZXdhbGwgcnVsZSBmb3IgdGhlIGxpc3RlbmVyIGlzIG9uLiBXaGF0IHdhcyB0aGVyZSBiZWZvcmUgaXMgaW4gcGFyYW1zLmJlZm9yZS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2NvbmZpZ3VyZS1jb25maWd1cmUoJEUsICRTdGVwLCAkWCkgewogICAgJHByaW1hcnkgPSBbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncHJpbWFyeVNlcnZlcicpCiAgICAkc3J2ID0gSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvblNlcnZlcgogICAgaWYgKChHZXQtUHJvcCAkc3J2ICdSZXBsaWNhdGlvbkVuYWJsZWQnKSAtbmUgJHRydWUgLW9yIFtpbnRdKEdldC1Qcm9wICRzcnYgJ0tlcmJlcm9zQXV0aGVudGljYXRpb25Qb3J0JykgLW5lIDgwKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgaWYgKC1ub3QgKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJHNydiAnQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZScpKS5Db250YWlucygna2VyYmVyb3MnKSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRoYXZlID0gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uQWxsb3dlZFByaW1hcnlTZXJ2ZXIpLkVxdWFscygkcHJpbWFyeSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkKICAgIGlmICgkaGF2ZS5Db3VudCAtZXEgMCkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoJG51bGwgLWVxICRydWxlIC1vciAtbm90IChUZXN0LVJwUnVsZUVuYWJsZWQgJHJ1bGUpKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgcmV0dXJuICdkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfY29uZmlndXJlLWNvbmZpZ3VyZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkcHJpbWFyeSA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdwcmltYXJ5U2VydmVyJykKICAgICRzdG9yYWdlID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3N0b3JhZ2VQYXRoJykKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJHN0b3JhZ2UpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgJHJ1bGUgPSBHZXQtUnBGaXJld2FsbFJ1bGUKICAgIGlmICgkbnVsbCAtZXEgJHJ1bGUpIHsgU3RvcC1XaXRoICdyZXBsaWNhX2ZpcmV3YWxsX21pc3NpbmcnICdUaGlzIGNvbXB1dGVyIGhhcyBubyBmaXJld2FsbCBydWxlIGZvciB0aGUgSHlwZXItViBSZXBsaWNhIEhUVFAgbGlzdGVuZXIsIHNvIGl0IGNhbm5vdCByZWNlaXZlIHJlcGxpY2FzLicgfQogICAgJHNydiA9IEh5cGVyLVZcR2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIKICAgIGlmICgoR2V0LVByb3AgJHNydiAnUmVwbGljYXRpb25FbmFibGVkJykgLWVxICR0cnVlIC1hbmQgW2ludF0oR2V0LVByb3AgJHNydiAnS2VyYmVyb3NBdXRoZW50aWNhdGlvblBvcnQnKSAtbmUgODApIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2FfcG9ydF9kaWZmZXJzJyAnUmVwbGljYXRpb24gaXMgYWxyZWFkeSBvbiB3aXRoIGFub3RoZXIgcG9ydC4gRWFzeVJNTSB1c2VzIHBvcnQgODA7IGNoYW5nZSBpdCBpbiBIeXBlci1WIE1hbmFnZXIgZmlyc3QuJwogICAgfQogICAgIyBDZXJ0aWZpY2F0ZSByZXBsaWNhdGlvbiB0aGF0IGlzIHNldCB1cCBhbHJlYWR5IHN0YXlzOiB0aGUgaG9zdCB0aGVuIGFjY2VwdHMgYm90aC4KICAgICRhdXRoID0gJ0tlcmJlcm9zJwogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRzcnYgJ0FsbG93ZWRBdXRoZW50aWNhdGlvblR5cGUnKSkuQ29udGFpbnMoJ2NlcnRpZmljYXRlJykpIHsgJGF1dGggPSAnQ2VydGlmaWNhdGVBbmRLZXJiZXJvcycgfQogICAgSHlwZXItVlxTZXQtVk1SZXBsaWNhdGlvblNlcnZlciAtUmVwbGljYXRpb25FbmFibGVkICR0cnVlIC1BbGxvd2VkQXV0aGVudGljYXRpb25UeXBlICRhdXRoIC1LZXJiZXJvc0F1dGhlbnRpY2F0aW9uUG9ydCA4MCAtRXJyb3JBY3Rpb24gU3RvcAogICAgJGhhdmUgPSBAKEh5cGVyLVZcR2V0LVZNUmVwbGljYXRpb25BdXRob3JpemF0aW9uRW50cnkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5BbGxvd2VkUHJpbWFyeVNlcnZlcikuRXF1YWxzKCRwcmltYXJ5LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSB9KQogICAgaWYgKCRoYXZlLkNvdW50IC1lcSAwKSB7IEh5cGVyLVZcTmV3LVZNUmVwbGljYXRpb25BdXRob3JpemF0aW9uRW50cnkgLUFsbG93ZWRQcmltYXJ5U2VydmVyICRwcmltYXJ5IC1SZXBsaWNhU3RvcmFnZUxvY2F0aW9uICRzdG9yYWdlIC1UcnVzdEdyb3VwICdFYXN5Uk1NJyAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICBpZiAoLW5vdCAoVGVzdC1ScFJ1bGVFbmFibGVkICRydWxlKSkgeyBFbmFibGUtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICdWSVJULUhWUkhUVFBMLUluLVRDUC1Ob1Njb3BlJyAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQojIFRoZSBjbWRsZXQncyBuYW1lIG9mIGFuIGF1dGhlbnRpY2F0aW9uIHJlYWQgYXMgc25ha2UgY2FzZSB0ZXh0LgpmdW5jdGlvbiBDb252ZXJ0VG8tUnBBdXRoZW50aWNhdGlvbihbc3RyaW5nXSRUZXh0KSB7CiAgICBpZiAoJFRleHQgLWVxICdjZXJ0aWZpY2F0ZScpIHsgcmV0dXJuICdDZXJ0aWZpY2F0ZScgfQogICAgaWYgKCRUZXh0IC1lcSAnY2VydGlmaWNhdGVfYW5kX2tlcmJlcm9zJykgeyByZXR1cm4gJ0NlcnRpZmljYXRlQW5kS2VyYmVyb3MnIH0KICAgIHJldHVybiAnS2VyYmVyb3MnCn0KIyBQdXRzIGJhY2sgd2hhdCBwYXJhbXMuYmVmb3JlIHNheXMgd2FzIHRoZXJlOiBhbiBlbnRyeSB0aGlzIG9wZXJhdGlvbiBtYWRlIGdvZXMsIHRoZSBsaXN0ZW5lcidzIHJ1bGUgZ29lcyBvZmYgaWYgaXQgd2FzIG9mZiwgYW5kIHRoZQojIHNlcnZlciBnb2VzIGJhY2sgdG8gaXRzIGF1dGhlbnRpY2F0aW9uIChvciBvZmYgaWYgaXQgd2FzIG9mZikuIE5vdGhpbmcgZWxzZSBpcyB0b3VjaGVkLgpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19jb25maWd1cmUoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkYiA9IEdldC1ScFBhcmFtICRFICdiZWZvcmUnCiAgICAkcHJpbWFyeSA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdwcmltYXJ5U2VydmVyJykKICAgIGlmICgoR2V0LVByb3AgJGIgJ2VudHJ5RXhpc3RlZCcpIC1uZSAkdHJ1ZSkgewogICAgICAgICRoYXZlID0gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uQWxsb3dlZFByaW1hcnlTZXJ2ZXIpLkVxdWFscygkcHJpbWFyeSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkKICAgICAgICBpZiAoJGhhdmUuQ291bnQgLWd0IDApIHsgSHlwZXItVlxSZW1vdmUtVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtQWxsb3dlZFByaW1hcnlTZXJ2ZXIgJHByaW1hcnkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoJG51bGwgLW5lICRydWxlIC1hbmQgKEdldC1Qcm9wICRiICdmaXJld2FsbEVuYWJsZWQnKSAtbmUgJHRydWUgLWFuZCAoVGVzdC1ScFJ1bGVFbmFibGVkICRydWxlKSkgeyBEaXNhYmxlLU5ldEZpcmV3YWxsUnVsZSAtTmFtZSAnVklSVC1IVlJIVFRQTC1Jbi1UQ1AtTm9TY29wZScgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKChHZXQtUHJvcCAkYiAnZW5hYmxlZCcpIC1uZSAkdHJ1ZSkgewogICAgICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIgLVJlcGxpY2F0aW9uRW5hYmxlZCAkZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gZWxzZSB7CiAgICAgICAgSHlwZXItVlxTZXQtVk1SZXBsaWNhdGlvblNlcnZlciAtQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZSAoQ29udmVydFRvLVJwQXV0aGVudGljYXRpb24gKFtzdHJpbmddKEdldC1Qcm9wICRiICdhdXRoZW50aWNhdGlvbicpKSkgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1yZXBsaWNhX2NvbmZpZ3VyZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2NvbmZpZ3VyZS5jb25maWd1cmUnICdUaGUgaG9zdCBhY2NlcHRzIHJlcGxpY2FzIG9ubHkgd2hlbiBhbGwgb2YgaXQgaXMgc2V0OiB0aGUgc2VydmVyLCB0aGUgYXV0aG9yaXplZCBwcmltYXJ5IGFuZCB0aGUgZmlyZXdhbGwgcnVsZS4gUmVzdW1lIGZpbmlzaGVzIHdoYXQgaXMgbWlzc2luZzsgUm9sbCBiYWNrIHB1dHMgYmFjayB3aGF0IHdhcyB0aGVyZSBiZWZvcmUuJykKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX3VuY29uZmlndXJlOiByZXBsaWNhX3VuY29uZmlndXJlX2hvc3QuIE9uZSBzdGVwLCB1bmNvbmZpZ3VyZTogd2hhdCBwYXJhbXMucGxhbiBsaXN0cyBnb2VzICh0aGUgcHJpbWFyaWVzIEVhc3lSTU0gYXV0aG9yaXplZCwKIyBLZXJiZXJvcywgdGhlIGxpc3RlbmVyJ3MgZmlyZXdhbGwgcnVsZSwgdGhlIHJlcGxpY2F0aW9uIHNlcnZlciBpdHNlbGYpLCB0aGUgc2VydmVyIGxhc3QsIHNvIGEgc2VydmVyIHRoYXQgaXMgb2ZmIG1lYW5zIHRoZSBzdGVwIGlzIG92ZXIuCiMgV2hhdCB3YXMgdGhlcmUgYXQgdGhlIHN0YXJ0IGlzIGluIHBhcmFtcy5iZWZvcmUuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIFRoZSBwbGFuJ3MgcHJpbWFyaWVzIHRoYXQgYXJlIHN0aWxsIGF1dGhvcml6ZWQgYnkgRWFzeVJNTS4gQSBsaXN0IHRoYXQgd2FzIHNhdmVkIGVtcHR5IHJlYWRzIGJhY2sgYXMgbm90aGluZywgb3IgYXMgb25lICRudWxsLgpmdW5jdGlvbiBHZXQtUnBQbGFubmVkKCRQbGFuKSB7IHJldHVybiBAKEAoR2V0LVByb3AgJFBsYW4gJ3JlbW92ZScpIHwgV2hlcmUtT2JqZWN0IHsgJG51bGwgLW5lICRfIH0pIH0KZnVuY3Rpb24gR2V0LVJwU3RpbGxUaGVyZSgkUGxhbikgewogICAgJG5hbWVzID0gQChHZXQtUnBQbGFubmVkICRQbGFuIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfLnByaW1hcnkgfSkKICAgIHJldHVybiBAKEAoR2V0LVJwRW50cnlSb3dzKSB8IFdoZXJlLU9iamVjdCB7ICRfLnRydXN0R3JvdXAgLWNlcSAnRWFzeVJNTScgLWFuZCAkbmFtZXMgLWNvbnRhaW5zICRfLnByaW1hcnkgfSkKfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV91bmNvbmZpZ3VyZS11bmNvbmZpZ3VyZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkcGxhbiA9IEdldC1ScFBhcmFtICRFICdwbGFuJwogICAgaWYgKEAoR2V0LVJwU3RpbGxUaGVyZSAkcGxhbikuQ291bnQgLWd0IDApIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkc3J2ID0gSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvblNlcnZlcgogICAgaWYgKChHZXQtUHJvcCAkcGxhbiAnc2VydmVyT2ZmJykgLWVxICR0cnVlIC1hbmQgKEdldC1Qcm9wICRzcnYgJ1JlcGxpY2F0aW9uRW5hYmxlZCcpIC1lcSAkdHJ1ZSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRhdXRoID0gW3N0cmluZ10oR2V0LVByb3AgJHBsYW4gJ2F1dGhlbnRpY2F0aW9uJykKICAgIGlmICgkYXV0aCAtbmUgJycgLWFuZCAoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkc3J2ICdBbGxvd2VkQXV0aGVudGljYXRpb25UeXBlJykpIC1uZSAkYXV0aCkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoKEdldC1Qcm9wICRwbGFuICdydWxlT2ZmJykgLWVxICR0cnVlIC1hbmQgJG51bGwgLW5lICRydWxlIC1hbmQgKFRlc3QtUnBSdWxlRW5hYmxlZCAkcnVsZSkpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV91bmNvbmZpZ3VyZS11bmNvbmZpZ3VyZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkcGxhbiA9IEdldC1ScFBhcmFtICRFICdwbGFuJwogICAgIyBBIGNvbXB1dGVyIHRoYXQgZG9lcyBub3QgcmVjZWl2ZSBpcyBsZWZ0IGFsb25lLgogICAgaWYgKChHZXQtUHJvcCAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvblNlcnZlcikgJ1JlcGxpY2F0aW9uRW5hYmxlZCcpIC1uZSAkdHJ1ZSkgeyByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0gfQogICAgQXNzZXJ0LVJwTm90aGluZ1JlY2VpdmVzCiAgICAkdGhlcmUgPSBAKEdldC1ScFN0aWxsVGhlcmUgJHBsYW4pCiAgICAjIFNvbWVib2R5IGVsc2UncyBzZXJ2ZXIgdGhhdCB0aGUgb3BlcmF0b3IgY2hvc2UgdG8gdHVybiBvZmYgKHBsYW4ubm90T3VycykgaGFzIHByaW1hcmllcyBvZiBpdHMgb3duOiB0aGV5IHN0YXksIGFuZCBkbyBub3Qgc3RvcCBpdC4KICAgIGlmICgoR2V0LVByb3AgJHBsYW4gJ3NlcnZlck9mZicpIC1lcSAkdHJ1ZSAtYW5kIChHZXQtUHJvcCAkcGxhbiAnbm90T3VycycpIC1uZSAkdHJ1ZSAtYW5kIChAKEdldC1ScEVudHJ5Um93cykuQ291bnQgLWd0ICR0aGVyZS5Db3VudCAtb3IgKEdldC1Qcm9wIChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uU2VydmVyKSAnUmVwbGljYXRpb25BbGxvd2VkRnJvbUFueVNlcnZlcicpIC1lcSAkdHJ1ZSkpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffc3RhdGUnICdUaGUgcmVwbGljYXRpb24gc2V0dGluZ3Mgb2YgdGhpcyBjb21wdXRlciBjaGFuZ2VkIHNpbmNlIHRoaXMgd2FzIGFza2VkLiBSb2xsIGJhY2ssIHRoZW4gdHJ5IGFnYWluLicKICAgIH0KICAgIGZvcmVhY2ggKCR4IGluICR0aGVyZSkgeyBIeXBlci1WXFJlbW92ZS1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1BbGxvd2VkUHJpbWFyeVNlcnZlciAkeC5wcmltYXJ5IC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAkYXV0aCA9IFtzdHJpbmddKEdldC1Qcm9wICRwbGFuICdhdXRoZW50aWNhdGlvbicpCiAgICBpZiAoJGF1dGggLW5lICcnKSB7IEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIgLUFsbG93ZWRBdXRoZW50aWNhdGlvblR5cGUgKENvbnZlcnRUby1ScEF1dGhlbnRpY2F0aW9uICRhdXRoKSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAkcnVsZSA9IEdldC1ScEZpcmV3YWxsUnVsZQogICAgaWYgKChHZXQtUHJvcCAkcGxhbiAncnVsZU9mZicpIC1lcSAkdHJ1ZSAtYW5kICRudWxsIC1uZSAkcnVsZSAtYW5kIChUZXN0LVJwUnVsZUVuYWJsZWQgJHJ1bGUpKSB7IERpc2FibGUtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICdWSVJULUhWUkhUVFBMLUluLVRDUC1Ob1Njb3BlJyAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICBpZiAoKEdldC1Qcm9wICRwbGFuICdzZXJ2ZXJPZmYnKSAtZXEgJHRydWUpIHsgSHlwZXItVlxTZXQtVk1SZXBsaWNhdGlvblNlcnZlciAtUmVwbGljYXRpb25FbmFibGVkICRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQojIFRoZSBzZXR0aW5ncyB0aGF0IHR1cm4gdGhlIHJlcGxpY2F0aW9uIHNlcnZlciBvbiBhZ2FpbiBhcyBwYXJhbXMuYmVmb3JlIHNheXMgaXQgd2FzLgpmdW5jdGlvbiBHZXQtUnBTZXJ2ZXJSZXN0b3JlKCRCZWZvcmUpIHsKICAgICRhdXRoID0gW3N0cmluZ10oR2V0LVByb3AgJEJlZm9yZSAnYXV0aGVudGljYXRpb24nKQogICAgJHNldCA9IEB7IFJlcGxpY2F0aW9uRW5hYmxlZCA9ICR0cnVlOyBBbGxvd2VkQXV0aGVudGljYXRpb25UeXBlID0gKENvbnZlcnRUby1ScEF1dGhlbnRpY2F0aW9uICRhdXRoKSB9CiAgICBpZiAoJGF1dGguQ29udGFpbnMoJ2tlcmJlcm9zJykpIHsgJHNldFsnS2VyYmVyb3NBdXRoZW50aWNhdGlvblBvcnQnXSA9IFtpbnRdKEdldC1Qcm9wICRCZWZvcmUgJ3BvcnQnKSB9CiAgICBpZiAoJGF1dGguQ29udGFpbnMoJ2NlcnRpZmljYXRlJykpIHsKICAgICAgICAkc2V0WydDZXJ0aWZpY2F0ZUF1dGhlbnRpY2F0aW9uUG9ydCddID0gW2ludF0oR2V0LVByb3AgJEJlZm9yZSAnY2VydGlmaWNhdGVQb3J0JykKICAgICAgICAkc2V0WydDZXJ0aWZpY2F0ZVRodW1icHJpbnQnXSA9IFtzdHJpbmddKEdldC1Qcm9wICRCZWZvcmUgJ2NlcnRpZmljYXRlVGh1bWJwcmludCcpCiAgICB9CiAgICByZXR1cm4gJHNldAp9CiMgUHV0cyBiYWNrIHdoYXQgdGhlIHN0ZXAgdG9vayBhd2F5OiB0aGUgc2VydmVyIGFzIHBhcmFtcy5iZWZvcmUgc2F5cywgdGhlbiB0aGUgcHJpbWFyaWVzLCB0aGVuIHRoZSBmaXJld2FsbCBydWxlLgpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb191bmNvbmZpZ3VyZSgkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRiID0gR2V0LVJwUGFyYW0gJEUgJ2JlZm9yZScKICAgICRwbGFuID0gR2V0LVJwUGFyYW0gJEUgJ3BsYW4nCiAgICBpZiAoKEdldC1Qcm9wICRiICdlbmFibGVkJykgLW5lICR0cnVlKSB7IHJldHVybiB9CiAgICBpZiAoKEdldC1Qcm9wICRwbGFuICdzZXJ2ZXJPZmYnKSAtZXEgJHRydWUgLW9yIFtzdHJpbmddKEdldC1Qcm9wICRwbGFuICdhdXRoZW50aWNhdGlvbicpIC1uZSAnJykgewogICAgICAgICRzZXQgPSBHZXQtUnBTZXJ2ZXJSZXN0b3JlICRiCiAgICAgICAgSHlwZXItVlxTZXQtVk1SZXBsaWNhdGlvblNlcnZlciBAc2V0IC1FcnJvckFjdGlvbiBTdG9wCiAgICB9CiAgICAkaGF2ZSA9IEAoQChHZXQtUnBFbnRyeVJvd3MpIHwgRm9yRWFjaC1PYmplY3QgeyAkXy5wcmltYXJ5IH0pCiAgICBmb3JlYWNoICgkeCBpbiBAKEdldC1ScFBsYW5uZWQgJHBsYW4pKSB7CiAgICAgICAgaWYgKCRoYXZlIC1ub3Rjb250YWlucyBbc3RyaW5nXSR4LnByaW1hcnkpIHsgSHlwZXItVlxOZXctVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtQWxsb3dlZFByaW1hcnlTZXJ2ZXIgKFtzdHJpbmddJHgucHJpbWFyeSkgLVJlcGxpY2FTdG9yYWdlTG9jYXRpb24gKFtzdHJpbmddJHguc3RvcmFnZSkgLVRydXN0R3JvdXAgKFtzdHJpbmddJHgudHJ1c3RHcm91cCkgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfQogICAgJHJ1bGUgPSBHZXQtUnBGaXJld2FsbFJ1bGUKICAgIGlmICgkbnVsbCAtbmUgJHJ1bGUgLWFuZCAoR2V0LVByb3AgJGIgJ2ZpcmV3YWxsRW5hYmxlZCcpIC1lcSAkdHJ1ZSAtYW5kIC1ub3QgKFRlc3QtUnBSdWxlRW5hYmxlZCAkcnVsZSkpIHsgRW5hYmxlLU5ldEZpcmV3YWxsUnVsZSAtTmFtZSAnVklSVC1IVlJIVFRQTC1Jbi1UQ1AtTm9TY29wZScgLUVycm9yQWN0aW9uIFN0b3AgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfdW5jb25maWd1cmUoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV91bmNvbmZpZ3VyZS51bmNvbmZpZ3VyZScgJ1RoZSBob3N0IG1heSBzdGlsbCBhY2NlcHQgcmVwbGljYXMgaW4gcGFydC4gUmVzdW1lIGZpbmlzaGVzIHN0b3BwaW5nIGl0OyBSb2xsIGJhY2sgcHV0cyBiYWNrIHdoYXQgd2FzIHRoZXJlIGJlZm9yZS4nKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfZW5hYmxlOiByZXBsaWNhX2VuYWJsZS4gU3RlcHMgZW5hYmxlIChyZXBsaWNhdGlvbiBvbiwgZmlyc3QgY29weSBub3Qgc3RhcnRlZCkgYW5kIHN0YXJ0X2luaXRpYWwgKHRoZSBmaXJzdCBjb3B5IGJlZ2luczsKIyBIeXBlci1WIGdvZXMgb24gd2l0aCBpdCBieSBpdHNlbGYsIGFuZCBpdCBzdXJ2aXZlcyBhIHJlc3RhcnQgb2YgZWl0aGVyIGhvc3QpLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZW5hYmxlLWVuYWJsZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1uZSAnZGlzYWJsZWQnKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZW5hYmxlLWVuYWJsZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90ICRpZAogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZW5hYmxlJyAkc25hcAogICAgIyBUaGUgVk0gaXMgd3JpdHRlbiBkb3duLCBhbmQgc2F2ZWQsIGJlZm9yZSB0aGUgZWZmZWN0IHRoYXQgbWFrZXMgdGhlIHJlcGxpY2F0aW9uOyBpdCBpcyBhIHJlZ2lzdGVyZWQgVk0sIG5ldmVyIGEgbGVmdG92ZXIgY2FuZGlkYXRlLgogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3ZtJyAkaWQgMCAkZmFsc2UgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJHNwZWMgPSBAewogICAgICAgIFJlcGxpY2FTZXJ2ZXJOYW1lID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3JlcGxpY2FTZXJ2ZXInKQogICAgICAgIFJlcGxpY2FTZXJ2ZXJQb3J0ID0gODAKICAgICAgICBBdXRoZW50aWNhdGlvblR5cGUgPSAnS2VyYmVyb3MnCiAgICAgICAgUmVwbGljYXRpb25GcmVxdWVuY3lTZWMgPSBbaW50XShHZXQtUnBQYXJhbSAkRSAnZnJlcXVlbmN5U2Vjb25kcycpCiAgICAgICAgQ29tcHJlc3Npb25FbmFibGVkID0gKChHZXQtUnBQYXJhbSAkRSAnY29tcHJlc3Npb24nKSAtZXEgJHRydWUpCiAgICB9CiAgICAkcG9pbnRzID0gW2ludF0oR2V0LVJwUGFyYW0gJEUgJ3JlY292ZXJ5UG9pbnRzJykKICAgIGlmICgkcG9pbnRzIC1ndCAwKSB7ICRzcGVjWydSZWNvdmVyeUhpc3RvcnknXSA9ICRwb2ludHMgfQogICAgSHlwZXItVlxFbmFibGUtVk1SZXBsaWNhdGlvbiAtVk0gJHNuYXAudm0gQHNwZWMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2VuYWJsZS1zdGFydF9pbml0aWFsKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoQCgnaW5pdGlhbF9yZXBsaWNhdGlvbl9pbl9wcm9ncmVzcycsICd3YWl0aW5nX2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywgJ3JlcGxpY2F0aW5nJykgLWNvbnRhaW5zICRzbmFwLnN0YXRlKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZW5hYmxlLXN0YXJ0X2luaXRpYWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1uZSAncHJpbWFyeScpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgJHNuYXAubW9kZSArICciLCBzdGF0ZSAiJyArICRzbmFwLnN0YXRlICsgJyIsIHdoaWNoIGRvZXMgbm90IGFsbG93IHRoaXMuJykgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAncmVhZHlfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nKSB7CiAgICAgICAgSHlwZXItVlxTdGFydC1WTUluaXRpYWxSZXBsaWNhdGlvbiAtVk0gJHNuYXAudm0gLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gZWxzZWlmIChAKCdpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywgJ3dhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnKSAtbm90Y29udGFpbnMgJHNuYXAuc3RhdGUpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffc3RhdGUnICgnVGhlIHJlcGxpY2F0aW9uIG9mIHRoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGluIG1vZGUgIicgKyAkc25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgJHNuYXAuc3RhdGUgKyAnIiwgd2hpY2ggZG9lcyBub3QgYWxsb3cgdGhpcy4nKQogICAgfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2sgaXMgInR1cm4gdGhlIHJlcGxpY2F0aW9uIG9mZiBhZ2FpbiI6IHRoZSByZXBsaWNhIHZpcnR1YWwgbWFjaGluZSBvbiB0aGUgb3RoZXIgaG9zdCBpcyBsZWZ0IGFzIGl0IGlzIChhIHJlZ2lzdGVyZWQgVk0pLgpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19lbmFibGUoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1uZSAnZGlzYWJsZWQnKSB7CiAgICAgICAgIyBQaXBlZCBieSB0aGUgcmVwbGljYXRpb24gb2JqZWN0OiBSZW1vdmUtVk1SZXBsaWNhdGlvbiAtVk0gPG9iamVjdD4gdGhyb3dzIGEgTnVsbFJlZmVyZW5jZSBWaXJ0dWFsaXphdGlvbkV4Y2VwdGlvbiBvbiBhIHJlYWwgaG9zdC4KICAgICAgICAkcmVwID0gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcCkKICAgICAgICBpZiAoJHJlcC5Db3VudCAtZ3QgMCkgeyAkcmVwIHwgSHlwZXItVlxSZW1vdmUtVk1SZXBsaWNhdGlvbiAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfZW5hYmxlKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc3RhcnRfaW5pdGlhbCcpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZW5hYmxlLnN0YXJ0X2luaXRpYWwnICdSZXBsaWNhdGlvbiBpcyBvbiBhbmQgdGhlIGZpcnN0IGNvcHkgaXMgYmVpbmcgc3RhcnRlZC4gSHlwZXItViBkb2VzIHRoZSBjb3B5IGl0c2VsZi4gUmVzdW1lIHN0YXJ0cyBpdCBpZiBpdCBkaWQgbm90IHN0YXJ0OyBSb2xsIGJhY2sgdHVybnMgdGhlIHJlcGxpY2F0aW9uIG9mZi4nKQogICAgfQogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2VuYWJsZS5lbmFibGUnICdOb3RoaW5nIGlzIGNvcGllZCB5ZXQuIFJlc3VtZSB0dXJucyByZXBsaWNhdGlvbiBvbjsgUm9sbCBiYWNrIGxlYXZlcyB0aGUgdmlydHVhbCBtYWNoaW5lIGFzIGl0IHdhcy4nKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZDogdGhlIHByaW1hcnkncyBoYWxmIG9mIGEgcGxhbm5lZCBmYWlsb3Zlci4gbW9kZSBwcmVwYXJlOiBxdWllc2NlICh0aGUgZ3Vlc3QgaXMgc2h1dCBkb3duKSwgc2VuZF9kZWx0YQojICh0aGUgbGFzdCBjaGFuZ2VzIGdvIHRvIHRoZSByZXBsaWNhOyB0aGUgVk0gaXMgdGhlbiAicHJlcGFyZWQgZm9yIGZhaWxvdmVyIikuIG1vZGUgY2FuY2VsOiBjYW5jZWwgKHRoZSBwcmVwYXJhdGlvbiBpcyBjYW5jZWxsZWQgYW5kCiMgcmVwbGljYXRpb24gZ29lcyBvbiksIHN0YXJ0ICh0aGUgVk0gaXMgc3RhcnRlZCBhZ2FpbiB3aGVuIGFza2VkKS4gVGhlIHJlcGxpY2EgaXMgc3dpdGNoZWQgb3ZlciBieSByZXBsaWNhX3JldmVyc2UsIG9uIHRoZSBvdGhlciBob3N0LAojIGFuZCBvbmx5IGFmdGVyIHRoaXMgb3BlcmF0aW9uIGhhcyBzdWNjZWVkZWQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXF1aWVzY2UoJEUsICRTdGVwLCAkWCkgewogICAgaWYgKChHZXQtUnBWbVJ1biAoR2V0LVJwVm1JZCAkRSkpIC1lcSAnb2ZmJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgICMgQSBndWVzdCB0aGF0IGRvZXMgbm90IHNodXQgZG93biBpbiBhIHF1YXJ0ZXIgb2YgYW4gaG91ciBpcyBub3QgdHVybmVkIG9mZjogdGhlIG9wZXJhdGlvbiBpcyBpbnRlcnJ1cHRlZCBhbmQgYSBwZXJzb24gZGVjaWRlcy4KICAgIGlmICgoR2V0LVJwTWludXRlc1NpbmNlIChHZXQtUHJvcCAkU3RlcCAnc3RhcnRpbmdBdCcpKSAtZ3QgMTUpIHsgcmV0dXJuICdmYWlsZWQnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtcXVpZXNjZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90ICRpZAogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJHNuYXAudm0uU3RhdGUpIC1lcSAnb2ZmJykgeyByZXR1cm4gQHsgc2tpcCA9ICR0cnVlIH0gfQogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZmFpbG92ZXJfcHJlcGFyZScgJHNuYXAKICAgIFN0YXJ0LVJwR3Vlc3RTaHV0ZG93biAkaWQKICAgIHJldHVybiBAeyBqb2JJZCA9ICcnOyBkb25lID0gJGZhbHNlIH0KfQpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19xdWllc2NlKCRFLCAkU3RlcCwgJElkcykgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgaWYgKChHZXQtUnBQYXJhbSAkRSAnd2FzUnVubmluZycpIC1lcSAkdHJ1ZSAtYW5kIChHZXQtUnBWbVJ1biAkaWQpIC1lcSAnb2ZmJykgeyBTdGFydC1ScFZtICRpZCB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1zZW5kX2RlbHRhKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoJHNuYXAubW9kZSAtZXEgJ3ByaW1hcnknIC1hbmQgJHNuYXAuc3RhdGUgLWVxICdwcmVwYXJlZF9mb3JfZmFpbG92ZXInKSB7IHJldHVybiAnZG9uZScgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAnZXJyb3InKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXNlbmRfZGVsdGEoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRzbmFwLnZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgbXVzdCBiZSBvZmYgYmVmb3JlIHRoZSBsYXN0IGNoYW5nZXMgYXJlIHNlbnQuJyB9CiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9wcmVwYXJlJyAkc25hcAogICAgcmV0dXJuIEB7IHdvcmsgPSAkdHJ1ZSB9Cn0KIyBSdW5zIGluIGEgd29yayB0YXNrIG9mIHRoZSBydW5uZXI6IHRoZSBjYWxsIHJldHVybnMgd2hlbiB0aGUgbGFzdCBjaGFuZ2VzIGhhdmUgcmVhY2hlZCB0aGUgcmVwbGljYS4KZnVuY3Rpb24gV29yay1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtc2VuZF9kZWx0YSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykgeyByZXR1cm4gQHsgcHJlcGFyZWQgPSAkdHJ1ZSB9IH0KICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX3ByZXBhcmUnICRzbmFwCiAgICBIeXBlci1WXFN0YXJ0LVZNRmFpbG92ZXIgLVZNICRzbmFwLnZtIC1QcmVwYXJlIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IHByZXBhcmVkID0gJHRydWUgfQp9CiMgVGhlIGxhc3Qgc3RlcCBvZiB0aGUgcHJlcGFyYXRpb246IHRoZSB2aXJ0dWFsIG1hY2hpbmUgKHByZXBhcmVkLCBvZmYsIHN0aWxsIHRoaXMgaG9zdCdzKSBpcyB0b2xkIHRoYXQgdGhlIG5ldyBwcmltYXJ5IG1heSByZXBsaWNhdGUgdG8gaXQsIHdoaWNoIGlzCiMgd2hhdCBsZXRzIHRoZSByZXZlcnNhbCBvbiB0aGUgb3RoZXIgaG9zdCByZWFjaCB0aGlzIG9uZSAoSHlwZXItVjogImRvZXMgbm90IGhhdmUgdGhlIEFsbG93ZWRQcmltYXJ5U2VydmVyIHByb3BlcnR5IHNldCIgb3RoZXJ3aXNlKS4gSXQgcnVucyB3aGlsZQojIHRoZSBmYWlsb3ZlciBpcyBvbmx5IFBSRVBBUkVELCBzbyBhIGZhaWx1cmUgbGVhdmVzIHRoaXMgaG9zdCB0aGUgcHJpbWFyeTogUm9sbCBiYWNrIGNhbmNlbHMgdGhlIHByZXBhcmF0aW9uIGFuZCBub3RoaW5nIGhhcyBiZWVuIHN3aXRjaGVkIG92ZXIuCiMgTm8gcm9sbGJhY2sgb2YgaXRzIG93bjogdGhlIGFsbG93ZWQgcHJpbWFyeSBvbiB0aGUgdmlydHVhbCBtYWNoaW5lIGlzIGhhcm1sZXNzIHdoaWxlIGl0IHJlcGxpY2F0ZXMgdGhlIG90aGVyIHdheS4KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1hdXRob3JpemVfcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKC1ub3QgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkd2FudCA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdyZXZlcnNlUHJpbWFyeScpCiAgICAkaGF2ZSA9IFtzdHJpbmddKEdldC1Qcm9wIChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcCB8IFNlbGVjdC1PYmplY3QgLUZpcnN0IDEpICdBbGxvd2VkUHJpbWFyeVNlcnZlcicpCiAgICBpZiAoJHdhbnQgLW5lICcnIC1hbmQgJGhhdmUgLW5lICcnIC1hbmQgJGhhdmUuU3BsaXQoJy4nKVswXS5FcXVhbHMoJHdhbnQuU3BsaXQoJy4nKVswXSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLWF1dGhvcml6ZV9yZXZlcnNlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICAjIE9ubHkgYSBwcmVwYXJlZCBmYWlsb3ZlciBvZiBhIHByaW1hcnk6IGFueXRoaW5nIGVsc2UgaXMgbm90IHRoZSBzdGF0ZSB0aGlzIHN0ZXAgd2FzIG1hZGUgZm9yLgogICAgaWYgKC1ub3QgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffc3RhdGUnICgnVGhlIHJlcGxpY2F0aW9uIG9mIHRoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGluIG1vZGUgIicgKyBbc3RyaW5nXSRzbmFwLm1vZGUgKyAnIiwgc3RhdGUgIicgKyBbc3RyaW5nXSRzbmFwLnN0YXRlICsgJyIsIHdoaWNoIGRvZXMgbm90IGFsbG93IHRoaXMuJykKICAgIH0KICAgICRuYW1lZCA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdyZXZlcnNlUHJpbWFyeScpCiAgICAkbm93ID0gW3N0cmluZ10oR2V0LVByb3AgKEh5cGVyLVZcR2V0LVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1FcnJvckFjdGlvbiBTdG9wIHwgU2VsZWN0LU9iamVjdCAtRmlyc3QgMSkgJ1JlcGxpY2FTZXJ2ZXJOYW1lJykKICAgICMgVGhlIG90aGVyIGhvc3QgaXMgdGhlIG9uZSB0aGUgcHJlcGFyYXRpb24gbmFtZWQ7IGEgcmVwbGljYXRpb24gdGhhdCBwb2ludHMgZWxzZXdoZXJlIG5vdyBpcyBub3QgYXV0aG9yaXplZCBmb3IuCiAgICBpZiAoJG5hbWVkIC1lcSAnJyAtb3IgLW5vdCAkbm93LlNwbGl0KCcuJylbMF0uRXF1YWxzKCRuYW1lZC5TcGxpdCgnLicpWzBdLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeScgJ1RoZSByZXBsaWNhIHNlcnZlciBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgdGhlIG9uZSB0aGUgcHJlcGFyYXRpb24gbmFtZWQsIHNvIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbiBpcyBub3QgYXV0aG9yaXplZC4gUm9sbCBiYWNrIGFuZCBwcmVwYXJlIGFnYWluLicKICAgIH0KICAgICRlbnRyeSA9IEFzc2VydC1ScFJldmVyc2VSZWFkeSAkbmFtZWQKICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1BbGxvd2VkUHJpbWFyeVNlcnZlciAoW3N0cmluZ10oR2V0LVByb3AgJGVudHJ5ICdBbGxvd2VkUHJpbWFyeVNlcnZlcicpKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2sgYmVmb3JlIHRoZSBzd2l0Y2gtb3ZlcjogdGhlIHByZXBhcmF0aW9uIGlzIGNhbmNlbGxlZCBhbmQgcmVwbGljYXRpb24gZ29lcyBvbi4gKEFuIG9wZXJhdGlvbiB0aGF0IGhhcyBzdWNjZWVkZWQgY2Fubm90IGJlIHJvbGxlZAojIGJhY2s7IG1vZGUgY2FuY2VsIGlzIHRoZSB3YXkgb3V0IG9mIGl0LCBhbmQgdGhlIHNlcnZlciByZWZ1c2VzIGl0IG9uY2UgcmVwbGljYV9yZXZlcnNlIGhhcyBzdGFydGVkIG9uIHRoZSBvdGhlciBob3N0LikKZnVuY3Rpb24gVW5kby1yZXBsaWNhX3VuZG9fcHJlcGFyZSgkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgIFN0b3AtUnBXb3JrICRFICRTdGVwCiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90ICRpZAogICAgIyBGNDogbmV2ZXIgZGlzbWlzcyAob3IgYWN0IG9uKSBhIHN0YXRlIHRoYXQgaXMgc3RpbGwgY2hhbmdpbmcgLS0gYSB0cmFuc2l0aW9uYWwgc3RhdGUgaGVyZSBjb3VsZCBzdGlsbCBzZXR0bGUgaW50byBwcmVwYXJlZF9mb3JfZmFpbG92ZXIsCiAgICAjIGFuZCBhIG5vLW9wIHJvbGxiYWNrIHdvdWxkIGxlYXZlIHRoZSBwcmltYXJ5IHByZXBhcmVkIHdoaWxlIHRoZSByZWNvcmQgc2FpZCByb2xsZWQgYmFjay4KICAgIEFzc2VydC1ScFNldHRsZWQgJHNuYXAKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicpIHsgSHlwZXItVlxTdG9wLVZNRmFpbG92ZXIgLVZNICRzbmFwLnZtIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcDsgcmV0dXJuIH0KICAgICMgQW55IG90aGVyIHNldHRsZWQgc3RhdGUgKHRoZSBwcmVwYXJhdGlvbiBkaWQgbm90IHRha2UsIG9yIHdhcyBhbHJlYWR5IGNhbmNlbGxlZCk6IG5vdGhpbmcgdG8gdW5kby4KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLWNhbmNlbCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncmVwbGljYXRpbmcnKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1jYW5jZWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX2NhbmNlbCcgJHNuYXAKICAgIEh5cGVyLVZcU3RvcC1WTUZhaWxvdmVyIC1WTSAkc25hcC52bSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtc3RhcnQoJEUsICRTdGVwLCAkWCkgewogICAgaWYgKChHZXQtUnBWbVJ1biAoR2V0LVJwVm1JZCAkRSkpIC1lcSAncnVubmluZycpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXN0YXJ0KCRFLCAkU3RlcCwgJFgpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgIGlmICgoR2V0LVJwUGFyYW0gJEUgJ3N0YXJ0QWZ0ZXInKSAtbmUgJHRydWUgLW9yIChHZXQtUnBWbVJ1biAkaWQpIC1uZSAnb2ZmJykgeyByZXR1cm4gQHsgc2tpcCA9ICR0cnVlIH0gfQogICAgU3RhcnQtUnBWbSAkaWQKICAgIHJldHVybiBAeyBqb2JJZCA9ICcnOyBkb25lID0gJGZhbHNlIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgIGlmICgkbnVsbCAtbmUgJFN0ZXAgLWFuZCBbc3RyaW5nXSRTdGVwLm5hbWUgLWVxICdzZW5kX2RlbHRhJykgewogICAgICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLnNlbmRfZGVsdGEnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG9mZiBhbmQgaXRzIHJlcGxpY2EgaXMgbmVhcmx5IHVwIHRvIGRhdGUuIE5vdGhpbmcgaGFzIGJlZW4gc3dpdGNoZWQgb3ZlcjogdGhlIHZpcnR1YWwgbWFjaGluZSBpcyBzdGlsbCB0aGlzIGhvc3QnJ3MuIFJlc3VtZSBzZW5kcyB0aGUgbGFzdCBjaGFuZ2VzOyBSb2xsIGJhY2sgY2FuY2VscyB0aGUgcHJlcGFyYXRpb24gYW5kIHN0YXJ0cyB0aGUgbWFjaGluZSBhZ2Fpbi4nKQogICAgfQogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ2F1dGhvcml6ZV9yZXZlcnNlJykgewogICAgICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLmF1dGhvcml6ZV9yZXZlcnNlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBvZmYgYW5kIHByZXBhcmVkLCBhbmQgaXRzIGxhc3QgY2hhbmdlcyBhcmUgb24gdGhlIHJlcGxpY2EuIE5vdGhpbmcgaGFzIGJlZW4gc3dpdGNoZWQgb3ZlcjogdGhlIHZpcnR1YWwgbWFjaGluZSBpcyBzdGlsbCB0aGlzIGhvc3QnJ3MuIFJlc3VtZSBsZXRzIHRoZSBvdGhlciBob3N0IHJlcGxpY2F0ZSBiYWNrIHRvIGl0OyBSb2xsIGJhY2sgY2FuY2VscyB0aGUgcHJlcGFyYXRpb24gYW5kIHN0YXJ0cyB0aGUgbWFjaGluZSBhZ2Fpbi4nKQogICAgfQogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIEAoJ2NhbmNlbCcsICdzdGFydCcpIC1jb250YWlucyBbc3RyaW5nXSRTdGVwLm5hbWUpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC5jYW5jZWwnICdUaGUgZmFpbG92ZXIgaXMgYmVpbmcgY2FuY2VsbGVkIGFuZCBub3RoaW5nIGhhcyBiZWVuIHN3aXRjaGVkIG92ZXIuIFJlc3VtZSBjYXJyaWVzIG9uIGNhbmNlbGxpbmcuJykKICAgIH0KICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLnF1aWVzY2UnICdUaGUgZ3Vlc3QgaXMgYmVpbmcgYXNrZWQgdG8gc2h1dCBkb3duLiBOb3RoaW5nIGhhcyBiZWVuIHNlbnQgb3Igc3dpdGNoZWQgb3Zlci4gUmVzdW1lIGFza3MgYWdhaW47IFJvbGwgYmFjayBzdGFydHMgdGhlIG1hY2hpbmUgYWdhaW4gaWYgaXQgaGFkIGJlZW4gcnVubmluZy4nKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfcmV2ZXJzZTogdGhlIHJlcGxpY2EncyBoYWxmIG9mIGEgcGxhbm5lZCBmYWlsb3Zlciwgb3Igb25seSB0aGUgcmV2ZXJzYWwgb2YgYSByZXBsaWNhdGlvbiB0aGF0IGhhcyBmYWlsZWQgb3ZlciBhbHJlYWR5LgojIFN0ZXBzIGZhaWxfb3ZlciAodGhlIHJlcGxpY2EgYmVjb21lcyB0aGUgdmlydHVhbCBtYWNoaW5lOyBza2lwcGVkIHdoZW4gc3dpdGNoT3ZlciBpcyBmYWxzZSksIHJldmVyc2UgKHRoZSBvbGQgcHJpbWFyeSBiZWNvbWVzIHRoZQojIHJlcGxpY2EpLCBzdGFydCAodGhlIHZpcnR1YWwgbWFjaGluZSBpcyBzdGFydGVkIHdoZW4gYXNrZWQpLiBCZWZvcmUgZmFpbF9vdmVyLCBSb2xsIGJhY2sgY2FuY2VsczsgYWZ0ZXIgcmV2ZXJzZSwgbm90aGluZyBjYW4gYmUgdW5kb25lIGhlcmUuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9yZXZlcnNlLWZhaWxfb3ZlcigkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKEAoJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicsICdmYWlsZWRfb3ZlcicpIC1jb250YWlucyAkc25hcC5zdGF0ZSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScpIHsgcmV0dXJuICdkb25lJyB9CiAgICBpZiAoJHNuYXAuc3RhdGUgLWVxICdlcnJvcicpIHsgcmV0dXJuICdmYWlsZWQnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX3JldmVyc2UtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmICgoR2V0LVJwUGFyYW0gJEUgJ3N3aXRjaE92ZXInKSAtbmUgJHRydWUpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9zd2l0Y2gnICRzbmFwCiAgICByZXR1cm4gQHsgd29yayA9ICR0cnVlIH0KfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2sgb2YgdGhlIHJ1bm5lci4gSXQgbmV2ZXIgc3RhcnRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW5kIG5ldmVyIHJlbW92ZXMgdGhlIHJlcGxpY2F0aW9uLgpmdW5jdGlvbiBXb3JrLXJlcGxpY2FfcmV2ZXJzZS1mYWlsX292ZXIoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmIChAKCdmYWlsZWRfb3Zlcl93YWl0aW5nX2NvbXBsZXRpb24nLCAnZmFpbGVkX292ZXInKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuIEB7IGZhaWxlZE92ZXIgPSAkdHJ1ZSB9IH0KICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX3N3aXRjaCcgJHNuYXAKICAgICMgSW4gYSBwbGFubmVkIGZhaWxvdmVyIHRoZSBwcmltYXJ5IGlzIG9mZiBhbmQgcHJlcGFyZWQsIHNvIGEgcmVwbGljYXRpb24gYWZ0ZXIgdGhpcyBzdGVwIGJlZ2FuIG1lYW5zIGl0cyBwcmVwYXJhdGlvbiB3YXMgY2FuY2VsbGVkIG91dHNpZGUKICAgICMgRWFzeVJNTTogZmFpbGluZyBvdmVyIHdvdWxkIHJhaXNlIGFuIG91dC1vZi1kYXRlIGNvcHkgYmVzaWRlIGl0LgogICAgQXNzZXJ0LVJwTm9MYXRlUmVwbGljYXRpb24gJHNuYXAudm0gJFN0ZXAKICAgIEh5cGVyLVZcU3RhcnQtVk1GYWlsb3ZlciAtVk0gJHNuYXAudm0gLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gQHsgZmFpbGVkT3ZlciA9ICR0cnVlIH0KfQpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19mYWlsb3ZlcigkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgICMgVGhlIHdvcmsgdGFzayB0aGF0IHJ1bnMgU3RhcnQtVk1GYWlsb3ZlciBpcyBzdG9wcGVkIGZpcnN0LCBhbmQgdGhlIHN0YXRlIGlzIHJlYWQgYWZ0ZXIgaXQgaGFzIHNldHRsZWQ6IGEgcm9sbGJhY2sgbmV2ZXIgbGVhdmVzIGEgbGF0ZQogICAgIyBmYWlsb3ZlciB0byBmaW5pc2ggYmVoaW5kIGl0ICh0aGF0IHdvdWxkIHJhaXNlIGEgY29weSBoZXJlIHdoaWxlIHRoZSBwcmltYXJ5IGlzIGNhbmNlbGxlZCkuCiAgICBTdG9wLVJwV29yayAkRSAkU3RlcAogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAkaWQKICAgICMgRjQ6IHJlZnVzZSBvbiBhbnkgc3RhdGUgdGhhdCBpcyBzdGlsbCBjaGFuZ2luZywgcmF0aGVyIHRoYW4gcmVhZGluZyBhIHRyYW5zaXRpb25hbCBzdGF0ZSAoZS5nLiByZWNvdmVyeV9pbl9wcm9ncmVzcykgYXMgIm5vdGhpbmcgaGFwcGVuZWQiCiAgICAjIGFuZCBkb2luZyBhIG5vLW9wIHJvbGxiYWNrIHdoaWxlIEh5cGVyLVYgZ29lcyBvbiB0byBmaW5pc2ggdGhlIGZhaWxvdmVyIGJlaGluZCBpdCAoc3BsaXQgYnJhaW4pLiBUaGUgc3RlcCBzdGF5cyBpbnRlcnJ1cHRlZCBhbmQgaXMgcmV0cmllZC4KICAgIEFzc2VydC1ScFNldHRsZWQgJHNuYXAKICAgICMgQSBmYWlsb3ZlciB0aGF0IGhhcyBiZWVuIGNvbXBsZXRlZCBjYW5ub3QgYmUgdGFrZW4gYmFjayBoZXJlOiB0aGlzIGhvc3QgaG9sZHMgdGhlIHZpcnR1YWwgbWFjaGluZSwgYW5kIHRoZSB3YXkgb24gaXMgdG8gcmV2ZXJzZS4KICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLW9yICRzbmFwLnN0YXRlIC1lcSAnZmFpbGVkX292ZXInKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX2Nhbm5vdF91bmRvJyAnVGhlIGZhaWxvdmVyIGhhcyBiZWVuIGNvbXBsZXRlZCBvbiB0aGlzIGhvc3QsIHNvIGl0IGNhbm5vdCBiZSB1bmRvbmUgZnJvbSBoZXJlLiBSZXN1bWUgdGhlIG9wZXJhdGlvbiB0byByZXZlcnNlIHRoZSByZXBsaWNhdGlvbiwgb3IgcnVuIGEgcGxhbm5lZCBmYWlsb3ZlciBiYWNrIGZyb20gdGhlIG90aGVyIGhvc3QuJwogICAgfQogICAgIyBBIGhhbGYgZmFpbG92ZXIgdGhhdCBpcyBvbmx5IHdhaXRpbmcgZm9yIGNvbXBsZXRpb24gaXMgY2FuY2VsbGVkLCBzbyB0aGlzIGhvc3QgaXMgYSByZXBsaWNhIGFnYWluLgogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdyZXBsaWNhJyAtYW5kICRzbmFwLnN0YXRlIC1lcSAnZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJykgeyBIeXBlci1WXFN0b3AtVk1GYWlsb3ZlciAtVk0gJHNuYXAudm0gLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wOyByZXR1cm4gfQogICAgIyBBbnkgb3RoZXIgc2V0dGxlZCByZXBsaWNhIHN0YXRlIChyZXBsaWNhdGluZywgc3VzcGVuZGVkLCAuLi4pOiB0aGUgZmFpbG92ZXIgZGlkIG5vdCB0YWtlIGVmZmVjdCwgc28gdGhlcmUgaXMgbm90aGluZyB0byB1bmRvLgp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX3JldmVyc2UtcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX3JldmVyc2UtcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgQXNzZXJ0LVJwQWxsb3dlZCAncmV2ZXJzZScgJHNuYXAKICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1SZXZlcnNlIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBBIHJldmVyc2VkIHJlcGxpY2F0aW9uIGlzIG5vdCB1bmRvbmUgYnkgdGhpcyBvcGVyYXRpb246IHRoZSB3YXkgYmFjayBpcyBhIHBsYW5uZWQgZmFpbG92ZXIgZnJvbSB0aGUgb3RoZXIgaG9zdC4KIyBXaGlsZSB0aGUgVk0ncyBtb2RlIGlzIHN0aWxsICJyZXBsaWNhIiB0aGUgcmV2ZXJzYWwgZGlkIG5vdCBoYXBwZW4sIHNvIHRoZXJlIGlzIG5vdGhpbmcgdG8gdW5kbyBhbmQgdGhlIHJvbGxiYWNrIGdvZXMgb24gdG8gdGhlIGZhaWxvdmVyIChCMToKIyBhIHJlZnVzYWwgaGVyZSB3b3VsZCBzdHJhbmQgdGhlIHByaW1hcnkgb2ZmIGFuZCBwcmVwYXJlZCwgd2l0aCB0aGUgcmVwbGljYSBob3N0IGZhaWxlZCBvdmVyIGFuZCBubyB3YXkgYmFjaykuCmZ1bmN0aW9uIFVuZG8tcmVwbGljYV91bmRvX3JldmVyc2UoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgIyBGNDogYSByZXZlcnNhbCBpbiBwcm9ncmVzcyAoYSBzdGF0ZSBzdGlsbCBjaGFuZ2luZykgbXVzdCBub3QgYmUgcmVhZCBhcyAibm90IHJldmVyc2VkIHlldCIgYW5kIHNraXBwZWQ7IGl0IHN0YXlzIGludGVycnVwdGVkIGFuZCBpcyByZXRyaWVkLgogICAgQXNzZXJ0LVJwU2V0dGxlZCAkc25hcAogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdyZXBsaWNhJykgeyByZXR1cm4gfQogICAgU3RvcC1XaXRoICdyZXBsaWNhX2Nhbm5vdF91bmRvJyAnVGhlIHJlcGxpY2F0aW9uIGhhcyBiZWVuIHJldmVyc2VkLiBJdCBjYW5ub3QgYmUgdW5kb25lIGZyb20gaGVyZTogcnVuIGEgcGxhbm5lZCBmYWlsb3ZlciBmcm9tIHRoZSBvdGhlciBob3N0IHRvIGdvIGJhY2suJwp9CiMgQWZ0ZXIgYW4gdW5wbGFubmVkIGZhaWxvdmVyIHRoZSBvbGQgcHJpbWFyeSdzIGNvcHkgd2FzIHJlbW92ZWQsIHNvIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbiB3YWl0cyBmb3IgYSBmaXJzdCBjb3B5IChTOTogUmVhZHlGb3JJbml0aWFsUmVwbGljYXRpb24pOwojIGFmdGVyIGEgcGxhbm5lZCBvbmUgdGhlIG9sZCBwcmltYXJ5IGhhcyB0aGUgY29weSBhbmQgdGhlIHJlcGxpY2F0aW9uIHNpbXBseSBnb2VzIG9uLiBUaGUgc3RlcCBzdGFydHMgdGhlIGZpcnN0IGNvcHkgb25seSB3aGVuIEh5cGVyLVYgd2FpdHMgZm9yIGl0LgpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9yZXZlcnNlLXN0YXJ0X2luaXRpYWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCBAKCdpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywgJ3dhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9yZXZlcnNlLXN0YXJ0X2luaXRpYWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCBAKCdpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywgJ3dhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgIGlmICgkc25hcC5tb2RlIC1uZSAncHJpbWFyeScgLW9yICRzbmFwLnN0YXRlIC1uZSAncmVhZHlfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgW3N0cmluZ10kc25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgW3N0cmluZ10kc25hcC5zdGF0ZSArICciLCB3aGljaCBkb2VzIG5vdCBhbGxvdyB0aGlzLicpCiAgICB9CiAgICBIeXBlci1WXFN0YXJ0LVZNSW5pdGlhbFJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfcmV2ZXJzZS1zdGFydCgkRSwgJFN0ZXAsICRYKSB7CiAgICBpZiAoKEdldC1ScFZtUnVuIChHZXQtUnBWbUlkICRFKSkgLWVxICdydW5uaW5nJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX3JldmVyc2Utc3RhcnQoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgaWYgKChHZXQtUnBQYXJhbSAkRSAnc3RhcnRWbScpIC1uZSAkdHJ1ZSAtb3IgKEdldC1ScFZtUnVuICRpZCkgLW5lICdvZmYnKSB7IHJldHVybiBAeyBza2lwID0gJHRydWUgfSB9CiAgICBTdGFydC1ScFZtICRpZAogICAgcmV0dXJuIEB7IGpvYklkID0gJyc7IGRvbmUgPSAkZmFsc2UgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfcmV2ZXJzZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ2ZhaWxfb3ZlcicpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfcmV2ZXJzZS5mYWlsX292ZXInICdUaGUgcmVwbGljYSBpcyBiZWluZyBtYWRlIHRoZSB2aXJ0dWFsIG1hY2hpbmUuIFRoZSBwcmltYXJ5IGhhcyBub3QgYmVlbiBjaGFuZ2VkIGFuZCBpcyBzdGlsbCBwcmVwYXJlZC4gUmVzdW1lIGdvZXMgb247IFJvbGwgYmFjayBjYW5jZWxzIHRoZSBmYWlsb3Zlci4nKQogICAgfQogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ3JldmVyc2UnKSB7CiAgICAgICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX3JldmVyc2UucmV2ZXJzZScgJ1RoaXMgaG9zdCBob2xkcyB0aGUgdmlydHVhbCBtYWNoaW5lIG5vdy4gUmVzdW1lIHJldmVyc2VzIHRoZSByZXBsaWNhdGlvbjsgaXQgY2Fubm90IGJlIHJvbGxlZCBiYWNrLicpCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc3RhcnRfaW5pdGlhbCcpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfcmV2ZXJzZS5zdGFydF9pbml0aWFsJyAnVGhpcyBob3N0IGhvbGRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW5kIHRoZSByZXBsaWNhdGlvbiBpcyByZXZlcnNlZC4gUmVzdW1lIHN0YXJ0cyB0aGUgZmlyc3QgY29weSB0byB0aGUgb2xkIHByaW1hcnk7IGl0IGNhbm5vdCBiZSByb2xsZWQgYmFjay4nKQogICAgfQogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX3JldmVyc2Uuc3RhcnQnICdUaGUgZmFpbG92ZXIgYW5kIHRoZSByZXZlcnNhbCBhcmUgZG9uZS4gUmVzdW1lIHN0YXJ0cyB0aGUgdmlydHVhbCBtYWNoaW5lIGlmIGl0IGRpZCBub3Qgc3RhcnQuJykKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZDogdGhlIHJlcGxpY2EgcmFpc2VkIHdoaWxlIGl0cyBwcmltYXJ5IGlzIGRvd24gKEFEUi0wMTE1IHNlY3Rpb24gNi4yLCBXMy03YikuIFN0ZXBzIGZhaWxfb3ZlciAoU3RhcnQtVk1GYWlsb3ZlciwKIyB0byB0aGUgcmVjb3ZlcnkgcG9pbnQgY2hvc2VuIG9yIHRoZSBsYXRlc3QpIGFuZCBzdGFydCAod2hlbiBhc2tlZCkuIFRoZSBzZXJ2ZXIgbGV0IGl0IHN0YXJ0IG9ubHkgb24gaXRzIHRocmVlIGdhdGVzIGFuZCB0aGUgdHlwZWQgYWNrbm93bGVkZ2VtZW50OwojIGhlcmUgdGhlIHRhYmxlLCB0aGUgcmVwbGljYSdzIG93biBwcmltYXJ5IGFuZCBhIGxhdGUgcmVwbGljYXRpb24gYXJlIGNoZWNrZWQgYWdhaW4uIFJvbGwgYmFjayBpcyB3YXZlIDIncyB1bmRvIG9mIGEgZmFpbG92ZXI6IEh5cGVyLVYgdHVybnMgdGhlCiMgdmlydHVhbCBtYWNoaW5lIG9mZiBhbmQgZGlzY2FyZHMgd2hhdCBpdCB3cm90ZS4gQ29tcGxldGluZyBpdCBpcyBhIHNlcGFyYXRlIGFjdGlvbiAocmVwbGljYV9mYWlsb3Zlcl9jb21wbGV0ZSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl91bnBsYW5uZWQtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoQCgnZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywgJ2ZhaWxlZF9vdmVyJykgLWNvbnRhaW5zICRzbmFwLnN0YXRlKSB7IHJldHVybiAnZG9uZScgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAnZXJyb3InKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl91bnBsYW5uZWQtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl91bnBsYW5uZWQnICRzbmFwCiAgICByZXR1cm4gQHsgd29yayA9ICR0cnVlIH0KfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2sgb2YgdGhlIHJ1bm5lci4gSXQgbmV2ZXIgc3RhcnRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW5kIG5ldmVyIHJlbW92ZXMgdGhlIHJlcGxpY2F0aW9uLgpmdW5jdGlvbiBXb3JrLXJlcGxpY2FfZmFpbG92ZXJfdW5wbGFubmVkLWZhaWxfb3ZlcigkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKEAoJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicsICdmYWlsZWRfb3ZlcicpIC1jb250YWlucyAkc25hcC5zdGF0ZSkgeyByZXR1cm4gQHsgZmFpbGVkT3ZlciA9ICR0cnVlIH0gfQogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZmFpbG92ZXJfdW5wbGFubmVkJyAkc25hcAogICAgQXNzZXJ0LVJwUHJpbWFyeUlzICRzbmFwLnZtIChbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncHJpbWFyeVNlcnZlcicpKQogICAgIyBUaGUgcHJpbWFyeSB3YXMgZm91bmQgZG93bjsgYSByZXBsaWNhdGlvbiBhZnRlciB0aGlzIHN0ZXAgYmVnYW4gc2F5cyBpdCBpcyBub3QuCiAgICBBc3NlcnQtUnBOb0xhdGVSZXBsaWNhdGlvbiAkc25hcC52bSAkU3RlcAogICAgJHBvaW50ID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3JlY292ZXJ5UG9pbnRJZCcpCiAgICBpZiAoJHBvaW50IC1uZSAnJykgewogICAgICAgICRzID0gR2V0LVJwUmVjb3ZlcnlQb2ludCAkc25hcC52bSAkcG9pbnQKICAgICAgICBIeXBlci1WXFN0YXJ0LVZNRmFpbG92ZXIgLVZNUmVjb3ZlcnlTbmFwc2hvdCAkcyAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gZWxzZSB7CiAgICAgICAgSHlwZXItVlxTdGFydC1WTUZhaWxvdmVyIC1WTSAkc25hcC52bSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0KICAgIHJldHVybiBAeyBmYWlsZWRPdmVyID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZC1zdGFydCgkRSwgJFN0ZXAsICRYKSB7CiAgICBpZiAoKEdldC1ScFZtUnVuIChHZXQtUnBWbUlkICRFKSkgLWVxICdydW5uaW5nJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgICMgQSB2aXJ0dWFsIG1hY2hpbmUgdGhhdCBkb2VzIG5vdCBydW4gdGhyZWUgbWludXRlcyBhZnRlciBpdCB3YXMgc3RhcnRlZCAoYSBUUE0gdGhpcyBob3N0IGNhbm5vdCBvcGVuLCB0b28gbGl0dGxlIG1lbW9yeSkgaXMgbm90IHRyaWVkIGFnYWluOgogICAgIyB0aGUgb3BlcmF0aW9uIGlzIGludGVycnVwdGVkIGFuZCBhIHBlcnNvbiBkZWNpZGVzLgogICAgaWYgKChHZXQtUnBNaW51dGVzU2luY2UgKEdldC1Qcm9wICRTdGVwICdzdGFydGluZ0F0JykpIC1ndCAzKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl91bnBsYW5uZWQtc3RhcnQoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgaWYgKChHZXQtUnBQYXJhbSAkRSAnc3RhcnRWbScpIC1uZSAkdHJ1ZSAtb3IgKEdldC1ScFZtUnVuICRpZCkgLW5lICdvZmYnKSB7IHJldHVybiBAeyBza2lwID0gJHRydWUgfSB9CiAgICBTdGFydC1ScFZtICRpZAogICAgcmV0dXJuIEB7IGpvYklkID0gJyc7IGRvbmUgPSAkZmFsc2UgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfZmFpbG92ZXJfdW5wbGFubmVkKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc3RhcnQnKSB7CiAgICAgICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZC5mYWlsZWRfb3ZlcicgJ1RoZSByZXBsaWNhIGlzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgbm93LCBmcm9tIHRoZSByZWNvdmVyeSBwb2ludCB0aGF0IHdhcyBjaG9zZW4uIE5vdGhpbmcgaXMgZmluYWw6IFJvbGwgYmFjayByZXR1cm5zIHRoaXMgaG9zdCB0byBhIHdhaXRpbmcgcmVwbGljYSwgd2hpY2ggdHVybnMgdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgYW5kIGRpc2NhcmRzIHdoYXQgaXQgd3JvdGUgaGVyZS4gUmVzdW1lIHN0YXJ0cyBpdDsgY29tcGxldGUgdGhlIGZhaWxvdmVyIG9uY2UgeW91IGhhdmUgY2hlY2tlZCBpdC4nKQogICAgfQogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZC5mYWlsX292ZXInICdUaGUgcmVwbGljYSBpcyBiZWluZyBtYWRlIHRoZSB2aXJ0dWFsIG1hY2hpbmUuIFRoZSBwcmltYXJ5IGlzIG5vdCBjaGFuZ2VkLiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIHJldHVybnMgdGhpcyBob3N0IHRvIGEgd2FpdGluZyByZXBsaWNhLicpCn0K'))
$HvStepsSha = '6a3912fcd6d9b85512502cee63657b259e1a32148fcebc36c602bb43e08f2099'

# @runner
try {
    Import-HyperV
    if (-not (Test-Param 'vmId')) { Stop-With 'invalid_params' 'The request does not name the virtual machine.' }
    $vm = Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')
    Assert-VmChangeable $vm
    Assert-VmNotBusy $vm
    $mode = Get-Text $p 'mode'
    if ($mode -ne '' -and $mode -ne 'prepare' -and $mode -ne 'cancel') { Stop-With 'invalid_params' 'The mode is prepare or cancel.' }
    $cancel = ($mode -eq 'cancel')
    $startAfter = ((Get-Prop $p 'startAfter') -eq $true)
    # The host lock: the state is read with the journal's mutex held, and again by every step.
    $mx = Lock-OpJournal
    try {
        $id = ConvertTo-GuidText $vm.Id
        Assert-RpNoOpen $id
        $snap = Get-RpSnapshot $id
        if ($cancel) { Assert-RpAllowed 'failover_cancel' $snap } else { Assert-RpAllowed 'failover_prepare' $snap }
    } finally { Unlock-OpJournal $mx }
    if ($cancel) {
        $steps = @(
            [pscustomobject]@{ name = 'cancel'; title = 'Cancel the prepared failover; the replication goes on as before'; atomic = $true }
            [pscustomobject]@{ name = 'start'; title = 'Start the virtual machine again'; atomic = $true }
        )
        $params = [pscustomobject]@{ vmId = $id; mode = 'cancel'; startAfter = $startAfter }
        $safe = 'Nothing has been changed yet.'
    } else {
        # A failover is planned from a replication that is not behind, and from a virtual machine that is running or off.
        if ($snap.health -eq 'critical') { Stop-With 'replica_critical' 'The replication is in a critical state: the replica is far behind. Fix the replication before a planned failover.' }
        Assert-VmState $vm @('running', 'off')
        $was = ((ConvertTo-EnumText $vm.State) -eq 'running')
        if ($was) { Assert-RpShutdown $vm }
        # The switch-over reverses the replication, so THIS host must be able to receive it from the other one. That is judged now, before the guest is
        # shut down or anything is sent: a host that is not set up refuses here, and the virtual machine goes on running as it is.
        $newPrimary = Get-Text (Hyper-V\Get-VMReplication -VM $vm -ErrorAction Stop | Select-Object -First 1) 'ReplicaServerName'
        $null = Assert-RpReverseReady $newPrimary
        $steps = @(
            [pscustomobject]@{ name = 'quiesce'; title = 'Shut the guest down so that nothing changes'; atomic = $true; rollback = 'replica_undo_quiesce' }
            [pscustomobject]@{ name = 'send_delta'; title = 'Send the last changes to the replica'; rollback = 'replica_undo_prepare' }
            [pscustomobject]@{ name = 'authorize_reverse'; title = 'Allow the other host to replicate back to this virtual machine'; atomic = $true }
        )
        $params = [pscustomobject]@{ vmId = $id; mode = 'prepare'; wasRunning = $was; reversePrimary = $newPrimary }
        $safe = 'Nothing has been changed yet.'
    }
    Write-Result $true (Start-HvOperation 'replica_failover_planned' 'replica_failover_planned' (Get-Text $p 'opId') (Get-Prop $p '_hold') $vm @('vm') $params $steps $safe $HvRunText $HvRunSha $HvStepsPrefix $HvStepsText $HvStepsSha) $null $null
} catch {
    Stop-ForHyperVError $_
}
