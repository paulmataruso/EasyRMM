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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojIFByaW9yaXR5IDQ6IFRhc2sgU2NoZWR1bGVyJ3MgZGVmYXVsdCwgNywgZ2l2ZXMgdGhlIHByb2Nlc3MgYmVsb3ctbm9ybWFsIENQVSwgbG93IGRpc2sgYW5kIGxvdyBtZW1vcnkgcHJpb3JpdHksIGFuZCBhIGxhcmdlIGZpbGUgdGhlbgojIHRha2VzIGFib3V0IHRocmVlIHRpbWVzIGFzIGxvbmcgdG8gcmVhZCBhbmQgY2hlY2suCiMgJGZuX1RyaWdnZXJzIGlzIGEgbGlzdCBvZiB0cmlnZ2VycyAobm9uZTogdGhlIHRhc2sgcnVucyBvbmx5IHdoZW4gc3RhcnRlZCk7ICRmbl9XaGVuQXZhaWxhYmxlIHJ1bnMgYSBtaXNzZWQgc3RhcnQgYXMgc29vbiBhcyBpdCBjYW4uCmZ1bmN0aW9uIFJlZ2lzdGVyLUhvc3RSdW5UYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsICRmbl9UcmlnZ2VycywgW2Jvb2xdJGZuX1doZW5BdmFpbGFibGUpIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtUHJpb3JpdHkgNAogICAgaWYgKCRmbl9XaGVuQXZhaWxhYmxlKSB7ICRmbl9zZXR0aW5ncy5TdGFydFdoZW5BdmFpbGFibGUgPSAkdHJ1ZSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9UcmlnZ2VycyAtYW5kIEAoJGZuX1RyaWdnZXJzKS5Db3VudCAtZ3QgMCkgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX1RyaWdnZXJzKSAtRm9yY2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLUZvcmNlCiAgICB9Cn0KCiMgQSBCSVRTIGpvYiBieSBpdHMgSUQsIGFjcm9zcyBldmVyeSB1c2VyIGFuZCBzZXNzaW9uICh0aGUgcnVubmVyIGlzIFNZU1RFTSwgYW5kIGEgcmVzdW1lIG1heSBjb21lIGZyb20gYW5vdGhlciBzZXNzaW9uKS4gR2V0LUJpdHNUcmFuc2ZlciBjYW5ub3QgdGFrZSAtSm9iSWQKIyB3aXRoIC1BbGxVc2VycyBvbiBXaW5kb3dzIFBvd2VyU2hlbGwgNS4xICh0aGUgcGFyYW1ldGVyIHNldCBjYW5ub3QgYmUgcmVzb2x2ZWQpLCBzbyB0aGUgbGlzdCBpcyBmaWx0ZXJlZDsgbm90IGZvdW5kIGlzICRudWxsLCBuZXZlciBhbiBlcnJvci4KZnVuY3Rpb24gR2V0LUJpdHNKb2JCeUlkKCRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoW3N0cmluZ10kZm5fSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2hpdCA9IEAoR2V0LUJpdHNUcmFuc2ZlciAtQWxsVXNlcnMgLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5Kb2JJZCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9oaXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5faGl0WzBdCn0KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRmbl9vaywgJGZuX2RhdGEsICRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgJGZuX3IgPSBbb3JkZXJlZF1AeyBvayA9ICRmbl9vazsgdmVyc2lvbiA9ICR2ZXJzaW9uOyBkYXRhID0gJGZuX2RhdGE7IGVycm9yID0gJG51bGwgfQogICAgaWYgKC1ub3QgJGZuX29rKSB7ICRmbl9yLmVycm9yID0gW29yZGVyZWRdQHsgY29kZSA9ICRmbl9jb2RlOyBtZXNzYWdlID0gJGZuX21lc3NhZ2UgfSB9CiAgICBbQ29uc29sZV06Ok91dC5Xcml0ZUxpbmUoJ0VBU1lSTU0tV0lOTU9ELVJFU1VMVC1WMSAnICsgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fciAtQ29tcHJlc3MgLURlcHRoIDgpKQp9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgIFdyaXRlLVJlc3VsdCAkZmFsc2UgJG51bGwgJGZuX2NvZGUgJGZuX21lc3NhZ2UKICAgIGV4aXQgMAp9CmZ1bmN0aW9uIFRlc3QtUGFyYW0oJGZuX25hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lICRwLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKQp9CmZ1bmN0aW9uIEdldC1UZXh0KCRmbl9vLCAkZm5fbmFtZSkgewogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fbyAkZm5fbmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIFtzdHJpbmddJGZuX3YKfQpmdW5jdGlvbiBHZXQtVXRjVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX3YpLlRvVW5pdmVyc2FsVGltZSgpLlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzWicpCn0KIyBBbiBlbnVtJ3MgbmFtZSBhcyBzbmFrZV9jYXNlIHRleHQgKCJSdW5uaW5nQ3JpdGljYWwiIGlzICJydW5uaW5nX2NyaXRpY2FsIikuIFN0YXRlcywgaGVhbHRoIGFuZCBzdGF0dXNlcyBhcmUgcmVhZCBhcyBlbnVtcyBhbmQKIyBuZXZlciBhcyB0aGUgd29yZHMgYSBjbWRsZXQgcHJpbnRzLCB3aGljaCBhIGxhbmd1YWdlIHBhY2sgdHJhbnNsYXRlcyAoQURSLTAwOTkgc2VjdGlvbiA1LjEpLgpmdW5jdGlvbiBDb252ZXJ0VG8tRW51bVRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3JlZ2V4XTo6UmVwbGFjZSgkZm5fdi5Ub1N0cmluZygpLCAnKD88PVthLXowLTldKSg/PVtBLVpdKScsICdfJykpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1HdWlkVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbc3RyaW5nXSRmbl92KS5Ub0xvd2VySW52YXJpYW50KCkKfQojIEEgTUFDIGFzIGFhOmJiOmNjOmRkOmVlOmZmLCBvciAnJyBmb3IgYW4gdW5hc3NpZ25lZCBvbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1NYWNUZXh0KCRmbl92KSB7CiAgICAkZm5fcyA9IChbc3RyaW5nXSRmbl92KS5SZXBsYWNlKCctJywgJycpLlJlcGxhY2UoJzonLCAnJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX3MuTGVuZ3RoIC1uZSAxMiAtb3IgJGZuX3MgLWVxICcwMDAwMDAwMDAwMDAnKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKCRmbl9zIC1yZXBsYWNlICcoLi4pKD8hJCknLCAnJDE6JykKfQojIENvbXBhY3QgSlNPTiBvZiBhIHZhbHVlIGFzIHRleHQsIGF0IG1vc3QgMyw5MDAgY2hhcmFjdGVycywgZm9yIGEgcmVzdWx0J3Mgb2xkIGFuZCBuZXcgdmFsdWVzICh0aGUgYXVkaXQgY29waWVzIG9ubHkgdGV4dCkuCmZ1bmN0aW9uIENvbnZlcnRUby1BdWRpdFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl90ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl92IC1Db21wcmVzcyAtRGVwdGggNgogICAgaWYgKCRmbl90Lkxlbmd0aCAtZ3QgMzkwMCkgeyAkZm5fdCA9ICRmbl90LlN1YnN0cmluZygwLCAzODk3KSArICcuLi4nIH0KICAgIHJldHVybiAkZm5fdAp9CgojIEEgQ0lNIG1ldGhvZCdzIHJldHVybiBjb2RlOiAwIGlzIGRvbmUsIDQwOTYgc3RhcnRlZCBhIGpvYi4gVGhlIG90aGVycyBhcmUgSHlwZXItVidzIG93biwgbWFwcGVkIGJ5IG51bWJlciwgbmV2ZXIgYnkgdGV4dC4KZnVuY3Rpb24gU3RvcC1Gb3JDaW1Db2RlKFtpbnRdJGZuX0NvZGUpIHsKICAgIHN3aXRjaCAoJGZuX0NvZGUpIHsKICAgICAgICAzMjc2OCB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlcG9ydGVkIHRoYXQgdGhlIG9wZXJhdGlvbiBmYWlsZWQuJyB9CiAgICAgICAgMzI3NjkgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgICAgIDMyNzcwIHsgU3RvcC1XaXRoICdub3Rfc3VwcG9ydGVkJyAnVGhpcyBIeXBlci1WIHZlcnNpb24gZG9lcyBub3Qgc3VwcG9ydCB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzczIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVmdXNlZCBhIHBhcmFtZXRlciBvZiB0aGUgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc0IHsgU3RvcC1XaXRoICd2bV9idXN5JyAnVGhlIG9iamVjdCBpcyBpbiB1c2UgYnkgYW5vdGhlciBIeXBlci1WIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9CiAgICAgICAgMzI3NzggeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9tZW1vcnknICdUaGUgaG9zdCBkb2VzIG5vdCBoYXZlIGVub3VnaCBtZW1vcnkgZm9yIHRoaXMuJyB9CiAgICAgICAgMzI3NzkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ0h5cGVyLVYgY291bGQgbm90IGZpbmQgdGhlIGZpbGUuJyB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ0h5cGVyLVYgcmV0dXJuZWQgY29kZSAnICsgW3N0cmluZ10kZm5fQ29kZSArICcuJykKfQojIEEgY2F1Z2h0IGVycm9yLCBtYXBwZWQgYnkgdGhlIGV4Y2VwdGlvbidzIHR5cGUsIGl0cyBlcnJvciBjYXRlZ29yeSAoYW4gZW51bSkgYW5kLCB3aGVyZSBpdCBjYXJyaWVzIG9uZSwgSHlwZXItVidzIG51bWVyaWMKIyBjb2RlLiBUaGUgbWVzc2FnZSBpcyBjb3BpZWQgYXMgZGlzcGxheSB0ZXh0IG9ubHkgYW5kIGlzIG5ldmVyIHJlYWQgdG8gZGVjaWRlIGFueXRoaW5nLgpmdW5jdGlvbiBTdG9wLUZvckh5cGVyVkVycm9yKCRmbl9lcnIpIHsKICAgICRmbl9leCA9ICRmbl9lcnIuRXhjZXB0aW9uCiAgICAkZm5fdCA9ICRmbl9leC5HZXRUeXBlKCkuTmFtZQogICAgJGZuX2NhdCA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9lcnIuQ2F0ZWdvcnlJbmZvKSB7ICRmbl9jYXQgPSAkZm5fZXJyLkNhdGVnb3J5SW5mby5DYXRlZ29yeS5Ub1N0cmluZygpIH0KICAgIGlmICgkZm5fdCAtZXEgJ1VuYXV0aG9yaXplZEFjY2Vzc0V4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdQZXJtaXNzaW9uRGVuaWVkJykgeyBTdG9wLVdpdGggJ2FjY2Vzc19kZW5pZWQnICdIeXBlci1WIHJlZnVzZWQgdGhlIG9wZXJhdGlvbjogdGhpcyBjb21wdXRlciBpcyBub3QgYWxsb3dlZCB0byBtYWtlIGl0LicgfQogICAgaWYgKCRmbl90IC1lcSAnRmlsZU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX3QgLWVxICdEaXJlY3RvcnlOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl9jYXQgLWVxICdPYmplY3ROb3RGb3VuZCcpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICBpZiAoJGZuX2NhdCAtZXEgJ1Jlc291cmNlRXhpc3RzJykgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0FuIG9iamVjdCB3aXRoIHRoYXQgbmFtZSBhbHJlYWR5IGV4aXN0cy4nIH0KICAgICRmbl9jb2RlID0gR2V0LVByb3AgJGZuX2V4ICdFcnJvckNvZGUnCiAgICBpZiAoJG51bGwgLW5lICRmbl9jb2RlKSB7CiAgICAgICAgJGZuX24gPSAwCiAgICAgICAgaWYgKFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9jb2RlLCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1nZSAzMjc2OCAtYW5kICRmbl9uIC1sZSAzMjc3OSkgeyBTdG9wLUZvckNpbUNvZGUgJGZuX24gfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgYWN0aW9uIGZhaWxlZDogJyArICRmbl90ICsgJzogJyArICRmbl9leC5NZXNzYWdlKQp9CgojIFRoZSBmaXJzdCBsaW5lIG9mIGV2ZXJ5IEh5cGVyLVYgc2NyaXB0IGV4Y2VwdCBzdGF0dXMgYW5kIHRvb2xzX2luc3RhbGw6IHJlZnVzZXMsIGluIHRoaXMgb3JkZXIsIGFuIE9TIG9sZGVyIHRoYW4gU2VydmVyIDIwMTYsCiMgbWlzc2luZyBQb3dlclNoZWxsIHRvb2xzIGFuZCBhIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgdGhhdCBkb2VzIG5vdCBydW4uCmZ1bmN0aW9uIEltcG9ydC1IeXBlclYgewogICAgJGZuX2J1aWxkID0gW2ludF0oR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfT3BlcmF0aW5nU3lzdGVtKS5CdWlsZE51bWJlcgogICAgaWYgKCRmbl9idWlsZCAtbHQgMTQzOTMpIHsgU3RvcC1XaXRoICdvc191bnN1cHBvcnRlZCcgJ0h5cGVyLVYgbWFuYWdlbWVudCBuZWVkcyBXaW5kb3dzIFNlcnZlciAyMDE2IG9yIGxhdGVyLicgfQogICAgaWYgKC1ub3QgKEdldC1Nb2R1bGUgLUxpc3RBdmFpbGFibGUgLU5hbWUgSHlwZXItVikpIHsKICAgICAgICBTdG9wLVdpdGggJ21vZHVsZV9taXNzaW5nJyAnVGhlIEh5cGVyLVYgUG93ZXJTaGVsbCB0b29scyBhcmUgbm90IGluc3RhbGxlZCBvbiB0aGlzIGNvbXB1dGVyLicKICAgIH0KICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSB2bW1zIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgU3RvcC1XaXRoICdoeXBlcnZfbm90X3J1bm5pbmcnICdUaGUgSHlwZXItViBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIGlzIG5vdCBydW5uaW5nLicgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSBIeXBlci1WIC1FcnJvckFjdGlvbiBTdG9wCn0KCiMgT2JqZWN0cyBhcmUgZm91bmQgYnkgdGhlaXIgSUQsIG5ldmVyIGJ5IGEgbmFtZSBhIGNtZGxldCBjb3VsZCByZWFkIGFzIGEgd2lsZGNhcmQ6IHRoZSBJRCBpcyBwYXJzZWQgYXMgYSBHVUlELCB0aGUgY21kbGV0IGdldHMKIyAtSWQsIGFuZCBleGFjdGx5IG9uZSBvYmplY3QgbXVzdCBjb21lIGJhY2suIEEgbmFtZSBpcyBvbmx5IGV2ZXIgY29tcGFyZWQgd2l0aCAtY2VxLgpmdW5jdGlvbiBDb252ZXJ0VG8tVGFyZ2V0R3VpZChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRmbl9JZCwgW3JlZl0kZm5fZykpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgb2JqZWN0IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2cKfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Vm0oW3N0cmluZ10kZm5fSWQsIFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkZm5fdm0gPSAkZm5fZm91bmRbMF0KICAgIGlmICgkZm5fTmFtZSAtbmUgJycgLWFuZCAtbm90IChbc3RyaW5nXSRmbl92bS5OYW1lKS5FcXVhbHMoJGZuX05hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsKICAgICAgICBTdG9wLVdpdGggJ3ZtX3JlbmFtZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIGhhcyBiZWVuIHJlbmFtZWQuIFJlYWQgdGhlIGxpc3QgYWdhaW4uJwogICAgfQogICAgcmV0dXJuICRmbl92bQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRTd2l0Y2goW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU3dpdGNoIC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBzd2l0Y2ggd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0Q2hlY2twb2ludChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNoZWNrcG9pbnQgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQojIEFuIGFkYXB0ZXIgb3IgYW4gaW50ZWdyYXRpb24gc2VydmljZSBvZiBvbmUgVk06IG1hdGNoZWQgd2l0aCAtZXEgb24gaXRzIElELCBvciBvbiB0aGUgR1VJRCBhdCB0aGUgZW5kIG9mIGl0cyBJRC4KZnVuY3Rpb24gR2V0LVRhcmdldEFkYXB0ZXIoJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG5ldHdvcmsgYWRhcHRlciB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRJbnRlZ3JhdGlvbigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLklkKS5TcGxpdCgnXCcpWy0xXS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGludGVncmF0aW9uIHNlcnZpY2Ugd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQoKIyBXaGF0IHRoZSBzZXJ2ZXIgYWxzbyBjaGVja3Mgb24gaXRzIGxhc3QgcmVhZCBvZiB0aGUgaG9zdDogYSBjaGFuZ2UgdG8gYSBjbHVzdGVyZWQgb3Igc2hpZWxkZWQgVk0gaXMgcmVmdXNlZCBoZXJlIHRvby4KIyBUaGUgY2hlY2twb2ludCB0aGUgbWFjaGluZSBpcyBhdCBub3cgKCJOb3ciOiB0aGUgcGFyZW50IG9mIGl0cyByZWFsaXplZCBzZXR0aW5ncyksIGFzIGEgR1VJRCB0ZXh0LCBvciAnJyBmb3Igbm9uZS4gTmV2ZXIgcmVhZCBpdCBmcm9tCiMgR2V0LVZNJ3MgUGFyZW50Q2hlY2twb2ludElkOiB0aGF0IGNhbiBzdGF5IGF0IHRoZSBvbGQgdmFsdWUgZm9yIGEgbG9uZyB0aW1lIGFmdGVyIGEgY2hlY2twb2ludCB3YXMgYXBwbGllZCAoc2VlbiAxNSBzZWNvbmRzIGFuZCBtb3JlLAojIHVudGlsIHNvbWV0aGluZyBsaXN0cyB0aGUgY2hlY2twb2ludHMpLCB3aGVyZSB0aGUgc2V0dGluZ3Mgb2JqZWN0IHNob3dzIHRoZSBuZXcgb25lIGF0IG9uY2UuCmZ1bmN0aW9uIEdldC1WbU5vd0NoZWNrcG9pbnQoJGZuX1ZtKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fZm91bmQgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLkNvbmZpZ3VyYXRpb25JRCAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxIC1vciAkbnVsbCAtZXEgJGZuX2ZvdW5kWzBdLlBhcmVudCkgeyByZXR1cm4gJycgfQogICAgJGZuX3BhcmVudFJlZiA9ICRmbl9mb3VuZFswXS5QYXJlbnQKICAgICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmCiAgICBpZiAoJGZuX3BhcmVudFJlZiAtaXMgW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLkNpbUluc3RhbmNlXSkgeyAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZi5JbnN0YW5jZUlEIH0KICAgICRmbl9pZE1hdGNoID0gW3JlZ2V4XTo6TWF0Y2goJGZuX3BhcmVudFRleHQsICdNaWNyb3NvZnQ6KFswLTlBLUZhLWZdezh9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezEyfSknKQogICAgaWYgKC1ub3QgJGZuX2lkTWF0Y2guU3VjY2VzcykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2lkTWF0Y2guR3JvdXBzWzFdLlZhbHVlKQp9CmZ1bmN0aW9uIFRlc3QtVm1TaGllbGRlZCgkZm5fVm0pIHsKICAgIHRyeSB7IHJldHVybiAoKEh5cGVyLVZcR2V0LVZNU2VjdXJpdHkgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU3RvcCkuU2hpZWxkZWQgLWVxICR0cnVlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtQ2hhbmdlYWJsZSgkZm5fVm0pIHsKICAgIGlmICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKSB7IFN0b3AtV2l0aCAnY2x1c3RlcmVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgY2x1c3RlcmVkLiBNYW5hZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLicgfQogICAgaWYgKFRlc3QtVm1TaGllbGRlZCAkZm5fVm0pIHsgU3RvcC1XaXRoICdzaGllbGRlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIHNoaWVsZGVkOyBFYXN5Uk1NIGRvZXMgbm90IGNoYW5nZSBpdC4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmdbXV0kZm5fQWxsb3dlZCkgewogICAgaWYgKCRmbl9BbGxvd2VkIC1ub3Rjb250YWlucyAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkpIHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1PZmYoJGZuX1ZtKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpIC1uZSAnb2ZmJykgeyBTdG9wLVdpdGggJ3ZtX211c3RfYmVfb2ZmJyAnVHVybiB0aGUgdmlydHVhbCBtYWNoaW5lIG9mZiBmaXJzdDsgSHlwZXItViBkb2VzIG5vdCBhbGxvdyB0aGlzIGNoYW5nZSB3aGlsZSBpdCBydW5zLicgfQp9CiMgVk1NUyBtYXkgYmUgbWVyZ2luZywgZXhwb3J0aW5nIG9yIHNuYXBzaG90dGluZzogaXRzIHNlY29uZGFyeSBvcGVyYXRpb25hbCBzdGF0dXMgKGFuIGVudW0pIHNheXMgc28sIEVhc3lSTU0ncyBvd24gcnVuIHRhYmxlIGRvZXMgbm90LgpmdW5jdGlvbiBUZXN0LVZtQnVzeSgkZm5fVm0pIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1ZtLlNlY29uZGFyeU9wZXJhdGlvbmFsU3RhdHVzKSkgewogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3MgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnTm9uZScgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnT2snKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQXNzZXJ0LVZtTm90QnVzeSgkZm5fVm0pIHsKICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fVm0pIHsgU3RvcC1XaXRoICd2bV9idXN5JyAnSHlwZXItViBpcyBzdGlsbCB3b3JraW5nIG9uIHRoaXMgdmlydHVhbCBtYWNoaW5lLiBGb2xsb3cgaXQgaW4gVGFza3MuJyB9Cn0KIyBBIFZNIHRoYXQgY3JlYXRpb24gbGVmdCBoYWxmLW1hZGUgY2FycmllcyB0aGUgbWFya2VyIGluIGl0cyBub3RlcyB1bnRpbCB0aGUgbGFzdCBzdGVwLgpmdW5jdGlvbiBUZXN0LVZtSW5jb21wbGV0ZSgkZm5fVm0pIHsKICAgIHJldHVybiAoW3N0cmluZ10kZm5fVm0uTm90ZXMpLlN0YXJ0c1dpdGgoJ0Vhc3lSTU06Y3JlYXRpbmc6JywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKQp9CiMgV2FpdHMgYXQgbW9zdCB0aGlzIG1hbnkgc2Vjb25kcyAoNjAgYXQgbW9zdCkgZm9yIGEgc3RhdGU7IHJldHVybnMgdGhlIFZNIGFzIGl0IGlzIHRoZW4uCmZ1bmN0aW9uIFdhaXQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmddJGZuX1dhbnQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgIGlmICgkZm5fU2Vjb25kcyAtZ3QgNjApIHsgJGZuX1NlY29uZHMgPSA2MCB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9jdXIgPSAkZm5fVm0KICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9jdXIgPSBIeXBlci1WXEdldC1WTSAtSWQgJGZuX1ZtLklkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX2N1ci5TdGF0ZSkgLWVxICRmbl9XYW50IC1vciBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZuX2N1ciB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KfQoKIyBBIENJTSBtZXRob2QgdGhhdCBzdGFydHMgYSBWTU1TIGpvYjogdGhlIHJldHVybiB2YWx1ZSAwIGlzIGRvbmUgYW5kIDQwOTYgaXMgYSBqb2IgdGhhdCBUYXNrcyBmb2xsb3dzLiBUaGUgcmVzdWx0IGlzCiMge2RvbmUsIGpvYklkfTsgYW55IG90aGVyIHZhbHVlIGlzIGEgcmVmdXNhbC4KZnVuY3Rpb24gR2V0LUpvYlJlc3VsdCgkZm5fUmVzdWx0KSB7CiAgICAkZm5fcnYgPSBbaW50XSRmbl9SZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkZm5fcnYgLWVxIDApIHsgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgam9iSWQgPSAnJyB9IH0KICAgIGlmICgkZm5fcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9ydiB9CiAgICAkZm5faWQgPSAnJwogICAgJGZuX2pvYiA9IEdldC1Qcm9wICRmbl9SZXN1bHQgJ0pvYicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2pvYikgeyAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9qb2IgJ0luc3RhbmNlSUQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICRmYWxzZTsgam9iSWQgPSAkZm5faWQgfQp9CmZ1bmN0aW9uIFN0YXJ0LVZtbXNKb2IoJGZuX1RhcmdldCwgW3N0cmluZ10kZm5fTWV0aG9kLCAkZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmbl9UYXJnZXQgLU1ldGhvZE5hbWUgJGZuX01ldGhvZCAtQXJndW1lbnRzICRmbl9Bcmd1bWVudHMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiAoR2V0LUpvYlJlc3VsdCAkZm5fcikKfQoKIyBQYXRoczogYSBmaXhlZCB2b2x1bWUsIG5vbmUgb2YgdGhlIHN5c3RlbSBmb2xkZXJzLCBubyA4LjMgc2hvcnQgbmFtZSBhbmQgbm8gcmVwYXJzZSBwb2ludCwgc28gdGhlIHBhdGggbWVhbnMgd2hhdCBpdCBzYXlzLgojIFBvd2VyU2hlbGwgNS4xIGhhcyBubyBmaW5hbC1wYXRoIGNhbGwgd2l0aG91dCBBZGQtVHlwZSwgc28gYSBzaG9ydCBuYW1lIG9yIGEgbGluayBpcyByZWZ1c2VkLCBub3QgcmVzb2x2ZWQuIFRoZSB0d28gZGVmYXVsdAojIGZvbGRlcnMgb2YgSHlwZXItViB1bmRlciBQcm9ncmFtRGF0YSBhcmUgYWxsb3dlZC4KZnVuY3Rpb24gR2V0LVBhdGhSZWFzb24oW3N0cmluZ10kZm5fUGF0aCwgW2Jvb2xdJGZuX0FsbG93U3RhZ2luZyA9ICRmYWxzZSkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtbHQgMyAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnVGhlIHBhdGggbXVzdCBzdGFydCB3aXRoIGEgZHJpdmUgbGV0dGVyLCBhcyBDOlwuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgICRmbl9mdWxsID0gJycKICAgIHRyeSB7ICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgcGF0aCBpcyBub3QgdmFsaWQuJyB9CiAgICAkZm5fZGkgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBkcml2ZSBpcyBub3QgdGhlcmUuJyB9CiAgICBpZiAoJGZuX2RpLkRyaXZlVHlwZS5Ub1N0cmluZygpIC1uZSAnRml4ZWQnKSB7IHJldHVybiAnT25seSBhIGZpeGVkIGRpc2sgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgdXNlZC4nIH0KICAgICRmbl9zZWdtZW50cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fc2VnbWVudHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgICMgQSBmb2xkZXIgdGhhdCBob2xkcyBhIHdyaXRlIGluIHByb2dyZXNzIGlzIG5ldmVyIGEgcGxhY2UgdG8gcmVhZCBmcm9tIG9yIGJ1aWxkIG9uIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpLgogICAgICAgIGlmICgtbm90ICRmbl9BbGxvd1N0YWdpbmcgLWFuZCAkZm5fc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICB9CiAgICAkZm5fZGF0YSA9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpCiAgICAkZm5fb3duID0gQCgoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xIeXBlci1WJyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXFZpcnR1YWwgSGFyZCBEaXNrcycpKQogICAgJGZuX2luT3duID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbyBpbiAkZm5fb3duKSB7IGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX28sICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9vICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyAkZm5faW5Pd24gPSAkdHJ1ZSB9IH0KICAgIGlmICgtbm90ICRmbl9pbk93bikgewogICAgICAgICRmbl9ibG9ja2VkID0gQChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdXaW5kb3dzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXNYODYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0JykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2IgaW4gJGZuX2Jsb2NrZWQpIHsKICAgICAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGJlbG9uZ3MgdG8gV2luZG93cyBvciB0byBhIHByb2dyYW0gYW5kIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ14oRWFzeVJNTXxFYXN5UGF0Y2gpJykgeyByZXR1cm4gJ0FuIEVhc3lSTU0gZm9sZGVyIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBBc3NlcnQtSG9zdFBhdGgoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1QYXRoUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQp9CgojIEZyZWUgc3BhY2UgYWZ0ZXIgYSB3cml0ZSBtdXN0IHN0YXkgYXQgb3IgYWJvdmUgdGhlIGxhcmdlciBvZiAxMCBwZXJjZW50IG9mIHRoZSB2b2x1bWUgYW5kIDIwIEdpQjogSHlwZXItViBwYXVzZXMgZXZlcnkgVk0gb24gYQojIGZ1bGwgdm9sdW1lLiAkZm5fQnl0ZXMgaXMgd2hhdCB0aGUgY2hhbmdlIHdpbGwgd3JpdGUuCiMgVGhlIHNpemUgYW5kIGZyZWUgc3BhY2Ugb2YgdGhlIHZvbHVtZSBvZiBhIHBhdGggKGEgc2VhbTogdGhlIGhhcm5lc3MgcmVwbGFjZXMgaXQgd2l0aCBhIGZpeGVkIHZvbHVtZSBzbyB0aGUgcmVzZXJ2ZSBpcyBhbHdheXMgY2hlY2tlZCkuCmZ1bmN0aW9uIEdldC1Wb2x1bWVTcGFjZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9QYXRoLlN1YnN0cmluZygwLCAxKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdG90YWwgPSBbbG9uZ10kZm5fZGkuVG90YWxTaXplOyBmcmVlID0gW2xvbmddJGZuX2RpLkF2YWlsYWJsZUZyZWVTcGFjZSB9Cn0KIyBXaGF0IHRoZSBvdGhlciBvcGVuIG9wZXJhdGlvbnMgaGF2ZSByZXNlcnZlZCBvbiB0aGUgdm9sdW1lIG9mIGEgcGF0aDogdGhlIHNlcnZlciBzZW5kcyBfcmVzZXJ2ZWQgYXMgeyI8bG93ZXItY2FzZSBkcml2ZSBsZXR0ZXI+IjogYnl0ZXN9CiMgKGNvbnRyYWN0IHNlY3Rpb24gNCk7IHRoZSBib2R5IHBhc3NlcyBpdCBpbiBhcyAkZm5fUmVzZXJ2ZWQgKEdldC1Qcm9wICRwICdfcmVzZXJ2ZWQnKSwgYmVjYXVzZSBhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHAgaXRzZWxmICh0aGUgQVNUIGNoZWNrCiMgZm9sbG93cyBhIHZhbHVlIG1hZGUgZnJvbSAkcCBieSB2YXJpYWJsZSBuYW1lIHRocm91Z2ggdGhlIHdob2xlIHNjcmlwdCkuIEEgJG51bGwsIGEgbWlzc2luZyBrZXkgb3IgYSB2YWx1ZSB0aGF0IGlzIG5vIG51bWJlciBpcyBub25lLgpmdW5jdGlvbiBHZXQtUmVzZXJ2ZWRCeXRlcyhbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVzZXJ2ZWQpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yICRudWxsIC1lcSAkZm5fUmVzZXJ2ZWQpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fUmVzZXJ2ZWQgJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fbiA9IFtsb25nXTAKICAgIGlmICgtbm90IFtsb25nXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLCBbcmVmXSRmbl9uKSAtb3IgJGZuX24gLWx0IDApIHsgcmV0dXJuIFtsb25nXTAgfQogICAgcmV0dXJuICRmbl9uCn0KZnVuY3Rpb24gR2V0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3ZvbCA9IEdldC1Wb2x1bWVTcGFjZSAkZm5fUGF0aAogICAgJGZuX3Jlc2VydmUgPSBbbG9uZ11bbWF0aF06Ok1heChbZG91YmxlXSgkZm5fdm9sLnRvdGFsIC8gMTApLCBbZG91YmxlXSgyMEdCKSkKICAgICRmbl9vdGhlciA9IEdldC1SZXNlcnZlZEJ5dGVzICRmbl9QYXRoICRmbl9SZXNlcnZlZAogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX290aGVyIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IHJlc2VydmVkQnl0ZXMgPSAkZm5fb3RoZXI7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl9zID0gR2V0LVNwYWNlUmVzZXJ2ZSAkZm5fUGF0aCAkZm5fQnl0ZXMgJGZuX1Jlc2VydmVkCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIGF3YWl0ID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXdhaXQnKSAtZXEgJHRydWUpCiAgICAgICAgb25GYWlsID0gJGZuX29uRmFpbAogICAgICAgIHJvbGxiYWNrID0gJGZuX3JvbGxiYWNrCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIGpvYktpbmQgPSAkbnVsbAogICAgICAgIHN0YXJ0aW5nQXQgPSAkbnVsbAogICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICBwcm9ncmVzcyA9ICRudWxsCiAgICAgICAgam9iID0gJG51bGwKICAgICAgICB3b3JrID0gJG51bGwKICAgICAgICBhdHRlbXB0ID0gMQogICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICBvdXRwdXRzID0gQCgpCiAgICB9Cn0KIyBDcmVhdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSBmb3Igb25lIG9wZXJhdGlvbiwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguIHtjcmVhdGVkLCBlbnRyeX06IGNyZWF0ZWQgaXMgZmFsc2Ugd2hlbiB0aGUKIyBvcGVyYXRpb24gSUQgaXMgYWxyZWFkeSB0aGVyZSAoYW4gZW50cnkgb3IgYSB0b21ic3RvbmUpLCBhbmQgbm90aGluZyBpcyBjaGFuZ2VkIHRoZW4uICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2YKIyB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja307ICRmbl9MaW1pdHMgaXMgdGhlIHNlcnZlcidzIF9ob2xkICh7c3RhbGxlZExpbWl0U2Vjb25kcywgY2VpbGluZ1NlY29uZHN9KSBvciAkbnVsbC4KZnVuY3Rpb24gTmV3LU9wSm91cm5hbChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TdGVwc1NoYSwgW3N0cmluZ10kZm5fUnVuU2hhLCAkZm5fTGltaXRzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCkgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgaWYgKChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkpIC1vciAoVGVzdC1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRmbl9PcElkKSkpIHsKICAgICAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJGZhbHNlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgICAgICB9CiAgICAgICAgJGZuX2hvbGQgPSBOZXctSG9zdEhvbGRPYmplY3QgJGZuX0tpbmQgJGZuX1ZtTmFtZSAkZm5fTGltaXRzCiAgICAgICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKICAgICAgICAkZm5fbGlzdCA9IEAoKQogICAgICAgICRmbl9pID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX1N0ZXBzKSkgeyAkZm5fbGlzdCArPSAoTmV3LU9wU3RlcE9iamVjdCAkZm5faSAkZm5fZCk7ICRmbl9pKysgfQogICAgICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgICAgICRmbl9lID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBydW5uZXJKb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgb3BJZCA9ICRmbl9PcElkCiAgICAgICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgICAgICBhY3Rpb24gPSAkZm5fQWN0aW9uCiAgICAgICAgICAgIHZtSWQgPSAkKGlmICgkZm5fVm1JZCAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtSWQgfSkKICAgICAgICAgICAgdm1OYW1lID0gJChpZiAoJGZuX1ZtTmFtZSAtZXEgJycpIHsgJG51bGwgfSBlbHNlIHsgJGZuX1ZtTmFtZSB9KQogICAgICAgICAgICBob3N0TmFtZSA9IFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lCiAgICAgICAgICAgIHBhcnRzID0gQCgkZm5fUGFydHMpCiAgICAgICAgICAgIHBhcmFtcyA9ICRmbl9QYXJhbXMKICAgICAgICAgICAgc3RhdGUgPSAnc3RhcnRpbmcnCiAgICAgICAgICAgIGRpcmVjdGlvbiA9ICdmb3J3YXJkJwogICAgICAgICAgICBzYWZlU3RhdGUgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICgkZm5fS2luZCArICcuc3RhcnQnKTsgdGV4dCA9ICRmbl9TYWZlVGV4dCB9CiAgICAgICAgICAgIGVwb2NoID0gMQogICAgICAgICAgICByZXZpc2lvbiA9IDAKICAgICAgICAgICAgYm9vdFRpbWUgPSAkbnVsbAogICAgICAgICAgICBzdGVwc1NoYSA9ICRmbl9TdGVwc1NoYQogICAgICAgICAgICBodnJ1blNoYSA9ICRmbl9SdW5TaGEKICAgICAgICAgICAgY3JlYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBhY2tBdCA9ICRudWxsCiAgICAgICAgICAgIHN0YXJ0ZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHVwZGF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5faG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgICAgICBlbmRlZEF0ID0gJG51bGwKICAgICAgICAgICAgcGVyY2VudCA9IDAKICAgICAgICAgICAgc3RlcHMgPSBAKCRmbl9saXN0KQogICAgICAgICAgICBvdXRwdXRzID0gQCgpCiAgICAgICAgICAgIGNsb3NlZEJ5ID0gJG51bGwKICAgICAgICAgICAgZXJyb3IgPSAkbnVsbAogICAgICAgICAgICBydW5uZXIgPSAkbnVsbAogICAgICAgIH0KICAgICAgICBOZXctT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fZQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICR0cnVlOyBlbnRyeSA9IChSZWFkLU9wRW50cnkgJGZuX09wSWQpIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KfQojIENoYW5nZXMgZmllbGRzIG9mIG9uZSBzdGVwIChhIGhhc2h0YWJsZSBvZiBuYW1lIGFuZCB2YWx1ZSkuIEEgY2hhbmdlIG9mIHBlcmNlbnQsIHByb2dyZXNzIG9yIHN0YXRlIGlzIHByb2dyZXNzOiB0aGUgZW50cnkncyBsYXN0CiMgcHJvZ3Jlc3MgdGltZSBtb3ZlcywgYW5kIHRoZSBjYWxsZXIgdGhlbiBtb3ZlcyB0aGUgaG9sZCdzIChTYXZlLU9wRW50cnkgZG9lcyBib3RoKS4KZnVuY3Rpb24gU2V0LU9wU3RlcCgkZm5fRSwgW2ludF0kZm5fSW5kZXgsICRmbl9GaWVsZHMpIHsKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX0luZGV4XQogICAgJGZuX3Byb2dyZXNzID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX2sKICAgICAgICAjIEEgam9iJ3Mgb3duIHBlcmNlbnRhZ2UgY2FuIGZhbGwgYmV0d2VlbiB0d28gcmVhZHMgKDIwLCA3NiwgNDAgd2FzIHNlZW4gb24gYSBzYXZlKTsgYSBzdGVwJ3MgbmV2ZXIgZG9lcyB3aGlsZSBpdCBydW5zLiBBIGNoYW5nZQogICAgICAgICMgdGhhdCBhbHNvIHNldHMgdGhlIHN0ZXAncyBzdGF0ZSAoYSBzdGFydCwgYSByZXN0YXJ0IG9mIHRoZSBzdGVwKSBtYXkgc2V0IGFueSB2YWx1ZS4KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtYW5kIEAoJGZuX0ZpZWxkcy5LZXlzKSAtbm90Y29udGFpbnMgJ3N0YXRlJykgewogICAgICAgICAgICAkZm5fb2xkID0gR2V0LVByb3AgJGZuX3MgJ3BlcmNlbnQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX29sZCAtYW5kIFtpbnRdJGZuX0ZpZWxkc1skZm5fa10gLWx0IFtpbnRdJGZuX29sZCkgeyBjb250aW51ZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1vciAkZm5fbmFtZSAtZXEgJ3Byb2dyZXNzJyAtb3IgJGZuX25hbWUgLWVxICdzdGF0ZScpIHsKICAgICAgICAgICAgaWYgKChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKEdldC1Qcm9wICRmbl9zICRmbl9uYW1lKSAtQ29tcHJlc3MgLURlcHRoIDQpIC1uZSAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9GaWVsZHNbJGZuX2tdIC1Db21wcmVzcyAtRGVwdGggNCkpIHsgJGZuX3Byb2dyZXNzID0gJHRydWUgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSAkZm5fRmllbGRzWyRmbl9rXQogICAgfQogICAgaWYgKCRmbl9wcm9ncmVzcykgeyBTZXQtUHJvcCAkZm5fRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkgfQogICAgcmV0dXJuICRmbl9wcm9ncmVzcwp9CiMgQW4gb3V0cHV0IGlzIHdyaXR0ZW4gYmVmb3JlIHRoZSBzdGVwIHRoYXQgbWFrZXMgaXQgcnVucyAoc3RhdGUgcGxhbm5lZCkgYW5kIHNldCB0byBleGlzdHMgb25jZSB0aGUgZWZmZWN0IGlzIHNlZW4uCmZ1bmN0aW9uIEFkZC1PcE91dHB1dCgkZm5fRSwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVmFsdWUsIFtpbnRdJGZuX1N0ZXAsIFtib29sXSRmbl9DYW5kaWRhdGUsICRmbl9TaXplKSB7CiAgICAkZm5faW5kZXggPSBAKCRmbl9FLm91dHB1dHMpLkNvdW50CiAgICAkZm5fbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBpbmRleCA9ICRmbl9pbmRleDsga2luZCA9ICRmbl9LaW5kOyB2YWx1ZSA9ICRmbl9WYWx1ZTsgc3RlcCA9ICRmbl9TdGVwOyBzdGF0ZSA9ICdwbGFubmVkJzsgbGVmdG92ZXJDYW5kaWRhdGUgPSAkZm5fQ2FuZGlkYXRlOyBzaXplID0gJGZuX1NpemUgfQogICAgU2V0LVByb3AgJGZuX0UgJ291dHB1dHMnIEAoQCgkZm5fRS5vdXRwdXRzKSArICRmbl9vKQogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fU3RlcF0KICAgIFNldC1Qcm9wICRmbl9zICdvdXRwdXRzJyBAKEAoJGZuX3Mub3V0cHV0cykgKyAkZm5faW5kZXgpCiAgICByZXR1cm4gJGZuX2luZGV4Cn0KIyBXcml0ZXMgdGhlIGVudHJ5IHVuZGVyIHRoZSBtdXRleCBhbmQsIHdoZW4gcHJvZ3Jlc3Mgd2FzIG1hZGUsIG1vdmVzIHRoZSBob2xkJ3MgcHJvZ3Jlc3MgdGltZSB0byB0aGUgZW50cnkncy4gUmV0dXJucyB0aGUgZW50cnkuCmZ1bmN0aW9uIFNhdmUtT3BFbnRyeSgkZm5fRSwgW2Jvb2xdJGZuX1Byb2dyZXNzKSB7CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX0UKICAgICAgICBpZiAoJGZuX1Byb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJGZuX0Uub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRmbl9FLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl9FCn0KIyAtLS0tIHRoZSBmb2xkZXJzIGEgbWFjaGluZSBsZWF2ZXMgZW1wdHkgKG9ubHkgUmVtb3ZlLUZvbGRlcklmRW1wdHkgcmVtb3ZlcyBvbmUsIGFuZCBpdCBuZXZlciB0YWtlcyBhIGZvbGRlciB0aGF0IGhvbGRzIGFueXRoaW5nKSAtLS0tCiMgVGhlIGZvbGRlcnMgSHlwZXItViBtYWtlcyBpbnNpZGUgYSBtYWNoaW5lJ3MgZm9sZGVyLiBBIG1vdmUgbGVhdmVzICJVbmRvTG9nIENvbmZpZ3VyYXRpb24iIGJlaGluZCwgZW1wdHkuCmZ1bmN0aW9uIEdldC1WbVN1YkZvbGRlck5hbWVzIHsgcmV0dXJuIEAoJ1ZpcnR1YWwgTWFjaGluZXMnLCAnU25hcHNob3RzJywgJ1ZpcnR1YWwgSGFyZCBEaXNrcycsICdVbmRvTG9nIENvbmZpZ3VyYXRpb24nLCAnUGxhbm5lZCBWaXJ0dWFsIE1hY2hpbmVzJykgfQoKIyBBIGZvbGRlciBnb2VzIG9ubHkgd2hlbiBpdCBpcyBlbXB0eSwgaXMgbm90IGEgZHJpdmUgcm9vdCBvciBhIGRlZmF1bHQgZm9sZGVyIG9mIHRoZSBob3N0LCBhbmQgcGFzc2VzIHRoZSBwYXRoIHJ1bGVzLgpmdW5jdGlvbiBSZW1vdmUtRW1wdHlGb2xkZXIoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluICRmbl9EZWZhdWx0cykgeyBpZiAoJGZuX2QgLWFuZCAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5FcXVhbHMoJGZuX2QuVHJpbUVuZCgnXCcpLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyByZXR1cm4gJGZhbHNlIH0gfQogICAgcmV0dXJuIChSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm5fRm9sZGVyKQp9CgojIEEgZm9sZGVyIGFuZCB0aGUgZm9sZGVycyBpbiBpdCwgZGVlcGVzdCBmaXJzdCwgZWFjaCBvbmx5IHdoZW4gaXQgaG9sZHMgbm90aGluZy4gTmV2ZXIgdGhyb3VnaCBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1FbXB0eVRyZWUoW3N0cmluZ10kZm5fRm9sZGVyLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgNCAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpIC1vciAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJGZuX0ZvbGRlcikpIHsgUmVtb3ZlLUVtcHR5VHJlZSAkZm5fZCAoJGZuX0RlcHRoICsgMSkgfQogICAgW3ZvaWRdKFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9Gb2xkZXIpCn0KCiMgVGhlIGZvbGRlcnMgdGhpcyBob3N0J3MgcmVjb3JkcywgYW5kIHRoZSB0b21ic3RvbmVzIG9mIGl0cyBvbGQgb25lcywga25vdyBhcyB0aGlzIHZpcnR1YWwgbWFjaGluZSdzIG93biAoR2V0LU9wRm9sZGVycykuCmZ1bmN0aW9uIEdldC1WbUtub3duRm9sZGVycyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5fZm91bmQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRmbl9lID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5faWQgfSBjYXRjaCB7ICRmbl9lID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAoW3N0cmluZ10kZm5fZS52bUlkIC1lcSAkZm5fVm1JZCAtb3IgKEdldC1JbXBvcnRlZFZtSWQgJGZuX2UpIC1lcSAkZm5fVm1JZCkpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LU9wRm9sZGVycyAkZm5fZSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICRmbl90ID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGZuX2lkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJGZuX3QgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fdCAtYW5kIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fdCAndm1JZCcpIC1lcSAkZm5fVm1JZCAtb3IgW3N0cmluZ10oR2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkVm1JZCcpIC1lcSAkZm5fVm1JZCkpIHsgJGZuX2ZvdW5kICs9IEAoR2V0LVByb3AgJGZuX3QgJ2ZvbGRlcnMnKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fZm91bmQgfCBXaGVyZS1PYmplY3QgeyAkbnVsbCAtbmUgJF8gfSkKfQoKIyBXaGV0aGVyIGFuIGVtcHR5IGZvbGRlciB0aGUgbWFjaGluZSdzIGZpbGVzIHdlcmUgaW4gbWF5IGdvOiBvbmx5IG9uZSBFYXN5Uk1NIG1hZGUgZm9yIGl0IChhIG1vdmUncyBuZXcgZm9sZGVyKSBvciBvbmUgd2l0aAojIHRoZSBtYWNoaW5lJ3MgbmFtZSwgYW5kIG5ldmVyIGEgZHJpdmUgcm9vdCwgYSBkZWZhdWx0IGZvbGRlciBvZiB0aGUgaG9zdCBvciBhIGZvbGRlciBhYm92ZSBvbmUuIEEgZm9sZGVyIHNvbWVvbmUgY2hvc2UKIyB0aGF0IGhlbGQgdGhpcyBtYWNoaW5lJ3MgZmlsZXMgYW5kIG5vdyBob2xkcyBub3RoaW5nIHN0YXlzOiBpdCBtYXkgYmUgd2hlcmUgb3RoZXJzIGdvIG5leHQuCmZ1bmN0aW9uIFRlc3QtVm1Pd25Gb2xkZXIoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtib29sXSRmbl9NYWRlLCBbc3RyaW5nW11dJGZuX0RlZmF1bHRzKSB7CiAgICAkZm5fZGlyID0gJGZuX0ZvbGRlci5UcmltRW5kKCdcJykKICAgIGlmICgkZm5fZGlyLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluICRmbl9EZWZhdWx0cykgeyBpZiAoJGZuX2QgLWFuZCAoJGZuX2QuVHJpbUVuZCgnXCcpICsgJ1wnKS5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZmFsc2UgfSB9CiAgICByZXR1cm4gKCRmbl9NYWRlIC1vciAoJGZuX1ZtTmFtZSAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtTmFtZSkpCn0KCiMgUmVtb3ZlcyB0aGUgZm9sZGVycyBvZiBhIG1hY2hpbmUgdGhhdCBhcmUgbGVmdCBlbXB0eSBvbmNlIGl0LCBvciBpdHMgZmlsZXMsIGFyZSBnb25lLiBUd28ga2luZHMsIGJvdGggdGhlIG1hY2hpbmUncyBvd246CiMgICAqIHRoZSBmb2xkZXJzIG5hbWVkIGJ5IGl0cyBJRCB0aGF0IEh5cGVyLVYgbWFrZXMgKGEgcmVwbGljYSdzICJIeXBlci1WIFJlcGxpY2FcVmlydHVhbCBoYXJkIGRpc2tzXDxJRD4iIGFuZCBpdHMgbGlrZSksCiMgICAgIGJlbG93IHRoZSBtYWNoaW5lJ3Mgb3duIGZvbGRlcnMsIHRoZSBob3N0J3MgZGVmYXVsdCBmb2xkZXJzIGFuZCB0aGUgZm9sZGVycyBpdHMgZmlsZXMgd2VyZSBpbjsKIyAgICogdGhlIGZvbGRlcnMgaXRzIGZpbGVzIHdlcmUgaW46IG9uZSBhIG1vdmUgbWFkZSBvciBhIHJlY29yZCBuYW1lcywgb3Igb25lIHdpdGggdGhlIG1hY2hpbmUncyBuYW1lLgojICRmbl9GaWxlcyBhcmUgZmlsZXMgb2YgdGhlIG1hY2hpbmUgdGhhdCB3ZXJlIGRlbGV0ZWQgb3IgbGVmdCBiZWhpbmQsICRmbl9Sb290cyBpdHMgZm9sZGVycyBhcyBIeXBlci1WIGhhZCB0aGVtLgpmdW5jdGlvbiBSZW1vdmUtVm1FbXB0eUZvbGRlcnMoW3N0cmluZ10kZm5fVm1OYW1lLCBbc3RyaW5nXSRmbl9WbUlkLCAkZm5fRmlsZXMsIFtzdHJpbmdbXV0kZm5fUm9vdHMsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgICRmbl9ieUlkID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0CiAgICBpZiAoJGZuX1ZtSWQgLW5lICcnKSB7CiAgICAgICAgIyBBIGZvbGRlciBuYW1lZCBieSB0aGUgSUQgc2l0cyBpbiBvbmUgb2YgdGhvc2UgSHlwZXItViBtYWtlczogdGhlIG9uZSBhYm92ZSB0aGF0IGlzIHdoZXJlIGl0cyBvdGhlcnMgYXJlLgogICAgICAgICRmbl9iYXNlcyA9IEAoQCgkZm5fUm9vdHMpICsgQCgkZm5fRGVmYXVsdHMpKQogICAgICAgIGZvcmVhY2ggKCRmbl9hdCBpbiBAKEAoJGZuX1Jvb3RzKSArIEAoJGZuX0ZpbGVzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSB8IEZvckVhY2gtT2JqZWN0IHsgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXSRfKSB9KSB8IFdoZXJlLU9iamVjdCB7ICRfIH0pKSB7CiAgICAgICAgICAgICRmbl9kaXIgPSAoW3N0cmluZ10kZm5fYXQpLlRyaW1FbmQoJ1wnKQogICAgICAgICAgICBpZiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZuX2RpcikgLW5lICRmbl9WbUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgW3ZvaWRdJGZuX2J5SWQuQWRkKCRmbl9kaXIpCiAgICAgICAgICAgICRmbl9iYXNlcyArPSBbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9kaXIpKQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fYmFzZSBpbiBAKCRmbl9iYXNlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0gfCBTZWxlY3QtT2JqZWN0IC1VbmlxdWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9yb290IGluIEAoJGZuX2Jhc2UsIChKb2luLVBhdGggJGZuX2Jhc2UgJ0h5cGVyLVYgUmVwbGljYScpKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3N1YiBpbiAoR2V0LVZtU3ViRm9sZGVyTmFtZXMpKSB7IFt2b2lkXSRmbl9ieUlkLkFkZCgoSm9pbi1QYXRoIChKb2luLVBhdGggJGZuX3Jvb3QgJGZuX3N1YikgJGZuX1ZtSWQpKSB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZm91bmQgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoR2V0LVZtS25vd25Gb2xkZXJzICRmbl9WbUlkKSkgewogICAgICAgICRmbl9kaXIgPSAoW3N0cmluZ10kZm5fay5wYXRoKS5UcmltRW5kKCdcJykKICAgICAgICBpZiAoJGZuX2RpciAtbmUgJycpIHsgJGZuX2ZvdW5kWyRmbl9kaXJdID0gKCRmbl9mb3VuZFskZm5fZGlyXSAtZXEgJHRydWUgLW9yICRmbl9rLm1hZGUgLWVxICR0cnVlKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9GaWxlcyB8IFdoZXJlLU9iamVjdCB7ICRfIH0pKSB7CiAgICAgICAgJGZuX2RpciA9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXSRmbl9mKQogICAgICAgIGlmICgkZm5fVm1JZCAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtSWQpIHsgY29udGludWUgfQogICAgICAgIGlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJ1ZpcnR1YWwgSGFyZCBEaXNrcycpIHsgJGZuX2RpciA9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fZGlyKSB9CiAgICAgICAgaWYgKCRmbl9WbU5hbWUgLW5lICcnIC1hbmQgJGZuX2RpciAtbmUgJycgLWFuZCBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtZXEgJGZuX1ZtTmFtZSAtYW5kIC1ub3QgJGZuX2ZvdW5kLkNvbnRhaW5zS2V5KCRmbl9kaXIpKSB7ICRmbl9mb3VuZFskZm5fZGlyXSA9ICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fZGlyIGluICRmbl9ieUlkKSB7IFJlbW92ZS1FbXB0eVRyZWUgJGZuX2RpciAwIH0KICAgIGZvcmVhY2ggKCRmbl9kaXIgaW4gQCgkZm5fZm91bmQuS2V5cyB8IFNvcnQtT2JqZWN0IC1Qcm9wZXJ0eSBMZW5ndGggLURlc2NlbmRpbmcpKSB7CiAgICAgICAgaWYgKC1ub3QgKFRlc3QtVm1Pd25Gb2xkZXIgJGZuX2RpciAkZm5fVm1OYW1lICRmbl9mb3VuZFskZm5fZGlyXSAkZm5fRGVmYXVsdHMpKSB7IGNvbnRpbnVlIH0KICAgICAgICBmb3JlYWNoICgkZm5fc3ViIGluIChHZXQtVm1TdWJGb2xkZXJOYW1lcykpIHsgW3ZvaWRdKFJlbW92ZS1FbXB0eUZvbGRlciAoSm9pbi1QYXRoICRmbl9kaXIgJGZuX3N1YikgJGZuX0RlZmF1bHRzKSB9CiAgICAgICAgW3ZvaWRdKFJlbW92ZS1FbXB0eUZvbGRlciAkZm5fZGlyICRmbl9EZWZhdWx0cykKICAgIH0KfQoKIyBUaGUgZm9sZGVycyBhIHJlY29yZCBrbm93cyBhcyBpdHMgdmlydHVhbCBtYWNoaW5lJ3Mgb3duOiBvbmUgaXQgbWFkZSBmb3IgdGhlIG1hY2hpbmUncyBmaWxlcyAobWFkZSksIGFuZCB0aGUgb25lcyB0aGUKIyBtYWNoaW5lIHdhcyBtb3ZlZCBvciBjb3BpZWQgZnJvbSBvciB0by4KZnVuY3Rpb24gR2V0LU9wRm9sZGVycygkZm5fRSkgewogICAgJGZuX2ZvdW5kID0gQCgpCiAgICAkZm5fbW92ZXMgPSBAKCdzdG9yYWdlX21vdmUnLCAnbWlncmF0ZV9zZW5kJywgJ21pZ3JhdGVfcmVjZWl2ZScsICdpbXBvcnRfY29weScpCiAgICBmb3JlYWNoICgkZm5fbyBpbiBAKEdldC1Qcm9wICRmbl9FICdvdXRwdXRzJykpIHsKICAgICAgICAkZm5fayA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdraW5kJykKICAgICAgICAjIEEgZm9sZGVyIG1hZGUgb24gYSBzaGFyZSBpcyBub3QgYSBmb2xkZXIgb2YgdGhpcyBjb21wdXRlcjogbm8gbGF0ZXIgY2xlYW4tdXAgaGVyZSBnb2VzIHRvIGl0LgogICAgICAgIGlmICgkZm5fayAtZXEgJ21hZGVGb2xkZXInKSB7IGlmICgtbm90IChbc3RyaW5nXSRmbl9vLnZhbHVlKS5TdGFydHNXaXRoKCdcXCcpKSB7ICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9IFtzdHJpbmddJGZuX28udmFsdWU7IG1hZGUgPSAkdHJ1ZSB9IH0gfQogICAgICAgIGVsc2VpZiAoJGZuX2sgLWVxICdmb2xkZXInIC1hbmQgJGZuX21vdmVzIC1jb250YWlucyBbc3RyaW5nXSRmbl9FLmtpbmQpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICRmYWxzZSB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQpmdW5jdGlvbiBOZXctT3BUb21ic3RvbmUoJGZuX0UpIHsKICAgICRmbl90ID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgICAgIGtpbmQgPSBbc3RyaW5nXSRmbl9FLmtpbmQKICAgICAgICBhY3Rpb24gPSBbc3RyaW5nXSRmbl9FLmFjdGlvbgogICAgICAgIHZtSWQgPSAkZm5fRS52bUlkCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXSRmbl9FLnN0YXRlCiAgICAgICAgZW5kZWRBdCA9ICRmbl9FLmVuZGVkQXQKICAgICAgICBlcG9jaCA9IFtpbnRdJGZuX0UuZXBvY2gKICAgICAgICB0b21ic3RvbmVkQXQgPSAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9sZGVycyA9IEAoR2V0LU9wRm9sZGVycyAkZm5fRSkKICAgIH0KICAgICMgQW4gaW1wb3J0IGtlZXBzIHRoZSBJRCBvZiB0aGUgbWFjaGluZSBpdCByZWdpc3RlcmVkLCBhbmQgd2hhdCBpdCBjb3BpZWQgdW5kZXIgYW5vdGhlciBJRCwgc28gYm90aCBhcmUga25vd24gYWZ0ZXIgdGhlIHJlY29yZCBnb2VzLgogICAgJGZuX2lkID0gR2V0LUltcG9ydGVkVm1JZCAkZm5fRQogICAgaWYgKCRmbl9pZCAtbmUgJycpIHsgU2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkVm1JZCcgJGZuX2lkIH0KICAgICRmbl9jb3B5ID0gR2V0LUltcG9ydGVkQ29weSAkZm5fRQogICAgaWYgKCRudWxsIC1uZSAkZm5fY29weSAtYW5kIFtzdHJpbmddJGZuX0Uuc3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IFNldC1Qcm9wICRmbl90ICdpbXBvcnRlZCcgJGZuX2NvcHkgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgLS0tLSBhIGZvbGRlciBhIHJlcXVlc3QgYXNrcyB0byBoYXZlIG1hZGUgKGNyZWF0ZUZvbGRlcik6IG9ubHkgdGhlIGxldmVscyB0aGF0IGFyZSBtaXNzaW5nLCBuZXZlciBpbiBhIHN5c3RlbSBmb2xkZXIgb3IgdGhyb3VnaCBhIGxpbmsgLS0tLQojIFdoeSBhIGZvbGRlciBvZiB0aGlzIGNvbXB1dGVyIG1heSBub3QgYmUgbWFkZSAoJycgd2hlbiBpdCBtYXkpLgpmdW5jdGlvbiBHZXQtTmV3Rm9sZGVyUmVhc29uKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWd0IDI0OCAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnQSBuZXcgZm9sZGVyIG11c3QgYmUgb24gYSBkaXNrIG9mIHRoaXMgY29tcHV0ZXIsIGFzIEQ6XEV4cG9ydHMsIGFuZCBub3QgbG9uZ2VyIHRoYW4gMjQ4IGNoYXJhY3RlcnMuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX1BhdGguU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSkgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICBpZiAoJGZuX3NlZy5FbmRzV2l0aCgnLicpIC1vciAkZm5fc2VnLkVuZHNXaXRoKCcgJykpIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBwYXJ0IHRoYXQgaXMgbm90IGEgcGxhaW4gbmFtZS4nIH0KICAgIH0KICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJ0EgZHJpdmUgcm9vdCBpcyBub3QgbWFkZS4nIH0KICAgICRmbl9kcml2ZSA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX2Jsb2NrZWQgPSBAKCgkZm5fZHJpdmUgKyAnV2luZG93cycpLCAoJGZuX2RyaXZlICsgJ1Byb2dyYW0gRmlsZXMnKSwgKCRmbl9kcml2ZSArICdQcm9ncmFtIEZpbGVzICh4ODYpJyksICgkZm5fZHJpdmUgKyAnUHJvZ3JhbURhdGEnKSkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1dpbmRvd3MnLCAnUHJvZ3JhbUZpbGVzJywgJ1Byb2dyYW1GaWxlc1g4NicsICdDb21tb25BcHBsaWNhdGlvbkRhdGEnKSkgeyAkZm5fYmxvY2tlZCArPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCRmbl9uKSB9CiAgICBmb3JlYWNoICgkZm5fYiBpbiAkZm5fYmxvY2tlZCkgewogICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkpIHsgcmV0dXJuICdBIGZvbGRlciBpcyBub3QgbWFkZSBpbiBXaW5kb3dzLCBQcm9ncmFtIEZpbGVzIG9yIFByb2dyYW1EYXRhLicgfQogICAgfQogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9mdWxsKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBsZXZlbHMgb2YgYSBmb2xkZXIgdGhhdCBhcmUgbm90IHRoZXJlLCB0aGUgaGlnaGVzdCBmaXJzdC4gQSBsZXZlbCB0aGF0IGlzIGEgZmlsZSByZWZ1c2VzLgpmdW5jdGlvbiBHZXQtTWlzc2luZ0xldmVscyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fd2FsayA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKQogICAgJGZuX21pc3NpbmcgPSBAKCkKICAgIHdoaWxlICgtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl93YWxrKSAtYW5kICRmbl93YWxrLkxlbmd0aCAtZ3QgMiAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fd2FsaykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBoYXMgdGhlIG5hbWUgb2Ygb25lIG9mIHRoZSBmb2xkZXJzLCBzbyBpdCBjYW5ub3QgYmUgbWFkZS4nIH0KICAgICAgICAkZm5fbWlzc2luZyA9IEAoJGZuX3dhbGspICsgJGZuX21pc3NpbmcKICAgICAgICAkZm5fd2FsayA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX3dhbGspCiAgICB9CiAgICByZXR1cm4gJGZuX21pc3NpbmcKfQojIFdoYXQgYSBzY3JpcHQgYXNrcyBiZWZvcmUgaXQgc3RhcnRzOiBhIG1pc3NpbmcgZm9sZGVyIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIG1hZGUuIE5vdGhpbmcgaXMgbWFkZSBoZXJlLgpmdW5jdGlvbiBBc3NlcnQtTmV3Rm9sZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtTmV3Rm9sZGVyUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQogICAgJG51bGwgPSBAKEdldC1NaXNzaW5nTGV2ZWxzICRmbl9QYXRoKQp9CiMgTWFrZXMgYSByZXF1ZXN0ZWQgZm9sZGVyIGxldmVsIGJ5IGxldmVsLiBFdmVyeSBsZXZlbCBpcyB3cml0dGVuIGRvd24gKG1hZGVGb2xkZXIpIGJlZm9yZSBpdCBpcyBtYWRlLCBzbyB0aGF0IGEgUm9sbCBiYWNrIGFuZCBhIGxhdGVyCiMgY2xlYW4tdXAgY2FuIHRha2UgaXQgYXdheSBhZ2FpbiB3aGlsZSBpdCBpcyBlbXB0eS4gQSBzaGFyZSdzIGZvbGRlciBpcyBjaGVja2VkIGJ5IGl0cyBjYWxsZXIsIHdoaWNoIG9wZW5lZCB0aGUgc2hhcmUuCmZ1bmN0aW9uIE5ldy1SZXF1ZXN0ZWRGb2xkZXIoJGZuX0UsIFtzdHJpbmddJGZuX1BhdGgsIFtpbnRdJGZuX1N0ZXApIHsKICAgICRmbl9sb2NhbCA9IC1ub3QgJGZuX1BhdGguU3RhcnRzV2l0aCgnXFwnKQogICAgaWYgKCRmbl9sb2NhbCkgeyAkZm5fd2h5ID0gR2V0LU5ld0ZvbGRlclJlYXNvbiAkZm5fUGF0aDsgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0gfQogICAgJGZuX2xldmVscyA9IEAoR2V0LU1pc3NpbmdMZXZlbHMgJGZuX1BhdGgpCiAgICBpZiAoJGZuX2xldmVscy5Db3VudCAtZXEgMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2xldmVsIGluICRmbl9sZXZlbHMpIHsKICAgICAgICBpZiAoQCgkZm5fRS5vdXRwdXRzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnZhbHVlIC1lcSAkZm5fbGV2ZWwgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkuQ291bnQgLWVxIDApIHsgJG51bGwgPSBBZGQtT3BPdXRwdXQgJGZuX0UgJ21hZGVGb2xkZXInICRmbl9sZXZlbCAkZm5fU3RlcCAkZmFsc2UgJG51bGwgfQogICAgfQogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJGZuX0UgJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbGV2ZWwgaW4gJGZuX2xldmVscykgewogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2xldmVsKQogICAgICAgIGlmICgkZm5fbG9jYWwgLWFuZCAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX2xldmVsKSkgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQp9CiMgVGhlIGZvbGRlcnMgYW4gb3BlcmF0aW9uIG1hZGUgZ28gd2hlbiBpdCBkaWQgbm90IHN1Y2NlZWQsIGVhY2ggb25seSB3aGlsZSBpdCBob2xkcyBub3RoaW5nLCBkZWVwZXN0IGZpcnN0LgpmdW5jdGlvbiBSZW1vdmUtTWFkZUZvbGRlcnMoJGZuX0UpIHsKICAgICRmbl9tYWRlID0gQChAKCRmbl9FLm91dHB1dHMpIHwgV2hlcmUtT2JqZWN0IHsgJG51bGwgLW5lICRfIC1hbmQgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkKICAgIGZvcmVhY2ggKCRmbl9vIGluIEAoJGZuX21hZGUgfCBTb3J0LU9iamVjdCAtUHJvcGVydHkgeyAoW3N0cmluZ10kXy52YWx1ZSkuTGVuZ3RoIH0gLURlc2NlbmRpbmcpKSB7CiAgICAgICAgJGZuX2RpciA9IFtzdHJpbmddJGZuX28udmFsdWUKICAgICAgICBpZiAoJGZuX2Rpci5TdGFydHNXaXRoKCdcXCcpKSB7CiAgICAgICAgICAgICMgQSBzaGFyZSdzIGZvbGRlciBpcyB0YWtlbiBhd2F5IGJ5IHRoZSB0cmFuc2ZlciBwYWNrYWdlLCB3aG9zZSBzdGVwcyBmaWxlIGlzIGxvYWRlZCBmb3IgdGhlIG9wZXJhdGlvbnMgdGhhdCBtYWtlIG9uZS4KICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgUmVtb3ZlLVR4RW1wdHlGb2xkZXIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7IFJlbW92ZS1UeEVtcHR5Rm9sZGVyICRmbl9kaXIgfQogICAgICAgIH0gZWxzZSB7CiAgICAgICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgJGZuX2RpcgogICAgICAgIH0KICAgIH0KfQoKIyAtLS0tIHdoYXQgYW4gaW1wb3J0IHdpdGggYSBuZXcgSUQgbGVhdmVzIG9mIHRoZSBleHBvcnQgaXQgY29waWVkIC0tLS0KIyBUaGUgU0hBLTI1NiBvZiBhIGZpbGUsIHJlYWQgaW4gbGFyZ2UgYmxvY2tzOiBHZXQtRmlsZUhhc2ggcmVhZHMgNCBLQiBhdCBhIHRpbWUsIGFuZCBpbiBhIHJ1bm5lciB0YXNrIHRvb2sgb3ZlciAxNiBtaW51dGVzIGZvciBhIDQgR0IgZGlzawojIG9uIHRoZSBsYWIgaG9zdDsgdGhpcyB0b29rIHVuZGVyIDIgKDIwMjYtMTItMjYpLgpmdW5jdGlvbiBHZXQtVHhTaGEyNTYoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3N0cmVhbSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkZpbGVTdHJlYW0oJGZuX1BhdGgsIFtTeXN0ZW0uSU8uRmlsZU1vZGVdOjpPcGVuLCBbU3lzdGVtLklPLkZpbGVBY2Nlc3NdOjpSZWFkLCBbU3lzdGVtLklPLkZpbGVTaGFyZV06OlJlYWQsIDQxOTQzMDQsIFtTeXN0ZW0uSU8uRmlsZU9wdGlvbnNdOjpTZXF1ZW50aWFsU2NhbikKICAgIHRyeSB7CiAgICAgICAgJGZuX3NoYSA9IFtTeXN0ZW0uU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX2Jsb2NrID0gTmV3LU9iamVjdCBieXRlW10gNDE5NDMwNAogICAgICAgICAgICB3aGlsZSAoKCRmbl9uID0gJGZuX3N0cmVhbS5SZWFkKCRmbl9ibG9jaywgMCwgJGZuX2Jsb2NrLkxlbmd0aCkpIC1ndCAwKSB7ICRudWxsID0gJGZuX3NoYS5UcmFuc2Zvcm1CbG9jaygkZm5fYmxvY2ssIDAsICRmbl9uLCAkbnVsbCwgMCkgfQogICAgICAgICAgICAkbnVsbCA9ICRmbl9zaGEuVHJhbnNmb3JtRmluYWxCbG9jaygkZm5fYmxvY2ssIDAsIDApCiAgICAgICAgICAgIHJldHVybiAoW1N5c3RlbS5CaXRDb252ZXJ0ZXJdOjpUb1N0cmluZygkZm5fc2hhLkhhc2gpIC1yZXBsYWNlICctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIH0gZmluYWxseSB7ICRmbl9zaGEuRGlzcG9zZSgpIH0KICAgIH0gZmluYWxseSB7ICRmbl9zdHJlYW0uRGlzcG9zZSgpIH0KfQojIFRoZSBJRCBvZiB0aGUgdmlydHVhbCBtYWNoaW5lIGFuIGltcG9ydCByZWNvcmQgcmVnaXN0ZXJlZCwgb3IgJycuCmZ1bmN0aW9uIEdldC1JbXBvcnRlZFZtSWQoJGZuX0UpIHsKICAgIGlmIChAKCdpbXBvcnQnLCAnaW1wb3J0X2NvcHknKSAtbm90Y29udGFpbnMgW3N0cmluZ10kZm5fRS5raW5kKSB7IHJldHVybiAnJyB9CiAgICBmb3JlYWNoICgkZm5fbyBpbiBAKEdldC1Qcm9wICRmbl9FICdvdXRwdXRzJykpIHsgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdraW5kJykgLWVxICd2bScpIHsgcmV0dXJuIFtzdHJpbmddJGZuX28udmFsdWUgfSB9CiAgICByZXR1cm4gJycKfQojIFdoYXQgYW4gaW1wb3J0IHdpdGggYSBjb3B5IGFuZCBhIG5ldyBJRCBjb3BpZWQgdW5kZXIgdGhlIGV4cG9ydGVkIG1hY2hpbmUncyBJRCwgYXMgaXRzIHJlY29yZCBrZWVwcyBpdDoge3ZtSWQgKHRoZSBuZXcgb25lKSwgbmFtZSwgcm9vdCwKIyBmaWxlc307ICRudWxsIGZvciBhbnl0aGluZyBlbHNlLiBPbmx5IGNvbmZpZ3VyYXRpb24sIGd1ZXN0IHN0YXRlIGFuZCBydW50aW1lIHN0YXRlIGZpbGVzIG9mIHRoZSBleHBvcnQncyBtYW5pZmVzdCBhcmUgaW4gaXQuCmZ1bmN0aW9uIEdldC1JbXBvcnRlZENvcHkoJGZuX0UpIHsKICAgIGlmIChbc3RyaW5nXSRmbl9FLmtpbmQgLW5lICdpbXBvcnRfY29weScgLW9yIFtzdHJpbmddKEdldC1Qcm9wIChHZXQtUHJvcCAkZm5fRSAncGFyYW1zJykgJ21vZGUnKSAtbmUgJ25ld0lkJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2lkID0gR2V0LUltcG9ydGVkVm1JZCAkZm5fRQogICAgJGZuX3Jvb3QgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRS5wYXJhbXMgJ2ZpbmFsJykKICAgIGlmICgkZm5faWQgLWVxICcnIC1vciAkZm5fcm9vdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LVByb3AgJGZuX0UucGFyYW1zICdmaWxlcycgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXShHZXQtUHJvcCAkXyAncGF0aCcpIC1tYXRjaCAnXihWaXJ0dWFsIE1hY2hpbmVzfFNuYXBzaG90cylcXFteXFxdK1wuKHZtY3h8dm1yc3x2bWdzfHZzdnxiaW4pJCcgfSkKICAgIGlmICgkZm5fZmlsZXMuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgdm1JZCA9ICRmbl9pZDsgbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9FLnBhcmFtcyAndm1OYW1lJyk7IHJvb3QgPSAkZm5fcm9vdDsgZmlsZXMgPSAkZm5fZmlsZXMgfQp9CiMgVGhlIGZpbmlzaGVkIGltcG9ydHMgdGhpcyBob3N0IHJlbWVtYmVycywgZnJvbSBpdHMgcmVjb3JkcyBhbmQgZnJvbSB0aGUgdG9tYnN0b25lcyBvZiBvbGQgb25lczoge29wSWQsIGNvcHl9LgpmdW5jdGlvbiBHZXQtSW1wb3J0ZWRDb3BpZXMgewogICAgJGZuX2ZvdW5kID0gQCgpCiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZm5fZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX2lkIH0gY2F0Y2ggeyAkZm5fZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lIC1vciBbc3RyaW5nXSRmbl9lLnN0YXRlIC1uZSAnc3VjY2VlZGVkJykgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2NvcHkgPSBHZXQtSW1wb3J0ZWRDb3B5ICRmbl9lCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fY29weSkgeyAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IG9wSWQgPSAkZm5faWQ7IGNvcHkgPSAkZm5fY29weSB9IH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUb21ic3RvbmVzJykpIHsKICAgICAgICAkZm5fdCA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX3QgPSBSZWFkLU9wSnNvbiAoJ1RvbWJzdG9uZXNcJyArICRmbl9pZCkgJ3RvbWJzdG9uZScgfSBjYXRjaCB7ICRmbl90ID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3QgLWFuZCAkbnVsbCAtbmUgKEdldC1Qcm9wICRmbl90ICdpbXBvcnRlZCcpKSB7ICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdQHsgb3BJZCA9ICRmbl9pZDsgY29weSA9ICRmbl90LmltcG9ydGVkIH0gfQogICAgfQogICAgcmV0dXJuICRmbl9mb3VuZAp9CiMgV2hpY2ggb2YgdGhvc2UgY29waWVkIGZpbGVzIGFyZSBzdGlsbCB0aGVyZSBhbmQgYXJlIG5vYm9keSdzOiB7aW5kZXgsIHBhdGgsIHNpemV9LiBBIGZpbGUgaXMgb25lIG9ubHkgd2hlbiBpdCBpcyBzdGlsbCB3aGF0IHdhcyBjb3BpZWQKIyAoc2l6ZSBhbmQgU0hBLTI1NiksIGluIHRoZSBmb2xkZXIgdGhlIGltcG9ydCBtYWRlLCBuYW1lZCBieSBhbiBJRCB0aGF0IGlzIG5laXRoZXIgdGhlIG5ldyBtYWNoaW5lJ3Mgbm9yIG9uZSBvZiBpdHMgY2hlY2twb2ludHMnLCBhbmQgbm90CiMgbmFtZWQgYnkgYW55IG9mIGl0cyBzZXR0aW5ncy4gTm90aGluZyBpcyBvbmUgd2hpbGUgYW5vdGhlciBtYWNoaW5lIHVzZXMgdGhlIGZvbGRlciwgb3Igd2hpbGUgSHlwZXItViBjYW5ub3QgYmUgcmVhZC4KZnVuY3Rpb24gR2V0LUltcG9ydFN0cmF5cygkZm5fQ29weSkgewogICAgJGZuX3Jvb3QgPSAoW3N0cmluZ10kZm5fQ29weS5yb290KS5UcmltRW5kKCdcJykKICAgIGlmICgkZm5fcm9vdCAtZXEgJycgLW9yIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3Jvb3QgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIEAoKSB9CiAgICAkZm5faWQgPSAoW3N0cmluZ10kZm5fQ29weS52bUlkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9rZWVwID0gQHsgJGZuX2lkID0gJHRydWUgfQogICAgJGZuX25hbWVkID0gQHt9CiAgICB0cnkgewogICAgICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQCgpCiAgICAgICAgJGZuX3RvcCA9ICRmbl9yb290LlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fZnUuUm9vdHMuS2V5cykpIHsKICAgICAgICAgICAgaWYgKCgkZm5fa2V5IC1lcSAkZm5fdG9wIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX3RvcCArICdcJykpIC1hbmQgW3N0cmluZ10kZm5fZnUuUm9vdHNbJGZuX2tleV0ub3duZXIgLW5lICRmbl9pZCkgeyByZXR1cm4gQCgpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0gLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoQ29udmVydFRvLUd1aWRUZXh0ICRfLklkKSAtZXEgJGZuX2lkIH0pKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTdG9wKSkgeyAkZm5fa2VlcFsoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKV0gPSAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX3NldCAnVmlydHVhbFN5c3RlbUlkZW50aWZpZXInKSkuVG9Mb3dlckludmFyaWFudCgpIC1uZSAkZm5faWQpIHsgY29udGludWUgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fcHJvcCBpbiAkZm5fc2V0LlBTT2JqZWN0LlByb3BlcnRpZXMpIHsKICAgICAgICAgICAgICAgICRmbl90ZXh0ID0gW3N0cmluZ10kZm5fcHJvcC5WYWx1ZQogICAgICAgICAgICAgICAgaWYgKCRmbl90ZXh0IC1tYXRjaCAnXC4odm1jeHx2bXJzfHZtZ3N8dnN2fGJpbikkJykgeyAkZm5fbmFtZWRbKCRmbl90ZXh0IC1zcGxpdCAnXFwnKVstMV0uVG9Mb3dlckludmFyaWFudCgpXSA9ICR0cnVlIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gQCgpIH0KICAgICRmbl9mb3VuZCA9IEAoKQogICAgJGZuX2luZGV4ID0gLTEKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0NvcHkuZmlsZXMpKSB7CiAgICAgICAgJGZuX2luZGV4KysKICAgICAgICAkZm5fcGFydHMgPSAoW3N0cmluZ10kZm5fZi5wYXRoKS5TcGxpdChbY2hhcltdXUAoJ1wnKSkKICAgICAgICAkZm5fbGVhZiA9IFtzdHJpbmddJGZuX3BhcnRzWyRmbl9wYXJ0cy5Db3VudCAtIDFdCiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgoJGZuX2xlYWYgLXJlcGxhY2UgJ1wuW14uXSokJywgJycpLCBbcmVmXSRmbl9nKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9rZWVwLkNvbnRhaW5zS2V5KCRmbl9nLlRvU3RyaW5nKCkpIC1vciAkZm5fbmFtZWQuQ29udGFpbnNLZXkoJGZuX2xlYWYuVG9Mb3dlckludmFyaWFudCgpKSkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3BhdGggPSBKb2luLVBhdGggJGZuX3Jvb3QgKFtzdHJpbmddJGZuX2YucGF0aCkKICAgICAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgLW9yIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fcGF0aCkgLW9yIChHZXQtUGF0aFJlYXNvbiAkZm5fcGF0aCAkdHJ1ZSkgLW5lICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fc2l6ZSA9IFtsb25nXShbU3lzdGVtLklPLkZpbGVJbmZvXSRmbl9wYXRoKS5MZW5ndGgKICAgICAgICAgICAgaWYgKCRmbl9zaXplIC1uZSBbbG9uZ10kZm5fZi5zaXplIC1vciAoR2V0LVR4U2hhMjU2ICRmbl9wYXRoKSAtbmUgW3N0cmluZ10kZm5fZi5zaGEyNTYpIHsgY29udGludWUgfQogICAgICAgIH0gY2F0Y2ggeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1AeyBpbmRleCA9ICRmbl9pbmRleDsgcGF0aCA9ICRmbl9wYXRoOyBzaXplID0gJGZuX3NpemUgfQogICAgfQogICAgcmV0dXJuICRmbl9mb3VuZAp9CiMgRGVsZXRlcyB3aGF0IEdldC1JbXBvcnRTdHJheXMgbmFtZXMgKGFsbCBvZiBpdCwgb3IgdGhlIG9uZSBhdCAkZm5fT25seSkgYW5kIHJldHVybnMgdGhlIHBhdGhzIHRoYXQgd2VudC4gQSBmaWxlIEh5cGVyLVYgaG9sZHMgb3BlbiBzdGF5cy4KIyBUaGV5IGNhcnJ5IHRoZSBleHBvcnRlZCBtYWNoaW5lJ3MgSUQsIHdoaWNoIHRoZSBzZXJ2ZXIgbWF5IGxpc3QgYXMgcmVnaXN0ZXJlZCBlbHNld2hlcmUsIHNvIFJlbW92ZS1GaWxlU2FmZWx5IHdvdWxkIGtlZXAgZXZlcnkgb25lLgpmdW5jdGlvbiBSZW1vdmUtSW1wb3J0U3RyYXlzKCRmbl9Db3B5LCBbaW50XSRmbl9Pbmx5ID0gLTEpIHsKICAgICRmbl9nb25lID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1JbXBvcnRTdHJheXMgJGZuX0NvcHkpKSB7CiAgICAgICAgaWYgKCRmbl9Pbmx5IC1nZSAwIC1hbmQgW2ludF0kZm5fcy5pbmRleCAtbmUgJGZuX09ubHkpIHsgY29udGludWUgfQogICAgICAgIHRyeSB7IFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZShbc3RyaW5nXSRmbl9zLnBhdGgpOyAkZm5fZ29uZSArPSBbc3RyaW5nXSRmbl9zLnBhdGggfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgfQogICAgcmV0dXJuICRmbl9nb25lCn0KCiMgLS0tLSBpcyBhIHJlc3RhcnQgb3Igc2h1dGRvd24gY291bnRpbmcgZG93biBvbiB0aGlzIGNvbXB1dGVyIChldmVudCAxMDc0IHNpbmNlIHRoZSBsYXN0IGJvb3QpIC0tLS0KZnVuY3Rpb24gVGVzdC1SZXN0YXJ0UGVuZGluZyB7CiAgICB0cnkgewogICAgICAgICRmbl9ib290ID0gR2V0LUhvc3RCb290VGltZQogICAgICAgICRmbl9ldiA9IEAoR2V0LVdpbkV2ZW50IC1GaWx0ZXJIYXNodGFibGUgQHsgTG9nTmFtZSA9ICdTeXN0ZW0nOyBJZCA9IDEwNzQ7IFN0YXJ0VGltZSA9ICRmbl9ib290IH0gLU1heEV2ZW50cyAxIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgICAgIGlmICgkZm5fZXYuQ291bnQgLWVxIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgIyBXaW5kb3dzIGtlZXBzIG5vIGFib3J0IGV2ZW50IHRoYXQgaXMga25vd24gYnkgbnVtYmVyIGhlcmUsIHNvIGEgcmVxdWVzdCBvZiB0aGUgbGFzdCAxMCBtaW51dGVzIGNvdW50cyBhcyBjb3VudGluZyBkb3duLgogICAgICAgIHJldHVybiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9ldlswXS5UaW1lQ3JlYXRlZC5Ub1VuaXZlcnNhbFRpbWUoKSkuVG90YWxNaW51dGVzIC1sdCAxMCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQoKIyAtLS0tIGpvYnM6IGV2ZXJ5IFZNTVMgam9iIGNsYXNzIGlzIHJlYWQgdGhyb3VnaCBDSU1fQ29uY3JldGVKb2IgKE1zdm1fQ29uY3JldGVKb2IsIE1zdm1fU3RvcmFnZUpvYiwgTXN2bV9NaWdyYXRpb25Kb2IgYW5kIHRoZSByZXN0KSAtLS0tCmZ1bmN0aW9uIENvbnZlcnRUby1Kb2JTdGF0ZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMiB7IHJldHVybiAnbmV3JyB9CiAgICAgICAgMyB7IHJldHVybiAnc3RhcnRpbmcnIH0KICAgICAgICA0IHsgcmV0dXJuICdydW5uaW5nJyB9CiAgICAgICAgNSB7IHJldHVybiAnc3VzcGVuZGVkJyB9CiAgICAgICAgNiB7IHJldHVybiAnc2h1dHRpbmdfZG93bicgfQogICAgICAgIDcgeyByZXR1cm4gJ2NvbXBsZXRlZCcgfQogICAgICAgIDggeyByZXR1cm4gJ3Rlcm1pbmF0ZWQnIH0KICAgICAgICA5IHsgcmV0dXJuICdraWxsZWQnIH0KICAgICAgICAxMCB7IHJldHVybiAnZXhjZXB0aW9uJyB9CiAgICAgICAgMTEgeyByZXR1cm4gJ3NlcnZpY2UnIH0KICAgIH0KICAgIHJldHVybiAndW5rbm93bicKfQojIFdpbmRvd3MgcmVtb3ZlcyBhIGZpbmlzaGVkIGpvYiBhYm91dCBmaXZlIG1pbnV0ZXMgYWZ0ZXIgaXQgZW5kcyAoVGltZUJlZm9yZVJlbW92YWwgaXMgMDA6MDU6MDAgb24gZXZlcnkgam9iIHNlZW4pLCBzbyB0aGUgaG91cgojIGtlcHQgaGVyZSBpcyBvbmx5IGEgY2VpbGluZzogbm90aGluZyBvbGRlciB0aGFuIHRoYXQgaXMgZXZlciB0aGVyZS4gQSBmaW5pc2hlZCBvcGVyYXRpb24ncyBqb2JzIGFyZSBpbiBpdHMgam91cm5hbCByZWNvcmQuCmZ1bmN0aW9uIEdldC1Kb2JSb3dzIHsKICAgICRmbl9jdXRvZmYgPSAoR2V0LURhdGUpLkFkZEhvdXJzKC0xKQogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fc3RhdGUgPSBDb252ZXJ0VG8tSm9iU3RhdGUgKFtpbnRdJGZuX2ouSm9iU3RhdGUpCiAgICAgICAgJGZuX2NoYW5nZWQgPSAkZm5fai5UaW1lT2ZMYXN0U3RhdGVDaGFuZ2UKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9jaGFuZ2VkKSB7ICRmbl9jaGFuZ2VkID0gJGZuX2ouU3RhcnRUaW1lIH0KICAgICAgICAkZm5fZW5kZWQgPSAoJGZuX3N0YXRlIC1uZSAnbmV3JyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N0YXJ0aW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3J1bm5pbmcnIC1hbmQgJGZuX3N0YXRlIC1uZSAnc3VzcGVuZGVkJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3NodXR0aW5nX2Rvd24nKQogICAgICAgIGlmICgkZm5fZW5kZWQgLWFuZCAoJG51bGwgLWVxICRmbl9jaGFuZ2VkIC1vciAoW2RhdGV0aW1lXSRmbl9jaGFuZ2VkKSAtbHQgJGZuX2N1dG9mZikpIHsgY29udGludWUgfQogICAgICAgICRmbl92bUlkID0gJycKICAgICAgICAkZm5fdm1OYW1lID0gJycKICAgICAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9qIC1Bc3NvY2lhdGlvbiBNc3ZtX0FmZmVjdGVkSm9iRWxlbWVudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nIC1hbmQgW2d1aWRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9hLk5hbWUsIFtyZWZdJGZuX2cpKSB7CiAgICAgICAgICAgICAgICAkZm5fdm1JZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAgICAgICAgICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9hLkVsZW1lbnROYW1lCiAgICAgICAgICAgICAgICBicmVhawogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRmbl9zdGFydGVkID0gJGZuX2ouU3RhcnRUaW1lCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCkgeyAkZm5fc3RhcnRlZCA9ICRmbl9qLlRpbWVTdWJtaXR0ZWQgfQogICAgICAgICRmbl9yb3dzICs9IFtvcmRlcmVkXUB7CiAgICAgICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgaW5zdGFuY2VJZCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICAgICB0eXBlID0gW3N0cmluZ10kZm5fai5FbGVtZW50TmFtZQogICAgICAgICAgICB0eXBlQ29kZSA9IFtpbnRdJGZuX2ouSm9iVHlwZQogICAgICAgICAgICB2bUlkID0gJGZuX3ZtSWQKICAgICAgICAgICAgdm1OYW1lID0gJGZuX3ZtTmFtZQogICAgICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICAgICAgc3RhdGUgPSAkZm5fc3RhdGUKICAgICAgICAgICAgc3RhcnRlZCA9IEdldC1VdGNUZXh0ICRmbl9zdGFydGVkCiAgICAgICAgICAgIGVycm9yQ29kZSA9IFtpbnRdJGZuX2ouRXJyb3JDb2RlCiAgICAgICAgICAgIG1lc3NhZ2UgPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQojIE9uZSBqb2IgYnkgaXRzIEluc3RhbmNlSUQgKGFueSBjYXNlKSwgdGhyb3VnaCB0aGUgYmFzZSBjbGFzczsgJG51bGwgd2hlbiB0aGVyZSBpcyBub25lLgpmdW5jdGlvbiBHZXQtSm9iQnlJZChbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgaWYgKCRmbl9Kb2JJZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRCkuRXF1YWxzKCRmbl9Kb2JJZCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICRmbl9qIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgV2hhdCB0aGUgam91cm5hbCBrZWVwcyBvZiBhIGpvYiByZWFkIGJ5IElEOiB7Zm91bmQsIGpvYlN0YXRlLCBwZXJjZW50LCBlcnJvckNvZGUsIGVycm9yRGVzY3JpcHRpb24sIHJlYWRBdH0uCmZ1bmN0aW9uIFJlYWQtSm9iSW5mbyhbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgJGZuX2ogPSBHZXQtSm9iQnlJZCAkZm5fSm9iSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2opIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGZvdW5kID0gJHRydWUKICAgICAgICBqb2JTdGF0ZSA9IFtpbnRdJGZuX2ouSm9iU3RhdGUKICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgIGVycm9yRGVzY3JpcHRpb24gPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICByZWFkQXQgPSAoR2V0LU5vd1RleHQpCiAgICB9Cn0KIyBBIGpvYiB0aGF0IGlzIHN0aWxsIGdvaW5nOiBuZXcsIHN0YXJ0aW5nLCBydW5uaW5nLCBzdXNwZW5kZWQgb3Igc2h1dHRpbmcgZG93bi4KZnVuY3Rpb24gVGVzdC1Kb2JBY3RpdmUoW2ludF0kZm5fU3RhdGUpIHsgcmV0dXJuICgkZm5fU3RhdGUgLWdlIDIgLWFuZCAkZm5fU3RhdGUgLWxlIDYpIH0KCiMgLS0tLSB0aGUgdHdvIGhvc3RzIG9mIGEgcGFpciAoQURSLTAxMTUgc2VjdGlvbiAxLjIpOiB3aGF0IGEgcmVjZWl2ZSB3YWl0cyBmb3IsIGFuZCBhIHNlbmQncyBtaWdyYXRpb24gam9iIGZvdW5kIGFnYWluIC0tLS0KIyBBIEdVSUQgaW4gaXRzIGNhbm9uaWNhbCBsb3dlci1jYXNlIGZvcm0gd2l0aG91dCBicmFjZXMsIG9yICcnIHdoZW4gaXQgaXMgbm9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVBsYWluR3VpZCgkZm5fdikgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoJG51bGwgLWVxICRmbl92IC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLlRyaW0oJ3snLCAnfScpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICRmbl9nLlRvU3RyaW5nKCkKfQojIFRydWUgd2hlbiB0aGUgcGF0aCBpcyB0aGUgZm9sZGVyIG9yIGFueXRoaW5nIHVuZGVyIGl0IChib3RoIG1hZGUgZnVsbCBmaXJzdDsgYSBwYXRoIHRoYXQgY2Fubm90IGJlIG1hZGUgZnVsbCBpcyBub3QgaW5zaWRlKS4KZnVuY3Rpb24gVGVzdC1QYXRoSW5zaWRlKFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSAtb3IgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgICAgICRmbl9iYXNlID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX0ZvbGRlcikuVHJpbUVuZCgnXCcpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gKCRmbl9mdWxsLkVxdWFscygkZm5fYmFzZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2Jhc2UgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKQp9CiMgQSBWTSBieSBpdHMgSUQgYXMgSHlwZXItVidzIFdNSSBzaG93cyBpdCBhdCB0aGlzIG1vbWVudDoge3N0YXR1c2VzIChPcGVyYXRpb25hbFN0YXR1cyksIGVuYWJsZWRTdGF0ZSwgcm9vdCAod2hlcmUgaXRzIGNvbmZpZ3VyYXRpb24gaXMpfSwKIyBvciAkbnVsbCB3aGVuIHRoaXMgaG9zdCBoYXMgbm8gc3VjaCBWTS4gTmV2ZXIgZnJvbSBHZXQtVk06IGluIGEgcHJvY2VzcyB0aGF0IGxpdmVzIG9uICh0aGUgcnVubmVyKSwgR2V0LVZNIGhhbmRzIGJhY2sgdGhlIG9iamVjdCBpdCBtYWRlCiMgYmVmb3JlLCBhbmQgYSBWTSB0aGF0IGFycml2ZWQgZHVyaW5nIGEgbW92ZSBrZXB0ICJtaWdyYXRpbmciIHRoZXJlIGZvciBnb29kIChzZWVuIG9uIHRoZSBsYWIsIFczLTMpOyBNc3ZtX0NvbXB1dGVyU3lzdGVtIGlzIHJlYWQgYW5ldy4KZnVuY3Rpb24gR2V0LVZtQ2ltTm93KFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fY3MgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRfICdOYW1lJykpIC1lcSAkZm5faWQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9yb290ID0gJycKICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX3NldCAnVmlydHVhbFN5c3RlbUlkZW50aWZpZXInKSkgLWVxICRmbl9pZCkgeyAkZm5fcm9vdCA9IEdldC1UZXh0ICRmbl9zZXQgJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcgfQogICAgfQogICAgJGZuX3N0YXR1c2VzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fdiBpbiBAKEdldC1Qcm9wICRmbl9jc1swXSAnT3BlcmF0aW9uYWxTdGF0dXMnKSkgeyBpZiAoJG51bGwgLW5lICRmbl92KSB7ICRmbl9zdGF0dXNlcyArPSBbaW50XSRmbl92IH0gfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBzdGF0dXNlcyA9ICRmbl9zdGF0dXNlczsgZW5hYmxlZFN0YXRlID0gW2ludF0oR2V0LVByb3AgJGZuX2NzWzBdICdFbmFibGVkU3RhdGUnKTsgcm9vdCA9ICRmbl9yb290IH0KfQojIFRoZSBhd2FpdCBzdGVwIG9mIGEgcmVjZWl2ZTogJ2RvbmUnIHdoZW4gYSBWTSB3aXRoIHRoaXMgSUQgaXMgcmVnaXN0ZXJlZCBvbiB0aGlzIGhvc3QgYW5kIHNldHRsZWQgKG5vIHNlY29uZGFyeSBzdGF0dXM6IEh5cGVyLVYgaXMgbm90CiMgd29ya2luZyBvbiBpdCksIGFuZCBpdHMgY29uZmlndXJhdGlvbiBpcyBpbiB0aGUgZm9sZGVyIHRoZSByZWNlaXZlIG1hZGU7ICdub3Rkb25lJyBvdGhlcndpc2U6IG5vdCB0aGVyZSB5ZXQsIHN0aWxsIGFycml2aW5nLCBvciBzb21ld2hlcmUKIyBlbHNlLiBJdCBvbmx5IHJlYWRzLgpmdW5jdGlvbiBUZXN0LVZtUmVnaXN0ZXJlZEhlcmUoW3N0cmluZ10kZm5fVm1JZCwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICAkZm5fbm93ID0gR2V0LVZtQ2ltTm93ICRmbl9WbUlkCiAgICBpZiAoJG51bGwgLWVxICRmbl9ub3cpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9ub3cuc3RhdHVzZXMpKSB7IGlmICgkZm5fcyAtZ2UgMzI3NjgpIHsgcmV0dXJuICdub3Rkb25lJyB9IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGhJbnNpZGUgKFtzdHJpbmddJGZuX25vdy5yb290KSAkZm5fRm9sZGVyKSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIHJldHVybiAnZG9uZScKfQojIFRydWUgd2hlbiB0aGlzIGhvc3QgaGFzIHRoZSBWTSwgcmVnaXN0ZXJlZCBvciBwbGFubmVkIChhIFZNIEh5cGVyLVYgaXMgc3RpbGwgYnJpbmdpbmcgaW4gaXMgcGxhbm5lZCBmaXJzdCk6IGEgcmVjZWl2ZSBpcyB0aGVuIG5ldmVyCiMgcmVsZWFzZWQgKHZtX2Fycml2ZWQpLgpmdW5jdGlvbiBUZXN0LVZtSGVyZU9yUGxhbm5lZChbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgkbnVsbCAtbmUgKEdldC1WbUNpbU5vdyAkZm5faWQpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZm5fcGNzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX3BjcyAnTmFtZScpKSAtZXEgJGZuX2lkKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBUaGUgVk0gYSBtaWdyYXRpb24gam9iIG1vdmVzOiBpdHMgVmlydHVhbFN5c3RlbU5hbWUsIGVsc2UgdGhlIGNvbXB1dGVyIHN5c3RlbSB0aGUgam9iIG5hbWVzIGFzIGFmZmVjdGVkOyAnJyB3aGVuIG5laXRoZXIgc2F5cy4KZnVuY3Rpb24gR2V0LU1pZ3JhdGlvbkpvYlZtKCRmbl9KKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fSiAnVmlydHVhbFN5c3RlbU5hbWUnKQogICAgaWYgKCRmbl9pZCAtbmUgJycpIHsgcmV0dXJuICRmbl9pZCB9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9KIC1Bc3NvY2lhdGlvbiBNc3ZtX0FmZmVjdGVkSm9iRWxlbWVudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJykgeyByZXR1cm4gKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9hICdOYW1lJykpIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIEluc3RhbmNlSUQgb2YgdGhlIG5ld2VzdCBtaWdyYXRpb24gam9iIChNc3ZtX01pZ3JhdGlvbkpvYikgb2YgdGhpcyBWTSBzdWJtaXR0ZWQgYXQgb3IgYWZ0ZXIgJGZuX0FmdGVyLCBvciAkbnVsbC4gJGZuX0FmdGVyIGlzIHRoZSBzdGVwJ3MKIyBzdGFydGluZ0F0LCB3aGljaCB0aGUgam91cm5hbCBmbHVzaGVkIGJlZm9yZSBhbnl0aGluZyB3YXMgc3RhcnRlZCwgc28gYSBqb2IgZm91bmQgaGVyZSBpcyB0aGUgc3RlcCdzIG93biAodGhlIGNvbnRyYWN0J3MgbG9zdC1JRCBydWxlKS4KIyBIeXBlci1WIGdpdmVzIFRpbWVTdWJtaXR0ZWQgaW4gd2hvbGUgc2Vjb25kcyAoYSBqb2Igc3VibWl0dGVkIDAuNCBzIGFmdGVyIHN0YXJ0aW5nQXQgc2hvd3MgdGhlIHNlY29uZCBiZWZvcmUgaXQpLCBzbyB0aGUgdHdvIGFyZQojIGNvbXBhcmVkIHRvIHRoZSBzZWNvbmQuIEEgc3RlcCB1c2VzIGl0IGluIGl0cyBGaW5kLVN0ZXAgZnVuY3Rpb247IHRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoZSBqb2IgYnkgdGhhdCBJRCBhbmQgbmV2ZXIgc3RhcnRzIGEgc2Vjb25kIG9uZS4KZnVuY3Rpb24gRmluZC1NaWdyYXRpb25Kb2IoW3N0cmluZ10kZm5fVm1JZCwgJGZuX0FmdGVyKSB7CiAgICAkZm5fc2luY2UgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fQWZ0ZXIKICAgICRmbl93YW50ID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fc2luY2UgLW9yICRmbl93YW50IC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NpbmNlID0gJGZuX3NpbmNlLkFkZFRpY2tzKC0oJGZuX3NpbmNlLlRpY2tzICUgW1RpbWVTcGFuXTo6VGlja3NQZXJTZWNvbmQpKQogICAgJGZuX2Jlc3QgPSAkbnVsbAogICAgJGZuX2Jlc3RBdCA9IFtkYXRldGltZV06Ok1pblZhbHVlCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX01pZ3JhdGlvbkpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fYXQgPSBHZXQtUHJvcCAkZm5faiAnVGltZVN1Ym1pdHRlZCcKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9hdCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2F0ID0gKFtkYXRldGltZV0kZm5fYXQpLlRvVW5pdmVyc2FsVGltZSgpCiAgICAgICAgaWYgKCRmbl9hdCAtbHQgJGZuX3NpbmNlIC1vciAkZm5fYXQgLWxlICRmbl9iZXN0QXQpIHsgY29udGludWUgfQogICAgICAgIGlmICgoR2V0LU1pZ3JhdGlvbkpvYlZtICRmbl9qKSAtbmUgJGZuX3dhbnQpIHsgY29udGludWUgfQogICAgICAgICRmbl9iZXN0ID0gW3N0cmluZ10kZm5fai5JbnN0YW5jZUlECiAgICAgICAgJGZuX2Jlc3RBdCA9ICRmbl9hdAogICAgfQogICAgcmV0dXJuICRmbl9iZXN0Cn0KCiMgLS0tLSB3aG8gdXNlcyB3aGljaCBmaWxlLCBhbmQgdGhlIG9ubHkgZnVuY3Rpb25zIHRoYXQgZGVsZXRlIG9uZSAoQURSLTAwOTkgc2VjdGlvbiAxYi43KSAtLS0tCiMgVHJ1ZSB3aGVuIHRoZSBwYXRoLCBvciBhbnkgZm9sZGVyIGFib3ZlIGl0IHRoYXQgZXhpc3RzLCBpcyBhIGxpbms6IGEgbW91bnQgcG9pbnQsIGEganVuY3Rpb24sIGEgc3ltYm9saWMgbGluay4gRXZlcnkgY2x1c3RlciBzaGFyZWQKIyB2b2x1bWUgaXMgb25lIChDOlxDbHVzdGVyU3RvcmFnZVxWb2x1bWVOKSwgc28gbm90aGluZyBpcyBkZWxldGVkIHRoZXJlLgpmdW5jdGlvbiBUZXN0LVJlcGFyc2VVbmRlcihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICAkZm5fcGFydHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3BhcnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9wYXJ0cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQWRkLVVzZWRQYXRoKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fRnUuUm9vdHMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX0Z1LlJvb3RzWyRmbl9rZXldID0gW3BzY3VzdG9tb2JqZWN0XUB7IHBhdGggPSAkZm5fUGF0aDsga2luZCA9ICRmbl9LaW5kOyBvd25lciA9ICRmbl9Pd25lciB9IH0KfQojIEV2ZXJ5IGZvbGRlciBhbmQgZmlsZSB0aGF0IGEgcmVnaXN0ZXJlZCBvciBwbGFubmVkIFZNLCBvciBvbmUgb2YgaXRzIGNoZWNrcG9pbnRzLCB1c2VzLCBhbmQgdGhlIElEcyBvZiB0aG9zZSBWTXMgYW5kCiMgY2hlY2twb2ludHM6IHtSb290cywgSWRzLCBEaXNrfS4gRGlzayBpcyBHZXQtRGlza1VzZSAoZXZlcnkgY2hhaW4sIERWRCBhbmQgdGhlIHBhcmVudHMgdW5hdHRhY2hlZCBkaXNrcyBuYW1lKS4KZnVuY3Rpb24gR2V0LVZtRmlsZVVzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl9mdSA9IEB7IFJvb3RzID0gQHt9OyBJZHMgPSBAe307IERpc2sgPSAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgJGZuX2Z1Lklkc1skZm5faWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3ZtICRmbl9uKSAndm0nICRmbl9pZCB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9mdS5JZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCldID0gJHRydWUKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zICRmbl9uKSAnY2hlY2twb2ludCcgJGZuX2lkIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fcGNzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9wbGFuSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3Bjcy5OYW1lCiAgICAgICAgJGZuX2Z1Lklkc1skZm5fcGxhbklkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX3NldCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9wY3MgLUFzc29jaWF0aW9uIE1zdm1fU2V0dGluZ3NEZWZpbmVTdGF0ZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnQ29uZmlndXJhdGlvbkRhdGFSb290JywgJ1NuYXBzaG90RGF0YVJvb3QnLCAnU3dhcEZpbGVEYXRhUm9vdCcsICdMb2dEYXRhUm9vdCcsICdDb25maWd1cmF0aW9uRmlsZScsICdSZWNvdmVyeUZpbGUnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fc2V0ICRmbl9uKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3NldCAtQXNzb2NpYXRpb24gTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGFDb21wb25lbnQgLVJlc3VsdENsYXNzTmFtZSBNc3ZtX1N0b3JhZ2VBbGxvY2F0aW9uU2V0dGluZ0RhdGEgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5faHIgaW4gQCgkZm5fZC5Ib3N0UmVzb3VyY2UpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKFtzdHJpbmddJGZuX2hyKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZnUuRGlzayA9IEdldC1EaXNrVXNlICRmbl9Gb2xkZXJzCiAgICByZXR1cm4gJGZuX2Z1Cn0KIyAnaW5fdXNlJyBvciAndmhkX2lzX3BhcmVudCcgd2hlbiBhIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gdXNlcyB0aGUgcGF0aCBvciBhbnl0aGluZyB1bmRlciBpdDsgJycgd2hlbiBub25lIGRvZXMuCmZ1bmN0aW9uIEdldC1Vc2VSZWFzb24oJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuRGlzay5GaWxlcy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fdSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzWyRmbl9rZXldKSkgewogICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ3BhcmVudCcgLW9yIFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ2NoaWxkJykgeyByZXR1cm4gJ3ZoZF9pc19wYXJlbnQnIH0KICAgICAgICAgICAgfQogICAgICAgICAgICByZXR1cm4gJ2luX3VzZScKICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIEFub3RoZXIgaG9zdCdzIFZNIGNvdWxkIHVzZSBhIGZvbGRlciBvdmVyIFNNQiwgb3IgaGF2ZSBvbmUgb2YgaXRzIGZpbGVzIG9wZW46IGEgbm9uLXNwZWNpYWwgc2hhcmUgb3ZlciBvciB1bmRlciB0aGUgcGF0aCwgb3IgYW4KIyBvcGVuIGZpbGUgdW5kZXIgaXQsIHJlZnVzZXMuIEEgc2VydmVyIHRoYXQgY2Fubm90IGJlIGFza2VkIHdoaWxlIGl0IHJ1bnMgcmVmdXNlcyBhcyB3ZWxsLgpmdW5jdGlvbiBHZXQtU21iQmxvY2soW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgTGFubWFuU2VydmVyIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgcmV0dXJuICcnIH0KICAgIHRyeSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtU21iU2hhcmUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgkZm5fcy5TcGVjaWFsIC1lcSAkdHJ1ZSkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9zcCA9IChbc3RyaW5nXSRmbl9zLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9zcCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9zcCAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fc3AgKyAnXCcpIC1vciAkZm5fc3AuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl9zaGFyZWRfZm9sZGVyJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LVNtYk9wZW5GaWxlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICAkZm5fZnAgPSAoW3N0cmluZ10kZm5fZi5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fZnAgLWVxICRmbl9jIC1vciAkZm5fZnAuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICAgICAgfQogICAgfSBjYXRjaCB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyBhcyBhIHNldCBvZiA4LWNoYXJhY3RlciBsb3dlci1jYXNlIGhleCBwcmVmaXhlcyBvZiBWTSBJRHMuIFRoZSBzZXJ2ZXIgc2VuZHMgb25lIHRleHQgb2YgcHJlZml4ZXMgd2l0aCBubwojIHNlcGFyYXRvciAodGhlIGJvdW5kIG9uIGEgam9iJ3MgcGFyYW1ldGVycyBob2xkcyBhYm91dCAxLDYwMCBvZiB0aGVtLCBub3QgNDAwIGZ1bGwgSURzKTsgYW4gYXJyYXkgb2YgcHJlZml4ZXMgb3Igb2YgZnVsbCBJRHMgaXMgcmVhZAojIHRoZSBzYW1lIHdheS4gQSBmaWxlIHdob3NlIG5hbWUgc3RhcnRzIHdpdGggYSBsaXN0ZWQgcHJlZml4IGlzIGtlcHQsIHNvIGEgY29sbGlzaW9uIG9ubHkga2VlcHMgYSBmaWxlIHRoYXQgY291bGQgaGF2ZSBiZWVuIGRlbGV0ZWQuCiMgJG51bGwgc3RheXMgJG51bGwgKHRoZSBzZXJ2ZXIgc2VudCBub25lKTsgYW55dGhpbmcgdGhhdCBpcyBub3QgaGV4IGlzIHJlZnVzZWQsIG5ldmVyIHJlYWQgYXMgYW4gZW1wdHkgbGlzdC4KZnVuY3Rpb24gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQoJGZuX0lkcykgewogICAgaWYgKCRudWxsIC1lcSAkZm5fSWRzKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2V0ID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuR2VuZXJpYy5MaXN0W3N0cmluZ10KICAgIGZvcmVhY2ggKCRmbl9lIGluIEAoJGZuX0lkcykpIHsKICAgICAgICAkZm5fdCA9IChbc3RyaW5nXSRmbl9lKS5UcmltKCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgaWYgKCRmbl90IC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1tYXRjaCAnXlswLTlhLWZdezh9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezEyfSQnKSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygwLCA4KSk7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW5vdG1hdGNoICdeWzAtOWEtZl0rJCcgLW9yICgkZm5fdC5MZW5ndGggJSA4KSAtbmUgMCkgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIGxpc3Qgb2YgdmlydHVhbCBtYWNoaW5lcyB0aGUgc2VydmVyIHNlbnQgaXMgbm90IHZhbGlkLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3QuTGVuZ3RoOyAkZm5faSArPSA4KSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygkZm5faSwgOCkpIH0KICAgIH0KICAgIHJldHVybiAsKCRmbl9zZXQuVG9BcnJheSgpKQp9CmZ1bmN0aW9uIE5ldy1GaWxlVmVyZGljdChbYm9vbF0kZm5fT2ssIFtzdHJpbmddJGZuX1JlYXNvbikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX09rOyByZWFzb24gPSAkZm5fUmVhc29uIH0gfQojIFdoZXRoZXIgYSBmaWxlIGxpZXMgdW5kZXIgYSBjb25maWd1cmF0aW9uLCBzbmFwc2hvdCwgc21hcnQgcGFnaW5nIG9yIGNoZWNrcG9pbnQgbG9jYXRpb24gdGhhdCBIeXBlci1WIHJlcG9ydHMgZm9yIHRoZSBWTSAkZm5fSWQgKHRoZSBWTSdzIG93biByb290cywKIyBhbmQgaXRzIGNoZWNrcG9pbnRzJywgd2hpY2ggYXJlIHJlY29yZGVkIHVuZGVyIHRoZSBWTSdzIElEKS4gRm9yIHRoZSBJRCBvZiBhIGNoZWNrcG9pbnQgb3IgYSBwbGFubmVkIFZNLCB3aGljaCBubyByb290IG5hbWVzIGFzIGl0cyBvd25lciwKIyBhbnkgcmVwb3J0ZWQgbG9jYXRpb24gY291bnRzOiB0aGF0IG9ubHkga2VlcHMgbW9yZS4KZnVuY3Rpb24gVGVzdC1MaXZlVm1GaWxlKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fb3duZWQgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoJGZuX0Z1LlJvb3RzLlZhbHVlcykpIHsgaWYgKFtzdHJpbmddJGZuX3Iub3duZXIgLWVxICRmbl9JZCkgeyAkZm5fb3duZWQgPSAkdHJ1ZSB9IH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX293bmVkIC1hbmQgW3N0cmluZ10kZm5fRnUuUm9vdHNbJGZuX2tleV0ub3duZXIgLW5lICRmbl9JZCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fa2V5IC1vciAkZm5fYy5TdGFydHNXaXRoKCRmbl9rZXkgKyAnXCcpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBXaGV0aGVyIG9uZSBmaWxlIG1heSBiZSBkZWxldGVkLCBhbmQgd2h5IG5vdC4gJGZuX1JlZ2lzdGVyZWRJZHMgaXMgdGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgKCRudWxsIHdoZW4gaXQgZGlkIG5vdCBzZW5kIG9uZToKIyB0aGUgZmlsZXMgbmFtZWQgYnkgYSBHVUlEIGFyZSB0aGVuIHJlZnVzZWQpLiBUaGUgdXNlIGlzIHJlYWQgYWdhaW4gaGVyZSwgYXQgdGhlIG1vbWVudCBvZiBhc2tpbmcuCmZ1bmN0aW9uIEdldC1GaWxlVmVyZGljdChbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9QYXRoKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnY3N2X2RlbGV0ZV9yZWZ1c2VkJykgfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aCAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAncGF0aF9yZWZ1c2VkJykgfQogICAgJGZuX2V4dCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEV4dGVuc2lvbigkZm5fUGF0aCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fYnlHdWlkID0gQCgnLnZtY3gnLCAnLnZtcnMnLCAnLnZtZ3MnLCAnLnZzdicsICcuYmluJykgLWNvbnRhaW5zICRmbl9leHQKICAgIGlmICgtbm90ICRmbl9ieUd1aWQgLWFuZCBAKCcudmhkJywgJy52aGR4JywgJy5hdmhkJywgJy5hdmhkeCcsICcuaXNvJykgLW5vdGNvbnRhaW5zICRmbl9leHQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgIyB0aGUgZmlsZSdzIG93biBmb2xkZXIgaXMgcmVhZCB0b286IGEgY2hpbGQgZGlzayBuZXh0IHRvIGl0cyBwYXJlbnQgaXMgdGhlIHVzdWFsIGNhc2UsIGFuZCBpdCBtYXkgYmUgYXR0YWNoZWQgbm93aGVyZQogICAgJGZuX2Z1ID0gR2V0LVZtRmlsZVVzZSBAKFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX1BhdGgpKQogICAgJGZuX3VzZSA9IEdldC1Vc2VSZWFzb24gJGZuX2Z1ICRmbl9QYXRoCiAgICBpZiAoJGZuX3VzZSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl91c2UpIH0KICAgIGlmICgkZm5fYnlHdWlkKSB7CiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fUmVnaXN0ZXJlZElkcyAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkZm5fUGF0aCksIFtyZWZdJGZuX2cpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICAgICAkZm5faWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgJGZuX3ByZWZpeGVzID0gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQgJGZuX1JlZ2lzdGVyZWRJZHMKICAgICAgICBpZiAoJGZuX2Z1Lklkcy5Db250YWluc0tleSgkZm5faWQpKSB7CiAgICAgICAgICAgICMgQSBWTSBvciBjaGVja3BvaW50IHRoaXMgaG9zdCBrbm93czogb25seSBpdHMgb3duIGxpdmUgZmlsZXMgYXJlIGtlcHQsIHRob3NlIHVuZGVyIGEgbG9jYXRpb24gSHlwZXItViByZXBvcnRzIGZvciBpdC4gQSBjb3B5IHdpdGgKICAgICAgICAgICAgIyBpdHMgSUQgaW4gYSBuYW1lIGVsc2V3aGVyZSAoYSBzdGFnZWQgZXhwb3J0KSBpcyBub3QgdGhlIFZNJ3MgZmlsZS4KICAgICAgICAgICAgaWYgKFRlc3QtTGl2ZVZtRmlsZSAkZm5fZnUgJGZuX1BhdGggJGZuX2lkKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgICAgIH0gZWxzZWlmICgkZm5fcHJlZml4ZXMgLWNvbnRhaW5zICRmbl9pZC5TdWJzdHJpbmcoMCwgOCkpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICB9CiAgICAkZm5fc21iID0gR2V0LVNtYkJsb2NrICRmbl9QYXRoCiAgICBpZiAoJGZuX3NtYiAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl9zbWIpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgVGhlIG9uZSBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlIG9mIGEgVk0sIGEgZGlzayBvciBhIGxlZnRvdmVyOiB0aGUgY2hlY2tzIGFib3ZlLCB0aGVuIHRoZSBkZWxldGUuIHtvaywgcmVhc29ufTsgYSBmaWxlIHRoYXQKIyBpcyBub3QgdGhlcmUgaXMge2ZhbHNlLCBtaXNzaW5nfS4KZnVuY3Rpb24gUmVtb3ZlLUZpbGVTYWZlbHkoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgICRmbl92ID0gR2V0LUZpbGVWZXJkaWN0ICRmbl9QYXRoICRmbl9SZWdpc3RlcmVkSWRzCiAgICBpZiAoLW5vdCAkZm5fdi5vaykgeyByZXR1cm4gJGZuX3YgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVBhdGhUeXBlIExlYWYpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnbWlzc2luZycpIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fUGF0aCkgfSBjYXRjaCB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnZmFpbGVkJykgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBBbiBlbXB0eSBmb2xkZXIgZ29lcywgYW5kIG5vdGhpbmcgZWxzZTogbm90IGEgZHJpdmUgcm9vdCwgbm90IHRocm91Z2ggYSBsaW5rLCBub3Qgb25lIHRoZSBwYXRoIHJ1bGVzIHJlZnVzZS4KZnVuY3Rpb24gUmVtb3ZlLUZvbGRlcklmRW1wdHkoW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikgLW9yIChHZXQtUGF0aFJlYXNvbiAkZm5fRm9sZGVyICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1ndCAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX0ZvbGRlciwgJGZhbHNlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQoKIyBUaGUgb3RoZXIgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZTogRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciAlUHJvZ3JhbUZpbGVzJVxFYXN5Uk1NXEh5cGVyViBhbmQgbm90aGluZyBlbHNlIChob3N0cnVuJ3MKIyBSZW1vdmUtSG9zdFJ1bkZpbGUpOiB0aGUgcnVubmVyJ3MgZmlsZXMsIGFuZCB0aGUgZm9sZGVyIGl0c2VsZiBvbmNlIGl0IGlzIGVtcHR5LiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLU93bkZpbGUoW3N0cmluZ10kZm5fUGF0aCkgeyByZXR1cm4gKFJlbW92ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fUGF0aCkgfQojIEV2ZXJ5IGZpbGUgdW5kZXIgYSBmb2xkZXIsIGF0IG1vc3QgZWlnaHQgbGV2ZWxzIGFuZCAyLDAwMCBmaWxlcyBkZWVwIChhIGxlZnRvdmVyJ3Mgb3IgYW4gYXJyaXZpbmcgVk0ncyBmb2xkZXIsIG5ldmVyIGEgd2hvbGUgdm9sdW1lKS4KZnVuY3Rpb24gR2V0LVRyZWVGaWxlcyhbc3RyaW5nXSRmbl9EaXIsICRmbl9BY2MsIFtpbnRdJGZuX0RlcHRoKSB7CiAgICBpZiAoJGZuX0RlcHRoIC1ndCA4IC1vciAkZm5fQWNjLkNvdW50IC1ndCAyMDAwKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkdldEZpbGVzKCRmbl9EaXIpKSB7IFt2b2lkXSRmbl9BY2MuQWRkKCRmbl9mKSB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkdldERpcmVjdG9yaWVzKCRmbl9EaXIpKSB7IEdldC1UcmVlRmlsZXMgJGZuX2QgJGZuX0FjYyAoJGZuX0RlcHRoICsgMSkgfQp9CiMgVGhlIGJ5dGVzIG9mIHRoZSBmaWxlcyB1bmRlciBhIGZvbGRlciAoR2V0LVRyZWVGaWxlcycgYm91bmRzKS4KZnVuY3Rpb24gR2V0LUZvbGRlckJ5dGVzKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9maWxlcyA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdAogICAgR2V0LVRyZWVGaWxlcyAkZm5fUGF0aCAkZm5fZmlsZXMgMAogICAgJGZuX3N1bSA9IFtsb25nXTAKICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9maWxlcykgeyAkZm5fc3VtICs9IChbU3lzdGVtLklPLkZpbGVJbmZvXSRmbl9mKS5MZW5ndGggfQogICAgcmV0dXJuICRmbl9zdW0KfQojIFRoZSB3aG9sZSBqb3VybmFsIGtleSwgd2hlbiBub3RoaW5nIGlzIGxlZnQgdG8ga2VlcCAodGhlIHVuaW5zdGFsbCBydWxlKTogbmV2ZXIgd2hpbGUgYW55IGVudHJ5IGlzIG9wZW4uCmZ1bmN0aW9uIFJlbW92ZS1PcFJlZ2lzdHJ5IHsgUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyB9CgojIC0tLS0gdGhlIHJ1bm5lcidzIGZvbGRlciwgZmlsZXMgYW5kIHRhc2sgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlciAnSHlwZXJWJykgfQpmdW5jdGlvbiBHZXQtUnVubmVyQWNsVGV4dCB7IHJldHVybiAoR2V0LUhvc3RSdW5BY2xUZXh0KSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJUYXNrTmFtZSB7IHJldHVybiAnRWFzeVJNTSBIeXBlci1WIHJ1bm5lcicgfQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyU3RhdGUgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0h5cGVyVicpIH0KZnVuY3Rpb24gTmV3LVJ1bm5lckZvbGRlciB7IE5ldy1Ib3N0UnVuRm9sZGVyICdIeXBlclYnIH0KZnVuY3Rpb24gV3JpdGUtUnVubmVyRmlsZShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsgV3JpdGUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX05hbWUgJGZuX1RleHQgJGZuX1NoYSB9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb24gKGhvc3RydW4ncyBHZXQtSG9zdFJ1bkNvbW1hbmQpOiB0aGUgcnVubmVyIGZpbGUgaHZydW4tPHNoYTg+LnBzMSwgY2hlY2tlZCBpbmxpbmUuCmZ1bmN0aW9uIEdldC1SdW5uZXJDb21tYW5kKFtzdHJpbmddJGZuX0ZvbGRlciwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgpIHsKICAgIHJldHVybiAoR2V0LUhvc3RSdW5Db21tYW5kICRmbl9Gb2xkZXIgKCdodnJ1bi0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9TaGEgJGZuX1ByZWZpeCAnSHZSdW5TaGEnKQp9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgpmdW5jdGlvbiBSZWdpc3Rlci1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgW2Jvb2xdJGZuX0F0U3RhcnR1cCkgewogICAgJGZuX3RyaWdnZXJzID0gQCgpCiAgICBpZiAoJGZuX0F0U3RhcnR1cCkgeyAkZm5fdHJpZ2dlcnMgPSBAKE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwKSB9CiAgICBSZWdpc3Rlci1Ib3N0UnVuVGFzayAkZm5fTmFtZSAkZm5fQ29tbWFuZCAkZm5fdHJpZ2dlcnMgJGZhbHNlCn0KIyBUcnVlIHdoZW4gYSBwcm9jZXNzIGhvbGRzIHRoZSBydW5uZXIncyBtdXRleC4KZnVuY3Rpb24gVGVzdC1PcFJ1bm5lclJ1bm5pbmcgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blJ1bm5pbmcgJ0h5cGVyVicpIH0KIyBNYWtlcyB0aGUgcnVubmVyIHJlYWR5OiB0aGUgZm9sZGVyLCB0aGUgcGlubmVkIHJ1bm5lciBmaWxlIGFuZCB0aGUgc3RlcHMgZmlsZSwgYW5kIHRoZSB0YXNrLiBSZXR1cm5zICcnIHdoZW4gaXQgaXMsIGVsc2UgdGhlCiMgcmVhc29uIHRoZSBydW5uZXIgY2Fubm90IGJlIHVzZWQ6IGFsbF9zaWduZWQsIGZvbGRlcl9hY2wsIGZpbGVzX2NoYW5nZWQgb3Igbm90X2FybWVkLiBJdCBuZXZlciBzdGFydHMgdGhlIHJ1bm5lci4KZnVuY3Rpb24gSW5zdGFsbC1PcFJ1bm5lcihbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyByZXR1cm4gJ2FsbF9zaWduZWQnIH0KICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJGZuX1J1blRleHQpIC1uZSAkZm5fUnVuU2hhIC1vciAoJGZuX1N0ZXBzVGV4dCAtbmUgJycgLWFuZCAoR2V0LVNoYTI1NlRleHQgJGZuX1N0ZXBzVGV4dCkgLW5lICRmbl9TdGVwc1NoYSkpIHsgcmV0dXJuICdmaWxlc19jaGFuZ2VkJyB9CiAgICB0cnkgewogICAgICAgICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctUnVubmVyRm9sZGVyOyAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUgfQogICAgICAgIGlmICgkZm5fc3RhdGUgLW5lICdvaycpIHsgcmV0dXJuICdmb2xkZXJfYWNsJyB9CiAgICAgICAgV3JpdGUtUnVubmVyRmlsZSAoJ2h2cnVuLScgKyAkZm5fUnVuU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgICAgIGlmICgkZm5fU3RlcHNUZXh0IC1uZSAnJykgeyBXcml0ZS1SdW5uZXJGaWxlICgkZm5fU3RlcHNQcmVmaXggKyAnLXN0ZXBzLScgKyAkZm5fU3RlcHNTaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJykgJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEgfQogICAgICAgIFJlZ2lzdGVyLU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRmbl9SdW5TaGEgJycpICR0cnVlCiAgICB9IGNhdGNoIHsgcmV0dXJuICdub3RfYXJtZWQnIH0KICAgIHJldHVybiAnJwp9CiMgUnVucyB0aGUgcnVubmVyIHRhc2sgbm93LiBUaGUgcnVubmVyIGV4aXRzIGF0IG9uY2Ugd2hlbiBhbm90aGVyIHByb2Nlc3MgaG9sZHMgaXRzIG11dGV4LgpmdW5jdGlvbiBTdGFydC1PcFJ1bm5lciB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVJ1bm5lclRhc2tOYW1lKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFdhaXRzIHVwIHRvICRmbl9TZWNvbmRzIGZvciB0aGUgcnVubmVyIHRvIGFja25vd2xlZGdlIGFuIGVudHJ5IChpdCBzZXRzIGFja0F0KTsgdHJ1ZSB3aGVuIGl0IGRpZC4gQSBydW5uZXIgdGhhdCBpcyBmaW5pc2hpbmcgYXMgdGhlIGVudHJ5CiMgaXMgbWFkZSBkb2VzIG5vdCBzZWUgaXQsIHNvIHdoaWxlIG5vbmUgcnVucyB0aGUgdGFzayBpcyBzdGFydGVkIGFnYWluLgpmdW5jdGlvbiBXYWl0LU9wQWNrKFtzdHJpbmddJGZuX09wSWQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl9uZXh0KSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU9wUnVubmVyUnVubmluZykpIHsgJG51bGwgPSBTdGFydC1PcFJ1bm5lciB9CiAgICAgICAgICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyAyNTAKICAgIH0KfQojIFRoZSBzdGFydCBoYW5kc2hha2UgYWZ0ZXIgdGhlIGpvdXJuYWwgZW50cnkgZXhpc3RzIChjb250cmFjdCA2LjQpOiBhcm0gdGhlIHJ1bm5lciwgc3RhcnQgaXQsIHdhaXQgMTUgc2Vjb25kcyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBXaGVuIGl0IG5ldmVyIGNvbWVzIGFuZCB0aGUgcnVubmVyIGlzIG5vdCBydW5uaW5nLCB0aGUgc2NyaXB0IHJlbW92ZXMgaXRzIG93biBuZXZlci1hY2tub3dsZWRnZWQgZW50cnkgYW5kIGhvbGQKIyBhbmQgc2F5cyBzby4gUmV0dXJucyAnJyB3aGVuIHRoZSBvcGVyYXRpb24gaXMgc3RhcnRlZCwgZWxzZSB0aGUgcmVhc29uIChub3RoaW5nIHdhcyBzdGFydGVkKS4KZnVuY3Rpb24gU3RhcnQtT3BXaXRoUnVubmVyKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl93aHkgPSBJbnN0YWxsLU9wUnVubmVyICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICBpZiAoJGZuX3doeSAtZXEgJycpIHsKICAgICAgICBpZiAoLW5vdCAoU3RhcnQtT3BSdW5uZXIpKSB7ICRmbl93aHkgPSAnbm90X2FybWVkJyB9IGVsc2VpZiAoV2FpdC1PcEFjayAkZm5fT3BJZCAxNSkgeyByZXR1cm4gJycgfSBlbHNlIHsgJGZuX3doeSA9ICdub19hY2snIH0KICAgIH0KICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJycgfQogICAgICAgIGlmIChUZXN0LU9wUnVubmVyUnVubmluZykgeyByZXR1cm4gJycgfQogICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgUmVtb3ZlLUhvc3RIb2xkICRmbl9PcElkCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX3doeQp9CiMgVGhlIHN0YXJ0IGJvZHkgb2YgZXZlcnkgb3BlcmF0aW9uLXN0YXJ0aW5nIGFjdGlvbiAoY29udHJhY3QgNi40IGFuZCA3LjEpLCBzbyBubyBwYWNrYWdlIGNvcGllcyBpdC4gQ2FsbCBpdCB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzOgojICAgV3JpdGUtUmVzdWx0ICR0cnVlIChTdGFydC1Idk9wZXJhdGlvbiAnY3JlYXRlJyAndm1fY3JlYXRlJyAoR2V0LVRleHQgJHAgJ29wSWQnKSAoR2V0LVByb3AgJHAgJ19ob2xkJykgJG51bGwgQCgnZGlzaycsICd2bScpICRmbl9wYXJhbXMgJGZuX3N0ZXBzICdOb3RoaW5nIGhhcyBiZWVuIGNyZWF0ZWQgeWV0LicgJGZuX0h2UnVuVGV4dCAkZm5fSHZSdW5TaGEgJGZuX0h2U3RlcHNQcmVmaXggJGZuX0h2U3RlcHNUZXh0ICRmbl9IdlN0ZXBzU2hhKSAkbnVsbCAkbnVsbAojICRmbl9WbSBpcyB0aGUgVk0gb2JqZWN0IHRoZSBvcGVyYXRpb24gbmFtZXMsIG9yICRudWxsLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mIHtuYW1lLCB0aXRsZSwgd3JpdGluZywgYXRvbWljLCBvbkZhaWwsIHJvbGxiYWNrfS4gVGhlIGJvZHkgaGFzCiMgZG9uZSBpdHMgY2hlY2tzIChzcGFjZSwgbmFtZXMsIGJ1c3kpIGJlZm9yZSB0aGlzIGNhbGwgYW5kIHJlZnVzZXMgd2l0aCBhIGNvZGUgb2YgdGhlIGNvbnRyYWN0J3MgNy4xIGxpc3QsIHNvIHRoZSByZWNvcmQgc2V0dGxlcyAibm90CiMgc3RhcnRlZCIuIFRoZSBib2R5IHBhc3NlcyB0aGUgcmVxdWVzdCdzIG9wSWQgYW5kIF9ob2xkIChhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHApLiBUaGlzIGZ1bmN0aW9uIHdyaXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnksIGFybXMgYW5kIHN0YXJ0cyB0aGUgcnVubmVyIGFuZCB3YWl0cyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBUaGUgc2FtZSBvcElkIGEgc2Vjb25kIHRpbWUgY2hhbmdlcyBub3RoaW5nIGFuZCBhbnN3ZXJzIGFscmVhZHlTdGFydGVkLiBJdCByZXR1cm5zIHRoZSBzdGFydCByZXN1bHQKIyB7b3BJZCwgam9iSWQsIHN0YXRlLCByZXZpc2lvbiwgZXBvY2gsIGFscmVhZHlTdGFydGVkfTsgdGhlIHJ1bm5lciBzdGFydHMgdGhlIFZNTVMgam9iLCBzbyBqb2JJZCBpcyBudWxsIGhlcmUuCmZ1bmN0aW9uIFN0YXJ0LUh2T3BlcmF0aW9uKFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX0FjdGlvbiwgW3N0cmluZ10kZm5fT3BJZFRleHQsICRmbl9MaW1pdHMsICRmbl9WbSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX29wSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX09wSWRUZXh0CiAgICBpZiAoJGZuX29wSWQgLWVxICcnKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgcmVxdWVzdCBkb2VzIG5vdCBjYXJyeSB0aGUgb3BlcmF0aW9uJydzIElELicgfQogICAgJGZuX3ZtSWQgPSAnJwogICAgJGZuX3ZtTmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9WbSkgeyAkZm5fdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQ7ICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lIH0KICAgICRmbl9tYWRlID0gTmV3LU9wSm91cm5hbCAkZm5fb3BJZCAkZm5fS2luZCAkZm5fQWN0aW9uICRmbl92bUlkICRmbl92bU5hbWUgJGZuX1BhcnRzICRmbl9QYXJhbXMgJGZuX1N0ZXBzICRmbl9TdGVwc1NoYSAkZm5fUnVuU2hhICRmbl9MaW1pdHMgJGZuX1NhZmVUZXh0CiAgICAkZm5fYWdhaW4gPSAoLW5vdCAkZm5fbWFkZS5jcmVhdGVkKQogICAgaWYgKC1ub3QgJGZuX2FnYWluKSB7CiAgICAgICAgJGZuX3doeSA9IFN0YXJ0LU9wV2l0aFJ1bm5lciAkZm5fb3BJZCAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3J1bm5lcl91bmF2YWlsYWJsZScgKCdUaGUgSHlwZXItViBydW5uZXIgY291bGQgbm90IGJlIHN0YXJ0ZWQgb24gdGhpcyBjb21wdXRlciAoJyArICRmbl93aHkgKyAnKSwgc28gbm90aGluZyB3YXMgc3RhcnRlZC4nKSB9CiAgICB9CiAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fb3BJZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyAkZm5fZSA9ICRmbl9tYWRlLmVudHJ5IH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIG9wSWQgPSAkZm5fb3BJZAogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgcmV2aXNpb24gPSBbaW50XShHZXQtUHJvcCAkZm5fZSAncmV2aXNpb24nKQogICAgICAgIGVwb2NoID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ2Vwb2NoJykKICAgICAgICBhbHJlYWR5U3RhcnRlZCA9ICRmbl9hZ2FpbgogICAgfQp9CiMgV2hhdCB0aGUgcnVubmVyIGxvb2tzIGxpa2Ugbm93LCBmb3Igb3Bfc3RhdHVzIGFuZCBydW5uZXJfcmVwYWlyOiB7YXJtZWQsIGZvbGRlck9rLCB0YXNrUHJlc2VudCwgdGFza0VuYWJsZWQsIGZpbGVzT2ssIHJ1bm5pbmcsIHBpZCwKIyBodnJ1blNoYSwgam91cm5hbFZlcnNpb24sIHJlYXNvbn0uICRmbl9PcGVuIGlzIHdoZXRoZXIgYW4gZW50cnkgaXMgd2FpdGluZyBmb3IgdGhlIHJ1bm5lci4KZnVuY3Rpb24gR2V0LU9wUnVubmVyU3RhdGUoW2Jvb2xdJGZuX09wZW4pIHsKICAgICRmbl9mb2xkZXIgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKQogICAgJGZuX3ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgJGZuX2VuYWJsZWQgPSAoJGZuX3ByZXNlbnQgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSkKICAgICRmbl9zaGEgPSAkbnVsbAogICAgJGZuX2ZpbGVzT2sgPSAkZmFsc2UKICAgIGlmICgkZm5fcHJlc2VudCAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEpIHsKICAgICAgICAkZm5fbSA9IFtyZWdleF06Ok1hdGNoKFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMsICJIdlJ1blNoYT0nKFswLTlhLWZdezY0fSknIikKICAgICAgICBpZiAoJGZuX20uU3VjY2VzcykgewogICAgICAgICAgICAkZm5fc2hhID0gJGZuX20uR3JvdXBzWzFdLlZhbHVlCiAgICAgICAgICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChHZXQtUnVubmVyRm9sZGVyKSAoJ2h2cnVuLScgKyAkZm5fc2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykKICAgICAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2ZpbGUgLVBhdGhUeXBlIExlYWYpIHsKICAgICAgICAgICAgICAgICRmbl9maWxlc09rID0gKChHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX2ZpbGUsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpKSAtZXEgJGZuX3NoYSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9ydW5uaW5nID0gVGVzdC1PcFJ1bm5lclJ1bm5pbmcKICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gUmVhZC1PcEpzb24gJycgJ1J1bm5lcicgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX3Byb2NJZCA9ICRudWxsCiAgICBpZiAoJGZuX3J1bm5pbmcgLWFuZCAkbnVsbCAtbmUgJGZuX2luZm8pIHsgJGZuX3Byb2NJZCA9IEdldC1Qcm9wICRmbl9pbmZvICdwaWQnIH0KICAgICRmbl9yZWFzb24gPSAkbnVsbAogICAgaWYgKCRmbl9mb2xkZXIgLWVxICdhY2wnKSB7ICRmbl9yZWFzb24gPSAnZm9sZGVyX2FjbCcgfQogICAgZWxzZWlmICgkZm5fZm9sZGVyIC1lcSAnbWlzc2luZycgLW9yIC1ub3QgJGZuX3ByZXNlbnQpIHsgJGZuX3JlYXNvbiA9ICdub3RfYXJtZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZW5hYmxlZCkgeyAkZm5fcmVhc29uID0gJ3Rhc2tfZGlzYWJsZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZmlsZXNPaykgeyAkZm5fcmVhc29uID0gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIGVsc2VpZiAoJGZuX09wZW4gLWFuZCAtbm90ICRmbl9ydW5uaW5nKSB7ICRmbl9yZWFzb24gPSAncnVubmVyX2RlYWQnIH0KICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7ICRmbl9yZWFzb24gPSAnYWxsX3NpZ25lZCcgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgYXJtZWQgPSAoJGZuX2ZvbGRlciAtbmUgJ21pc3NpbmcnIC1hbmQgJGZuX3ByZXNlbnQpCiAgICAgICAgZm9sZGVyT2sgPSAoJGZuX2ZvbGRlciAtZXEgJ29rJykKICAgICAgICB0YXNrUHJlc2VudCA9ICRmbl9wcmVzZW50CiAgICAgICAgdGFza0VuYWJsZWQgPSAkZm5fZW5hYmxlZAogICAgICAgIGZpbGVzT2sgPSAkZm5fZmlsZXNPawogICAgICAgIHJ1bm5pbmcgPSAkZm5fcnVubmluZwogICAgICAgIHBpZCA9ICRmbl9wcm9jSWQKICAgICAgICBodnJ1blNoYSA9ICRmbl9zaGEKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICByZWFzb24gPSAkZm5fcmVhc29uCiAgICB9Cn0KCiMgV2hhdCBhIGd1ZXN0IHdyaXRlcyBpcyB1bnRydXN0ZWQgKEFEUi0wMTA0KTogdGV4dCBmcm9tIGEgZ3Vlc3QgaXMgY3V0IGFuZCBzdHJpcHBlZCwgYW5kIHRoZSBPUyBoaW50IGlzIGEgaGludCBvbmx5LgojIFRleHQgdGhhdCBjYW1lIGZyb20gYSBndWVzdCBvciBmcm9tIEh5cGVyLVYncyBvd24gd29yZHM6IGF0IG1vc3QgJGZuX01heCBjaGFyYWN0ZXJzLCBubyBjb250cm9sIGNoYXJhY3RlcnMuCmZ1bmN0aW9uIENvbnZlcnRUby1HdWVzdFRleHQoJGZuX3YsIFtpbnRdJGZuX01heCkgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3NiID0gTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5TdHJpbmdCdWlsZGVyCiAgICBmb3JlYWNoICgkZm5fY2ggaW4gKFtzdHJpbmddJGZuX3YpLlRvQ2hhckFycmF5KCkpIHsKICAgICAgICBpZiAoW2NoYXJdOjpJc0NvbnRyb2woJGZuX2NoKSAtb3IgW2NoYXJdOjpJc1N1cnJvZ2F0ZSgkZm5fY2gpKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3NiLkxlbmd0aCAtZ2UgJGZuX01heCkgeyBicmVhayB9CiAgICAgICAgW3ZvaWRdJGZuX3NiLkFwcGVuZCgkZm5fY2gpCiAgICB9CiAgICByZXR1cm4gJGZuX3NiLlRvU3RyaW5nKCkuVHJpbSgpCn0KCiMgVGhlIGd1ZXN0J3Mga2V5LXZhbHVlIGl0ZW1zIGFzIHtDb250YWN0LCBJbnRyaW5zaWMsIEd1ZXN0fTogbmFtZXMgdG8gZGF0YSwgYXQgbW9zdCA2NCBpdGVtcyBlYWNoLCBlYWNoIHZhbHVlIGN1dCBhdCAyNTYKIyBjaGFyYWN0ZXJzLiBDb250YWN0IGlzIHRydWUgb25seSB3aGVuIHRoZSBLZXktVmFsdWUgUGFpciBFeGNoYW5nZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIGlzIE9LOyBvdGhlcndpc2UgYm90aCBsaXN0cyBhcmUgZW1wdHkuCmZ1bmN0aW9uIEdldC1HdWVzdEt2cCgkZm5fVm0pIHsKICAgICRmbl9vdXQgPSBAeyBDb250YWN0ID0gJGZhbHNlOyBJbnRyaW5zaWMgPSBAe307IEd1ZXN0ID0gQHt9IH0KICAgICRmbl9zdmMgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKSAtY2VxICdLZXktVmFsdWUgUGFpciBFeGNoYW5nZScgfSkKICAgIGlmICgkZm5fc3ZjLkNvdW50IC1uZSAxIC1vciAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9zdmNbMF0uUHJpbWFyeU9wZXJhdGlvbmFsU3RhdHVzKSAtbmUgJ29rJykgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fbnMgPSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQpCiAgICAkZm5fY3MgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICRmbl9ucyAtQ2xhc3NOYW1lIE1zdm1fQ29tcHV0ZXJTeXN0ZW0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWNlcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9jcy5Db3VudCAtbmUgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fa3ZwID0gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fY3NbMF0gLVJlc3VsdENsYXNzTmFtZSBNc3ZtX0t2cEV4Y2hhbmdlQ29tcG9uZW50KQogICAgaWYgKCRmbl9rdnAuQ291bnQgLWx0IDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX291dC5Db250YWN0ID0gJHRydWUKICAgIGZvcmVhY2ggKCRmbl9wYWlyIGluIEAoQCgnR3Vlc3RJbnRyaW5zaWNFeGNoYW5nZUl0ZW1zJywgJ0ludHJpbnNpYycpLCBAKCdHdWVzdEV4Y2hhbmdlSXRlbXMnLCAnR3Vlc3QnKSkpIHsKICAgICAgICAkZm5fY291bnQgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX3htbCBpbiBAKCRmbl9rdnBbMF0uKCRmbl9wYWlyWzBdKSkpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5feG1sIC1vciAkZm5fY291bnQgLWdlIDY0KSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX2NvdW50KysKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9kID0gW3htbF0oW3N0cmluZ10kZm5feG1sKQogICAgICAgICAgICAgICAgJGZuX24gPSAnJwogICAgICAgICAgICAgICAgJGZuX3YgPSAnJwogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Byb3AgaW4gQCgkZm5fZC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ05hbWUnKSB7ICRmbl9uID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnRGF0YScpIHsgJGZuX3YgPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICB9CiAgICAgICAgICAgICAgICBpZiAoJGZuX24gLW5lICcnIC1hbmQgJGZuX24uTGVuZ3RoIC1sZSAyNTUpIHsgJGZuX291dFskZm5fcGFpclsxXV1bJGZuX25dID0gKENvbnZlcnRUby1HdWVzdFRleHQgJGZuX3YgMjU2KSB9CiAgICAgICAgICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX291dAp9CgojIHdpbmRvd3MsIGxpbnV4IG9yIHVua25vd246IGEgaGludCBmcm9tIHRoZSBndWVzdCdzIG93biBPUyBuYW1lLCBub3RoaW5nIG1vcmUuIE91dCBvZiBjb250YWN0LCBpdCBpcyB1bmtub3duLgpmdW5jdGlvbiBHZXQtR3Vlc3RPc0hpbnQoJGZuX0t2cCkgewogICAgaWYgKC1ub3QgJGZuX0t2cC5Db250YWN0KSB7IHJldHVybiAndW5rbm93bicgfQogICAgJGZuX25hbWUgPSAnJwogICAgaWYgKCRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdPU05hbWUnKSkgeyAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX0t2cC5JbnRyaW5zaWNbJ09TTmFtZSddIH0KICAgIGlmICgkZm5fbmFtZS5TdGFydHNXaXRoKCdXaW5kb3dzJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdQcm9kdWN0VHlwZScpKSB7IHJldHVybiAnd2luZG93cycgfQogICAgaWYgKCRmbl9uYW1lIC1uZSAnJykgeyByZXR1cm4gJ2xpbnV4JyB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KCiMgVGhlIHJ1bm5lciBoYXMgbm9ib2R5IHRvIGFuc3dlci4gVGhlc2UgdHdvIHJlcGxhY2UgaHZsaWInczogYSByZWZ1c2FsIGluc2lkZSBhIGZ1bmN0aW9uIGl0IGNhbGxzIGlzIGFuIGV4Y2VwdGlvbiB0aGF0IHRoZSBsb29wCiMgY2F0Y2hlcywgd2l0aCBpdHMgY29kZSBhbmQgdGV4dCBrZXB0OyBhbmQgYSByZXN1bHQgaXMgbmV2ZXIgcHJpbnRlZC4KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRvaywgJGRhdGEsICRjb2RlLCAkbWVzc2FnZSkgeyB9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkY29kZSwgJG1lc3NhZ2UpIHsgdGhyb3cgKCdFQVNZUk1NLVNUT1A6JyArIFtzdHJpbmddJGNvZGUgKyAnOicgKyBbc3RyaW5nXSRtZXNzYWdlKSB9CgojIFRoZSBIeXBlci1WIHJ1bm5lciAoQURSLTAwOTkgc2VjdGlvbiAxYi41LCBkb2NzL25vdGVzL2h5cGVydi1zYWZldHktY29udHJhY3QubWQpLiBJdCBydW5zIG9uIHRoZSBob3N0LCBhcyBTWVNURU0sIGZyb20gYSBzY2hlZHVsZWQgdGFzaywgYW5kCiMgaXQgb25seSB3YXRjaGVzOiBpdCBzdGFydHMgYSBzdGVwLCB3cml0ZXMgdGhlIGpvYidzIElELCBhbmQgcmVhZHMgdGhlIGpvYiBieSBJRC4gQW55dGhpbmcgdGhhdCB0YWtlcyB0aW1lIHJ1bnMgaW4gYSB3b3JrIHRhc2suCiMKIyBSdWxlcyBpdCBrZWVwcywgYW5kIHRoZSBwcm9vZnMgdGhhdCBzaG93IHRoZW0gKHNjcmlwdHMvY2kvdGVzdC1oeXBlcnYtcnVubmVyLnBzMSk6CiMgICAqIEEgYm9vdCBpcyBhbiBpbnRlcnJ1cHRpb24uIFRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgYWZ0ZXIgb25lLgojICAgKiBBIHJ1bm5lciB0aGF0IGZvdW5kIGFuIGVudHJ5IGl0cyBwcmVkZWNlc3NvciBoYWQgYWNrbm93bGVkZ2VkLCBiZXR3ZWVuIHN0ZXBzLCBtYXJrcyBpdCBpbnRlcnJ1cHRlZCBhbmQgc3RhcnRzIG5vdGhpbmcuCiMgICAqIEEgam9iIHRoYXQgdmFuaXNoZWQsIG9yIGVuZGVkIHdoaWxlIG5vIHJ1bm5lciB3YXRjaGVkLCBpcyBuZXZlciAiZG9uZSI6IHRoZSBzdGVwIGlzIGludGVycnVwdGVkLgojICAgKiBBIHdyaXRpbmcgc3RlcCBpcyBkb25lIG9ubHkgd2hlbiB0aGlzIHJ1bm5lciBzYXcgaXRzIGpvYiBhdCBKb2JTdGF0ZSA3IHdpdGggRXJyb3JDb2RlIDAuCiMgICAqIFRoZSBydW5uZXIgbmV2ZXIgY2FuY2VscyBhIGpvYiwgYW5kIG5ldmVyIG1vdmVzIGFuIGVudHJ5IG91dCBvZiBpbnRlcnJ1cHRlZDogb25seSBvcF9yZXN1bWUgYW5kIG9wX3JvbGxiYWNrIGRvLgojCiMgVGhpcyBmaWxlIGhvbGRzIGZ1bmN0aW9uIGRlZmluaXRpb25zIG9ubHkuIGdlbi5zaCBwdXRzIGh2bGliJ3MgZnVuY3Rpb25zIGluIGZyb250IG9mIGl0IGFuZCBvbmUgbGluZSBhZnRlciBpdCwgYW5kIHRoZSB3aG9sZSB0ZXh0IGlzCiMgcGlubmVkIGJ5IFNIQS0yNTYgaW4gdGhlIHRhc2sncyBjb21tYW5kLiBDYWxscyB0byB0aGUgZnVuY3Rpb25zIG9mIGEgc3RlcHMgZmlsZSBnbyB0aHJvdWdoIEludm9rZS1TdGVwRnVuY3Rpb24uCiMKIyBUaGUgc3RlcHMgZmlsZSBvZiBhIHBhY2thZ2UgKDxwYWNrYWdlPi1zdGVwcy08c2hhOD4ucHNtMSkgZGVmaW5lcywgZm9yIGEgc2VxdWVuY2Ugb2Yga2luZCBLIGFuZCBhIHN0ZXAgTiAobmFtZXMgYXMgaW4gY29udHJhY3Qgc2VjdGlvbiA2LjYpOgojICAgSW52b2tlLVN0ZXAtSy1OICAkRSAkU3RlcCAgICAgc3RhcnRzIHRoZSBzdGVwLiBSZXR1cm5zIHtza2lwLCBkb25lLCBqb2JJZCwgam9iS2luZCwgd29ya307IGEgcmVmdXNhbCBpcyBTdG9wLVdpdGguCiMgICBUZXN0LVN0ZXAtSy1OICAgICRFICRTdGVwICAgICBzYXlzICdkb25lJywgJ3J1bm5pbmcnLCAnZmFpbGVkJyBvciAnbm90ZG9uZScgd2l0aG91dCBjaGFuZ2luZyBhbnl0aGluZzogaXQgY2hlY2tzIHRoZSBlZmZlY3QuCiMgICBGaW5kLVN0ZXAtSy1OICAgICRFICRTdGVwICAgICB0aGUgSUQgb2YgdGhlIHN0ZXAncyBvd24gam9iIHdoZW4gdGhlIGpvdXJuYWwgbG9zdCBpdCAoYSBSZXN1bWUgb2YgYSBzdGVwIHRoYXQgaGFkIHN0YXJ0ZWQgb25lKSwgb3IgJG51bGwuCiMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgVGhlIHJ1bm5lciB0aGVuIHdhdGNoZXMgdGhhdCBqb2IgYnkgaXRzIElEIGluc3RlYWQgb2Ygc3RhcnRpbmcgdGhlIHN0ZXAgYWdhaW4gKEZpbmQtTWlncmF0aW9uSm9iLCBodmxpYikuCiMgICBSZWFkLUpvYi1LLU4gICAgICRFICRTdGVwICAgICBmb3IgYSBzdGVwIHdob3NlIGpvYiBpcyBub3QgYSBIeXBlci1WIG9yIEJJVFMgam9iIChqb2JLaW5kIGNsdXN0ZXIpOiB0aGUgam9iIGFzIFJlYWQtSm9iSW5mbyBzaGFwZXMgaXQuCiMgICBHZXQtUHJvZ3Jlc3MtSy1OICRFICRTdGVwICAgICBmb3IgYW4gYXdhaXQgc3RlcDoge2J5dGVzLCB0b3RhbH0gb2Ygd2hhdCBoYXMgYXJyaXZlZCBzbyBmYXI7IGdyb3d0aCBpcyBwcm9ncmVzcyBhbmQga2VlcHMgdGhlIGhvbGQgbGl2ZS4KIyAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICB7YWxpdmU6IHRydWV9IHNheXMgdGhlIHdvcmsgZ29lcyBvbiB3aXRoIG5vdGhpbmcgbmV3IHRvIGNvdW50OiBwcm9ncmVzcyBtb3ZlcyBvbmNlIGEgbWludXRlIHRoZW4uCiMgICBVbmRvLTxyb2xsYmFjaz4gICRFICRTdGVwICRJZHMgIHdoYXQgYSBzdGVwJ3Mgcm9sbGJhY2sgbmFtZSBzYXlzOyBJZHMgaXMgdGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMuCiMgICBXb3JrLUstTiAgICAgICAgICRFICRTdGVwICAgICB0aGUgbG9uZyBwYXJ0LCBydW4gaW4gYSB3b3JrIHRhc2suIFJldHVybnMgYSBoYXNodGFibGUgb2YgcmVzdWx0cy4KIyAgIEdldC1TYWZlLUsgICAgICAgJEUgICAgICAgICAgIHtjb2RlLCB0ZXh0fTogd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkLCBpbiBwbGFpbiBFbmdsaXNoLgojCiMgQW4gYXdhaXQgc3RlcCAoYSBzdGVwIGRlZmluZWQgd2l0aCBhd2FpdCwgQURSLTAxMTUgc2VjdGlvbiAxLjI6IHRoZSByZWNlaXZlIGhhbGYgb2YgYSBtb3ZlIGJldHdlZW4gdHdvIGhvc3RzKSBzdGFydHMgbm8gam9iIGFuZCBubwojIHdvcmsuIEl0cyBJbnZva2UgZnVuY3Rpb24gaXMgb3B0aW9uYWw7IHRoZSBydW5uZXIgYXNrcyBpdHMgVGVzdCBmdW5jdGlvbiBldmVyeSBwYXNzIHVudGlsIGl0IHNheXMgZG9uZSAob3IgZmFpbGVkKSwgYW5kIHJlYWRzIGl0cwojIEdldC1Qcm9ncmVzcyBmdW5jdGlvbiBmb3IgZ3Jvd3RoLiBOb3RoaW5nIGVuZHMgdGhlIHdhaXQgYnV0IGl0cyBlZmZlY3QsIGEgZmFpbHVyZSwgb3BfcGFpcl9lbmQgKHRoZSBzZXJ2ZXIncyByZWxlYXNlLCBvcHMvc3JjL2xpYi50eHQpLAojIGEgYm9vdCBvciBhIHN0b3BwZWQgcnVubmVyIChpbnRlcnJ1cHRlZCwgYXMgZm9yIGFueSBzdGVwKS4KCmZ1bmN0aW9uIEdldC1SdW5uZXJTZWNvbmRzIHsgcmV0dXJuIDUgfQoKIyAtLS0tIGNhbGxpbmcgYSBmdW5jdGlvbiBvZiBhIHN0ZXBzIGZpbGUgYnkgbmFtZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGVwRnVuY3Rpb24oW3N0cmluZ10kTmFtZSwgJEUsICRTdGVwLCAkRXh0cmEpIHsKICAgICRjbWQgPSBHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGNtZCkgeyByZXR1cm4gJG51bGwgfQogICAgJG91dCA9IEAoJGNtZC5TY3JpcHRCbG9jay5JbnZva2UoJEUsICRTdGVwLCAkRXh0cmEpKQogICAgaWYgKCRvdXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgICRsYXN0ID0gJG91dFskb3V0LkNvdW50IC0gMV0KICAgICMgYSBoYXNodGFibGUgb3IgYSBzdHJpbmcgY29tZXMgYmFjayB3cmFwcGVkOyBhIFtwc2N1c3RvbW9iamVjdF0gbXVzdCBzdGF5IGFzIGl0IGlzIChpdHMgQmFzZU9iamVjdCBoYXMgbm8gcHJvcGVydGllcykKICAgIGlmICgkbGFzdCAtaXMgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNPYmplY3RdKSB7CiAgICAgICAgJGJhc2UgPSAkbGFzdC5wc29iamVjdC5CYXNlT2JqZWN0CiAgICAgICAgaWYgKCRiYXNlIC1pc25vdCBbU3lzdGVtLk1hbmFnZW1lbnQuQXV0b21hdGlvbi5QU0N1c3RvbU9iamVjdF0pIHsgcmV0dXJuICRiYXNlIH0KICAgIH0KICAgIHJldHVybiAkbGFzdAp9CmZ1bmN0aW9uIFRlc3QtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKQp9CiMge2NvZGUsIG1lc3NhZ2V9IG9mIGFuIGV4Y2VwdGlvbiByYWlzZWQgYnkgU3RvcC1XaXRoIChpdCB3cmFwcyB0aHJvdWdoIEludm9rZSBpbnRvIG90aGVyIGV4Y2VwdGlvbnMpLCBvciBhIGdlbmVyaWMgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RvcEVycm9yKCRFcnIpIHsKICAgICR0ZXh0ID0gJycKICAgICRleCA9ICRFcnIuRXhjZXB0aW9uCiAgICB3aGlsZSAoJG51bGwgLW5lICRleCkgeyAkdGV4dCArPSAnICcgKyAkZXguTWVzc2FnZTsgJGV4ID0gJGV4LklubmVyRXhjZXB0aW9uIH0KICAgICRtID0gW3JlZ2V4XTo6TWF0Y2goJHRleHQsICdFQVNZUk1NLVNUT1A6KFthLXpdW2EtejAtOV9dezAsMzl9KTooW14iXSopJykKICAgIGlmICgkbS5TdWNjZXNzKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICRtLkdyb3Vwc1sxXS5WYWx1ZTsgbWVzc2FnZSA9ICRtLkdyb3Vwc1syXS5WYWx1ZS5UcmltKCkgfSB9CiAgICAkbXNnID0gW3N0cmluZ10kRXJyLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICAjIEFuIGFkZHJlc3MgaW4gYW4gZXJyb3Igb2YgYSBjbWRsZXQgaXMgbmV2ZXIgc2hvd24gKGEgZG93bmxvYWQncyBzb3VyY2UgbWF5IGNhcnJ5IGEgdG9rZW4pOiBhbnkgb25lIGlzIHJlcGxhY2VkIGJlZm9yZSB0aGUgdGV4dCBpcyBrZXB0LgogICAgJG1zZyA9IFtyZWdleF06OlJlcGxhY2UoJG1zZywgJyg/aSlcYlthLXpdW2EtejAtOSsuLV17MSw5fTovL1xTKycsICcoYWRkcmVzcyBoaWRkZW4pJykKICAgIGlmICgkbXNnLkxlbmd0aCAtZ3QgNDAwKSB7ICRtc2cgPSAkbXNnLlN1YnN0cmluZygwLCA0MDApIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdjb21tYW5kX2ZhaWxlZCc7IG1lc3NhZ2UgPSAkbXNnIH0KfQpmdW5jdGlvbiBHZXQtU3RlcHNNb2R1bGVQYXRoKCRFKSB7CiAgICAkc2hhID0gW3N0cmluZ10kRS5zdGVwc1NoYQogICAgaWYgKCRzaGEuTGVuZ3RoIC1sdCA4KSB7IHJldHVybiAkbnVsbCB9CiAgICAkdGFpbCA9ICctc3RlcHMtJyArICRzaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJwogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmLk5hbWUuRW5kc1dpdGgoJHRhaWwsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmLkZ1bGxOYW1lIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgTG9hZHMgdGhlIHN0ZXBzIGZpbGUgYW4gZW50cnkgcnVucyBvbiwgYWZ0ZXIgaXRzIFNIQS0yNTYgbWF0Y2hlZCB0aGUgZW50cnkncy4gJGZhbHNlIHdoZW4gaXQgaXMgbm90IHRoZXJlIG9yIHdhcyBjaGFuZ2VkLgpmdW5jdGlvbiBJbXBvcnQtU3RlcHNGb3IoJEUpIHsKICAgICRwYXRoID0gR2V0LVN0ZXBzTW9kdWxlUGF0aCAkRQogICAgaWYgKCRudWxsIC1lcSAkcGF0aCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR0ZXh0ID0gW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJHBhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJHRleHQpIC1uZSBbc3RyaW5nXSRFLnN0ZXBzU2hhKSB7IHJldHVybiAkZmFsc2UgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSAkcGF0aCAtRm9yY2UgLUdsb2JhbCAtRGlzYWJsZU5hbWVDaGVja2luZwogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSBlbnRyeSBjaGFuZ2VzIChldmVyeSBvbmUgaXMgcmVhZCBhZ2FpbiB1bmRlciB0aGUgbXV0ZXgsIHNvIGEgcmVxdWVzdCB0aGF0IGNhbWUgaW4gbWVhbndoaWxlIGlzIG5ldmVyIG92ZXJ3cml0dGVuKSAtLS0tCmZ1bmN0aW9uIEdldC1FbnRyeU9wZW4oJEUpIHsgcmV0dXJuIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRFLnN0YXRlIC1lcSAncnVubmluZycpIH0KZnVuY3Rpb24gVXBkYXRlLUVudHJ5UGVyY2VudCgkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgIGlmICgkc3RlcHMuQ291bnQgLWVxIDApIHsgcmV0dXJuIH0KICAgICRzdW0gPSAwCiAgICBmb3JlYWNoICgkcyBpbiAkc3RlcHMpIHsKICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2RvbmUnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc2tpcHBlZCcpIHsgJHN1bSArPSAxMDAgfSBlbHNlaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgeyAkc3VtICs9IFtpbnRdJHMucGVyY2VudCB9CiAgICB9CiAgICBTZXQtUHJvcCAkRSAncGVyY2VudCcgKFtpbnRdW21hdGhdOjpGbG9vcigkc3VtIC8gJHN0ZXBzLkNvdW50KSkKfQpmdW5jdGlvbiBTZXQtRW50cnlTYWZlKCRFLCAkU2FmZSkgewogICAgaWYgKCRudWxsIC1lcSAkU2FmZSkgeyByZXR1cm4gfQogICAgU2V0LVByb3AgJEUgJ3NhZmVTdGF0ZScgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gW3N0cmluZ10kU2FmZS5jb2RlOyB0ZXh0ID0gW3N0cmluZ10kU2FmZS50ZXh0IH0pCn0KZnVuY3Rpb24gR2V0LURlZmF1bHRTYWZlKCRFLCAkU3RlcCkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AewogICAgICAgIGNvZGUgPSAoW3N0cmluZ10kRS5raW5kICsgJy4nICsgW3N0cmluZ10kU3RlcC5uYW1lKQogICAgICAgIHRleHQgPSAoJ1RoZSBvcGVyYXRpb24gaXMgcGF1c2VkIGF0IHRoZSBzdGVwICInICsgW3N0cmluZ10kU3RlcC50aXRsZSArICciLiBSZXN1bWUgY29udGludWVzIGl0OyBSb2xsIGJhY2sgdW5kb2VzIHdoYXQgaXQgZGlkLicpCiAgICB9Cn0KIyBUaGUgcGxhY2Ugd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkIG5vdywgZnJvbSB0aGUgc3RlcHMgZmlsZSB3aGVuIGl0IHNheXMsIGVsc2UgZ2VuZXJpYy4KZnVuY3Rpb24gVXBkYXRlLUVudHJ5U2FmZSgkRSwgJFN0ZXApIHsKICAgICRzYWZlID0gJG51bGwKICAgICRuYW1lID0gJ0dldC1TYWZlLScgKyBbc3RyaW5nXSRFLmtpbmQKICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkgewogICAgICAgIHRyeSB7ICRzYWZlID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgJHNhZmUgPSAkbnVsbCB9CiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRzYWZlKSB7ICRzYWZlID0gR2V0LURlZmF1bHRTYWZlICRFICRTdGVwIH0KICAgIFNldC1FbnRyeVNhZmUgJEUgJHNhZmUKfQojIFNhdmVzIHRoZSBlbnRyeSBvbmx5IGlmIGl0IGlzIHN0aWxsIHRoZSBvbmUgdGhpcyBwYXNzIHJlYWQ6IGEgcmVxdWVzdCAoUmVzdW1lLCBDbG9zZSkgdGhhdCBjaGFuZ2VkIGl0IG1lYW53aGlsZSB3aW5zLiAkdHJ1ZSB3aGVuIHNhdmVkLgpmdW5jdGlvbiBTYXZlLVJ1bm5lckVudHJ5KCRFLCBbYm9vbF0kUHJvZ3Jlc3MpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cgLW9yIFtpbnRdJG5vdy5yZXZpc2lvbiAtbmUgW2ludF0kRS5yZXZpc2lvbiAtb3IgW2ludF0kbm93LmVwb2NoIC1uZSBbaW50XSRFLmVwb2NoKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFNldC1Qcm9wICRFICdydW5uZXInIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKENvbnZlcnRUby1UaW1lVGV4dCAoW1N5c3RlbS5EaWFnbm9zdGljcy5Qcm9jZXNzXTo6R2V0Q3VycmVudFByb2Nlc3MoKS5TdGFydFRpbWUpKSB9KQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgIGlmICgkUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJEUub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9CiAgICByZXR1cm4gJHRydWUKfQojIEFuIG9wZW4gZW50cnkgZW5kZWQgKHN1Y2NlZWRlZCwgZmFpbGVkLCBjYW5jZWxlZCwgcm9sbGVkX2JhY2spOiBpdHMgZW5kIHRpbWUsIGFuZCBpdHMgaG9sZCBnb2VzLgpmdW5jdGlvbiBTZXQtRW50cnlFbmRlZCgkRSwgW3N0cmluZ10kU3RhdGUpIHsKICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJFN0YXRlCiAgICBTZXQtUHJvcCAkRSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnICQoaWYgKCRTdGF0ZSAtZXEgJ3N1Y2NlZWRlZCcpIHsgMTAwIH0gZWxzZSB7IFtpbnRdJEUucGVyY2VudCB9KQogICAgIyBBIGZvbGRlciB0aGUgcmVxdWVzdCBoYWQgbWFkZSBnb2VzIGFnYWluLCB3aGlsZSBpdCBpcyBlbXB0eS4KICAgIGlmICgkU3RhdGUgLW5lICdzdWNjZWVkZWQnKSB7IHRyeSB7IFJlbW92ZS1NYWRlRm9sZGVycyAkRSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9IH0KICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRub3cgLWFuZCBbaW50XSRub3cuZXBvY2ggLWVxIFtpbnRdJEUuZXBvY2ggLWFuZCBbaW50XSRub3cucmV2aXNpb24gLWVxIFtpbnRdJEUucmV2aXNpb24pIHsKICAgICAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICAgICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFRoZSBlbnRyeSBpcyBpbnRlcnJ1cHRlZDogdGhlIHJ1bm5lciBzdGFydHMgbm90aGluZyBtb3JlIGZvciBpdC4gSXRzIGhvbGQgbGFzdHMgdG8gdGhlIGNlaWxpbmcsIG5vdCB0byBhIHN0YWxsIChjb250cmFjdCAzLjMpLiBUaGUKIyBzdGVwcyB0aGF0IHdlcmUgc3RhcnRpbmcgb3IgcnVubmluZyBhcmUgaW50ZXJydXB0ZWQgdG9vLiBJdCByZWFkcyB0aGUgZW50cnkgYWdhaW4gZmlyc3QsIGFuZCBsZWF2ZXMgb25lIGEgcmVxdWVzdCBoYXMgdGFrZW4uCmZ1bmN0aW9uIFNldC1FbnRyeUludGVycnVwdGVkKFtzdHJpbmddJE9wSWQsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRFID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkRSkpIHsgcmV0dXJuIH0KICAgICAgICAjIFRoZSBzdGVwcyBmaWxlIHNheXMgd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkOyB3aXRob3V0IGl0IHRoZSB0ZXh0IGlzIGdlbmVyaWMuCiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbXBvcnQtU3RlcHNGb3IgJEUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgU2V0LVByb3AgJEUgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkczsgYnJlYWsgfSB9CiAgICAgICAgIyB0aGUgaG9sZCBmaXJzdDogYW55b25lIHdobyBzZWVzIHRoZSBlbnRyeSBpbnRlcnJ1cHRlZCBmaW5kcyB0aGUgaG9sZCBhbHJlYWR5IGF0IGl0cyBjZWlsaW5nIChhIHJlYWRlciB0YWtlcyBubyBsb2NrKQogICAgICAgIGlmIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgJE9wSWQpKSB7CiAgICAgICAgICAgICRoID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkT3BJZCkgJ2hvbGQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGgpIHsgU2V0LUhvc3RIb2xkRmllbGRzICRPcElkIEB7IHN0YWxsZWRMaW1pdFNlY29uZHMgPSAkaC5jZWlsaW5nU2Vjb25kczsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgICAgIH0KICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQoKIyAtLS0tIGEgcHJvY2VzcyB0aGUgZW50cnkgbmFtZXMgaXMgc3RpbGwgdGhlIG9uZSB0aGF0IHdyb3RlIGl0IChhbiBpbmxpbmUgb3BlcmF0aW9uLCBzdWNoIGFzIHZtX2RlbGV0ZSwgaGFzIG5vIHJ1bm5lcikgLS0tLQpmdW5jdGlvbiBUZXN0LU93bmVyQWxpdmUoJEUpIHsKICAgICRyID0gR2V0LVByb3AgJEUgJ3J1bm5lcicKICAgIGlmICgkbnVsbCAtZXEgJHIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkcHJvY0lkID0gW2ludF0oR2V0LVByb3AgJHIgJ3BpZCcpCiAgICAkcCA9IEdldC1Qcm9jZXNzIC1JZCAkcHJvY0lkIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRwKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHN0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHIgJ3N0YXJ0ZWRBdCcpCiAgICBpZiAoJG51bGwgLWVxICRzdGFydGVkKSB7IHJldHVybiAkdHJ1ZSB9CiAgICByZXR1cm4gKFttYXRoXTo6QWJzKCgkcC5TdGFydFRpbWUuVG9Vbml2ZXJzYWxUaW1lKCkgLSAkc3RhcnRlZCkuVG90YWxTZWNvbmRzKSAtbHQgNSkKfQoKIyAtLS0tIGF0IHN0YXJ0OiBhIGJvb3QsIG9yIGEgcnVubmVyIHRoYXQgc3RvcHBlZCwgaW50ZXJydXB0cyBldmVyeSBvcGVuIGVudHJ5OyBub3RoaW5nIGlzIHN0YXJ0ZWQgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RhcnR1cFNjYW4gewogICAgJGJvb3QgPSBHZXQtSG9zdEJvb3RUaW1lCiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJHdyaXR0ZW4gPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGUgJ2Jvb3RUaW1lJykKICAgICAgICAkcmVib290ZWQgPSAoJG51bGwgLW5lICR3cml0dGVuIC1hbmQgJGJvb3QgLWd0ICR3cml0dGVuLkFkZFNlY29uZHMoMzApKQogICAgICAgIGlmICgkcmVib290ZWQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdob3N0X3Jlc3RhcnRlZCcgJ1RoZSBob3N0IHJlc3RhcnRlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlLmFja0F0KSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgcnVubmVyIHN0b3BwZWQgd2hpbGUgdGhpcyBvcGVyYXRpb24gd2FzIGJldHdlZW4gc3RlcHMuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICB9Cn0KCiMgVXAgdG8gNSBtaW51dGVzIGZvciB0aGUgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSAoYW5kIHRoZSBjbHVzdGVyIHNlcnZpY2Ugb24gYSBub2RlKSB0byBydW46IG5vIGNoZWNrIGlzIG1hZGUgYmVmb3JlLgpmdW5jdGlvbiBXYWl0LUh5cGVyVlNlcnZpY2VzIHsKICAgICR1bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRNaW51dGVzKDUpCiAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkdW50aWwpIHsKICAgICAgICAkb2sgPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRuIGluIEAoJ3ZtbXMnLCAnQ2x1c1N2YycpKSB7CiAgICAgICAgICAgICRzID0gR2V0LVNlcnZpY2UgLU5hbWUgJG4gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkcyAtYW5kIFtzdHJpbmddJHMuU3RhcnRUeXBlIC1uZSAnRGlzYWJsZWQnIC1hbmQgW2ludF0kcy5TdGF0dXMgLW5lIDQpIHsgJG9rID0gJGZhbHNlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRvaykgeyByZXR1cm4gJHRydWUgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQoKIyAtLS0tIGEgc3RlcCAtLS0tCmZ1bmN0aW9uIENvbXBsZXRlLVN0ZXAoJEUsICRTdGVwKSB7CiAgICBmb3JlYWNoICgkaSBpbiBAKCRTdGVwLm91dHB1dHMpKSB7CiAgICAgICAgJG8gPSBAKCRFLm91dHB1dHMpW1tpbnRdJGldCiAgICAgICAgaWYgKFtzdHJpbmddJG8uc3RhdGUgLWVxICdwbGFubmVkJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdleGlzdHMnIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnZG9uZSc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBwZXJjZW50ID0gMTAwIH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRuZXh0ID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCRuZXh0LkNvdW50IC1ndCAwKSB7IFVwZGF0ZS1FbnRyeVNhZmUgJEUgJG5leHRbMF0gfQp9CmZ1bmN0aW9uIFN0b3AtU3RlcEZhaWxlZCgkRSwgJFN0ZXAsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRlcnIgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdmYWlsZWQnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkZXJyIH0KICAgIFNldC1Qcm9wICRFICdlcnJvcicgJGVycgogICAgaWYgKFtzdHJpbmddJFN0ZXAub25GYWlsIC1lcSAnZW5kJykgewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgaWYgKCRDb2RlIC1lcSAnY2FuY2VsZWQnKSB7ICRzdGF0ZSA9ICdjYW5jZWxlZCcgfQogICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgIFNldC1FbnRyeUVuZGVkICRFICRzdGF0ZQogICAgICAgIHJldHVybgogICAgfQogICAgIyBUaGUgZW50cnkgc3RheXMgb3BlbiBhbmQgaW50ZXJydXB0ZWQ6IFJlc3VtZSBvciBSb2xsIGJhY2sgZGVjaWRlLCBhbmQgdGhlIGhvbGQgbGFzdHMgdG8gaXRzIGNlaWxpbmcuCiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICRDb2RlICRNZXNzYWdlCn0KZnVuY3Rpb24gVGVzdC1TdGVwQXdhaXQoJFN0ZXApIHsgcmV0dXJuICgoR2V0LVByb3AgJFN0ZXAgJ2F3YWl0JykgLWVxICR0cnVlKSB9CmZ1bmN0aW9uIFN0YXJ0LVN0ZXAoJEUsICRTdGVwKSB7CiAgICAka2luZCA9IFtzdHJpbmddJEUua2luZAogICAgJGZuID0gJ0ludm9rZS1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHRlc3QgPSAnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgJGF3YWl0ID0gVGVzdC1TdGVwQXdhaXQgJFN0ZXAKICAgICMgQW4gYXdhaXQgc3RlcCBpcyBpdHMgVGVzdCBmdW5jdGlvbjsgYW55IG90aGVyIHN0ZXAgaXMgaXRzIEludm9rZSBmdW5jdGlvbi4KICAgIGlmICgoJGF3YWl0IC1hbmQgLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJHRlc3QpKSAtb3IgKC1ub3QgJGF3YWl0IC1hbmQgLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdub3Rfc3VwcG9ydGVkJyAnVGhpcyB2ZXJzaW9uIG9mIHRoZSBydW5uZXIgaGFzIG5vIHN1Y2ggc3RlcC4nOyByZXR1cm4gfQogICAgIyBBIHN0ZXAgdGhhdCBpcyBzdGFydGVkIGFnYWluIChhZnRlciBhIFJlc3VtZSkgZmlyc3QgYXNrcyB3aGV0aGVyIGl0cyBlZmZlY3QgaXMgYWxyZWFkeSB0aGVyZSwgYW5kIHRoZW4gd2hldGhlciB0aGUgam9iIGl0IGhhZCBzdGFydGVkCiAgICAjIGlzIHN0aWxsIHRoZXJlIHVuZGVyIGFuIElEIHRoZSBqb3VybmFsIGxvc3Q6IHRoYXQgam9iIGlzIHdhdGNoZWQsIGFuZCB0aGUgc3RlcCBpcyBub3Qgc3RhcnRlZCBhIHNlY29uZCB0aW1lLgogICAgaWYgKFtpbnRdJFN0ZXAuYXR0ZW1wdCAtZ3QgMSkgewogICAgICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkdGVzdCkgewogICAgICAgICAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gJHRlc3QgJEUgJFN0ZXAgJG51bGwKICAgICAgICAgICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdkb25lJykgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgfQogICAgICAgICRmaW5kID0gJ0ZpbmQtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICAgICBpZiAoLW5vdCAkYXdhaXQgLWFuZCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZpbmQpKSB7CiAgICAgICAgICAgICRsb3N0ID0gJycKICAgICAgICAgICAgdHJ5IHsgJGxvc3QgPSBbc3RyaW5nXShJbnZva2UtU3RlcEZ1bmN0aW9uICRmaW5kICRFICRTdGVwICRudWxsKSB9IGNhdGNoIHsgJGxvc3QgPSAnJyB9CiAgICAgICAgICAgIGlmICgkbG9zdCAtbmUgJycpIHsKICAgICAgICAgICAgICAgICMgQXR0YWNoZWQ6IHRoZSBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcsIGFzIGZvciBhIGpvYiB0aGUgc3RlcCBzdGFydGVkIGl0c2VsZi4KICAgICAgICAgICAgICAgICRsb3N0S2luZCA9ICd2bW1zJwogICAgICAgICAgICAgICAgaWYgKFRlc3QtU3RlcEZ1bmN0aW9uICgnUmVhZC1Kb2ItJyArICRraW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lKSkgeyAkbG9zdEtpbmQgPSAnY2x1c3RlcicgfQogICAgICAgICAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdzdGFydGluZyc7IGVycm9yID0gJG51bGw7IGpvYklkID0gJGxvc3Q7IGpvYktpbmQgPSAkbG9zdEtpbmQ7IGF0dGFjaGVkID0gJHRydWUgfQogICAgICAgICAgICAgICAgVXBkYXRlLUVudHJ5U2FmZSAkRSAkU3RlcAogICAgICAgICAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUpKSB7IHJldHVybiB9CiAgICAgICAgICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3J1bm5pbmcnOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICAgICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3N0YXJ0aW5nJzsgc3RhcnRpbmdBdCA9IChHZXQtTm93VGV4dCk7IGVycm9yID0gJG51bGwgfQogICAgaWYgKCRudWxsIC1lcSAkRS5zdGFydGVkQXQpIHsgU2V0LVByb3AgJEUgJ3N0YXJ0ZWRBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICBVcGRhdGUtRW50cnlTYWZlICRFICRTdGVwCiAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZSkpIHsgcmV0dXJuIH0KICAgICRyID0gJG51bGwKICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pIHsKICAgICAgICB0cnkgeyAkciA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICB9CiAgICBpZiAoJGF3YWl0IC1hbmQgJG51bGwgLW5lICRyIC1hbmQgKFtzdHJpbmddKEdldC1GaWVsZCAkciAnam9iSWQnKSAtbmUgJycgLW9yICRudWxsIC1uZSAoR2V0LUZpZWxkICRyICd3b3JrJykpKSB7CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdub3Rfc3VwcG9ydGVkJyAnQSB3YWl0aW5nIHN0ZXAgc3RhcnRzIG5vIGpvYi4nCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnc2tpcCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc2tpcHBlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAkam9iSWQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkam9iSWQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgfQogICAgJHdvcmsgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkd29yayA9IEdldC1GaWVsZCAkciAnd29yaycgfQogICAgaWYgKCRqb2JJZCAtbmUgJycpIHsKICAgICAgICAjIFRoZSBqb2IncyBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcuCiAgICAgICAgJGpvYktpbmQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYktpbmQnKQogICAgICAgIGlmICgkam9iS2luZCAtbmUgJ2JpdHMnIC1hbmQgJGpvYktpbmQgLW5lICdjbHVzdGVyJykgeyAkam9iS2luZCA9ICd2bW1zJyB9CiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBqb2JJZCA9ICRqb2JJZDsgam9iS2luZCA9ICRqb2JLaW5kIH0KICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3J1bm5pbmcnOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIGlmICgkbnVsbCAtbmUgJHdvcmspIHsgU3RhcnQtV29ya1Rhc2sgJEUgJFN0ZXAgfQogICAgaWYgKCRqb2JJZCAtZXEgJycgLWFuZCAkbnVsbCAtZXEgJHdvcmsgLWFuZCAkbnVsbCAtbmUgJHIgLWFuZCAoR2V0LUZpZWxkICRyICdkb25lJykgLWVxICR0cnVlKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXAgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSB3b3JrIHRhc2tzOiB0aGUgbG9uZyBwYXJ0IG9mIGEgc3RlcCAoYSBoYXNoLCBhIGxpc3QgY2hlY2spIHJ1bnMgaW4gYSB0YXNrIG9mIGl0cyBvd24sIGFuZCB0aGUgbG9vcCBvbmx5IHdhdGNoZXMgaXQgLS0tLQpmdW5jdGlvbiBHZXQtV29ya1Rhc2tOYW1lKFtzdHJpbmddJE9wSWQsIFtpbnRdJEluZGV4KSB7IHJldHVybiAoJ0Vhc3lSTU0gSHlwZXItViB3b3JrICcgKyAkT3BJZCArICcgJyArIFtzdHJpbmddJEluZGV4KSB9CmZ1bmN0aW9uIFN0YXJ0LVdvcmtUYXNrKCRFLCAkU3RlcCkgewogICAgJG5hbWUgPSBHZXQtV29ya1Rhc2tOYW1lIChbc3RyaW5nXSRFLm9wSWQpIChbaW50XSRTdGVwLmluZGV4KQogICAgJHByZWZpeCA9ICJgJEh2TW9kZT0nd29yayc7YCRIdk9wPSciICsgW3N0cmluZ10kRS5vcElkICsgIic7YCRIdlN0ZXA9IiArIFtzdHJpbmddJFN0ZXAuaW5kZXggKyAnOycKICAgIFJlZ2lzdGVyLU9wVGFzayAkbmFtZSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRIdlJ1blNoYSAkcHJlZml4KSAkZmFsc2UKICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgd29yayA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB0YXNrID0gJG5hbWU7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCk7IHN0YXRlID0gJ3J1bm5pbmcnIH0gfQogICAgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJG5hbWUKfQpmdW5jdGlvbiBSZW1vdmUtV29ya1Rhc2soW3N0cmluZ10kTmFtZSkgewogICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkTmFtZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgUnVucyBpbiB0aGUgd29yayB0YXNrOiB0aGUgc3RlcHMgZmlsZSdzIFdvcmstSy1OIGZ1bmN0aW9uLCB0aGVuIHRoZSByZXN1bHQgaW50byB0aGUgc3RlcCwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIEludm9rZS1PcFdvcmsoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsKICAgICRlID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICBpZiAoJG51bGwgLWVxICRlIC1vciAtbm90IChJbXBvcnQtU3RlcHNGb3IgJGUpKSB7IHJldHVybiB9CiAgICAkc3RlcCA9IEAoJGUuc3RlcHMpWyRJbmRleF0KICAgICRzdGF0ZSA9ICdkb25lJwogICAgJHJlc3VsdCA9ICRudWxsCiAgICAkZXJyID0gJG51bGwKICAgIHRyeSB7ICRyZXN1bHQgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnV29yay0nICsgW3N0cmluZ10kZS5raW5kICsgJy0nICsgW3N0cmluZ10kc3RlcC5uYW1lKSAkZSAkc3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkc3RhdGUgPSAnZmFpbGVkJwogICAgICAgICRlcnIgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICB9CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93KSB7IHJldHVybiB9CiAgICAgICAgJHMgPSBAKCRub3cuc3RlcHMpWyRJbmRleF0KICAgICAgICAkdyA9IEdldC1Qcm9wICRzICd3b3JrJwogICAgICAgIGlmICgkbnVsbCAtZXEgJHcpIHsgcmV0dXJuIH0KICAgICAgICBTZXQtUHJvcCAkdyAnc3RhdGUnICRzdGF0ZQogICAgICAgIFNldC1Qcm9wICRzICd3b3JrUmVzdWx0JyAkcmVzdWx0CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZXJyKSB7IFNldC1Qcm9wICRzICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGVyci5jb2RlOyBtZXNzYWdlID0gJGVyci5tZXNzYWdlIH0pIH0KICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJG5vdwogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gd2F0Y2hpbmcgYSBydW5uaW5nIHN0ZXAgLS0tLQojIEJJVFMgc2F5cyBhIHNpemUgaXQgZG9lcyBub3Qga25vdyBhcyBVSW50NjQuTWF4VmFsdWUsIHdoaWNoIGRvZXMgbm90IGZpdCBhIFtsb25nXTogaXQgaXMgLTEgaGVyZSwgbmV2ZXIgYW4gZXhjZXB0aW9uLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RlcEJ5dGVzKCRWYWx1ZSkgewogICAgJHUgPSBbdWludDY0XTAKICAgIHRyeSB7ICR1ID0gW3VpbnQ2NF0kVmFsdWUgfSBjYXRjaCB7IHJldHVybiBbbG9uZ10tMSB9CiAgICBpZiAoJHUgLWd0IFt1aW50NjRdW2xvbmddOjpNYXhWYWx1ZSkgeyByZXR1cm4gW2xvbmddLTEgfQogICAgcmV0dXJuIFtsb25nXSR1Cn0KIyAkRmFjdHMgKGEgaGFzaHRhYmxlIHRoZSBjYWxsZXIgaGFuZHMgaW4pIGdldHMgd2hhdCB0aGUgam91cm5hbCdzIGpvYiByZWNvcmQgZG9lcyBub3Qga2VlcDogdGhlIEJJVFMgc3RhdGUncyBuYW1lIGFuZCB0aGUgYnl0ZSBjb3VudHMuCmZ1bmN0aW9uIFJlYWQtU3RlcEpvYigkU3RlcCwgJEZhY3RzID0gJG51bGwpIHsKICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJykgewogICAgICAgICRqID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGopIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgICAgICMgQklUUyBzdGF0ZXMgbWFwcGVkIHRvIHRoZSBDSU0gam9iIHN0YXRlcyB0aGUgam91cm5hbCBrZWVwczogdHJhbnNmZXJyZWQgaXMgNywgYW4gZXJyb3IgaXMgMTAsIGNhbmNlbGxlZCBpcyA4LgogICAgICAgICRzdGF0ZSA9IDQKICAgICAgICAkbmFtZSA9IFtzdHJpbmddJGouSm9iU3RhdGUKICAgICAgICBpZiAoJG5hbWUgLWVxICdUcmFuc2ZlcnJlZCcpIHsgJHN0YXRlID0gNyB9IGVsc2VpZiAoJG5hbWUgLWVxICdFcnJvcicpIHsgJHN0YXRlID0gMTAgfSBlbHNlaWYgKCRuYW1lIC1lcSAnQ2FuY2VsbGVkJykgeyAkc3RhdGUgPSA4IH0KICAgICAgICAkZ290ID0gQ29udmVydFRvLVN0ZXBCeXRlcyAkai5CeXRlc1RyYW5zZmVycmVkCiAgICAgICAgJHRvdGFsID0gQ29udmVydFRvLVN0ZXBCeXRlcyAkai5CeXRlc1RvdGFsCiAgICAgICAgaWYgKCRudWxsIC1uZSAkRmFjdHMpIHsgJEZhY3RzWydzdGF0ZU5hbWUnXSA9ICRuYW1lOyAkRmFjdHNbJ2J5dGVzJ10gPSAkZ290OyAkRmFjdHNbJ3RvdGFsJ10gPSAkdG90YWwgfQogICAgICAgICRwY3QgPSAwCiAgICAgICAgaWYgKCR0b3RhbCAtZ3QgMCAtYW5kICRnb3QgLWdlIDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpNaW4oMTAwLCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGdvdCAvIFtkb3VibGVdJHRvdGFsKSkgfQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkdHJ1ZTsgam9iU3RhdGUgPSAkc3RhdGU7IHBlcmNlbnQgPSAkcGN0OyBlcnJvckNvZGUgPSAkKGlmICgkc3RhdGUgLWVxIDEwKSB7IDEgfSBlbHNlIHsgMCB9KTsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIH0KICAgIHJldHVybiAoUmVhZC1Kb2JJbmZvIChbc3RyaW5nXSRTdGVwLmpvYklkKSkKfQojIFRoZSBieXRlIGNhcCBvZiBhIHN0ZXAncyBCSVRTIGpvYjogb3B0LWluLCBhbmQgb25seSBmb3IgYSBzdGVwIHdob3NlIHN0ZXBzIGZpbGUgaGFzIGEgR2V0LUNhcC08a2luZD4tPHN0ZXA+IGZ1bmN0aW9uLiBJdCByZXR1cm5zCiMge21heCwgY29kZSwgdGV4dCwgdW5rbm93bkNvZGUsIHVua25vd25UZXh0fS4gQSBzdGVwIHdpdGhvdXQgb25lIGlzIHdhdGNoZWQgYXMgYmVmb3JlOiBubyBjYXAuCmZ1bmN0aW9uIEdldC1TdGVwQnl0ZUNhcCgkRSwgJFN0ZXApIHsKICAgICRmbiA9ICdHZXQtQ2FwLScgKyBbc3RyaW5nXSRFLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IHJldHVybiAkbnVsbCB9CiAgICAkY2FwID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkZm4gJEUgJFN0ZXAgJG51bGwKICAgIGlmICgkbnVsbCAtZXEgJGNhcCAtb3IgW2xvbmddKEdldC1Qcm9wICRjYXAgJ21heCcpIC1sZSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGNhcAp9CiMgV2hhdCB0aGUgYnl0ZSBjb3VudHMgc2F5IGFnYWluc3QgYSBjYXA6ICcnICh3aXRoaW4gaXQpLCAnb3ZlcicgKG1vcmUgd2FzIGZldGNoZWQsIG9yIGFubm91bmNlZCwgdGhhbiB0aGUgY2FwKSBvciAndW5rbm93bicgKGJ5dGVzIGFyZSBjb21pbmcgYW5kCiMgdGhlIHNpemUgd2FzIG5ldmVyIHNhaWQpLiBUaGUgY291bnRzIGFyZSByZWFkIHdoaWxlIHRoZSBqb2IgcnVucywgc28gYSBqb2IgbGFyZ2VyIHRoYW4gdGhlIGNhcCBpcyBzdG9wcGVkLCBub3Qgb25seSBmb3VuZCBvdXQgYXQgaXRzIGVuZC4KZnVuY3Rpb24gR2V0LVN0ZXBDYXBWZXJkaWN0KCRGYWN0cywgJENhcCkgewogICAgaWYgKCRudWxsIC1lcSAkQ2FwKSB7IHJldHVybiAnJyB9CiAgICAkbWF4ID0gW2xvbmddKEdldC1Qcm9wICRDYXAgJ21heCcpCiAgICBpZiAoW2xvbmddJEZhY3RzWydieXRlcyddIC1ndCAkbWF4IC1vciBbbG9uZ10kRmFjdHNbJ3RvdGFsJ10gLWd0ICRtYXgpIHsgcmV0dXJuICdvdmVyJyB9CiAgICBpZiAoW2xvbmddJEZhY3RzWydieXRlcyddIC1ndCAwIC1hbmQgW2xvbmddJEZhY3RzWyd0b3RhbCddIC1sdCAwIC1hbmQgW3N0cmluZ10kRmFjdHNbJ3N0YXRlTmFtZSddIC1lcSAnVHJhbnNmZXJyaW5nJykgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIElEIGxpc3QgYSBzdGVwJ3Mgcm9sbGJhY2sgZ2V0cyAodGhlIElEcyB0aGUgam91cm5hbCBrZXB0IGZvciB0aGlzIG9wZXJhdGlvbiksIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtU3RlcFJvbGxiYWNrSWRzKCRFKSB7CiAgICAkcmF3ID0gR2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJEUub3BJZCkgJ2lkcycKICAgIGlmICgkbnVsbCAtbmUgJHJhdyAtYW5kIFtzdHJpbmddJHJhdyAtbmUgJycpIHsgcmV0dXJuIEAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJHJhdykpIH0KICAgIHJldHVybiAkbnVsbAp9CiMgQSBCSVRTIGpvYiB0aGF0IGJyb2tlIGl0cyBjYXA6IHRoZSBqb2IgaXMgY2FuY2VsbGVkIGJ5IGl0cyBJRCwgdGhlIHN0ZXAncyBvd24gcm9sbGJhY2sgcmVtb3ZlcyB3aGF0IGl0IHdyb3RlICh0aGUgcGFydGlhbCBmaWxlKSwgYW5kIHRoZSBzdGVwIGZhaWxzIHdpdGgKIyB0aGUgY2FwJ3MgY29kZS4gQSByb2xsYmFjayB0aGF0IGNhbm5vdCBmaW5pc2ggaXMgbGVmdCBmb3IgUm9sbCBiYWNrOyB0aGUgZmFpbHVyZSBpcyB0aGUgc2FtZS4KZnVuY3Rpb24gU3RvcC1TdGVwT3ZlckNhcCgkRSwgJFN0ZXAsICRDYXAsIFtzdHJpbmddJFZlcmRpY3QpIHsKICAgICRjb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAnY29kZScpCiAgICAkdGV4dCA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3RleHQnKQogICAgaWYgKCRWZXJkaWN0IC1lcSAndW5rbm93bicpIHsgJGNvZGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd1bmtub3duQ29kZScpOyAkdGV4dCA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3Vua25vd25UZXh0JykgfQogICAgdHJ5IHsKICAgICAgICAkam9iID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGpvYikgeyBSZW1vdmUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJHJiID0gR2V0LVByb3AgJFN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycgLWFuZCAoVGVzdC1TdGVwRnVuY3Rpb24gKCdVbmRvLScgKyBbc3RyaW5nXSRyYikpKSB7CiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVW5kby0nICsgW3N0cmluZ10kcmIpICRFICRTdGVwIChHZXQtU3RlcFJvbGxiYWNrSWRzICRFKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICB9CiAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJGNvZGUgJHRleHQKfQojIEEgQklUUyBqb2IgdGhhdCBpcyBub3QgZ29pbmc6IFN1c3BlbmRlZCAobm9ib2R5IHJlc3VtZXMgYSBqb2Igbm9ib2R5IHN1c3BlbmRlZCkgaXMgcmVzdW1lZCBvbmNlOyBvbmUgdGhhdCBzdGF5cyBTdXNwZW5kZWQsIG9yIGluIGEgdHJhbnNpZW50IGVycm9yCiMgKEJJVFMgcmV0cmllcyBieSBpdHNlbGYpLCBmb3IgbG9uZ2VyIHRoYW4gaXRzIGdyYWNlIGlzIGEgZmFpbHVyZSBvZiB0aGUgc3RlcCwgbm90IGEgd2FpdCB0byB0aGUgaG9sZCdzIGNlaWxpbmcuIFJldHVybnMgJHRydWUgd2hlbiB0aGUgc3RlcCB3YXMgc3RvcHBlZC4KZnVuY3Rpb24gVGVzdC1TdGVwSm9iU3R1Y2soJEUsICRTdGVwLCAkRmFjdHMpIHsKICAgICRpZHggPSBbaW50XSRTdGVwLmluZGV4CiAgICAkbmFtZSA9IFtzdHJpbmddJEZhY3RzWydzdGF0ZU5hbWUnXQogICAgaWYgKCRuYW1lIC1uZSAnU3VzcGVuZGVkJyAtYW5kICRuYW1lIC1uZSAnVHJhbnNpZW50RXJyb3InKSB7CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU2luY2UnKSkgeyAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBzdHVja1NpbmNlID0gJG51bGw7IHN0dWNrU3RhdGUgPSAkbnVsbCB9IH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9CiAgICAkc2luY2UgPSBHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTaW5jZScKICAgIGlmICgkbnVsbCAtZXEgJHNpbmNlIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTdGF0ZScpIC1uZSAkbmFtZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHN0dWNrU2luY2UgPSAoR2V0LU5vd1RleHQpOyBzdHVja1N0YXRlID0gJG5hbWUgfQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1N1c3BlbmRlZCcpIHsKICAgICAgICAgICAgdHJ5IHsgJGogPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpOyBpZiAoJG51bGwgLWVxICRqKSB7IHRocm93ICdUaGUgZG93bmxvYWQgam9iIHdhcyBub3QgZm91bmQuJyB9OyAkbnVsbCA9IFJlc3VtZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGogLUFzeW5jaHJvbm91cyAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0KICAgICRncmFjZSA9IDEyMAogICAgaWYgKCRuYW1lIC1lcSAnVHJhbnNpZW50RXJyb3InKSB7ICRncmFjZSA9IDkwMCB9CiAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtIChDb252ZXJ0VG8tVXRjVGltZSAkc2luY2UpKS5Ub3RhbFNlY29uZHMgLWx0ICRncmFjZSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR3aGF0ID0gJ2ZhaWxpbmcgYW5kIHJldHJ5aW5nJwogICAgaWYgKCRuYW1lIC1lcSAnU3VzcGVuZGVkJykgeyAkd2hhdCA9ICdzdXNwZW5kZWQnIH0KICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGRvd25sb2FkIGpvYiBoYXMgYmVlbiAnICsgJHdoYXQgKyAnIGZvciBtb3JlIHRoYW4gJyArIFtzdHJpbmddW2ludF0oJGdyYWNlIC8gNjApICsgJyBtaW51dGVzLiBSZXN1bWUgc3RhcnRzIGl0IGFnYWluOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gV2F0Y2gtU3RlcCgkRSwgJFN0ZXApIHsKICAgICRpZHggPSBbaW50XSRTdGVwLmluZGV4CiAgICAka2luZCA9IFtzdHJpbmddJEUua2luZAogICAgJG5hbWUgPSBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICR3ID0gR2V0LVByb3AgJFN0ZXAgJ3dvcmsnCiAgICBpZiAoJG51bGwgLW5lICR3KSB7CiAgICAgICAgJHdzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICR3ICdzdGF0ZScpCiAgICAgICAgaWYgKCR3c3RhdGUgLWVxICdkb25lJykgeyBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzayk7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2ZhaWxlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLVdvcmtUYXNrIChbc3RyaW5nXSR3LnRhc2spCiAgICAgICAgICAgICR3aHkgPSBHZXQtUHJvcCAkU3RlcCAnZXJyb3InCiAgICAgICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAoW3N0cmluZ10oR2V0LVByb3AgJHdoeSAnY29kZScpKSAoW3N0cmluZ10oR2V0LVByb3AgJHdoeSAnbWVzc2FnZScpKQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgJHQgPSBHZXQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKFtzdHJpbmddJHcudGFzaykgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAkeW91bmcgPSAoKFtkYXRldGltZV06OlV0Y05vdyAtIChDb252ZXJ0VG8tVXRjVGltZSAkdy5zdGFydGVkQXQpKS5Ub3RhbFNlY29uZHMgLWx0IDMwKQogICAgICAgIGlmICgtbm90ICR5b3VuZyAtYW5kICgkbnVsbCAtZXEgJHQgLW9yIFtzdHJpbmddJHQuU3RhdGUgLW5lICdSdW5uaW5nJykpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ3dvcmtfc3RvcHBlZCcgJ1RoZSB3b3JrIHRhc2sgc3RvcHBlZCBiZWZvcmUgaXQgZmluaXNoZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JJZCAtbmUgJycpIHsKICAgICAgICAkZmFjdHMgPSBAe30KICAgICAgICAjIEEgY2x1c3RlcidzIG1vdmUgaGFzIG5vIGpvYiBvYmplY3Q6IHRoZSBzdGVwcyBmaWxlIHJlYWRzIHRoZSByb2xlIGFuZCBhbnN3ZXJzIGluIGEgam9iJ3Mgc2hhcGUgKGtpbmQgY2x1c3RlcikuCiAgICAgICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2NsdXN0ZXInKSB7ICRpbmZvID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1JlYWQtSm9iLScgKyAka2luZCArICctJyArICRuYW1lKSAkRSAkU3RlcCAkbnVsbCB9IGVsc2UgeyAkaW5mbyA9IFJlYWQtU3RlcEpvYiAkU3RlcCAkZmFjdHMgfQogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IGpvYiA9ICRpbmZvIH0KICAgICAgICBpZiAoLW5vdCAkaW5mby5mb3VuZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnam9iX3ZhbmlzaGVkJyAnVGhlIGpvYiBjYW5ub3QgYmUgZm91bmQgYW55IG1vcmUsIGFuZCB3YXMgbm90IHNlZW4gdG8gZmluaXNoLic7IHJldHVybiB9CiAgICAgICAgJHN0YXRlID0gW2ludF0kaW5mby5qb2JTdGF0ZQogICAgICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJyAtYW5kICRmYWN0cy5Db250YWluc0tleSgnc3RhdGVOYW1lJykpIHsKICAgICAgICAgICAgJGNhcCA9IEdldC1TdGVwQnl0ZUNhcCAkRSAkU3RlcAogICAgICAgICAgICAkdmVyZGljdCA9IEdldC1TdGVwQ2FwVmVyZGljdCAkZmFjdHMgJGNhcAogICAgICAgICAgICBpZiAoJHZlcmRpY3QgLW5lICcnKSB7IFN0b3AtU3RlcE92ZXJDYXAgJEUgJFN0ZXAgJGNhcCAkdmVyZGljdDsgcmV0dXJuIH0KICAgICAgICAgICAgaWYgKChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIC1hbmQgKFRlc3QtU3RlcEpvYlN0dWNrICRFICRTdGVwICRmYWN0cykpIHsgcmV0dXJuIH0KICAgICAgICB9CiAgICAgICAgaWYgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgewogICAgICAgICAgICAkcHJvZ3Jlc3MgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgcGVyY2VudCA9IFtpbnRdJGluZm8ucGVyY2VudCB9CiAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICRwcm9ncmVzcwogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgNyAtYW5kIFtpbnRdJGluZm8uZXJyb3JDb2RlIC1lcSAwKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA4KSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY2FuY2VsZWQnICdUaGUgam9iIHdhcyBjYW5jZWxlZC4nOyByZXR1cm4gfQogICAgICAgICR0ZXh0ID0gW3N0cmluZ10kaW5mby5lcnJvckRlc2NyaXB0aW9uCiAgICAgICAgaWYgKCR0ZXh0IC1lcSAnJykgeyAkdGV4dCA9ICdUaGUgam9iIGVuZGVkIHdpdGggSHlwZXItViBlcnJvciBjb2RlICcgKyBbc3RyaW5nXSRpbmZvLmVycm9yQ29kZSArICcuJyB9CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJHRleHQKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgQSBzdGVwIHdpdGggbm8gam9iOiBhc2sgZm9yIGl0cyBlZmZlY3QuCiAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdUZXN0LVN0ZXAtJyArICRraW5kICsgJy0nICsgJG5hbWUpICRFICRTdGVwICRudWxsCiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZmFpbGVkJykgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHN0ZXAgZGlkIG5vdCBoYXZlIHRoZSBlZmZlY3QgaXQgc2hvdWxkLic7IHJldHVybiB9CiAgICBpZiAoVGVzdC1TdGVwQXdhaXQgJFN0ZXApIHsgVXBkYXRlLUF3YWl0UHJvZ3Jlc3MgJEUgJFN0ZXAgfQp9CiMgQW4gYXdhaXQgc3RlcCdzIHByb2dyZXNzOiB3aGF0IGhhcyBhcnJpdmVkIChHZXQtUHJvZ3Jlc3MtSy1OKSwgc2F2ZWQgb25seSB3aGVuIGl0IGdyZXcsIHNvIHRoYXQgYSBsb25nIGNvcHkga2VlcHMgdGhlIGhvbGQgbGl2ZSBhbmQgYQojIHdhaXQgd2l0aCBub3RoaW5nIGFycml2aW5nIGRvZXMgbm90ICh0aGUgaG9sZCB0aGVuIHN0YWxscywgYXMgZm9yIGFueSBzdGVwIHRoYXQgbWFrZXMgbm8gcHJvZ3Jlc3MpLgpmdW5jdGlvbiBVcGRhdGUtQXdhaXRQcm9ncmVzcygkRSwgJFN0ZXApIHsKICAgICRmbiA9ICdHZXQtUHJvZ3Jlc3MtJyArIFtzdHJpbmddJEUua2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpIHsgcmV0dXJuIH0KICAgICRnb3QgPSAkbnVsbAogICAgdHJ5IHsgJGdvdCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsIH0gY2F0Y2ggeyByZXR1cm4gfQogICAgaWYgKCRudWxsIC1lcSAkZ290KSB7IHJldHVybiB9CiAgICAkYnl0ZXMgPSBbbG9uZ10oR2V0LUZpZWxkICRnb3QgJ2J5dGVzJykKICAgICR0b3RhbCA9IFtsb25nXShHZXQtRmllbGQgJGdvdCAndG90YWwnKQogICAgJGJlZm9yZSA9IFtsb25nXS0xCiAgICAkb2xkID0gR2V0LVByb3AgJFN0ZXAgJ3Byb2dyZXNzJwogICAgaWYgKCRudWxsIC1uZSAkb2xkKSB7ICRiZWZvcmUgPSBbbG9uZ10oR2V0LVByb3AgJG9sZCAnYnl0ZXMnKSB9CiAgICBpZiAoJGJ5dGVzIC1sZSAkYmVmb3JlKSB7CiAgICAgICAgIyBOb3RoaW5nIG5ldyBhcnJpdmVkLiBBIHN0ZXAgdGhhdCBzYXlzIGl0cyB3b3JrIGlzIHN0aWxsIGFsaXZlICh7YWxpdmU6IHRydWV9OiBhIG1vdmUncyBtZW1vcnkgcGhhc2UgY29waWVzIG5vIGZpbGUsIEFEUi0wMTE1CiAgICAgICAgIyBXMy0zYSkgbW92ZXMgaXRzIHByb2dyZXNzIHRpbWUgb25jZSBhIG1pbnV0ZSwgc28gdGhlIGhvbGQgZG9lcyBub3Qgc3RhbGwgd2hpbGUgSHlwZXItViB3b3Jrcy4KICAgICAgICBpZiAoKEdldC1GaWVsZCAkZ290ICdhbGl2ZScpIC1uZSAkdHJ1ZSkgeyByZXR1cm4gfQogICAgICAgICRhdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkb2xkICdhdCcpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGF0KS5Ub3RhbFNlY29uZHMgLWx0IDYwKSB7IHJldHVybiB9CiAgICAgICAgJGJ5dGVzID0gJGJlZm9yZQogICAgfQogICAgJHBjdCA9IDAKICAgIGlmICgkdG90YWwgLWd0IDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpNaW4oOTksIFttYXRoXTo6Rmxvb3IoMTAwICogW2RvdWJsZV0kYnl0ZXMgLyBbZG91YmxlXSR0b3RhbCkpIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgcHJvZ3Jlc3MgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgYnl0ZXMgPSAkYnl0ZXM7IHRvdGFsID0gJHRvdGFsOyBhdCA9IChHZXQtTm93VGV4dCkgfTsgcGVyY2VudCA9ICRwY3QgfQogICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSByb2xsaW5nIGJhY2s6IGVhY2ggdG91Y2hlZCBzdGVwJ3Mgcm9sbGJhY2ssIG5ld2VzdCBmaXJzdCwgZnJvbSB0aGUgc2FmZSBzdGF0ZTsgbm90aGluZyBpcyBkZWxldGVkIGJ1dCB0aHJvdWdoIFJlbW92ZS1GaWxlU2FmZWx5IC0tLS0KZnVuY3Rpb24gU3RlcC1Sb2xsYmFjaygkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgICRwZW5kaW5nID0gQCgkc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncGVuZGluZycgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncm9sbGVkX2JhY2snIH0pCiAgICBpZiAoJHBlbmRpbmcuQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3JvbGxlZF9iYWNrJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHBlbmRpbmdbJHBlbmRpbmcuQ291bnQgLSAxXQogICAgJHJiID0gR2V0LVByb3AgJHN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycpIHsKICAgICAgICAkaWRzID0gR2V0LVN0ZXBSb2xsYmFja0lkcyAkRQogICAgICAgICRuYW1lID0gJ1VuZG8tJyArIFtzdHJpbmddJHJiCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRuYW1lKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGNhbm5vdCB1bmRvIHRoYXQgc3RlcC4nOyByZXR1cm4gfQogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkc3RlcCAkaWRzIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kc3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncm9sbGVkX2JhY2snOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIG9uZSBwYXNzIG92ZXIgb25lIGVudHJ5IC0tLS0KZnVuY3Rpb24gU3RlcC1PcEVudHJ5KCRFKSB7CiAgICBpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ3J1bm5pbmcnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRS5zdGFydGVkQXQpIHsgU2V0LVByb3AgJEUgJ3N0YXJ0ZWRBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgICAgICRFID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICB9IGVsc2VpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnIC1hbmQgJG51bGwgLWVxICRFLmFja0F0KSB7CiAgICAgICAgIyBBIFJlc3VtZSBvciBSb2xsIGJhY2sgc2V0IHRoZSBzdGF0ZSBhbmQgY2xlYXJlZCB0aGUgYWNrbm93bGVkZ2VtZW50LgogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtbmUgJ3J1bm5pbmcnKSB7IHJldHVybiB9CiAgICBpZiAoLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRFKSkgewogICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdmaWxlc19jaGFuZ2VkJyAnVGhlIHN0ZXBzIGZpbGUgb2YgdGhpcyBvcGVyYXRpb24gaXMgbWlzc2luZyBvciB3YXMgY2hhbmdlZC4gTm90aGluZyB3YXMgc3RhcnRlZC4nCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kRS5kaXJlY3Rpb24gLWVxICdyb2xsYmFjaycpIHsgU3RlcC1Sb2xsYmFjayAkRTsgcmV0dXJuIH0KICAgICR0b2RvID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCR0b2RvLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdzdWNjZWVkZWQnOyByZXR1cm4gfQogICAgJHN0ZXAgPSAkdG9kb1swXQogICAgc3dpdGNoIChbc3RyaW5nXSRzdGVwLnN0YXRlKSB7CiAgICAgICAgJ3BlbmRpbmcnIHsgU3RhcnQtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgJ3J1bm5pbmcnIHsgV2F0Y2gtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgZGVmYXVsdCB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdydW5uZXJfc3RvcHBlZCcgJ0Egc3RlcCB3YXMgbGVmdCBpbiBhbiB1bmNsZWFyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIC0tLS0gaG91c2VrZWVwaW5nOiB0b21ic3RvbmVzLCBvbGQgZmlsZXMsIGEgaG9sZCB3aG9zZSBlbnRyeSBpcyBnb25lIC0tLS0KZnVuY3Rpb24gSW52b2tlLVBydW5pbmcgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRlbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRlLmVuZGVkQXQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZW5kZWQgLWFuZCAoJG5vdyAtICRlbmRlZCkuVG90YWxEYXlzIC1nZSAzMCkgewogICAgICAgICAgICAgICAgTmV3LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGlkKQogICAgICAgICAgICAgICAgU2V0LU9wVmFsdWUgKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKE5ldy1PcFRvbWJzdG9uZSAkZSkgLUNvbXByZXNzKQogICAgICAgICAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkaWQpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICAgICAkdCA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICR0ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkdCA9ICRudWxsIH0KICAgICAgICAgICAgJGVuZGVkID0gJG51bGwKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkdCkgeyAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHQgJ2VuZGVkQXQnKSB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzY1KSB7IFJlbW92ZS1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpIC1hbmQgW3N0cmluZ10kZS5zdGF0ZSAtbmUgJ2ludGVycnVwdGVkJykpIHsgUmVtb3ZlLUhvc3RIb2xkICRpZCB9CiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgU3RlcHMgZmlsZXMgYW5kIG9sZGVyIHJ1bm5lciBmaWxlcyB0aGF0IG5vIG9wZW4gZW50cnkgYW5kIG5vIHRhc2sgbmFtZXMgYXJlIHJlbW92ZWQgKG9ubHkgdGhyb3VnaCBSZW1vdmUtT3duRmlsZSkuCmZ1bmN0aW9uIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzKFtzdHJpbmdbXV0kS2VlcFN0ZXBzKSB7CiAgICAkZGlyID0gR2V0LVJ1bm5lckZvbGRlcgogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZGlyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lIC1tYXRjaCAnXmh2cnVuLShbMC05YS1mXXs4fSlcLnBzMSQnKSB7CiAgICAgICAgICAgIGlmICgkZi5OYW1lIC1uZSAoJ2h2cnVuLScgKyAoW3N0cmluZ10kSHZSdW5TaGEpLlN1YnN0cmluZygwLCA4KSArICcucHMxJykpIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfSBlbHNlaWYgKCRmLk5hbWUgLW1hdGNoICctc3RlcHMtKFswLTlhLWZdezh9KVwucHNtMSQnKSB7CiAgICAgICAgICAgIGlmIChAKCRLZWVwU3RlcHMpIC1ub3Rjb250YWlucyAkTWF0Y2hlc1sxXSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICAgICB9CiAgICB9Cn0KIyBOb3RoaW5nIG9mIG91cnMgaXMga2VwdCBvbmNlIHRoZSBhZ2VudCBpcyBnb25lIGFuZCBub3RoaW5nIGlzIG9wZW46IHRoZSB0YXNrcywgdGhlIGZpbGVzLCB0aGUgam91cm5hbCwgdGhlIGhvbGRzLgpmdW5jdGlvbiBJbnZva2UtU2VsZkNsZWFuIHsKICAgIGlmICgkbnVsbCAtbmUgKEdldC1TZXJ2aWNlIC1OYW1lIEVhc3lSTU1BZ2VudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAjIEEgdHJ1c3QgdGhhdCBoYXMgbm90IGVuZGVkIGlzIHN0aWxsIHRvIGJlIHRha2VuIGJhY2sgYnkgaXRzIG93biB0YXNrIChBRFItMDExNSBzZWN0aW9uIDIuMyksIHdoaWNoIG5lZWRzIGl0cyByZWNvcmQuCiAgICBpZiAoQChHZXQtT3BTdWJLZXlOYW1lcyAnVHJ1c3QnKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUgLWFuZCAoKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIH0KICAgIGZvcmVhY2ggKCR0IGluIEAoR2V0LVNjaGVkdWxlZFRhc2sgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5UYXNrTmFtZS5TdGFydHNXaXRoKCdFYXN5Uk1NIEh5cGVyLVYgJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSB9KSkgeyBSZW1vdmUtV29ya1Rhc2sgJHQuVGFza05hbWUgfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAoR2V0LVJ1bm5lckZvbGRlcikKICAgIFJlbW92ZS1PcFJlZ2lzdHJ5CiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIHRoZSBsb29wIC0tLS0KZnVuY3Rpb24gV3JpdGUtUnVubmVySW5mbyB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgICAgICAkaW5mbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwaWQgPSAkUElEOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBodnJ1blNoYSA9IFtzdHJpbmddJEh2UnVuU2hhOyBqb3VybmFsVmVyc2lvbiA9IDEgfQogICAgICAgIFNldC1PcFZhbHVlICcnICdSdW5uZXInIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGluZm8gLUNvbXByZXNzKQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgT25lIHBhc3M6IGV2ZXJ5IG9wZW4gZW50cnkgZ2V0cyBvbmUgc3RlcCBvZiB3b3JrLiBSZXR1cm5zIGhvdyBtYW55IGVudHJpZXMgYXJlIG9wZW4gKHJ1bm5pbmcsIG9yIHdhaXRpbmcgdG8gYmUgYWNrbm93bGVkZ2VkKS4KZnVuY3Rpb24gSW52b2tlLVJ1bm5lclBhc3MoJFNlZW4pIHsKICAgICRvcGVuID0gMAogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUpIHsgY29udGludWUgfQogICAgICAgIGlmICgkU2Vlbi5Db250YWluc0tleSgkaWQpIC1hbmQgW2ludF0kZS5yZXZpc2lvbiAtbHQgW2ludF0kU2VlblskaWRdKSB7CiAgICAgICAgICAgIGlmIChHZXQtRW50cnlPcGVuICRlKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnam91cm5hbF9yb2xsZWRfYmFjaycgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gd2VudCBiYWNrIHRvIGFuIGVhcmxpZXIgc3RhdGUuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgICRTZWVuWyRpZF0gPSBbaW50XSRlLnJldmlzaW9uCiAgICAgICAgaWYgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb3BlbisrCiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICB0cnkgeyBTdGVwLU9wRW50cnkgJGUgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkICRpZCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRvcGVuCn0KZnVuY3Rpb24gSW52b2tlLVJ1bm5lckJvZHkgewogICAgV3JpdGUtUnVubmVySW5mbwogICAgSW52b2tlLVN0YXJ0dXBTY2FuCiAgICAkbnVsbCA9IFdhaXQtSHlwZXJWU2VydmljZXMKICAgICRzZWVuID0gQHt9CiAgICAkaWRsZSA9IDAKICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJG9wZW4gPSBJbnZva2UtUnVubmVyUGFzcyAkc2VlbgogICAgICAgIGlmICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGxhc3RQcnVuZSkuVG90YWxNaW51dGVzIC1nZSA2MCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICAka2VlcCA9IEAoKQogICAgICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgJGtlZXAgKz0gKFtzdHJpbmddJGUuc3RlcHNTaGEpLlN1YnN0cmluZygwLCBbbWF0aF06Ok1pbig4LCAoW3N0cmluZ10kZS5zdGVwc1NoYSkuTGVuZ3RoKSkgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzICRrZWVwCiAgICAgICAgICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICB9CiAgICAgICAgaWYgKCRvcGVuIC1ndCAwKSB7ICRpZGxlID0gMCB9IGVsc2UgeyAkaWRsZSArPSAoR2V0LVJ1bm5lclNlY29uZHMpIH0KICAgICAgICBpZiAoJGlkbGUgLWdlIDMwKSB7CiAgICAgICAgICAgIEludm9rZS1QcnVuaW5nCiAgICAgICAgICAgIGlmIChJbnZva2UtU2VsZkNsZWFuKSB7IHJldHVybiB9CiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyAoR2V0LVJ1bm5lclNlY29uZHMpCiAgICB9Cn0KZnVuY3Rpb24gSW52b2tlLU9wUnVubmVyIHsKICAgICRteCA9IE5ldy1OYW1lZE11dGV4ICdHbG9iYWxcRWFzeVJNTS1IeXBlclYtUnVubmVyJwogICAgJGdvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGdvdCA9ICRteC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGdvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRnb3QpIHsgJG14LkRpc3Bvc2UoKTsgcmV0dXJuIH0KICAgIHRyeSB7CiAgICAgICAgdHJ5IHsgSW52b2tlLVJ1bm5lckJvZHkgfSBjYXRjaCB7CiAgICAgICAgICAgICMgVGhlIGxvb3AncyBvd24gZmFpbHVyZSBpcyBrZXB0IGZvciB3aG9ldmVyIGxvb2tzLCBhbmQgdGhlIG5leHQgc3RhcnQgb2YgdGhlIHJ1bm5lciBiZWdpbnMgd2l0aCB0aGUgc3RhcnR1cCBzY2FuLgogICAgICAgICAgICB0cnkgeyBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyRXJyb3InICgoR2V0LU5vd1RleHQpICsgJyAnICsgW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7CiAgICAgICAgdHJ5IHsgJG14LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkbXguRGlzcG9zZSgpCiAgICB9Cn0KIyBXaGF0IHRoZSB0YXNrJ3MgY29tbWFuZCBzZXQgKEh2IHZhcmlhYmxlcykgc2F5cyB0byBkbzogdGhlIHJ1bm5lciwgb3Igb25lIHdvcmsgdGFzay4KZnVuY3Rpb24gU3RhcnQtSHZFbnRyeSB7CiAgICAkbW9kZSA9IEdldC1WYXJpYWJsZSAtTmFtZSBIdk1vZGUgLVZhbHVlT25seSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKFtzdHJpbmddJG1vZGUgLWVxICd3b3JrJykgewogICAgICAgIEludm9rZS1PcFdvcmsgKFtzdHJpbmddKEdldC1WYXJpYWJsZSAtTmFtZSBIdk9wIC1WYWx1ZU9ubHkpKSAoW2ludF0oR2V0LVZhcmlhYmxlIC1OYW1lIEh2U3RlcCAtVmFsdWVPbmx5KSkKICAgICAgICByZXR1cm4KICAgIH0KICAgIEludm9rZS1PcFJ1bm5lcgp9CgpTdGFydC1IdkVudHJ5Cg=='))
$HvRunSha = '9b67e8aaee1cf989f78809aa0c6ae0800e4683618600b9c1f1a53664c041468e'
$HvStepsPrefix = 'replica'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1SOiB0aGUgc3RlcHMgb2YgdGhlIHJlcGxpY2EgcGFja2FnZSdzIGZvdXIgb3BlcmF0aW9ucyAoQURSLTAwOTkgc2VjdGlvbiAxYi41OyBjb250cmFjdCBzZWN0aW9uIDYuNjsgQURSLTAxMTcpLiBUaGUgcnVubmVyIGltcG9ydHMgdGhpcyBmaWxlIGJ5CiMgaXRzIFNIQS0yNTYgYW5kIGNhbGxzIEludm9rZS1TdGVwLTxraW5kPi08c3RlcD4sIFRlc3QtU3RlcC0uLi4sIFdvcmstPGtpbmQ+LTxzdGVwPiwgVW5kby08cm9sbGJhY2s+IGFuZCBHZXQtU2FmZS08a2luZD4uIEl0IHJ1bnMgYXMgU1lTVEVNIGluIHRoZQojIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSByZXF1ZXN0IHBhcmFtZXRlcjsgdGhlIHZhbHVlcyB0aGUgcmVxdWVzdCBjYXJyaWVkIGFyZSBpbiB0aGUgZW50cnkncyBwYXJhbXMuCiMKIyBXaGF0IHRoZXNlIHN0ZXBzIGtlZXAgdG86CiMgICAqIHRoZSBWTSBpcyBmb3VuZCBieSBpdHMgSUQgYW5kIGl0cyBSRUFMIHJlcGxpY2F0aW9uIGlzIHJlYWQgYWdhaW4gYmVmb3JlIGV2ZXJ5IGNoYW5nZSwgYW5kIG9ubHkgdGhlIHRhYmxlJ3MgdHJhbnNpdGlvbnMgYXJlIG1hZGU7CiMgICAqIGEgcmVzdGFydCBvZiB0aGUgaG9zdCBpcyBhbiBpbnRlcnJ1cHRpb246IHRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgYWZ0ZXIgaXQsIGFuZCBSZXN1bWUgYXNrcyBlYWNoIHN0ZXAncyBUZXN0LVN0ZXAgZmlyc3Q7CiMgICAqIHRoZSBsb25nIGNhbGxzICh0aGUgbGFzdCBkZWx0YSBvZiBhIHBsYW5uZWQgZmFpbG92ZXIsIHRoZSBmYWlsb3ZlciBpdHNlbGYpIHJ1biBpbiBhIHdvcmsgdGFzayBvZiB0aGUgcnVubmVyLCBuZXZlciBpbiBpdHMgbG9vcDsKIyAgICogbm90aGluZyBpcyBkZWxldGVkLCBubyBmaWxlIGlzIHJlY29yZGVkIGFzIGEgbGVmdG92ZXIsIGFuZCBhIFZNIGlzIG5ldmVyIHJlbW92ZWQ6IHRoZSBvbmx5IHJlbW92YWwgaXMgUmVtb3ZlLVZNUmVwbGljYXRpb24sIGFuZAojICAgICBTdG9wLVZNRmFpbG92ZXIgKHdoaWNoIEh5cGVyLVYgaXRzZWxmIHVzZXMgdG8gZW5kIGEgdGVzdCBmYWlsb3ZlciBvciBhIHByZXBhcmVkIG9uZSkuCgojID09PT0gcmVwbGljYSBydWxlcyAoV1AtUik6IHRoZSBibG9jayBiZXR3ZWVuIHRoZSB0d28gIj09PT0iIGxpbmVzIGlzIHRoZSBzYW1lIGluIHNyYy9saWIudHh0IGFuZCBpbiBzcmMvc3RlcHMucHNtMSwgYW5kIGEgdGVzdCBjb21wYXJlcyBpdCA9PT09CiMgVGhlIHN0ZXBzIGZpbGUgcnVucyBpbiB0aGUgcnVubmVyLCB3aGVyZSB0aGVyZSBpcyBubyAkcCwgc28gbm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4KIyBPbmUgcm93IGlzICI8YWN0aW9uPnw8bW9kZT58PHN0YXRlPiI6IHRoZSBhY3Rpb24gbWF5IHN0YXJ0IHdoZW4gdGhlIFZNJ3MgcmVwbGljYXRpb24gbW9kZSBhbmQgc3RhdGUgYXJlIHRoZXNlIChlbnVtIG5hbWVzIGluIHNuYWtlCiMgY2FzZSkuIEFueXRoaW5nIG5vdCBsaXN0ZWQgaXMgcmVmdXNlZC4gVGhlIHNhbWUgcm93cyBhcmUgaW4gdGFibGUuZ28uCmZ1bmN0aW9uIEdldC1ScFRhYmxlIHsKICAgIHJldHVybiBAKAogICAgICAgICdlbmFibGV8bm9uZXxkaXNhYmxlZCcsCiAgICAgICAgJ2ZhaWxvdmVyX3Rlc3Rfc3RhcnR8cmVwbGljYXxyZXBsaWNhdGluZycsCiAgICAgICAgJ2ZhaWxvdmVyX3Rlc3Rfc3RvcHxyZXBsaWNhfHJlcGxpY2F0aW5nJywKICAgICAgICAnZmFpbG92ZXJfcHJlcGFyZXxwcmltYXJ5fHJlcGxpY2F0aW5nJywKICAgICAgICAnZmFpbG92ZXJfY2FuY2VsfHByaW1hcnl8cHJlcGFyZWRfZm9yX2ZhaWxvdmVyJywKICAgICAgICAnZmFpbG92ZXJfc3dpdGNofHJlcGxpY2F8cmVwbGljYXRpbmcnLAogICAgICAgICdmYWlsb3Zlcl91bnBsYW5uZWR8cmVwbGljYXxyZXBsaWNhdGluZycsCiAgICAgICAgJ2ZhaWxvdmVyX2NvbXBsZXRlfHJlcGxpY2F8ZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywKICAgICAgICAnZmFpbG92ZXJfcm9sbGJhY2t8cmVwbGljYXxmYWlsZWRfb3Zlcl93YWl0aW5nX2NvbXBsZXRpb24nLAogICAgICAgICdyZXZlcnNlfHJlcGxpY2F8ZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywKICAgICAgICAncmV2ZXJzZXxyZXBsaWNhfGZhaWxlZF9vdmVyJywKICAgICAgICAnc3VzcGVuZHxwcmltYXJ5fHJlcGxpY2F0aW5nJywKICAgICAgICAncmVzdW1lfHByaW1hcnl8c3VzcGVuZGVkJywKICAgICAgICAncmVzdW1lfHByaW1hcnl8ZXJyb3InLAogICAgICAgICdyZXN5bmN8cHJpbWFyeXxyZXN5bmNocm9uaXplX3N1c3BlbmRlZCcsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHJlYWR5X2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8aW5pdGlhbF9yZXBsaWNhdGlvbl9pbl9wcm9ncmVzcycsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHdhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLAogICAgICAgICdyZW1vdmV8cHJpbWFyeXxyZXBsaWNhdGluZycsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHN1c3BlbmRlZCcsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fGVycm9yJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8cmVzeW5jaHJvbml6ZV9zdXNwZW5kZWQnLAogICAgICAgICdyZW1vdmV8cmVwbGljYXx3YWl0aW5nX2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywKICAgICAgICAncmVtb3ZlfHJlcGxpY2F8cmVwbGljYXRpbmcnLAogICAgICAgICdyZW1vdmV8cmVwbGljYXxzdXNwZW5kZWQnLAogICAgICAgICdyZW1vdmV8cmVwbGljYXxlcnJvcicsCiAgICAgICAgJ3JlbW92ZXxyZXBsaWNhfHJlc3luY2hyb25pemVfc3VzcGVuZGVkJywKICAgICAgICAncmVtb3ZlfHJlcGxpY2F8ZmFpbGVkX292ZXInCiAgICApCn0KIyBUaGUgVk0ncyBSRUFMIHJlcGxpY2F0aW9uLCByZWFkIGZyb20gSHlwZXItViBub3cgYnkgdGhlIFZNJ3MgSUQgKGEgZnJlc2ggcmVhZCBlYWNoIHRpbWUpOiB7dm0sIGlkLCBzdGF0ZSwgbW9kZSwgaGVhbHRofS4KZnVuY3Rpb24gR2V0LVJwU25hcHNob3QoW3N0cmluZ10kVm1JZCkgewogICAgJGcgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoLW5vdCBbZ3VpZF06OlRyeVBhcnNlKCRWbUlkLCBbcmVmXSRnKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICR2ID0gJGZvdW5kWzBdCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgdm0gPSAkdgogICAgICAgIGlkID0gKENvbnZlcnRUby1HdWlkVGV4dCAkdi5JZCkKICAgICAgICBzdGF0ZSA9IChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICR2ICdSZXBsaWNhdGlvblN0YXRlJykpCiAgICAgICAgbW9kZSA9IChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICR2ICdSZXBsaWNhdGlvbk1vZGUnKSkKICAgICAgICBoZWFsdGggPSAoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkdiAnUmVwbGljYXRpb25IZWFsdGgnKSkKICAgIH0KfQpmdW5jdGlvbiBUZXN0LVJwQWxsb3dlZChbc3RyaW5nXSRBY3Rpb24sICRTbmFwKSB7CiAgICByZXR1cm4gKEAoR2V0LVJwVGFibGUpIC1jb250YWlucyAoJEFjdGlvbiArICd8JyArIFtzdHJpbmddJFNuYXAubW9kZSArICd8JyArIFtzdHJpbmddJFNuYXAuc3RhdGUpKQp9CmZ1bmN0aW9uIEFzc2VydC1ScEFsbG93ZWQoW3N0cmluZ10kQWN0aW9uLCAkU25hcCkgewogICAgaWYgKC1ub3QgKFRlc3QtUnBBbGxvd2VkICRBY3Rpb24gJFNuYXApKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgW3N0cmluZ10kU25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgW3N0cmluZ10kU25hcC5zdGF0ZSArICciLCB3aGljaCBkb2VzIG5vdCBhbGxvdyB0aGlzLicpCiAgICB9Cn0KIyBUaGUgYWN0aW9ucyB0aGF0IG1heSBzdGFydCBvbiB0aGlzIHNuYXBzaG90LCBzb3J0ZWQuCmZ1bmN0aW9uIEdldC1ScEFsbG93ZWRMaXN0KCRTbmFwKSB7CiAgICAkb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkcm93IGluIEAoR2V0LVJwVGFibGUpKSB7CiAgICAgICAgJHBhcnQgPSAkcm93LlNwbGl0KCd8JykKICAgICAgICBpZiAoJHBhcnRbMV0gLWVxIFtzdHJpbmddJFNuYXAubW9kZSAtYW5kICRwYXJ0WzJdIC1lcSBbc3RyaW5nXSRTbmFwLnN0YXRlIC1hbmQgJG91dCAtbm90Y29udGFpbnMgJHBhcnRbMF0pIHsgJG91dCArPSAkcGFydFswXSB9CiAgICB9CiAgICByZXR1cm4gQCgkb3V0IHwgU29ydC1PYmplY3QpCn0KIyBIeXBlci1WJ3Mgb3duIHJ1bGUgZm9yIHRoZSBLZXJiZXJvcyAoSFRUUCkgbGlzdGVuZXIsIGZvdW5kIGJ5IGl0cyBpbnRlcm5hbCBuYW1lLCBuZXZlciBieSBpdHMgKHRyYW5zbGF0ZWQpIGRpc3BsYXkgbmFtZS4KZnVuY3Rpb24gR2V0LVJwRmlyZXdhbGxSdWxlIHsKICAgIHJldHVybiAoQChHZXQtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICdWSVJULUhWUkhUVFBMLUluLVRDUC1Ob1Njb3BlJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAxKQp9CmZ1bmN0aW9uIFRlc3QtUnBSdWxlRW5hYmxlZCgkUnVsZSkgewogICAgJGUgPSBHZXQtUHJvcCAkUnVsZSAnRW5hYmxlZCcKICAgIHJldHVybiAoJG51bGwgLW5lICRlIC1hbmQgJGUuVG9TdHJpbmcoKSAtZXEgJ1RydWUnKQp9CiMgVGhlIHBsYW5uZWQgc3dpdGNoLW92ZXIgcmV2ZXJzZXMgdGhlIHJlcGxpY2F0aW9uLCB3aGljaCBtYWtlcyBUSElTIGhvc3QgKHRoZSBvbGQgcHJpbWFyeSkgdGhlIHJlY2VpdmVyIG9mIHRoZSBuZXcgcHJpbWFyeSdzIHJlcGxpY2F0aW9uLiBIeXBlci1WCiMgbGV0cyBpdCBkbyB0aGF0IG9ubHkgd2hlbiB0aGlzIGhvc3QgaXMgYSByZXBsaWNhdGlvbiBzZXJ2ZXIgdGhhdCBhY2NlcHRzIHRoZSBuZXcgcHJpbWFyeSAoS2VyYmVyb3Mgb3ZlciBIVFRQIHBvcnQgODAsIHRoZSBsaXN0ZW5lcidzIGZpcmV3YWxsCiMgcnVsZSwgYW4gYXV0aG9yaXphdGlvbiBlbnRyeSBmb3IgdGhlIG5ldyBwcmltYXJ5KSBBTkQgdGhlIHZpcnR1YWwgbWFjaGluZSBpdHNlbGYgbmFtZXMgdGhlIG5ldyBwcmltYXJ5IGFzIGFsbG93ZWQgKGl0cyBBbGxvd2VkUHJpbWFyeVNlcnZlcikuCiMgVGhlIGVudHJ5IGZvciB0aGUgbmV3IHByaW1hcnksIGZvdW5kIHRoZSB3YXkgSHlwZXItViBuYW1lcyBpdCAodGhlIGZ1bGwgbmFtZSwgb3IgdGhlIHNhbWUgZmlyc3QgbGFiZWwpLCBvciAkbnVsbC4KZnVuY3Rpb24gRmluZC1ScFJldmVyc2VFbnRyeShbc3RyaW5nXSRTZXJ2ZXIpIHsKICAgICRzaG9ydCA9ICRTZXJ2ZXIuU3BsaXQoJy4nKVswXQogICAgZm9yZWFjaCAoJGUgaW4gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRuID0gW3N0cmluZ10oR2V0LVByb3AgJGUgJ0FsbG93ZWRQcmltYXJ5U2VydmVyJykKICAgICAgICBpZiAoJG4gLW5lICcnIC1hbmQgKCRuLkVxdWFscygkU2VydmVyLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJG4uU3BsaXQoJy4nKVswXS5FcXVhbHMoJHNob3J0LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkpIHsgcmV0dXJuICRlIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgUmVmdXNlcyAocmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeSkgdW5sZXNzIHRoaXMgaG9zdCBjYW4gcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb24gZnJvbSAkTmV3UHJpbWFyeTsgcmV0dXJucyB0aGUgYXV0aG9yaXphdGlvbiBlbnRyeS4KZnVuY3Rpb24gQXNzZXJ0LVJwUmV2ZXJzZVJlYWR5KFtzdHJpbmddJE5ld1ByaW1hcnkpIHsKICAgIGlmICgkTmV3UHJpbWFyeSAtZXEgJycpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3JldmVyc2Vfbm90X3JlYWR5JyAnVGhlIHJlcGxpY2Egc2VydmVyIG9mIHRoaXMgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBrbm93biwgc28gdGhlIHJldmVyc2VkIHJlcGxpY2F0aW9uIGNhbm5vdCBiZSBwcmVwYXJlZC4nIH0KICAgICRzcnYgPSBIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uU2VydmVyCiAgICAkb2sgPSAoKEdldC1Qcm9wICRzcnYgJ1JlcGxpY2F0aW9uRW5hYmxlZCcpIC1lcSAkdHJ1ZSAtYW5kIFtpbnRdKEdldC1Qcm9wICRzcnYgJ0tlcmJlcm9zQXV0aGVudGljYXRpb25Qb3J0JykgLWVxIDgwIC1hbmQgKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJHNydiAnQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZScpKS5Db250YWlucygna2VyYmVyb3MnKSkKICAgIGlmICgtbm90ICRvaykgeyBTdG9wLVdpdGggJ3JlcGxpY2FfcmV2ZXJzZV9ub3RfcmVhZHknICgnVGhpcyBjb21wdXRlciBjYW5ub3QgcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb246IGl0IGlzIG5vdCBzZXQgdXAgYXMgYSByZXBsaWNhdGlvbiBzZXJ2ZXIgZm9yIEtlcmJlcm9zIG92ZXIgSFRUUCAocG9ydCA4MCkuIFVzZSAiQWxsb3cgdGhpcyBob3N0IHRvIHJlY2VpdmUgcmVwbGljYXMiIG9uIHRoaXMgY29tcHV0ZXIsIG5hbWluZyAnICsgJE5ld1ByaW1hcnkgKyAnIGFzIHRoZSBwcmltYXJ5LCBhbmQgdHJ5IGFnYWluLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoJG51bGwgLWVxICRydWxlIC1vciAtbm90IChUZXN0LVJwUnVsZUVuYWJsZWQgJHJ1bGUpKSB7IFN0b3AtV2l0aCAncmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeScgKCdUaGlzIGNvbXB1dGVyIGNhbm5vdCByZWNlaXZlIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbjogdGhlIGZpcmV3YWxsIHJ1bGUgZm9yIHRoZSBIeXBlci1WIFJlcGxpY2EgSFRUUCBsaXN0ZW5lciBpcyBtaXNzaW5nIG9yIG9mZi4gVXNlICJBbGxvdyB0aGlzIGhvc3QgdG8gcmVjZWl2ZSByZXBsaWNhcyIgb24gdGhpcyBjb21wdXRlciwgbmFtaW5nICcgKyAkTmV3UHJpbWFyeSArICcgYXMgdGhlIHByaW1hcnksIGFuZCB0cnkgYWdhaW4uIE5vdGhpbmcgd2FzIGNoYW5nZWQuJykgfQogICAgJGVudHJ5ID0gRmluZC1ScFJldmVyc2VFbnRyeSAkTmV3UHJpbWFyeQogICAgaWYgKCRudWxsIC1lcSAkZW50cnkpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3JldmVyc2Vfbm90X3JlYWR5JyAoJ1RoaXMgY29tcHV0ZXIgZG9lcyBub3QgYWxsb3cgJyArICROZXdQcmltYXJ5ICsgJyBhcyBhIHByaW1hcnkgc2VydmVyLCBzbyBpdCBjYW5ub3QgcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb24uIFVzZSAiQWxsb3cgdGhpcyBob3N0IHRvIHJlY2VpdmUgcmVwbGljYXMiIG9uIHRoaXMgY29tcHV0ZXIsIG5hbWluZyAnICsgJE5ld1ByaW1hcnkgKyAnIGFzIHRoZSBwcmltYXJ5LCBhbmQgdHJ5IGFnYWluLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpIH0KICAgIHJldHVybiAkZW50cnkKfQojIFRoZSB1bnBsYW5uZWQgZmFpbG92ZXIgKEFEUi0wMTE1IHNlY3Rpb24gNi4yKTogdGhlIHJlcGxpY2EncyBvd24gcHJpbWFyeSBzZXJ2ZXIsIGFzIEh5cGVyLVYgbmFtZXMgaXQsIG11c3QgYmUgdGhlIGhvc3QgdGhlIHNlcnZlciBmb3VuZCB0byBiZQojIGRvd24gKHRoZSBzYW1lIGZpcnN0IGxhYmVsKS4gT3RoZXJ3aXNlIHRoZSBob3N0IG5hbWVkIGlzIG5vdCB0aGlzIHJlcGxpY2EncyBwcmltYXJ5LCBhbmQgcmFpc2luZyB0aGUgcmVwbGljYSBjb3VsZCBydW4gYSBzZWNvbmQgY29weSB3aGlsZQojIGl0cyByZWFsIHByaW1hcnkgc3RpbGwgcnVucy4KZnVuY3Rpb24gQXNzZXJ0LVJwUHJpbWFyeUlzKCRWbSwgW3N0cmluZ10kUHJpbWFyeSkgewogICAgJGhhdmUgPSBbc3RyaW5nXShHZXQtUHJvcCAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbiAtVk0gJFZtIC1FcnJvckFjdGlvbiBTdG9wIHwgU2VsZWN0LU9iamVjdCAtRmlyc3QgMSkgJ1ByaW1hcnlTZXJ2ZXJOYW1lJykKICAgIGlmICgkUHJpbWFyeSAtZXEgJycgLW9yICRoYXZlIC1lcSAnJyAtb3IgLW5vdCAkaGF2ZS5TcGxpdCgnLicpWzBdLkVxdWFscygkUHJpbWFyeS5TcGxpdCgnLicpWzBdLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9wZWVyX21pc21hdGNoJyAnVGhpcyByZXBsaWNhJydzIHByaW1hcnkgc2VydmVyIGlzIG5vdCB0aGUgaG9zdCB0aGF0IHdhcyBmb3VuZCB0byBiZSBkb3duLCBzbyBub3RoaW5nIHdhcyBzdGFydGVkLiBOYW1lIHRoZSBob3N0IHRoaXMgdmlydHVhbCBtYWNoaW5lIHJlcGxpY2F0ZXMgZnJvbS4nCiAgICB9Cn0KIyBBIHJlY292ZXJ5IHBvaW50IG9mIHRoaXMgcmVwbGljYSwgYnkgaXRzIElEOiBhIGNoZWNrcG9pbnQgb2Ygb25lIG9mIHRoZSB0aHJlZSBSZXBsaWNhIHR5cGVzLiBIeXBlci1WIGtlZXBzIG9ubHkgdGhlIG5ld2VzdCBvbmVzLCBzbyBhIHBvaW50CiMgdGhhdCB3YXMgcmVhZCBhIHdoaWxlIGFnbyBtYXkgYmUgZ29uZS4KZnVuY3Rpb24gR2V0LVJwUmVjb3ZlcnlQb2ludCgkVm0sIFtzdHJpbmddJElkKSB7CiAgICAkZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmIChbZ3VpZF06OlRyeVBhcnNlKCRJZCwgW3JlZl0kZykpIHsKICAgICAgICAkd2FudCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZwogICAgICAgICR0eXBlcyA9IEAoJ3JlcGxpY2EnLCAnYXBwX2NvbnNpc3RlbnRfcmVwbGljYScsICdzeW5jZWRfcmVwbGljYScpCiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkVm0gLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUd1aWRUZXh0ICRzLklkKSAtZXEgJHdhbnQgLWFuZCAkdHlwZXMgLWNvbnRhaW5zIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRzICdTbmFwc2hvdFR5cGUnKSkpIHsgcmV0dXJuICRzIH0KICAgICAgICB9CiAgICB9CiAgICBTdG9wLVdpdGggJ3JlY292ZXJ5X3BvaW50X21pc3NpbmcnICdUaGUgcmVjb3ZlcnkgcG9pbnQgdGhhdCB3YXMgY2hvc2VuIGlzIG5vdCBvbiB0aGlzIGhvc3QgYW55IG1vcmU6IEh5cGVyLVYga2VlcHMgb25seSB0aGUgbmV3ZXN0IG9uZXMuIFJlYWQgdGhlIHJlY292ZXJ5IHBvaW50cyBhZ2FpbiBhbmQgY2hvb3NlIG9uZS4gTm90aGluZyB3YXMgc3RhcnRlZC4nCn0KIyA9PT09IGVuZCBvZiB0aGUgc2hhcmVkIGJsb2NrID09PT0KCmZ1bmN0aW9uIEdldC1ScFBhcmFtKCRFLCBbc3RyaW5nXSROYW1lKSB7IHJldHVybiAoR2V0LVByb3AgJEUucGFyYW1zICROYW1lKSB9CmZ1bmN0aW9uIEdldC1ScFZtSWQoJEUpIHsgcmV0dXJuIChDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1ScFBhcmFtICRFICd2bUlkJykpIH0KIyBXaGV0aGVyIHRoZSBWTSAoYnkgSUQpIGlzIGluIHRoaXMgSHlwZXItViBzdGF0ZSwgdGhlIG51bWVyaWMtZnJlZSB3YXk6IHRoZSBlbnVtJ3MgbmFtZSBhcyBzbmFrZSBjYXNlIHRleHQuCmZ1bmN0aW9uIEdldC1ScFZtUnVuKFtzdHJpbmddJFZtSWQpIHsgcmV0dXJuIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1ScFNuYXBzaG90ICRWbUlkKS52bS5TdGF0ZSkgfQojIFRoZSBWTSdzIE1zdm1fQ29tcHV0ZXJTeXN0ZW0sIHBpY2tlZCBvdXQgb2YgdGhlIGFuc3dlciBieSBpdHMgSUQgKGEgQ0lNIGZpbHRlciBpcyBhIGxpdGVyYWwgb25seSkuCmZ1bmN0aW9uIEdldC1ScFZtU3lzdGVtKFtzdHJpbmddJFZtSWQpIHsKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRmlsdGVyICJDYXB0aW9uPSdWaXJ0dWFsIE1hY2hpbmUnIikpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJHMuTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkVm1JZCkgeyByZXR1cm4gJHMgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KIyBTdGFydHMgdGhlIFZNOiB0aGUgcmVxdWVzdCBnb2VzIHRvIEh5cGVyLVYgYW5kIHJldHVybnM7IHRoZSBzdGVwJ3MgVGVzdC1TdGVwIHNlZXMgdGhlIHN0YXRlLgpmdW5jdGlvbiBTdGFydC1ScFZtKFtzdHJpbmddJFZtSWQpIHsKICAgICRzeXMgPSBHZXQtUnBWbVN5c3RlbSAkVm1JZAogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkc3lzIC1NZXRob2ROYW1lIFJlcXVlc3RTdGF0ZUNoYW5nZSAtQXJndW1lbnRzIEB7IFJlcXVlc3RlZFN0YXRlID0gW3VpbnQxNl0yIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICRydiA9IFtpbnRdJHIuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLW5lIDAgLWFuZCAkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9Cn0KIyBBc2tzIHRoZSBndWVzdCB0byBzaHV0IGRvd24gKGl0IG5ldmVyIHR1cm5zIHRoZSBWTSBvZmYsIGFuZCBub3RoaW5nIGhlcmUgZXNjYWxhdGVzIHRvIGl0KSwgYW5kIHJldHVybnMgYXQgb25jZS4KZnVuY3Rpb24gU3RhcnQtUnBHdWVzdFNodXRkb3duKFtzdHJpbmddJFZtSWQpIHsKICAgICRmb3VuZCA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fU2h1dGRvd25Db21wb25lbnQgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5TeXN0ZW1OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRWbUlkIH0pCiAgICBpZiAoJGZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm9faW50ZWdyYXRpb24nICdUaGUgdmlydHVhbCBtYWNoaW5lIGNhbm5vdCBiZSBhc2tlZCB0byBzaHV0IGRvd246IGl0cyBTaHV0ZG93biBpbnRlZ3JhdGlvbiBzZXJ2aWNlIGlzIG5vdCBhbnN3ZXJpbmcuJyB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmb3VuZFswXSAtTWV0aG9kTmFtZSBJbml0aWF0ZVNodXRkb3duIC1Bcmd1bWVudHMgQHsgRm9yY2UgPSAkdHJ1ZTsgUmVhc29uID0gJ0Vhc3lSTU0nIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICRydiA9IFtpbnRdJHIuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLW5lIDAgLWFuZCAkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9Cn0KZnVuY3Rpb24gR2V0LVJwTWludXRlc1NpbmNlKCRUaW1lKSB7CiAgICAkdCA9IENvbnZlcnRUby1VdGNUaW1lICRUaW1lCiAgICBpZiAoJG51bGwgLWVxICR0KSB7IHJldHVybiAwIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJHQpLlRvdGFsTWludXRlcwp9CmZ1bmN0aW9uIEdldC1ScFNhZmUoW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kVGV4dCkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkQ29kZTsgdGV4dCA9ICRUZXh0IH0gfQoKIyBNNTogYSByb2xsYmFjayB0aGF0IGNvbWVzIHdoaWxlIHRoZSBzdGVwJ3Mgd29yayB0YXNrIHN0aWxsIHJ1bnMgbXVzdCBub3QgbGV0IHRoZSBsYXRlIHRhc2sgZmluaXNoIGEgZmFpbG92ZXIuIFRoZSB0YXNrIGlzIHN0b3BwZWQgYW5kIHJlbW92ZWQsCiMgYW5kIHRoZSBzdGVwJ3Mgd29yayBpcyBtYXJrZWQgc3RvcHBlZCB3aXRoIHRoZSB0aW1lOyB0aGUgcm9sbGJhY2sgaXMgdGhlbiBpbnRlcnJ1cHRlZCwgYmVjYXVzZSBIeXBlci1WIGdvZXMgb24gd2l0aCB3aGF0IHRoZSB0YXNrIGJlZ2FuIGZvciBhCiMgbW9tZW50IGFmdGVyIHRoZSB0YXNrIGlzIGdvbmUgYW5kIHRoZSBydW5uZXIncyBsb29wIG5ldmVyIHdhaXRzLiBBIHBlcnNvbiByb2xscyBiYWNrIGFnYWluIGFmdGVyIGEgbWludXRlLCBhbmQgb25seSB0aGVuIGlzIHRoZSBWTSdzIHJlcGxpY2F0aW9uCiMgcmVhZCBhbmQgYWN0ZWQgb24uIEEgdGFzayB0aGF0IHdpbGwgbm90IHN0b3AgaXMgYW4gaW50ZXJydXB0aW9uIHRvby4gTm90aGluZyBoZXJlIHNsZWVwcy4KZnVuY3Rpb24gU3RvcC1ScFdvcmsoJEUsICRTdGVwKSB7CiAgICAkdyA9IEdldC1Qcm9wICRTdGVwICd3b3JrJwogICAgaWYgKCRudWxsIC1lcSAkdykgeyByZXR1cm4gfQogICAgJG5hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAndGFzaycpCiAgICAkc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAnc3RhdGUnKQogICAgaWYgKCRzdGF0ZSAtZXEgJ3J1bm5pbmcnIC1hbmQgJG5hbWUgLW5lICcnKSB7CiAgICAgICAgdHJ5IHsgU3RvcC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJHQgPSBHZXQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJG5hbWUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLW5lICR0IC1hbmQgW3N0cmluZ10kdC5TdGF0ZSAtZXEgJ1J1bm5pbmcnKSB7IFN0b3AtV2l0aCAncmVwbGljYV93b3JrX3J1bm5pbmcnICdUaGUgd29yayB0YXNrIG9mIHRoaXMgc3RlcCBpcyBzdGlsbCBydW5uaW5nIGFuZCBkaWQgbm90IHN0b3AuIE5vdGhpbmcgd2FzIHJvbGxlZCBiYWNrLiBUcnkgYWdhaW4gaW4gYSBtaW51dGUuJyB9CiAgICAgICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgd29yayA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB0YXNrID0gJG5hbWU7IHN0YXJ0ZWRBdCA9IChHZXQtUHJvcCAkdyAnc3RhcnRlZEF0Jyk7IHN0YXRlID0gJ3N0b3BwZWQnOyBzdG9wcGVkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9ub3Rfc2V0dGxlZCcgJ1RoZSBmYWlsb3ZlciB0YXNrIHdhcyBzdG9wcGVkLCBhbmQgSHlwZXItViBuZWVkcyBhIG1pbnV0ZSB0byBmaW5pc2ggd2hhdCBpdCBiZWdhbi4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2sgeWV0OiByb2xsIGJhY2sgYWdhaW4gaW4gYSBtaW51dGUuJwogICAgfQogICAgaWYgKCRzdGF0ZSAtZXEgJ3N0b3BwZWQnIC1hbmQgKEdldC1ScE1pbnV0ZXNTaW5jZSAoR2V0LVByb3AgJHcgJ3N0b3BwZWRBdCcpKSAtbHQgMSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9ub3Rfc2V0dGxlZCcgJ1RoZSBmYWlsb3ZlciB0YXNrIHdhcyBzdG9wcGVkIGEgbW9tZW50IGFnby4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2sgeWV0OiByb2xsIGJhY2sgYWdhaW4gaW4gYSBtaW51dGUuJwogICAgfQp9CgojIEY0OiB0aGUgcmVwbGljYXRpb24gc3RhdGVzIHRoYXQgYXJlIFNFVFRMRUQgKEh5cGVyLVYgaXMgbm90IGluIHRoZSBtaWRkbGUgb2YgY2hhbmdpbmcgdGhlbSkuIEEgcm9sbGJhY2sgb2YgYSBmYWlsb3ZlciwgYSByZXZlcnNhbCBvciBhCiMgcHJlcGFyYXRpb24gYWN0cyBvbmx5IG9uIGEgc2V0dGxlZCBzdGF0ZTsgb24gYW55dGhpbmcgZWxzZSAtLSBhIHRyYW5zaXRpb25hbCBzdGF0ZSBzdWNoIGFzIHJlY292ZXJ5X2luX3Byb2dyZXNzLCBvciBvbmUgdGhpcyBydW5uZXIgZG9lcyBub3QKIyBrbm93IC0tIGl0IHJlZnVzZXMgcmVwbGljYV9ub3Rfc2V0dGxlZCBhbmQgdGhlIHN0ZXAgc3RheXMgaW50ZXJydXB0ZWQsIHNvIGEgbGF0ZSBjaGFuZ2UgY2FuIG5ldmVyIHNsaXAgcGFzdCBhIG5vLW9wIHJvbGxiYWNrIGFuZCBmaW5pc2ggYQojIGZhaWxvdmVyIGJlaGluZCBpdCAod2hpY2ggd291bGQgcmFpc2UgYSBjb3B5IGhlcmUgd2hpbGUgdGhlIHByaW1hcnkgaXMgY2FuY2VsbGVkKS4gQSBXSElURUxJU1QsIHNvIGEgbmV3IG9yIHVua25vd24gc3RhdGUgZmFpbHMgc2FmZSAocmVmdXNlZCkuCmZ1bmN0aW9uIEdldC1ScFNldHRsZWRTdGF0ZXMgewogICAgcmV0dXJuIEAoJ2Rpc2FibGVkJywgJ3JlYWR5X2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywgJ3JlcGxpY2F0aW5nJywgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicsCiAgICAgICAgJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicsICdmYWlsZWRfb3ZlcicsICdzdXNwZW5kZWQnLCAnZXJyb3InLCAncmVzeW5jaHJvbml6ZV9zdXNwZW5kZWQnKQp9CmZ1bmN0aW9uIFRlc3QtUnBTZXR0bGVkKCRTbmFwKSB7IHJldHVybiAoKEdldC1ScFNldHRsZWRTdGF0ZXMpIC1jb250YWlucyBbc3RyaW5nXSRTbmFwLnN0YXRlKSB9CmZ1bmN0aW9uIEFzc2VydC1ScFNldHRsZWQoJFNuYXApIHsKICAgIGlmICgtbm90IChUZXN0LVJwU2V0dGxlZCAkU25hcCkpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffbm90X3NldHRsZWQnICgnVGhlIHJlcGxpY2F0aW9uIGlzIGluIHN0YXRlICInICsgW3N0cmluZ10kU25hcC5zdGF0ZSArICciLCB3aGljaCBpcyBzdGlsbCBjaGFuZ2luZy4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2sgeWV0OiB0cnkgYWdhaW4gaW4gYSBtaW51dGUsIHdoZW4gaXQgaGFzIHNldHRsZWQuJykKICAgIH0KfQojIFRoZSBsYXN0IHRpbWUgYSByZXBsaWNhdGlvbiB3YXMgYXBwbGllZCB0byB0aGlzIHZpcnR1YWwgbWFjaGluZSBhcyBhIHJlcGxpY2EsIG9yICRudWxsIHdoZW4gaXQgY2Fubm90IGJlIHJlYWQuCmZ1bmN0aW9uIEdldC1ScExhc3RSZXBsaWNhdGlvbigkVm0pIHsKICAgICRtID0gJG51bGwKICAgIHRyeSB7ICRtID0gSHlwZXItVlxNZWFzdXJlLVZNUmVwbGljYXRpb24gLVZNICRWbSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRuIGluIEAoJ0xhc3RSZXBsaWNhdGlvblRpbWUnLCAnTFJlcGxUaW1lJykpIHsKICAgICAgICAkdiA9IEdldC1Qcm9wICRtICRuCiAgICAgICAgaWYgKCRudWxsIC1uZSAkdikgewogICAgICAgICAgICAkdCA9IENvbnZlcnRUby1VdGNUaW1lICR2CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHQgLWFuZCAkdC5ZZWFyIC1ndCAyMDAwKSB7IHJldHVybiAkdCB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KIyBBIHJlcGxpY2F0aW9uIHRoYXQgYXJyaXZlZCBhZnRlciB0aGlzIHN0ZXAgYmVnYW4gKGl0cyBzdGFydGluZ0F0KSBtZWFucyB0aGUgcHJpbWFyeSBzdGlsbCBzZW5kczogaXQgaXMgbGl2ZS4gQSBiZXN0LWVmZm9ydCBsb2NhbCBjaGVjaywgbm90IHRoZQojIHNwbGl0LWJyYWluIGd1YXJkICh0aGF0IGlzIHRoZSBzZXJ2ZXIncyByZWFkIG9mIHRoZSBwcmltYXJ5LCBBRFItMDExNyk6IGl0IGNhdGNoZXMgYSBsaXZlIHByaW1hcnkgb25seSBpZiBpdHMgcmVwbGljYXRpb24gY3ljbGUgZmlyZXMgaW4gdGhpcwojIHdpbmRvdywgYW5kIG9ubHkgd2hlbiB0aGUgdGltZSBjYW4gYmUgcmVhZC4gQSBwcmltYXJ5IHRoYXQgaXMgb2ZmIG9yIHByZXBhcmVkIHNlbmRzIG5vdGhpbmcgbW9yZSwgc28gaXQgbmV2ZXIgcmVmdXNlcyBhIGdlbnVpbmUgZmFpbG92ZXIuCmZ1bmN0aW9uIEFzc2VydC1ScE5vTGF0ZVJlcGxpY2F0aW9uKCRWbSwgJFN0ZXApIHsKICAgICRzdGFydGVkQXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJFN0ZXAgJ3N0YXJ0aW5nQXQnKQogICAgaWYgKCRudWxsIC1lcSAkc3RhcnRlZEF0KSB7IHJldHVybiB9CiAgICAkbGFzdCA9IEdldC1ScExhc3RSZXBsaWNhdGlvbiAkVm0KICAgIGlmICgkbnVsbCAtbmUgJGxhc3QgLWFuZCAkbGFzdCAtZ3QgJHN0YXJ0ZWRBdC5BZGRTZWNvbmRzKDUpKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3ByaW1hcnlfbGl2ZScgJ1RoZSBwcmltYXJ5IGlzIHN0aWxsIHJlcGxpY2F0aW5nIHRvIHRoaXMgaG9zdCAoYSByZXBsaWNhdGlvbiBhcnJpdmVkIGFmdGVyIHRoZSBmYWlsb3ZlciBiZWdhbiksIHNvIGl0IGlzIHN0aWxsIGxpdmUuIEZhaWxpbmcgb3ZlciBub3cgd291bGQgcmFpc2UgYW4gb3V0LW9mLWRhdGUgY29weS4gQ2FuY2VsIHRoZSBwcmVwYXJhdGlvbiBvbiB0aGUgcHJpbWFyeSAob3Igc2h1dCB0aGUgcHJpbWFyeSBkb3duKSBhbmQgdHJ5IGFnYWluLicKICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX2NvbmZpZ3VyZTogcmVwbGljYV9jb25maWd1cmVfaG9zdC4gT25lIHN0ZXAsIGNvbmZpZ3VyZTogdGhlIHJlcGxpY2F0aW9uIHNlcnZlciBhY2NlcHRzIEtlcmJlcm9zIG92ZXIgSFRUUCAocG9ydCA4MCksIHRoZQojIHByaW1hcnkgaXMgYXV0aG9yaXplZCwgSHlwZXItVidzIGZpcmV3YWxsIHJ1bGUgZm9yIHRoZSBsaXN0ZW5lciBpcyBvbi4gV2hhdCB3YXMgdGhlcmUgYmVmb3JlIGlzIGluIHBhcmFtcy5iZWZvcmUuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9jb25maWd1cmUtY29uZmlndXJlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwcmltYXJ5ID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3ByaW1hcnlTZXJ2ZXInKQogICAgJHNydiA9IEh5cGVyLVZcR2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIKICAgIGlmICgoR2V0LVByb3AgJHNydiAnUmVwbGljYXRpb25FbmFibGVkJykgLW5lICR0cnVlIC1vciBbaW50XShHZXQtUHJvcCAkc3J2ICdLZXJiZXJvc0F1dGhlbnRpY2F0aW9uUG9ydCcpIC1uZSA4MCkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIGlmICgtbm90IChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRzcnYgJ0FsbG93ZWRBdXRoZW50aWNhdGlvblR5cGUnKSkuQ29udGFpbnMoJ2tlcmJlcm9zJykpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkaGF2ZSA9IEAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLkFsbG93ZWRQcmltYXJ5U2VydmVyKS5FcXVhbHMoJHByaW1hcnksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pCiAgICBpZiAoJGhhdmUuQ291bnQgLWVxIDApIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkcnVsZSA9IEdldC1ScEZpcmV3YWxsUnVsZQogICAgaWYgKCRudWxsIC1lcSAkcnVsZSAtb3IgLW5vdCAoVGVzdC1ScFJ1bGVFbmFibGVkICRydWxlKSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIHJldHVybiAnZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX2NvbmZpZ3VyZS1jb25maWd1cmUoJEUsICRTdGVwLCAkWCkgewogICAgJHByaW1hcnkgPSBbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncHJpbWFyeVNlcnZlcicpCiAgICAkc3RvcmFnZSA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdzdG9yYWdlUGF0aCcpCiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRzdG9yYWdlKSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoJG51bGwgLWVxICRydWxlKSB7IFN0b3AtV2l0aCAncmVwbGljYV9maXJld2FsbF9taXNzaW5nJyAnVGhpcyBjb21wdXRlciBoYXMgbm8gZmlyZXdhbGwgcnVsZSBmb3IgdGhlIEh5cGVyLVYgUmVwbGljYSBIVFRQIGxpc3RlbmVyLCBzbyBpdCBjYW5ub3QgcmVjZWl2ZSByZXBsaWNhcy4nIH0KICAgICRzcnYgPSBIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uU2VydmVyCiAgICBpZiAoKEdldC1Qcm9wICRzcnYgJ1JlcGxpY2F0aW9uRW5hYmxlZCcpIC1lcSAkdHJ1ZSAtYW5kIFtpbnRdKEdldC1Qcm9wICRzcnYgJ0tlcmJlcm9zQXV0aGVudGljYXRpb25Qb3J0JykgLW5lIDgwKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3BvcnRfZGlmZmVycycgJ1JlcGxpY2F0aW9uIGlzIGFscmVhZHkgb24gd2l0aCBhbm90aGVyIHBvcnQuIEVhc3lSTU0gdXNlcyBwb3J0IDgwOyBjaGFuZ2UgaXQgaW4gSHlwZXItViBNYW5hZ2VyIGZpcnN0LicKICAgIH0KICAgICMgQ2VydGlmaWNhdGUgcmVwbGljYXRpb24gdGhhdCBpcyBzZXQgdXAgYWxyZWFkeSBzdGF5czogdGhlIGhvc3QgdGhlbiBhY2NlcHRzIGJvdGguCiAgICAkYXV0aCA9ICdLZXJiZXJvcycKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkc3J2ICdBbGxvd2VkQXV0aGVudGljYXRpb25UeXBlJykpLkNvbnRhaW5zKCdjZXJ0aWZpY2F0ZScpKSB7ICRhdXRoID0gJ0NlcnRpZmljYXRlQW5kS2VyYmVyb3MnIH0KICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIgLVJlcGxpY2F0aW9uRW5hYmxlZCAkdHJ1ZSAtQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZSAkYXV0aCAtS2VyYmVyb3NBdXRoZW50aWNhdGlvblBvcnQgODAgLUVycm9yQWN0aW9uIFN0b3AKICAgICRoYXZlID0gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uQWxsb3dlZFByaW1hcnlTZXJ2ZXIpLkVxdWFscygkcHJpbWFyeSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkKICAgIGlmICgkaGF2ZS5Db3VudCAtZXEgMCkgeyBIeXBlci1WXE5ldy1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1BbGxvd2VkUHJpbWFyeVNlcnZlciAkcHJpbWFyeSAtUmVwbGljYVN0b3JhZ2VMb2NhdGlvbiAkc3RvcmFnZSAtVHJ1c3RHcm91cCAnRWFzeVJNTScgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKC1ub3QgKFRlc3QtUnBSdWxlRW5hYmxlZCAkcnVsZSkpIHsgRW5hYmxlLU5ldEZpcmV3YWxsUnVsZSAtTmFtZSAnVklSVC1IVlJIVFRQTC1Jbi1UQ1AtTm9TY29wZScgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBQdXRzIGJhY2sgd2hhdCBwYXJhbXMuYmVmb3JlIHNheXMgd2FzIHRoZXJlOiBhbiBlbnRyeSB0aGlzIG9wZXJhdGlvbiBtYWRlIGdvZXMsIHRoZSBsaXN0ZW5lcidzIHJ1bGUgZ29lcyBvZmYgaWYgaXQgd2FzIG9mZiwgYW5kIHRoZQojIHNlcnZlciBnb2VzIGJhY2sgdG8gaXRzIGF1dGhlbnRpY2F0aW9uIChvciBvZmYgaWYgaXQgd2FzIG9mZikuIE5vdGhpbmcgZWxzZSBpcyB0b3VjaGVkLgpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19jb25maWd1cmUoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkYiA9IEdldC1ScFBhcmFtICRFICdiZWZvcmUnCiAgICAkcHJpbWFyeSA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdwcmltYXJ5U2VydmVyJykKICAgIGlmICgoR2V0LVByb3AgJGIgJ2VudHJ5RXhpc3RlZCcpIC1uZSAkdHJ1ZSkgewogICAgICAgICRoYXZlID0gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uQXV0aG9yaXphdGlvbkVudHJ5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uQWxsb3dlZFByaW1hcnlTZXJ2ZXIpLkVxdWFscygkcHJpbWFyeSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkKICAgICAgICBpZiAoJGhhdmUuQ291bnQgLWd0IDApIHsgSHlwZXItVlxSZW1vdmUtVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtQWxsb3dlZFByaW1hcnlTZXJ2ZXIgJHByaW1hcnkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0KICAgICRydWxlID0gR2V0LVJwRmlyZXdhbGxSdWxlCiAgICBpZiAoJG51bGwgLW5lICRydWxlIC1hbmQgKEdldC1Qcm9wICRiICdmaXJld2FsbEVuYWJsZWQnKSAtbmUgJHRydWUgLWFuZCAoVGVzdC1ScFJ1bGVFbmFibGVkICRydWxlKSkgeyBEaXNhYmxlLU5ldEZpcmV3YWxsUnVsZSAtTmFtZSAnVklSVC1IVlJIVFRQTC1Jbi1UQ1AtTm9TY29wZScgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKChHZXQtUHJvcCAkYiAnZW5hYmxlZCcpIC1uZSAkdHJ1ZSkgewogICAgICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIgLVJlcGxpY2F0aW9uRW5hYmxlZCAkZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gZWxzZSB7CiAgICAgICAgJHdhcyA9IFtzdHJpbmddKEdldC1Qcm9wICRiICdhdXRoZW50aWNhdGlvbicpCiAgICAgICAgJGF1dGggPSAnS2VyYmVyb3MnCiAgICAgICAgaWYgKCR3YXMgLWVxICdjZXJ0aWZpY2F0ZScpIHsgJGF1dGggPSAnQ2VydGlmaWNhdGUnIH0gZWxzZWlmICgkd2FzIC1lcSAnY2VydGlmaWNhdGVfYW5kX2tlcmJlcm9zJykgeyAkYXV0aCA9ICdDZXJ0aWZpY2F0ZUFuZEtlcmJlcm9zJyB9CiAgICAgICAgSHlwZXItVlxTZXQtVk1SZXBsaWNhdGlvblNlcnZlciAtQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZSAkYXV0aCAtRXJyb3JBY3Rpb24gU3RvcAogICAgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfY29uZmlndXJlKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfY29uZmlndXJlLmNvbmZpZ3VyZScgJ1RoZSBob3N0IGFjY2VwdHMgcmVwbGljYXMgb25seSB3aGVuIGFsbCBvZiBpdCBpcyBzZXQ6IHRoZSBzZXJ2ZXIsIHRoZSBhdXRob3JpemVkIHByaW1hcnkgYW5kIHRoZSBmaXJld2FsbCBydWxlLiBSZXN1bWUgZmluaXNoZXMgd2hhdCBpcyBtaXNzaW5nOyBSb2xsIGJhY2sgcHV0cyBiYWNrIHdoYXQgd2FzIHRoZXJlIGJlZm9yZS4nKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfZW5hYmxlOiByZXBsaWNhX2VuYWJsZS4gU3RlcHMgZW5hYmxlIChyZXBsaWNhdGlvbiBvbiwgZmlyc3QgY29weSBub3Qgc3RhcnRlZCkgYW5kIHN0YXJ0X2luaXRpYWwgKHRoZSBmaXJzdCBjb3B5IGJlZ2luczsKIyBIeXBlci1WIGdvZXMgb24gd2l0aCBpdCBieSBpdHNlbGYsIGFuZCBpdCBzdXJ2aXZlcyBhIHJlc3RhcnQgb2YgZWl0aGVyIGhvc3QpLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZW5hYmxlLWVuYWJsZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1uZSAnZGlzYWJsZWQnKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZW5hYmxlLWVuYWJsZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90ICRpZAogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZW5hYmxlJyAkc25hcAogICAgIyBUaGUgVk0gaXMgd3JpdHRlbiBkb3duLCBhbmQgc2F2ZWQsIGJlZm9yZSB0aGUgZWZmZWN0IHRoYXQgbWFrZXMgdGhlIHJlcGxpY2F0aW9uOyBpdCBpcyBhIHJlZ2lzdGVyZWQgVk0sIG5ldmVyIGEgbGVmdG92ZXIgY2FuZGlkYXRlLgogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3ZtJyAkaWQgMCAkZmFsc2UgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJHNwZWMgPSBAewogICAgICAgIFJlcGxpY2FTZXJ2ZXJOYW1lID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3JlcGxpY2FTZXJ2ZXInKQogICAgICAgIFJlcGxpY2FTZXJ2ZXJQb3J0ID0gODAKICAgICAgICBBdXRoZW50aWNhdGlvblR5cGUgPSAnS2VyYmVyb3MnCiAgICAgICAgUmVwbGljYXRpb25GcmVxdWVuY3lTZWMgPSBbaW50XShHZXQtUnBQYXJhbSAkRSAnZnJlcXVlbmN5U2Vjb25kcycpCiAgICAgICAgQ29tcHJlc3Npb25FbmFibGVkID0gKChHZXQtUnBQYXJhbSAkRSAnY29tcHJlc3Npb24nKSAtZXEgJHRydWUpCiAgICB9CiAgICAkcG9pbnRzID0gW2ludF0oR2V0LVJwUGFyYW0gJEUgJ3JlY292ZXJ5UG9pbnRzJykKICAgIGlmICgkcG9pbnRzIC1ndCAwKSB7ICRzcGVjWydSZWNvdmVyeUhpc3RvcnknXSA9ICRwb2ludHMgfQogICAgSHlwZXItVlxFbmFibGUtVk1SZXBsaWNhdGlvbiAtVk0gJHNuYXAudm0gQHNwZWMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2VuYWJsZS1zdGFydF9pbml0aWFsKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoQCgnaW5pdGlhbF9yZXBsaWNhdGlvbl9pbl9wcm9ncmVzcycsICd3YWl0aW5nX2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywgJ3JlcGxpY2F0aW5nJykgLWNvbnRhaW5zICRzbmFwLnN0YXRlKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZW5hYmxlLXN0YXJ0X2luaXRpYWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1uZSAncHJpbWFyeScpIHsgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgJHNuYXAubW9kZSArICciLCBzdGF0ZSAiJyArICRzbmFwLnN0YXRlICsgJyIsIHdoaWNoIGRvZXMgbm90IGFsbG93IHRoaXMuJykgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAncmVhZHlfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nKSB7CiAgICAgICAgSHlwZXItVlxTdGFydC1WTUluaXRpYWxSZXBsaWNhdGlvbiAtVk0gJHNuYXAudm0gLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gZWxzZWlmIChAKCdpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywgJ3dhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnKSAtbm90Y29udGFpbnMgJHNuYXAuc3RhdGUpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffc3RhdGUnICgnVGhlIHJlcGxpY2F0aW9uIG9mIHRoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGluIG1vZGUgIicgKyAkc25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgJHNuYXAuc3RhdGUgKyAnIiwgd2hpY2ggZG9lcyBub3QgYWxsb3cgdGhpcy4nKQogICAgfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2sgaXMgInR1cm4gdGhlIHJlcGxpY2F0aW9uIG9mZiBhZ2FpbiI6IHRoZSByZXBsaWNhIHZpcnR1YWwgbWFjaGluZSBvbiB0aGUgb3RoZXIgaG9zdCBpcyBsZWZ0IGFzIGl0IGlzIChhIHJlZ2lzdGVyZWQgVk0pLgpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19lbmFibGUoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1uZSAnZGlzYWJsZWQnKSB7CiAgICAgICAgIyBQaXBlZCBieSB0aGUgcmVwbGljYXRpb24gb2JqZWN0OiBSZW1vdmUtVk1SZXBsaWNhdGlvbiAtVk0gPG9iamVjdD4gdGhyb3dzIGEgTnVsbFJlZmVyZW5jZSBWaXJ0dWFsaXphdGlvbkV4Y2VwdGlvbiBvbiBhIHJlYWwgaG9zdC4KICAgICAgICAkcmVwID0gQChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcCkKICAgICAgICBpZiAoJHJlcC5Db3VudCAtZ3QgMCkgeyAkcmVwIHwgSHlwZXItVlxSZW1vdmUtVk1SZXBsaWNhdGlvbiAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfZW5hYmxlKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc3RhcnRfaW5pdGlhbCcpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZW5hYmxlLnN0YXJ0X2luaXRpYWwnICdSZXBsaWNhdGlvbiBpcyBvbiBhbmQgdGhlIGZpcnN0IGNvcHkgaXMgYmVpbmcgc3RhcnRlZC4gSHlwZXItViBkb2VzIHRoZSBjb3B5IGl0c2VsZi4gUmVzdW1lIHN0YXJ0cyBpdCBpZiBpdCBkaWQgbm90IHN0YXJ0OyBSb2xsIGJhY2sgdHVybnMgdGhlIHJlcGxpY2F0aW9uIG9mZi4nKQogICAgfQogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2VuYWJsZS5lbmFibGUnICdOb3RoaW5nIGlzIGNvcGllZCB5ZXQuIFJlc3VtZSB0dXJucyByZXBsaWNhdGlvbiBvbjsgUm9sbCBiYWNrIGxlYXZlcyB0aGUgdmlydHVhbCBtYWNoaW5lIGFzIGl0IHdhcy4nKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZDogdGhlIHByaW1hcnkncyBoYWxmIG9mIGEgcGxhbm5lZCBmYWlsb3Zlci4gbW9kZSBwcmVwYXJlOiBxdWllc2NlICh0aGUgZ3Vlc3QgaXMgc2h1dCBkb3duKSwgc2VuZF9kZWx0YQojICh0aGUgbGFzdCBjaGFuZ2VzIGdvIHRvIHRoZSByZXBsaWNhOyB0aGUgVk0gaXMgdGhlbiAicHJlcGFyZWQgZm9yIGZhaWxvdmVyIikuIG1vZGUgY2FuY2VsOiBjYW5jZWwgKHRoZSBwcmVwYXJhdGlvbiBpcyBjYW5jZWxsZWQgYW5kCiMgcmVwbGljYXRpb24gZ29lcyBvbiksIHN0YXJ0ICh0aGUgVk0gaXMgc3RhcnRlZCBhZ2FpbiB3aGVuIGFza2VkKS4gVGhlIHJlcGxpY2EgaXMgc3dpdGNoZWQgb3ZlciBieSByZXBsaWNhX3JldmVyc2UsIG9uIHRoZSBvdGhlciBob3N0LAojIGFuZCBvbmx5IGFmdGVyIHRoaXMgb3BlcmF0aW9uIGhhcyBzdWNjZWVkZWQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXF1aWVzY2UoJEUsICRTdGVwLCAkWCkgewogICAgaWYgKChHZXQtUnBWbVJ1biAoR2V0LVJwVm1JZCAkRSkpIC1lcSAnb2ZmJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgICMgQSBndWVzdCB0aGF0IGRvZXMgbm90IHNodXQgZG93biBpbiBhIHF1YXJ0ZXIgb2YgYW4gaG91ciBpcyBub3QgdHVybmVkIG9mZjogdGhlIG9wZXJhdGlvbiBpcyBpbnRlcnJ1cHRlZCBhbmQgYSBwZXJzb24gZGVjaWRlcy4KICAgIGlmICgoR2V0LVJwTWludXRlc1NpbmNlIChHZXQtUHJvcCAkU3RlcCAnc3RhcnRpbmdBdCcpKSAtZ3QgMTUpIHsgcmV0dXJuICdmYWlsZWQnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtcXVpZXNjZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90ICRpZAogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJHNuYXAudm0uU3RhdGUpIC1lcSAnb2ZmJykgeyByZXR1cm4gQHsgc2tpcCA9ICR0cnVlIH0gfQogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZmFpbG92ZXJfcHJlcGFyZScgJHNuYXAKICAgIFN0YXJ0LVJwR3Vlc3RTaHV0ZG93biAkaWQKICAgIHJldHVybiBAeyBqb2JJZCA9ICcnOyBkb25lID0gJGZhbHNlIH0KfQpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19xdWllc2NlKCRFLCAkU3RlcCwgJElkcykgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgaWYgKChHZXQtUnBQYXJhbSAkRSAnd2FzUnVubmluZycpIC1lcSAkdHJ1ZSAtYW5kIChHZXQtUnBWbVJ1biAkaWQpIC1lcSAnb2ZmJykgeyBTdGFydC1ScFZtICRpZCB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1zZW5kX2RlbHRhKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoJHNuYXAubW9kZSAtZXEgJ3ByaW1hcnknIC1hbmQgJHNuYXAuc3RhdGUgLWVxICdwcmVwYXJlZF9mb3JfZmFpbG92ZXInKSB7IHJldHVybiAnZG9uZScgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAnZXJyb3InKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXNlbmRfZGVsdGEoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRzbmFwLnZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgbXVzdCBiZSBvZmYgYmVmb3JlIHRoZSBsYXN0IGNoYW5nZXMgYXJlIHNlbnQuJyB9CiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9wcmVwYXJlJyAkc25hcAogICAgcmV0dXJuIEB7IHdvcmsgPSAkdHJ1ZSB9Cn0KIyBSdW5zIGluIGEgd29yayB0YXNrIG9mIHRoZSBydW5uZXI6IHRoZSBjYWxsIHJldHVybnMgd2hlbiB0aGUgbGFzdCBjaGFuZ2VzIGhhdmUgcmVhY2hlZCB0aGUgcmVwbGljYS4KZnVuY3Rpb24gV29yay1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtc2VuZF9kZWx0YSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykgeyByZXR1cm4gQHsgcHJlcGFyZWQgPSAkdHJ1ZSB9IH0KICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX3ByZXBhcmUnICRzbmFwCiAgICBIeXBlci1WXFN0YXJ0LVZNRmFpbG92ZXIgLVZNICRzbmFwLnZtIC1QcmVwYXJlIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IHByZXBhcmVkID0gJHRydWUgfQp9CiMgVGhlIGxhc3Qgc3RlcCBvZiB0aGUgcHJlcGFyYXRpb246IHRoZSB2aXJ0dWFsIG1hY2hpbmUgKHByZXBhcmVkLCBvZmYsIHN0aWxsIHRoaXMgaG9zdCdzKSBpcyB0b2xkIHRoYXQgdGhlIG5ldyBwcmltYXJ5IG1heSByZXBsaWNhdGUgdG8gaXQsIHdoaWNoIGlzCiMgd2hhdCBsZXRzIHRoZSByZXZlcnNhbCBvbiB0aGUgb3RoZXIgaG9zdCByZWFjaCB0aGlzIG9uZSAoSHlwZXItVjogImRvZXMgbm90IGhhdmUgdGhlIEFsbG93ZWRQcmltYXJ5U2VydmVyIHByb3BlcnR5IHNldCIgb3RoZXJ3aXNlKS4gSXQgcnVucyB3aGlsZQojIHRoZSBmYWlsb3ZlciBpcyBvbmx5IFBSRVBBUkVELCBzbyBhIGZhaWx1cmUgbGVhdmVzIHRoaXMgaG9zdCB0aGUgcHJpbWFyeTogUm9sbCBiYWNrIGNhbmNlbHMgdGhlIHByZXBhcmF0aW9uIGFuZCBub3RoaW5nIGhhcyBiZWVuIHN3aXRjaGVkIG92ZXIuCiMgTm8gcm9sbGJhY2sgb2YgaXRzIG93bjogdGhlIGFsbG93ZWQgcHJpbWFyeSBvbiB0aGUgdmlydHVhbCBtYWNoaW5lIGlzIGhhcm1sZXNzIHdoaWxlIGl0IHJlcGxpY2F0ZXMgdGhlIG90aGVyIHdheS4KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1hdXRob3JpemVfcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKC1ub3QgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkd2FudCA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdyZXZlcnNlUHJpbWFyeScpCiAgICAkaGF2ZSA9IFtzdHJpbmddKEdldC1Qcm9wIChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcCB8IFNlbGVjdC1PYmplY3QgLUZpcnN0IDEpICdBbGxvd2VkUHJpbWFyeVNlcnZlcicpCiAgICBpZiAoJHdhbnQgLW5lICcnIC1hbmQgJGhhdmUgLW5lICcnIC1hbmQgJGhhdmUuU3BsaXQoJy4nKVswXS5FcXVhbHMoJHdhbnQuU3BsaXQoJy4nKVswXSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLWF1dGhvcml6ZV9yZXZlcnNlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICAjIE9ubHkgYSBwcmVwYXJlZCBmYWlsb3ZlciBvZiBhIHByaW1hcnk6IGFueXRoaW5nIGVsc2UgaXMgbm90IHRoZSBzdGF0ZSB0aGlzIHN0ZXAgd2FzIG1hZGUgZm9yLgogICAgaWYgKC1ub3QgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffc3RhdGUnICgnVGhlIHJlcGxpY2F0aW9uIG9mIHRoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGluIG1vZGUgIicgKyBbc3RyaW5nXSRzbmFwLm1vZGUgKyAnIiwgc3RhdGUgIicgKyBbc3RyaW5nXSRzbmFwLnN0YXRlICsgJyIsIHdoaWNoIGRvZXMgbm90IGFsbG93IHRoaXMuJykKICAgIH0KICAgICRuYW1lZCA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdyZXZlcnNlUHJpbWFyeScpCiAgICAkbm93ID0gW3N0cmluZ10oR2V0LVByb3AgKEh5cGVyLVZcR2V0LVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1FcnJvckFjdGlvbiBTdG9wIHwgU2VsZWN0LU9iamVjdCAtRmlyc3QgMSkgJ1JlcGxpY2FTZXJ2ZXJOYW1lJykKICAgICMgVGhlIG90aGVyIGhvc3QgaXMgdGhlIG9uZSB0aGUgcHJlcGFyYXRpb24gbmFtZWQ7IGEgcmVwbGljYXRpb24gdGhhdCBwb2ludHMgZWxzZXdoZXJlIG5vdyBpcyBub3QgYXV0aG9yaXplZCBmb3IuCiAgICBpZiAoJG5hbWVkIC1lcSAnJyAtb3IgLW5vdCAkbm93LlNwbGl0KCcuJylbMF0uRXF1YWxzKCRuYW1lZC5TcGxpdCgnLicpWzBdLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeScgJ1RoZSByZXBsaWNhIHNlcnZlciBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgdGhlIG9uZSB0aGUgcHJlcGFyYXRpb24gbmFtZWQsIHNvIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbiBpcyBub3QgYXV0aG9yaXplZC4gUm9sbCBiYWNrIGFuZCBwcmVwYXJlIGFnYWluLicKICAgIH0KICAgICRlbnRyeSA9IEFzc2VydC1ScFJldmVyc2VSZWFkeSAkbmFtZWQKICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1BbGxvd2VkUHJpbWFyeVNlcnZlciAoW3N0cmluZ10oR2V0LVByb3AgJGVudHJ5ICdBbGxvd2VkUHJpbWFyeVNlcnZlcicpKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2sgYmVmb3JlIHRoZSBzd2l0Y2gtb3ZlcjogdGhlIHByZXBhcmF0aW9uIGlzIGNhbmNlbGxlZCBhbmQgcmVwbGljYXRpb24gZ29lcyBvbi4gKEFuIG9wZXJhdGlvbiB0aGF0IGhhcyBzdWNjZWVkZWQgY2Fubm90IGJlIHJvbGxlZAojIGJhY2s7IG1vZGUgY2FuY2VsIGlzIHRoZSB3YXkgb3V0IG9mIGl0LCBhbmQgdGhlIHNlcnZlciByZWZ1c2VzIGl0IG9uY2UgcmVwbGljYV9yZXZlcnNlIGhhcyBzdGFydGVkIG9uIHRoZSBvdGhlciBob3N0LikKZnVuY3Rpb24gVW5kby1yZXBsaWNhX3VuZG9fcHJlcGFyZSgkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgIFN0b3AtUnBXb3JrICRFICRTdGVwCiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90ICRpZAogICAgIyBGNDogbmV2ZXIgZGlzbWlzcyAob3IgYWN0IG9uKSBhIHN0YXRlIHRoYXQgaXMgc3RpbGwgY2hhbmdpbmcgLS0gYSB0cmFuc2l0aW9uYWwgc3RhdGUgaGVyZSBjb3VsZCBzdGlsbCBzZXR0bGUgaW50byBwcmVwYXJlZF9mb3JfZmFpbG92ZXIsCiAgICAjIGFuZCBhIG5vLW9wIHJvbGxiYWNrIHdvdWxkIGxlYXZlIHRoZSBwcmltYXJ5IHByZXBhcmVkIHdoaWxlIHRoZSByZWNvcmQgc2FpZCByb2xsZWQgYmFjay4KICAgIEFzc2VydC1ScFNldHRsZWQgJHNuYXAKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicpIHsgSHlwZXItVlxTdG9wLVZNRmFpbG92ZXIgLVZNICRzbmFwLnZtIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcDsgcmV0dXJuIH0KICAgICMgQW55IG90aGVyIHNldHRsZWQgc3RhdGUgKHRoZSBwcmVwYXJhdGlvbiBkaWQgbm90IHRha2UsIG9yIHdhcyBhbHJlYWR5IGNhbmNlbGxlZCk6IG5vdGhpbmcgdG8gdW5kby4KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLWNhbmNlbCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncmVwbGljYXRpbmcnKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1jYW5jZWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX2NhbmNlbCcgJHNuYXAKICAgIEh5cGVyLVZcU3RvcC1WTUZhaWxvdmVyIC1WTSAkc25hcC52bSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtc3RhcnQoJEUsICRTdGVwLCAkWCkgewogICAgaWYgKChHZXQtUnBWbVJ1biAoR2V0LVJwVm1JZCAkRSkpIC1lcSAncnVubmluZycpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXN0YXJ0KCRFLCAkU3RlcCwgJFgpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgIGlmICgoR2V0LVJwUGFyYW0gJEUgJ3N0YXJ0QWZ0ZXInKSAtbmUgJHRydWUgLW9yIChHZXQtUnBWbVJ1biAkaWQpIC1uZSAnb2ZmJykgeyByZXR1cm4gQHsgc2tpcCA9ICR0cnVlIH0gfQogICAgU3RhcnQtUnBWbSAkaWQKICAgIHJldHVybiBAeyBqb2JJZCA9ICcnOyBkb25lID0gJGZhbHNlIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgIGlmICgkbnVsbCAtbmUgJFN0ZXAgLWFuZCBbc3RyaW5nXSRTdGVwLm5hbWUgLWVxICdzZW5kX2RlbHRhJykgewogICAgICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLnNlbmRfZGVsdGEnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG9mZiBhbmQgaXRzIHJlcGxpY2EgaXMgbmVhcmx5IHVwIHRvIGRhdGUuIE5vdGhpbmcgaGFzIGJlZW4gc3dpdGNoZWQgb3ZlcjogdGhlIHZpcnR1YWwgbWFjaGluZSBpcyBzdGlsbCB0aGlzIGhvc3QnJ3MuIFJlc3VtZSBzZW5kcyB0aGUgbGFzdCBjaGFuZ2VzOyBSb2xsIGJhY2sgY2FuY2VscyB0aGUgcHJlcGFyYXRpb24gYW5kIHN0YXJ0cyB0aGUgbWFjaGluZSBhZ2Fpbi4nKQogICAgfQogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ2F1dGhvcml6ZV9yZXZlcnNlJykgewogICAgICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLmF1dGhvcml6ZV9yZXZlcnNlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBvZmYgYW5kIHByZXBhcmVkLCBhbmQgaXRzIGxhc3QgY2hhbmdlcyBhcmUgb24gdGhlIHJlcGxpY2EuIE5vdGhpbmcgaGFzIGJlZW4gc3dpdGNoZWQgb3ZlcjogdGhlIHZpcnR1YWwgbWFjaGluZSBpcyBzdGlsbCB0aGlzIGhvc3QnJ3MuIFJlc3VtZSBsZXRzIHRoZSBvdGhlciBob3N0IHJlcGxpY2F0ZSBiYWNrIHRvIGl0OyBSb2xsIGJhY2sgY2FuY2VscyB0aGUgcHJlcGFyYXRpb24gYW5kIHN0YXJ0cyB0aGUgbWFjaGluZSBhZ2Fpbi4nKQogICAgfQogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIEAoJ2NhbmNlbCcsICdzdGFydCcpIC1jb250YWlucyBbc3RyaW5nXSRTdGVwLm5hbWUpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC5jYW5jZWwnICdUaGUgZmFpbG92ZXIgaXMgYmVpbmcgY2FuY2VsbGVkIGFuZCBub3RoaW5nIGhhcyBiZWVuIHN3aXRjaGVkIG92ZXIuIFJlc3VtZSBjYXJyaWVzIG9uIGNhbmNlbGxpbmcuJykKICAgIH0KICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLnF1aWVzY2UnICdUaGUgZ3Vlc3QgaXMgYmVpbmcgYXNrZWQgdG8gc2h1dCBkb3duLiBOb3RoaW5nIGhhcyBiZWVuIHNlbnQgb3Igc3dpdGNoZWQgb3Zlci4gUmVzdW1lIGFza3MgYWdhaW47IFJvbGwgYmFjayBzdGFydHMgdGhlIG1hY2hpbmUgYWdhaW4gaWYgaXQgaGFkIGJlZW4gcnVubmluZy4nKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHJlcGxpY2FfcmV2ZXJzZTogdGhlIHJlcGxpY2EncyBoYWxmIG9mIGEgcGxhbm5lZCBmYWlsb3Zlciwgb3Igb25seSB0aGUgcmV2ZXJzYWwgb2YgYSByZXBsaWNhdGlvbiB0aGF0IGhhcyBmYWlsZWQgb3ZlciBhbHJlYWR5LgojIFN0ZXBzIGZhaWxfb3ZlciAodGhlIHJlcGxpY2EgYmVjb21lcyB0aGUgdmlydHVhbCBtYWNoaW5lOyBza2lwcGVkIHdoZW4gc3dpdGNoT3ZlciBpcyBmYWxzZSksIHJldmVyc2UgKHRoZSBvbGQgcHJpbWFyeSBiZWNvbWVzIHRoZQojIHJlcGxpY2EpLCBzdGFydCAodGhlIHZpcnR1YWwgbWFjaGluZSBpcyBzdGFydGVkIHdoZW4gYXNrZWQpLiBCZWZvcmUgZmFpbF9vdmVyLCBSb2xsIGJhY2sgY2FuY2VsczsgYWZ0ZXIgcmV2ZXJzZSwgbm90aGluZyBjYW4gYmUgdW5kb25lIGhlcmUuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9yZXZlcnNlLWZhaWxfb3ZlcigkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKEAoJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicsICdmYWlsZWRfb3ZlcicpIC1jb250YWlucyAkc25hcC5zdGF0ZSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScpIHsgcmV0dXJuICdkb25lJyB9CiAgICBpZiAoJHNuYXAuc3RhdGUgLWVxICdlcnJvcicpIHsgcmV0dXJuICdmYWlsZWQnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX3JldmVyc2UtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmICgoR2V0LVJwUGFyYW0gJEUgJ3N3aXRjaE92ZXInKSAtbmUgJHRydWUpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9zd2l0Y2gnICRzbmFwCiAgICByZXR1cm4gQHsgd29yayA9ICR0cnVlIH0KfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2sgb2YgdGhlIHJ1bm5lci4gSXQgbmV2ZXIgc3RhcnRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW5kIG5ldmVyIHJlbW92ZXMgdGhlIHJlcGxpY2F0aW9uLgpmdW5jdGlvbiBXb3JrLXJlcGxpY2FfcmV2ZXJzZS1mYWlsX292ZXIoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmIChAKCdmYWlsZWRfb3Zlcl93YWl0aW5nX2NvbXBsZXRpb24nLCAnZmFpbGVkX292ZXInKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuIEB7IGZhaWxlZE92ZXIgPSAkdHJ1ZSB9IH0KICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX3N3aXRjaCcgJHNuYXAKICAgICMgSW4gYSBwbGFubmVkIGZhaWxvdmVyIHRoZSBwcmltYXJ5IGlzIG9mZiBhbmQgcHJlcGFyZWQsIHNvIGEgcmVwbGljYXRpb24gYWZ0ZXIgdGhpcyBzdGVwIGJlZ2FuIG1lYW5zIGl0cyBwcmVwYXJhdGlvbiB3YXMgY2FuY2VsbGVkIG91dHNpZGUKICAgICMgRWFzeVJNTTogZmFpbGluZyBvdmVyIHdvdWxkIHJhaXNlIGFuIG91dC1vZi1kYXRlIGNvcHkgYmVzaWRlIGl0LgogICAgQXNzZXJ0LVJwTm9MYXRlUmVwbGljYXRpb24gJHNuYXAudm0gJFN0ZXAKICAgIEh5cGVyLVZcU3RhcnQtVk1GYWlsb3ZlciAtVk0gJHNuYXAudm0gLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gQHsgZmFpbGVkT3ZlciA9ICR0cnVlIH0KfQpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19mYWlsb3ZlcigkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgICMgVGhlIHdvcmsgdGFzayB0aGF0IHJ1bnMgU3RhcnQtVk1GYWlsb3ZlciBpcyBzdG9wcGVkIGZpcnN0LCBhbmQgdGhlIHN0YXRlIGlzIHJlYWQgYWZ0ZXIgaXQgaGFzIHNldHRsZWQ6IGEgcm9sbGJhY2sgbmV2ZXIgbGVhdmVzIGEgbGF0ZQogICAgIyBmYWlsb3ZlciB0byBmaW5pc2ggYmVoaW5kIGl0ICh0aGF0IHdvdWxkIHJhaXNlIGEgY29weSBoZXJlIHdoaWxlIHRoZSBwcmltYXJ5IGlzIGNhbmNlbGxlZCkuCiAgICBTdG9wLVJwV29yayAkRSAkU3RlcAogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAkaWQKICAgICMgRjQ6IHJlZnVzZSBvbiBhbnkgc3RhdGUgdGhhdCBpcyBzdGlsbCBjaGFuZ2luZywgcmF0aGVyIHRoYW4gcmVhZGluZyBhIHRyYW5zaXRpb25hbCBzdGF0ZSAoZS5nLiByZWNvdmVyeV9pbl9wcm9ncmVzcykgYXMgIm5vdGhpbmcgaGFwcGVuZWQiCiAgICAjIGFuZCBkb2luZyBhIG5vLW9wIHJvbGxiYWNrIHdoaWxlIEh5cGVyLVYgZ29lcyBvbiB0byBmaW5pc2ggdGhlIGZhaWxvdmVyIGJlaGluZCBpdCAoc3BsaXQgYnJhaW4pLiBUaGUgc3RlcCBzdGF5cyBpbnRlcnJ1cHRlZCBhbmQgaXMgcmV0cmllZC4KICAgIEFzc2VydC1ScFNldHRsZWQgJHNuYXAKICAgICMgQSBmYWlsb3ZlciB0aGF0IGhhcyBiZWVuIGNvbXBsZXRlZCBjYW5ub3QgYmUgdGFrZW4gYmFjayBoZXJlOiB0aGlzIGhvc3QgaG9sZHMgdGhlIHZpcnR1YWwgbWFjaGluZSwgYW5kIHRoZSB3YXkgb24gaXMgdG8gcmV2ZXJzZS4KICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLW9yICRzbmFwLnN0YXRlIC1lcSAnZmFpbGVkX292ZXInKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX2Nhbm5vdF91bmRvJyAnVGhlIGZhaWxvdmVyIGhhcyBiZWVuIGNvbXBsZXRlZCBvbiB0aGlzIGhvc3QsIHNvIGl0IGNhbm5vdCBiZSB1bmRvbmUgZnJvbSBoZXJlLiBSZXN1bWUgdGhlIG9wZXJhdGlvbiB0byByZXZlcnNlIHRoZSByZXBsaWNhdGlvbiwgb3IgcnVuIGEgcGxhbm5lZCBmYWlsb3ZlciBiYWNrIGZyb20gdGhlIG90aGVyIGhvc3QuJwogICAgfQogICAgIyBBIGhhbGYgZmFpbG92ZXIgdGhhdCBpcyBvbmx5IHdhaXRpbmcgZm9yIGNvbXBsZXRpb24gaXMgY2FuY2VsbGVkLCBzbyB0aGlzIGhvc3QgaXMgYSByZXBsaWNhIGFnYWluLgogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdyZXBsaWNhJyAtYW5kICRzbmFwLnN0YXRlIC1lcSAnZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJykgeyBIeXBlci1WXFN0b3AtVk1GYWlsb3ZlciAtVk0gJHNuYXAudm0gLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wOyByZXR1cm4gfQogICAgIyBBbnkgb3RoZXIgc2V0dGxlZCByZXBsaWNhIHN0YXRlIChyZXBsaWNhdGluZywgc3VzcGVuZGVkLCAuLi4pOiB0aGUgZmFpbG92ZXIgZGlkIG5vdCB0YWtlIGVmZmVjdCwgc28gdGhlcmUgaXMgbm90aGluZyB0byB1bmRvLgp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX3JldmVyc2UtcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX3JldmVyc2UtcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgQXNzZXJ0LVJwQWxsb3dlZCAncmV2ZXJzZScgJHNuYXAKICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1SZXZlcnNlIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBBIHJldmVyc2VkIHJlcGxpY2F0aW9uIGlzIG5vdCB1bmRvbmUgYnkgdGhpcyBvcGVyYXRpb246IHRoZSB3YXkgYmFjayBpcyBhIHBsYW5uZWQgZmFpbG92ZXIgZnJvbSB0aGUgb3RoZXIgaG9zdC4KIyBXaGlsZSB0aGUgVk0ncyBtb2RlIGlzIHN0aWxsICJyZXBsaWNhIiB0aGUgcmV2ZXJzYWwgZGlkIG5vdCBoYXBwZW4sIHNvIHRoZXJlIGlzIG5vdGhpbmcgdG8gdW5kbyBhbmQgdGhlIHJvbGxiYWNrIGdvZXMgb24gdG8gdGhlIGZhaWxvdmVyIChCMToKIyBhIHJlZnVzYWwgaGVyZSB3b3VsZCBzdHJhbmQgdGhlIHByaW1hcnkgb2ZmIGFuZCBwcmVwYXJlZCwgd2l0aCB0aGUgcmVwbGljYSBob3N0IGZhaWxlZCBvdmVyIGFuZCBubyB3YXkgYmFjaykuCmZ1bmN0aW9uIFVuZG8tcmVwbGljYV91bmRvX3JldmVyc2UoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgIyBGNDogYSByZXZlcnNhbCBpbiBwcm9ncmVzcyAoYSBzdGF0ZSBzdGlsbCBjaGFuZ2luZykgbXVzdCBub3QgYmUgcmVhZCBhcyAibm90IHJldmVyc2VkIHlldCIgYW5kIHNraXBwZWQ7IGl0IHN0YXlzIGludGVycnVwdGVkIGFuZCBpcyByZXRyaWVkLgogICAgQXNzZXJ0LVJwU2V0dGxlZCAkc25hcAogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdyZXBsaWNhJykgeyByZXR1cm4gfQogICAgU3RvcC1XaXRoICdyZXBsaWNhX2Nhbm5vdF91bmRvJyAnVGhlIHJlcGxpY2F0aW9uIGhhcyBiZWVuIHJldmVyc2VkLiBJdCBjYW5ub3QgYmUgdW5kb25lIGZyb20gaGVyZTogcnVuIGEgcGxhbm5lZCBmYWlsb3ZlciBmcm9tIHRoZSBvdGhlciBob3N0IHRvIGdvIGJhY2suJwp9CiMgQWZ0ZXIgYW4gdW5wbGFubmVkIGZhaWxvdmVyIHRoZSBvbGQgcHJpbWFyeSdzIGNvcHkgd2FzIHJlbW92ZWQsIHNvIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbiB3YWl0cyBmb3IgYSBmaXJzdCBjb3B5IChTOTogUmVhZHlGb3JJbml0aWFsUmVwbGljYXRpb24pOwojIGFmdGVyIGEgcGxhbm5lZCBvbmUgdGhlIG9sZCBwcmltYXJ5IGhhcyB0aGUgY29weSBhbmQgdGhlIHJlcGxpY2F0aW9uIHNpbXBseSBnb2VzIG9uLiBUaGUgc3RlcCBzdGFydHMgdGhlIGZpcnN0IGNvcHkgb25seSB3aGVuIEh5cGVyLVYgd2FpdHMgZm9yIGl0LgpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9yZXZlcnNlLXN0YXJ0X2luaXRpYWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCBAKCdpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywgJ3dhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9yZXZlcnNlLXN0YXJ0X2luaXRpYWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCBAKCdpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywgJ3dhaXRpbmdfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLCAncmVwbGljYXRpbmcnKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgIGlmICgkc25hcC5tb2RlIC1uZSAncHJpbWFyeScgLW9yICRzbmFwLnN0YXRlIC1uZSAncmVhZHlfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgW3N0cmluZ10kc25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgW3N0cmluZ10kc25hcC5zdGF0ZSArICciLCB3aGljaCBkb2VzIG5vdCBhbGxvdyB0aGlzLicpCiAgICB9CiAgICBIeXBlci1WXFN0YXJ0LVZNSW5pdGlhbFJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfcmV2ZXJzZS1zdGFydCgkRSwgJFN0ZXAsICRYKSB7CiAgICBpZiAoKEdldC1ScFZtUnVuIChHZXQtUnBWbUlkICRFKSkgLWVxICdydW5uaW5nJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX3JldmVyc2Utc3RhcnQoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgaWYgKChHZXQtUnBQYXJhbSAkRSAnc3RhcnRWbScpIC1uZSAkdHJ1ZSAtb3IgKEdldC1ScFZtUnVuICRpZCkgLW5lICdvZmYnKSB7IHJldHVybiBAeyBza2lwID0gJHRydWUgfSB9CiAgICBTdGFydC1ScFZtICRpZAogICAgcmV0dXJuIEB7IGpvYklkID0gJyc7IGRvbmUgPSAkZmFsc2UgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfcmV2ZXJzZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ2ZhaWxfb3ZlcicpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfcmV2ZXJzZS5mYWlsX292ZXInICdUaGUgcmVwbGljYSBpcyBiZWluZyBtYWRlIHRoZSB2aXJ0dWFsIG1hY2hpbmUuIFRoZSBwcmltYXJ5IGhhcyBub3QgYmVlbiBjaGFuZ2VkIGFuZCBpcyBzdGlsbCBwcmVwYXJlZC4gUmVzdW1lIGdvZXMgb247IFJvbGwgYmFjayBjYW5jZWxzIHRoZSBmYWlsb3Zlci4nKQogICAgfQogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ3JldmVyc2UnKSB7CiAgICAgICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX3JldmVyc2UucmV2ZXJzZScgJ1RoaXMgaG9zdCBob2xkcyB0aGUgdmlydHVhbCBtYWNoaW5lIG5vdy4gUmVzdW1lIHJldmVyc2VzIHRoZSByZXBsaWNhdGlvbjsgaXQgY2Fubm90IGJlIHJvbGxlZCBiYWNrLicpCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc3RhcnRfaW5pdGlhbCcpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfcmV2ZXJzZS5zdGFydF9pbml0aWFsJyAnVGhpcyBob3N0IGhvbGRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW5kIHRoZSByZXBsaWNhdGlvbiBpcyByZXZlcnNlZC4gUmVzdW1lIHN0YXJ0cyB0aGUgZmlyc3QgY29weSB0byB0aGUgb2xkIHByaW1hcnk7IGl0IGNhbm5vdCBiZSByb2xsZWQgYmFjay4nKQogICAgfQogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX3JldmVyc2Uuc3RhcnQnICdUaGUgZmFpbG92ZXIgYW5kIHRoZSByZXZlcnNhbCBhcmUgZG9uZS4gUmVzdW1lIHN0YXJ0cyB0aGUgdmlydHVhbCBtYWNoaW5lIGlmIGl0IGRpZCBub3Qgc3RhcnQuJykKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZDogdGhlIHJlcGxpY2EgcmFpc2VkIHdoaWxlIGl0cyBwcmltYXJ5IGlzIGRvd24gKEFEUi0wMTE1IHNlY3Rpb24gNi4yLCBXMy03YikuIFN0ZXBzIGZhaWxfb3ZlciAoU3RhcnQtVk1GYWlsb3ZlciwKIyB0byB0aGUgcmVjb3ZlcnkgcG9pbnQgY2hvc2VuIG9yIHRoZSBsYXRlc3QpIGFuZCBzdGFydCAod2hlbiBhc2tlZCkuIFRoZSBzZXJ2ZXIgbGV0IGl0IHN0YXJ0IG9ubHkgb24gaXRzIHRocmVlIGdhdGVzIGFuZCB0aGUgdHlwZWQgYWNrbm93bGVkZ2VtZW50OwojIGhlcmUgdGhlIHRhYmxlLCB0aGUgcmVwbGljYSdzIG93biBwcmltYXJ5IGFuZCBhIGxhdGUgcmVwbGljYXRpb24gYXJlIGNoZWNrZWQgYWdhaW4uIFJvbGwgYmFjayBpcyB3YXZlIDIncyB1bmRvIG9mIGEgZmFpbG92ZXI6IEh5cGVyLVYgdHVybnMgdGhlCiMgdmlydHVhbCBtYWNoaW5lIG9mZiBhbmQgZGlzY2FyZHMgd2hhdCBpdCB3cm90ZS4gQ29tcGxldGluZyBpdCBpcyBhIHNlcGFyYXRlIGFjdGlvbiAocmVwbGljYV9mYWlsb3Zlcl9jb21wbGV0ZSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl91bnBsYW5uZWQtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoQCgnZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywgJ2ZhaWxlZF9vdmVyJykgLWNvbnRhaW5zICRzbmFwLnN0YXRlKSB7IHJldHVybiAnZG9uZScgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAnZXJyb3InKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl91bnBsYW5uZWQtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl91bnBsYW5uZWQnICRzbmFwCiAgICByZXR1cm4gQHsgd29yayA9ICR0cnVlIH0KfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2sgb2YgdGhlIHJ1bm5lci4gSXQgbmV2ZXIgc3RhcnRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgYW5kIG5ldmVyIHJlbW92ZXMgdGhlIHJlcGxpY2F0aW9uLgpmdW5jdGlvbiBXb3JrLXJlcGxpY2FfZmFpbG92ZXJfdW5wbGFubmVkLWZhaWxfb3ZlcigkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKEAoJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicsICdmYWlsZWRfb3ZlcicpIC1jb250YWlucyAkc25hcC5zdGF0ZSkgeyByZXR1cm4gQHsgZmFpbGVkT3ZlciA9ICR0cnVlIH0gfQogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZmFpbG92ZXJfdW5wbGFubmVkJyAkc25hcAogICAgQXNzZXJ0LVJwUHJpbWFyeUlzICRzbmFwLnZtIChbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncHJpbWFyeVNlcnZlcicpKQogICAgIyBUaGUgcHJpbWFyeSB3YXMgZm91bmQgZG93bjsgYSByZXBsaWNhdGlvbiBhZnRlciB0aGlzIHN0ZXAgYmVnYW4gc2F5cyBpdCBpcyBub3QuCiAgICBBc3NlcnQtUnBOb0xhdGVSZXBsaWNhdGlvbiAkc25hcC52bSAkU3RlcAogICAgJHBvaW50ID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3JlY292ZXJ5UG9pbnRJZCcpCiAgICBpZiAoJHBvaW50IC1uZSAnJykgewogICAgICAgICRzID0gR2V0LVJwUmVjb3ZlcnlQb2ludCAkc25hcC52bSAkcG9pbnQKICAgICAgICBIeXBlci1WXFN0YXJ0LVZNRmFpbG92ZXIgLVZNUmVjb3ZlcnlTbmFwc2hvdCAkcyAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gZWxzZSB7CiAgICAgICAgSHlwZXItVlxTdGFydC1WTUZhaWxvdmVyIC1WTSAkc25hcC52bSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0KICAgIHJldHVybiBAeyBmYWlsZWRPdmVyID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZC1zdGFydCgkRSwgJFN0ZXAsICRYKSB7CiAgICBpZiAoKEdldC1ScFZtUnVuIChHZXQtUnBWbUlkICRFKSkgLWVxICdydW5uaW5nJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgICMgQSB2aXJ0dWFsIG1hY2hpbmUgdGhhdCBkb2VzIG5vdCBydW4gdGhyZWUgbWludXRlcyBhZnRlciBpdCB3YXMgc3RhcnRlZCAoYSBUUE0gdGhpcyBob3N0IGNhbm5vdCBvcGVuLCB0b28gbGl0dGxlIG1lbW9yeSkgaXMgbm90IHRyaWVkIGFnYWluOgogICAgIyB0aGUgb3BlcmF0aW9uIGlzIGludGVycnVwdGVkIGFuZCBhIHBlcnNvbiBkZWNpZGVzLgogICAgaWYgKChHZXQtUnBNaW51dGVzU2luY2UgKEdldC1Qcm9wICRTdGVwICdzdGFydGluZ0F0JykpIC1ndCAzKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl91bnBsYW5uZWQtc3RhcnQoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgaWYgKChHZXQtUnBQYXJhbSAkRSAnc3RhcnRWbScpIC1uZSAkdHJ1ZSAtb3IgKEdldC1ScFZtUnVuICRpZCkgLW5lICdvZmYnKSB7IHJldHVybiBAeyBza2lwID0gJHRydWUgfSB9CiAgICBTdGFydC1ScFZtICRpZAogICAgcmV0dXJuIEB7IGpvYklkID0gJyc7IGRvbmUgPSAkZmFsc2UgfQp9CmZ1bmN0aW9uIEdldC1TYWZlLXJlcGxpY2FfZmFpbG92ZXJfdW5wbGFubmVkKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc3RhcnQnKSB7CiAgICAgICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZC5mYWlsZWRfb3ZlcicgJ1RoZSByZXBsaWNhIGlzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgbm93LCBmcm9tIHRoZSByZWNvdmVyeSBwb2ludCB0aGF0IHdhcyBjaG9zZW4uIE5vdGhpbmcgaXMgZmluYWw6IFJvbGwgYmFjayByZXR1cm5zIHRoaXMgaG9zdCB0byBhIHdhaXRpbmcgcmVwbGljYSwgd2hpY2ggdHVybnMgdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgYW5kIGRpc2NhcmRzIHdoYXQgaXQgd3JvdGUgaGVyZS4gUmVzdW1lIHN0YXJ0cyBpdDsgY29tcGxldGUgdGhlIGZhaWxvdmVyIG9uY2UgeW91IGhhdmUgY2hlY2tlZCBpdC4nKQogICAgfQogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2ZhaWxvdmVyX3VucGxhbm5lZC5mYWlsX292ZXInICdUaGUgcmVwbGljYSBpcyBiZWluZyBtYWRlIHRoZSB2aXJ0dWFsIG1hY2hpbmUuIFRoZSBwcmltYXJ5IGlzIG5vdCBjaGFuZ2VkLiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIHJldHVybnMgdGhpcyBob3N0IHRvIGEgd2FpdGluZyByZXBsaWNhLicpCn0K'))
$HvStepsSha = 'af31423d840b27b31de6dfc1e18599e9af90d77449cf658c224b6ef60250e595'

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
