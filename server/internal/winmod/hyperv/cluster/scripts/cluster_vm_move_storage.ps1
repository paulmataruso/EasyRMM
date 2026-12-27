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
# Where a role is and in what state, or $null when the cluster does not list it: {owner, state}.
function Get-ClWhere([string]$fn_GroupId) {
    $fn_g = Get-ClRole $fn_GroupId
    if ($null -eq $fn_g) { return $null }
    return [pscustomobject]@{ owner = (Get-ClOwner $fn_g); state = (Get-ClState $fn_g) }
}
# Whether a Cluster-Aware Updating run is in progress: $true, $false, or $null when this node cannot say. No answer is never "no".
function Get-ClCauRunning([string]$fn_ClusterName) {
    try {
        $fn_run = Get-CauRun -ClusterName $fn_ClusterName -ErrorAction Stop
        if ($null -eq $fn_run -or [string]$fn_run -match 'RunNotInProgress|NotRunning') { return $false }
        if ($null -ne (Get-Prop $fn_run 'RunId')) { return $true }
    } catch { return $null }
    return $null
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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojIEEgQklUUyBqb2IgYnkgaXRzIElELCBhY3Jvc3MgZXZlcnkgdXNlciBhbmQgc2Vzc2lvbiAodGhlIHJ1bm5lciBpcyBTWVNURU0sIGFuZCBhIHJlc3VtZSBtYXkgY29tZSBmcm9tIGFub3RoZXIgc2Vzc2lvbikuIEdldC1CaXRzVHJhbnNmZXIgY2Fubm90IHRha2UgLUpvYklkCiMgd2l0aCAtQWxsVXNlcnMgb24gV2luZG93cyBQb3dlclNoZWxsIDUuMSAodGhlIHBhcmFtZXRlciBzZXQgY2Fubm90IGJlIHJlc29sdmVkKSwgc28gdGhlIGxpc3QgaXMgZmlsdGVyZWQ7IG5vdCBmb3VuZCBpcyAkbnVsbCwgbmV2ZXIgYW4gZXJyb3IuCmZ1bmN0aW9uIEdldC1CaXRzSm9iQnlJZCgkZm5fSWQpIHsKICAgICRmbl93YW50ID0gKFtzdHJpbmddJGZuX0lkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9oaXQgPSBAKEdldC1CaXRzVHJhbnNmZXIgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSm9iSWQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5faGl0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX2hpdFswXQp9CmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkZm5fb2ssICRmbl9kYXRhLCAkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgICRmbl9yID0gW29yZGVyZWRdQHsgb2sgPSAkZm5fb2s7IHZlcnNpb24gPSAkdmVyc2lvbjsgZGF0YSA9ICRmbl9kYXRhOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgtbm90ICRmbl9vaykgeyAkZm5fci5lcnJvciA9IFtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fY29kZTsgbWVzc2FnZSA9ICRmbl9tZXNzYWdlIH0gfQogICAgW0NvbnNvbGVdOjpPdXQuV3JpdGVMaW5lKCdFQVNZUk1NLVdJTk1PRC1SRVNVTFQtVjEgJyArIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3IgLUNvbXByZXNzIC1EZXB0aCA4KSkKfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICBXcml0ZS1SZXN1bHQgJGZhbHNlICRudWxsICRmbl9jb2RlICRmbl9tZXNzYWdlCiAgICBleGl0IDAKfQpmdW5jdGlvbiBUZXN0LVBhcmFtKCRmbl9uYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAkcC5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkKfQpmdW5jdGlvbiBHZXQtVGV4dCgkZm5fbywgJGZuX25hbWUpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX28gJGZuX25hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl92Cn0KZnVuY3Rpb24gR2V0LVV0Y1RleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl92KS5Ub1VuaXZlcnNhbFRpbWUoKS5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzc1onKQp9CiMgQW4gZW51bSdzIG5hbWUgYXMgc25ha2VfY2FzZSB0ZXh0ICgiUnVubmluZ0NyaXRpY2FsIiBpcyAicnVubmluZ19jcml0aWNhbCIpLiBTdGF0ZXMsIGhlYWx0aCBhbmQgc3RhdHVzZXMgYXJlIHJlYWQgYXMgZW51bXMgYW5kCiMgbmV2ZXIgYXMgdGhlIHdvcmRzIGEgY21kbGV0IHByaW50cywgd2hpY2ggYSBsYW5ndWFnZSBwYWNrIHRyYW5zbGF0ZXMgKEFEUi0wMDk5IHNlY3Rpb24gNS4xKS4KZnVuY3Rpb24gQ29udmVydFRvLUVudW1UZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtyZWdleF06OlJlcGxhY2UoJGZuX3YuVG9TdHJpbmcoKSwgJyg/PD1bYS16MC05XSkoPz1bQS1aXSknLCAnXycpKS5Ub0xvd2VySW52YXJpYW50KCkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tR3VpZFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KIyBBIE1BQyBhcyBhYTpiYjpjYzpkZDplZTpmZiwgb3IgJycgZm9yIGFuIHVuYXNzaWduZWQgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTWFjVGV4dCgkZm5fdikgewogICAgJGZuX3MgPSAoW3N0cmluZ10kZm5fdikuUmVwbGFjZSgnLScsICcnKS5SZXBsYWNlKCc6JywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9zLkxlbmd0aCAtbmUgMTIgLW9yICRmbl9zIC1lcSAnMDAwMDAwMDAwMDAwJykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICgkZm5fcyAtcmVwbGFjZSAnKC4uKSg/ISQpJywgJyQxOicpCn0KIyBDb21wYWN0IEpTT04gb2YgYSB2YWx1ZSBhcyB0ZXh0LCBhdCBtb3N0IDMsOTAwIGNoYXJhY3RlcnMsIGZvciBhIHJlc3VsdCdzIG9sZCBhbmQgbmV3IHZhbHVlcyAodGhlIGF1ZGl0IGNvcGllcyBvbmx5IHRleHQpLgpmdW5jdGlvbiBDb252ZXJ0VG8tQXVkaXRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fdCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdiAtQ29tcHJlc3MgLURlcHRoIDYKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDM5MDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzg5NykgKyAnLi4uJyB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyBBIENJTSBtZXRob2QncyByZXR1cm4gY29kZTogMCBpcyBkb25lLCA0MDk2IHN0YXJ0ZWQgYSBqb2IuIFRoZSBvdGhlcnMgYXJlIEh5cGVyLVYncyBvd24sIG1hcHBlZCBieSBudW1iZXIsIG5ldmVyIGJ5IHRleHQuCmZ1bmN0aW9uIFN0b3AtRm9yQ2ltQ29kZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMzI3NjggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZXBvcnRlZCB0aGF0IHRoZSBvcGVyYXRpb24gZmFpbGVkLicgfQogICAgICAgIDMyNzY5IHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgICAgICAzMjc3MCB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgSHlwZXItViB2ZXJzaW9uIGRvZXMgbm90IHN1cHBvcnQgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3MyB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlZnVzZWQgYSBwYXJhbWV0ZXIgb2YgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NCB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ1RoZSBvYmplY3QgaXMgaW4gdXNlIGJ5IGFub3RoZXIgSHlwZXItViBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzUgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQogICAgICAgIDMyNzc4IHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfbWVtb3J5JyAnVGhlIGhvc3QgZG9lcyBub3QgaGF2ZSBlbm91Z2ggbWVtb3J5IGZvciB0aGlzLicgfQogICAgICAgIDMyNzc5IHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdIeXBlci1WIGNvdWxkIG5vdCBmaW5kIHRoZSBmaWxlLicgfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdIeXBlci1WIHJldHVybmVkIGNvZGUgJyArIFtzdHJpbmddJGZuX0NvZGUgKyAnLicpCn0KIyBBIGNhdWdodCBlcnJvciwgbWFwcGVkIGJ5IHRoZSBleGNlcHRpb24ncyB0eXBlLCBpdHMgZXJyb3IgY2F0ZWdvcnkgKGFuIGVudW0pIGFuZCwgd2hlcmUgaXQgY2FycmllcyBvbmUsIEh5cGVyLVYncyBudW1lcmljCiMgY29kZS4gVGhlIG1lc3NhZ2UgaXMgY29waWVkIGFzIGRpc3BsYXkgdGV4dCBvbmx5IGFuZCBpcyBuZXZlciByZWFkIHRvIGRlY2lkZSBhbnl0aGluZy4KZnVuY3Rpb24gU3RvcC1Gb3JIeXBlclZFcnJvcigkZm5fZXJyKSB7CiAgICAkZm5fZXggPSAkZm5fZXJyLkV4Y2VwdGlvbgogICAgJGZuX3QgPSAkZm5fZXguR2V0VHlwZSgpLk5hbWUKICAgICRmbl9jYXQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyLkNhdGVnb3J5SW5mbykgeyAkZm5fY2F0ID0gJGZuX2Vyci5DYXRlZ29yeUluZm8uQ2F0ZWdvcnkuVG9TdHJpbmcoKSB9CiAgICBpZiAoJGZuX3QgLWVxICdVbmF1dGhvcml6ZWRBY2Nlc3NFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnUGVybWlzc2lvbkRlbmllZCcpIHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgIGlmICgkZm5fdCAtZXEgJ0ZpbGVOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl90IC1lcSAnRGlyZWN0b3J5Tm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnT2JqZWN0Tm90Rm91bmQnKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgaWYgKCRmbl9jYXQgLWVxICdSZXNvdXJjZUV4aXN0cycpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBbiBvYmplY3Qgd2l0aCB0aGF0IG5hbWUgYWxyZWFkeSBleGlzdHMuJyB9CiAgICAkZm5fY29kZSA9IEdldC1Qcm9wICRmbl9leCAnRXJyb3JDb2RlJwogICAgaWYgKCRudWxsIC1uZSAkZm5fY29kZSkgewogICAgICAgICRmbl9uID0gMAogICAgICAgIGlmIChbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fY29kZSwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ2UgMzI3NjggLWFuZCAkZm5fbiAtbGUgMzI3NzkpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9uIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjdGlvbiBmYWlsZWQ6ICcgKyAkZm5fdCArICc6ICcgKyAkZm5fZXguTWVzc2FnZSkKfQoKIyBUaGUgZmlyc3QgbGluZSBvZiBldmVyeSBIeXBlci1WIHNjcmlwdCBleGNlcHQgc3RhdHVzIGFuZCB0b29sc19pbnN0YWxsOiByZWZ1c2VzLCBpbiB0aGlzIG9yZGVyLCBhbiBPUyBvbGRlciB0aGFuIFNlcnZlciAyMDE2LAojIG1pc3NpbmcgUG93ZXJTaGVsbCB0b29scyBhbmQgYSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIHRoYXQgZG9lcyBub3QgcnVuLgpmdW5jdGlvbiBJbXBvcnQtSHlwZXJWIHsKICAgICRmbl9idWlsZCA9IFtpbnRdKEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbSkuQnVpbGROdW1iZXIKICAgIGlmICgkZm5fYnVpbGQgLWx0IDE0MzkzKSB7IFN0b3AtV2l0aCAnb3NfdW5zdXBwb3J0ZWQnICdIeXBlci1WIG1hbmFnZW1lbnQgbmVlZHMgV2luZG93cyBTZXJ2ZXIgMjAxNiBvciBsYXRlci4nIH0KICAgIGlmICgtbm90IChHZXQtTW9kdWxlIC1MaXN0QXZhaWxhYmxlIC1OYW1lIEh5cGVyLVYpKSB7CiAgICAgICAgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ1RoZSBIeXBlci1WIFBvd2VyU2hlbGwgdG9vbHMgYXJlIG5vdCBpbnN0YWxsZWQgb24gdGhpcyBjb21wdXRlci4nCiAgICB9CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgdm1tcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IFN0b3AtV2l0aCAnaHlwZXJ2X25vdF9ydW5uaW5nJyAnVGhlIEh5cGVyLVYgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSBpcyBub3QgcnVubmluZy4nIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgSHlwZXItViAtRXJyb3JBY3Rpb24gU3RvcAp9CgojIE9iamVjdHMgYXJlIGZvdW5kIGJ5IHRoZWlyIElELCBuZXZlciBieSBhIG5hbWUgYSBjbWRsZXQgY291bGQgcmVhZCBhcyBhIHdpbGRjYXJkOiB0aGUgSUQgaXMgcGFyc2VkIGFzIGEgR1VJRCwgdGhlIGNtZGxldCBnZXRzCiMgLUlkLCBhbmQgZXhhY3RseSBvbmUgb2JqZWN0IG11c3QgY29tZSBiYWNrLiBBIG5hbWUgaXMgb25seSBldmVyIGNvbXBhcmVkIHdpdGggLWNlcS4KZnVuY3Rpb24gQ29udmVydFRvLVRhcmdldEd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9nCn0KZnVuY3Rpb24gR2V0LVRhcmdldFZtKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTSAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJGZuX3ZtID0gJGZuX2ZvdW5kWzBdCiAgICBpZiAoJGZuX05hbWUgLW5lICcnIC1hbmQgLW5vdCAoW3N0cmluZ10kZm5fdm0uTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgU3RvcC1XaXRoICd2bV9yZW5hbWVkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBoYXMgYmVlbiByZW5hbWVkLiBSZWFkIHRoZSBsaXN0IGFnYWluLicKICAgIH0KICAgIHJldHVybiAkZm5fdm0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0U3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgc3dpdGNoIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldENoZWNrcG9pbnQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KIyBBbiBhZGFwdGVyIG9yIGFuIGludGVncmF0aW9uIHNlcnZpY2Ugb2Ygb25lIFZNOiBtYXRjaGVkIHdpdGggLWVxIG9uIGl0cyBJRCwgb3Igb24gdGhlIEdVSUQgYXQgdGhlIGVuZCBvZiBpdHMgSUQuCmZ1bmN0aW9uIEdldC1UYXJnZXRBZGFwdGVyKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0SW50ZWdyYXRpb24oJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KCiMgV2hhdCB0aGUgc2VydmVyIGFsc28gY2hlY2tzIG9uIGl0cyBsYXN0IHJlYWQgb2YgdGhlIGhvc3Q6IGEgY2hhbmdlIHRvIGEgY2x1c3RlcmVkIG9yIHNoaWVsZGVkIFZNIGlzIHJlZnVzZWQgaGVyZSB0b28uCiMgVGhlIGNoZWNrcG9pbnQgdGhlIG1hY2hpbmUgaXMgYXQgbm93ICgiTm93IjogdGhlIHBhcmVudCBvZiBpdHMgcmVhbGl6ZWQgc2V0dGluZ3MpLCBhcyBhIEdVSUQgdGV4dCwgb3IgJycgZm9yIG5vbmUuIE5ldmVyIHJlYWQgaXQgZnJvbQojIEdldC1WTSdzIFBhcmVudENoZWNrcG9pbnRJZDogdGhhdCBjYW4gc3RheSBhdCB0aGUgb2xkIHZhbHVlIGZvciBhIGxvbmcgdGltZSBhZnRlciBhIGNoZWNrcG9pbnQgd2FzIGFwcGxpZWQgKHNlZW4gMTUgc2Vjb25kcyBhbmQgbW9yZSwKIyB1bnRpbCBzb21ldGhpbmcgbGlzdHMgdGhlIGNoZWNrcG9pbnRzKSwgd2hlcmUgdGhlIHNldHRpbmdzIG9iamVjdCBzaG93cyB0aGUgbmV3IG9uZSBhdCBvbmNlLgpmdW5jdGlvbiBHZXQtVm1Ob3dDaGVja3BvaW50KCRmbl9WbSkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX2ZvdW5kID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5Db25maWd1cmF0aW9uSUQgLWVxICRmbl9pZCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSAtb3IgJG51bGwgLWVxICRmbl9mb3VuZFswXS5QYXJlbnQpIHsgcmV0dXJuICcnIH0KICAgICRmbl9wYXJlbnRSZWYgPSAkZm5fZm91bmRbMF0uUGFyZW50CiAgICAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZgogICAgaWYgKCRmbl9wYXJlbnRSZWYgLWlzIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5DaW1JbnN0YW5jZV0pIHsgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYuSW5zdGFuY2VJRCB9CiAgICAkZm5faWRNYXRjaCA9IFtyZWdleF06Ok1hdGNoKCRmbl9wYXJlbnRUZXh0LCAnTWljcm9zb2Z0OihbMC05QS1GYS1mXXs4fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXsxMn0pJykKICAgIGlmICgtbm90ICRmbl9pZE1hdGNoLlN1Y2Nlc3MpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9pZE1hdGNoLkdyb3Vwc1sxXS5WYWx1ZSkKfQpmdW5jdGlvbiBUZXN0LVZtU2hpZWxkZWQoJGZuX1ZtKSB7CiAgICB0cnkgeyByZXR1cm4gKChIeXBlci1WXEdldC1WTVNlY3VyaXR5IC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFN0b3ApLlNoaWVsZGVkIC1lcSAkdHJ1ZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbUNoYW5nZWFibGUoJGZuX1ZtKSB7CiAgICBpZiAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGNsdXN0ZXJlZC4gTWFuYWdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4nIH0KICAgIGlmIChUZXN0LVZtU2hpZWxkZWQgJGZuX1ZtKSB7IFN0b3AtV2l0aCAnc2hpZWxkZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBzaGllbGRlZDsgRWFzeVJNTSBkb2VzIG5vdCBjaGFuZ2UgaXQuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nW11dJGZuX0FsbG93ZWQpIHsKICAgIGlmICgkZm5fQWxsb3dlZCAtbm90Y29udGFpbnMgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpKSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtT2ZmKCRmbl9WbSkgewogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1R1cm4gdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgZmlyc3Q7IEh5cGVyLVYgZG9lcyBub3QgYWxsb3cgdGhpcyBjaGFuZ2Ugd2hpbGUgaXQgcnVucy4nIH0KfQojIFZNTVMgbWF5IGJlIG1lcmdpbmcsIGV4cG9ydGluZyBvciBzbmFwc2hvdHRpbmc6IGl0cyBzZWNvbmRhcnkgb3BlcmF0aW9uYWwgc3RhdHVzIChhbiBlbnVtKSBzYXlzIHNvLCBFYXN5Uk1NJ3Mgb3duIHJ1biB0YWJsZSBkb2VzIG5vdC4KZnVuY3Rpb24gVGVzdC1WbUJ1c3koJGZuX1ZtKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9WbS5TZWNvbmRhcnlPcGVyYXRpb25hbFN0YXR1cykpIHsKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ05vbmUnIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ09rJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFzc2VydC1WbU5vdEJ1c3koJGZuX1ZtKSB7CiAgICBpZiAoVGVzdC1WbUJ1c3kgJGZuX1ZtKSB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ0h5cGVyLVYgaXMgc3RpbGwgd29ya2luZyBvbiB0aGlzIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQp9CiMgQSBWTSB0aGF0IGNyZWF0aW9uIGxlZnQgaGFsZi1tYWRlIGNhcnJpZXMgdGhlIG1hcmtlciBpbiBpdHMgbm90ZXMgdW50aWwgdGhlIGxhc3Qgc3RlcC4KZnVuY3Rpb24gVGVzdC1WbUluY29tcGxldGUoJGZuX1ZtKSB7CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX1ZtLk5vdGVzKS5TdGFydHNXaXRoKCdFYXN5Uk1NOmNyZWF0aW5nOicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkKfQojIFdhaXRzIGF0IG1vc3QgdGhpcyBtYW55IHNlY29uZHMgKDYwIGF0IG1vc3QpIGZvciBhIHN0YXRlOyByZXR1cm5zIHRoZSBWTSBhcyBpdCBpcyB0aGVuLgpmdW5jdGlvbiBXYWl0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nXSRmbl9XYW50LCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICBpZiAoJGZuX1NlY29uZHMgLWd0IDYwKSB7ICRmbl9TZWNvbmRzID0gNjAgfQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fY3VyID0gJGZuX1ZtCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fY3VyID0gSHlwZXItVlxHZXQtVk0gLUlkICRmbl9WbS5JZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9jdXIuU3RhdGUpIC1lcSAkZm5fV2FudCAtb3IgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmbl9jdXIgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KCiMgQSBDSU0gbWV0aG9kIHRoYXQgc3RhcnRzIGEgVk1NUyBqb2I6IHRoZSByZXR1cm4gdmFsdWUgMCBpcyBkb25lIGFuZCA0MDk2IGlzIGEgam9iIHRoYXQgVGFza3MgZm9sbG93cy4gVGhlIHJlc3VsdCBpcwojIHtkb25lLCBqb2JJZH07IGFueSBvdGhlciB2YWx1ZSBpcyBhIHJlZnVzYWwuCmZ1bmN0aW9uIEdldC1Kb2JSZXN1bHQoJGZuX1Jlc3VsdCkgewogICAgJGZuX3J2ID0gW2ludF0kZm5fUmVzdWx0LlJldHVyblZhbHVlCiAgICBpZiAoJGZuX3J2IC1lcSAwKSB7IHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGpvYklkID0gJycgfSB9CiAgICBpZiAoJGZuX3J2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fcnYgfQogICAgJGZuX2lkID0gJycKICAgICRmbl9qb2IgPSBHZXQtUHJvcCAkZm5fUmVzdWx0ICdKb2InCiAgICBpZiAoJG51bGwgLW5lICRmbl9qb2IpIHsgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fam9iICdJbnN0YW5jZUlEJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkZmFsc2U7IGpvYklkID0gJGZuX2lkIH0KfQpmdW5jdGlvbiBTdGFydC1WbW1zSm9iKCRmbl9UYXJnZXQsIFtzdHJpbmddJGZuX01ldGhvZCwgJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3IgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkZm5fVGFyZ2V0IC1NZXRob2ROYW1lICRmbl9NZXRob2QgLUFyZ3VtZW50cyAkZm5fQXJndW1lbnRzIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gKEdldC1Kb2JSZXN1bHQgJGZuX3IpCn0KCiMgUGF0aHM6IGEgZml4ZWQgdm9sdW1lLCBub25lIG9mIHRoZSBzeXN0ZW0gZm9sZGVycywgbm8gOC4zIHNob3J0IG5hbWUgYW5kIG5vIHJlcGFyc2UgcG9pbnQsIHNvIHRoZSBwYXRoIG1lYW5zIHdoYXQgaXQgc2F5cy4KIyBQb3dlclNoZWxsIDUuMSBoYXMgbm8gZmluYWwtcGF0aCBjYWxsIHdpdGhvdXQgQWRkLVR5cGUsIHNvIGEgc2hvcnQgbmFtZSBvciBhIGxpbmsgaXMgcmVmdXNlZCwgbm90IHJlc29sdmVkLiBUaGUgdHdvIGRlZmF1bHQKIyBmb2xkZXJzIG9mIEh5cGVyLVYgdW5kZXIgUHJvZ3JhbURhdGEgYXJlIGFsbG93ZWQuCmZ1bmN0aW9uIEdldC1QYXRoUmVhc29uKFtzdHJpbmddJGZuX1BhdGgsIFtib29sXSRmbl9BbGxvd1N0YWdpbmcgPSAkZmFsc2UpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWx0IDMgLW9yICRmbl9QYXRoIC1ub3RtYXRjaCAnXltBLVphLXpdOlxcJykgeyByZXR1cm4gJ1RoZSBwYXRoIG11c3Qgc3RhcnQgd2l0aCBhIGRyaXZlIGxldHRlciwgYXMgQzpcLicgfQogICAgaWYgKCRmbl9QYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJGZuX1BhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAnVGhlIHBhdGggaXMgbm90IHZhbGlkLicgfQogICAgJGZuX2RpID0gJG51bGwKICAgIHRyeSB7ICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDEpKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgZHJpdmUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKCRmbl9kaS5Ecml2ZVR5cGUuVG9TdHJpbmcoKSAtbmUgJ0ZpeGVkJykgeyByZXR1cm4gJ09ubHkgYSBmaXhlZCBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIHVzZWQuJyB9CiAgICAkZm5fc2VnbWVudHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3NlZ21lbnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICAjIEEgZm9sZGVyIHRoYXQgaG9sZHMgYSB3cml0ZSBpbiBwcm9ncmVzcyBpcyBuZXZlciBhIHBsYWNlIHRvIHJlYWQgZnJvbSBvciBidWlsZCBvbiAoQURSLTAwOTkgc2VjdGlvbiAxYi41KS4KICAgICAgICBpZiAoLW5vdCAkZm5fQWxsb3dTdGFnaW5nIC1hbmQgJGZuX3NlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgJGZuX2RhdGEgPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdDb21tb25BcHBsaWNhdGlvbkRhdGEnKQogICAgJGZuX293biA9IEAoKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcSHlwZXItVicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xWaXJ0dWFsIEhhcmQgRGlza3MnKSkKICAgICRmbl9pbk93biA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX28gaW4gJGZuX293bikgeyBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9vLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fbyArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpIHsgJGZuX2luT3duID0gJHRydWUgfSB9CiAgICBpZiAoLW5vdCAkZm5faW5Pd24pIHsKICAgICAgICAkZm5fYmxvY2tlZCA9IEAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnV2luZG93cycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzWDg2JyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdCcpKQogICAgICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBiZWxvbmdzIHRvIFdpbmRvd3Mgb3IgdG8gYSBwcm9ncmFtIGFuZCBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gQXNzZXJ0LUhvc3RQYXRoKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aAogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0KfQoKIyBGcmVlIHNwYWNlIGFmdGVyIGEgd3JpdGUgbXVzdCBzdGF5IGF0IG9yIGFib3ZlIHRoZSBsYXJnZXIgb2YgMTAgcGVyY2VudCBvZiB0aGUgdm9sdW1lIGFuZCAyMCBHaUI6IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IFZNIG9uIGEKIyBmdWxsIHZvbHVtZS4gJGZuX0J5dGVzIGlzIHdoYXQgdGhlIGNoYW5nZSB3aWxsIHdyaXRlLgojIFRoZSBzaXplIGFuZCBmcmVlIHNwYWNlIG9mIHRoZSB2b2x1bWUgb2YgYSBwYXRoIChhIHNlYW06IHRoZSBoYXJuZXNzIHJlcGxhY2VzIGl0IHdpdGggYSBmaXhlZCB2b2x1bWUgc28gdGhlIHJlc2VydmUgaXMgYWx3YXlzIGNoZWNrZWQpLgpmdW5jdGlvbiBHZXQtVm9sdW1lU3BhY2UoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHRvdGFsID0gW2xvbmddJGZuX2RpLlRvdGFsU2l6ZTsgZnJlZSA9IFtsb25nXSRmbl9kaS5BdmFpbGFibGVGcmVlU3BhY2UgfQp9CiMgV2hhdCB0aGUgb3RoZXIgb3BlbiBvcGVyYXRpb25zIGhhdmUgcmVzZXJ2ZWQgb24gdGhlIHZvbHVtZSBvZiBhIHBhdGg6IHRoZSBzZXJ2ZXIgc2VuZHMgX3Jlc2VydmVkIGFzIHsiPGxvd2VyLWNhc2UgZHJpdmUgbGV0dGVyPiI6IGJ5dGVzfQojIChjb250cmFjdCBzZWN0aW9uIDQpOyB0aGUgYm9keSBwYXNzZXMgaXQgaW4gYXMgJGZuX1Jlc2VydmVkIChHZXQtUHJvcCAkcCAnX3Jlc2VydmVkJyksIGJlY2F1c2UgYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwIGl0c2VsZiAodGhlIEFTVCBjaGVjawojIGZvbGxvd3MgYSB2YWx1ZSBtYWRlIGZyb20gJHAgYnkgdmFyaWFibGUgbmFtZSB0aHJvdWdoIHRoZSB3aG9sZSBzY3JpcHQpLiBBICRudWxsLCBhIG1pc3Npbmcga2V5IG9yIGEgdmFsdWUgdGhhdCBpcyBubyBudW1iZXIgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LVJlc2VydmVkQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1Jlc2VydmVkKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpIC1vciAkbnVsbCAtZXEgJGZuX1Jlc2VydmVkKSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl92ID0gR2V0LVByb3AgJGZuX1Jlc2VydmVkICRmbl9QYXRoLlN1YnN0cmluZygwLCAxKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX24gPSBbbG9uZ10wCiAgICBpZiAoLW5vdCBbbG9uZ106OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KSwgW3JlZl0kZm5fbikgLW9yICRmbl9uIC1sdCAwKSB7IHJldHVybiBbbG9uZ10wIH0KICAgIHJldHVybiAkZm5fbgp9CmZ1bmN0aW9uIEdldC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl92b2wgPSBHZXQtVm9sdW1lU3BhY2UgJGZuX1BhdGgKICAgICRmbl9yZXNlcnZlID0gW2xvbmddW21hdGhdOjpNYXgoW2RvdWJsZV0oJGZuX3ZvbC50b3RhbCAvIDEwKSwgW2RvdWJsZV0oMjBHQikpCiAgICAkZm5fb3RoZXIgPSBHZXQtUmVzZXJ2ZWRCeXRlcyAkZm5fUGF0aCAkZm5fUmVzZXJ2ZWQKICAgICRmbl9hZnRlciA9IFtsb25nXSRmbl92b2wuZnJlZSAtICRmbl9vdGhlciAtICRmbl9CeXRlcwogICAgcmV0dXJuIFtvcmRlcmVkXUB7IG9rID0gKCRmbl9hZnRlciAtZ2UgJGZuX3Jlc2VydmUpOyBmcmVlQnl0ZXMgPSBbbG9uZ10kZm5fdm9sLmZyZWU7IHJlc2VydmVCeXRlcyA9ICRmbl9yZXNlcnZlOyByZXNlcnZlZEJ5dGVzID0gJGZuX290aGVyOyBhZnRlckJ5dGVzID0gJGZuX2FmdGVyIH0KfQpmdW5jdGlvbiBBc3NlcnQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fcyA9IEdldC1TcGFjZVJlc2VydmUgJGZuX1BhdGggJGZuX0J5dGVzICRmbl9SZXNlcnZlZAogICAgaWYgKC1ub3QgJGZuX3Mub2spIHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfc3BhY2UnICdUaGVyZSBpcyBub3QgZW5vdWdoIGZyZWUgc3BhY2Ugb24gdGhhdCBkaXNrOyBIeXBlci1WIHBhdXNlcyBldmVyeSB2aXJ0dWFsIG1hY2hpbmUgb24gYSBmdWxsIGRpc2suJyB9Cn0KCiMgRXZlcnkgZmlsZSBhbnkgVk0gb3IgY2hlY2twb2ludCB1c2VzLCBmb3VuZCBvbmNlOiBlYWNoIGhhcmQgZGlzayBhbmQgdGhlIHBhcmVudHMgdXAgaXRzIGNoYWluLCBlYWNoIERWRCwgYW5kIHRoZSBwYXJlbnRzCiMgdGhhdCB1bmF0dGFjaGVkIGRpZmZlcmVuY2luZyBkaXNrcyBpbiB0aGUgdXN1YWwgZm9sZGVycyBuYW1lLiBFYWNoIGZpbGUgbGlzdHMgd2hvIHVzZXMgaXQgKHtraW5kLCBpZCwgbmFtZX06IHZtLCBjaGVja3BvaW50LAojIGR2ZCwgcGFyZW50IG9mIGFuIG93bmVyLCBjaGlsZCBkaXNrKS4gQSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlcnMgaXQgc2NhbnMsIHdob3NlIGNoaWxkIGlzIG5vdCBhdHRhY2hlZCBhbnl3aGVyZSwgaXMgbm90CiMgZm91bmQsIGFuZCB0aGUgZGlhbG9ncyBzYXkgc28uCmZ1bmN0aW9uIEFkZC1EaXNrVXNlKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fVXNlLkZpbGVzWyRmbl9rZXldID0gQCgpIH0KICAgICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gKz0gW3BzY3VzdG9tb2JqZWN0XUB7IGtpbmQgPSAkZm5fS2luZDsgaWQgPSAkZm5fT3duZXJJZDsgbmFtZSA9ICRmbl9Pd25lck5hbWUgfQp9CmZ1bmN0aW9uIEdldC1WaGRJbmZvKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fVXNlLlZoZC5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gJGZuX1VzZS5WaGRbJGZuX2tleV0gfQogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBIeXBlci1WXEdldC1WSEQgLVBhdGggJGZuX1BhdGggLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX1VzZS5WaGRbJGZuX2tleV0gPSAkZm5faW5mbwogICAgcmV0dXJuICRmbl9pbmZvCn0KZnVuY3Rpb24gQWRkLURpc2tDaGFpbigkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgICRmbl9jdXIgPSAkZm5fUGF0aAogICAgJGZuX2tpbmQgPSAkZm5fS2luZAogICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCA2NCAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX2N1cik7ICRmbl9pKyspIHsKICAgICAgICBBZGQtRGlza1VzZSAkZm5fVXNlICRmbl9jdXIgJGZuX2tpbmQgJGZuX093bmVySWQgJGZuX093bmVyTmFtZQogICAgICAgICRmbl9raW5kID0gJ3BhcmVudCcKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2N1cgogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2luZm8pIHsgYnJlYWsgfQogICAgICAgICRmbl9jdXIgPSBbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgKICAgIH0KfQpmdW5jdGlvbiBBZGQtRGlza0ZvbGRlcigkZm5fVXNlLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICAkZm5fZmlsZXMgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5FeHRlbnNpb24gLW1hdGNoICdeXC4odmhkfHZoZHh8YXZoZHxhdmhkeCkkJyB9KQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7CiAgICAgICAgaWYgKCRmbl9Vc2UuU2Nhbm5lZCAtZ2UgMjAwMCkgeyAkZm5fVXNlLlRydW5jYXRlZCA9ICR0cnVlOyByZXR1cm4gfQogICAgICAgICRmbl9Vc2UuU2Nhbm5lZCsrCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faW5mbyAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSkgewogICAgICAgICAgICBBZGQtRGlza0NoYWluICRmbl9Vc2UgKFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkgJ2NoaWxkJyAnJyAkZm5fZi5GdWxsTmFtZQogICAgICAgIH0KICAgIH0KfQpmdW5jdGlvbiBHZXQtRGlza1VzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl91c2UgPSBAeyBGaWxlcyA9IEB7fTsgVmhkID0gQHt9OyBUcnVuY2F0ZWQgPSAkZmFsc2U7IFNjYW5uZWQgPSAwIH0KICAgICRmbl9zY2FuID0gQHt9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICd2bScgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnY2hlY2twb2ludCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl92bS5QYXRoLCBbc3RyaW5nXSRmbl92bS5TbmFwc2hvdEZpbGVMb2NhdGlvbikpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIH0KICAgICRmbl9oID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX2guVmlydHVhbEhhcmREaXNrUGF0aCwgW3N0cmluZ10kZm5faC5WaXJ0dWFsTWFjaGluZVBhdGgpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9Gb2xkZXJzKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bKFtzdHJpbmddJGZuX2YpLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSBbc3RyaW5nXSRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX3NjYW4uVmFsdWVzKSB7IEFkZC1EaXNrRm9sZGVyICRmbl91c2UgJGZuX2YgfQogICAgcmV0dXJuICRmbl91c2UKfQojIFdobyB1c2VzIGEgZmlsZSwgYXMgYW4gYXJyYXkgKGVtcHR5IHdoZW4gbm8gVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiByZWFjaGVzIGl0KS4KZnVuY3Rpb24gR2V0LURpc2tVc2VycygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiBAKCkgfQogICAgcmV0dXJuIEAoJGZuX1VzZS5GaWxlc1skZm5fa2V5XSkKfQoKIyBBIHBhZ2Ugb2Ygcm93czogc29ydGVkIGJ5IG5hbWUgKGlnbm9yaW5nIGNhc2UpIGFuZCB0aGVuIElELCBhZnRlciB0aGUgY3Vyc29yICI8aWQ+fDxuYW1lPiIgb2YgdGhlIGxhc3Qgcm93IG9mIHRoZSBwcmV2aW91cwojIHBhZ2UsIGF0IG1vc3QgJGZuX1NpemUgcm93cywgYW5kIGN1dCBzbyB0aGF0IHRoZSBKU09OIHN0YXlzIHVuZGVyICRmbl9NYXhCeXRlcy4gUmV0dXJucyB7aXRlbXMsIG5leHQsIHRvdGFsfS4KZnVuY3Rpb24gR2V0LVJvd1RleHQoJGZuX1JvdywgW3N0cmluZ10kZm5fS2V5KSB7CiAgICBpZiAoJGZuX1JvdyAtaXMgW1N5c3RlbS5Db2xsZWN0aW9ucy5JRGljdGlvbmFyeV0pIHsKICAgICAgICBpZiAoJGZuX1Jvdy5Db250YWlucygkZm5fS2V5KSkgeyByZXR1cm4gW3N0cmluZ10kZm5fUm93WyRmbl9LZXldIH0KICAgICAgICByZXR1cm4gJycKICAgIH0KICAgIHJldHVybiBHZXQtVGV4dCAkZm5fUm93ICRmbl9LZXkKfQpmdW5jdGlvbiBHZXQtUm93S2V5KFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0lkKSB7IHJldHVybiAoJGZuX05hbWUuVG9Mb3dlckludmFyaWFudCgpICsgW3N0cmluZ11bY2hhcl0xICsgJGZuX0lkKSB9CmZ1bmN0aW9uIEdldC1Tb3J0ZWRSb3dzKCRmbl9Sb3dzKSB7CiAgICAkZm5fcm93cyA9IEAoJGZuX1Jvd3MpCiAgICBpZiAoJGZuX3Jvd3MuQ291bnQgLWx0IDIpIHsgcmV0dXJuICRmbl9yb3dzIH0KICAgICRmbl9rZXlzID0gW3N0cmluZ1tdXUAoJGZuX3Jvd3MgfCBGb3JFYWNoLU9iamVjdCB7IEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRfICduYW1lJykgKEdldC1Sb3dUZXh0ICRfICdpZCcpIH0pCiAgICAkZm5faXRlbXMgPSBbb2JqZWN0W11dJGZuX3Jvd3MKICAgIFtBcnJheV06OlNvcnQoJGZuX2tleXMsICRmbl9pdGVtcywgW1N0cmluZ0NvbXBhcmVyXTo6T3JkaW5hbCkKICAgIHJldHVybiAkZm5faXRlbXMKfQpmdW5jdGlvbiBMaW1pdC1QYWdlKCRmbl9Sb3dzLCBbc3RyaW5nXSRmbl9BZnRlciwgW2ludF0kZm5fU2l6ZSwgW2ludF0kZm5fTWF4Qnl0ZXMpIHsKICAgICRmbl9yb3dzID0gQChHZXQtU29ydGVkUm93cyAkZm5fUm93cykKICAgICRmbl90b3RhbCA9ICRmbl9yb3dzLkNvdW50CiAgICAkZm5fc3RhcnQgPSAwCiAgICBpZiAoJGZuX0FmdGVyLkxlbmd0aCAtZ2UgMzcgLWFuZCAkZm5fQWZ0ZXJbMzZdIC1lcSAnfCcpIHsKICAgICAgICAkZm5fY3Vyc29yID0gR2V0LVJvd0tleSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDM3KSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDAsIDM2KS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAkZm5fc3RhcnQgPSAkZm5fdG90YWwKICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90b3RhbDsgJGZuX2krKykgewogICAgICAgICAgICBpZiAoW3N0cmluZ106OkNvbXBhcmVPcmRpbmFsKChHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ25hbWUnKSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICdpZCcpKSwgJGZuX2N1cnNvcikgLWd0IDApIHsgJGZuX3N0YXJ0ID0gJGZuX2k7IGJyZWFrIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fdGFrZSA9IFttYXRoXTo6TWluKCRmbl9TaXplLCAkZm5fdG90YWwgLSAkZm5fc3RhcnQpCiAgICBpZiAoJGZuX3Rha2UgLWx0IDApIHsgJGZuX3Rha2UgPSAwIH0KICAgICRmbl9wYWdlID0gQCgpCiAgICBpZiAoJGZuX3Rha2UgLWd0IDApIHsgJGZuX3BhZ2UgPSBAKCRmbl9yb3dzWyRmbl9zdGFydC4uKCRmbl9zdGFydCArICRmbl90YWtlIC0gMSldKSB9CiAgICB3aGlsZSAoJGZuX3BhZ2UuQ291bnQgLWd0IDEgLWFuZCAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9wYWdlIC1Db21wcmVzcyAtRGVwdGggNikuTGVuZ3RoIC1ndCAkZm5fTWF4Qnl0ZXMpIHsKICAgICAgICAkZm5fcGFnZSA9IEAoJGZuX3BhZ2VbMC4uKFtpbnRdW21hdGhdOjpGbG9vcigkZm5fcGFnZS5Db3VudCAqIDMgLyA0KSAtIDEpXSkKICAgIH0KICAgICRmbl9uZXh0ID0gJG51bGwKICAgIGlmICgkZm5fc3RhcnQgKyAkZm5fcGFnZS5Db3VudCAtbHQgJGZuX3RvdGFsKSB7CiAgICAgICAgJGZuX2xhc3QgPSAkZm5fcGFnZVskZm5fcGFnZS5Db3VudCAtIDFdCiAgICAgICAgJGZuX25leHQgPSAoW3N0cmluZ10kZm5fbGFzdC5pZCkgKyAnfCcgKyAoW3N0cmluZ10kZm5fbGFzdC5uYW1lKQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGl0ZW1zID0gJGZuX3BhZ2U7IG5leHQgPSAkZm5fbmV4dDsgdG90YWwgPSAkZm5fdG90YWwgfQp9CgojIE9uZSByZWFkIG9mIHRoZSB3aG9sZSBob3N0IGZvciB0aGUgbGlzdHM6IG9uZSBHZXQtVk0sIG9uZSBxdWVyeSBmb3IgdGhlIEJJT1Mgc2VyaWFscyBvZiB0aGUgcmVhbGl6ZWQgc2V0dGluZ3MgYW5kIG9uZQojIEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwgZm9yIHRoZSBNQUNzLiBObyBwZXItVk0gY2FsbCBhbmQgbm8gSVAgYWRkcmVzc2VzICh0aG9zZSBhcmUgaW4gdm1fZ2V0KS4KZnVuY3Rpb24gR2V0LVZtSW5kZXggewogICAgJGZuX3ZtcyA9IEAoSHlwZXItVlxHZXQtVk0pCiAgICAkZm5faWRzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIpKSB7CiAgICAgICAgJGZuX2lkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLlZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyKV0gPSBbcHNjdXN0b21vYmplY3RdQHsgc2VyaWFsID0gW3N0cmluZ10kZm5fcy5CSU9TU2VyaWFsTnVtYmVyOyBndWlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLkJJT1NHVUlEIH0KICAgIH0KICAgICRmbl9tYWNzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCkpIHsKICAgICAgICBpZiAoJGZuX2EuSXNNYW5hZ2VtZW50T3MgLWVxICR0cnVlIC1vciAkbnVsbCAtZXEgJGZuX2EuVk1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2sgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2EuVk1JZAogICAgICAgICRmbl9tID0gQ29udmVydFRvLU1hY1RleHQgJGZuX2EuTWFjQWRkcmVzcwogICAgICAgIGlmICgkZm5fbSAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90ICRmbl9tYWNzLkNvbnRhaW5zS2V5KCRmbl9rKSkgeyAkZm5fbWFjc1skZm5fa10gPSBAKCkgfQogICAgICAgICRmbl9tYWNzWyRmbl9rXSArPSAkZm5fbQogICAgfQogICAgcmV0dXJuIEB7IFZtcyA9ICRmbl92bXM7IElkcyA9ICRmbl9pZHM7IE1hY3MgPSAkZm5fbWFjcyB9Cn0KZnVuY3Rpb24gQ29udmVydFRvLVZtUm93KCRmbl9WbSwgJGZuX0luZGV4KSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fc2VyaWFsID0gJycKICAgIGlmICgkZm5fSW5kZXguSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX3NlcmlhbCA9ICRmbl9JbmRleC5JZHNbJGZuX2lkXS5zZXJpYWwgfQogICAgJGZuX20gPSBAKCkKICAgIGlmICgkZm5fSW5kZXguTWFjcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9tID0gQCgkZm5fSW5kZXguTWFjc1skZm5faWRdKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9ICRmbl9pZAogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lCiAgICAgICAgc3RhdGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlCiAgICAgICAgZ2VuZXJhdGlvbiA9IFtpbnRdJGZuX1ZtLkdlbmVyYXRpb24KICAgICAgICB2ZXJzaW9uID0gW3N0cmluZ10kZm5fVm0uVmVyc2lvbgogICAgICAgIGNwdUNvdW50ID0gW2ludF0kZm5fVm0uUHJvY2Vzc29yQ291bnQKICAgICAgICBjcHVVc2FnZSA9IFtpbnRdJGZuX1ZtLkNQVVVzYWdlCiAgICAgICAgbWVtb3J5QXNzaWduZWQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5QXNzaWduZWQKICAgICAgICBtZW1vcnlEZW1hbmQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5RGVtYW5kCiAgICAgICAgbWVtb3J5U3RhcnR1cCA9IFtsb25nXSRmbl9WbS5NZW1vcnlTdGFydHVwCiAgICAgICAgZHluYW1pY01lbW9yeSA9ICgkZm5fVm0uRHluYW1pY01lbW9yeUVuYWJsZWQgLWVxICR0cnVlKQogICAgICAgIHVwdGltZVNlY29uZHMgPSBbbG9uZ10oW3RpbWVzcGFuXSRmbl9WbS5VcHRpbWUpLlRvdGFsU2Vjb25kcwogICAgICAgIGhlYXJ0YmVhdCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uSGVhcnRiZWF0CiAgICAgICAgcmVwbGljYXRpb25IZWFsdGggPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlJlcGxpY2F0aW9uSGVhbHRoCiAgICAgICAgY2x1c3RlcmVkID0gKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpCiAgICAgICAgaW5jb21wbGV0ZSA9IChUZXN0LVZtSW5jb21wbGV0ZSAkZm5fVm0pCiAgICAgICAgYnVzeSA9IChUZXN0LVZtQnVzeSAkZm5fVm0pCiAgICAgICAgYmlvc1NlcmlhbCA9ICRmbl9zZXJpYWwKICAgICAgICBtYWNzID0gJGZuX20KICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgRmFpbHVyZSBzYWZldHkgKEFEUi0wMDk5IHNlY3Rpb24gMWIsIGRvY3Mvbm90ZXMvaHlwZXJ2LXNhZmV0eS1jb250cmFjdC5tZCk6IHRoZSBqb3VybmFsLCB0aGUgaG9zdCBob2xkLCB0aGUgam9iIHJlYWRlcnMsCiMgdGhlIGZpbGVzIHRoYXQgbXVzdCBub3QgYmUgZGVsZXRlZCwgYW5kIHRoZSBydW5uZXIncyBmaWxlcyBhbmQgdGFzay4gVGhlIGpvdXJuYWwgYW5kIHRoZSBob2xkcyBhcmUgaW4gdGhlIHJlZ2lzdHJ5IHVuZGVyCiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxIeXBlclYsIGFuZCBldmVyeSB3cml0ZXIgdGFrZXMgdGhlIG1hY2hpbmUtd2lkZSBqb3VybmFsIG11dGV4LiBDYWxsIHRoZXNlIGZ1bmN0aW9ucyB3aXRoIHBvc2l0aW9uYWwKIyBhcmd1bWVudHMgb25seTogZ2VuLnNoIHJlbmFtZXMgdGhlIHZhcmlhYmxlcyBvZiB0aGlzIGZpbGUsIHBhcmFtZXRlciBuYW1lcyBpbmNsdWRlZC4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgojIC0tLS0gdGhlIHJlZ2lzdHJ5IGFuZCB0aGUgbXV0ZXg6IGhvc3RydW4ncyBoZWxwZXJzICh3aW5tb2QvaG9zdHJ1bi9zcmMvbGliLnR4dCkgd2l0aCB0aGlzIG1vZHVsZSdzIHJvb3QsIHVuZGVyIHRvZGF5J3MgbmFtZXMgLS0tLQpmdW5jdGlvbiBHZXQtT3BSZWdpc3RyeUJhc2UgeyByZXR1cm4gKEdldC1Ib3N0UnVuQmFzZSkgfQpmdW5jdGlvbiBJbml0aWFsaXplLU9wUmVnaXN0cnkgeyBJbml0aWFsaXplLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyBAKCdPcHMnLCAnVG9tYnN0b25lcycsICdIb2xkJykgfQpmdW5jdGlvbiBPcGVuLU9wS2V5KFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7IHJldHVybiAoT3Blbi1Ib3N0UnVuS2V5ICdIeXBlclYnICRmbl9TdWIgJGZuX1dyaXRlKSB9CmZ1bmN0aW9uIFRlc3QtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoVGVzdC1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gTmV3LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBOZXctSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gUmVtb3ZlLU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBSZW1vdmUtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gR2V0LU9wU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIEdldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQpmdW5jdGlvbiBTZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lICRmbl9UZXh0IH0KZnVuY3Rpb24gUmVhZC1PcEpzb24oW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CiMgRXZlcnkgam91cm5hbCwgdG9tYnN0b25lIGFuZCBob2xkIHdyaXRlciBob2xkcyB0aGlzIG11dGV4IHdoaWxlIGl0IHJlYWRzIGFuZCB3cml0ZXMuIFJldHVybnMgdGhlIG11dGV4OyBVbmxvY2stT3BKb3VybmFsIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stT3BKb3VybmFsIHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ0h5cGVyVicpIH0KZnVuY3Rpb24gVW5sb2NrLU9wSm91cm5hbCgkZm5fTXgpIHsgVW5sb2NrLUhvc3RSdW4gJGZuX014IH0KCiMgLS0tLSB0aGUgaG9zdCBob2xkIChjb250cmFjdCBzZWN0aW9uIDMpOiB3cml0dGVuIGJlZm9yZSB0aGUgam91cm5hbCBlbnRyeSwgcmVhZCBieSB0aGUgaG9zdCdzIG93biBjbG9jayAtLS0tCmZ1bmN0aW9uIE5ldy1Ib3N0SG9sZE9iamVjdChbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WbSwgJGZuX0xpbWl0cykgewogICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgc3RhcnRlZEF0ID0gJGZuX25vdwogICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX25vdwogICAgICAgIHN0YWxsZWRMaW1pdFNlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ3N0YWxsZWRMaW1pdFNlY29uZHMnKSAyODgwMCkKICAgICAgICBjZWlsaW5nU2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnY2VpbGluZ1NlY29uZHMnKSA2MDQ4MDApCiAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgdm0gPSAkZm5fVm0KICAgIH0KfQpmdW5jdGlvbiBXcml0ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkLCAkZm5fSG9sZCkgewogICAgTmV3LU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpCiAgICBTZXQtT3BWYWx1ZSAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fSG9sZCAtQ29tcHJlc3MpCn0KZnVuY3Rpb24gUmVtb3ZlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQpIHsgUmVtb3ZlLU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpIH0KIyBMaXZlIHdoZW4gYm90aCBhcmUgdHJ1ZSBieSB0aGUgaG9zdCdzIGNsb2NrOiB1bmRlciB0aGUgY2VpbGluZyBzaW5jZSBpdCBzdGFydGVkLCBhbmQgbm90IHN0YWxsZWQuIEEgY2xvY2sgdGhhdCB3ZW50IGJhY2sgaXMgbGl2ZS4KIyBBIHZhbHVlIHRoYXQgY2Fubm90IGJlIHJlYWQgaXMgbGl2ZSB0b286IG5vdCBob2xkaW5nIGlzIHRoZSBvbmUgbWlzdGFrZSB0aGF0IG1hdHRlcnMuCmZ1bmN0aW9uIFRlc3QtSG9sZExpdmUoJGZuX0hvbGQsIFtkYXRldGltZV0kZm5fTm93KSB7CiAgICB0cnkgewogICAgICAgICRmbl9zdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQuc3RhcnRlZEF0CiAgICAgICAgJGZuX2xhc3QgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQgLW9yICRudWxsIC1lcSAkZm5fbGFzdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgICRmbl9hZ2UgPSAoJGZuX05vdyAtICRmbl9zdGFydGVkKS5Ub3RhbFNlY29uZHMKICAgICAgICAkZm5faWRsZSA9ICgkZm5fTm93IC0gJGZuX2xhc3QpLlRvdGFsU2Vjb25kcwogICAgICAgIHJldHVybiAoJGZuX2FnZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5jZWlsaW5nU2Vjb25kcyAtYW5kICRmbl9pZGxlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLnN0YWxsZWRMaW1pdFNlY29uZHMpCiAgICB9IGNhdGNoIHsgcmV0dXJuICR0cnVlIH0KfQojIEV2ZXJ5IGhvbGQgb24gdGhpcyBjb21wdXRlcjoge29wSWQsIGhvbGQsIGxpdmUsIGhhc0VudHJ5fS4KZnVuY3Rpb24gR2V0LUhvc3RIb2xkcyB7CiAgICAkZm5fcm93cyA9IEAoKQogICAgJGZuX25vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICRmbl9ob2xkID0gJG51bGwKICAgICAgICAkZm5fbGl2ZSA9ICR0cnVlCiAgICAgICAgdHJ5IHsgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9pZCkgJ2hvbGQnIH0gY2F0Y2ggeyAkZm5faG9sZCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9ob2xkKSB7ICRmbl9saXZlID0gVGVzdC1Ib2xkTGl2ZSAkZm5faG9sZCAkZm5fbm93IH0KICAgICAgICAkZm5fcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb3BJZCA9ICRmbl9pZDsgaG9sZCA9ICRmbl9ob2xkOyBsaXZlID0gJGZuX2xpdmU7IGhhc0VudHJ5ID0gKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9pZCkpIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9yb3dzKQp9CmZ1bmN0aW9uIFRlc3QtSG9zdEhvbGQgewogICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtSG9zdEhvbGRzKSkgeyBpZiAoJGZuX2gubGl2ZSkgeyByZXR1cm4gJHRydWUgfSB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBhIGhvbGQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFNldC1Ib3N0SG9sZEZpZWxkcyhbc3RyaW5nXSRmbl9PcElkLCAkZm5fRmllbGRzKSB7CiAgICAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJwogICAgaWYgKCRudWxsIC1lcSAkZm5faG9sZCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7IFNldC1Qcm9wICRmbl9ob2xkIChbc3RyaW5nXSRmbl9rKSAkZm5fRmllbGRzWyRmbl9rXSB9CiAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAp9CgojIC0tLS0gdGhlIGpvdXJuYWwgZW50cnkgKGNvbnRyYWN0IHNlY3Rpb24gMSkgLS0tLQpmdW5jdGlvbiBSZWFkLU9wRW50cnkoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKFJlYWQtT3BKc29uICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyB0aGUgZW50cnk6IHJldmlzaW9uIHBsdXMgb25lLCB0aGUgYm9vdCB0aW1lIGFuZCB0aGUgdGltZSBvZiB0aGUgd3JpdGUsIGZsdXNoZWQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFdyaXRlLU9wRW50cnkoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdJGZuX0UucmV2aXNpb24gKyAxKQogICAgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkKICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl90ZXh0ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTIKICAgIGlmICgkZm5fdGV4dC5MZW5ndGggLWd0IDI2MjE0NCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHJlY29yZCBvZiB0aGlzIG9wZXJhdGlvbiBpcyB0b28gbGFyZ2UuJyB9CiAgICBTZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkKSAnZW50cnknICRmbl90ZXh0CiAgICByZXR1cm4gJGZuX0UKfQpmdW5jdGlvbiBOZXctT3BTdGVwT2JqZWN0KFtpbnRdJGZuX0luZGV4LCAkZm5fRGVmKSB7CiAgICAkZm5fb25GYWlsID0gJ2ludGVycnVwdCcKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnb25GYWlsJykgLWVxICdlbmQnKSB7ICRmbl9vbkZhaWwgPSAnZW5kJyB9CiAgICAkZm5fcm9sbGJhY2sgPSAkbnVsbAogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIC1uZSAnJykgeyAkZm5fcm9sbGJhY2sgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgaW5kZXggPSAkZm5fSW5kZXgKICAgICAgICBuYW1lID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ25hbWUnKQogICAgICAgIHRpdGxlID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3RpdGxlJykKICAgICAgICBzdGF0ZSA9ICdwZW5kaW5nJwogICAgICAgIHdyaXRpbmcgPSAoKEdldC1GaWVsZCAkZm5fRGVmICd3cml0aW5nJykgLWVxICR0cnVlKQogICAgICAgIGF0b21pYyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F0b21pYycpIC1lcSAkdHJ1ZSkKICAgICAgICBhd2FpdCA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F3YWl0JykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CiMgVGhlIGZvbGRlcnMgYSByZWNvcmQga25vd3MgYXMgaXRzIHZpcnR1YWwgbWFjaGluZSdzIG93bjogb25lIGl0IG1hZGUgZm9yIHRoZSBtYWNoaW5lJ3MgZmlsZXMgKG1hZGUpLCBhbmQgdGhlIG9uZXMgdGhlCiMgbWFjaGluZSB3YXMgbW92ZWQgb3IgY29waWVkIGZyb20gb3IgdG8uCmZ1bmN0aW9uIEdldC1PcEZvbGRlcnMoJGZuX0UpIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgJGZuX21vdmVzID0gQCgnc3RvcmFnZV9tb3ZlJywgJ21pZ3JhdGVfc2VuZCcsICdtaWdyYXRlX3JlY2VpdmUnLCAnaW1wb3J0X2NvcHknKQogICAgZm9yZWFjaCAoJGZuX28gaW4gQChHZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycpKSB7CiAgICAgICAgJGZuX2sgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fbyAna2luZCcpCiAgICAgICAgaWYgKCRmbl9rIC1lcSAnbWFkZUZvbGRlcicpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICR0cnVlIH0gfQogICAgICAgIGVsc2VpZiAoJGZuX2sgLWVxICdmb2xkZXInIC1hbmQgJGZuX21vdmVzIC1jb250YWlucyBbc3RyaW5nXSRmbl9FLmtpbmQpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICRmYWxzZSB9IH0KICAgIH0KICAgIHJldHVybiAkZm5fZm91bmQKfQpmdW5jdGlvbiBOZXctT3BUb21ic3RvbmUoJGZuX0UpIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICBvcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAgICAga2luZCA9IFtzdHJpbmddJGZuX0Uua2luZAogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddJGZuX0UuYWN0aW9uCiAgICAgICAgdm1JZCA9ICRmbl9FLnZtSWQKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddJGZuX0Uuc3RhdGUKICAgICAgICBlbmRlZEF0ID0gJGZuX0UuZW5kZWRBdAogICAgICAgIGVwb2NoID0gW2ludF0kZm5fRS5lcG9jaAogICAgICAgIHRvbWJzdG9uZWRBdCA9IChHZXQtTm93VGV4dCkKICAgICAgICBmb2xkZXJzID0gQChHZXQtT3BGb2xkZXJzICRmbl9FKQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIEEgVk0gYnkgaXRzIElEIGFzIEh5cGVyLVYncyBXTUkgc2hvd3MgaXQgYXQgdGhpcyBtb21lbnQ6IHtzdGF0dXNlcyAoT3BlcmF0aW9uYWxTdGF0dXMpLCBlbmFibGVkU3RhdGUsIHJvb3QgKHdoZXJlIGl0cyBjb25maWd1cmF0aW9uIGlzKX0sCiMgb3IgJG51bGwgd2hlbiB0aGlzIGhvc3QgaGFzIG5vIHN1Y2ggVk0uIE5ldmVyIGZyb20gR2V0LVZNOiBpbiBhIHByb2Nlc3MgdGhhdCBsaXZlcyBvbiAodGhlIHJ1bm5lciksIEdldC1WTSBoYW5kcyBiYWNrIHRoZSBvYmplY3QgaXQgbWFkZQojIGJlZm9yZSwgYW5kIGEgVk0gdGhhdCBhcnJpdmVkIGR1cmluZyBhIG1vdmUga2VwdCAibWlncmF0aW5nIiB0aGVyZSBmb3IgZ29vZCAoc2VlbiBvbiB0aGUgbGFiLCBXMy0zKTsgTXN2bV9Db21wdXRlclN5c3RlbSBpcyByZWFkIGFuZXcuCmZ1bmN0aW9uIEdldC1WbUNpbU5vdyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkXyAnTmFtZScpKSAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9ICcnCiAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpIC1lcSAkZm5faWQpIHsgJGZuX3Jvb3QgPSBHZXQtVGV4dCAkZm5fc2V0ICdDb25maWd1cmF0aW9uRGF0YVJvb3QnIH0KICAgIH0KICAgICRmbl9zdGF0dXNlcyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3YgaW4gQChHZXQtUHJvcCAkZm5fY3NbMF0gJ09wZXJhdGlvbmFsU3RhdHVzJykpIHsgaWYgKCRudWxsIC1uZSAkZm5fdikgeyAkZm5fc3RhdHVzZXMgKz0gW2ludF0kZm5fdiB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc3RhdHVzZXMgPSAkZm5fc3RhdHVzZXM7IGVuYWJsZWRTdGF0ZSA9IFtpbnRdKEdldC1Qcm9wICRmbl9jc1swXSAnRW5hYmxlZFN0YXRlJyk7IHJvb3QgPSAkZm5fcm9vdCB9Cn0KIyBUaGUgYXdhaXQgc3RlcCBvZiBhIHJlY2VpdmU6ICdkb25lJyB3aGVuIGEgVk0gd2l0aCB0aGlzIElEIGlzIHJlZ2lzdGVyZWQgb24gdGhpcyBob3N0IGFuZCBzZXR0bGVkIChubyBzZWNvbmRhcnkgc3RhdHVzOiBIeXBlci1WIGlzIG5vdAojIHdvcmtpbmcgb24gaXQpLCBhbmQgaXRzIGNvbmZpZ3VyYXRpb24gaXMgaW4gdGhlIGZvbGRlciB0aGUgcmVjZWl2ZSBtYWRlOyAnbm90ZG9uZScgb3RoZXJ3aXNlOiBub3QgdGhlcmUgeWV0LCBzdGlsbCBhcnJpdmluZywgb3Igc29tZXdoZXJlCiMgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX25vdyA9IEdldC1WbUNpbU5vdyAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fbm93KSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fbm93LnN0YXR1c2VzKSkgeyBpZiAoJGZuX3MgLWdlIDMyNzY4KSB7IHJldHVybiAnbm90ZG9uZScgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoSW5zaWRlIChbc3RyaW5nXSRmbl9ub3cucm9vdCkgJGZuX0ZvbGRlcikpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KIyBUcnVlIHdoZW4gdGhpcyBob3N0IGhhcyB0aGUgVk0sIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCAoYSBWTSBIeXBlci1WIGlzIHN0aWxsIGJyaW5naW5nIGluIGlzIHBsYW5uZWQgZmlyc3QpOiBhIHJlY2VpdmUgaXMgdGhlbiBuZXZlcgojIHJlbGVhc2VkICh2bV9hcnJpdmVkKS4KZnVuY3Rpb24gVGVzdC1WbUhlcmVPclBsYW5uZWQoW3N0cmluZ10kZm5fVm1JZCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJG51bGwgLW5lIChHZXQtVm1DaW1Ob3cgJGZuX2lkKSkgeyByZXR1cm4gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9wY3MgJ05hbWUnKSkgLWVxICRmbl9pZCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIFZNIGEgbWlncmF0aW9uIGpvYiBtb3ZlczogaXRzIFZpcnR1YWxTeXN0ZW1OYW1lLCBlbHNlIHRoZSBjb21wdXRlciBzeXN0ZW0gdGhlIGpvYiBuYW1lcyBhcyBhZmZlY3RlZDsgJycgd2hlbiBuZWl0aGVyIHNheXMuCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25Kb2JWbSgkZm5fSikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX0ogJ1ZpcnR1YWxTeXN0ZW1OYW1lJykKICAgIGlmICgkZm5faWQgLW5lICcnKSB7IHJldHVybiAkZm5faWQgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fSiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScpIHsgcmV0dXJuIChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fYSAnTmFtZScpKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJbnN0YW5jZUlEIG9mIHRoZSBuZXdlc3QgbWlncmF0aW9uIGpvYiAoTXN2bV9NaWdyYXRpb25Kb2IpIG9mIHRoaXMgVk0gc3VibWl0dGVkIGF0IG9yIGFmdGVyICRmbl9BZnRlciwgb3IgJG51bGwuICRmbl9BZnRlciBpcyB0aGUgc3RlcCdzCiMgc3RhcnRpbmdBdCwgd2hpY2ggdGhlIGpvdXJuYWwgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgd2FzIHN0YXJ0ZWQsIHNvIGEgam9iIGZvdW5kIGhlcmUgaXMgdGhlIHN0ZXAncyBvd24gKHRoZSBjb250cmFjdCdzIGxvc3QtSUQgcnVsZSkuCiMgSHlwZXItViBnaXZlcyBUaW1lU3VibWl0dGVkIGluIHdob2xlIHNlY29uZHMgKGEgam9iIHN1Ym1pdHRlZCAwLjQgcyBhZnRlciBzdGFydGluZ0F0IHNob3dzIHRoZSBzZWNvbmQgYmVmb3JlIGl0KSwgc28gdGhlIHR3byBhcmUKIyBjb21wYXJlZCB0byB0aGUgc2Vjb25kLiBBIHN0ZXAgdXNlcyBpdCBpbiBpdHMgRmluZC1TdGVwIGZ1bmN0aW9uOyB0aGUgcnVubmVyIHRoZW4gd2F0Y2hlcyB0aGUgam9iIGJ5IHRoYXQgSUQgYW5kIG5ldmVyIHN0YXJ0cyBhIHNlY29uZCBvbmUuCmZ1bmN0aW9uIEZpbmQtTWlncmF0aW9uSm9iKFtzdHJpbmddJGZuX1ZtSWQsICRmbl9BZnRlcikgewogICAgJGZuX3NpbmNlID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0FmdGVyCiAgICAkZm5fd2FudCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX3NpbmNlIC1vciAkZm5fd2FudCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zaW5jZSA9ICRmbl9zaW5jZS5BZGRUaWNrcygtKCRmbl9zaW5jZS5UaWNrcyAlIFtUaW1lU3Bhbl06OlRpY2tzUGVyU2Vjb25kKSkKICAgICRmbl9iZXN0ID0gJG51bGwKICAgICRmbl9iZXN0QXQgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9NaWdyYXRpb25Kb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX2ogJ1RpbWVTdWJtaXR0ZWQnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYXQpIHsgY29udGludWUgfQogICAgICAgICRmbl9hdCA9IChbZGF0ZXRpbWVdJGZuX2F0KS5Ub1VuaXZlcnNhbFRpbWUoKQogICAgICAgIGlmICgkZm5fYXQgLWx0ICRmbl9zaW5jZSAtb3IgJGZuX2F0IC1sZSAkZm5fYmVzdEF0KSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKEdldC1NaWdyYXRpb25Kb2JWbSAkZm5faikgLW5lICRmbl93YW50KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYmVzdCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICRmbl9iZXN0QXQgPSAkZm5fYXQKICAgIH0KICAgIHJldHVybiAkZm5fYmVzdAp9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBFdmVyeSBmaWxlIHVuZGVyIGEgZm9sZGVyLCBhdCBtb3N0IGVpZ2h0IGxldmVscyBhbmQgMiwwMDAgZmlsZXMgZGVlcCAoYSBsZWZ0b3ZlcidzIG9yIGFuIGFycml2aW5nIFZNJ3MgZm9sZGVyLCBuZXZlciBhIHdob2xlIHZvbHVtZSkuCmZ1bmN0aW9uIEdldC1UcmVlRmlsZXMoW3N0cmluZ10kZm5fRGlyLCAkZm5fQWNjLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgOCAtb3IgJGZuX0FjYy5Db3VudCAtZ3QgMjAwMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkZm5fRGlyKSkgeyBbdm9pZF0kZm5fQWNjLkFkZCgkZm5fZikgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRGlyKSkgeyBHZXQtVHJlZUZpbGVzICRmbl9kICRmbl9BY2MgKCRmbl9EZXB0aCArIDEpIH0KfQojIFRoZSBieXRlcyBvZiB0aGUgZmlsZXMgdW5kZXIgYSBmb2xkZXIgKEdldC1UcmVlRmlsZXMnIGJvdW5kcykuCmZ1bmN0aW9uIEdldC1Gb2xkZXJCeXRlcyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZmlsZXMgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIEdldC1UcmVlRmlsZXMgJGZuX1BhdGggJGZuX2ZpbGVzIDAKICAgICRmbl9zdW0gPSBbbG9uZ10wCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsgJGZuX3N1bSArPSAoW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fZikuTGVuZ3RoIH0KICAgIHJldHVybiAkZm5fc3VtCn0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIHRoZSBzdGVwJ3Mgb3duIGpvYiB3aGVuIHRoZSBqb3VybmFsIGxvc3QgaXQgKGEgUmVzdW1lIG9mIGEgc3RlcCB0aGF0IGhhZCBzdGFydGVkIG9uZSksIG9yICRudWxsLgojICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIFRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoYXQgam9iIGJ5IGl0cyBJRCBpbnN0ZWFkIG9mIHN0YXJ0aW5nIHRoZSBzdGVwIGFnYWluIChGaW5kLU1pZ3JhdGlvbkpvYiwgaHZsaWIpLgojICAgUmVhZC1Kb2ItSy1OICAgICAkRSAkU3RlcCAgICAgZm9yIGEgc3RlcCB3aG9zZSBqb2IgaXMgbm90IGEgSHlwZXItViBvciBCSVRTIGpvYiAoam9iS2luZCBjbHVzdGVyKTogdGhlIGpvYiBhcyBSZWFkLUpvYkluZm8gc2hhcGVzIGl0LgojICAgR2V0LVByb2dyZXNzLUstTiAkRSAkU3RlcCAgICAgZm9yIGFuIGF3YWl0IHN0ZXA6IHtieXRlcywgdG90YWx9IG9mIHdoYXQgaGFzIGFycml2ZWQgc28gZmFyOyBncm93dGggaXMgcHJvZ3Jlc3MgYW5kIGtlZXBzIHRoZSBob2xkIGxpdmUuCiMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAge2FsaXZlOiB0cnVlfSBzYXlzIHRoZSB3b3JrIGdvZXMgb24gd2l0aCBub3RoaW5nIG5ldyB0byBjb3VudDogcHJvZ3Jlc3MgbW92ZXMgb25jZSBhIG1pbnV0ZSB0aGVuLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KIwojIEFuIGF3YWl0IHN0ZXAgKGEgc3RlcCBkZWZpbmVkIHdpdGggYXdhaXQsIEFEUi0wMTE1IHNlY3Rpb24gMS4yOiB0aGUgcmVjZWl2ZSBoYWxmIG9mIGEgbW92ZSBiZXR3ZWVuIHR3byBob3N0cykgc3RhcnRzIG5vIGpvYiBhbmQgbm8KIyB3b3JrLiBJdHMgSW52b2tlIGZ1bmN0aW9uIGlzIG9wdGlvbmFsOyB0aGUgcnVubmVyIGFza3MgaXRzIFRlc3QgZnVuY3Rpb24gZXZlcnkgcGFzcyB1bnRpbCBpdCBzYXlzIGRvbmUgKG9yIGZhaWxlZCksIGFuZCByZWFkcyBpdHMKIyBHZXQtUHJvZ3Jlc3MgZnVuY3Rpb24gZm9yIGdyb3d0aC4gTm90aGluZyBlbmRzIHRoZSB3YWl0IGJ1dCBpdHMgZWZmZWN0LCBhIGZhaWx1cmUsIG9wX3BhaXJfZW5kICh0aGUgc2VydmVyJ3MgcmVsZWFzZSwgb3BzL3NyYy9saWIudHh0KSwKIyBhIGJvb3Qgb3IgYSBzdG9wcGVkIHJ1bm5lciAoaW50ZXJydXB0ZWQsIGFzIGZvciBhbnkgc3RlcCkuCgpmdW5jdGlvbiBHZXQtUnVubmVyU2Vjb25kcyB7IHJldHVybiA1IH0KCiMgLS0tLSBjYWxsaW5nIGEgZnVuY3Rpb24gb2YgYSBzdGVwcyBmaWxlIGJ5IG5hbWUgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUsICRFLCAkU3RlcCwgJEV4dHJhKSB7CiAgICAkY21kID0gR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRjbWQpIHsgcmV0dXJuICRudWxsIH0KICAgICRvdXQgPSBAKCRjbWQuU2NyaXB0QmxvY2suSW52b2tlKCRFLCAkU3RlcCwgJEV4dHJhKSkKICAgIGlmICgkb3V0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICAkbGFzdCA9ICRvdXRbJG91dC5Db3VudCAtIDFdCiAgICAjIGEgaGFzaHRhYmxlIG9yIGEgc3RyaW5nIGNvbWVzIGJhY2sgd3JhcHBlZDsgYSBbcHNjdXN0b21vYmplY3RdIG11c3Qgc3RheSBhcyBpdCBpcyAoaXRzIEJhc2VPYmplY3QgaGFzIG5vIHByb3BlcnRpZXMpCiAgICBpZiAoJGxhc3QgLWlzIFtTeXN0ZW0uTWFuYWdlbWVudC5BdXRvbWF0aW9uLlBTT2JqZWN0XSkgewogICAgICAgICRiYXNlID0gJGxhc3QucHNvYmplY3QuQmFzZU9iamVjdAogICAgICAgIGlmICgkYmFzZSAtaXNub3QgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNDdXN0b21PYmplY3RdKSB7IHJldHVybiAkYmFzZSB9CiAgICB9CiAgICByZXR1cm4gJGxhc3QKfQpmdW5jdGlvbiBUZXN0LVN0ZXBGdW5jdGlvbihbc3RyaW5nXSROYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkKfQojIHtjb2RlLCBtZXNzYWdlfSBvZiBhbiBleGNlcHRpb24gcmFpc2VkIGJ5IFN0b3AtV2l0aCAoaXQgd3JhcHMgdGhyb3VnaCBJbnZva2UgaW50byBvdGhlciBleGNlcHRpb25zKSwgb3IgYSBnZW5lcmljIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVN0b3BFcnJvcigkRXJyKSB7CiAgICAkdGV4dCA9ICcnCiAgICAkZXggPSAkRXJyLkV4Y2VwdGlvbgogICAgd2hpbGUgKCRudWxsIC1uZSAkZXgpIHsgJHRleHQgKz0gJyAnICsgJGV4Lk1lc3NhZ2U7ICRleCA9ICRleC5Jbm5lckV4Y2VwdGlvbiB9CiAgICAkbSA9IFtyZWdleF06Ok1hdGNoKCR0ZXh0LCAnRUFTWVJNTS1TVE9QOihbYS16XVthLXowLTlfXXswLDM5fSk6KFteIl0qKScpCiAgICBpZiAoJG0uU3VjY2VzcykgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkbS5Hcm91cHNbMV0uVmFsdWU7IG1lc3NhZ2UgPSAkbS5Hcm91cHNbMl0uVmFsdWUuVHJpbSgpIH0gfQogICAgJG1zZyA9IFtzdHJpbmddJEVyci5FeGNlcHRpb24uTWVzc2FnZQogICAgIyBBbiBhZGRyZXNzIGluIGFuIGVycm9yIG9mIGEgY21kbGV0IGlzIG5ldmVyIHNob3duIChhIGRvd25sb2FkJ3Mgc291cmNlIG1heSBjYXJyeSBhIHRva2VuKTogYW55IG9uZSBpcyByZXBsYWNlZCBiZWZvcmUgdGhlIHRleHQgaXMga2VwdC4KICAgICRtc2cgPSBbcmVnZXhdOjpSZXBsYWNlKCRtc2csICcoP2kpXGJbYS16XVthLXowLTkrLi1dezEsOX06Ly9cUysnLCAnKGFkZHJlc3MgaGlkZGVuKScpCiAgICBpZiAoJG1zZy5MZW5ndGggLWd0IDQwMCkgeyAkbXNnID0gJG1zZy5TdWJzdHJpbmcoMCwgNDAwKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnY29tbWFuZF9mYWlsZWQnOyBtZXNzYWdlID0gJG1zZyB9Cn0KZnVuY3Rpb24gR2V0LVN0ZXBzTW9kdWxlUGF0aCgkRSkgewogICAgJHNoYSA9IFtzdHJpbmddJEUuc3RlcHNTaGEKICAgIGlmICgkc2hhLkxlbmd0aCAtbHQgOCkgeyByZXR1cm4gJG51bGwgfQogICAgJHRhaWwgPSAnLXN0ZXBzLScgKyAkc2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lLkVuZHNXaXRoKCR0YWlsLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZi5GdWxsTmFtZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIExvYWRzIHRoZSBzdGVwcyBmaWxlIGFuIGVudHJ5IHJ1bnMgb24sIGFmdGVyIGl0cyBTSEEtMjU2IG1hdGNoZWQgdGhlIGVudHJ5J3MuICRmYWxzZSB3aGVuIGl0IGlzIG5vdCB0aGVyZSBvciB3YXMgY2hhbmdlZC4KZnVuY3Rpb24gSW1wb3J0LVN0ZXBzRm9yKCRFKSB7CiAgICAkcGF0aCA9IEdldC1TdGVwc01vZHVsZVBhdGggJEUKICAgIGlmICgkbnVsbCAtZXEgJHBhdGgpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkdGV4dCA9IFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRwYXRoLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICR0ZXh0KSAtbmUgW3N0cmluZ10kRS5zdGVwc1NoYSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgJHBhdGggLUZvcmNlIC1HbG9iYWwgLURpc2FibGVOYW1lQ2hlY2tpbmcKICAgIHJldHVybiAkdHJ1ZQp9CgojIC0tLS0gZW50cnkgY2hhbmdlcyAoZXZlcnkgb25lIGlzIHJlYWQgYWdhaW4gdW5kZXIgdGhlIG11dGV4LCBzbyBhIHJlcXVlc3QgdGhhdCBjYW1lIGluIG1lYW53aGlsZSBpcyBuZXZlciBvdmVyd3JpdHRlbikgLS0tLQpmdW5jdGlvbiBHZXQtRW50cnlPcGVuKCRFKSB7IHJldHVybiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB9CmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVBlcmNlbnQoJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICBpZiAoJHN0ZXBzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICAkc3VtID0gMAogICAgZm9yZWFjaCAoJHMgaW4gJHN0ZXBzKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdkb25lJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3NraXBwZWQnKSB7ICRzdW0gKz0gMTAwIH0gZWxzZWlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsgJHN1bSArPSBbaW50XSRzLnBlcmNlbnQgfQogICAgfQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnIChbaW50XVttYXRoXTo6Rmxvb3IoJHN1bSAvICRzdGVwcy5Db3VudCkpCn0KZnVuY3Rpb24gU2V0LUVudHJ5U2FmZSgkRSwgJFNhZmUpIHsKICAgIGlmICgkbnVsbCAtZXEgJFNhZmUpIHsgcmV0dXJuIH0KICAgIFNldC1Qcm9wICRFICdzYWZlU3RhdGUnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IFtzdHJpbmddJFNhZmUuY29kZTsgdGV4dCA9IFtzdHJpbmddJFNhZmUudGV4dCB9KQp9CmZ1bmN0aW9uIEdldC1EZWZhdWx0U2FmZSgkRSwgJFN0ZXApIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsKICAgICAgICBjb2RlID0gKFtzdHJpbmddJEUua2luZCArICcuJyArIFtzdHJpbmddJFN0ZXAubmFtZSkKICAgICAgICB0ZXh0ID0gKCdUaGUgb3BlcmF0aW9uIGlzIHBhdXNlZCBhdCB0aGUgc3RlcCAiJyArIFtzdHJpbmddJFN0ZXAudGl0bGUgKyAnIi4gUmVzdW1lIGNvbnRpbnVlcyBpdDsgUm9sbCBiYWNrIHVuZG9lcyB3aGF0IGl0IGRpZC4nKQogICAgfQp9CiMgVGhlIHBsYWNlIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCBub3csIGZyb20gdGhlIHN0ZXBzIGZpbGUgd2hlbiBpdCBzYXlzLCBlbHNlIGdlbmVyaWMuCmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVNhZmUoJEUsICRTdGVwKSB7CiAgICAkc2FmZSA9ICRudWxsCiAgICAkbmFtZSA9ICdHZXQtU2FmZS0nICsgW3N0cmluZ10kRS5raW5kCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpIHsKICAgICAgICB0cnkgeyAkc2FmZSA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7ICRzYWZlID0gJG51bGwgfQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkc2FmZSkgeyAkc2FmZSA9IEdldC1EZWZhdWx0U2FmZSAkRSAkU3RlcCB9CiAgICBTZXQtRW50cnlTYWZlICRFICRzYWZlCn0KIyBTYXZlcyB0aGUgZW50cnkgb25seSBpZiBpdCBpcyBzdGlsbCB0aGUgb25lIHRoaXMgcGFzcyByZWFkOiBhIHJlcXVlc3QgKFJlc3VtZSwgQ2xvc2UpIHRoYXQgY2hhbmdlZCBpdCBtZWFud2hpbGUgd2lucy4gJHRydWUgd2hlbiBzYXZlZC4KZnVuY3Rpb24gU2F2ZS1SdW5uZXJFbnRyeSgkRSwgW2Jvb2xdJFByb2dyZXNzKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93IC1vciBbaW50XSRub3cucmV2aXNpb24gLW5lIFtpbnRdJEUucmV2aXNpb24gLW9yIFtpbnRdJG5vdy5lcG9jaCAtbmUgW2ludF0kRS5lcG9jaCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBTZXQtUHJvcCAkRSAncnVubmVyJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBpZCA9ICRQSUQ7IHN0YXJ0ZWRBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgKFtTeXN0ZW0uRGlhZ25vc3RpY3MuUHJvY2Vzc106OkdldEN1cnJlbnRQcm9jZXNzKCkuU3RhcnRUaW1lKSkgfSkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICBpZiAoJFByb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRFLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJEUub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQogICAgcmV0dXJuICR0cnVlCn0KIyBBbiBvcGVuIGVudHJ5IGVuZGVkIChzdWNjZWVkZWQsIGZhaWxlZCwgY2FuY2VsZWQsIHJvbGxlZF9iYWNrKTogaXRzIGVuZCB0aW1lLCBhbmQgaXRzIGhvbGQgZ29lcy4KZnVuY3Rpb24gU2V0LUVudHJ5RW5kZWQoJEUsIFtzdHJpbmddJFN0YXRlKSB7CiAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICRTdGF0ZQogICAgU2V0LVByb3AgJEUgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgIFNldC1Qcm9wICRFICdwZXJjZW50JyAkKGlmICgkU3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IDEwMCB9IGVsc2UgeyBbaW50XSRFLnBlcmNlbnQgfSkKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRub3cgLWFuZCBbaW50XSRub3cuZXBvY2ggLWVxIFtpbnRdJEUuZXBvY2ggLWFuZCBbaW50XSRub3cucmV2aXNpb24gLWVxIFtpbnRdJEUucmV2aXNpb24pIHsKICAgICAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICAgICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFRoZSBlbnRyeSBpcyBpbnRlcnJ1cHRlZDogdGhlIHJ1bm5lciBzdGFydHMgbm90aGluZyBtb3JlIGZvciBpdC4gSXRzIGhvbGQgbGFzdHMgdG8gdGhlIGNlaWxpbmcsIG5vdCB0byBhIHN0YWxsIChjb250cmFjdCAzLjMpLiBUaGUKIyBzdGVwcyB0aGF0IHdlcmUgc3RhcnRpbmcgb3IgcnVubmluZyBhcmUgaW50ZXJydXB0ZWQgdG9vLiBJdCByZWFkcyB0aGUgZW50cnkgYWdhaW4gZmlyc3QsIGFuZCBsZWF2ZXMgb25lIGEgcmVxdWVzdCBoYXMgdGFrZW4uCmZ1bmN0aW9uIFNldC1FbnRyeUludGVycnVwdGVkKFtzdHJpbmddJE9wSWQsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRFID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkRSkpIHsgcmV0dXJuIH0KICAgICAgICAjIFRoZSBzdGVwcyBmaWxlIHNheXMgd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkOyB3aXRob3V0IGl0IHRoZSB0ZXh0IGlzIGdlbmVyaWMuCiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbXBvcnQtU3RlcHNGb3IgJEUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgU2V0LVByb3AgJEUgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkczsgYnJlYWsgfSB9CiAgICAgICAgIyB0aGUgaG9sZCBmaXJzdDogYW55b25lIHdobyBzZWVzIHRoZSBlbnRyeSBpbnRlcnJ1cHRlZCBmaW5kcyB0aGUgaG9sZCBhbHJlYWR5IGF0IGl0cyBjZWlsaW5nIChhIHJlYWRlciB0YWtlcyBubyBsb2NrKQogICAgICAgIGlmIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgJE9wSWQpKSB7CiAgICAgICAgICAgICRoID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkT3BJZCkgJ2hvbGQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGgpIHsgU2V0LUhvc3RIb2xkRmllbGRzICRPcElkIEB7IHN0YWxsZWRMaW1pdFNlY29uZHMgPSAkaC5jZWlsaW5nU2Vjb25kczsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgICAgIH0KICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQoKIyAtLS0tIGEgcHJvY2VzcyB0aGUgZW50cnkgbmFtZXMgaXMgc3RpbGwgdGhlIG9uZSB0aGF0IHdyb3RlIGl0IChhbiBpbmxpbmUgb3BlcmF0aW9uLCBzdWNoIGFzIHZtX2RlbGV0ZSwgaGFzIG5vIHJ1bm5lcikgLS0tLQpmdW5jdGlvbiBUZXN0LU93bmVyQWxpdmUoJEUpIHsKICAgICRyID0gR2V0LVByb3AgJEUgJ3J1bm5lcicKICAgIGlmICgkbnVsbCAtZXEgJHIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkcHJvY0lkID0gW2ludF0oR2V0LVByb3AgJHIgJ3BpZCcpCiAgICAkcCA9IEdldC1Qcm9jZXNzIC1JZCAkcHJvY0lkIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRwKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHN0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHIgJ3N0YXJ0ZWRBdCcpCiAgICBpZiAoJG51bGwgLWVxICRzdGFydGVkKSB7IHJldHVybiAkdHJ1ZSB9CiAgICByZXR1cm4gKFttYXRoXTo6QWJzKCgkcC5TdGFydFRpbWUuVG9Vbml2ZXJzYWxUaW1lKCkgLSAkc3RhcnRlZCkuVG90YWxTZWNvbmRzKSAtbHQgNSkKfQoKIyAtLS0tIGF0IHN0YXJ0OiBhIGJvb3QsIG9yIGEgcnVubmVyIHRoYXQgc3RvcHBlZCwgaW50ZXJydXB0cyBldmVyeSBvcGVuIGVudHJ5OyBub3RoaW5nIGlzIHN0YXJ0ZWQgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RhcnR1cFNjYW4gewogICAgJGJvb3QgPSBHZXQtSG9zdEJvb3RUaW1lCiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJHdyaXR0ZW4gPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGUgJ2Jvb3RUaW1lJykKICAgICAgICAkcmVib290ZWQgPSAoJG51bGwgLW5lICR3cml0dGVuIC1hbmQgJGJvb3QgLWd0ICR3cml0dGVuLkFkZFNlY29uZHMoMzApKQogICAgICAgIGlmICgkcmVib290ZWQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdob3N0X3Jlc3RhcnRlZCcgJ1RoZSBob3N0IHJlc3RhcnRlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlLmFja0F0KSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgcnVubmVyIHN0b3BwZWQgd2hpbGUgdGhpcyBvcGVyYXRpb24gd2FzIGJldHdlZW4gc3RlcHMuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICB9Cn0KCiMgVXAgdG8gNSBtaW51dGVzIGZvciB0aGUgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSAoYW5kIHRoZSBjbHVzdGVyIHNlcnZpY2Ugb24gYSBub2RlKSB0byBydW46IG5vIGNoZWNrIGlzIG1hZGUgYmVmb3JlLgpmdW5jdGlvbiBXYWl0LUh5cGVyVlNlcnZpY2VzIHsKICAgICR1bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRNaW51dGVzKDUpCiAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkdW50aWwpIHsKICAgICAgICAkb2sgPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRuIGluIEAoJ3ZtbXMnLCAnQ2x1c1N2YycpKSB7CiAgICAgICAgICAgICRzID0gR2V0LVNlcnZpY2UgLU5hbWUgJG4gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkcyAtYW5kIFtzdHJpbmddJHMuU3RhcnRUeXBlIC1uZSAnRGlzYWJsZWQnIC1hbmQgW2ludF0kcy5TdGF0dXMgLW5lIDQpIHsgJG9rID0gJGZhbHNlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRvaykgeyByZXR1cm4gJHRydWUgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQoKIyAtLS0tIGEgc3RlcCAtLS0tCmZ1bmN0aW9uIENvbXBsZXRlLVN0ZXAoJEUsICRTdGVwKSB7CiAgICBmb3JlYWNoICgkaSBpbiBAKCRTdGVwLm91dHB1dHMpKSB7CiAgICAgICAgJG8gPSBAKCRFLm91dHB1dHMpW1tpbnRdJGldCiAgICAgICAgaWYgKFtzdHJpbmddJG8uc3RhdGUgLWVxICdwbGFubmVkJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdleGlzdHMnIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnZG9uZSc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBwZXJjZW50ID0gMTAwIH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRuZXh0ID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCRuZXh0LkNvdW50IC1ndCAwKSB7IFVwZGF0ZS1FbnRyeVNhZmUgJEUgJG5leHRbMF0gfQp9CmZ1bmN0aW9uIFN0b3AtU3RlcEZhaWxlZCgkRSwgJFN0ZXAsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRlcnIgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdmYWlsZWQnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkZXJyIH0KICAgIFNldC1Qcm9wICRFICdlcnJvcicgJGVycgogICAgaWYgKFtzdHJpbmddJFN0ZXAub25GYWlsIC1lcSAnZW5kJykgewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgaWYgKCRDb2RlIC1lcSAnY2FuY2VsZWQnKSB7ICRzdGF0ZSA9ICdjYW5jZWxlZCcgfQogICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgIFNldC1FbnRyeUVuZGVkICRFICRzdGF0ZQogICAgICAgIHJldHVybgogICAgfQogICAgIyBUaGUgZW50cnkgc3RheXMgb3BlbiBhbmQgaW50ZXJydXB0ZWQ6IFJlc3VtZSBvciBSb2xsIGJhY2sgZGVjaWRlLCBhbmQgdGhlIGhvbGQgbGFzdHMgdG8gaXRzIGNlaWxpbmcuCiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICRDb2RlICRNZXNzYWdlCn0KZnVuY3Rpb24gVGVzdC1TdGVwQXdhaXQoJFN0ZXApIHsgcmV0dXJuICgoR2V0LVByb3AgJFN0ZXAgJ2F3YWl0JykgLWVxICR0cnVlKSB9CmZ1bmN0aW9uIFN0YXJ0LVN0ZXAoJEUsICRTdGVwKSB7CiAgICAka2luZCA9IFtzdHJpbmddJEUua2luZAogICAgJGZuID0gJ0ludm9rZS1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHRlc3QgPSAnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgJGF3YWl0ID0gVGVzdC1TdGVwQXdhaXQgJFN0ZXAKICAgICMgQW4gYXdhaXQgc3RlcCBpcyBpdHMgVGVzdCBmdW5jdGlvbjsgYW55IG90aGVyIHN0ZXAgaXMgaXRzIEludm9rZSBmdW5jdGlvbi4KICAgIGlmICgoJGF3YWl0IC1hbmQgLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJHRlc3QpKSAtb3IgKC1ub3QgJGF3YWl0IC1hbmQgLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdub3Rfc3VwcG9ydGVkJyAnVGhpcyB2ZXJzaW9uIG9mIHRoZSBydW5uZXIgaGFzIG5vIHN1Y2ggc3RlcC4nOyByZXR1cm4gfQogICAgIyBBIHN0ZXAgdGhhdCBpcyBzdGFydGVkIGFnYWluIChhZnRlciBhIFJlc3VtZSkgZmlyc3QgYXNrcyB3aGV0aGVyIGl0cyBlZmZlY3QgaXMgYWxyZWFkeSB0aGVyZSwgYW5kIHRoZW4gd2hldGhlciB0aGUgam9iIGl0IGhhZCBzdGFydGVkCiAgICAjIGlzIHN0aWxsIHRoZXJlIHVuZGVyIGFuIElEIHRoZSBqb3VybmFsIGxvc3Q6IHRoYXQgam9iIGlzIHdhdGNoZWQsIGFuZCB0aGUgc3RlcCBpcyBub3Qgc3RhcnRlZCBhIHNlY29uZCB0aW1lLgogICAgaWYgKFtpbnRdJFN0ZXAuYXR0ZW1wdCAtZ3QgMSkgewogICAgICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkdGVzdCkgewogICAgICAgICAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gJHRlc3QgJEUgJFN0ZXAgJG51bGwKICAgICAgICAgICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdkb25lJykgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgfQogICAgICAgICRmaW5kID0gJ0ZpbmQtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICAgICBpZiAoLW5vdCAkYXdhaXQgLWFuZCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZpbmQpKSB7CiAgICAgICAgICAgICRsb3N0ID0gJycKICAgICAgICAgICAgdHJ5IHsgJGxvc3QgPSBbc3RyaW5nXShJbnZva2UtU3RlcEZ1bmN0aW9uICRmaW5kICRFICRTdGVwICRudWxsKSB9IGNhdGNoIHsgJGxvc3QgPSAnJyB9CiAgICAgICAgICAgIGlmICgkbG9zdCAtbmUgJycpIHsKICAgICAgICAgICAgICAgICMgQXR0YWNoZWQ6IHRoZSBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcsIGFzIGZvciBhIGpvYiB0aGUgc3RlcCBzdGFydGVkIGl0c2VsZi4KICAgICAgICAgICAgICAgICRsb3N0S2luZCA9ICd2bW1zJwogICAgICAgICAgICAgICAgaWYgKFRlc3QtU3RlcEZ1bmN0aW9uICgnUmVhZC1Kb2ItJyArICRraW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lKSkgeyAkbG9zdEtpbmQgPSAnY2x1c3RlcicgfQogICAgICAgICAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdzdGFydGluZyc7IGVycm9yID0gJG51bGw7IGpvYklkID0gJGxvc3Q7IGpvYktpbmQgPSAkbG9zdEtpbmQ7IGF0dGFjaGVkID0gJHRydWUgfQogICAgICAgICAgICAgICAgVXBkYXRlLUVudHJ5U2FmZSAkRSAkU3RlcAogICAgICAgICAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUpKSB7IHJldHVybiB9CiAgICAgICAgICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3J1bm5pbmcnOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICAgICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3N0YXJ0aW5nJzsgc3RhcnRpbmdBdCA9IChHZXQtTm93VGV4dCk7IGVycm9yID0gJG51bGwgfQogICAgaWYgKCRudWxsIC1lcSAkRS5zdGFydGVkQXQpIHsgU2V0LVByb3AgJEUgJ3N0YXJ0ZWRBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICBVcGRhdGUtRW50cnlTYWZlICRFICRTdGVwCiAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZSkpIHsgcmV0dXJuIH0KICAgICRyID0gJG51bGwKICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pIHsKICAgICAgICB0cnkgeyAkciA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICB9CiAgICBpZiAoJGF3YWl0IC1hbmQgJG51bGwgLW5lICRyIC1hbmQgKFtzdHJpbmddKEdldC1GaWVsZCAkciAnam9iSWQnKSAtbmUgJycgLW9yICRudWxsIC1uZSAoR2V0LUZpZWxkICRyICd3b3JrJykpKSB7CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdub3Rfc3VwcG9ydGVkJyAnQSB3YWl0aW5nIHN0ZXAgc3RhcnRzIG5vIGpvYi4nCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnc2tpcCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc2tpcHBlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAkam9iSWQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkam9iSWQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgfQogICAgJHdvcmsgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkd29yayA9IEdldC1GaWVsZCAkciAnd29yaycgfQogICAgaWYgKCRqb2JJZCAtbmUgJycpIHsKICAgICAgICAjIFRoZSBqb2IncyBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcuCiAgICAgICAgJGpvYktpbmQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYktpbmQnKQogICAgICAgIGlmICgkam9iS2luZCAtbmUgJ2JpdHMnIC1hbmQgJGpvYktpbmQgLW5lICdjbHVzdGVyJykgeyAkam9iS2luZCA9ICd2bW1zJyB9CiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBqb2JJZCA9ICRqb2JJZDsgam9iS2luZCA9ICRqb2JLaW5kIH0KICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3J1bm5pbmcnOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIGlmICgkbnVsbCAtbmUgJHdvcmspIHsgU3RhcnQtV29ya1Rhc2sgJEUgJFN0ZXAgfQogICAgaWYgKCRqb2JJZCAtZXEgJycgLWFuZCAkbnVsbCAtZXEgJHdvcmsgLWFuZCAkbnVsbCAtbmUgJHIgLWFuZCAoR2V0LUZpZWxkICRyICdkb25lJykgLWVxICR0cnVlKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXAgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSB3b3JrIHRhc2tzOiB0aGUgbG9uZyBwYXJ0IG9mIGEgc3RlcCAoYSBoYXNoLCBhIGxpc3QgY2hlY2spIHJ1bnMgaW4gYSB0YXNrIG9mIGl0cyBvd24sIGFuZCB0aGUgbG9vcCBvbmx5IHdhdGNoZXMgaXQgLS0tLQpmdW5jdGlvbiBHZXQtV29ya1Rhc2tOYW1lKFtzdHJpbmddJE9wSWQsIFtpbnRdJEluZGV4KSB7IHJldHVybiAoJ0Vhc3lSTU0gSHlwZXItViB3b3JrICcgKyAkT3BJZCArICcgJyArIFtzdHJpbmddJEluZGV4KSB9CmZ1bmN0aW9uIFN0YXJ0LVdvcmtUYXNrKCRFLCAkU3RlcCkgewogICAgJG5hbWUgPSBHZXQtV29ya1Rhc2tOYW1lIChbc3RyaW5nXSRFLm9wSWQpIChbaW50XSRTdGVwLmluZGV4KQogICAgJHByZWZpeCA9ICJgJEh2TW9kZT0nd29yayc7YCRIdk9wPSciICsgW3N0cmluZ10kRS5vcElkICsgIic7YCRIdlN0ZXA9IiArIFtzdHJpbmddJFN0ZXAuaW5kZXggKyAnOycKICAgIFJlZ2lzdGVyLU9wVGFzayAkbmFtZSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRIdlJ1blNoYSAkcHJlZml4KSAkZmFsc2UKICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgd29yayA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB0YXNrID0gJG5hbWU7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCk7IHN0YXRlID0gJ3J1bm5pbmcnIH0gfQogICAgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJG5hbWUKfQpmdW5jdGlvbiBSZW1vdmUtV29ya1Rhc2soW3N0cmluZ10kTmFtZSkgewogICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkTmFtZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgUnVucyBpbiB0aGUgd29yayB0YXNrOiB0aGUgc3RlcHMgZmlsZSdzIFdvcmstSy1OIGZ1bmN0aW9uLCB0aGVuIHRoZSByZXN1bHQgaW50byB0aGUgc3RlcCwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIEludm9rZS1PcFdvcmsoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsKICAgICRlID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICBpZiAoJG51bGwgLWVxICRlIC1vciAtbm90IChJbXBvcnQtU3RlcHNGb3IgJGUpKSB7IHJldHVybiB9CiAgICAkc3RlcCA9IEAoJGUuc3RlcHMpWyRJbmRleF0KICAgICRzdGF0ZSA9ICdkb25lJwogICAgJHJlc3VsdCA9ICRudWxsCiAgICAkZXJyID0gJG51bGwKICAgIHRyeSB7ICRyZXN1bHQgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnV29yay0nICsgW3N0cmluZ10kZS5raW5kICsgJy0nICsgW3N0cmluZ10kc3RlcC5uYW1lKSAkZSAkc3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkc3RhdGUgPSAnZmFpbGVkJwogICAgICAgICRlcnIgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICB9CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93KSB7IHJldHVybiB9CiAgICAgICAgJHMgPSBAKCRub3cuc3RlcHMpWyRJbmRleF0KICAgICAgICAkdyA9IEdldC1Qcm9wICRzICd3b3JrJwogICAgICAgIGlmICgkbnVsbCAtZXEgJHcpIHsgcmV0dXJuIH0KICAgICAgICBTZXQtUHJvcCAkdyAnc3RhdGUnICRzdGF0ZQogICAgICAgIFNldC1Qcm9wICRzICd3b3JrUmVzdWx0JyAkcmVzdWx0CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZXJyKSB7IFNldC1Qcm9wICRzICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGVyci5jb2RlOyBtZXNzYWdlID0gJGVyci5tZXNzYWdlIH0pIH0KICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJG5vdwogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gd2F0Y2hpbmcgYSBydW5uaW5nIHN0ZXAgLS0tLQojIEJJVFMgc2F5cyBhIHNpemUgaXQgZG9lcyBub3Qga25vdyBhcyBVSW50NjQuTWF4VmFsdWUsIHdoaWNoIGRvZXMgbm90IGZpdCBhIFtsb25nXTogaXQgaXMgLTEgaGVyZSwgbmV2ZXIgYW4gZXhjZXB0aW9uLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RlcEJ5dGVzKCRWYWx1ZSkgewogICAgJHUgPSBbdWludDY0XTAKICAgIHRyeSB7ICR1ID0gW3VpbnQ2NF0kVmFsdWUgfSBjYXRjaCB7IHJldHVybiBbbG9uZ10tMSB9CiAgICBpZiAoJHUgLWd0IFt1aW50NjRdW2xvbmddOjpNYXhWYWx1ZSkgeyByZXR1cm4gW2xvbmddLTEgfQogICAgcmV0dXJuIFtsb25nXSR1Cn0KIyAkRmFjdHMgKGEgaGFzaHRhYmxlIHRoZSBjYWxsZXIgaGFuZHMgaW4pIGdldHMgd2hhdCB0aGUgam91cm5hbCdzIGpvYiByZWNvcmQgZG9lcyBub3Qga2VlcDogdGhlIEJJVFMgc3RhdGUncyBuYW1lIGFuZCB0aGUgYnl0ZSBjb3VudHMuCmZ1bmN0aW9uIFJlYWQtU3RlcEpvYigkU3RlcCwgJEZhY3RzID0gJG51bGwpIHsKICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJykgewogICAgICAgICRqID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGopIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgICAgICMgQklUUyBzdGF0ZXMgbWFwcGVkIHRvIHRoZSBDSU0gam9iIHN0YXRlcyB0aGUgam91cm5hbCBrZWVwczogdHJhbnNmZXJyZWQgaXMgNywgYW4gZXJyb3IgaXMgMTAsIGNhbmNlbGxlZCBpcyA4LgogICAgICAgICRzdGF0ZSA9IDQKICAgICAgICAkbmFtZSA9IFtzdHJpbmddJGouSm9iU3RhdGUKICAgICAgICBpZiAoJG5hbWUgLWVxICdUcmFuc2ZlcnJlZCcpIHsgJHN0YXRlID0gNyB9IGVsc2VpZiAoJG5hbWUgLWVxICdFcnJvcicpIHsgJHN0YXRlID0gMTAgfSBlbHNlaWYgKCRuYW1lIC1lcSAnQ2FuY2VsbGVkJykgeyAkc3RhdGUgPSA4IH0KICAgICAgICAkZ290ID0gQ29udmVydFRvLVN0ZXBCeXRlcyAkai5CeXRlc1RyYW5zZmVycmVkCiAgICAgICAgJHRvdGFsID0gQ29udmVydFRvLVN0ZXBCeXRlcyAkai5CeXRlc1RvdGFsCiAgICAgICAgaWYgKCRudWxsIC1uZSAkRmFjdHMpIHsgJEZhY3RzWydzdGF0ZU5hbWUnXSA9ICRuYW1lOyAkRmFjdHNbJ2J5dGVzJ10gPSAkZ290OyAkRmFjdHNbJ3RvdGFsJ10gPSAkdG90YWwgfQogICAgICAgICRwY3QgPSAwCiAgICAgICAgaWYgKCR0b3RhbCAtZ3QgMCAtYW5kICRnb3QgLWdlIDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpNaW4oMTAwLCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGdvdCAvIFtkb3VibGVdJHRvdGFsKSkgfQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkdHJ1ZTsgam9iU3RhdGUgPSAkc3RhdGU7IHBlcmNlbnQgPSAkcGN0OyBlcnJvckNvZGUgPSAkKGlmICgkc3RhdGUgLWVxIDEwKSB7IDEgfSBlbHNlIHsgMCB9KTsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIH0KICAgIHJldHVybiAoUmVhZC1Kb2JJbmZvIChbc3RyaW5nXSRTdGVwLmpvYklkKSkKfQojIFRoZSBieXRlIGNhcCBvZiBhIHN0ZXAncyBCSVRTIGpvYjogb3B0LWluLCBhbmQgb25seSBmb3IgYSBzdGVwIHdob3NlIHN0ZXBzIGZpbGUgaGFzIGEgR2V0LUNhcC08a2luZD4tPHN0ZXA+IGZ1bmN0aW9uLiBJdCByZXR1cm5zCiMge21heCwgY29kZSwgdGV4dCwgdW5rbm93bkNvZGUsIHVua25vd25UZXh0fS4gQSBzdGVwIHdpdGhvdXQgb25lIGlzIHdhdGNoZWQgYXMgYmVmb3JlOiBubyBjYXAuCmZ1bmN0aW9uIEdldC1TdGVwQnl0ZUNhcCgkRSwgJFN0ZXApIHsKICAgICRmbiA9ICdHZXQtQ2FwLScgKyBbc3RyaW5nXSRFLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IHJldHVybiAkbnVsbCB9CiAgICAkY2FwID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkZm4gJEUgJFN0ZXAgJG51bGwKICAgIGlmICgkbnVsbCAtZXEgJGNhcCAtb3IgW2xvbmddKEdldC1Qcm9wICRjYXAgJ21heCcpIC1sZSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGNhcAp9CiMgV2hhdCB0aGUgYnl0ZSBjb3VudHMgc2F5IGFnYWluc3QgYSBjYXA6ICcnICh3aXRoaW4gaXQpLCAnb3ZlcicgKG1vcmUgd2FzIGZldGNoZWQsIG9yIGFubm91bmNlZCwgdGhhbiB0aGUgY2FwKSBvciAndW5rbm93bicgKGJ5dGVzIGFyZSBjb21pbmcgYW5kCiMgdGhlIHNpemUgd2FzIG5ldmVyIHNhaWQpLiBUaGUgY291bnRzIGFyZSByZWFkIHdoaWxlIHRoZSBqb2IgcnVucywgc28gYSBqb2IgbGFyZ2VyIHRoYW4gdGhlIGNhcCBpcyBzdG9wcGVkLCBub3Qgb25seSBmb3VuZCBvdXQgYXQgaXRzIGVuZC4KZnVuY3Rpb24gR2V0LVN0ZXBDYXBWZXJkaWN0KCRGYWN0cywgJENhcCkgewogICAgaWYgKCRudWxsIC1lcSAkQ2FwKSB7IHJldHVybiAnJyB9CiAgICAkbWF4ID0gW2xvbmddKEdldC1Qcm9wICRDYXAgJ21heCcpCiAgICBpZiAoW2xvbmddJEZhY3RzWydieXRlcyddIC1ndCAkbWF4IC1vciBbbG9uZ10kRmFjdHNbJ3RvdGFsJ10gLWd0ICRtYXgpIHsgcmV0dXJuICdvdmVyJyB9CiAgICBpZiAoW2xvbmddJEZhY3RzWydieXRlcyddIC1ndCAwIC1hbmQgW2xvbmddJEZhY3RzWyd0b3RhbCddIC1sdCAwIC1hbmQgW3N0cmluZ10kRmFjdHNbJ3N0YXRlTmFtZSddIC1lcSAnVHJhbnNmZXJyaW5nJykgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIElEIGxpc3QgYSBzdGVwJ3Mgcm9sbGJhY2sgZ2V0cyAodGhlIElEcyB0aGUgam91cm5hbCBrZXB0IGZvciB0aGlzIG9wZXJhdGlvbiksIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtU3RlcFJvbGxiYWNrSWRzKCRFKSB7CiAgICAkcmF3ID0gR2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJEUub3BJZCkgJ2lkcycKICAgIGlmICgkbnVsbCAtbmUgJHJhdyAtYW5kIFtzdHJpbmddJHJhdyAtbmUgJycpIHsgcmV0dXJuIEAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJHJhdykpIH0KICAgIHJldHVybiAkbnVsbAp9CiMgQSBCSVRTIGpvYiB0aGF0IGJyb2tlIGl0cyBjYXA6IHRoZSBqb2IgaXMgY2FuY2VsbGVkIGJ5IGl0cyBJRCwgdGhlIHN0ZXAncyBvd24gcm9sbGJhY2sgcmVtb3ZlcyB3aGF0IGl0IHdyb3RlICh0aGUgcGFydGlhbCBmaWxlKSwgYW5kIHRoZSBzdGVwIGZhaWxzIHdpdGgKIyB0aGUgY2FwJ3MgY29kZS4gQSByb2xsYmFjayB0aGF0IGNhbm5vdCBmaW5pc2ggaXMgbGVmdCBmb3IgUm9sbCBiYWNrOyB0aGUgZmFpbHVyZSBpcyB0aGUgc2FtZS4KZnVuY3Rpb24gU3RvcC1TdGVwT3ZlckNhcCgkRSwgJFN0ZXAsICRDYXAsIFtzdHJpbmddJFZlcmRpY3QpIHsKICAgICRjb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAnY29kZScpCiAgICAkdGV4dCA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3RleHQnKQogICAgaWYgKCRWZXJkaWN0IC1lcSAndW5rbm93bicpIHsgJGNvZGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd1bmtub3duQ29kZScpOyAkdGV4dCA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3Vua25vd25UZXh0JykgfQogICAgdHJ5IHsKICAgICAgICAkam9iID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGpvYikgeyBSZW1vdmUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJHJiID0gR2V0LVByb3AgJFN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycgLWFuZCAoVGVzdC1TdGVwRnVuY3Rpb24gKCdVbmRvLScgKyBbc3RyaW5nXSRyYikpKSB7CiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVW5kby0nICsgW3N0cmluZ10kcmIpICRFICRTdGVwIChHZXQtU3RlcFJvbGxiYWNrSWRzICRFKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICB9CiAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJGNvZGUgJHRleHQKfQojIEEgQklUUyBqb2IgdGhhdCBpcyBub3QgZ29pbmc6IFN1c3BlbmRlZCAobm9ib2R5IHJlc3VtZXMgYSBqb2Igbm9ib2R5IHN1c3BlbmRlZCkgaXMgcmVzdW1lZCBvbmNlOyBvbmUgdGhhdCBzdGF5cyBTdXNwZW5kZWQsIG9yIGluIGEgdHJhbnNpZW50IGVycm9yCiMgKEJJVFMgcmV0cmllcyBieSBpdHNlbGYpLCBmb3IgbG9uZ2VyIHRoYW4gaXRzIGdyYWNlIGlzIGEgZmFpbHVyZSBvZiB0aGUgc3RlcCwgbm90IGEgd2FpdCB0byB0aGUgaG9sZCdzIGNlaWxpbmcuIFJldHVybnMgJHRydWUgd2hlbiB0aGUgc3RlcCB3YXMgc3RvcHBlZC4KZnVuY3Rpb24gVGVzdC1TdGVwSm9iU3R1Y2soJEUsICRTdGVwLCAkRmFjdHMpIHsKICAgICRpZHggPSBbaW50XSRTdGVwLmluZGV4CiAgICAkbmFtZSA9IFtzdHJpbmddJEZhY3RzWydzdGF0ZU5hbWUnXQogICAgaWYgKCRuYW1lIC1uZSAnU3VzcGVuZGVkJyAtYW5kICRuYW1lIC1uZSAnVHJhbnNpZW50RXJyb3InKSB7CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU2luY2UnKSkgeyAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBzdHVja1NpbmNlID0gJG51bGw7IHN0dWNrU3RhdGUgPSAkbnVsbCB9IH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9CiAgICAkc2luY2UgPSBHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTaW5jZScKICAgIGlmICgkbnVsbCAtZXEgJHNpbmNlIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTdGF0ZScpIC1uZSAkbmFtZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHN0dWNrU2luY2UgPSAoR2V0LU5vd1RleHQpOyBzdHVja1N0YXRlID0gJG5hbWUgfQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1N1c3BlbmRlZCcpIHsKICAgICAgICAgICAgdHJ5IHsgJGogPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpOyBpZiAoJG51bGwgLWVxICRqKSB7IHRocm93ICdUaGUgZG93bmxvYWQgam9iIHdhcyBub3QgZm91bmQuJyB9OyAkbnVsbCA9IFJlc3VtZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGogLUFzeW5jaHJvbm91cyAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0KICAgICRncmFjZSA9IDEyMAogICAgaWYgKCRuYW1lIC1lcSAnVHJhbnNpZW50RXJyb3InKSB7ICRncmFjZSA9IDkwMCB9CiAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtIChDb252ZXJ0VG8tVXRjVGltZSAkc2luY2UpKS5Ub3RhbFNlY29uZHMgLWx0ICRncmFjZSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR3aGF0ID0gJ2ZhaWxpbmcgYW5kIHJldHJ5aW5nJwogICAgaWYgKCRuYW1lIC1lcSAnU3VzcGVuZGVkJykgeyAkd2hhdCA9ICdzdXNwZW5kZWQnIH0KICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGRvd25sb2FkIGpvYiBoYXMgYmVlbiAnICsgJHdoYXQgKyAnIGZvciBtb3JlIHRoYW4gJyArIFtzdHJpbmddW2ludF0oJGdyYWNlIC8gNjApICsgJyBtaW51dGVzLiBSZXN1bWUgc3RhcnRzIGl0IGFnYWluOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gV2F0Y2gtU3RlcCgkRSwgJFN0ZXApIHsKICAgICRpZHggPSBbaW50XSRTdGVwLmluZGV4CiAgICAka2luZCA9IFtzdHJpbmddJEUua2luZAogICAgJG5hbWUgPSBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICR3ID0gR2V0LVByb3AgJFN0ZXAgJ3dvcmsnCiAgICBpZiAoJG51bGwgLW5lICR3KSB7CiAgICAgICAgJHdzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICR3ICdzdGF0ZScpCiAgICAgICAgaWYgKCR3c3RhdGUgLWVxICdkb25lJykgeyBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzayk7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2ZhaWxlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLVdvcmtUYXNrIChbc3RyaW5nXSR3LnRhc2spCiAgICAgICAgICAgICR3aHkgPSBHZXQtUHJvcCAkU3RlcCAnZXJyb3InCiAgICAgICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAoW3N0cmluZ10oR2V0LVByb3AgJHdoeSAnY29kZScpKSAoW3N0cmluZ10oR2V0LVByb3AgJHdoeSAnbWVzc2FnZScpKQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgJHQgPSBHZXQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKFtzdHJpbmddJHcudGFzaykgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAkeW91bmcgPSAoKFtkYXRldGltZV06OlV0Y05vdyAtIChDb252ZXJ0VG8tVXRjVGltZSAkdy5zdGFydGVkQXQpKS5Ub3RhbFNlY29uZHMgLWx0IDMwKQogICAgICAgIGlmICgtbm90ICR5b3VuZyAtYW5kICgkbnVsbCAtZXEgJHQgLW9yIFtzdHJpbmddJHQuU3RhdGUgLW5lICdSdW5uaW5nJykpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ3dvcmtfc3RvcHBlZCcgJ1RoZSB3b3JrIHRhc2sgc3RvcHBlZCBiZWZvcmUgaXQgZmluaXNoZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JJZCAtbmUgJycpIHsKICAgICAgICAkZmFjdHMgPSBAe30KICAgICAgICAjIEEgY2x1c3RlcidzIG1vdmUgaGFzIG5vIGpvYiBvYmplY3Q6IHRoZSBzdGVwcyBmaWxlIHJlYWRzIHRoZSByb2xlIGFuZCBhbnN3ZXJzIGluIGEgam9iJ3Mgc2hhcGUgKGtpbmQgY2x1c3RlcikuCiAgICAgICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2NsdXN0ZXInKSB7ICRpbmZvID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1JlYWQtSm9iLScgKyAka2luZCArICctJyArICRuYW1lKSAkRSAkU3RlcCAkbnVsbCB9IGVsc2UgeyAkaW5mbyA9IFJlYWQtU3RlcEpvYiAkU3RlcCAkZmFjdHMgfQogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IGpvYiA9ICRpbmZvIH0KICAgICAgICBpZiAoLW5vdCAkaW5mby5mb3VuZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnam9iX3ZhbmlzaGVkJyAnVGhlIGpvYiBjYW5ub3QgYmUgZm91bmQgYW55IG1vcmUsIGFuZCB3YXMgbm90IHNlZW4gdG8gZmluaXNoLic7IHJldHVybiB9CiAgICAgICAgJHN0YXRlID0gW2ludF0kaW5mby5qb2JTdGF0ZQogICAgICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJyAtYW5kICRmYWN0cy5Db250YWluc0tleSgnc3RhdGVOYW1lJykpIHsKICAgICAgICAgICAgJGNhcCA9IEdldC1TdGVwQnl0ZUNhcCAkRSAkU3RlcAogICAgICAgICAgICAkdmVyZGljdCA9IEdldC1TdGVwQ2FwVmVyZGljdCAkZmFjdHMgJGNhcAogICAgICAgICAgICBpZiAoJHZlcmRpY3QgLW5lICcnKSB7IFN0b3AtU3RlcE92ZXJDYXAgJEUgJFN0ZXAgJGNhcCAkdmVyZGljdDsgcmV0dXJuIH0KICAgICAgICAgICAgaWYgKChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIC1hbmQgKFRlc3QtU3RlcEpvYlN0dWNrICRFICRTdGVwICRmYWN0cykpIHsgcmV0dXJuIH0KICAgICAgICB9CiAgICAgICAgaWYgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgewogICAgICAgICAgICAkcHJvZ3Jlc3MgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgcGVyY2VudCA9IFtpbnRdJGluZm8ucGVyY2VudCB9CiAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICRwcm9ncmVzcwogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgNyAtYW5kIFtpbnRdJGluZm8uZXJyb3JDb2RlIC1lcSAwKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA4KSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY2FuY2VsZWQnICdUaGUgam9iIHdhcyBjYW5jZWxlZC4nOyByZXR1cm4gfQogICAgICAgICR0ZXh0ID0gW3N0cmluZ10kaW5mby5lcnJvckRlc2NyaXB0aW9uCiAgICAgICAgaWYgKCR0ZXh0IC1lcSAnJykgeyAkdGV4dCA9ICdUaGUgam9iIGVuZGVkIHdpdGggSHlwZXItViBlcnJvciBjb2RlICcgKyBbc3RyaW5nXSRpbmZvLmVycm9yQ29kZSArICcuJyB9CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJHRleHQKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgQSBzdGVwIHdpdGggbm8gam9iOiBhc2sgZm9yIGl0cyBlZmZlY3QuCiAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdUZXN0LVN0ZXAtJyArICRraW5kICsgJy0nICsgJG5hbWUpICRFICRTdGVwICRudWxsCiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZmFpbGVkJykgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHN0ZXAgZGlkIG5vdCBoYXZlIHRoZSBlZmZlY3QgaXQgc2hvdWxkLic7IHJldHVybiB9CiAgICBpZiAoVGVzdC1TdGVwQXdhaXQgJFN0ZXApIHsgVXBkYXRlLUF3YWl0UHJvZ3Jlc3MgJEUgJFN0ZXAgfQp9CiMgQW4gYXdhaXQgc3RlcCdzIHByb2dyZXNzOiB3aGF0IGhhcyBhcnJpdmVkIChHZXQtUHJvZ3Jlc3MtSy1OKSwgc2F2ZWQgb25seSB3aGVuIGl0IGdyZXcsIHNvIHRoYXQgYSBsb25nIGNvcHkga2VlcHMgdGhlIGhvbGQgbGl2ZSBhbmQgYQojIHdhaXQgd2l0aCBub3RoaW5nIGFycml2aW5nIGRvZXMgbm90ICh0aGUgaG9sZCB0aGVuIHN0YWxscywgYXMgZm9yIGFueSBzdGVwIHRoYXQgbWFrZXMgbm8gcHJvZ3Jlc3MpLgpmdW5jdGlvbiBVcGRhdGUtQXdhaXRQcm9ncmVzcygkRSwgJFN0ZXApIHsKICAgICRmbiA9ICdHZXQtUHJvZ3Jlc3MtJyArIFtzdHJpbmddJEUua2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpIHsgcmV0dXJuIH0KICAgICRnb3QgPSAkbnVsbAogICAgdHJ5IHsgJGdvdCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsIH0gY2F0Y2ggeyByZXR1cm4gfQogICAgaWYgKCRudWxsIC1lcSAkZ290KSB7IHJldHVybiB9CiAgICAkYnl0ZXMgPSBbbG9uZ10oR2V0LUZpZWxkICRnb3QgJ2J5dGVzJykKICAgICR0b3RhbCA9IFtsb25nXShHZXQtRmllbGQgJGdvdCAndG90YWwnKQogICAgJGJlZm9yZSA9IFtsb25nXS0xCiAgICAkb2xkID0gR2V0LVByb3AgJFN0ZXAgJ3Byb2dyZXNzJwogICAgaWYgKCRudWxsIC1uZSAkb2xkKSB7ICRiZWZvcmUgPSBbbG9uZ10oR2V0LVByb3AgJG9sZCAnYnl0ZXMnKSB9CiAgICBpZiAoJGJ5dGVzIC1sZSAkYmVmb3JlKSB7CiAgICAgICAgIyBOb3RoaW5nIG5ldyBhcnJpdmVkLiBBIHN0ZXAgdGhhdCBzYXlzIGl0cyB3b3JrIGlzIHN0aWxsIGFsaXZlICh7YWxpdmU6IHRydWV9OiBhIG1vdmUncyBtZW1vcnkgcGhhc2UgY29waWVzIG5vIGZpbGUsIEFEUi0wMTE1CiAgICAgICAgIyBXMy0zYSkgbW92ZXMgaXRzIHByb2dyZXNzIHRpbWUgb25jZSBhIG1pbnV0ZSwgc28gdGhlIGhvbGQgZG9lcyBub3Qgc3RhbGwgd2hpbGUgSHlwZXItViB3b3Jrcy4KICAgICAgICBpZiAoKEdldC1GaWVsZCAkZ290ICdhbGl2ZScpIC1uZSAkdHJ1ZSkgeyByZXR1cm4gfQogICAgICAgICRhdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkb2xkICdhdCcpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkYXQgLWFuZCAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGF0KS5Ub3RhbFNlY29uZHMgLWx0IDYwKSB7IHJldHVybiB9CiAgICAgICAgJGJ5dGVzID0gJGJlZm9yZQogICAgfQogICAgJHBjdCA9IDAKICAgIGlmICgkdG90YWwgLWd0IDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpNaW4oOTksIFttYXRoXTo6Rmxvb3IoMTAwICogW2RvdWJsZV0kYnl0ZXMgLyBbZG91YmxlXSR0b3RhbCkpIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgcHJvZ3Jlc3MgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgYnl0ZXMgPSAkYnl0ZXM7IHRvdGFsID0gJHRvdGFsOyBhdCA9IChHZXQtTm93VGV4dCkgfTsgcGVyY2VudCA9ICRwY3QgfQogICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSByb2xsaW5nIGJhY2s6IGVhY2ggdG91Y2hlZCBzdGVwJ3Mgcm9sbGJhY2ssIG5ld2VzdCBmaXJzdCwgZnJvbSB0aGUgc2FmZSBzdGF0ZTsgbm90aGluZyBpcyBkZWxldGVkIGJ1dCB0aHJvdWdoIFJlbW92ZS1GaWxlU2FmZWx5IC0tLS0KZnVuY3Rpb24gU3RlcC1Sb2xsYmFjaygkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgICRwZW5kaW5nID0gQCgkc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncGVuZGluZycgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncm9sbGVkX2JhY2snIH0pCiAgICBpZiAoJHBlbmRpbmcuQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3JvbGxlZF9iYWNrJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHBlbmRpbmdbJHBlbmRpbmcuQ291bnQgLSAxXQogICAgJHJiID0gR2V0LVByb3AgJHN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycpIHsKICAgICAgICAkaWRzID0gR2V0LVN0ZXBSb2xsYmFja0lkcyAkRQogICAgICAgICRuYW1lID0gJ1VuZG8tJyArIFtzdHJpbmddJHJiCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRuYW1lKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGNhbm5vdCB1bmRvIHRoYXQgc3RlcC4nOyByZXR1cm4gfQogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkc3RlcCAkaWRzIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kc3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncm9sbGVkX2JhY2snOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIG9uZSBwYXNzIG92ZXIgb25lIGVudHJ5IC0tLS0KZnVuY3Rpb24gU3RlcC1PcEVudHJ5KCRFKSB7CiAgICBpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ3J1bm5pbmcnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRS5zdGFydGVkQXQpIHsgU2V0LVByb3AgJEUgJ3N0YXJ0ZWRBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgICAgICRFID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICB9IGVsc2VpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnIC1hbmQgJG51bGwgLWVxICRFLmFja0F0KSB7CiAgICAgICAgIyBBIFJlc3VtZSBvciBSb2xsIGJhY2sgc2V0IHRoZSBzdGF0ZSBhbmQgY2xlYXJlZCB0aGUgYWNrbm93bGVkZ2VtZW50LgogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtbmUgJ3J1bm5pbmcnKSB7IHJldHVybiB9CiAgICBpZiAoLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRFKSkgewogICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdmaWxlc19jaGFuZ2VkJyAnVGhlIHN0ZXBzIGZpbGUgb2YgdGhpcyBvcGVyYXRpb24gaXMgbWlzc2luZyBvciB3YXMgY2hhbmdlZC4gTm90aGluZyB3YXMgc3RhcnRlZC4nCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kRS5kaXJlY3Rpb24gLWVxICdyb2xsYmFjaycpIHsgU3RlcC1Sb2xsYmFjayAkRTsgcmV0dXJuIH0KICAgICR0b2RvID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCR0b2RvLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdzdWNjZWVkZWQnOyByZXR1cm4gfQogICAgJHN0ZXAgPSAkdG9kb1swXQogICAgc3dpdGNoIChbc3RyaW5nXSRzdGVwLnN0YXRlKSB7CiAgICAgICAgJ3BlbmRpbmcnIHsgU3RhcnQtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgJ3J1bm5pbmcnIHsgV2F0Y2gtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgZGVmYXVsdCB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdydW5uZXJfc3RvcHBlZCcgJ0Egc3RlcCB3YXMgbGVmdCBpbiBhbiB1bmNsZWFyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIC0tLS0gaG91c2VrZWVwaW5nOiB0b21ic3RvbmVzLCBvbGQgZmlsZXMsIGEgaG9sZCB3aG9zZSBlbnRyeSBpcyBnb25lIC0tLS0KZnVuY3Rpb24gSW52b2tlLVBydW5pbmcgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRlbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRlLmVuZGVkQXQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZW5kZWQgLWFuZCAoJG5vdyAtICRlbmRlZCkuVG90YWxEYXlzIC1nZSAzMCkgewogICAgICAgICAgICAgICAgTmV3LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGlkKQogICAgICAgICAgICAgICAgU2V0LU9wVmFsdWUgKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKE5ldy1PcFRvbWJzdG9uZSAkZSkgLUNvbXByZXNzKQogICAgICAgICAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkaWQpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICAgICAkdCA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICR0ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkdCA9ICRudWxsIH0KICAgICAgICAgICAgJGVuZGVkID0gJG51bGwKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkdCkgeyAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHQgJ2VuZGVkQXQnKSB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzY1KSB7IFJlbW92ZS1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpIC1hbmQgW3N0cmluZ10kZS5zdGF0ZSAtbmUgJ2ludGVycnVwdGVkJykpIHsgUmVtb3ZlLUhvc3RIb2xkICRpZCB9CiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgU3RlcHMgZmlsZXMgYW5kIG9sZGVyIHJ1bm5lciBmaWxlcyB0aGF0IG5vIG9wZW4gZW50cnkgYW5kIG5vIHRhc2sgbmFtZXMgYXJlIHJlbW92ZWQgKG9ubHkgdGhyb3VnaCBSZW1vdmUtT3duRmlsZSkuCmZ1bmN0aW9uIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzKFtzdHJpbmdbXV0kS2VlcFN0ZXBzKSB7CiAgICAkZGlyID0gR2V0LVJ1bm5lckZvbGRlcgogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZGlyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lIC1tYXRjaCAnXmh2cnVuLShbMC05YS1mXXs4fSlcLnBzMSQnKSB7CiAgICAgICAgICAgIGlmICgkZi5OYW1lIC1uZSAoJ2h2cnVuLScgKyAoW3N0cmluZ10kSHZSdW5TaGEpLlN1YnN0cmluZygwLCA4KSArICcucHMxJykpIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfSBlbHNlaWYgKCRmLk5hbWUgLW1hdGNoICctc3RlcHMtKFswLTlhLWZdezh9KVwucHNtMSQnKSB7CiAgICAgICAgICAgIGlmIChAKCRLZWVwU3RlcHMpIC1ub3Rjb250YWlucyAkTWF0Y2hlc1sxXSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICAgICB9CiAgICB9Cn0KIyBOb3RoaW5nIG9mIG91cnMgaXMga2VwdCBvbmNlIHRoZSBhZ2VudCBpcyBnb25lIGFuZCBub3RoaW5nIGlzIG9wZW46IHRoZSB0YXNrcywgdGhlIGZpbGVzLCB0aGUgam91cm5hbCwgdGhlIGhvbGRzLgpmdW5jdGlvbiBJbnZva2UtU2VsZkNsZWFuIHsKICAgIGlmICgkbnVsbCAtbmUgKEdldC1TZXJ2aWNlIC1OYW1lIEVhc3lSTU1BZ2VudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAjIEEgdHJ1c3QgdGhhdCBoYXMgbm90IGVuZGVkIGlzIHN0aWxsIHRvIGJlIHRha2VuIGJhY2sgYnkgaXRzIG93biB0YXNrIChBRFItMDExNSBzZWN0aW9uIDIuMyksIHdoaWNoIG5lZWRzIGl0cyByZWNvcmQuCiAgICBpZiAoQChHZXQtT3BTdWJLZXlOYW1lcyAnVHJ1c3QnKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUgLWFuZCAoKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIH0KICAgIGZvcmVhY2ggKCR0IGluIEAoR2V0LVNjaGVkdWxlZFRhc2sgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5UYXNrTmFtZS5TdGFydHNXaXRoKCdFYXN5Uk1NIEh5cGVyLVYgJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSB9KSkgeyBSZW1vdmUtV29ya1Rhc2sgJHQuVGFza05hbWUgfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAoR2V0LVJ1bm5lckZvbGRlcikKICAgIFJlbW92ZS1PcFJlZ2lzdHJ5CiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIHRoZSBsb29wIC0tLS0KZnVuY3Rpb24gV3JpdGUtUnVubmVySW5mbyB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgICAgICAkaW5mbyA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwaWQgPSAkUElEOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBodnJ1blNoYSA9IFtzdHJpbmddJEh2UnVuU2hhOyBqb3VybmFsVmVyc2lvbiA9IDEgfQogICAgICAgIFNldC1PcFZhbHVlICcnICdSdW5uZXInIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGluZm8gLUNvbXByZXNzKQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgT25lIHBhc3M6IGV2ZXJ5IG9wZW4gZW50cnkgZ2V0cyBvbmUgc3RlcCBvZiB3b3JrLiBSZXR1cm5zIGhvdyBtYW55IGVudHJpZXMgYXJlIG9wZW4gKHJ1bm5pbmcsIG9yIHdhaXRpbmcgdG8gYmUgYWNrbm93bGVkZ2VkKS4KZnVuY3Rpb24gSW52b2tlLVJ1bm5lclBhc3MoJFNlZW4pIHsKICAgICRvcGVuID0gMAogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUpIHsgY29udGludWUgfQogICAgICAgIGlmICgkU2Vlbi5Db250YWluc0tleSgkaWQpIC1hbmQgW2ludF0kZS5yZXZpc2lvbiAtbHQgW2ludF0kU2VlblskaWRdKSB7CiAgICAgICAgICAgIGlmIChHZXQtRW50cnlPcGVuICRlKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnam91cm5hbF9yb2xsZWRfYmFjaycgJ1RoZSByZWNvcmQgb2YgdGhpcyBvcGVyYXRpb24gd2VudCBiYWNrIHRvIGFuIGVhcmxpZXIgc3RhdGUuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgICRTZWVuWyRpZF0gPSBbaW50XSRlLnJldmlzaW9uCiAgICAgICAgaWYgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb3BlbisrCiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICB0cnkgeyBTdGVwLU9wRW50cnkgJGUgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkICRpZCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRvcGVuCn0KZnVuY3Rpb24gSW52b2tlLVJ1bm5lckJvZHkgewogICAgV3JpdGUtUnVubmVySW5mbwogICAgSW52b2tlLVN0YXJ0dXBTY2FuCiAgICAkbnVsbCA9IFdhaXQtSHlwZXJWU2VydmljZXMKICAgICRzZWVuID0gQHt9CiAgICAkaWRsZSA9IDAKICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJG9wZW4gPSBJbnZva2UtUnVubmVyUGFzcyAkc2VlbgogICAgICAgIGlmICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gJGxhc3RQcnVuZSkuVG90YWxNaW51dGVzIC1nZSA2MCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICAka2VlcCA9IEAoKQogICAgICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgJGtlZXAgKz0gKFtzdHJpbmddJGUuc3RlcHNTaGEpLlN1YnN0cmluZygwLCBbbWF0aF06Ok1pbig4LCAoW3N0cmluZ10kZS5zdGVwc1NoYSkuTGVuZ3RoKSkgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzICRrZWVwCiAgICAgICAgICAgICRsYXN0UHJ1bmUgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICB9CiAgICAgICAgaWYgKCRvcGVuIC1ndCAwKSB7ICRpZGxlID0gMCB9IGVsc2UgeyAkaWRsZSArPSAoR2V0LVJ1bm5lclNlY29uZHMpIH0KICAgICAgICBpZiAoJGlkbGUgLWdlIDMwKSB7CiAgICAgICAgICAgIEludm9rZS1QcnVuaW5nCiAgICAgICAgICAgIGlmIChJbnZva2UtU2VsZkNsZWFuKSB7IHJldHVybiB9CiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyAoR2V0LVJ1bm5lclNlY29uZHMpCiAgICB9Cn0KZnVuY3Rpb24gSW52b2tlLU9wUnVubmVyIHsKICAgICRteCA9IE5ldy1OYW1lZE11dGV4ICdHbG9iYWxcRWFzeVJNTS1IeXBlclYtUnVubmVyJwogICAgJGdvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGdvdCA9ICRteC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGdvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRnb3QpIHsgJG14LkRpc3Bvc2UoKTsgcmV0dXJuIH0KICAgIHRyeSB7CiAgICAgICAgdHJ5IHsgSW52b2tlLVJ1bm5lckJvZHkgfSBjYXRjaCB7CiAgICAgICAgICAgICMgVGhlIGxvb3AncyBvd24gZmFpbHVyZSBpcyBrZXB0IGZvciB3aG9ldmVyIGxvb2tzLCBhbmQgdGhlIG5leHQgc3RhcnQgb2YgdGhlIHJ1bm5lciBiZWdpbnMgd2l0aCB0aGUgc3RhcnR1cCBzY2FuLgogICAgICAgICAgICB0cnkgeyBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyRXJyb3InICgoR2V0LU5vd1RleHQpICsgJyAnICsgW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7CiAgICAgICAgdHJ5IHsgJG14LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkbXguRGlzcG9zZSgpCiAgICB9Cn0KIyBXaGF0IHRoZSB0YXNrJ3MgY29tbWFuZCBzZXQgKEh2IHZhcmlhYmxlcykgc2F5cyB0byBkbzogdGhlIHJ1bm5lciwgb3Igb25lIHdvcmsgdGFzay4KZnVuY3Rpb24gU3RhcnQtSHZFbnRyeSB7CiAgICAkbW9kZSA9IEdldC1WYXJpYWJsZSAtTmFtZSBIdk1vZGUgLVZhbHVlT25seSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKFtzdHJpbmddJG1vZGUgLWVxICd3b3JrJykgewogICAgICAgIEludm9rZS1PcFdvcmsgKFtzdHJpbmddKEdldC1WYXJpYWJsZSAtTmFtZSBIdk9wIC1WYWx1ZU9ubHkpKSAoW2ludF0oR2V0LVZhcmlhYmxlIC1OYW1lIEh2U3RlcCAtVmFsdWVPbmx5KSkKICAgICAgICByZXR1cm4KICAgIH0KICAgIEludm9rZS1PcFJ1bm5lcgp9CgpTdGFydC1IdkVudHJ5Cg=='))
$HvRunSha = '213c2a12ebd7bafa8d8ef6e5cd7d4eb38cc9e61d1e0cd3a5d35b60cb30161156'
$HvStepsPrefix = 'transfer'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1UOiB0aGUgc3RlcHMgb2YgdGhlIHRyYW5zZmVyIHBhY2thZ2UncyBvcGVyYXRpb25zIChBRFItMDA5OSBzZWN0aW9uIDFiLjU7IGNvbnRyYWN0IHNlY3Rpb24gNi42KS4gVGhlIHJ1bm5lciBpbXBvcnRzIHRoaXMgZmlsZSBieSBpdHMgU0hBLTI1NiBhbmQgY2FsbHMKIyBJbnZva2UtU3RlcC08a2luZD4tPHN0ZXA+LCBUZXN0LVN0ZXAtLi4uLCBVbmRvLTxyb2xsYmFjaz4gYW5kIEdldC1TYWZlLTxraW5kPi4gSXQgcnVucyBhcyBTWVNURU0gaW4gdGhlIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSBwYXJhbWV0ZXIuCgojID09PT0gcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmVzIChXUC1UKTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIFRoZSBzdGVwcyBmaWxlIHJ1bnMgaW4gdGhlIHJ1bm5lciwgd2hlcmUgdGhlcmUgaXMgbm8gJHAsIHNvIG5vdGhpbmcgaGVyZSByZWFkcyBhIHBhcmFtZXRlcjogZXZlcnkgdmFsdWUgY29tZXMgaW4gYXMgYW4gYXJndW1lbnQuCmZ1bmN0aW9uIENvbnZlcnRUby1UeENpbVRleHQoJEluc3RhbmNlKSB7CiAgICAkc2VyID0gW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLlNlcmlhbGl6YXRpb24uQ2ltU2VyaWFsaXplcl06OkNyZWF0ZSgpCiAgICAkYnl0ZXMgPSAkc2VyLlNlcmlhbGl6ZSgkSW5zdGFuY2UsIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5TZXJpYWxpemF0aW9uLkluc3RhbmNlU2VyaWFsaXphdGlvbk9wdGlvbnNdOjpOb25lKQogICAgcmV0dXJuIFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVuaWNvZGUuR2V0U3RyaW5nKCRieXRlcykKfQpmdW5jdGlvbiBHZXQtVHhTZXJ2aWNlIHsKICAgIHJldHVybiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1hbmFnZW1lbnRTZXJ2aWNlKVswXQp9CiMgVGhlIHN5c3RlbSBvZiBhIGNsYXNzIChNc3ZtX0NvbXB1dGVyU3lzdGVtLCBvciBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBmb3IgYSBwbGFubmVkIFZNKSB3aG9zZSBuYW1lIGlzIHRoaXMgSUQsIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtVHhTeXN0ZW0oW3N0cmluZ10kSWQsIFtzdHJpbmddJENsYXNzKSB7CiAgICAkd2FudCA9ICRJZC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgJENsYXNzKSkgewogICAgICAgIGlmICgoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICR3YW50KSB7IHJldHVybiAkcyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhKb2JJZCgkUmVzdWx0KSB7CiAgICAkam9iID0gR2V0LVByb3AgJFJlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1lcSAkam9iKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10oR2V0LVByb3AgJGpvYiAnSW5zdGFuY2VJRCcpCn0KIyBUaGUgZXJyb3JzIGEgZmFpbGVkIG9yIHdhcm5lZCBqb2IgbGlzdHMgKEdldEVycm9yRXgpOiB7Y29kZSwgbWVzc2FnZSwgc291cmNlfS4gY29kZSBpcyBIeXBlci1WJ3Mgb3duIG1lc3NhZ2UgbnVtYmVyLgpmdW5jdGlvbiBHZXQtVHhKb2JJdGVtcygkSm9iKSB7CiAgICAkaXRlbXMgPSBAKCkKICAgIHRyeSB7CiAgICAgICAgJGUgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkSm9iIC1NZXRob2ROYW1lIEdldEVycm9yRXggLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBmb3JlYWNoICgkdCBpbiBAKCRlLkVycm9ycykpIHsKICAgICAgICAgICAgJHggPSBbeG1sXShbc3RyaW5nXSR0KQogICAgICAgICAgICAkY29kZSA9IDAKICAgICAgICAgICAgJG1zZyA9ICcnCiAgICAgICAgICAgICRzcmMgPSAnJwogICAgICAgICAgICBmb3JlYWNoICgkcHIgaW4gQCgkeC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICR2ID0gJycKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHByLlBTT2JqZWN0LlByb3BlcnRpZXNbJ1ZBTFVFJ10pIHsgJHYgPSBbc3RyaW5nXSRwci5WQUxVRSB9CiAgICAgICAgICAgICAgICAkbiA9IFtzdHJpbmddJHByLk5BTUUKICAgICAgICAgICAgICAgIGlmICgkbiAtZXEgJ01lc3NhZ2VJRCcpIHsgJG0gPSAwOyBpZiAoW2ludF06OlRyeVBhcnNlKCR2LCBbcmVmXSRtKSkgeyAkY29kZSA9ICRtIH0gfQogICAgICAgICAgICAgICAgZWxzZWlmICgkbiAtZXEgJ01lc3NhZ2UnKSB7ICRtc2cgPSAkdiB9CiAgICAgICAgICAgICAgICBlbHNlaWYgKCRuIC1lcSAnRXJyb3JTb3VyY2UnKSB7ICRzcmMgPSAkdiB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgJGl0ZW1zICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGNvZGU7IG1lc3NhZ2UgPSAkbXNnOyBzb3VyY2UgPSAkc3JjIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICByZXR1cm4gQCgkaXRlbXMpCn0KIyBXYWl0cyBhdCBtb3N0ICRTZWNvbmRzIGZvciBhIGpvYiB0aGF0IGEgQ0lNIG1ldGhvZCBzdGFydGVkLCByZWFkIGJ5IGl0cyBJRC4gSXQgb25seSB3YXRjaGVzOiBub3RoaW5nIGhlcmUgY2FuY2VscyBhIGpvYi4KIyB7ZG9uZSwgc3RhdGUsIGVycm9yQ29kZSwgdGV4dCwgaXRlbXN9OiBkb25lIGlzIGZhbHNlIHdoZW4gdGhlIGpvYiBpcyBzdGlsbCBnb2luZyBvciBjYW4gbm8gbG9uZ2VyIGJlIGZvdW5kLgpmdW5jdGlvbiBXYWl0LVR4Sm9iKFtzdHJpbmddJEpvYklkLCBbaW50XSRTZWNvbmRzKSB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkU2Vjb25kcykKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRqID0gR2V0LUpvYkJ5SWQgJEpvYklkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gMDsgZXJyb3JDb2RlID0gMDsgdGV4dCA9ICcnOyBpdGVtcyA9IEAoKSB9IH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkpIHsKICAgICAgICAgICAgJGl0ZW1zID0gQCgpCiAgICAgICAgICAgIGlmICgkc3RhdGUgLW5lIDcpIHsgJGl0ZW1zID0gQChHZXQtVHhKb2JJdGVtcyAkaikgfQogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkdHJ1ZTsgc3RhdGUgPSAkc3RhdGU7IGVycm9yQ29kZSA9IFtpbnRdJGouRXJyb3JDb2RlOyB0ZXh0ID0gW3N0cmluZ10kai5FcnJvckRlc2NyaXB0aW9uOyBpdGVtcyA9ICRpdGVtcyB9CiAgICAgICAgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICR1bnRpbCkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gJHN0YXRlOyBlcnJvckNvZGUgPSAwOyB0ZXh0ID0gJyc7IGl0ZW1zID0gQCgpIH0gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KIyBUaGUgYW5zd2VyIG9mIGEgQ0lNIG1ldGhvZCB0aGF0IG11c3QgZmluaXNoIHdpdGhpbiAkU2Vjb25kczogMCBvciBhIGpvYiB0aGF0IGVuZGVkIHdlbGwgaXMgJG51bGw7IGFueXRoaW5nIGVsc2UgaXMgdGhlIHdhaXQncyByZXN1bHQuCmZ1bmN0aW9uIENvbXBsZXRlLVR4Q2FsbCgkUmVzdWx0LCBbaW50XSRTZWNvbmRzKSB7CiAgICAkcnYgPSBbaW50XSRSZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9CiAgICAkdyA9IFdhaXQtVHhKb2IgKEdldC1UeEpvYklkICRSZXN1bHQpICRTZWNvbmRzCiAgICBpZiAoJHcuZG9uZSAtYW5kICR3LnN0YXRlIC1lcSA3KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJHcKfQpmdW5jdGlvbiBHZXQtVHhTZXR0aW5ncygkUGxhbm5lZCkgewogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkUGxhbm5lZCAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEpKSB7IHJldHVybiAkcyB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhQYXJ0cygkU2V0dGluZ3MsIFtzdHJpbmddJENsYXNzKSB7CiAgICByZXR1cm4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkU2V0dGluZ3MgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgJENsYXNzKQp9CiMgQ2hhbmdlcyBvbmUgcmVzb3VyY2Ugc2V0dGluZyBvZiBhIHBsYW5uZWQgVk0gKGEgZGlzaydzIGZpbGUsIGFuIGFkYXB0ZXIncyBzd2l0Y2gpIGFuZCB3YWl0cyBmb3IgSHlwZXItViB0byBmaW5pc2guCmZ1bmN0aW9uIFNldC1UeFJlc291cmNlKCRJbnN0YW5jZSkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgTW9kaWZ5UmVzb3VyY2VTZXR0aW5ncyAtQXJndW1lbnRzIEB7IFJlc291cmNlU2V0dGluZ3MgPSBAKENvbnZlcnRUby1UeENpbVRleHQgJEluc3RhbmNlKSB9IC1FcnJvckFjdGlvbiBTdG9wCiAgICAkdyA9IENvbXBsZXRlLVR4Q2FsbCAkciA2MAogICAgaWYgKCRudWxsIC1uZSAkdykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBjb3VsZCBub3QgY2hhbmdlIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZS4nIH0KfQojIERlc3Ryb3lzIGEgcGxhbm5lZCBWTSBieSBpdHMgSUQ6IG9ubHkgYSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBpcyBldmVyIGxvb2tlZCBhdCwgbmV2ZXIgYSByZWdpc3RlcmVkIFZNLiBUcnVlIHdoZW4gaXQgaXMgZ29uZS4KZnVuY3Rpb24gUmVtb3ZlLVR4UGxhbm5lZChbc3RyaW5nXSRJZCkgewogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkSWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBEZXN0cm95U3lzdGVtIC1Bcmd1bWVudHMgQHsgQWZmZWN0ZWRTeXN0ZW0gPSAkc3lzIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDYwCiAgICByZXR1cm4gKCRudWxsIC1lcSAkdykKfQpmdW5jdGlvbiBUZXN0LVR4SW5zaWRlKFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJFJvb3QpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRSb290KSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmdWxsID0gJycKICAgICRiYXNlID0gJycKICAgIHRyeSB7CiAgICAgICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkUGF0aCkKICAgICAgICAkYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRSb290KS5UcmltRW5kKCdcJykgKyAnXCcKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkZnVsbC5TdGFydHNXaXRoKCRiYXNlLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKQp9CiMgV2h5IGEgZm9sZGVyIG9uIGEgY2x1c3RlciBzaGFyZWQgdm9sdW1lIGNhbm5vdCBiZSB1c2VkICgnJyB3aGVuIGl0IGNhbikuIEV2ZXJ5IHN1Y2ggdm9sdW1lIGlzIGEgbW91bnQgcG9pbnQsIHNvIEdldC1QYXRoUmVhc29uIHJlZnVzZXMKIyBpdHMgcGF0aHM6IHRoZXNlIGFyZSB0aGUgc2FtZSBydWxlcyBmb3Igd2hhdCBpcyBiZWxvdyB0aGUgdm9sdW1lJ3Mgb3duIGZvbGRlciwgd2hpY2ggVGVzdC1Dc3ZQYXRoIChjbHVzdGVyIHBhY2thZ2UpIGhhcyBuYW1lZC4KZnVuY3Rpb24gR2V0LUNzdlBhdGhSZWFzb24oW3N0cmluZ10kUGF0aCwgW3N0cmluZ10kVm9sdW1lKSB7CiAgICAkcm9vdCA9ICRWb2x1bWUuVHJpbUVuZCgnXCcpCiAgICBpZiAoLW5vdCAoVGVzdC1UeEluc2lkZSAkcm9vdCAoSm9pbi1QYXRoIChbU3lzdGVtLklPLlBhdGhdOjpHZXRQYXRoUm9vdChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpKSAnQ2x1c3RlclN0b3JhZ2UnKSkpIHsgcmV0dXJuICdUaGF0IGlzIG5vdCBhIGNsdXN0ZXIgc2hhcmVkIHZvbHVtZS4nIH0KICAgIGlmICgtbm90IChUZXN0LVR4SW5zaWRlICRQYXRoICRyb290KSkgeyByZXR1cm4gJ1BpY2sgYSBmb2xkZXIgYmVsb3cgdGhlIGNsdXN0ZXIgc2hhcmVkIHZvbHVtZSwgbm90IHRoZSB2b2x1bWUgaXRzZWxmLicgfQogICAgaWYgKCRQYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJFBhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRQYXRoKS5UcmltRW5kKCdcJykKICAgICR3YWxrID0gJHJvb3QKICAgIGZvcmVhY2ggKCRzZWcgaW4gJGZ1bGwuU3Vic3RyaW5nKCRyb290Lkxlbmd0aCkuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpKSB7CiAgICAgICAgaWYgKCRzZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgIGlmICgkc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICAgICAgaWYgKCRzZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICAkd2FsayA9IEpvaW4tUGF0aCAkd2FsayAkc2VnCiAgICAgICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJHdhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1uZSAkaXRlbSAtYW5kIChbaW50XSRpdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBXaGF0IGEgcGxhbm5lZCBWTSBhdHRhY2hlczoge3NldHRpbmcsIGtpbmQsIHBhdGh9LiBraW5kIGlzIGRpc2sgKGEgdmlydHVhbCBoYXJkIGRpc2spLCBwYXNzdGhyb3VnaCAoYSBwaHlzaWNhbCBkaXNrKSBvciByZW1vdmFibGUgKGEgRFZEIG9yIGZsb3BweSBpbWFnZSkuCmZ1bmN0aW9uIEdldC1UeERpc2tzKCRTZXR0aW5ncykgewogICAgJHJvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LVR4UGFydHMgJFNldHRpbmdzICdNc3ZtX1N0b3JhZ2VBbGxvY2F0aW9uU2V0dGluZ0RhdGEnKSkgewogICAgICAgICRzdWIgPSBbc3RyaW5nXSRkLlJlc291cmNlU3ViVHlwZQogICAgICAgICRwYXRoID0gJycKICAgICAgICAkaHIgPSBAKCRkLkhvc3RSZXNvdXJjZSkKICAgICAgICBpZiAoJGhyLkNvdW50IC1ndCAwIC1hbmQgJG51bGwgLW5lICRoclswXSkgeyAkcGF0aCA9IFtzdHJpbmddJGhyWzBdIH0KICAgICAgICAka2luZCA9ICdyZW1vdmFibGUnCiAgICAgICAgaWYgKCRzdWIuSW5kZXhPZignVmlydHVhbCBIYXJkIERpc2snLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtZ2UgMCkgeyAka2luZCA9ICdkaXNrJyB9CiAgICAgICAgZWxzZWlmICgkc3ViLkluZGV4T2YoJ1BoeXNpY2FsIERpc2snLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtZ2UgMCkgeyAka2luZCA9ICdwYXNzdGhyb3VnaCcgfQogICAgICAgICRyb3dzICs9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXR0aW5nID0gJGQ7IGtpbmQgPSAka2luZDsgcGF0aCA9ICRwYXRoIH0KICAgIH0KICAgIHJldHVybiBAKCRyb3dzKQp9CiMgQSBkaXNrIGZpbGUgYW4gZXhwb3J0IG1hZGU6IGluIHRoZSBmb2xkZXIncyAiVmlydHVhbCBIYXJkIERpc2tzIiwgb3IgdGhlIG9uZSBmaWxlIG9mIHRoYXQgbmFtZSBhbnl3aGVyZSB1bmRlciB0aGUgZm9sZGVyLgpmdW5jdGlvbiBGaW5kLVR4RGlza0ZpbGUoW3N0cmluZ10kUm9vdCwgW3N0cmluZ10kTmFtZSkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCROYW1lKSkgeyByZXR1cm4gJycgfQogICAgJGRpcmVjdCA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoICRSb290ICdWaXJ0dWFsIEhhcmQgRGlza3MnKSAkTmFtZQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGRpcmVjdCAtUGF0aFR5cGUgTGVhZikgeyByZXR1cm4gJGRpcmVjdCB9CiAgICAkZm91bmQgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRSb290IC1SZWN1cnNlIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uTmFtZS5FcXVhbHMoJE5hbWUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pCiAgICBpZiAoJGZvdW5kLkNvdW50IC1lcSAxKSB7IHJldHVybiBbc3RyaW5nXSRmb3VuZFswXS5GdWxsTmFtZSB9CiAgICByZXR1cm4gJycKfQojIEFub3RoZXIgVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiB0aGF0IHVzZXMgdGhlIGZpbGUgKCdpbl91c2UnKSwgbm90IGNvdW50aW5nIHRoZSBwbGFubmVkIFZNIGl0c2VsZjsgJycgd2hlbiBub25lIGRvZXMuCmZ1bmN0aW9uIEdldC1UeE90aGVyVXNlKCRGdSwgW3N0cmluZ10kUGF0aCwgW3N0cmluZ10kUGxhbm5lZElkKSB7CiAgICAkYyA9ICRQYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRrZXkgaW4gQCgkRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICAkciA9ICRGdS5Sb290c1ska2V5XQogICAgICAgIGlmIChbc3RyaW5nXSRyLmtpbmQgLWVxICdwbGFubmVkJyAtYW5kIFtzdHJpbmddJHIub3duZXIgLWVxICRQbGFubmVkSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgka2V5IC1lcSAkYykgeyByZXR1cm4gJ2luX3VzZScgfQogICAgfQogICAgaWYgKCRGdS5EaXNrLkZpbGVzLkNvbnRhaW5zS2V5KCRjKSkgeyByZXR1cm4gJ2luX3VzZScgfQogICAgcmV0dXJuICcnCn0KIyBXaGVyZSBlYWNoIGZpbGUgdGhlIHBsYW5uZWQgVk0gbmFtZXMgcmVhbGx5IGlzLiBBbiBleHBvcnQga2VlcHMgdGhlIGRpc2tzJyBvbGQsIGFic29sdXRlIHBhdGhzIGluIGl0cyBjb25maWd1cmF0aW9uLCBzbyBhIGRpc2sgaXMKIyB0YWtlbiBmcm9tIHRoZSBpbXBvcnQgZm9sZGVyICh0aGUgY29weSB0aGUgZXhwb3J0IG1hZGUpLCBuZXZlciBmcm9tIHdoZXJlIHRoZSBvbGQgVk0ga2VwdCBpdC4gRXZlcnkgZGlzayBtdXN0IGVuZCB1cCBpbnNpZGUgdGhlCiMgZm9sZGVyLCBiZSBhIHZpcnR1YWwgaGFyZCBkaXNrIGZpbGUsIHBhc3MgdGhlIHBhdGggcnVsZXMgYW5kIGJlIG5vIG90aGVyIFZNJ3MuIEEgRFZEIG9yIGZsb3BweSBpbWFnZSBvdXRzaWRlIHRoZSBmb2xkZXIgaXMgZWplY3RlZC4KIyBSZXR1cm5zIHJvd3Mge2tpbmQsIG5hbWUsIHBhdGgsIHN0YXRlfTsgc3RhdGUgaXMgb2ssIHJlcG9pbnRlZCwgZWplY3RlZCwgbWlzc2luZywgb3V0c2lkZSwgaW5fdXNlLCBub3RfYV9kaXNrIG9yIHBhc3N0aHJvdWdoLgojICRBcHBseSB3cml0ZXMgdGhlIHJlcG9pbnRzIGFuZCBlamVjdHMgKE1vZGlmeVJlc291cmNlU2V0dGluZ3Mgb24gdGhlIHBsYW5uZWQgVk0pOyBub3RoaW5nIGVsc2UgY2hhbmdlcy4KZnVuY3Rpb24gUmVzb2x2ZS1UeERpc2tzKCRTZXR0aW5ncywgW3N0cmluZ10kUm9vdCwgJEZ1LCBbc3RyaW5nXSRQbGFubmVkSWQsIFtib29sXSRBcHBseSkgewogICAgJG91dCA9IEAoKQogICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtVHhEaXNrcyAkU2V0dGluZ3MpKSB7CiAgICAgICAgJG5hbWUgPSAnJwogICAgICAgIGlmICgkZC5wYXRoIC1uZSAnJykgeyAkbmFtZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRkLnBhdGgpIH0KICAgICAgICAkc3RhdGUgPSAnb2snCiAgICAgICAgJHdhbnQgPSAkZC5wYXRoCiAgICAgICAgaWYgKCRkLmtpbmQgLWVxICdwYXNzdGhyb3VnaCcpIHsKICAgICAgICAgICAgJHN0YXRlID0gJ3Bhc3N0aHJvdWdoJwogICAgICAgIH0gZWxzZWlmICgkZC5raW5kIC1lcSAncmVtb3ZhYmxlJykgewogICAgICAgICAgICBpZiAoJGQucGF0aCAtbmUgJycgLWFuZCAtbm90ICgoVGVzdC1UeEluc2lkZSAkZC5wYXRoICRSb290KSAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRkLnBhdGggLVBhdGhUeXBlIExlYWYpKSkgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ2VqZWN0ZWQnCiAgICAgICAgICAgICAgICBpZiAoJEFwcGx5KSB7ICRkLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgpOyBTZXQtVHhSZXNvdXJjZSAkZC5zZXR0aW5nIH0KICAgICAgICAgICAgfQogICAgICAgIH0gZWxzZSB7CiAgICAgICAgICAgICR3YW50ID0gJycKICAgICAgICAgICAgaWYgKCRkLnBhdGggLW5lICcnIC1hbmQgKFRlc3QtVHhJbnNpZGUgJGQucGF0aCAkUm9vdCkgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZC5wYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyAkd2FudCA9ICRkLnBhdGggfSBlbHNlIHsgJHdhbnQgPSBGaW5kLVR4RGlza0ZpbGUgJFJvb3QgJG5hbWUgfQogICAgICAgICAgICBpZiAoJHdhbnQgLWVxICcnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnb3V0c2lkZScKICAgICAgICAgICAgICAgIGlmICgkZC5wYXRoIC1uZSAnJyAtYW5kIChUZXN0LVR4SW5zaWRlICRkLnBhdGggJFJvb3QpKSB7ICRzdGF0ZSA9ICdtaXNzaW5nJyB9CiAgICAgICAgICAgIH0gZWxzZWlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJHdhbnQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtbm90bWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnbm90X2FfZGlzaycKICAgICAgICAgICAgfSBlbHNlaWYgKChHZXQtUGF0aFJlYXNvbiAkd2FudCkgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnb3V0c2lkZScKICAgICAgICAgICAgfSBlbHNlaWYgKChHZXQtVHhPdGhlclVzZSAkRnUgJHdhbnQgJFBsYW5uZWRJZCkgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAnaW5fdXNlJwogICAgICAgICAgICB9IGVsc2VpZiAoLW5vdCAkd2FudC5FcXVhbHMoJGQucGF0aCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgICAgICRzdGF0ZSA9ICdyZXBvaW50ZWQnCiAgICAgICAgICAgICAgICBpZiAoJEFwcGx5KSB7ICRkLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgkd2FudCk7IFNldC1UeFJlc291cmNlICRkLnNldHRpbmcgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRvdXQgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGtpbmQgPSAkZC5raW5kOyBuYW1lID0gJG5hbWU7IHBhdGggPSAkd2FudDsgc3RhdGUgPSAkc3RhdGUgfQogICAgfQogICAgcmV0dXJuIEAoJG91dCkKfQojIFRoZSBhZGFwdGVycyBvZiBhIHBsYW5uZWQgVk06IHtzZXR0aW5nLCBuYW1lLCBzd2l0Y2hJZH07IHN3aXRjaElkIGlzIHRoZSBHVUlEIG9mIHRoZSBzd2l0Y2ggdGhlIGFkYXB0ZXIgd2FzIGNvbm5lY3RlZCB0bywgb3IgJycuCmZ1bmN0aW9uIEdldC1UeEFkYXB0ZXJzKCRTZXR0aW5ncykgewogICAgJHJvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRuIGluIEAoR2V0LVR4UGFydHMgJFNldHRpbmdzICdNc3ZtX0V0aGVybmV0UG9ydEFsbG9jYXRpb25TZXR0aW5nRGF0YScpKSB7CiAgICAgICAgJGhyID0gQCgkbi5Ib3N0UmVzb3VyY2UpCiAgICAgICAgJHJlZiA9ICcnCiAgICAgICAgaWYgKCRoci5Db3VudCAtZ3QgMCAtYW5kICRudWxsIC1uZSAkaHJbMF0pIHsgJHJlZiA9IFtzdHJpbmddJGhyWzBdIH0KICAgICAgICAkc2lkID0gJycKICAgICAgICAkbSA9IFtyZWdleF06Ok1hdGNoKCRyZWYsICdOYW1lPSIoWzAtOUEtRmEtZl17OH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17MTJ9KSInKQogICAgICAgIGlmICgkbS5TdWNjZXNzKSB7ICRzaWQgPSAkbS5Hcm91cHNbMV0uVmFsdWUuVG9Mb3dlckludmFyaWFudCgpIH0KICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdQHsgc2V0dGluZyA9ICRuOyBuYW1lID0gW3N0cmluZ10kbi5FbGVtZW50TmFtZTsgc3dpdGNoSWQgPSAkc2lkIH0KICAgIH0KICAgIHJldHVybiBAKCRyb3dzKQp9CmZ1bmN0aW9uIEdldC1UeFN3aXRjaElkcyB7CiAgICAkc2V0ID0gQHt9CiAgICBmb3JlYWNoICgkcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbEV0aGVybmV0U3dpdGNoKSkgeyAkc2V0Wyhbc3RyaW5nXSRzLk5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkdHJ1ZSB9CiAgICByZXR1cm4gJHNldAp9CmZ1bmN0aW9uIEdldC1UeFN3aXRjaFJlZihbc3RyaW5nXSRTd2l0Y2hJZCkgewogICAgcmV0dXJuICgnXFwnICsgW0Vudmlyb25tZW50XTo6TWFjaGluZU5hbWUgKyAnXHJvb3RcdmlydHVhbGl6YXRpb25cdjI6TXN2bV9WaXJ0dWFsRXRoZXJuZXRTd2l0Y2guQ3JlYXRpb25DbGFzc05hbWU9Ik1zdm1fVmlydHVhbEV0aGVybmV0U3dpdGNoIixOYW1lPSInICsgJFN3aXRjaElkLlRvVXBwZXJJbnZhcmlhbnQoKSArICciJykKfQojIEFuIGFkYXB0ZXIgd2hvc2Ugc3dpdGNoIGlzIG5vdCBvbiB0aGlzIGhvc3QgaXMgY29ubmVjdGVkIHRvICRTd2l0Y2hJZCwgb3IgbGVmdCBkaXNjb25uZWN0ZWQgd2hlbiB0aGF0IGlzICcnLiBSZXR1cm5zIHJvd3Mge25hbWUsIHN3aXRjaElkLCBzd2l0Y2hNaXNzaW5nfS4KZnVuY3Rpb24gU2V0LVR4QWRhcHRlcnMoJFNldHRpbmdzLCBbc3RyaW5nXSRTd2l0Y2hJZCwgW2Jvb2xdJEFwcGx5KSB7CiAgICAka25vd24gPSBHZXQtVHhTd2l0Y2hJZHMKICAgICRyb3dzID0gQCgpCiAgICBmb3JlYWNoICgkYSBpbiBAKEdldC1UeEFkYXB0ZXJzICRTZXR0aW5ncykpIHsKICAgICAgICAkbWlzc2luZyA9ICgkYS5zd2l0Y2hJZCAtbmUgJycgLWFuZCAtbm90ICRrbm93bi5Db250YWluc0tleSgkYS5zd2l0Y2hJZCkpCiAgICAgICAgaWYgKCRtaXNzaW5nIC1hbmQgJEFwcGx5KSB7CiAgICAgICAgICAgICMgTGVmdCB3aXRoIG5vIHN3aXRjaCwgdGhlIGNvbm5lY3Rpb24gaXMgdHVybmVkIG9mZiB0b28gKEVuYWJsZWRTdGF0ZSAzLCBhcyBEaXNjb25uZWN0LVZNTmV0d29ya0FkYXB0ZXIgbGVhdmVzIGl0KTogYW4KICAgICAgICAgICAgIyBlbmFibGVkIGNvbm5lY3Rpb24gdG8gbm8gc3dpdGNoIGlzIG9uZSBIeXBlci1WIHJlZnVzZXMgdG8gcmVnaXN0ZXIgb24gYSBob3N0IHRoYXQgaGFzIG5vIHN3aXRjaCBhdCBhbGwuCiAgICAgICAgICAgIGlmICgkU3dpdGNoSWQgLW5lICcnKSB7ICRhLnNldHRpbmcuSG9zdFJlc291cmNlID0gQChHZXQtVHhTd2l0Y2hSZWYgJFN3aXRjaElkKTsgJGEuc2V0dGluZy5FbmFibGVkU3RhdGUgPSBbdWludDE2XTIgfSBlbHNlIHsgJGEuc2V0dGluZy5Ib3N0UmVzb3VyY2UgPSBAKCk7ICRhLnNldHRpbmcuRW5hYmxlZFN0YXRlID0gW3VpbnQxNl0zIH0KICAgICAgICAgICAgU2V0LVR4UmVzb3VyY2UgJGEuc2V0dGluZwogICAgICAgIH0KICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgbmFtZSA9ICRhLm5hbWU7IHN3aXRjaElkID0gJGEuc3dpdGNoSWQ7IHN3aXRjaE1pc3NpbmcgPSAkbWlzc2luZyB9CiAgICB9CiAgICByZXR1cm4gQCgkcm93cykKfQojIEltcG9ydHMgYSBjb25maWd1cmF0aW9uIGZpbGUgYXMgYSBwbGFubmVkIFZNIChub3RoaW5nIGlzIHJlZ2lzdGVyZWQpLiAkTmV3SWQgYXNrcyBIeXBlci1WIGZvciBhIG5ldyBpZGVudGlmaWVyLiBSZXR1cm5zIHRoZSBwbGFubmVkCiMgc3lzdGVtLCBvciBzdG9wcyB3aXRoIHRoZSByZWZ1c2FsOyBhIHBsYW5uZWQgVk0gdGhhdCBIeXBlci1WIG1hZGUgYW5kIHRoaXMgY2Fubm90IG5hbWUgaXMgbmV2ZXIgbGVmdCB1bmtub3duOiB0aGUgY2FsbGVyIGpvdXJuYWxzIGZpcnN0LgpmdW5jdGlvbiBJbXBvcnQtVHhQbGFubmVkKFtzdHJpbmddJFZtY3gsIFtzdHJpbmddJFNuYXBzaG90cywgW2Jvb2xdJE5ld0lkKSB7CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBJbXBvcnRTeXN0ZW1EZWZpbml0aW9uIC1Bcmd1bWVudHMgQHsgU3lzdGVtRGVmaW5pdGlvbkZpbGUgPSAkVm1jeDsgU25hcHNob3RGb2xkZXIgPSAkU25hcHNob3RzOyBHZW5lcmF0ZU5ld1N5c3RlbUlkZW50aWZpZXIgPSAkTmV3SWQgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgJHcgPSBDb21wbGV0ZS1UeENhbGwgJHIgMTIwCiAgICBpZiAoJG51bGwgLW5lICR3KSB7CiAgICAgICAgJHdoeSA9IFtzdHJpbmddJHcudGV4dAogICAgICAgIGZvcmVhY2ggKCRpIGluIEAoJHcuaXRlbXMpKSB7CiAgICAgICAgICAgICRmaXJzdCA9IFtzdHJpbmddJGkubWVzc2FnZQogICAgICAgICAgICBpZiAoJGZpcnN0IC1uZSAnJykgeyAkd2h5ID0gJGZpcnN0OyBicmVhayB9CiAgICAgICAgfQogICAgICAgIGlmICgkd2h5IC1lcSAnJykgeyAkd2h5ID0gJ0h5cGVyLVYgY291bGQgbm90IHJlYWQgdGhhdCB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJHdoeQogICAgfQogICAgJHBsYW5uZWQgPSBHZXQtUHJvcCAkciAnSW1wb3J0ZWRTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRwbGFubmVkIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkcGxhbm5lZCAnTmFtZScpIC1lcSAnJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBkaWQgbm90IHNheSB3aGljaCBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpdCBtYWRlLicgfQogICAgJGZvdW5kID0gR2V0LVR4U3lzdGVtIChbc3RyaW5nXSRwbGFubmVkLk5hbWUpICdNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJGZvdW5kKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IHRoZXJlLicgfQogICAgcmV0dXJuICRmb3VuZAp9CiMgSHlwZXItVidzIG93biBjaGVjayBvZiBhIHBsYW5uZWQgVk06IHRoZSBwcm9ibGVtcyBpdCBsaXN0cywgYXMge2NvZGUsIG1lc3NhZ2UsIHNvdXJjZX07IG5vbmUgbWVhbnMgaXQgY2FuIGJlIHJlZ2lzdGVyZWQuCmZ1bmN0aW9uIFRlc3QtVHhQbGFubmVkKCRQbGFubmVkKSB7CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBWYWxpZGF0ZVBsYW5uZWRTeXN0ZW0gLUFyZ3VtZW50cyBAeyBQbGFubmVkU3lzdGVtID0gJFBsYW5uZWQgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgJHJ2ID0gW2ludF0kci5SZXR1cm5WYWx1ZQogICAgaWYgKCRydiAtZXEgMCkgeyByZXR1cm4gQCgpIH0KICAgIGlmICgkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9CiAgICAkdyA9IFdhaXQtVHhKb2IgKEdldC1UeEpvYklkICRyKSAxMjAKICAgIGlmICgtbm90ICR3LmRvbmUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgZGlkIG5vdCBmaW5pc2ggY2hlY2tpbmcgdGhlIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQogICAgaWYgKCR3LnN0YXRlIC1lcSA3KSB7IHJldHVybiBAKCkgfQogICAgJGl0ZW1zID0gQCgkdy5pdGVtcykKICAgIGlmICgkaXRlbXMuQ291bnQgLWVxIDApIHsgJGl0ZW1zID0gQChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IDA7IG1lc3NhZ2UgPSBbc3RyaW5nXSR3LnRleHQ7IHNvdXJjZSA9ICcnIH0pIH0KICAgIHJldHVybiAkaXRlbXMKfQojIFRoZSByZWZ1c2FscyBvZiBhbiBpbXBvcnQsIGluIG9uZSBwbGFjZSBzbyB0aGUgc2NyaXB0cyBhbmQgdGhlIHN0ZXBzIHNheSB0aGUgc2FtZSB3b3Jkcy4KZnVuY3Rpb24gR2V0LVR4QmFkRGlzaygkUm93cykgewogICAgZm9yZWFjaCAoJHJvdyBpbiBAKCRSb3dzKSkgewogICAgICAgIGlmIChAKCdtaXNzaW5nJywgJ291dHNpZGUnLCAnaW5fdXNlJywgJ25vdF9hX2Rpc2snLCAncGFzc3Rocm91Z2gnKSAtY29udGFpbnMgW3N0cmluZ10kcm93LnN0YXRlKSB7IHJldHVybiAkcm93IH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIFN0b3AtVHhEaXNrT3V0c2lkZSgkUm93KSB7CiAgICAkd2hhdCA9IFtzdHJpbmddJFJvdy5uYW1lCiAgICBpZiAoJHdoYXQgLWVxICcnKSB7ICR3aGF0ID0gJ2EgZGlzaycgfQogICAgU3RvcC1XaXRoICdpbXBvcnRfZGlza19vdXRzaWRlJyAoJ1RoZSBjb25maWd1cmF0aW9uIG5hbWVzIGEgZGlzayB0aGF0IGlzIG5vdCBpbiB0aGUgZm9sZGVyIHlvdSBjaG9zZSwgb3IgdGhhdCBhbm90aGVyIHZpcnR1YWwgbWFjaGluZSB1c2VzICgnICsgJHdoYXQgKyAnKS4gTm90aGluZyB3YXMgcmVnaXN0ZXJlZC4nKQp9CmZ1bmN0aW9uIFN0b3AtVHhJbmNvbXBhdGlibGUoW3N0cmluZ10kTWVzc2FnZSkgewogICAgaWYgKCRNZXNzYWdlIC1lcSAnJykgeyAkTWVzc2FnZSA9ICdIeXBlci1WIHJlcG9ydHMgYSBwcm9ibGVtIHdpdGggdGhlIGNvbmZpZ3VyYXRpb24uJyB9CiAgICBTdG9wLVdpdGggJ2ltcG9ydF9pbmNvbXBhdGlibGUnICRNZXNzYWdlCn0KZnVuY3Rpb24gU3RvcC1UeENoYW5nZWQgewogICAgU3RvcC1XaXRoICdpbXBvcnRfY2hhbmdlZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaW4gdGhhdCBmb2xkZXIgaXMgbm90IHRoZSBvbmUgdGhhdCB3YXMgY2hlY2tlZC4gQ2hlY2sgaXQgYWdhaW4uJwp9CiMgPT09PSBlbmQgb2YgdGhlIHNoYXJlZCBibG9jayA9PT09CiMgPT09PSBzaGFyZSBleHBvcnQgYW5kIGltcG9ydCB3aXRoIGNvcHkgKFczLTUpOiB0aGUgYmxvY2sgYmV0d2VlbiB0aGUgdHdvICI9PT09IiBsaW5lcyBpcyB0aGUgc2FtZSBpbiBzcmMvbGliLnR4dCBhbmQgaW4gc3JjL3N0ZXBzLnBzbTEsIGFuZCBhIHRlc3QgY29tcGFyZXMgdGhlbSA9PT09CiMgQSBzaGFyZSBpcyByZWFjaGVkIGFzIHRoaXMgY29tcHV0ZXIncyBvd24gYWNjb3VudC4gTm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4gQ2FsbCB0aGVzZSB3aXRoCiMgcG9zaXRpb25hbCBhcmd1bWVudHMgb25seS4gR2V0LVBhdGhSZWFzb24gYW5kIFJlbW92ZS1GaWxlU2FmZWx5IGFyZSBmb3IgbG9jYWwgZGlza3Mgb25seTsgYSBwYXRoIG9uIGEgc2hhcmUgaGFzIGl0cyBvd24gcnVsZXMgYmVsb3cuCiMgXFxzZXJ2ZXJcc2hhcmVcZm9sZGVyLi4uOiB7c2VydmVyLCBzaGFyZSwgc2VnbWVudHN9LCBvciAkbnVsbCB3aGVuIHRoZSB0ZXh0IGlzIG5vdCBzdWNoIGEgcGF0aC4KZnVuY3Rpb24gR2V0LVNoYXJlUGFydHMoW3N0cmluZ10kUGF0aCkgewogICAgJG0gPSBbcmVnZXhdOjpNYXRjaCgkUGF0aCwgJ15cXFxcKFtBLVphLXowLTldW0EtWmEtejAtOS5fLV0qKVxcKFteXFxdKykoKD86XFxbXlxcXSspKilcXD8kJykKICAgIGlmICgtbm90ICRtLlN1Y2Nlc3MpIHsgcmV0dXJuICRudWxsIH0KICAgICRzZWdtZW50cyA9IEAoJG0uR3JvdXBzWzNdLlZhbHVlLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc2VydmVyID0gJG0uR3JvdXBzWzFdLlZhbHVlOyBzaGFyZSA9ICRtLkdyb3Vwc1syXS5WYWx1ZTsgc2VnbWVudHMgPSAkc2VnbWVudHMgfQp9CiMgV2h5IG9uZSBuYW1lIG9mIGEgcGF0aCBjYW5ub3QgYmUgdXNlZCwgb3IgJycuCmZ1bmN0aW9uIEdldC1TaGFyZU5hbWVSZWFzb24oW3N0cmluZ10kTmFtZSkgewogICAgaWYgKCROYW1lIC1lcSAnJyAtb3IgJE5hbWUgLWVxICcuJyAtb3IgJE5hbWUgLWVxICcuLicgLW9yICROYW1lLkVuZHNXaXRoKCcuJykgLW9yICROYW1lLkVuZHNXaXRoKCcgJykpIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBwYXJ0IHRoYXQgaXMgbm90IGEgcGxhaW4gbmFtZS4nIH0KICAgIGlmICgkTmFtZS5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnLCAnOicsICcvJywgJ1wnKSkgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIGZvcmVhY2ggKCRjIGluICROYW1lLlRvQ2hhckFycmF5KCkpIHsgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRjKSkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfSB9CiAgICBpZiAoJE5hbWUgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgcmV0dXJuICcnCn0KIyBBIGZvbGRlciBvbiBhIHNoYXJlOiBhIHNlcnZlciBuYW1lLCBhIHNoYXJlIHRoYXQgaXMgbm90IGFuIGFkbWluaXN0cmF0aXZlIG9uZSwgYW5kIGF0IGxlYXN0IG9uZSBmb2xkZXIgdW5kZXIgaXQuCmZ1bmN0aW9uIEdldC1TaGFyZVBhdGhSZWFzb24oW3N0cmluZ10kUGF0aCwgW2Jvb2xdJEFsbG93U3RhZ2luZykgewogICAgaWYgKCRQYXRoLkxlbmd0aCAtZ3QgMjYwKSB7IHJldHVybiAnVGhlIHBhdGggaXMgdG9vIGxvbmcuJyB9CiAgICAkcGFydHMgPSBHZXQtU2hhcmVQYXJ0cyAkUGF0aAogICAgaWYgKCRudWxsIC1lcSAkcGFydHMpIHsgcmV0dXJuICdVc2UgYSBmb2xkZXIgb24gYSBzaGFyZSwgYXMgXFxzZXJ2ZXJcc2hhcmVcZm9sZGVyLicgfQogICAgaWYgKCRwYXJ0cy5zaGFyZSAtbWF0Y2ggJ14oW0EtWmEtel18QURNSU58SVBDfFBSSU5UfEZBWClcJCQnKSB7IHJldHVybiAnQW4gYWRtaW5pc3RyYXRpdmUgc2hhcmUgaXMgbm90IHVzZWQuJyB9CiAgICBpZiAoKEdldC1TaGFyZU5hbWVSZWFzb24gJHBhcnRzLnNoYXJlKSAtbmUgJycpIHsgcmV0dXJuICdUaGUgc2hhcmUgbmFtZSBpcyBub3QgdmFsaWQuJyB9CiAgICBpZiAoJHBhcnRzLnNlZ21lbnRzLkNvdW50IC1sdCAxKSB7IHJldHVybiAnQ2hvb3NlIGEgZm9sZGVyIGluc2lkZSB0aGUgc2hhcmUsIG5vdCB0aGUgc2hhcmUgaXRzZWxmLicgfQogICAgZm9yZWFjaCAoJHNlZyBpbiAkcGFydHMuc2VnbWVudHMpIHsKICAgICAgICAkd2h5ID0gR2V0LVNoYXJlTmFtZVJlYXNvbiAkc2VnCiAgICAgICAgaWYgKCR3aHkgLW5lICcnKSB7IHJldHVybiAkd2h5IH0KICAgICAgICBpZiAoLW5vdCAkQWxsb3dTdGFnaW5nIC1hbmQgJHNlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBXaGV0aGVyIGEgZm9sZGVyIG9mIGEgc2hhcmUgY2FuIGJlIHJlYWQ7IGEgc2hhcmUgdGhpcyBjb21wdXRlcidzIGFjY291bnQgbWF5IG5vdCBvcGVuIGFuc3dlcnMgYXMgb25lIHRoYXQgaXMgbm90IHRoZXJlLgpmdW5jdGlvbiBUZXN0LVNoYXJlRm9sZGVyKFtzdHJpbmddJFBhdGgpIHsKICAgIHRyeSB7IHJldHVybiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkUGF0aCAtUGF0aFR5cGUgQ29udGFpbmVyIC1FcnJvckFjdGlvbiBTdG9wKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gT3Blbi1TaGFyZUZvbGRlcihbc3RyaW5nXSRQYXRoKSB7CiAgICBpZiAoVGVzdC1TaGFyZUZvbGRlciAkUGF0aCkgeyByZXR1cm4gfQogICAgJHBhcnRzID0gR2V0LVNoYXJlUGFydHMgJFBhdGgKICAgIGlmIChUZXN0LVNoYXJlRm9sZGVyICgnXFwnICsgJHBhcnRzLnNlcnZlciArICdcJyArICRwYXJ0cy5zaGFyZSkpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGF0IGZvbGRlciBpcyBub3Qgb24gdGhlIHNoYXJlLiBDcmVhdGUgaXQgZmlyc3QsIG9yIGNoZWNrIHRoZSBuYW1lLicgfQogICAgU3RvcC1XaXRoICdzaGFyZV91bnJlYWNoYWJsZScgJ1RoZSBzaGFyZSBjb3VsZCBub3QgYmUgb3BlbmVkLiBUaGlzIGNvbXB1dGVyJydzIG93biBhY2NvdW50ICh0aGUgY29tcHV0ZXIgbmFtZSBmb2xsb3dlZCBieSAkKSBuZWVkcyByaWdodHMgb24gdGhlIHNoYXJlIGFuZCBvbiBpdHMgZm9sZGVyLCBhbmQgdGhlIGNvbXB1dGVyIHRoYXQgc2VydmVzIGl0IG11c3QgYWNjZXB0IGZpbGUgc2hhcmluZy4nCn0KIyBXaGF0IHRoZSBjb25uZWN0aW9uIHRvIHRoZSBzaGFyZSdzIHNlcnZlciBpcywgYXMgdGhpcyBjb21wdXRlcidzIG93biBTTUIgY2xpZW50IHJlcG9ydHMgaXQgYWZ0ZXIgdGhlIHNoYXJlIHdhcyBvcGVuZWQ6IGVuY3J5cHRlZCwgcGxhaW4gb3IKIyB1bmtub3duIChubyBjb25uZWN0aW9uIGlzIGxpc3RlZCwgc28gbm90aGluZyBjYW4gYmUgc2FpZCkuCmZ1bmN0aW9uIEdldC1TaGFyZUVuY3J5cHRpb24oW3N0cmluZ10kUGF0aCkgewogICAgJHBhcnRzID0gR2V0LVNoYXJlUGFydHMgJFBhdGgKICAgICRmb3VuZCA9IEAoKQogICAgdHJ5IHsgJGZvdW5kID0gQChHZXQtU21iQ29ubmVjdGlvbiAtRXJyb3JBY3Rpb24gU3RvcCB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLlNlcnZlck5hbWUpLkVxdWFscygkcGFydHMuc2VydmVyLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtYW5kIChbc3RyaW5nXSRfLlNoYXJlTmFtZSkuRXF1YWxzKCRwYXJ0cy5zaGFyZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkgfSBjYXRjaCB7IHJldHVybiAndW5rbm93bicgfQogICAgaWYgKCRmb3VuZC5Db3VudCAtZXEgMCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgIGZvcmVhY2ggKCRjIGluICRmb3VuZCkgeyBpZiAoJGMuRW5jcnlwdGVkIC1uZSAkdHJ1ZSkgeyByZXR1cm4gJ3BsYWluJyB9IH0KICAgIHJldHVybiAnZW5jcnlwdGVkJwp9CmZ1bmN0aW9uIEFzc2VydC1TaGFyZUVuY3J5cHRpb24oW3N0cmluZ10kUGF0aCwgW2Jvb2xdJFJlcXVpcmUpIHsKICAgIGlmICgtbm90ICRSZXF1aXJlKSB7IHJldHVybiB9CiAgICAkc3RhdGUgPSBHZXQtU2hhcmVFbmNyeXB0aW9uICRQYXRoCiAgICBpZiAoJHN0YXRlIC1lcSAnZW5jcnlwdGVkJykgeyByZXR1cm4gfQogICAgU3RvcC1XaXRoICdzaGFyZV91bmVuY3J5cHRlZCcgJ1RoaXMgb3JnYW5pemF0aW9uIGRvZXMgbm90IGFsbG93IHVuZW5jcnlwdGVkIEh5cGVyLVYgdHJhZmZpYywgYW5kIHRoZSBjb25uZWN0aW9uIHRvIHRoZSBzaGFyZSBpcyBub3QgZW5jcnlwdGVkLiBUdXJuIG9uIGVuY3J5cHRpb24gZm9yIHRoZSBzaGFyZSBvbiB0aGUgY29tcHV0ZXIgdGhhdCBzZXJ2ZXMgaXQsIHRoZW4gdHJ5IGFnYWluLicKfQpmdW5jdGlvbiBUZXN0LUxpbmtJdGVtKFtzdHJpbmddJFBhdGgpIHsKICAgIHRyeSB7IHJldHVybiAoKFtpbnRdW1N5c3RlbS5JTy5GaWxlXTo6R2V0QXR0cmlidXRlcygkUGF0aCkgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CiMgV2hldGhlciBhbnkgZm9sZGVyIG9mIGEgc2hhcmUgcGF0aCwgYmVsb3cgdGhlIHNoYXJlIGl0c2VsZiwgaXMgYSBsaW5rLiBUaGUgc2VydmVyIGZvbGxvd3MgYSBsaW5rLCBzbyBhIHBhdGggdGhyb3VnaCBvbmUgaXMgbm90IHdoYXQgaXQgc2F5cy4KZnVuY3Rpb24gVGVzdC1TaGFyZUxpbmtVbmRlcihbc3RyaW5nXSRQYXRoKSB7CiAgICAkcGFydHMgPSBHZXQtU2hhcmVQYXJ0cyAkUGF0aAogICAgaWYgKCRudWxsIC1lcSAkcGFydHMpIHsgcmV0dXJuICR0cnVlIH0KICAgICR3YWxrID0gJ1xcJyArICRwYXJ0cy5zZXJ2ZXIgKyAnXCcgKyAkcGFydHMuc2hhcmUKICAgIGZvcmVhY2ggKCRzZWcgaW4gJHBhcnRzLnNlZ21lbnRzKSB7CiAgICAgICAgJHdhbGsgPSAkd2FsayArICdcJyArICRzZWcKICAgICAgICBpZiAoVGVzdC1MaW5rSXRlbSAkd2FsaykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIGZpbGVzIGFuZCBmb2xkZXJzIHVuZGVyIGEgZm9sZGVyIG9mIGEgc2hhcmUsIG5ldmVyIGdvaW5nIGludG8gYSBsaW5rOiB7ZmlsZXMsIGZvbGRlcnMsIGxpbmtzfS4gQXQgbW9zdCA4IGxldmVscyBhbmQgMiwwMDAgZmlsZXMuCmZ1bmN0aW9uIEFkZC1TaGFyZVRyZWUoW3N0cmluZ10kRGlyLCAkQWNjLCBbaW50XSREZXB0aCkgewogICAgaWYgKCREZXB0aCAtZ3QgOCAtb3IgJEFjYy5maWxlcy5Db3VudCAtZ3QgMjAwMCkgeyAkQWNjLmxpbmtzLkFkZCgkRGlyKSB8IE91dC1OdWxsOyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGYgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkRGlyKSkgewogICAgICAgIGlmIChUZXN0LUxpbmtJdGVtICRmKSB7IFt2b2lkXSRBY2MubGlua3MuQWRkKCRmKSB9IGVsc2UgeyBbdm9pZF0kQWNjLmZpbGVzLkFkZCgkZikgfQogICAgfQogICAgZm9yZWFjaCAoJGQgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkRGlyKSkgewogICAgICAgIGlmIChUZXN0LUxpbmtJdGVtICRkKSB7IFt2b2lkXSRBY2MubGlua3MuQWRkKCRkKTsgY29udGludWUgfQogICAgICAgIFt2b2lkXSRBY2MuZm9sZGVycy5BZGQoJGQpCiAgICAgICAgQWRkLVNoYXJlVHJlZSAkZCAkQWNjICgkRGVwdGggKyAxKQogICAgfQp9CmZ1bmN0aW9uIEdldC1TaGFyZVRyZWUoW3N0cmluZ10kUm9vdCkgewogICAgJGFjYyA9IFtwc2N1c3RvbW9iamVjdF1AeyBmaWxlcyA9IChOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QpOyBmb2xkZXJzID0gKE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdCk7IGxpbmtzID0gKE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdCkgfQogICAgQWRkLVNoYXJlVHJlZSAkUm9vdCAkYWNjIDAKICAgIHJldHVybiAkYWNjCn0KIyBUaGUgb25seSBraW5kcyBvZiBmaWxlIGFuIGV4cG9ydCBob2xkcywgYW5kIHNvIHRoZSBvbmx5IG9uZXMgY29waWVkIG9yIGRlbGV0ZWQuCmZ1bmN0aW9uIFRlc3QtRXhwb3J0RmlsZUtpbmQoW3N0cmluZ10kUGF0aCkgewogICAgcmV0dXJuIChAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nLCAnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1jb250YWlucyBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJFBhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKSkKfQojIEEgZmlsZSBvZiBhIG1hbmlmZXN0LCByZWxhdGl2ZSB0byB0aGUgZXhwb3J0J3MgZm9sZGVyLgpmdW5jdGlvbiBHZXQtU2hhcmVSZWxhdGl2ZVJlYXNvbihbc3RyaW5nXSRSZWwpIHsKICAgIGlmICgkUmVsIC1lcSAnJyAtb3IgJFJlbC5MZW5ndGggLWd0IDIwMCAtb3IgJFJlbC5TdGFydHNXaXRoKCdcJykgLW9yICRSZWwuRW5kc1dpdGgoJ1wnKSkgeyByZXR1cm4gJ1RoZSBsaXN0IG9mIGZpbGVzIG5hbWVzIGEgZmlsZSB0aGF0IGNhbm5vdCBiZSB1c2VkLicgfQogICAgJHBhcnRzID0gJFJlbC5TcGxpdChbY2hhcltdXUAoJ1wnKSkKICAgIGlmICgkcGFydHMuQ291bnQgLWd0IDQpIHsgcmV0dXJuICdUaGUgbGlzdCBvZiBmaWxlcyBuYW1lcyBhIGZpbGUgdGhhdCBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGZvcmVhY2ggKCRzZWcgaW4gJHBhcnRzKSB7IGlmICgoR2V0LVNoYXJlTmFtZVJlYXNvbiAkc2VnKSAtbmUgJycgLW9yICRzZWcuU3RhcnRzV2l0aCgnLmVhc3lybW0tcGFydGlhbC0nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ1RoZSBsaXN0IG9mIGZpbGVzIG5hbWVzIGEgZmlsZSB0aGF0IGNhbm5vdCBiZSB1c2VkLicgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1FeHBvcnRGaWxlS2luZCAkUmVsKSkgeyByZXR1cm4gJ1RoZSBsaXN0IG9mIGZpbGVzIG5hbWVzIGEga2luZCBvZiBmaWxlIHRoYXQgYW4gZXhwb3J0IGRvZXMgbm90IGhvbGQuJyB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBTdG9wLVNoYXJlTWFuaWZlc3QoW3N0cmluZ10kV2h5KSB7CiAgICBTdG9wLVdpdGggJ3NoYXJlX21hbmlmZXN0X2ludmFsaWQnICgnVGhlIGxpc3Qgb2YgZmlsZXMgaW4gdGhhdCBmb2xkZXIgKGVhc3lybW0tZXhwb3J0Lmpzb24pIGlzIG5vdCB2YWxpZDogJyArICRXaHkgKyAnIE5vdGhpbmcgd2FzIGNvcGllZC4nKQp9CiMgVGhlIGxpc3Qgb2YgZmlsZXMgdGhhdCBhbiBleHBvcnQgdG8gYSBzaGFyZSB3cml0ZXMgYmVzaWRlIGl0c2VsZjoge3ZtSWQsIHZtTmFtZSwgZ2VuZXJhdGlvbiwgZmlsZXM6IFt7cGF0aCwgc2l6ZSwgc2hhMjU2fV0sIHRvdGFsQnl0ZXN9LgojIEl0IGlzIGRhdGEgZnJvbSBhIHNoYXJlLCBzbyBldmVyeSB2YWx1ZSBpcyBjaGVja2VkIGJlZm9yZSBhbnl0aGluZyBpcyBkb25lIHdpdGggaXQuCmZ1bmN0aW9uIFJlYWQtU2hhcmVNYW5pZmVzdChbc3RyaW5nXSRGb2xkZXIpIHsKICAgICRmaWxlID0gJEZvbGRlci5UcmltRW5kKCdcJykgKyAnXGVhc3lybW0tZXhwb3J0Lmpzb24nCiAgICAkdGhlcmUgPSAkZmFsc2UKICAgIHRyeSB7ICR0aGVyZSA9IFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbGUgLVBhdGhUeXBlIExlYWYgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICR0aGVyZSA9ICRmYWxzZSB9CiAgICBpZiAoLW5vdCAkdGhlcmUpIHsgU3RvcC1XaXRoICdpbXBvcnRfbm9fbWFuaWZlc3QnICdUaGF0IGZvbGRlciBoYXMgbm8gbGlzdCBvZiBmaWxlcyAoZWFzeXJtbS1leHBvcnQuanNvbikuIE9ubHkgYW4gZXhwb3J0IHRoYXQgRWFzeVJNTSBtYWRlIHRvIGEgc2hhcmUgY2FuIGJlIGNvcGllZCBmcm9tIGl0LiBDb3B5IHRoZSBmb2xkZXIgdG8gdGhpcyBjb21wdXRlciB5b3Vyc2VsZiwgdGhlbiBpbXBvcnQgaXQgZnJvbSB0aGVyZS4nIH0KICAgIGlmICgoVGVzdC1MaW5rSXRlbSAkZmlsZSkgLW9yIChbU3lzdGVtLklPLkZpbGVJbmZvXSRmaWxlKS5MZW5ndGggLWd0IDEwNDg1NzYpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICdpdCBpcyBhIGxpbmsgb3IgdG9vIGxhcmdlLicgfQogICAgJG0gPSAkbnVsbAogICAgdHJ5IHsgJG0gPSBDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZpbGUpKSB9IGNhdGNoIHsgJG0gPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRtIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkbSAndmVyc2lvbicpIC1uZSAnMScpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICdpdCBjYW5ub3QgYmUgcmVhZC4nIH0KICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10oR2V0LVByb3AgJG0gJ3ZtSWQnKSkKICAgICRuYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJG0gJ3ZtTmFtZScpCiAgICBpZiAoJGlkIC1lcSAnJyAtb3IgJG5hbWUgLWVxICcnIC1vciAkbmFtZS5MZW5ndGggLWd0IDEwMCAtb3IgKEdldC1TaGFyZU5hbWVSZWFzb24gJG5hbWUpIC1uZSAnJykgeyBTdG9wLVNoYXJlTWFuaWZlc3QgJ3RoZSB2aXJ0dWFsIG1hY2hpbmUnJ3MgSUQgb3IgbmFtZSBpcyBub3QgdmFsaWQuJyB9CiAgICAkZmlsZXMgPSBAKCkKICAgICRzZWVuID0gQHt9CiAgICAkdG90YWwgPSBbbG9uZ10wCiAgICAkY29uZmlncyA9IDAKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LVByb3AgJG0gJ2ZpbGVzJykpIHsKICAgICAgICAkcmVsID0gW3N0cmluZ10oR2V0LVByb3AgJGYgJ3BhdGgnKQogICAgICAgIGlmICgoR2V0LVNoYXJlUmVsYXRpdmVSZWFzb24gJHJlbCkgLW5lICcnKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAoR2V0LVNoYXJlUmVsYXRpdmVSZWFzb24gJHJlbCkgfQogICAgICAgIGlmICgkc2Vlbi5Db250YWluc0tleSgkcmVsLlRvTG93ZXJJbnZhcmlhbnQoKSkpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICdpdCBuYW1lcyBhIGZpbGUgdHdpY2UuJyB9CiAgICAgICAgJHNlZW5bJHJlbC5Ub0xvd2VySW52YXJpYW50KCldID0gJHRydWUKICAgICAgICAkc2l6ZSA9IFtsb25nXS0xCiAgICAgICAgdHJ5IHsgJHNpemUgPSBbbG9uZ10oR2V0LVByb3AgJGYgJ3NpemUnKSB9IGNhdGNoIHsgJHNpemUgPSAtMSB9CiAgICAgICAgJGhhc2ggPSAoW3N0cmluZ10oR2V0LVByb3AgJGYgJ3NoYTI1NicpKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJHNpemUgLWx0IDAgLW9yICRoYXNoIC1ub3RtYXRjaCAnXlswLTlhLWZdezY0fSQnKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnYSBmaWxlIGhhcyBubyBzaXplIG9yIGNoZWNrc3VtLicgfQogICAgICAgICR0b3RhbCArPSAkc2l6ZQogICAgICAgIGlmICgkcmVsIC1tYXRjaCAnXlZpcnR1YWwgTWFjaGluZXNcXFteXFxdK1wudm1jeCQnKSB7ICRjb25maWdzKysgfQogICAgICAgICRmaWxlcyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9ICRyZWw7IHNpemUgPSAkc2l6ZTsgc2hhMjU2ID0gJGhhc2ggfQogICAgfQogICAgaWYgKCRmaWxlcy5Db3VudCAtbHQgMSAtb3IgJGZpbGVzLkNvdW50IC1ndCA1MDAgLW9yICRjb25maWdzIC1uZSAxKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnaXQgZG9lcyBub3QgaG9sZCBleGFjdGx5IG9uZSB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICAkZ2VuID0gMAogICAgdHJ5IHsgJGdlbiA9IFtpbnRdKEdldC1Qcm9wICRtICdnZW5lcmF0aW9uJykgfSBjYXRjaCB7ICRnZW4gPSAwIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdm1JZCA9ICRpZDsgdm1OYW1lID0gJG5hbWU7IGdlbmVyYXRpb24gPSAkZ2VuOyBmaWxlcyA9IEAoJGZpbGVzKTsgdG90YWxCeXRlcyA9ICR0b3RhbCB9Cn0KIyBUaGUgZmlsZXMgb2YgYSBtYW5pZmVzdCB0aGF0IGFyZSBub3QgdGhlcmUsIG9yIG5vdCBvZiB0aGUgc2l6ZSB0aGUgbWFuaWZlc3Qgc2F5czogdGhlaXIgcmVsYXRpdmUgcGF0aHMuCmZ1bmN0aW9uIEdldC1TaGFyZU1pc3NpbmcoW3N0cmluZ10kRm9sZGVyLCAkRmlsZXMpIHsKICAgICRiYWQgPSBAKCkKICAgIGZvcmVhY2ggKCRmIGluIEAoJEZpbGVzKSkgewogICAgICAgICRwMSA9ICRGb2xkZXIuVHJpbUVuZCgnXCcpICsgJ1wnICsgW3N0cmluZ10kZi5wYXRoCiAgICAgICAgJGl0ZW0gPSAkbnVsbAogICAgICAgIHRyeSB7ICRpdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRwMSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRpdGVtID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGl0ZW0gLW9yICRpdGVtLlBTSXNDb250YWluZXIgLW9yIFtsb25nXSRpdGVtLkxlbmd0aCAtbmUgW2xvbmddJGYuc2l6ZSkgeyAkYmFkICs9IFtzdHJpbmddJGYucGF0aCB9CiAgICB9CiAgICByZXR1cm4gLCgkYmFkKQp9CiMgVGhlIG9ubHkgdHdvIHBsYWNlcyB0aGlzIGZlYXR1cmUgZGVsZXRlczogYSBmaWxlIHN0cmljdGx5IGluc2lkZSB0aGUgb3BlcmF0aW9uJ3Mgb3duIGZvbGRlciAobmV2ZXIgdGhyb3VnaCBhIGxpbmspLCBhbmQgYSBmb2xkZXIgdGhhdCBpcwojIGVtcHR5LiBSb2xsIGJhY2sgb2YgYW4gZXhwb3J0IHRvIGEgc2hhcmUgYW5kIG9mIGFuIGltcG9ydCB3aXRoIGNvcHksIGFuZCBub3RoaW5nIGVsc2UsIGNhbGwgdGhlbS4KZnVuY3Rpb24gUmVtb3ZlLVR4T3duZWRGaWxlKFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJEZvbGRlcikgewogICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkUGF0aCkKICAgIGlmICgtbm90ICRmdWxsLlN0YXJ0c1dpdGgoJEZvbGRlci5UcmltRW5kKCdcJykgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnQSBmaWxlIGlzIG5vdCBpbnNpZGUgdGhlIG9wZXJhdGlvbicncyBvd24gZm9sZGVyLCBzbyBpdCB3YXMgbm90IGRlbGV0ZWQuJyB9CiAgICBpZiAoVGVzdC1MaW5rSXRlbSAkZnVsbCkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBvZiB0aGUgb3BlcmF0aW9uJydzIG93biBmb2xkZXIgaXMgYSBsaW5rLCBzbyBpdCB3YXMgbm90IGRlbGV0ZWQuJyB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZ1bGwpCn0KZnVuY3Rpb24gUmVtb3ZlLVR4RW1wdHlGb2xkZXIoW3N0cmluZ10kRm9sZGVyKSB7CiAgICBpZiAoKFRlc3QtTGlua0l0ZW0gJEZvbGRlcikgLW9yIC1ub3QgKFRlc3QtU2hhcmVGb2xkZXIgJEZvbGRlcikpIHsgcmV0dXJuIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRGb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CmZ1bmN0aW9uIFN0b3AtSW1wb3J0SGFzaE1pc21hdGNoKFtzdHJpbmddJFRleHQpIHsgU3RvcC1XaXRoICdpbXBvcnRfaGFzaF9taXNtYXRjaCcgJFRleHQgfQpmdW5jdGlvbiBTdG9wLVZoZEludmFsaWQoW3N0cmluZ10kVGV4dCkgeyBTdG9wLVdpdGggJ3ZoZF9pbnZhbGlkJyAkVGV4dCB9CiMgR2V0LVNoYXJlTmFtZVJlZnVzYWwgYW5kIEdldC1TaGFyZU1pc3NpbmdSZWZ1c2FsOiByZWZ1c2FsIHRleHRzIHRoYXQgbmFtZSBhIHZhbHVlIGZyb20gdGhlIHJlcXVlc3Qgb3IgdGhlIHNoYXJlLiBUaGV5IGFyZQojIGJ1aWx0IGhlcmUsIG5vdCBpbiBhIGNhdGFsb2d1ZSBzY3JpcHQsIHdoZXJlIHRoZSBBU1QgY2hlY2sncyBzdHJpbmctYnVpbGQgcnVsZSBhbGxvd3Mgbm8gIisiIG9uIGEgcGFyYW1ldGVyJ3MgdmFsdWUuCmZ1bmN0aW9uIEdldC1TaGFyZU5hbWVSZWZ1c2FsKFtzdHJpbmddJFdoeSkgewogICAgcmV0dXJuICdUaGUgdmlydHVhbCBtYWNoaW5lJydzIG5hbWUgY2Fubm90IGJlIHVzZWQgYXMgYSBmb2xkZXIgbmFtZSBvbiBhIHNoYXJlLiAnICsgJFdoeQp9CgpmdW5jdGlvbiBHZXQtU2hhcmVNaXNzaW5nUmVmdXNhbChbc3RyaW5nXSRGaWxlKSB7CiAgICByZXR1cm4gJ0EgZmlsZSBvZiB0aGUgZXhwb3J0IGlzIG1pc3Npbmcgb3Igbm90IHRoZSBzaXplIHRoZSBsaXN0IHNheXM6ICcgKyAkRmlsZSArICcuJwp9CgojID09PT0gZW5kIG9mIHRoZSBzaGFyZSBibG9jayA9PT09CiMgPT09PSBpbWFnZSBkb3dubG9hZHMgKFdQLUkpOiB0aGUgYmxvY2sgYmV0d2VlbiB0aGUgdHdvICI9PT09IiBsaW5lcyBpcyB0aGUgc2FtZSBpbiBzcmMvbGliLnR4dCBhbmQgaW4gc3JjL3N0ZXBzLnBzbTEsIGFuZCBhIHRlc3QgY29tcGFyZXMgdGhlbSA9PT09CiMgVGhlIHJ1bGVzIG9mIGFuIGFkZHJlc3MgYSBkb3dubG9hZCBtYXkgY29tZSBmcm9tLCB0aGUgbmFtZXMgb2YgdGhlIHBhcnRpYWwgZmlsZXMsIGFuZCB0aGUgcmVjb3JkcyBvZiB0aGUgaW1hZ2VzIEVhc3lSTU0gZmV0Y2hlZC4gVGhlIHN0ZXBzIGZpbGUgcnVucyBpbgojIHRoZSBydW5uZXIsIHdoZXJlIHRoZXJlIGlzIG5vICRwLCBzbyBub3RoaW5nIGhlcmUgcmVhZHMgYSBwYXJhbWV0ZXI6IGV2ZXJ5IHZhbHVlIGNvbWVzIGluIGFzIGFuIGFyZ3VtZW50LiBDYWxsIHRoZXNlIHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHMgb25seS4KZnVuY3Rpb24gR2V0LUlzb0xpbWl0cyB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IG1heEJ5dGVzID0gW2xvbmddMTcxNzk4NjkxODQ7IG1heFJlZGlyZWN0cyA9IDM7IG1heFVybCA9IDIwNDggfQp9CiMgVGhlIHR3byByZWZ1c2FscyBvbmx5IHRoZSBzdGVwcyBvZiBhIGRvd25sb2FkIHByaW50OiBhIGZpbGUgdGhhdCBpcyBub3QgdGhlIG9uZSBhc2tlZCBmb3IsIGFuZCBhIGpvYiB0aGF0IGNhbm5vdCBiZSBmb3VuZCBvciBoYXMgbm90IGZpbmlzaGVkLiBFYWNoIGlzIG9uZQojIGNvZGUgd2l0aCBvbmUgdGV4dCBpbiB0aGUgY29uc29sZSdzIHRhYmxlIChhIGZ1bmN0aW9uLCBzbyBhIGNvZGUgaXMgd3JpdHRlbiBkb3duIG9uY2UsIHdoZXJlIHRoZSBjaGVja3Mgb2YgdGhlIHNjcmlwdHMgY2FuIHJlYWQgaXQpLgpmdW5jdGlvbiBTdG9wLUlzb0hhc2hNaXNtYXRjaChbc3RyaW5nXSRUZXh0KSB7IFN0b3AtV2l0aCAnaXNvX2hhc2hfbWlzbWF0Y2gnICRUZXh0IH0KZnVuY3Rpb24gU3RvcC1Jc29Kb2JVbmtub3duKFtzdHJpbmddJFRleHQpIHsgU3RvcC1XaXRoICdqb2JfdW5rbm93bicgJFRleHQgfQojIFdoeSBhbiBJUHY0IGFkZHJlc3MgKGl0cyBmb3VyIGJ5dGVzKSBpcyBub3QgYSBwbGFjZSBhIGRvd25sb2FkIG1heSBjb21lIGZyb20sIG9yICcnIGZvciBhIHB1YmxpYyBvbmUuCmZ1bmN0aW9uIEdldC1Jc29WNFJlYXNvbihbYnl0ZVtdXSRCeXRlcykgewogICAgJGEgPSBbaW50XSRCeXRlc1swXQogICAgJGIgPSBbaW50XSRCeXRlc1sxXQogICAgJGMgPSBbaW50XSRCeXRlc1syXQogICAgaWYgKCRhIC1lcSAwIC1vciAkYSAtZXEgMTAgLW9yICRhIC1lcSAxMjcgLW9yICRhIC1nZSAyMjQpIHsgcmV0dXJuICdhIHByaXZhdGUsIGxvb3BiYWNrLCBtdWx0aWNhc3Qgb3IgcmVzZXJ2ZWQgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxMDAgLWFuZCAkYiAtZ2UgNjQgLWFuZCAkYiAtbGUgMTI3KSB7IHJldHVybiAnYSBjYXJyaWVyLWdyYWRlIE5BVCBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE2OSAtYW5kICRiIC1lcSAyNTQpIHsgcmV0dXJuICdhIGxpbmstbG9jYWwgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxNzIgLWFuZCAkYiAtZ2UgMTYgLWFuZCAkYiAtbGUgMzEpIHsgcmV0dXJuICdhIHByaXZhdGUgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxOTIgLWFuZCAkYiAtZXEgMTY4KSB7IHJldHVybiAnYSBwcml2YXRlIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTkyIC1hbmQgJGIgLWVxIDAgLWFuZCAoJGMgLWVxIDAgLW9yICRjIC1lcSAyKSkgeyByZXR1cm4gJ2EgcmVzZXJ2ZWQgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxOTIgLWFuZCAkYiAtZXEgODggLWFuZCAkYyAtZXEgOTkpIHsgcmV0dXJuICdhIHJlc2VydmVkIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTk4IC1hbmQgKCRiIC1lcSAxOCAtb3IgJGIgLWVxIDE5KSkgeyByZXR1cm4gJ2EgYmVuY2htYXJraW5nIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTk4IC1hbmQgJGIgLWVxIDUxIC1hbmQgJGMgLWVxIDEwMCkgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDIwMyAtYW5kICRiIC1lcSAwIC1hbmQgJGMgLWVxIDExMykgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICByZXR1cm4gJycKfQojIFdoeSBhbiBhZGRyZXNzIGlzIG5vdCBhIHBsYWNlIGEgZG93bmxvYWQgbWF5IGNvbWUgZnJvbSAodGhlIFNTUkYgZ3VhcmQpLCBvciAnJy4gT25seSBhIGdsb2JhbCB1bmljYXN0IGFkZHJlc3MgcGFzc2VzOiBhIG5hbWUgdGhhdCByZXNvbHZlcyB0byB0aGUKIyBjb21wdXRlciBpdHNlbGYsIHRvIGEgcHJpdmF0ZSBuZXR3b3JrLCB0byBhIGxpbmstbG9jYWwsIGNhcnJpZXItZ3JhZGUgTkFULCBkb2N1bWVudGF0aW9uLCBtdWx0aWNhc3Qgb3IgcmVzZXJ2ZWQgcmFuZ2UsIG9yIHRvIGEgdHVubmVsbGluZyBvcgojIHRyYW5zbGF0aW9uIHJhbmdlIGlzIHJlZnVzZWQsIHNvIGEgZG93bmxvYWQgY2FuIG5ldmVyIGJlIG1hZGUgdG8gcmVhZCBzb21ldGhpbmcgaW5zaWRlIHRoZSBuZXR3b3JrLgpmdW5jdGlvbiBHZXQtSXNvQWRkcmVzc1JlYXNvbihbU3lzdGVtLk5ldC5JUEFkZHJlc3NdJElwKSB7CiAgICAkYnl0ZXMgPSAkSXAuR2V0QWRkcmVzc0J5dGVzKCkKICAgIGlmICgkSXAuQWRkcmVzc0ZhbWlseSAtZXEgW1N5c3RlbS5OZXQuU29ja2V0cy5BZGRyZXNzRmFtaWx5XTo6SW50ZXJOZXR3b3JrKSB7IHJldHVybiAoR2V0LUlzb1Y0UmVhc29uICRieXRlcykgfQogICAgaWYgKCRJcC5BZGRyZXNzRmFtaWx5IC1uZSBbU3lzdGVtLk5ldC5Tb2NrZXRzLkFkZHJlc3NGYW1pbHldOjpJbnRlck5ldHdvcmtWNikgeyByZXR1cm4gJ2FuIGFkZHJlc3Mgb2YgYSBraW5kIHRoYXQgaXMgbm90IGFsbG93ZWQnIH0KICAgICRtYXBwZWQgPSAkdHJ1ZQogICAgZm9yICgkaSA9IDA7ICRpIC1sdCAxMDsgJGkrKykgeyBpZiAoJGJ5dGVzWyRpXSAtbmUgMCkgeyAkbWFwcGVkID0gJGZhbHNlIH0gfQogICAgaWYgKCRtYXBwZWQgLWFuZCAkYnl0ZXNbMTBdIC1lcSAyNTUgLWFuZCAkYnl0ZXNbMTFdIC1lcSAyNTUpIHsgcmV0dXJuIChHZXQtSXNvVjRSZWFzb24gKFtieXRlW11dQCgkYnl0ZXNbMTJdLCAkYnl0ZXNbMTNdLCAkYnl0ZXNbMTRdLCAkYnl0ZXNbMTVdKSkpIH0KICAgIGlmICgoJGJ5dGVzWzBdIC1iYW5kIDIyNCkgLW5lIDMyKSB7IHJldHVybiAnYW4gYWRkcmVzcyB0aGF0IGlzIG5vdCBhIGdsb2JhbCBpbnRlcm5ldCBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSAzMiAtYW5kICRieXRlc1sxXSAtZXEgMSAtYW5kICRieXRlc1syXSAtZXEgMCAtYW5kICRieXRlc1szXSAtZXEgMCkgeyByZXR1cm4gJ2EgdHVubmVsbGluZyBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSAzMiAtYW5kICRieXRlc1sxXSAtZXEgMSAtYW5kICRieXRlc1syXSAtZXEgMTMgLWFuZCAkYnl0ZXNbM10gLWVxIDE4NCkgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSAzMiAtYW5kICRieXRlc1sxXSAtZXEgMikgeyByZXR1cm4gJ2EgdHVubmVsbGluZyBhZGRyZXNzJyB9CiAgICBpZiAoJGJ5dGVzWzBdIC1lcSA2MyAtYW5kICRieXRlc1sxXSAtZXEgMjU1IC1hbmQgKCRieXRlc1syXSAtYmFuZCAyNDApIC1lcSAwKSB7IHJldHVybiAnYSBkb2N1bWVudGF0aW9uIGFkZHJlc3MnIH0KICAgIHJldHVybiAnJwp9CiMgV2h5IGEgdGV4dCBpcyBub3QgYW4gYWRkcmVzcyBhIGRvd25sb2FkIG1heSB1c2UsIGZyb20gdGhlIHRleHQgYWxvbmU6IGh0dHBzIG9ubHksIG5vIHVzZXIgbmFtZSBvciBwYXNzd29yZCwgcG9ydCA0NDMgb25seSwgYSBuYW1lIGluIEROUyBhbmQgbm90IGEKIyBudW1iZXIsIG5vIG5hbWUgdGhhdCBpcyBvbmx5IHZhbGlkIGluc2lkZSBhIG5ldHdvcmsuICcnIHdoZW4gaXQgcGFzc2VzICh0aGUgbmFtZSBpcyByZXNvbHZlZCBhcGFydCwgYnkgR2V0LUlzb0hvc3RSZWFzb24pLgpmdW5jdGlvbiBHZXQtSXNvVXJsUmVhc29uKFtzdHJpbmddJFVybCkgewogICAgJGxpbSA9IEdldC1Jc29MaW1pdHMKICAgIGlmICgkVXJsLkxlbmd0aCAtZ3QgJGxpbS5tYXhVcmwpIHsgcmV0dXJuICdUaGUgYWRkcmVzcyBpcyB0b28gbG9uZy4nIH0KICAgICR1ID0gJG51bGwKICAgIGlmICgtbm90IFtVcmldOjpUcnlDcmVhdGUoJFVybCwgW1VyaUtpbmRdOjpBYnNvbHV0ZSwgW3JlZl0kdSkpIHsgcmV0dXJuICdUaGlzIGlzIG5vdCBhbiBhZGRyZXNzLicgfQogICAgaWYgKCR1LlNjaGVtZSAtbmUgJ2h0dHBzJykgeyByZXR1cm4gJ09ubHkgaHR0cHMgYWRkcmVzc2VzIGFyZSBhbGxvd2VkLicgfQogICAgaWYgKCR1LlVzZXJJbmZvIC1uZSAnJykgeyByZXR1cm4gJ1RoZSBhZGRyZXNzIG11c3Qgbm90IGNhcnJ5IGEgdXNlciBuYW1lIG9yIGEgcGFzc3dvcmQuJyB9CiAgICBpZiAoJHUuUG9ydCAtbmUgNDQzKSB7IHJldHVybiAnT25seSB0aGUgc3RhbmRhcmQgaHR0cHMgcG9ydCAoNDQzKSBpcyBhbGxvd2VkLicgfQogICAgaWYgKCR1Lkhvc3ROYW1lVHlwZSAtbmUgW1N5c3RlbS5VcmlIb3N0TmFtZVR5cGVdOjpEbnMpIHsgcmV0dXJuICdHaXZlIHRoZSBhZGRyZXNzIHdpdGggYSBuYW1lLCBub3QgYSBudW1iZXIuJyB9CiAgICAkbmFtZSA9ICR1Lklkbkhvc3QuVG9Mb3dlckludmFyaWFudCgpLlRyaW1FbmQoJy4nKQogICAgaWYgKCRuYW1lIC1ub3RtYXRjaCAnXlthLXowLTldKFthLXowLTktXSpbYS16MC05XSk/KFwuW2EtejAtOV0oW2EtejAtOS1dKlthLXowLTldKT8pKyQnKSB7IHJldHVybiAnVGhlIGFkZHJlc3MgbXVzdCBuYW1lIGEgaG9zdCBvbiB0aGUgaW50ZXJuZXQuJyB9CiAgICBpZiAoJG5hbWUgLW1hdGNoICdcLihbMC05XSt8MHhbMC05YS1mXSopJCcpIHsgcmV0dXJuICdHaXZlIHRoZSBhZGRyZXNzIHdpdGggYSBuYW1lLCBub3QgYSBudW1iZXIuJyB9CiAgICBmb3JlYWNoICgkc3VmZml4IGluIEAoJy5sb2NhbGhvc3QnLCAnLmxvY2FsJywgJy5sb2NhbGRvbWFpbicsICcuaW50ZXJuYWwnLCAnLmludHJhbmV0JywgJy5sYW4nLCAnLmhvbWUnLCAnLmNvcnAnLCAnLnByaXZhdGUnLCAnLmhvbWUuYXJwYScsICcudGVzdCcsICcuaW52YWxpZCcsICcuZXhhbXBsZScpKSB7CiAgICAgICAgaWYgKCRuYW1lLkVuZHNXaXRoKCRzdWZmaXgsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICdUaGUgYWRkcmVzcyBuYW1lcyBhIGhvc3QgaW5zaWRlIGEgbmV0d29yaywgbm90IG9uIHRoZSBpbnRlcm5ldC4nIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgV2h5IGEgaG9zdCBuYW1lIGlzIG5vdCBvbmUgYSBkb3dubG9hZCBtYXkgY29tZSBmcm9tOiBpdCBtdXN0IHJlc29sdmUsIGFuZCBldmVyeSBhZGRyZXNzIGl0IHJlc29sdmVzIHRvIG11c3QgcGFzcyBHZXQtSXNvQWRkcmVzc1JlYXNvbi4gJycgd2hlbiBpdCBkb2VzLgpmdW5jdGlvbiBHZXQtSXNvSG9zdFJlYXNvbihbc3RyaW5nXSRIb3N0TmFtZSkgewogICAgJGZvdW5kID0gQCgpCiAgICB0cnkgeyAkZm91bmQgPSBAKFtTeXN0ZW0uTmV0LkRuc106OkdldEhvc3RBZGRyZXNzZXMoJEhvc3ROYW1lKSkgfSBjYXRjaCB7IHJldHVybiAnVGhlIG5hbWUgb2YgdGhlIGhvc3QgZG9lcyBub3QgcmVzb2x2ZS4nIH0KICAgIGlmICgkZm91bmQuQ291bnQgLWVxIDApIHsgcmV0dXJuICdUaGUgbmFtZSBvZiB0aGUgaG9zdCBkb2VzIG5vdCByZXNvbHZlLicgfQogICAgZm9yZWFjaCAoJGlwIGluICRmb3VuZCkgewogICAgICAgICR3aHkgPSBHZXQtSXNvQWRkcmVzc1JlYXNvbiAkaXAKICAgICAgICBpZiAoJHdoeSAtbmUgJycpIHsgcmV0dXJuICgnVGhlIG5hbWUgb2YgdGhlIGhvc3QgcmVzb2x2ZXMgdG8gJyArICR3aHkgKyAnLicpIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgQm90aDogdGhlIHRleHQsIHRoZW4gdGhlIG5hbWUuCmZ1bmN0aW9uIEdldC1Jc29UYXJnZXRSZWFzb24oW3N0cmluZ10kVXJsKSB7CiAgICAkd2h5ID0gR2V0LUlzb1VybFJlYXNvbiAkVXJsCiAgICBpZiAoJHdoeSAtbmUgJycpIHsgcmV0dXJuICR3aHkgfQogICAgcmV0dXJuIChHZXQtSXNvSG9zdFJlYXNvbiAoW1VyaV0kVXJsKS5JZG5Ib3N0KQp9CiMgV2h5IGEgZmlsZSBuYW1lIG1heSBub3QgYmUgdGhlIG5hbWUgb2YgYSBkb3dubG9hZGVkIGltYWdlLCBvciAnJy4KZnVuY3Rpb24gR2V0LUlzb05hbWVSZWFzb24oW3N0cmluZ10kTmFtZSkgewogICAgaWYgKCROYW1lIC1ub3RtYXRjaCAnXltBLVphLXowLTldW0EtWmEtejAtOSAuXygpKy1dezAsOTV9XC5pc28kJykgeyByZXR1cm4gJ1VzZSBhIHBsYWluIGZpbGUgbmFtZSBlbmRpbmcgaW4gLmlzby4nIH0KICAgIGlmICgkTmFtZS5FbmRzV2l0aCgnLnBhcnQuaXNvJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdBIG5hbWUgZW5kaW5nIGluIC5wYXJ0LmlzbyBpcyB0aGUgbmFtZSBvZiBhIGRvd25sb2FkIHRoYXQgaXMgbm90IGZpbmlzaGVkLicgfQogICAgaWYgKCROYW1lLkNvbnRhaW5zKCcuLicpIC1vciAkTmFtZS5UcmltRW5kKCkuTGVuZ3RoIC1uZSAkTmFtZS5MZW5ndGgpIHsgcmV0dXJuICdUaGUgbmFtZSBtdXN0IG5vdCBjb250YWluIC4uIG9yIGVuZCB3aXRoIGEgc3BhY2UuJyB9CiAgICByZXR1cm4gJycKfQojIFdoZXJlIGEgZG93bmxvYWQgaXMgd3JpdHRlbiB1bnRpbCBpdCBpcyBjaGVja2VkOiBhIHN0YWdpbmcgZm9sZGVyIG9mIGl0cyBvd24gYmVzaWRlIHRoZSBmaW5hbCBmaWxlIChldmVyeSBvdGhlciBhY3Rpb24gcmVmdXNlcyBzdWNoIGEgZm9sZGVyKSwgYW5kIGluIGl0CiMgdGhlIG5hbWUgd2l0aCAucGFydCBiZWZvcmUgLmlzby4gVGhlIGZpbmFsIG5hbWUgaXMgb25seSBldmVyIG1hZGUgYnkgYSByZW5hbWUgb2YgdGhpcyBmaWxlLgpmdW5jdGlvbiBHZXQtSXNvU3RhZ2UoW3N0cmluZ10kRmluYWxQYXRoLCBbc3RyaW5nXSRPcElkKSB7CiAgICByZXR1cm4gKEpvaW4tUGF0aCAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkRmluYWxQYXRoKSkgKCcuZWFzeXJtbS1wYXJ0aWFsLScgKyAkT3BJZC5TdWJzdHJpbmcoMCwgOCkpKQp9CmZ1bmN0aW9uIEdldC1Jc29QYXJ0UGF0aChbc3RyaW5nXSRGaW5hbFBhdGgsIFtzdHJpbmddJE9wSWQpIHsKICAgIHJldHVybiAoSm9pbi1QYXRoIChHZXQtSXNvU3RhZ2UgJEZpbmFsUGF0aCAkT3BJZCkgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkRmluYWxQYXRoKSArICcucGFydC5pc28nKSkKfQojIFRoZSByZWNvcmQgb2YgYSBjaGVja2VkIGltYWdlOiBrZXB0IGluIHRoZSBqb3VybmFsIGtleSB1bmRlciBJc29cPGZpcnN0IDI0IGhleCBvZiB0aGUgU0hBLTI1NiBvZiB0aGUgbG93ZXItY2FzZSBwYXRoPiwgYW5kIHVzZWQgb25seSB3aGlsZSB0aGUgZmlsZSBzdGlsbCBoYXMgdGhlCiMgc2l6ZSBhbmQgdGltZSBpdCBoYWQgd2hlbiBpdCB3YXMgY2hlY2tlZC4KZnVuY3Rpb24gR2V0LUlzb1JlY29yZEtleShbc3RyaW5nXSRQYXRoKSB7CiAgICAkc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgICRoZXggPSAnJwogICAgdHJ5IHsgJGhleCA9IFtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZygkc2hhLkNvbXB1dGVIYXNoKFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVURjguR2V0Qnl0ZXMoJFBhdGguVG9Mb3dlckludmFyaWFudCgpKSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpIH0gZmluYWxseSB7ICRzaGEuRGlzcG9zZSgpIH0KICAgIHJldHVybiAoJ0lzb1wnICsgJGhleC5TdWJzdHJpbmcoMCwgMjQpKQp9CmZ1bmN0aW9uIFJlYWQtSXNvUmVjb3JkKFtzdHJpbmddJFBhdGgpIHsKICAgIGlmICgtbm90IChUZXN0LU9wU3ViS2V5IChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSkpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoUmVhZC1PcEpzb24gKEdldC1Jc29SZWNvcmRLZXkgJFBhdGgpICdyZWNvcmQnKQp9CmZ1bmN0aW9uIFdyaXRlLUlzb1JlY29yZChbc3RyaW5nXSRQYXRoLCAkUmVjb3JkKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICBOZXctT3BTdWJLZXkgKEdldC1Jc29SZWNvcmRLZXkgJFBhdGgpCiAgICAgICAgU2V0LU9wVmFsdWUgKEdldC1Jc29SZWNvcmRLZXkgJFBhdGgpICdyZWNvcmQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJFJlY29yZCAtQ29tcHJlc3MgLURlcHRoIDQpCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KZnVuY3Rpb24gUmVtb3ZlLUlzb1JlY29yZChbc3RyaW5nXSRQYXRoKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsgUmVtb3ZlLU9wU3ViS2V5IChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyA9PT09IGVuZCBvZiB0aGUgaW1hZ2UgYmxvY2sgPT09PQoKIyAtLS0tIGhlbHBlcnMgb2YgdGhlIHN0ZXBzIC0tLS0KZnVuY3Rpb24gR2V0LVR4T3V0cHV0VmFsdWUoJEUsIFtzdHJpbmddJEtpbmQpIHsKICAgICR2YWx1ZSA9ICcnCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQgLWFuZCBbc3RyaW5nXSRvLnN0YXRlIC1uZSAnZ29uZScpIHsgJHZhbHVlID0gW3N0cmluZ10kby52YWx1ZSB9CiAgICB9CiAgICByZXR1cm4gJHZhbHVlCn0KZnVuY3Rpb24gU2V0LVR4T3V0cHV0c0dvbmUoJEUsIFtzdHJpbmddJEtpbmQpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAkS2luZCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJyB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LVR4UGFyYW0oJEUsIFtzdHJpbmddJE5hbWUpIHsKICAgIHJldHVybiBbc3RyaW5nXShHZXQtUHJvcCAkRS5wYXJhbXMgJE5hbWUpCn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGtpbmQgd3JpdGU6IHZtX2V4cG9ydCBhbmQgY2hlY2twb2ludF9leHBvcnQuIFN0ZXBzIGpvYiAod3JpdGVzIGludG8gYSBzdGFnaW5nIGZvbGRlciksIHByb21vdGUgKG1vdmVzIHRoZSBmaW5pc2hlZCBleHBvcnQgdG8gaXRzIG5hbWUpLgojIEh5cGVyLVYncyBFeHBvcnRTeXN0ZW1EZWZpbml0aW9uIGpvYiB3cml0ZXMgdGhlIGV4cG9ydDsgdGhpcyBmaWxlIHN0YXJ0cyBpdCBhbmQgdGhlIHJ1bm5lciB3YXRjaGVzIGl0LiBOb3RoaW5nIGNhbmNlbHMgaXQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtVHhTdGFnZSgkRSkgewogICAgcmV0dXJuIChKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdwYXRoJykgKCcuZWFzeXJtbS1wYXJ0aWFsLScgKyAoW3N0cmluZ10kRS5vcElkKS5TdWJzdHJpbmcoMCwgOCkpKQp9CmZ1bmN0aW9uIEdldC1UeENoZWNrcG9pbnRTZXR0aW5nKFtzdHJpbmddJElkKSB7CiAgICAkd2FudCA9ICgnTWljcm9zb2Z0OicgKyAkSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJHMuSW5zdGFuY2VJRCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkd2FudCkgeyByZXR1cm4gJHMgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtd3JpdGUtam9iKCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmIChbc3RyaW5nXSRFLmFjdGlvbiAtZXEgJ3ZtX2V4cG9ydF9zaGFyZScpIHsgcmV0dXJuIChJbnZva2UtVHhTaGFyZUV4cG9ydCAkRSAkU3RlcCkgfQogICAgJGZvbGRlciA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm9sZGVyKSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgZXhwb3J0IGZvbGRlciBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgIyBBIHN0ZXAgc3RhcnRlZCBhZ2FpbiB3cml0ZXMgaW50byBhIGZvbGRlciBvZiBpdHMgb3duOiB3aGF0IGFuIGVhcmxpZXIgdHJ5IGxlZnQgaXMgYSBsZWZ0b3ZlciwgbmV2ZXIgcmV1c2VkLgogICAgJGludG8gPSBKb2luLVBhdGggJHN0YWdlICgnYScgKyBbc3RyaW5nXSRTdGVwLmF0dGVtcHQpCiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnc3RhZ2luZ0ZvbGRlcicgJHN0YWdlIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkaW50bykKICAgIHJldHVybiAoU3RhcnQtVHhFeHBvcnQgJEUgJGludG8pCn0KIyBTdGFydHMgSHlwZXItVidzIGV4cG9ydCBqb2Igb2YgdGhlIHZpcnR1YWwgbWFjaGluZSAob3Igb2Ygb25lIG9mIGl0cyBjaGVja3BvaW50cykgaW50byBhIGZvbGRlci4KZnVuY3Rpb24gU3RhcnQtVHhFeHBvcnQoJEUsIFtzdHJpbmddJEludG8pIHsKICAgICR2bUlkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtVHhQYXJhbSAkRSAndm1JZCcpCiAgICAkc3lzID0gR2V0LVR4U3lzdGVtICR2bUlkICdNc3ZtX0NvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJHByb3BzID0gQHsgQ29weVNuYXBzaG90Q29uZmlndXJhdGlvbiA9IFtieXRlXTE7IENvcHlWbVJ1bnRpbWVJbmZvcm1hdGlvbiA9ICR0cnVlOyBDb3B5Vm1TdG9yYWdlID0gJHRydWU7IENyZWF0ZVZtRXhwb3J0U3ViZGlyZWN0b3J5ID0gJHRydWU7IENhcHR1cmVMaXZlU3RhdGUgPSBbYnl0ZV0wIH0KICAgIGlmIChbc3RyaW5nXSRFLmFjdGlvbiAtZXEgJ2NoZWNrcG9pbnRfZXhwb3J0JykgewogICAgICAgICRjayA9IEdldC1UeENoZWNrcG9pbnRTZXR0aW5nIChHZXQtVHhQYXJhbSAkRSAnY2hlY2twb2ludElkJykKICAgICAgICBpZiAoJG51bGwgLWVxICRjaykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICAgICAgJHByb3BzLkNvcHlTbmFwc2hvdENvbmZpZ3VyYXRpb24gPSBbYnl0ZV0yCiAgICAgICAgJHByb3BzLlNuYXBzaG90VmlydHVhbFN5c3RlbSA9ICgnTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEuSW5zdGFuY2VJRD0iJyArIFtzdHJpbmddJGNrLkluc3RhbmNlSUQgKyAnIicpCiAgICB9IGVsc2UgewogICAgICAgICMgQSBydW5uaW5nIG9yIHBhdXNlZCBWTSBpcyBleHBvcnRlZCB3aXRoIGl0cyBzdGF0ZSBjYXB0dXJlZCB3aGlsZSBpdCBrZWVwcyBydW5uaW5nIChDYXB0dXJlTGl2ZVN0YXRlIDE7IDAgZmFpbHMgZm9yIGEgcnVubmluZyBWTSkuCiAgICAgICAgJHZtID0gSHlwZXItVlxHZXQtVk0gLUlkIChbZ3VpZF0kdm1JZCkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLW5lICR2bSkgewogICAgICAgICAgICAkc3RhdGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJHZtLlN0YXRlCiAgICAgICAgICAgIGlmICgkc3RhdGUgLWVxICdydW5uaW5nJyAtb3IgJHN0YXRlIC1lcSAncGF1c2VkJykgeyAkcHJvcHMuQ2FwdHVyZUxpdmVTdGF0ZSA9IFtieXRlXTEgfQogICAgICAgIH0KICAgIH0KICAgICRzZCA9IE5ldy1DaW1JbnN0YW5jZSAtQ2xpZW50T25seSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbUV4cG9ydFNldHRpbmdEYXRhIC1Qcm9wZXJ0eSAkcHJvcHMKICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgKEdldC1UeFNlcnZpY2UpIC1NZXRob2ROYW1lIEV4cG9ydFN5c3RlbURlZmluaXRpb24gLUFyZ3VtZW50cyBAeyBDb21wdXRlclN5c3RlbSA9ICRzeXM7IEV4cG9ydERpcmVjdG9yeSA9ICRJbnRvOyBFeHBvcnRTZXR0aW5nRGF0YSA9IChDb252ZXJ0VG8tVHhDaW1UZXh0ICRzZCkgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtpbnRdJHIuUmV0dXJuVmFsdWUgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlIChbaW50XSRyLlJldHVyblZhbHVlKSB9CiAgICByZXR1cm4gQHsgam9iSWQgPSAoR2V0LVR4Sm9iSWQgJHIpOyBqb2JLaW5kID0gJ3ZtbXMnIH0KfQojIFRoZSBmb2xkZXIgSHlwZXItViBtYWRlIGluc2lkZSB0aGUgc3RhZ2luZyB0cnkgdGhhdCBob2xkcyB0aGUgZmluaXNoZWQgZXhwb3J0LgpmdW5jdGlvbiBHZXQtVHhFeHBvcnRlZCgkRSkgewogICAgJGpvYiA9IEAoJEUuc3RlcHMpWzBdCiAgICAkaW50byA9IEpvaW4tUGF0aCAoR2V0LVR4U3RhZ2UgJEUpICgnYScgKyBbc3RyaW5nXSRqb2IuYXR0ZW1wdCkKICAgICRzdWJzID0gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkaW50byAtRGlyZWN0b3J5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRzdWJzLkNvdW50IC1lcSAxKSB7IHJldHVybiAkc3Vic1swXSB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBUZXN0LVN0ZXAtd3JpdGUtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtVHhPdXRwdXRWYWx1ZSAkRSAnZm9sZGVyJwogICAgaWYgKCRmaW5hbCAtbmUgJycgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwgLVBhdGhUeXBlIENvbnRhaW5lcikgLWFuZCAkbnVsbCAtZXEgKEdldC1UeEV4cG9ydGVkICRFKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC13cml0ZS1wcm9tb3RlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRtYWRlID0gR2V0LVR4RXhwb3J0ZWQgJEUKICAgIGlmICgkbnVsbCAtZXEgJG1hZGUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBmaW5pc2hlZCBleHBvcnQgaXMgbm90IGluIHRoZSBzdGFnaW5nIGZvbGRlci4nIH0KICAgICRmaW5hbCA9IEpvaW4tUGF0aCAoR2V0LVR4UGFyYW0gJEUgJ3BhdGgnKSAoW3N0cmluZ10kbWFkZS5OYW1lKQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQSBmb2xkZXIgb2YgdGhhdCBuYW1lIGFwcGVhcmVkIGluIHRoZSBleHBvcnQgZm9sZGVyLCBzbyBub3RoaW5nIHdhcyBtb3ZlZC4gVGhlIGZpbmlzaGVkIGV4cG9ydCBzdGF5cyBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9CiAgICAjIEpvdXJuYWxlZCBiZWZvcmUgaXQgaXMgd3JpdHRlbiAoaXQgaXMgdGhlIGZpbmFsIG5hbWUgb2YgdGhlIGV4cG9ydCkuCiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnZm9sZGVyJyAkZmluYWwgMSAkZmFsc2UgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpNb3ZlKFtzdHJpbmddJG1hZGUuRnVsbE5hbWUsICRmaW5hbCkKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ3N0YWdpbmdGb2xkZXInKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ3Byb21vdGVkJyB9IH0KICAgICRzdGFnZSA9IEdldC1UeFN0YWdlICRFCiAgICAkam9iID0gQCgkRS5zdGVwcylbMF0KICAgIGlmIChbc3RyaW5nXSRFLmFjdGlvbiAtZXEgJ3ZtX2V4cG9ydF9zaGFyZScpIHsKICAgICAgICBSZW1vdmUtVHhFbXB0eUZvbGRlciAoSm9pbi1QYXRoICRzdGFnZSAoJ2EnICsgW3N0cmluZ10kam9iLmF0dGVtcHQpKQogICAgICAgIFJlbW92ZS1UeEVtcHR5Rm9sZGVyICRzdGFnZQogICAgfSBlbHNlIHsKICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChKb2luLVBhdGggJHN0YWdlICgnYScgKyBbc3RyaW5nXSRqb2IuYXR0ZW1wdCkpCiAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkc3RhZ2UKICAgIH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CiMgUm9sbCBiYWNrOiB0aGUgc3RhZ2luZyBmb2xkZXIgYW5kIHdoYXQgYSB0cnkgd3JvdGUgaW50byBpdCwgdGhyb3VnaCBSZW1vdmUtRmlsZVNhZmVseSBvbmx5LiBUaGUgZXhwb3J0IHRoYXQgd2FzIG1vdmVkIHRvIGl0cyBuYW1lIHN0YXlzLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9zdGFnZWQoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHN0YWdlIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRzdGFnZSAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRzdGFnZSAtUmVjdXJzZSAtRmlsZSAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJHIgPSBSZW1vdmUtRmlsZVNhZmVseSAoW3N0cmluZ10kZi5GdWxsTmFtZSkgJElkcwogICAgICAgIGlmICgtbm90ICRyLm9rIC1hbmQgW3N0cmluZ10kci5yZWFzb24gLW5lICdtaXNzaW5nJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ0EgZmlsZSBvZiB0aGUgc3RhZ2luZyBmb2xkZXIgd2FzIGtlcHQ6ICcgKyBbc3RyaW5nXSRyLnJlYXNvbiArICcuJykgfQogICAgfQogICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkc3RhZ2UgLVJlY3Vyc2UgLURpcmVjdG9yeSAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBTb3J0LU9iamVjdCB7ICRfLkZ1bGxOYW1lLkxlbmd0aCB9IC1EZXNjZW5kaW5nKSkgewogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgKFtzdHJpbmddJGQuRnVsbE5hbWUpCiAgICB9CiAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRzdGFnZQp9CmZ1bmN0aW9uIEdldC1TYWZlLXdyaXRlKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICAkbmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRTdGVwKSB7ICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lIH0KICAgIGlmIChbc3RyaW5nXSRFLmFjdGlvbiAtZXEgJ3ZtX2V4cG9ydF9zaGFyZScpIHsKICAgICAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnd3JpdGUuc2hhcmUucHJvbW90ZSc7IHRleHQgPSAnVGhlIGV4cG9ydCBpcyBjb21wbGV0ZSwgd2l0aCBpdHMgbGlzdCBvZiBmaWxlcywgaW4gdGhlIHN0YWdpbmcgZm9sZGVyIG9uIHRoZSBzaGFyZSwgYW5kIGlzIGdpdmVuIGl0cyBmaW5hbCBuYW1lIG5leHQuIFJlc3VtZSBmaW5pc2hlcyB0aGF0OyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9IH0KICAgICAgICBpZiAoJG5hbWUgLWVxICdtYW5pZmVzdCcpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnNoYXJlLm1hbmlmZXN0JzsgdGV4dCA9ICdUaGUgZXhwb3J0IGlzIG9uIHRoZSBzaGFyZSwgaW4gaXRzIHN0YWdpbmcgZm9sZGVyLCBhbmQgaXRzIGZpbGVzIGFyZSBiZWluZyBsaXN0ZWQgYW5kIGNoZWNrc3VtbWVkLiBSZXN1bWUgZG9lcyB0aGF0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9IH0KICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnd3JpdGUuc2hhcmUuc3RhZ2VkJzsgdGV4dCA9ICdUaGUgZXhwb3J0IG1heSBiZSBwYXJ0bHkgd3JpdHRlbiBpbiBhIHN0YWdpbmcgZm9sZGVyIG9uIHRoZSBzaGFyZS4gUmVzdW1lIHdyaXRlcyBpdCBhZ2FpbjsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhhdCBzdGFnaW5nIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIG9uIHRoZSBzaGFyZS4nIH0KICAgIH0KICAgIGlmICgkbmFtZSAtZXEgJ3Byb21vdGUnKSB7CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnByb21vdGUnOyB0ZXh0ID0gJ1RoZSBleHBvcnQgaXMgY29tcGxldGUsIGluIHRoZSBzdGFnaW5nIGZvbGRlciwgYW5kIGlzIG1vdmVkIHRvIGl0cyBmaW5hbCBuYW1lIG5leHQuIFJlc3VtZSBmaW5pc2hlcyB0aGUgbW92ZTsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIHN0YWdlZCBleHBvcnQuJyB9CiAgICB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnd3JpdGUuc3RhZ2VkJzsgdGV4dCA9ICdUaGUgZXhwb3J0IG1heSBiZSBwYXJ0bHkgd3JpdHRlbiBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuIFJlc3VtZSB3cml0ZXMgaXQgYWdhaW47IFJvbGwgYmFjayBkZWxldGVzIHRoZSBwYXJ0aWFsIGV4cG9ydC4nIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgdm1fZXhwb3J0X3NoYXJlIChXMy01KSwga2luZCB3cml0ZTogam9iIChhcyBhYm92ZSwgaW50byBhIHN0YWdpbmcgZm9sZGVyIG9uIHRoZSBzaGFyZSksIG1hbmlmZXN0IChhIHdvcmsgdGFzazogdGhlIHNpemUgYW5kIFNIQS0yNTYgb2YgZXZlcnkKIyBmaWxlLCB3cml0dGVuIGFzIGVhc3lybW0tZXhwb3J0Lmpzb24gaW5zaWRlIHRoZSBleHBvcnQpLCBwcm9tb3RlIChhcyBhYm92ZSkuIFRoZSBvbmx5IHRoaW5nIEVhc3lSTU0gZXZlciBkZWxldGVzIG9uIGEgc2hhcmUgaXMgaW5zaWRlIHRoZQojIHN0YWdpbmcgZm9sZGVyIG9mIHRoZSBzYW1lIG9wZXJhdGlvbiAoVW5kby1kZWxldGVfc2hhcmVfc3RhZ2VkKS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIFRlc3QtVHhTaGFyZVJlcXVpcmVkKCRFKSB7IHJldHVybiAoKEdldC1Qcm9wICRFLnBhcmFtcyAncmVxdWlyZUVuY3J5cHRpb24nKSAtZXEgJHRydWUpIH0KZnVuY3Rpb24gSW52b2tlLVR4U2hhcmVFeHBvcnQoJEUsICRTdGVwKSB7CiAgICAkZm9sZGVyID0gR2V0LVR4UGFyYW0gJEUgJ3BhdGgnCiAgICAkd2h5ID0gR2V0LVNoYXJlUGF0aFJlYXNvbiAkZm9sZGVyICRmYWxzZQogICAgaWYgKCR3aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAkd2h5IH0KICAgIE9wZW4tU2hhcmVGb2xkZXIgJGZvbGRlcgogICAgQXNzZXJ0LVNoYXJlRW5jcnlwdGlvbiAkZm9sZGVyIChUZXN0LVR4U2hhcmVSZXF1aXJlZCAkRSkKICAgICRzdGFnZSA9IEdldC1UeFN0YWdlICRFCiAgICBpZiAoKFRlc3QtU2hhcmVMaW5rVW5kZXIgJGZvbGRlcikgLW9yIChUZXN0LUxpbmtJdGVtICRzdGFnZSkpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdUaGUgcGF0aCBvbiB0aGUgc2hhcmUgZ29lcyB0aHJvdWdoIGEgbGluaywgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkaW50byA9ICRzdGFnZSArICdcYScgKyBbc3RyaW5nXSRTdGVwLmF0dGVtcHQKICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdzdGFnaW5nRm9sZGVyJyAkc3RhZ2UgMCAkdHJ1ZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICB0cnkgeyAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRpbnRvKSB9IGNhdGNoIHsKICAgICAgICBTdG9wLVdpdGggJ3NoYXJlX3VucmVhY2hhYmxlJyAnTm90aGluZyBjb3VsZCBiZSB3cml0dGVuIG9uIHRoZSBzaGFyZS4gVGhpcyBjb21wdXRlcicncyBvd24gYWNjb3VudCAodGhlIGNvbXB1dGVyIG5hbWUgZm9sbG93ZWQgYnkgJCkgbmVlZHMgdGhlIHJpZ2h0IHRvIHdyaXRlIG9uIHRoZSBzaGFyZSBhbmQgb24gdGhlIGZvbGRlci4nCiAgICB9CiAgICByZXR1cm4gKFN0YXJ0LVR4RXhwb3J0ICRFICRpbnRvKQp9CiMgVGhlIFNIQS0yNTYgb2YgYSBmaWxlLCByZWFkIGluIGxhcmdlIGJsb2NrczogR2V0LUZpbGVIYXNoIHJlYWRzIDQgS0IgYXQgYSB0aW1lLCBhbmQgaW4gYSBydW5uZXIgdGFzayB0b29rIG92ZXIgMTYgbWludXRlcyBmb3IgYSA0IEdCIGRpc2sKIyBvbiB0aGUgbGFiIGhvc3Q7IHRoaXMgdG9vayB1bmRlciAyICgyMDI2LTEyLTI2KS4KZnVuY3Rpb24gR2V0LVR4U2hhMjU2KFtzdHJpbmddJFBhdGgpIHsKICAgICRzdHJlYW0gPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5GaWxlU3RyZWFtKCRQYXRoLCBbU3lzdGVtLklPLkZpbGVNb2RlXTo6T3BlbiwgW1N5c3RlbS5JTy5GaWxlQWNjZXNzXTo6UmVhZCwgW1N5c3RlbS5JTy5GaWxlU2hhcmVdOjpSZWFkLCA0MTk0MzA0LCBbU3lzdGVtLklPLkZpbGVPcHRpb25zXTo6U2VxdWVudGlhbFNjYW4pCiAgICB0cnkgewogICAgICAgICRzaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRibG9jayA9IE5ldy1PYmplY3QgYnl0ZVtdIDQxOTQzMDQKICAgICAgICAgICAgd2hpbGUgKCgkbiA9ICRzdHJlYW0uUmVhZCgkYmxvY2ssIDAsICRibG9jay5MZW5ndGgpKSAtZ3QgMCkgeyAkbnVsbCA9ICRzaGEuVHJhbnNmb3JtQmxvY2soJGJsb2NrLCAwLCAkbiwgJG51bGwsIDApIH0KICAgICAgICAgICAgJG51bGwgPSAkc2hhLlRyYW5zZm9ybUZpbmFsQmxvY2soJGJsb2NrLCAwLCAwKQogICAgICAgICAgICByZXR1cm4gKFtTeXN0ZW0uQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJHNoYS5IYXNoKSAtcmVwbGFjZSAnLScsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICB9IGZpbmFsbHkgeyAkc2hhLkRpc3Bvc2UoKSB9CiAgICB9IGZpbmFsbHkgeyAkc3RyZWFtLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtd3JpdGUtbWFuaWZlc3QoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gQHsgd29yayA9IEB7IG5hbWUgPSAnbWFuaWZlc3QnIH0gfSB9CiMgUnVucyBpbiBhIHdvcmsgdGFzazogZXZlcnkgZmlsZSBvZiB0aGUgZmluaXNoZWQgZXhwb3J0IGlzIHJlYWQgYmFjayBmcm9tIHRoZSBzaGFyZSwgYW5kIGl0cyBzaXplIGFuZCBTSEEtMjU2IHdyaXR0ZW4gYmVzaWRlIGl0LiBBbiBpbXBvcnQKIyB3aXRoIGNvcHkgY29tcGFyZXMgaXRzIGNvcHkgd2l0aCB0aGVzZS4KZnVuY3Rpb24gV29yay13cml0ZS1tYW5pZmVzdCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbWFkZSA9IEdldC1UeEV4cG9ydGVkICRFCiAgICBpZiAoJG51bGwgLWVxICRtYWRlKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgZmluaXNoZWQgZXhwb3J0IGlzIG5vdCBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9CiAgICAkcm9vdCA9IFtzdHJpbmddJG1hZGUuRnVsbE5hbWUKICAgICR0cmVlID0gR2V0LVNoYXJlVHJlZSAkcm9vdAogICAgaWYgKCR0cmVlLmxpbmtzLkNvdW50IC1ndCAwKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnVGhlIGV4cG9ydCBmb2xkZXIgb24gdGhlIHNoYXJlIGhvbGRzIGEgbGluaywgc28gaXQgaXMgbm90IHVzZWQuJyB9CiAgICAkcm93cyA9IEAoKQogICAgJGJ5dGVzID0gW2xvbmddMAogICAgZm9yZWFjaCAoJGYgaW4gQCgkdHJlZS5maWxlcyB8IFNvcnQtT2JqZWN0KSkgewogICAgICAgICRyZWwgPSAoW3N0cmluZ10kZikuU3Vic3RyaW5nKCRyb290LlRyaW1FbmQoJ1wnKS5MZW5ndGggKyAxKQogICAgICAgIGlmICgkcmVsIC1lcSAnZWFzeXJtbS1leHBvcnQuanNvbicpIHsgY29udGludWUgfQogICAgICAgIGlmICgoR2V0LVNoYXJlUmVsYXRpdmVSZWFzb24gJHJlbCkgLW5lICcnKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGV4cG9ydCBob2xkcyBhIGZpbGUgdGhhdCBpcyBub3QgZXhwZWN0ZWQ6ICcgKyAkcmVsICsgJy4nKSB9CiAgICAgICAgJHNpemUgPSBbbG9uZ10oR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmIC1Gb3JjZSkuTGVuZ3RoCiAgICAgICAgJGhhc2ggPSBHZXQtVHhTaGEyNTYgKFtzdHJpbmddJGYpCiAgICAgICAgJGJ5dGVzICs9ICRzaXplCiAgICAgICAgJHJvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBhdGggPSAkcmVsOyBzaXplID0gJHNpemU7IHNoYTI1NiA9ICRoYXNoIH0KICAgIH0KICAgICRtYW5pZmVzdCA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB2ZXJzaW9uID0gMTsgb3BJZCA9IFtzdHJpbmddJEUub3BJZDsgdm1JZCA9IChHZXQtVHhQYXJhbSAkRSAndm1JZCcpOyB2bU5hbWUgPSAoR2V0LVR4UGFyYW0gJEUgJ3ZtTmFtZScpOyBnZW5lcmF0aW9uID0gW2ludF0oR2V0LVByb3AgJEUucGFyYW1zICdnZW5lcmF0aW9uJyk7IGNyZWF0ZWRBdCA9IChHZXQtTm93VGV4dCk7IGZpbGVzID0gQCgkcm93cykgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRyb290LlRyaW1FbmQoJ1wnKSArICdcZWFzeXJtbS1leHBvcnQuanNvbicsIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJG1hbmlmZXN0IC1EZXB0aCA1KSkKICAgIHJldHVybiBAeyBmaWxlcyA9ICRyb3dzLkNvdW50OyBieXRlcyA9ICRieXRlcyB9Cn0KIyBSb2xsIGJhY2sgb2YgYW4gZXhwb3J0IHRvIGEgc2hhcmUuIFRoZSBzdGFnaW5nIGZvbGRlciBpcyB0aGUgb25lIHRoaXMgb3BlcmF0aW9uJ3MgSUQgbmFtZXMsIHVuZGVyIHRoZSBmb2xkZXIgb2YgdGhlIHJlcXVlc3QsIGFuZCBub3RoaW5nIG91dHNpZGUKIyBpdCBpcyBsb29rZWQgYXQuIEEgbGluayBhbnl3aGVyZSBpbiBpdCwgb3Igb24gdGhlIHdheSB0byBpdCwgcmVmdXNlcyB0aGUgd2hvbGUgcm9sbCBiYWNrIGJlZm9yZSBhbnl0aGluZyBpcyBkZWxldGVkOyBzbyBkb2VzIGEgZmlsZSBvZiBhIGtpbmQKIyBhbiBleHBvcnQgZG9lcyBub3QgaG9sZCwgb3Igb25lIG5hbWVkIGJ5IHRoZSBJRCBvZiBhbm90aGVyIHZpcnR1YWwgbWFjaGluZSB0aGUgc2VydmVyIGxpc3RzLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9zaGFyZV9zdGFnZWQoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkZm9sZGVyID0gR2V0LVR4UGFyYW0gJEUgJ3BhdGgnCiAgICAkd2h5ID0gR2V0LVNoYXJlUGF0aFJlYXNvbiAkZm9sZGVyICRmYWxzZQogICAgaWYgKCR3aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAkd2h5IH0KICAgICRzdGFnZSA9IEdldC1UeFN0YWdlICRFCiAgICBpZiAoJHN0YWdlIC1ub3RtYXRjaCAnXFxcLmVhc3lybW0tcGFydGlhbC1bMC05YS1mXXs4fSQnKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnVGhlIHN0YWdpbmcgZm9sZGVyIG9mIHRoaXMgb3BlcmF0aW9uIGlzIG5vdCB0aGUgb25lIGV4cGVjdGVkLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgaWYgKC1ub3QgKFRlc3QtU2hhcmVGb2xkZXIgJGZvbGRlcikpIHsgU3RvcC1XaXRoICdzaGFyZV91bnJlYWNoYWJsZScgJ1RoZSBzaGFyZSBjYW5ub3QgYmUgcmVhZCwgc28gbm90aGluZyBpcyBrbm93biBhYm91dCB0aGUgc3RhZ2luZyBmb2xkZXIuIE5vdGhpbmcgd2FzIGRlbGV0ZWQ7IFJvbGwgYmFjayBhZ2FpbiB3aGVuIHRoZSBzaGFyZSBhbnN3ZXJzLicgfQogICAgaWYgKC1ub3QgKFRlc3QtU2hhcmVGb2xkZXIgJHN0YWdlKSkgeyByZXR1cm4gfQogICAgaWYgKChUZXN0LVNoYXJlTGlua1VuZGVyICRmb2xkZXIpIC1vciAoVGVzdC1MaW5rSXRlbSAkc3RhZ2UpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnVGhlIHN0YWdpbmcgZm9sZGVyIG9uIHRoZSBzaGFyZSwgb3IgYSBmb2xkZXIgb24gdGhlIHdheSB0byBpdCwgaXMgYSBsaW5rLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLiBSZW1vdmUgdGhlIGxpbmsgb24gdGhlIGNvbXB1dGVyIHRoYXQgc2VydmVzIHRoZSBzaGFyZSwgdGhlbiBSb2xsIGJhY2sgYWdhaW4uJyB9CiAgICAkdHJlZSA9IEdldC1TaGFyZVRyZWUgJHN0YWdlCiAgICBpZiAoJHRyZWUubGlua3MuQ291bnQgLWd0IDApIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdUaGUgc3RhZ2luZyBmb2xkZXIgb24gdGhlIHNoYXJlIGhvbGRzIGEgbGluaywgc28gbm90aGluZyB3YXMgZGVsZXRlZC4gUmVtb3ZlIHRoZSBsaW5rIG9uIHRoZSBjb21wdXRlciB0aGF0IHNlcnZlcyB0aGUgc2hhcmUsIHRoZW4gUm9sbCBiYWNrIGFnYWluLicgfQogICAgJG93biA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKQogICAgJGxpc3RlZCA9ICRudWxsCiAgICBpZiAoJG51bGwgLW5lICRJZHMpIHsgJGxpc3RlZCA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRJZHMgfQogICAgJGluc2lkZSA9ICRzdGFnZSArICdcJwogICAgZm9yZWFjaCAoJGYgaW4gQCgkdHJlZS5maWxlcykpIHsKICAgICAgICAkZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKFtzdHJpbmddJGYpCiAgICAgICAgaWYgKC1ub3QgJGZ1bGwuU3RhcnRzV2l0aCgkaW5zaWRlLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBpcyBub3QgaW5zaWRlIHRoZSBzdGFnaW5nIGZvbGRlciwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAkbGVhZiA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmdWxsKQogICAgICAgIGlmICgkbGVhZiAtbmUgJ2Vhc3lybW0tZXhwb3J0Lmpzb24nIC1hbmQgLW5vdCAoVGVzdC1FeHBvcnRGaWxlS2luZCAkbGVhZikpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICgnVGhlIHN0YWdpbmcgZm9sZGVyIGhvbGRzIGEgZmlsZSB0aGF0IGFuIGV4cG9ydCBkb2VzIG5vdCAoJyArICRsZWFmICsgJyksIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJykgfQogICAgICAgICRnID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmIChAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nKSAtY29udGFpbnMgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRsZWFmKS5Ub0xvd2VySW52YXJpYW50KCkgLWFuZCBbZ3VpZF06OlRyeVBhcnNlKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkbGVhZiksIFtyZWZdJGcpIC1hbmQgJGcuVG9TdHJpbmcoKSAtbmUgJG93bikgewogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRsaXN0ZWQgLW9yICRsaXN0ZWQgLWNvbnRhaW5zICRnLlRvU3RyaW5nKCkuU3Vic3RyaW5nKDAsIDgpKSB7IFN0b3AtV2l0aCAndmhkX2luX3VzZScgKCdBIGZpbGUgaW4gdGhlIHN0YWdpbmcgZm9sZGVyIGlzIG5hbWVkIGJ5IGFub3RoZXIgdmlydHVhbCBtYWNoaW5lJydzIElEICgnICsgJGxlYWYgKyAnKSwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nKSB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGYgaW4gQCgkdHJlZS5maWxlcykpIHsgUmVtb3ZlLVR4T3duZWRGaWxlIChbc3RyaW5nXSRmKSAkc3RhZ2UgfQogICAgZm9yZWFjaCAoJGQgaW4gQCgkdHJlZS5mb2xkZXJzIHwgU29ydC1PYmplY3QgeyAoW3N0cmluZ10kXykuTGVuZ3RoIH0gLURlc2NlbmRpbmcpKSB7IFJlbW92ZS1UeEVtcHR5Rm9sZGVyIChbc3RyaW5nXSRkKSB9CiAgICBSZW1vdmUtVHhFbXB0eUZvbGRlciAkc3RhZ2UKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBpbXBvcnRfY29weSAodm1faW1wb3J0IG1vZGUgY29weSwgVzMtNSk6IGNvcHkgKG9uZSBCSVRTIGpvYiwgdGhpcyBjb21wdXRlcidzIG93biBhY2NvdW50IHJlYWRpbmcgdGhlIHNoYXJlKSwgY29tcGxldGUsIHZlcmlmeSAoYSB3b3JrCiMgdGFzazogc2l6ZSwgU0hBLTI1NiBhbmQgVGVzdC1WSEQgb2YgZXZlcnkgZmlsZSksIHByb21vdGUgKHRoZSBzdGFnaW5nIGZvbGRlciBpcyBnaXZlbiB0aGUgbWFjaGluZSdzIG5hbWUpLCB0aGVuIHRoZSBpbXBvcnQgb2Yga2luZCBpbXBvcnQgb24KIyB0aGUgbG9jYWwgY29weS4gVGhlIHN0YWdpbmcgZm9sZGVyIGlzIDxkZXN0aW5hdGlvbj5cLmVhc3lybW0tcGFydGlhbC08b3BJZDg+LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4Q29weVN0YWdlKCRFKSB7CiAgICByZXR1cm4gKEpvaW4tUGF0aCAoR2V0LVR4UGFyYW0gJEUgJ2Rlc3RpbmF0aW9uJykgKCcuZWFzeXJtbS1wYXJ0aWFsLScgKyAoW3N0cmluZ10kRS5vcElkKS5TdWJzdHJpbmcoMCwgOCkpKQp9CmZ1bmN0aW9uIEdldC1UeENvcHlGaWxlcygkRSkgeyByZXR1cm4gQChHZXQtUHJvcCAkRS5wYXJhbXMgJ2ZpbGVzJykgfQojIFRha2VzIHRoZSBCSVRTIGpvYnMgd3JpdHRlbiBkb3duIGZvciB0aGlzIG9wZXJhdGlvbiBhd2F5LCBieSB0aGVpciBJRHMuCmZ1bmN0aW9uIFJlbW92ZS1UeENvcHlKb2JzKCRFKSB7CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtbmUgJ2JpdHNKb2InIC1vciBbc3RyaW5nXSRvLnN0YXRlIC1lcSAnZ29uZScpIHsgY29udGludWUgfQogICAgICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJG8udmFsdWUpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkam9iKSB7IFJlbW92ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGpvYiAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAgICAgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScKICAgIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1jb3B5KCRFLCAkU3RlcCwgJFgpIHsKICAgICRzb3VyY2UgPSBHZXQtVHhQYXJhbSAkRSAncGF0aCcKICAgICRkZXN0ID0gR2V0LVR4UGFyYW0gJEUgJ2Rlc3RpbmF0aW9uJwogICAgJHdoeSA9IEdldC1TaGFyZVBhdGhSZWFzb24gJHNvdXJjZSAkZmFsc2UKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJHdoeSB9CiAgICBPcGVuLVNoYXJlRm9sZGVyICRzb3VyY2UKICAgIEFzc2VydC1TaGFyZUVuY3J5cHRpb24gJHNvdXJjZSAoVGVzdC1UeFNoYXJlUmVxdWlyZWQgJEUpCiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRkZXN0KSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRkZXN0IC1QYXRoVHlwZSBDb250YWluZXIpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGRlc3RpbmF0aW9uIGZvbGRlciBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAoR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsJykpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBIGZvbGRlciBvZiB0aGUgbWFjaGluZScncyBuYW1lIGFwcGVhcmVkIGluIHRoZSBkZXN0aW5hdGlvbiwgc28gbm90aGluZyB3YXMgY29waWVkLicgfQogICAgJGZpbGVzID0gR2V0LVR4Q29weUZpbGVzICRFCiAgICAkYmFkID0gR2V0LVNoYXJlTWlzc2luZyAkc291cmNlICRmaWxlcwogICAgaWYgKCRiYWQuQ291bnQgLWd0IDApIHsgU3RvcC1XaXRoICdpbXBvcnRfc2l6ZV9taXNtYXRjaCcgKEdldC1TaGFyZU1pc3NpbmdSZWZ1c2FsIChbc3RyaW5nXSRiYWRbMF0pKSB9CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtbmUgJ2JpdHNKb2InIC1vciBbc3RyaW5nXSRvLnN0YXRlIC1lcSAnZ29uZScpIHsgY29udGludWUgfQogICAgICAgICRvbGQgPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJG8udmFsdWUpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkb2xkIC1hbmQgW3N0cmluZ10kb2xkLkpvYlN0YXRlIC1uZSAnRXJyb3InIC1hbmQgW3N0cmluZ10kb2xkLkpvYlN0YXRlIC1uZSAnQ2FuY2VsbGVkJykgeyBTdG9wLVdpdGggJ2pvYl91bmtub3duJyAnQSBjb3B5IGpvYiBvZiB0aGlzIG9wZXJhdGlvbiBpcyBzdGlsbCB0aGVyZSBhbmQgaXMgbm90IGZpbmlzaGVkLiBJdCBpcyB3YXRjaGVkLCBub3QgcmVwbGFjZWQuJyB9CiAgICB9CiAgICBSZW1vdmUtVHhDb3B5Sm9icyAkRQogICAgJHN0YWdlID0gR2V0LVR4Q29weVN0YWdlICRFCiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJHN0YWdlKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhlIHN0YWdpbmcgZm9sZGVyIGlzIGEgbGluaywgc28gbm90aGluZyB3YXMgY29waWVkLicgfQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3N0YWdpbmdGb2xkZXInICRzdGFnZSAwICR0cnVlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRzb3VyY2VzID0gQCgpCiAgICAkdGFyZ2V0cyA9IEAoKQogICAgZm9yZWFjaCAoJGYgaW4gJGZpbGVzKSB7CiAgICAgICAgJHRhcmdldCA9IEpvaW4tUGF0aCAkc3RhZ2UgKFtzdHJpbmddJGYucGF0aCkKICAgICAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJHRhcmdldCkpCiAgICAgICAgIyBXaGF0IGFuIGVhcmxpZXIgdHJ5IGxlZnQgaW4gaXRzIG93biBzdGFnaW5nIGZvbGRlciBpcyByZXBsYWNlZC4KICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkdGFyZ2V0IC1QYXRoVHlwZSBMZWFmKSB7IFJlbW92ZS1UeE93bmVkRmlsZSAkdGFyZ2V0ICRzdGFnZSB9CiAgICAgICAgJHNvdXJjZXMgKz0gKCRzb3VyY2UuVHJpbUVuZCgnXCcpICsgJ1wnICsgW3N0cmluZ10kZi5wYXRoKQogICAgICAgICR0YXJnZXRzICs9ICR0YXJnZXQKICAgIH0KICAgICRqb2IgPSAkbnVsbAogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsKICAgICAgICAkam9iID0gU3RhcnQtQml0c1RyYW5zZmVyIC1Tb3VyY2UgJHNvdXJjZXMgLURlc3RpbmF0aW9uICR0YXJnZXRzIC1Bc3luY2hyb25vdXMgLVRyYW5zZmVyVHlwZSBEb3dubG9hZCAtUHJpb3JpdHkgRm9yZWdyb3VuZCAtUmV0cnlJbnRlcnZhbCA2MCAtRGlzcGxheU5hbWUgKCdFYXN5Uk1NIGltcG9ydCAnICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgkbnVsbCAtZXEgJGpvYikgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBjb3B5IGpvYiBjb3VsZCBub3QgYmUgc3RhcnRlZCAoJyArICRraW5kICsgJykuJykgfQogICAgJGlkID0gKFtndWlkXSRqb2IuSm9iSWQpLlRvU3RyaW5nKCkKICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdiaXRzSm9iJyAkaWQgMCAkdHJ1ZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICByZXR1cm4gQHsgam9iSWQgPSAkaWQ7IGpvYktpbmQgPSAnYml0cycgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LWNvbXBsZXRlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzdGFnZSA9IEdldC1UeENvcHlTdGFnZSAkRQogICAgJGlkID0gW3N0cmluZ10oR2V0LVByb3AgKEAoJEUuc3RlcHMpWzBdKSAnam9iSWQnKQogICAgaWYgKCRpZCAtZXEgJycpIHsgU3RvcC1XaXRoICdqb2JfdW5rbm93bicgJ1RoZSBJRCBvZiB0aGUgY29weSBqb2Igd2FzIG5vdCB3cml0dGVuIGRvd24sIHNvIHRoZSBqb2IgY2Fubm90IGJlIGZvdW5kLiBOb3RoaW5nIGlzIGFzc3VtZWQ6IFJvbGwgYmFjaywgb3Igc3RhcnQgdGhlIGltcG9ydCBhZ2Fpbi4nIH0KICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsKICAgICAgICBpZiAoW3N0cmluZ10kam9iLkpvYlN0YXRlIC1uZSAnVHJhbnNmZXJyZWQnKSB7IFN0b3AtV2l0aCAnam9iX3Vua25vd24nICdUaGUgY29weSBqb2IgaGFzIG5vdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICAgICB0cnkgeyBDb21wbGV0ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGpvYiAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBjb3B5IGpvYiBjb3VsZCBub3QgYmUgZmluaXNoZWQuJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1UeENvcHlGaWxlcyAkRSkpIHsKICAgICAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAoSm9pbi1QYXRoICRzdGFnZSAoW3N0cmluZ10kZi5wYXRoKSkgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgY29weSBqb2IgZmluaXNoZWQsIGJ1dCBhIGZpbGUgaXMgbm90IGluIHRoZSBzdGFnaW5nIGZvbGRlci4nIH0KICAgIH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LXZlcmlmeSgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiBAeyB3b3JrID0gQHsgbmFtZSA9ICd2ZXJpZnknIH0gfSB9CiMgUnVucyBpbiBhIHdvcmsgdGFzazogZXZlcnkgY29waWVkIGZpbGUgaGFzIHRoZSBzaXplIGFuZCBTSEEtMjU2IHRoZSBleHBvcnQgbGlzdGVkLCBhbmQgZXZlcnkgZGlzayBpcyBhIHNvdW5kIHZpcnR1YWwgaGFyZCBkaXNrLgpmdW5jdGlvbiBXb3JrLWltcG9ydF9jb3B5LXZlcmlmeSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc3RhZ2UgPSBHZXQtVHhDb3B5U3RhZ2UgJEUKICAgICRjb3VudCA9IDAKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LVR4Q29weUZpbGVzICRFKSkgewogICAgICAgICRyZWwgPSBbc3RyaW5nXSRmLnBhdGgKICAgICAgICAkbG9jYWwgPSBKb2luLVBhdGggJHN0YWdlICRyZWwKICAgICAgICAkaXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkbG9jYWwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaXRlbSAtb3IgW2xvbmddJGl0ZW0uTGVuZ3RoIC1uZSBbbG9uZ10kZi5zaXplKSB7IFN0b3AtV2l0aCAnaW1wb3J0X3NpemVfbWlzbWF0Y2gnICgnQSBjb3BpZWQgZmlsZSBpcyBub3QgdGhlIHNpemUgdGhlIGV4cG9ydCBsaXN0ZWQ6ICcgKyAkcmVsICsgJy4gTm90aGluZyB3YXMgcmVnaXN0ZXJlZC4nKSB9CiAgICAgICAgaWYgKChHZXQtVHhTaGEyNTYgJGxvY2FsKSAtbmUgW3N0cmluZ10kZi5zaGEyNTYpIHsgU3RvcC1JbXBvcnRIYXNoTWlzbWF0Y2ggKCdBIGNvcGllZCBmaWxlIGlzIG5vdCB0aGUgZmlsZSB0aGF0IHdhcyBleHBvcnRlZCAoaXRzIGNoZWNrc3VtIGRpZmZlcnMpOiAnICsgJHJlbCArICcuIE5vdGhpbmcgd2FzIHJlZ2lzdGVyZWQuJykgfQogICAgICAgICRjb3VudCsrCiAgICB9CiAgICAjIEFmdGVyIGV2ZXJ5IGZpbGUgaXMgaW4gcGxhY2U6IGEgZGlmZmVyZW5jaW5nIGRpc2sgaXMgdGVzdGVkIHdpdGggaXRzIHBhcmVudHMuCiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1UeENvcHlGaWxlcyAkRSkpIHsKICAgICAgICAkcmVsID0gW3N0cmluZ10kZi5wYXRoCiAgICAgICAgaWYgKEAoJy52aGQnLCAnLnZoZHgnLCAnLmF2aGQnLCAnLmF2aGR4JykgLW5vdGNvbnRhaW5zIFtTeXN0ZW0uSU8uUGF0aF06OkdldEV4dGVuc2lvbigkcmVsKS5Ub0xvd2VySW52YXJpYW50KCkpIHsgY29udGludWUgfQogICAgICAgICRzb3VuZCA9ICRmYWxzZQogICAgICAgIHRyeSB7ICRzb3VuZCA9IFtib29sXShIeXBlci1WXFRlc3QtVkhEIC1QYXRoIChKb2luLVBhdGggJHN0YWdlICRyZWwpIC1FcnJvckFjdGlvbiBTdG9wKSB9IGNhdGNoIHsgJHNvdW5kID0gJGZhbHNlIH0KICAgICAgICBpZiAoLW5vdCAkc291bmQpIHsgU3RvcC1WaGRJbnZhbGlkICgnQSBjb3BpZWQgZGlzayBpcyBub3QgYSBzb3VuZCB2aXJ0dWFsIGhhcmQgZGlzazogJyArICRyZWwgKyAnLiBOb3RoaW5nIHdhcyByZWdpc3RlcmVkLicpIH0KICAgIH0KICAgIHJldHVybiBAeyBmaWxlcyA9ICRjb3VudCB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLWltcG9ydF9jb3B5LXByb21vdGUoJEUsICRTdGVwLCAkWCkgewogICAgJGZpbmFsID0gR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsJwogICAgaWYgKChHZXQtVHhPdXRwdXRWYWx1ZSAkRSAnZm9sZGVyJykgLWVxICRmaW5hbCAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCAtUGF0aFR5cGUgQ29udGFpbmVyKSAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggKEdldC1UeENvcHlTdGFnZSAkRSkpKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LXByb21vdGUoJEUsICRTdGVwLCAkWCkgewogICAgJHN0YWdlID0gR2V0LVR4Q29weVN0YWdlICRFCiAgICAkZmluYWwgPSBHZXQtVHhQYXJhbSAkRSAnZmluYWwnCiAgICBpZiAoJG51bGwgLWVxIChHZXQtUHJvcCAoQCgkRS5zdGVwcylbMl0pICd3b3JrUmVzdWx0JykpIHsgU3RvcC1JbXBvcnRIYXNoTWlzbWF0Y2ggJ1RoZSBjb3B5IHdhcyBub3QgY2hlY2tlZCwgc28gaXQgaXMgbm90IHVzZWQuJyB9CiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBIGZvbGRlciBvZiB0aGUgbWFjaGluZScncyBuYW1lIGFwcGVhcmVkIGluIHRoZSBkZXN0aW5hdGlvbiwgc28gbm90aGluZyB3YXMgbW92ZWQuIFRoZSBjaGVja2VkIGNvcHkgc3RheXMgaW4gaXRzIHN0YWdpbmcgZm9sZGVyLicgfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZmluYWwpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZvbGRlcicgJGZpbmFsIDMgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6TW92ZSgkc3RhZ2UsICRmaW5hbCkKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ3N0YWdpbmdGb2xkZXInKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ3Byb21vdGVkJyB9IH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LWRlZmluZSgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAoSW52b2tlLVN0ZXAtaW1wb3J0LWRlZmluZSAkRSAkU3RlcCAkWCkgfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0X2NvcHktZGVmaW5lKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIChUZXN0LVN0ZXAtaW1wb3J0LWRlZmluZSAkRSAkU3RlcCAkWCkgfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1jaGVja19kaXNrcygkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAoSW52b2tlLVN0ZXAtaW1wb3J0LWNoZWNrX2Rpc2tzICRFICRTdGVwICRYKSB9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LWFkYXB0ZXJzKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIChJbnZva2UtU3RlcC1pbXBvcnQtYWRhcHRlcnMgJEUgJFN0ZXAgJFgpIH0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktcmVhbGl6ZSgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAoSW52b2tlLVN0ZXAtaW1wb3J0LXJlYWxpemUgJEUgJFN0ZXAgJFgpIH0KZnVuY3Rpb24gVGVzdC1TdGVwLWltcG9ydF9jb3B5LXJlYWxpemUoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gKFRlc3QtU3RlcC1pbXBvcnQtcmVhbGl6ZSAkRSAkU3RlcCAkWCkgfQojIFJvbGwgYmFjayBvZiB0aGUgY29weTogdGhlIEJJVFMgam9iLCB0aGVuIHRoZSBmaWxlcyBvZiB0aGUgZXhwb3J0IHRoYXQgdGhpcyBvcGVyYXRpb24gcHV0IGludG8gaXRzIG93biBmb2xkZXIgKHRoZSBzdGFnaW5nIGZvbGRlciwgb3IgdGhlCiMgZm9sZGVyIGl0IGdhdmUgdGhlIG1hY2hpbmUncyBuYW1lKSwgYW5kIHRoZSBmb2xkZXJzIHRoZXkgbGVhdmUgZW1wdHkuIFRoZXkgYXJlIGNvcGllcyBvZiBhbiBleHBvcnQgbmFtZWQgYnkgdGhlIGV4cG9ydGluZyBtYWNoaW5lJ3Mgb3duIElELAojIHdoaWNoIHRoZSBzZXJ2ZXIgbGlzdHMsIHNvIHRoZSBsaXN0IG9mIHJlZ2lzdGVyZWQgSURzIGlzIG5vIGd1aWRlIGhlcmU6IGEgZmlsZSBpcyBrZXB0LCBhbmQgbm90aGluZyBhdCBhbGwgaXMgZGVsZXRlZCwgd2hlbiBhIHZpcnR1YWwgbWFjaGluZSwKIyBwbGFubmVkIG1hY2hpbmUgb3IgY2hlY2twb2ludCBvZiB0aGlzIGNvbXB1dGVyLCBvciBhIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVyLCB1c2VzIGFueSBvZiB0aGVtLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9jb3B5KCRFLCAkU3RlcCwgJElkcykgewogICAgUmVtb3ZlLVR4Q29weUpvYnMgJEUKICAgICRzdGFnZSA9IEdldC1UeENvcHlTdGFnZSAkRQogICAgJGZpbmFsID0gR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsJwogICAgJGZvbGRlcnMgPSBAKCkKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRzdGFnZSAtUGF0aFR5cGUgQ29udGFpbmVyKSB7ICRmb2xkZXJzICs9ICRzdGFnZSB9CiAgICBlbHNlaWYgKChHZXQtVHhPdXRwdXRWYWx1ZSAkRSAnZm9sZGVyJykgLWVxICRmaW5hbCAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyAkZm9sZGVycyArPSAkZmluYWwgfQogICAgZm9yZWFjaCAoJGZvbGRlciBpbiAkZm9sZGVycykgewogICAgICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZvbGRlciAkdHJ1ZSkgLW5lICcnIC1vciAoVGVzdC1SZXBhcnNlVW5kZXIgJGZvbGRlcikpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGUgZm9sZGVyIG9mIHRoZSBjb3B5IGNhbm5vdCBiZSB1c2VkLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgICRmdSA9IEdldC1WbUZpbGVVc2UgQCgkZm9sZGVyKQogICAgICAgICRpbnNpZGUgPSAkZm9sZGVyLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkgKyAnXCcKICAgICAgICBmb3JlYWNoICgka2V5IGluIEAoJGZ1LlJvb3RzLktleXMpKSB7CiAgICAgICAgICAgIGlmICgka2V5IC1lcSAkZm9sZGVyLlRvTG93ZXJJbnZhcmlhbnQoKSAtb3IgJGtleS5TdGFydHNXaXRoKCRpbnNpZGUpKSB7IFN0b3AtV2l0aCAndmhkX2luX3VzZScgJ0EgdmlydHVhbCBtYWNoaW5lIG9mIHRoaXMgY29tcHV0ZXIgdXNlcyB0aGUgY29waWVkIGZvbGRlciwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICB9CiAgICAgICAgJG1pbmUgPSBAKCkKICAgICAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1UeENvcHlGaWxlcyAkRSkpIHsKICAgICAgICAgICAgJHBhdGggPSBKb2luLVBhdGggJGZvbGRlciAoW3N0cmluZ10kZi5wYXRoKQogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgY29udGludWUgfQogICAgICAgICAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJHBhdGgpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGUgY29weSBnb2VzIHRocm91Z2ggYSBsaW5rLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgICAgICBmb3JlYWNoICgkdSBpbiBAKEdldC1EaXNrVXNlcnMgJGZ1LkRpc2sgJHBhdGgpKSB7CiAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kdS5pZCAtbmUgJycgLW9yIC1ub3QgKFtzdHJpbmddJHUubmFtZSkuVG9Mb3dlckludmFyaWFudCgpLlN0YXJ0c1dpdGgoJGluc2lkZSkpIHsgU3RvcC1XaXRoICd2aGRfaW5fdXNlJyAnQSB2aXJ0dWFsIG1hY2hpbmUgb3IgYSBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgdXNlcyBhIGNvcGllZCBmaWxlLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgICAgICB9CiAgICAgICAgICAgICRtaW5lICs9ICRwYXRoCiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRwYXRoIGluICRtaW5lKSB7IFJlbW92ZS1UeE93bmVkRmlsZSAkcGF0aCAkZm9sZGVyIH0KICAgICAgICBmb3JlYWNoICgkZCBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmb2xkZXIgLVJlY3Vyc2UgLURpcmVjdG9yeSAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBTb3J0LU9iamVjdCB7ICRfLkZ1bGxOYW1lLkxlbmd0aCB9IC1EZXNjZW5kaW5nKSkgewogICAgICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChbc3RyaW5nXSRkLkZ1bGxOYW1lKQogICAgICAgIH0KICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmb2xkZXIKICAgIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1pbXBvcnRfY29weSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgJG5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkU3RlcCkgeyAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZSB9CiAgICAkdGV4dCA9ICdUaGUgZXhwb3J0IGlzIGJlaW5nIGNvcGllZCBmcm9tIHRoZSBzaGFyZSBpbnRvIGEgc3RhZ2luZyBmb2xkZXIuIE5vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gUmVzdW1lIHdhdGNoZXMgdGhlIHNhbWUgY29weSBqb2IsIG9yIHN0YXJ0cyBpdCBhZ2FpbjsgUm9sbCBiYWNrIHJlbW92ZXMgdGhlIGpvYiBhbmQgd2hhdCB3YXMgY29waWVkLicKICAgIGlmICgkbmFtZSAtZXEgJ2NvbXBsZXRlJyAtb3IgJG5hbWUgLWVxICd2ZXJpZnknKSB7ICR0ZXh0ID0gJ1RoZSBjb3B5IGlzIGluIGl0cyBzdGFnaW5nIGZvbGRlciBhbmQgaXMgYmVpbmcgY2hlY2tlZC4gTm90aGluZyBpcyByZWdpc3RlcmVkLiBSZXN1bWUgY2hlY2tzIGl0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgY29weS4nIH0KICAgIGlmICgkbmFtZSAtZXEgJ3Byb21vdGUnKSB7ICR0ZXh0ID0gJ1RoZSBjb3B5IHdhcyBjaGVja2VkIGFuZCBpcyBnaXZlbiB0aGUgbWFjaGluZScncyBuYW1lIG5leHQuIE5vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gUmVzdW1lIGdvZXMgb247IFJvbGwgYmFjayBkZWxldGVzIHRoZSBjb3B5LicgfQogICAgaWYgKEAoJ2RlZmluZScsICdjaGVja19kaXNrcycsICdhZGFwdGVycycsICdyZWFsaXplJykgLWNvbnRhaW5zICRuYW1lKSB7ICR0ZXh0ID0gJ1RoZSBjb3B5IGlzIGluIGl0cyBmb2xkZXIgYW5kIGlzIGJlaW5nIGltcG9ydGVkLiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIHJlbW92ZXMgdGhlIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGFuZCB0aGUgY29weS4gSWYgdGhlIG1hY2hpbmUgaXMgYWxyZWFkeSByZWdpc3RlcmVkLCBub3RoaW5nIG9mIGl0IGlzIGRlbGV0ZWQuJyB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaW1wb3J0X2NvcHkuJyArICRuYW1lOyB0ZXh0ID0gJHRleHQgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHN0b3JhZ2VfbW92ZTogdm1fbW92ZV9zdG9yYWdlIGFuZCB2aGRfbW92ZS4gU3RlcCBtb3ZlOiBIeXBlci1WJ3Mgc3RvcmFnZSBtaWdyYXRpb24gdG8gdGhpcyBob3N0LCBzdGFydGVkIGFuZCB0aGVuIHdhdGNoZWQuCiMgVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgY2hhbmdlZCB1bnRpbCBIeXBlci1WIHNheXMgdGhlIG1vdmUgaXMgZG9uZS4gQm90aCBlbmRzIGFyZSByZWNvcmRlZCBiZWZvcmUgYW55dGhpbmcgaXMgd3JpdHRlbjogZm9sZGVycyBmb3IKIyBhIG1vdmUgb2YgdGhlIG1hY2hpbmUncyBmaWxlcywgdGhlIHR3byBkaXNrIGZpbGVzIChuZXZlciB0aGVpciBmb2xkZXJzLCB3aGljaCBtYXkgaG9sZCBvdGhlciBkaXNrcykgZm9yIGEgbW92ZSBvZiBvbmUgZGlzay4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIEdldC1UeE1pZ3JhdGlvblNldHRpbmdzKFtpbnRdJFR5cGUpIHsKICAgIGZvcmVhY2ggKCRpIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtTWlncmF0aW9uU2V0dGluZ0RhdGEpKSB7CiAgICAgICAgaWYgKFtpbnRdJGkuTWlncmF0aW9uVHlwZSAtZXEgJFR5cGUpIHsgcmV0dXJuICRpIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgV2hlcmUgdGhlIG9uZSBkaXNrIG9mIHZoZF9tb3ZlIGlzIHRvIGJlLgpmdW5jdGlvbiBHZXQtVHhEaXNrVGFyZ2V0KCRFKSB7CiAgICByZXR1cm4gKEpvaW4tUGF0aCAoR2V0LVR4UGFyYW0gJEUgJ3BhdGgnKSAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoKEdldC1UeFBhcmFtICRFICdkaXNrUGF0aCcpKSkpCn0KIyBXaGV0aGVyIHRoZSBWTSBhbHJlYWR5IGlzIHdoZXJlIHRoZSBtb3ZlIHdhcyB0byBwdXQgaXQ6IHRoZSBjb25maWd1cmF0aW9uIHJvb3QgYW5kLCB1bmxlc3Mgb25seSB0aGUgY29uZmlndXJhdGlvbiBtb3ZlcywgZXZlcnkgZGlzawojIHVuZGVyIHRoZSBkZXN0aW5hdGlvbjsgZm9yIG9uZSBkaXNrLCB0aGF0IGRpc2sgYXR0YWNoZWQgZnJvbSB0aGUgZGVzdGluYXRpb24uCmZ1bmN0aW9uIFRlc3QtVHhNb3ZlZChbc3RyaW5nXSRWbUlkLCBbc3RyaW5nXSREZXN0LCBbc3RyaW5nXSRTY29wZSA9ICdhbGwnLCBbc3RyaW5nXSREaXNrID0gJycpIHsKICAgICRzeXMgPSBHZXQtVHhTeXN0ZW0gJFZtSWQgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRzeXMpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkc2V0dGluZ3MgPSBHZXQtVHhTZXR0aW5ncyAkc3lzCiAgICBpZiAoJG51bGwgLWVxICRzZXR0aW5ncykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgkRGlzayAtbmUgJycpIHsgcmV0dXJuIChAKEdldC1UeERpc2tzICRzZXR0aW5ncyB8IFdoZXJlLU9iamVjdCB7ICRfLnBhdGguRXF1YWxzKCREaXNrLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSB9KS5Db3VudCAtZXEgMSkgfQogICAgaWYgKC1ub3QgKFtzdHJpbmddJHNldHRpbmdzLkNvbmZpZ3VyYXRpb25EYXRhUm9vdCkuVHJpbUVuZCgnXCcpLkVxdWFscygkRGVzdC5UcmltRW5kKCdcJyksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKCRTY29wZSAtZXEgJ2NvbmZpZycpIHsgcmV0dXJuICR0cnVlIH0KICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LVR4RGlza3MgJHNldHRpbmdzKSkgewogICAgICAgIGlmICgkZC5raW5kIC1lcSAnZGlzaycgLWFuZCAtbm90IChUZXN0LVR4SW5zaWRlICRkLnBhdGggJERlc3QpKSB7IHJldHVybiAkZmFsc2UgfQogICAgfQogICAgcmV0dXJuICR0cnVlCn0KIyBTdGFydHMgSHlwZXItVidzIHN0b3JhZ2UgbWlncmF0aW9uIHdpdGggdGhlIHNldHRpbmdzIGFzIHRoZXkgYXJlIHRvIGJlICgkRGlza3M6IHRoZSBkaXNrIHNldHRpbmdzIHRoYXQgY2hhbmdlLCBub25lIHdoZW4gbm8gZGlzayBtb3ZlcykuCmZ1bmN0aW9uIFN0YXJ0LVR4U3RvcmFnZU1vdmUoJFN5c3RlbSwgJFNldHRpbmdzLCBbc3RyaW5nW11dJERpc2tzKSB7CiAgICAkbXMgPSBHZXQtVHhNaWdyYXRpb25TZXR0aW5ncyAzMjc2OQogICAgaWYgKCRudWxsIC1lcSAkbXMpIHsgU3RvcC1XaXRoICdub3Rfc3VwcG9ydGVkJyAnVGhpcyB2ZXJzaW9uIG9mIEh5cGVyLVYgY2Fubm90IG1vdmUgYSB2aXJ0dWFsIG1hY2hpbmUnJ3Mgc3RvcmFnZSB0aGlzIHdheS4nIH0KICAgICRtaWcgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1pZ3JhdGlvblNlcnZpY2UpWzBdCiAgICAkY2FsbCA9IEB7IENvbXB1dGVyU3lzdGVtID0gJFN5c3RlbTsgTWlncmF0aW9uU2V0dGluZ0RhdGEgPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkbXMpOyBOZXdTeXN0ZW1TZXR0aW5nRGF0YSA9IChDb252ZXJ0VG8tVHhDaW1UZXh0ICRTZXR0aW5ncykgfQogICAgaWYgKCREaXNrcy5Db3VudCAtZ3QgMCkgeyAkY2FsbC5OZXdSZXNvdXJjZVNldHRpbmdEYXRhID0gJERpc2tzIH0KICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgJG1pZyAtTWV0aG9kTmFtZSBNaWdyYXRlVmlydHVhbFN5c3RlbVRvSG9zdCAtQXJndW1lbnRzICRjYWxsIC1FcnJvckFjdGlvbiBTdG9wCiAgICBpZiAoW2ludF0kci5SZXR1cm5WYWx1ZSAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgKFtpbnRdJHIuUmV0dXJuVmFsdWUpIH0KICAgIHJldHVybiBAeyBqb2JJZCA9IChHZXQtVHhKb2JJZCAkcik7IGpvYktpbmQgPSAndm1tcycgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXN0b3JhZ2VfbW92ZS1tb3ZlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRkZXN0ID0gR2V0LVR4UGFyYW0gJEUgJ3BhdGgnCiAgICAjIEEgY2x1c3RlcmVkIG1hY2hpbmUncyBzdG9yYWdlIGdvZXMgdG8gYSBjbHVzdGVyIHNoYXJlZCB2b2x1bWUgKGNsdXN0ZXJfdm1fbW92ZV9zdG9yYWdlKSwgd2hpY2ggaGFzIHJ1bGVzIG9mIGl0cyBvd24uCiAgICAkY3N2ID0gR2V0LVR4UGFyYW0gJEUgJ2NzdlZvbHVtZScKICAgIGlmICgkY3N2IC1uZSAnJykgeyBpZiAoKEdldC1Dc3ZQYXRoUmVhc29uICRkZXN0ICRjc3YpIC1uZSAnJykgeyBTdG9wLVdpdGggJ2Nzdl9wYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0gfQogICAgZWxzZWlmICgoR2V0LVBhdGhSZWFzb24gJGRlc3QpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgJHZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1UeFBhcmFtICRFICd2bUlkJykKICAgICRzeXMgPSBHZXQtVHhTeXN0ZW0gJHZtSWQgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRzeXMpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkc2V0dGluZ3MgPSBHZXQtVHhTZXR0aW5ncyAkc3lzCiAgICAkZGlzayA9IEdldC1UeFBhcmFtICRFICdkaXNrUGF0aCcKICAgIGlmICgkZGlzayAtbmUgJycpIHsKICAgICAgICAkZm91bmQgPSBAKEdldC1UeERpc2tzICRzZXR0aW5ncyB8IFdoZXJlLU9iamVjdCB7ICRfLmtpbmQgLWVxICdkaXNrJyAtYW5kICRfLnBhdGguRXF1YWxzKCRkaXNrLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSB9KQogICAgICAgIGlmICgkZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdkaXNrX2NoYW5nZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIG5vIGxvbmdlciB1c2VzIHRoYXQgZGlzay4nIH0KICAgICAgICAkdGFyZ2V0ID0gR2V0LVR4RGlza1RhcmdldCAkRQogICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICR0YXJnZXQpIHsgU3RvcC1XaXRoICdleGlzdHMnICdUaGF0IGZvbGRlciBhbHJlYWR5IGhhcyBhIGZpbGUgb2YgdGhlIGRpc2snJ3MgbmFtZS4nIH0KICAgICAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnZmlsZScgJGRpc2sgMCAkdHJ1ZSAkbnVsbAogICAgICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmaWxlJyAkdGFyZ2V0IDAgJHRydWUgJG51bGwKICAgICAgICAjIEEgZm9sZGVyIHRoaXMgbW92ZSBtYWtlcyBmb3IgdGhlIGRpc2sgaXMgdGhlIG1hY2hpbmUncyBvd246IGEgZGVsZXRlIG9mIHRoZSBtYWNoaW5lIHRha2VzIGl0IG9uY2UgaXQgaXMgZW1wdHkuCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGRlc3QpKSB7ICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdtYWRlRm9sZGVyJyAkZGVzdCAwICRmYWxzZSAkbnVsbCB9CiAgICAgICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAgICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZGVzdCkKICAgICAgICAkZm91bmRbMF0uc2V0dGluZy5Ib3N0UmVzb3VyY2UgPSBAKCR0YXJnZXQpCiAgICAgICAgcmV0dXJuIChTdGFydC1UeFN0b3JhZ2VNb3ZlICRzeXMgJHNldHRpbmdzIEAoKENvbnZlcnRUby1UeENpbVRleHQgJGZvdW5kWzBdLnNldHRpbmcpKSkKICAgIH0KICAgICRjb25maWdPbmx5ID0gKChHZXQtVHhQYXJhbSAkRSAnc2NvcGUnKSAtZXEgJ2NvbmZpZycpCiAgICAkc291cmNlID0gW3N0cmluZ10kc2V0dGluZ3MuQ29uZmlndXJhdGlvbkRhdGFSb290CiAgICAjIEJvdGggZm9sZGVycyBhcmUgbGVmdG92ZXIgY2FuZGlkYXRlcyAodGhlIHNvdXJjZSBrZWVwcyB3aGF0IHRoZSBtb3ZlIGRpZCBub3QgdGFrZTsgdGhlIHRhcmdldCBob2xkcyBhIGhhbGYgbW92ZSkuIFRoZSBob3N0J3MgdHdvCiAgICAjIGRlZmF1bHQgZm9sZGVycyBhcmUgbmV2ZXIgb2ZmZXJlZCwgYW5kIG5laXRoZXIgaXMgYSBzb3VyY2UgdGhhdCBrZWVwcyBkaXNrcyBvZiB0aGUgbWFjaGluZS4KICAgICRkZWZhdWx0cyA9IEAoKQogICAgJGggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmIGluIEAoW3N0cmluZ10kaC5WaXJ0dWFsTWFjaGluZVBhdGgsIFtzdHJpbmddJGguVmlydHVhbEhhcmREaXNrUGF0aCkpIHsgaWYgKCRmIC1uZSAnJykgeyAkZGVmYXVsdHMgKz0gJGYuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKSB9IH0KICAgICRrZWVwc0Rpc2tzID0gJGNvbmZpZ09ubHkgLWFuZCBAKEdldC1UeERpc2tzICRzZXR0aW5ncyB8IFdoZXJlLU9iamVjdCB7IFRlc3QtVHhJbnNpZGUgJF8ucGF0aCAkc291cmNlIH0pLkNvdW50IC1ndCAwCiAgICBpZiAoJHNvdXJjZSAtbmUgJycgLWFuZCAtbm90ICRrZWVwc0Rpc2tzIC1hbmQgJGRlZmF1bHRzIC1ub3Rjb250YWlucyAkc291cmNlLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkpIHsgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZvbGRlcicgJHNvdXJjZSAwICR0cnVlICRudWxsIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmb2xkZXInICRkZXN0IDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJHJlcyA9IEAoKQogICAgaWYgKCRjb25maWdPbmx5KSB7CiAgICAgICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZGVzdCkKICAgIH0gZWxzZSB7CiAgICAgICAgJGRpc2tzID0gSm9pbi1QYXRoICRkZXN0ICdWaXJ0dWFsIEhhcmQgRGlza3MnCiAgICAgICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZGlza3MpCiAgICAgICAgJHVzZWQgPSBAe30KICAgICAgICBmb3JlYWNoICgkYSBpbiBAKEdldC1UeERpc2tzICRzZXR0aW5ncykpIHsKICAgICAgICAgICAgaWYgKCRhLmtpbmQgLW5lICdkaXNrJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRsZWFmID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGEucGF0aCkKICAgICAgICAgICAgJHRyeSA9IDEKICAgICAgICAgICAgd2hpbGUgKCR1c2VkLkNvbnRhaW5zS2V5KCRsZWFmLlRvTG93ZXJJbnZhcmlhbnQoKSkpIHsKICAgICAgICAgICAgICAgICR0cnkrKwogICAgICAgICAgICAgICAgJGxlYWYgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGEucGF0aCkgKyAnXycgKyBbc3RyaW5nXSR0cnkgKyBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGEucGF0aCkKICAgICAgICAgICAgfQogICAgICAgICAgICAkdXNlZFskbGVhZi5Ub0xvd2VySW52YXJpYW50KCldID0gJHRydWUKICAgICAgICAgICAgJGEuc2V0dGluZy5Ib3N0UmVzb3VyY2UgPSBAKChKb2luLVBhdGggJGRpc2tzICRsZWFmKSkKICAgICAgICAgICAgJHJlcyArPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkYS5zZXR0aW5nKQogICAgICAgIH0KICAgIH0KICAgICRzZXR0aW5ncy5Db25maWd1cmF0aW9uRGF0YVJvb3QgPSAkZGVzdAogICAgJHNldHRpbmdzLlNuYXBzaG90RGF0YVJvb3QgPSAkZGVzdAogICAgJHNldHRpbmdzLlN3YXBGaWxlRGF0YVJvb3QgPSAkZGVzdAogICAgJHNldHRpbmdzLkd1ZXN0U3RhdGVEYXRhUm9vdCA9ICRkZXN0CiAgICByZXR1cm4gKFN0YXJ0LVR4U3RvcmFnZU1vdmUgJHN5cyAkc2V0dGluZ3MgJHJlcykKfQpmdW5jdGlvbiBUZXN0LVN0ZXAtc3RvcmFnZV9tb3ZlLW1vdmUoJEUsICRTdGVwLCAkWCkgewogICAgJGRpc2sgPSAnJwogICAgaWYgKChHZXQtVHhQYXJhbSAkRSAnZGlza1BhdGgnKSAtbmUgJycpIHsgJGRpc2sgPSBHZXQtVHhEaXNrVGFyZ2V0ICRFIH0KICAgIGlmIChUZXN0LVR4TW92ZWQgKENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKSkgKEdldC1UeFBhcmFtICRFICdwYXRoJykgKEdldC1UeFBhcmFtICRFICdzY29wZScpICRkaXNrKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CiMgdmhkX21vdmUgb25seTogdGhlIGRpc2sgYXQgaXRzIG5ldyBwbGFjZSBpcyB0aGUgbWFjaGluZSdzLCBub3QgYSBsZWZ0b3Zlci4gKFVudGlsIHRoZSBtb3ZlIHN1Y2NlZWRlZCBpdCBpcyBvbmUsIHNvIHRoaXMgaXMgYSBzdGVwIG9mIGl0cyBvd24uKQpmdW5jdGlvbiBJbnZva2UtU3RlcC1zdG9yYWdlX21vdmUta2VlcCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkdGFyZ2V0ID0gR2V0LVR4RGlza1RhcmdldCAkRQogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgeyBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAnZmlsZScgLWFuZCBbc3RyaW5nXSRvLnZhbHVlIC1lcSAkdGFyZ2V0KSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ3Byb21vdGVkJyB9IH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1zdG9yYWdlX21vdmUta2VlcCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkdGFyZ2V0ID0gR2V0LVR4RGlza1RhcmdldCAkRQogICAgaWYgKEAoJEUub3V0cHV0cyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8udmFsdWUgLWVxICR0YXJnZXQgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1lcSAncHJvbW90ZWQnIH0pLkNvdW50IC1ndCAwKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CiMgY2x1c3Rlcl92bV9tb3ZlX3N0b3JhZ2Ugb25seTogdGhlIGNsdXN0ZXIncyBjb25maWd1cmF0aW9uIHJlc291cmNlIHJlYWRzIHdoZXJlIHRoZSBtYWNoaW5lJ3MgZmlsZXMgYXJlIG5vdy4KZnVuY3Rpb24gSW52b2tlLVN0ZXAtc3RvcmFnZV9tb3ZlLWNsdXN0ZXJfcmVmcmVzaCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbnVsbCA9IFVwZGF0ZS1DbHVzdGVyVmlydHVhbE1hY2hpbmVDb25maWd1cmF0aW9uIC1WTUlkIChbZ3VpZF0oR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKSkgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1zdG9yYWdlX21vdmUtY2x1c3Rlcl9yZWZyZXNoKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuICdub3Rkb25lJyB9CmZ1bmN0aW9uIEdldC1TYWZlLXN0b3JhZ2VfbW92ZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3N0b3JhZ2VfbW92ZS5tb3ZlJzsgdGV4dCA9ICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBjaGFuZ2VkIHVudGlsIEh5cGVyLVYgcmVwb3J0cyB0aGUgbW92ZSBkb25lOiBpdHMgZmlsZXMgYXJlIGluIHRoZSBvbGQgZm9sZGVyIG9yIGluIHRoZSBuZXcgb25lLiBSZXN1bWUgbG9va3MgYXQgd2hpY2gsIGFuZCBmaW5pc2hlcyB0aGUgbW92ZSBpZiBpdCBpcyBub3QgeWV0IGRvbmUuJyB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGtpbmQgaW1wb3J0OiB2bV9pbXBvcnQuIFN0ZXBzIGRlZmluZSAoYSBwbGFubmVkIFZNIGZyb20gdGhlIGNvbmZpZ3VyYXRpb24pLCBjaGVja19kaXNrcywgYWRhcHRlcnMsIHJlYWxpemUuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtVHhQbGFubmVkT2YoJEUpIHsKICAgICRpZCA9IEdldC1UeE91dHB1dFZhbHVlICRFICdwbGFubmVkVm0nCiAgICBpZiAoJGlkIC1lcSAnJykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZXJlIGlzIG5vIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGZvciB0aGlzIGltcG9ydC4nIH0KICAgICRwbGFubmVkID0gR2V0LVR4U3lzdGVtICRpZCAnTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRwbGFubmVkKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4nIH0KICAgIHJldHVybiAkcGxhbm5lZAp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pbXBvcnQtZGVmaW5lKCRFLCAkU3RlcCwgJFgpIHsKICAgICRpZCA9IEdldC1UeE91dHB1dFZhbHVlICRFICdwbGFubmVkVm0nCiAgICBpZiAoJGlkIC1uZSAnJyAtYW5kICRudWxsIC1uZSAoR2V0LVR4U3lzdGVtICRpZCAnTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0nKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnQtZGVmaW5lKCRFLCAkU3RlcCwgJFgpIHsKICAgICR2bWN4ID0gR2V0LVR4UGFyYW0gJEUgJ3ZtY3gnCiAgICAkcm9vdCA9IEdldC1UeFBhcmFtICRFICdyb290JwogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkdm1jeCkgLW5lICcnIC1vciAoR2V0LVBhdGhSZWFzb24gJHJvb3QpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHZtY3ggLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNvbmZpZ3VyYXRpb24gZmlsZSBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICAkbmV3SWQgPSAoKEdldC1UeFBhcmFtICRFICdtb2RlJykgLWVxICduZXdJZCcpCiAgICAjIEEga2VwdCBJRCBpcyB0aGUgY29uZmlndXJhdGlvbiBmaWxlJ3MgbmFtZSwgc28gdGhlIHBsYW5uZWQgVk0gaXMgam91cm5hbGVkIGJlZm9yZSBpdCBleGlzdHMuIEEgbmV3IElEIGlzIGtub3duIG9ubHkgb25jZSBpdCBkb2VzLgogICAgJGV4cGVjdCA9ICcnCiAgICBpZiAoLW5vdCAkbmV3SWQpIHsKICAgICAgICAkZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJHZtY3gpLCBbcmVmXSRnKSkgeyAkZXhwZWN0ID0gJGcuVG9TdHJpbmcoKSB9CiAgICB9CiAgICBpZiAoJGV4cGVjdCAtbmUgJycpIHsKICAgICAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAncGxhbm5lZFZtJyAkZXhwZWN0IDAgJHRydWUgJG51bGwKICAgICAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgIH0KICAgICRwbGFubmVkID0gSW1wb3J0LVR4UGxhbm5lZCAkdm1jeCAoSm9pbi1QYXRoICRyb290ICdTbmFwc2hvdHMnKSAkbmV3SWQKICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKQogICAgaWYgKCRpZCAtbmUgJGV4cGVjdCkgewogICAgICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdwbGFubmVkVm0nICRpZCAwICR0cnVlICRudWxsCiAgICAgICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICB9CiAgICBpZiAoLW5vdCAoW3N0cmluZ10kcGxhbm5lZC5FbGVtZW50TmFtZSkuRXF1YWxzKChHZXQtVHhQYXJhbSAkRSAndm1OYW1lJyksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsKICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAkaWQpIHsgU2V0LVR4T3V0cHV0c0dvbmUgJEUgJ3BsYW5uZWRWbScgfQogICAgICAgIFN0b3AtVHhDaGFuZ2VkCiAgICB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnQtY2hlY2tfZGlza3MoJEUsICRTdGVwLCAkWCkgewogICAgJHBsYW5uZWQgPSBHZXQtVHhQbGFubmVkT2YgJEUKICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKQogICAgJHJvb3QgPSBHZXQtVHhQYXJhbSAkRSAncm9vdCcKICAgICRzZXR0aW5ncyA9IEdldC1UeFNldHRpbmdzICRwbGFubmVkCiAgICAkZnUgPSBHZXQtVm1GaWxlVXNlIEAoJHJvb3QpCiAgICAkYmFkID0gR2V0LVR4QmFkRGlzayAoUmVzb2x2ZS1UeERpc2tzICRzZXR0aW5ncyAkcm9vdCAkZnUgJGlkICRmYWxzZSkKICAgIGlmICgkbnVsbCAtbmUgJGJhZCkgewogICAgICAgICMgQSBjb25maWd1cmF0aW9uIHRoYXQgbmFtZXMgYSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlciBpcyBuZXZlciB1c2VkOiB0aGUgcGxhbm5lZCBWTSBpcyBkZXN0cm95ZWQsIG5vdGhpbmcgaXMgcmVnaXN0ZXJlZC4KICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAkaWQpIHsgU2V0LVR4T3V0cHV0c0dvbmUgJEUgJ3BsYW5uZWRWbScgfQogICAgICAgIFN0b3AtVHhEaXNrT3V0c2lkZSAkYmFkCiAgICB9CiAgICAkbnVsbCA9IFJlc29sdmUtVHhEaXNrcyAkc2V0dGluZ3MgJHJvb3QgJGZ1ICRpZCAkdHJ1ZQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LWFkYXB0ZXJzKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwbGFubmVkID0gR2V0LVR4UGxhbm5lZE9mICRFCiAgICAkc2V0dGluZ3MgPSBHZXQtVHhTZXR0aW5ncyAkcGxhbm5lZAogICAgJG51bGwgPSBTZXQtVHhBZGFwdGVycyAkc2V0dGluZ3MgKEdldC1UeFBhcmFtICRFICdzd2l0Y2hJZCcpICR0cnVlCiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0LXJlYWxpemUoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ3BsYW5uZWRWbScKICAgIGlmICgkaWQgLW5lICcnIC1hbmQgJG51bGwgLW5lIChHZXQtVHhTeXN0ZW0gJGlkICdNc3ZtX0NvbXB1dGVyU3lzdGVtJykgLWFuZCAkbnVsbCAtZXEgKEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJykpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LXJlYWxpemUoJEUsICRTdGVwLCAkWCkgewogICAgJHBsYW5uZWQgPSBHZXQtVHhQbGFubmVkT2YgJEUKICAgICRpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKQogICAgJGl0ZW1zID0gQChUZXN0LVR4UGxhbm5lZCAkcGxhbm5lZCkKICAgIGlmICgkaXRlbXMuQ291bnQgLWd0IDApIHsgU3RvcC1UeEluY29tcGF0aWJsZSAoW3N0cmluZ10kaXRlbXNbMF0ubWVzc2FnZSkgfQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3ZtJyAkaWQgMyAkZmFsc2UgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgUmVhbGl6ZVBsYW5uZWRTeXN0ZW0gLUFyZ3VtZW50cyBAeyBQbGFubmVkU3lzdGVtID0gJHBsYW5uZWQgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtpbnRdJHIuUmV0dXJuVmFsdWUgLWVxIDApIHsgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9IH0KICAgIGlmIChbaW50XSRyLlJldHVyblZhbHVlIC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAoW2ludF0kci5SZXR1cm5WYWx1ZSkgfQogICAgcmV0dXJuIEB7IGpvYklkID0gKEdldC1UeEpvYklkICRyKTsgam9iS2luZCA9ICd2bW1zJyB9Cn0KIyBSb2xsIGJhY2s6IHRoZSBwbGFubmVkIFZNIGlzIGRlc3Ryb3llZCAob25seSBhIHBsYW5uZWQgVk0sIGJ5IGl0cyBJRCkuIEEgdmlydHVhbCBtYWNoaW5lIHRoYXQgd2FzIHJlYWxpemVkIGlzIG5ldmVyIHRvdWNoZWQuCmZ1bmN0aW9uIFVuZG8tZGVzdHJveV9wbGFubmVkKCRFLCAkU3RlcCwgJElkcykgewogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdwbGFubmVkVm0nIC1vciBbc3RyaW5nXSRvLnN0YXRlIC1lcSAnZ29uZScpIHsgY29udGludWUgfQogICAgICAgIGlmIChSZW1vdmUtVHhQbGFubmVkIChbc3RyaW5nXSRvLnZhbHVlKSkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJyB9IGVsc2UgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBjb3VsZCBub3QgcmVtb3ZlIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZS4nIH0KICAgIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1pbXBvcnQoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgICRuYW1lID0gJycKICAgIGlmICgkbnVsbCAtbmUgJFN0ZXApIHsgJG5hbWUgPSBbc3RyaW5nXSRTdGVwLm5hbWUgfQogICAgJHRleHQgPSAnTm90aGluZyBpcyByZWdpc3RlcmVkLiBBIHBsYW5uZWQgKHVucmVnaXN0ZXJlZCkgdmlydHVhbCBtYWNoaW5lIG1heSBleGlzdDogUmVzdW1lIG1ha2VzIGl0IGFnYWluLCBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nCiAgICBpZiAoJG5hbWUgLWVxICdjaGVja19kaXNrcycpIHsgJHRleHQgPSAnTm90aGluZyBpcyByZWdpc3RlcmVkLiBBIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGV4aXN0cywgYW5kIGl0cyBkaXNrcyBhcmUgYmVpbmcgY2hlY2tlZC4gUmVzdW1lIGdvZXMgb247IFJvbGwgYmFjayByZW1vdmVzIGl0LicgfQogICAgaWYgKCRuYW1lIC1lcSAnYWRhcHRlcnMnKSB7ICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBleGlzdHMgd2l0aCBpdHMgZGlza3MgY2hlY2tlZCwgYW5kIGl0cyBuZXR3b3JrIGFkYXB0ZXJzIGFyZSBiZWluZyBzZXQuIFJlc3VtZSBnb2VzIG9uOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgIGlmICgkbmFtZSAtZXEgJ3JlYWxpemUnKSB7ICR0ZXh0ID0gJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgYmVpbmcgcmVnaXN0ZXJlZC4gUmVzdW1lIGNoZWNrcyB3aGV0aGVyIGl0IGlzIGFuZCBmaW5pc2hlczsgUm9sbCBiYWNrIHJlbW92ZXMgdGhlIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGlmIGl0IGlzIG5vdCByZWdpc3RlcmVkIHlldC4nIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpbXBvcnQuJyArICRuYW1lOyB0ZXh0ID0gJHRleHQgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIGlzb19mZXRjaDogaXNvX2ZldGNoIChXUC1JKS4gU3RlcHM6IGRvd25sb2FkIChhIEJJVFMgam9iIHdyaXRlcyB0aGUgaW1hZ2UgaW50byBhIHBhcnRpYWwgZmlsZSBpbiBhIHN0YWdpbmcgZm9sZGVyIG9mIGl0cyBvd24pLCBjb21wbGV0ZQojICh0aGUgam9iIGlzIGZpbmlzaGVkLCBieSBpdHMgSUQpLCBoYXNoICh0aGUgU0hBLTI1NiBvZiB0aGUgcGFydGlhbCBmaWxlLCBpbiBhIHdvcmsgdGFzayksIHByb21vdGUgKHRoZSBjaGVja2VkIGZpbGUgaXMgcmVuYW1lZCB0byBpdHMgbmFtZSkuCiMgVGhlIElEIG9mIHRoZSBCSVRTIGpvYiBpcyB3cml0dGVuIGRvd24sIGZsdXNoZWQsIGJlZm9yZSB0aGUgc3RlcCBpcyBjYWxsZWQgcnVubmluZywgYW5kIGl0IGlzIHRoZSBvbmx5IHdheSB0aGUgam9iIGlzIGZvdW5kIGFnYWluOiBuZXZlciBieQojIG5hbWUgb3IgYnkgcG9zaXRpb24uIEEgam9iIHRoYXQgY2Fubm90IGJlIGZvdW5kIGlzIG5vdCAiZmFpbGVkIiBhbmQgbm90ICJkb25lIjogdGhlIHN0ZXAgaXMgaW50ZXJydXB0ZWQgYW5kIGEgcGVyc29uIGRlY2lkZXMuIFRoZSBpbWFnZSBoYXMKIyBpdHMgbmFtZSBvbmx5IGFmdGVyIGl0cyBTSEEtMjU2IG1hdGNoZWQgdGhlIG9uZSB0aGUgcmVxdWVzdCBjYXJyaWVkOyB0aGUgc3RhdGUgb2YgYSBqb2IgYWxvbmUgbmV2ZXIgbWFrZXMgaXQgcmVhZHkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtSXNvRmluYWwoJEUpIHsgcmV0dXJuIChHZXQtVHhQYXJhbSAkRSAncGF0aCcpIH0KZnVuY3Rpb24gR2V0LUlzb1BhcnRPZigkRSkgeyByZXR1cm4gKEdldC1Jc29QYXJ0UGF0aCAoR2V0LUlzb0ZpbmFsICRFKSAoW3N0cmluZ10kRS5vcElkKSkgfQpmdW5jdGlvbiBBZGQtSXNvT3V0cHV0T25jZSgkRSwgW3N0cmluZ10kS2luZCwgW3N0cmluZ10kVmFsdWUsIFtpbnRdJFN0ZXApIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAkS2luZCAtYW5kIFtzdHJpbmddJG8udmFsdWUgLWVxICRWYWx1ZSAtYW5kIFtzdHJpbmddJG8uc3RhdGUgLW5lICdnb25lJykgeyByZXR1cm4gfQogICAgfQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJEtpbmQgJFZhbHVlICRTdGVwICR0cnVlICRudWxsCn0KIyBCSVRTIHNheXMgYSBzaXplIGl0IGRvZXMgbm90IGtub3cgYXMgVUludDY0Lk1heFZhbHVlOyB0aGF0IGlzIC0xIGhlcmUsIGFuZCBuZXZlciBhbiBvdmVyZmxvdyBvZiBhIFtsb25nXS4KZnVuY3Rpb24gQ29udmVydFRvLUlzb0J5dGVzKCRWYWx1ZSkgewogICAgJHUgPSBbdWludDY0XTAKICAgIHRyeSB7ICR1ID0gW3VpbnQ2NF0kVmFsdWUgfSBjYXRjaCB7IHJldHVybiBbbG9uZ10tMSB9CiAgICBpZiAoJHUgLWd0IFt1aW50NjRdW2xvbmddOjpNYXhWYWx1ZSkgeyByZXR1cm4gW2xvbmddLTEgfQogICAgcmV0dXJuIFtsb25nXSR1Cn0KIyBUYWtlcyBhd2F5IHdoYXQgYW4gaW1hZ2UgZG93bmxvYWQgbWFkZSwgYnkgdGhlIElEIHdyaXR0ZW4gZG93biBmb3IgaXQ6IHRoZSBqb2IgYW5kIHRoZSBwYXJ0aWFsIGZpbGUgYW5kIGl0cyBmb2xkZXIgKHRoZSByb2xsYmFjayBvZiB0aGUgZG93bmxvYWQgc3RlcCwgd2l0aAojIHRoZSBJRHMgdGhlIGpvdXJuYWwga2VwdCkuIEEgZmFpbHVyZSBvZiBpdCBpcyBub3QgaGlkZGVuIGJ5IGEgcmVmdXNhbCB0aGF0IGZvbGxvd3M6IHRoZSByZWZ1c2FsIGlzIHRoZSBhbnN3ZXIsIFJvbGwgYmFjayBmaW5pc2hlcyB0aGUgcmVzdC4KZnVuY3Rpb24gUmVtb3ZlLUlzb1BhcnRpYWwoJEUpIHsKICAgICRpZHMgPSAkbnVsbAogICAgJHJhdyA9IEdldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRFLm9wSWQpICdpZHMnCiAgICBpZiAoJG51bGwgLW5lICRyYXcgLWFuZCBbc3RyaW5nXSRyYXcgLW5lICcnKSB7ICRpZHMgPSBAKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRyYXcpKSB9CiAgICB0cnkgeyBVbmRvLWRlbGV0ZV9pc29fcGFydCAkRSAkbnVsbCAkaWRzIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFRoZSBzaXplIGNhcCBvZiB0aGUgZG93bmxvYWQgc3RlcCwgcmVhZCBieSB0aGUgcnVubmVyIHdoaWxlIHRoZSBqb2IgZ29lcyAob3B0LWluOiBvbmx5IGEgc3RlcCB3aXRoIGEgR2V0LUNhcC08a2luZD4tPHN0ZXA+IGZ1bmN0aW9uIGhhcyBvbmUpLiBBYm92ZSBpdCB0aGUKIyBqb2IgaXMgY2FuY2VsbGVkIGFuZCB0aGUgcGFydGlhbCBmaWxlIHJlbW92ZWQgYXQgb25jZSwgbm90IGF0IHRoZSBlbmQ7IGEgam9iIHRoYXQgc2VuZHMgYnl0ZXMgYW5kIG5ldmVyIHNheXMgaG93IG1hbnkgdGhlcmUgd2lsbCBiZSBpcyBzdG9wcGVkIHRoZSBzYW1lIHdheS4KZnVuY3Rpb24gR2V0LUNhcC1pc29fZmV0Y2gtZG93bmxvYWQoJEUsICRTdGVwLCAkWCkgewogICAgJGxpbSA9IEdldC1Jc29MaW1pdHMKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBtYXggPSBbbG9uZ10kbGltLm1heEJ5dGVzCiAgICAgICAgY29kZSA9ICdpc29fdG9vX2xhcmdlJwogICAgICAgIHRleHQgPSAnVGhlIGRvd25sb2FkIGlzIGxhcmdlciB0aGFuIHRoZSBzaXplIGFsbG93ZWQsIHNvIGl0IHdhcyBzdG9wcGVkLiBUaGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIHdlcmUgcmVtb3ZlZC4nCiAgICAgICAgdW5rbm93bkNvZGUgPSAnaXNvX3NpemVfdW5rbm93bicKICAgICAgICB1bmtub3duVGV4dCA9ICdUaGUgc2VydmVyIGRpZCBub3Qgc2F5IGhvdyBsYXJnZSB0aGUgZmlsZSBpcywgc28gdGhlIGRvd25sb2FkIHdhcyBzdG9wcGVkLiBUaGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIHdlcmUgcmVtb3ZlZC4nCiAgICB9Cn0KIyBUZWxscyBhIEJJVFMgam9iIChieSBpdHMgSUQpIHRvIHJlZnVzZSBldmVyeSByZWRpcmVjdDogSUJhY2tncm91bmRDb3B5Sm9iSHR0cE9wdGlvbnM6OlNldFNlY3VyaXR5RmxhZ3Mgd2l0aCBCR19IVFRQX1JFRElSRUNUX1BPTElDWV9ESVNBTExPVyAoMHgyMDAgb2YKIyB0aGUgcmVkaXJlY3QgbWFzayAweDcwMCksIHRoZW4gcmVhZHMgdGhlIGZsYWdzIGJhY2suICR0cnVlIG9ubHkgd2hlbiB0aGUgcmVhZC1iYWNrIHNheXMgaXQgaXMgc2V0LiBCSVRTIGhhcyBubyBjbWRsZXQgZm9yIHRoaXM7IHRoZSBpbnRlcmZhY2UgaXMgbm90CiMgSURpc3BhdGNoLCBzbyBpdCBpcyBkZWNsYXJlZCBiZWxvdyAodGhlIG9yZGVyIG9mIHRoZSBtZXRob2RzIGlzIHRoZSBvcmRlciBvZiB0aGUgaW50ZXJmYWNlJ3MgdGFibGUsIGFuZCB0aGUgb25lcyBiZWZvcmUgU2V0U2VjdXJpdHlGbGFncyBhcmUgcGxhY2Vob2xkZXJzKS4KIyBBIGZhaWx1cmUgb2YgYW55IGNhbGwgaXMgYW4gZXhjZXB0aW9uLCB3aGljaCB0aGUgZG93bmxvYWQgc3RlcCB0cmVhdHMgYXMgIm5vdCBzZXQiLiBOT1QgcHJvdmVuIG9uIGEgcmVhbCBob3N0IHlldCAodGhlIHN0YW5kLWlucyByZXBsYWNlIHRoaXMgZnVuY3Rpb24pLgpmdW5jdGlvbiBTZXQtSXNvQml0c05vUmVkaXJlY3QoW3N0cmluZ10kSm9iSWQpIHsKICAgIGlmICgtbm90ICgnRWFzeVJtbS5CaXRzSHR0cCcgLWFzIFt0eXBlXSkpIHsKICAgICAgICBBZGQtVHlwZSAtVHlwZURlZmluaXRpb24gQCcKdXNpbmcgU3lzdGVtOwp1c2luZyBTeXN0ZW0uUnVudGltZS5JbnRlcm9wU2VydmljZXM7Cm5hbWVzcGFjZSBFYXN5Um1tIHsKICAgIFtDb21JbXBvcnQsIEd1aWQoIjVDRTM0QzBELTBEQzktNEMxRi04OTdDLURBQTFCNzhDRUU3QyIpLCBJbnRlcmZhY2VUeXBlKENvbUludGVyZmFjZVR5cGUuSW50ZXJmYWNlSXNJVW5rbm93bildCiAgICBpbnRlcmZhY2UgSUJhY2tncm91bmRDb3B5TWFuYWdlciB7CiAgICAgICAgdm9pZCBDcmVhdGVKb2IoW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLkxQV1N0cildIHN0cmluZyBkaXNwbGF5TmFtZSwgaW50IHR5cGUsIG91dCBHdWlkIGpvYklkLCBbTWFyc2hhbEFzKFVubWFuYWdlZFR5cGUuSVVua25vd24pXSBvdXQgb2JqZWN0IGpvYik7CiAgICAgICAgdm9pZCBHZXRKb2IocmVmIEd1aWQgam9iSWQsIFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5JVW5rbm93bildIG91dCBvYmplY3Qgam9iKTsKICAgICAgICB2b2lkIEVudW1Kb2JzKGludCBmbGFncywgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLklVbmtub3duKV0gb3V0IG9iamVjdCBqb2JzKTsKICAgICAgICB2b2lkIEdldEVycm9yRGVzY3JpcHRpb24oaW50IGhyZXN1bHQsIGludCBsYW5ndWFnZUlkLCBbTWFyc2hhbEFzKFVubWFuYWdlZFR5cGUuTFBXU3RyKV0gb3V0IHN0cmluZyB0ZXh0KTsKICAgIH0KICAgIFtDb21JbXBvcnQsIEd1aWQoIkYxQkQxMDc5LTlGMDEtNEJEQy04MDM2LUYwOUI3MDA5NTA2NiIpLCBJbnRlcmZhY2VUeXBlKENvbUludGVyZmFjZVR5cGUuSW50ZXJmYWNlSXNJVW5rbm93bildCiAgICBpbnRlcmZhY2UgSUJhY2tncm91bmRDb3B5Sm9iSHR0cE9wdGlvbnMgewogICAgICAgIHZvaWQgU2V0Q2xpZW50Q2VydGlmaWNhdGVCeUlEKCk7CiAgICAgICAgdm9pZCBTZXRDbGllbnRDZXJ0aWZpY2F0ZUJ5TmFtZSgpOwogICAgICAgIHZvaWQgUmVtb3ZlQ2xpZW50Q2VydGlmaWNhdGUoKTsKICAgICAgICB2b2lkIEdldENsaWVudENlcnRpZmljYXRlKCk7CiAgICAgICAgdm9pZCBTZXRDdXN0b21IZWFkZXJzKCk7CiAgICAgICAgdm9pZCBHZXRDdXN0b21IZWFkZXJzKCk7CiAgICAgICAgdm9pZCBTZXRTZWN1cml0eUZsYWdzKHVpbnQgZmxhZ3MpOwogICAgICAgIHZvaWQgR2V0U2VjdXJpdHlGbGFncyhvdXQgdWludCBmbGFncyk7CiAgICB9CiAgICBwdWJsaWMgc3RhdGljIGNsYXNzIEJpdHNIdHRwIHsKICAgICAgICBwdWJsaWMgc3RhdGljIHVpbnQgRGlzYWxsb3dSZWRpcmVjdHMoc3RyaW5nIGpvYklkKSB7CiAgICAgICAgICAgIFR5cGUgdCA9IFR5cGUuR2V0VHlwZUZyb21DTFNJRChuZXcgR3VpZCgiNDk5MUQzNEItODBBMS00MjkxLTgzQjYtMzMyODM2NkI5MDk3IikpOwogICAgICAgICAgICBJQmFja2dyb3VuZENvcHlNYW5hZ2VyIG1nciA9IChJQmFja2dyb3VuZENvcHlNYW5hZ2VyKUFjdGl2YXRvci5DcmVhdGVJbnN0YW5jZSh0KTsKICAgICAgICAgICAgR3VpZCBpZCA9IG5ldyBHdWlkKGpvYklkKTsKICAgICAgICAgICAgb2JqZWN0IGpvYjsKICAgICAgICAgICAgbWdyLkdldEpvYihyZWYgaWQsIG91dCBqb2IpOwogICAgICAgICAgICBJQmFja2dyb3VuZENvcHlKb2JIdHRwT3B0aW9ucyBodHRwID0gKElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zKWpvYjsKICAgICAgICAgICAgdWludCBmbGFnczsKICAgICAgICAgICAgaHR0cC5HZXRTZWN1cml0eUZsYWdzKG91dCBmbGFncyk7CiAgICAgICAgICAgIGZsYWdzID0gKGZsYWdzICYgfjB4MDcwMHUpIHwgMHgwMjAwdTsKICAgICAgICAgICAgaHR0cC5TZXRTZWN1cml0eUZsYWdzKGZsYWdzKTsKICAgICAgICAgICAgdWludCBub3c7CiAgICAgICAgICAgIGh0dHAuR2V0U2VjdXJpdHlGbGFncyhvdXQgbm93KTsKICAgICAgICAgICAgcmV0dXJuIG5vdzsKICAgICAgICB9CiAgICB9Cn0KJ0AKICAgIH0KICAgICRmbGFncyA9IFt1aW50MzJdW0Vhc3lSbW0uQml0c0h0dHBdOjpEaXNhbGxvd1JlZGlyZWN0cygkSm9iSWQpCiAgICByZXR1cm4gKCgkZmxhZ3MgLWJhbmQgMHgwNzAwKSAtZXEgMHgwMjAwKQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWlzb19mZXRjaC1kb3dubG9hZCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgICR3aHkgPSBHZXQtSXNvVGFyZ2V0UmVhc29uIChHZXQtVHhQYXJhbSAkRSAnZmluYWxVcmwnKQogICAgaWYgKCR3aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAndXJsX3JlZnVzZWQnICR3aHkgfQogICAgJHdoeSA9IEdldC1Jc29OYW1lUmVhc29uIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZmluYWwpKQogICAgaWYgKCR3aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICR3aHkgfQogICAgJGZvbGRlciA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZpbmFsKQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm9sZGVyKSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgZm9sZGVyIGZvciB0aGUgaW1hZ2UgaXMgbm90IHRoZXJlIGFueSBtb3JlLicgfQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQSBmaWxlIG9mIHRoYXQgbmFtZSBpcyB0aGVyZSBhbHJlYWR5LCBzbyBub3RoaW5nIHdhcyBkb3dubG9hZGVkLicgfQogICAgJHN0YWdlID0gR2V0LUlzb1N0YWdlICRmaW5hbCAoW3N0cmluZ10kRS5vcElkKQogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCkgeyBTdG9wLVdpdGggJ3N0YWdpbmdfcGF0aCcgJ0EgcGFydGlhbCBmaWxlIG9mIHRoaXMgZG93bmxvYWQgaXMgc3RpbGwgdGhlcmUuIFJvbGwgYmFjayByZW1vdmVzIGl0LicgfQogICAgIyBBIGpvYiBvZiBhbiBlYXJsaWVyIHRyeSB0aGF0IGVuZGVkIGluIGFuIGVycm9yIGlzIHJlbW92ZWQsIGJ5IHRoZSBJRCB3cml0dGVuIGRvd24gZm9yIGl0LCBiZWZvcmUgYW5vdGhlciBpcyBtYWRlLiBPbmUgdGhhdCBzdGlsbCBnb2VzIGlzIG5ldmVyCiAgICAjIHJlcGxhY2VkOiBhIHJlc3VtZSB3YXRjaGVzIGl0IChSZXNldC1TdGVwRm9yUmVzdW1lKSwgYW5kIHJlYWNoaW5nIHRoaXMgcG9pbnQgd2l0aCBpdCB0aGVyZSBpcyBhIHJlZnVzYWwuCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtbmUgJ2JpdHNKb2InIC1vciBbc3RyaW5nXSRvLnN0YXRlIC1lcSAnZ29uZScpIHsgY29udGludWUgfQogICAgICAgICRvbGQgPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJG8udmFsdWUpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkb2xkKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnOyBjb250aW51ZSB9CiAgICAgICAgaWYgKFtzdHJpbmddJG9sZC5Kb2JTdGF0ZSAtZXEgJ0Vycm9yJyAtb3IgW3N0cmluZ10kb2xkLkpvYlN0YXRlIC1lcSAnQ2FuY2VsbGVkJykgewogICAgICAgICAgICBSZW1vdmUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRvbGQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAgICAgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScKICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgU3RvcC1Jc29Kb2JVbmtub3duICdBIGRvd25sb2FkIGpvYiBvZiB0aGlzIG9wZXJhdGlvbiBpcyBzdGlsbCB0aGVyZSBhbmQgaXMgbm90IGZpbmlzaGVkLiBJdCBpcyB3YXRjaGVkLCBub3QgcmVwbGFjZWQuJwogICAgfQogICAgIyBXcml0dGVuIGRvd24sIGFuZCBzYXZlZCwgYmVmb3JlIGFueXRoaW5nIGlzIG1hZGUuCiAgICBBZGQtSXNvT3V0cHV0T25jZSAkRSAnc3RhZ2luZ0ZvbGRlcicgJHN0YWdlIDAKICAgIEFkZC1Jc29PdXRwdXRPbmNlICRFICdzdGFnZWRGaWxlJyAkcGFydCAwCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJHN0YWdlKQogICAgIyBBbiBlcnJvciBvZiB0aGUgY21kbGV0IGlzIG5ldmVyIGNvcGllZDogaXRzIHRleHQgbWF5IGhvbGQgdGhlIGFkZHJlc3MgKHdoaWNoIGlzIHNob3duIG5vd2hlcmUpLCBzbyBvbmx5IHRoZSBraW5kIG9mIHRoZSBlcnJvciBpcyBzYWlkLgogICAgJGpvYiA9ICRudWxsCiAgICAka2luZCA9ICcnCiAgICB0cnkgewogICAgICAgICRqb2IgPSBTdGFydC1CaXRzVHJhbnNmZXIgLVNvdXJjZSAoR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsVXJsJykgLURlc3RpbmF0aW9uICRwYXJ0IC1Bc3luY2hyb25vdXMgLVRyYW5zZmVyVHlwZSBEb3dubG9hZCAtUHJpb3JpdHkgRm9yZWdyb3VuZCAtUmV0cnlJbnRlcnZhbCA2MCAtUmV0cnlUaW1lb3V0IDM2MDAgLVByb3h5VXNhZ2UgU3lzdGVtRGVmYXVsdCAtRGlzcGxheU5hbWUgKCdFYXN5Uk1NIGltYWdlICcgKyAoW3N0cmluZ10kRS5vcElkKS5TdWJzdHJpbmcoMCwgOCkpIC1FcnJvckFjdGlvbiBTdG9wCiAgICB9IGNhdGNoIHsgJGtpbmQgPSAkXy5FeGNlcHRpb24uR2V0VHlwZSgpLk5hbWUgfQogICAgaWYgKCRudWxsIC1lcSAkam9iKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGRvd25sb2FkIGpvYiBjb3VsZCBub3QgYmUgc3RhcnRlZCAoJyArICRraW5kICsgJykuJykgfQogICAgJGlkID0gKFtndWlkXSRqb2IuSm9iSWQpLlRvU3RyaW5nKCkKICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdiaXRzSm9iJyAkaWQgMCAkdHJ1ZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAjIEJJVFMgbWFrZXMgaXRzIG93biByZXF1ZXN0IGFuZCBmb2xsb3dzIGl0cyBvd24gcmVkaXJlY3RzLCBvdXRzaWRlIHRoZSBjaGVja3Mgb2YgdGhpcyBzY3JpcHQuIFRoZSBhZGRyZXNzIGl0IHdhcyBnaXZlbiB3YXMgcmVhZCBhbmQgcGFzc2VkIHRob3NlIGNoZWNrczsKICAgICMgbm93IHRoZSBqb2IgaXMgdG9sZCB0byByZWZ1c2UgZXZlcnkgcmVkaXJlY3QsIHNvIGl0IGNhbm5vdCBiZSBzZW50IGFueXdoZXJlIGVsc2UuIFRoZSBqb2IgaXMgaGVsZCAoc3VzcGVuZGVkKSB3aGlsZSB0aGF0IGlzIHNldCBhbmQgcmVhZCBiYWNrLCBhbmQgZ29lcwogICAgIyBvbiBvbmx5IHdoZW4gaXQgaXMuIEEgam9iIHRoYXQgY2Fubm90IGJlIHNldCBpcyByZW1vdmVkIGFuZCBub3RoaW5nIGlzIGRvd25sb2FkZWQ6IHRoZSBkb3dubG9hZCBuZXZlciBydW5zIHdpdGggcmVkaXJlY3RzIGFsbG93ZWQuCiAgICAkc2V0ID0gJGZhbHNlCiAgICAkd2h5ID0gJ3RoZSBmbGFnIHdhcyBub3Qgc2V0JwogICAgdHJ5IHsKICAgICAgICAkaGVsZCA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICBpZiAoJG51bGwgLWVxICRoZWxkKSB7IHRocm93ICdUaGUgZG93bmxvYWQgam9iIHdhcyBub3QgZm91bmQuJyB9CiAgICAgICAgJG51bGwgPSBTdXNwZW5kLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkaGVsZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgICRzZXQgPSAoU2V0LUlzb0JpdHNOb1JlZGlyZWN0ICRpZCkgLWVxICR0cnVlCiAgICAgICAgaWYgKCRzZXQpIHsKICAgICAgICAgICAgJGFnYWluID0gR2V0LUJpdHNKb2JCeUlkICRpZAogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRhZ2FpbikgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfQogICAgICAgICAgICAkbnVsbCA9IFJlc3VtZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGFnYWluIC1Bc3luY2hyb25vdXMgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICB9CiAgICB9IGNhdGNoIHsgJHNldCA9ICRmYWxzZTsgJHdoeSA9ICRfLkV4Y2VwdGlvbi5HZXRUeXBlKCkuTmFtZSB9CiAgICBpZiAoLW5vdCAkc2V0KSB7CiAgICAgICAgJGdvbmUgPSAkZmFsc2UKICAgICAgICB0cnkgewogICAgICAgICAgICAkYmFkID0gR2V0LUJpdHNKb2JCeUlkICRpZAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRiYWQpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkYmFkIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICAgICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgeyBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAnYml0c0pvYicgLWFuZCBbc3RyaW5nXSRvLnZhbHVlIC1lcSAkaWQpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScgfSB9CiAgICAgICAgICAgICRnb25lID0gJHRydWUKICAgICAgICB9IGNhdGNoIHsgJGdvbmUgPSAkZmFsc2UgfQogICAgICAgIGlmICgkZ29uZSkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHRvbGQgdG8gcmVmdXNlIHJlZGlyZWN0cywgc28gaXQgd2FzIHJlbW92ZWQgYW5kIG5vdGhpbmcgd2FzIGRvd25sb2FkZWQgKCcgKyAkd2h5ICsgJykuJykgfQogICAgICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGRvd25sb2FkIGpvYiBjb3VsZCBub3QgYmUgdG9sZCB0byByZWZ1c2UgcmVkaXJlY3RzIGFuZCBjb3VsZCBub3QgYmUgcmVtb3ZlZCAoJyArICR3aHkgKyAnKS4gSXQgaXMgaGVsZDsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJykKICAgIH0KICAgICMgVGhlIHJ1bm5lciB3cml0ZXMgdGhpcyBJRCBpbnRvIHRoZSBzdGVwLCBmbHVzaGVkLCBiZWZvcmUgaXQgY2FsbHMgdGhlIHN0ZXAgcnVubmluZy4KICAgIHJldHVybiBAeyBqb2JJZCA9ICRpZDsgam9iS2luZCA9ICdiaXRzJyB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaXNvX2ZldGNoLWNvbXBsZXRlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRsaW0gPSBHZXQtSXNvTGltaXRzCiAgICAkcGFydCA9IEdldC1Jc29QYXJ0T2YgJEUKICAgICRpZCA9IFtzdHJpbmddKEdldC1Qcm9wIChAKCRFLnN0ZXBzKVswXSkgJ2pvYklkJykKICAgIGlmICgkaWQgLWVxICcnKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIElEIG9mIHRoZSBkb3dubG9hZCBqb2Igd2FzIG5vdCB3cml0dGVuIGRvd24sIHNvIHRoZSBqb2IgY2Fubm90IGJlIGZvdW5kLiBOb3RoaW5nIGlzIGFzc3VtZWQ6IFJvbGwgYmFjaywgb3Igc3RhcnQgdGhlIGRvd25sb2FkIGFnYWluLicgfQogICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgIGlmICgkbnVsbCAtZXEgJGpvYikgewogICAgICAgICMgVGhlIGpvYiBtYXkgaGF2ZSBiZWVuIGZpbmlzaGVkIGJ5IGFuIGVhcmxpZXIgdHJ5IG9mIHRoaXMgc3RlcCBiZWZvcmUgdGhlIHJlY29yZCBvZiBpdCB3YXMgc2F2ZWQ6IHRoZSBmaWxlIGlzIHRoZW4gdGhlcmUsIGFuZCB0aGUgbmV4dCBzdGVwIHN0aWxsIGNoZWNrcyBpdC4KICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCAtUGF0aFR5cGUgTGVhZikgeyByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0gfQogICAgICAgIFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIGRvd25sb2FkIGpvYiBjYW5ub3QgYmUgZm91bmQsIGFuZCB0aGUgcGFydGlhbCBmaWxlIGlzIG5vdCB0aGVyZS4gTm90aGluZyBpcyBhc3N1bWVkOiBSb2xsIGJhY2ssIG9yIHN0YXJ0IHRoZSBkb3dubG9hZCBhZ2Fpbi4nCiAgICB9CiAgICBpZiAoW3N0cmluZ10kam9iLkpvYlN0YXRlIC1uZSAnVHJhbnNmZXJyZWQnKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIGRvd25sb2FkIGpvYiBoYXMgbm90IGZpbmlzaGVkLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgIyBCSVRTIHNheXMgYSBzaXplIGl0IGRvZXMgbm90IGtub3cgYXMgVUludDY0Lk1heFZhbHVlLCB3aGljaCBkb2VzIG5vdCBmaXQgYSBbbG9uZ106IGl0IGlzIC0xIGhlcmUgKG5ldmVyIGFuIGV4Y2VwdGlvbiksIGFuZCBhIHNpemUgdGhhdCB3YXMgbmV2ZXIgc2FpZCBpcwogICAgIyBub3QgYSBzaXplIHRoYXQgY2FuIGJlIGNoZWNrZWQgYWdhaW5zdCB0aGUgY2FwLCBzbyB0aGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFyZSByZW1vdmVkLgogICAgJHRvdGFsID0gQ29udmVydFRvLUlzb0J5dGVzICRqb2IuQnl0ZXNUb3RhbAogICAgJGdvdCA9IENvbnZlcnRUby1Jc29CeXRlcyAkam9iLkJ5dGVzVHJhbnNmZXJyZWQKICAgIGlmICgkdG90YWwgLWx0IDAgLW9yICRnb3QgLWx0IDApIHsKICAgICAgICBSZW1vdmUtSXNvUGFydGlhbCAkRQogICAgICAgIFN0b3AtV2l0aCAnaXNvX3NpemVfdW5rbm93bicgJ1RoZSBzaXplIG9mIHRoZSBkb3dubG9hZCB3YXMgbmV2ZXIgc2FpZCwgc28gaXQgY2Fubm90IGJlIGNoZWNrZWQgYWdhaW5zdCB0aGUgc2l6ZSBhbGxvd2VkLiBUaGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIHdlcmUgcmVtb3ZlZC4nCiAgICB9CiAgICBpZiAoJHRvdGFsIC1ndCAkbGltLm1heEJ5dGVzIC1vciAkZ290IC1ndCAkbGltLm1heEJ5dGVzKSB7CiAgICAgICAgUmVtb3ZlLUlzb1BhcnRpYWwgJEUKICAgICAgICBTdG9wLVdpdGggJ2lzb190b29fbGFyZ2UnICdUaGUgZG93bmxvYWQgaXMgbGFyZ2VyIHRoYW4gdGhlIHNpemUgYWxsb3dlZCwgc28gaXQgd2FzIG5vdCBmaW5pc2hlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQogICAgIyBUaGUgdGV4dCBvZiBhbiBlcnJvciBvZiB0aGlzIGNtZGxldCBpcyBub3QgY29waWVkIGVpdGhlciAodGhlIGpvYiBrbm93cyB0aGUgYWRkcmVzcykuCiAgICAka2luZCA9ICcnCiAgICB0cnkgeyBDb21wbGV0ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGpvYiAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGtpbmQgPSAkXy5FeGNlcHRpb24uR2V0VHlwZSgpLk5hbWUgfQogICAgaWYgKCRraW5kIC1uZSAnJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIGZpbmlzaGVkICgnICsgJGtpbmQgKyAnKS4nKSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCAtUGF0aFR5cGUgTGVhZikpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBkb3dubG9hZCBqb2IgZmluaXNoZWQsIGJ1dCB0aGUgcGFydGlhbCBmaWxlIGlzIG5vdCB0aGVyZS4nIH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWlzb19mZXRjaC1oYXNoKCRFLCAkU3RlcCwgJFgpIHsKICAgIHJldHVybiBAeyB3b3JrID0gQHsgbmFtZSA9ICdoYXNoJyB9IH0KfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2s6IHRoZSBTSEEtMjU2IG9mIHRoZSB3aG9sZSBwYXJ0aWFsIGZpbGUsIGNvbXBhcmVkIHdpdGggdGhlIG9uZSB0aGUgcmVxdWVzdCBjYXJyaWVkLiBBIGZpbGUgdGhhdCBpcyBub3QgdGhlIG9uZSBhc2tlZCBmb3IgaXMgb2Ygbm8gdXNlCiMgdG8gYW55b25lIGFuZCBpcyBkZWxldGVkIGF0IG9uY2UsIHRocm91Z2ggdGhlIG1vZHVsZSdzIG9uZSBkZWxldGluZyBoZWxwZXI7IHRoZSBzdGVwIHRoZW4gZW5kcyB0aGUgb3BlcmF0aW9uIChvbkZhaWwgZW5kKS4KZnVuY3Rpb24gV29yay1pc29fZmV0Y2gtaGFzaCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbGltID0gR2V0LUlzb0xpbWl0cwogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCAtUGF0aFR5cGUgTGVhZikpIHsgU3RvcC1Jc29Kb2JVbmtub3duICdUaGUgcGFydGlhbCBmaWxlIGlzIG5vdCB0aGVyZSB0byBiZSBjaGVja2VkLicgfQogICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJHBhcnQgLUZvcmNlCiAgICBpZiAoW2xvbmddJGl0ZW0uTGVuZ3RoIC1sZSAwKSB7IFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgZG93bmxvYWRlZCBmaWxlIGlzIGVtcHR5LicgfQogICAgaWYgKFtsb25nXSRpdGVtLkxlbmd0aCAtZ3QgJGxpbS5tYXhCeXRlcykgeyBTdG9wLVdpdGggJ2lzb190b29fbGFyZ2UnICdUaGUgZG93bmxvYWRlZCBmaWxlIGlzIGxhcmdlciB0aGFuIHRoZSBzaXplIGFsbG93ZWQuJyB9CiAgICAkd2FudCA9IChHZXQtVHhQYXJhbSAkRSAnc2hhMjU2JykuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZ290ID0gKEdldC1GaWxlSGFzaCAtTGl0ZXJhbFBhdGggJHBhcnQgLUFsZ29yaXRobSBTSEEyNTYgLUVycm9yQWN0aW9uIFN0b3ApLkhhc2guVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGdvdCAtbmUgJHdhbnQpIHsKICAgICAgICAkZ29uZSA9IFJlbW92ZS1GaWxlU2FmZWx5ICRwYXJ0ICRudWxsCiAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoR2V0LUlzb1N0YWdlIChHZXQtSXNvRmluYWwgJEUpIChbc3RyaW5nXSRFLm9wSWQpKQogICAgICAgIGlmICgkZ29uZS5vaykgeyBTdG9wLUlzb0hhc2hNaXNtYXRjaCAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBub3QgdGhlIG9uZSB0aGF0IHdhcyBhc2tlZCBmb3I6IGl0cyBTSEEtMjU2IGlzIGRpZmZlcmVudC4gVGhlIGZpbGUgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZGVkIGZpbGUgaXMgbm90IHRoZSBvbmUgdGhhdCB3YXMgYXNrZWQgZm9yOiBpdHMgU0hBLTI1NiBpcyBkaWZmZXJlbnQuIFRoZSBmaWxlIGlzIGtlcHQgaW4gaXRzIHBhcnRpYWwgZm9sZGVyOyBpdCBpcyBuZXZlciB1c2VkLicKICAgIH0KICAgIHJldHVybiBAeyBzaGEyNTYgPSAkZ290OyBzaXplQnl0ZXMgPSBbbG9uZ10kaXRlbS5MZW5ndGg7IGxhc3RXcml0ZVRpY2tzID0gW2xvbmddJGl0ZW0uTGFzdFdyaXRlVGltZVV0Yy5UaWNrcyB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLWlzb19mZXRjaC1wcm9tb3RlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRmaW5hbCA9IEdldC1Jc29GaW5hbCAkRQogICAgaWYgKChHZXQtVHhPdXRwdXRWYWx1ZSAkRSAnZmlsZScpIC1lcSAkZmluYWwgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwgLVBhdGhUeXBlIExlYWYpIC1hbmQgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAoR2V0LUlzb1BhcnRPZiAkRSkpKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWlzb19mZXRjaC1wcm9tb3RlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRmaW5hbCA9IEdldC1Jc29GaW5hbCAkRQogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICAkd2FudCA9IChHZXQtVHhQYXJhbSAkRSAnc2hhMjU2JykuVG9Mb3dlckludmFyaWFudCgpCiAgICAjIE5ldmVyIHJlYWR5IGZyb20gdGhlIGpvYidzIHN0YXRlOiBvbmx5IGEgaGFzaCB0aGF0IHdhcyBjb21wdXRlZCwgYW5kIHRoYXQgbWF0Y2hlZCwgYW5kIGEgZmlsZSB0aGF0IGlzIHRoZSBvbmUgaXQgd2FzIGNvbXB1dGVkIG9uLgogICAgJGNoZWNrZWQgPSBHZXQtUHJvcCAoQCgkRS5zdGVwcylbMl0pICd3b3JrUmVzdWx0JwogICAgaWYgKCRudWxsIC1lcSAkY2hlY2tlZCAtb3IgW3N0cmluZ10oR2V0LVByb3AgJGNoZWNrZWQgJ3NoYTI1NicpIC1uZSAkd2FudCkgeyBTdG9wLUlzb0hhc2hNaXNtYXRjaCAnVGhlIGRvd25sb2FkIHdhcyBub3QgY2hlY2tlZCwgc28gaXQgaXMgbm90IHVzZWQuJyB9CiAgICAkaXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkcGFydCAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGl0ZW0pIHsgU3RvcC1Jc29Kb2JVbmtub3duICdUaGUgY2hlY2tlZCBwYXJ0aWFsIGZpbGUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKFtsb25nXSRpdGVtLkxlbmd0aCAtbmUgW2xvbmddKEdldC1Qcm9wICRjaGVja2VkICdzaXplQnl0ZXMnKSAtb3IgW2xvbmddJGl0ZW0uTGFzdFdyaXRlVGltZVV0Yy5UaWNrcyAtbmUgW2xvbmddKEdldC1Qcm9wICRjaGVja2VkICdsYXN0V3JpdGVUaWNrcycpKSB7CiAgICAgICAgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBwYXJ0aWFsIGZpbGUgY2hhbmdlZCBhZnRlciBpdCB3YXMgY2hlY2tlZCwgc28gaXQgaXMgbm90IHVzZWQuJwogICAgfQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQSBmaWxlIG9mIHRoYXQgbmFtZSBhcHBlYXJlZCwgc28gbm90aGluZyB3YXMgbW92ZWQuIFRoZSBjaGVja2VkIGRvd25sb2FkIHN0YXlzIGluIGl0cyBwYXJ0aWFsIGZvbGRlci4nIH0KICAgICMgSm91cm5hbGVkIGJlZm9yZSBpdCBpcyBtYWRlIChpdCBpcyB0aGUgZmluYWwgbmFtZSksIGFuZCB0aGUgcmVjb3JkIG9mIHRoZSBjaGVjayBpcyBrZXB0IGZvciB0aGUgbGlzdC4gQSByZWNvcmQgdGhhdCBjYW5ub3QgYmUgd3JpdHRlbiBjb3N0cyBvbmx5IHRoZSBzaG93biBoYXNoLgogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZpbGUnICRmaW5hbCAzICRmYWxzZSAoW2xvbmddJGl0ZW0uTGVuZ3RoKQogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICB0cnkgewogICAgICAgIFdyaXRlLUlzb1JlY29yZCAkZmluYWwgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gJGZpbmFsOyBzaGEyNTYgPSAkd2FudDsgc2l6ZUJ5dGVzID0gW2xvbmddJGl0ZW0uTGVuZ3RoOyBsYXN0V3JpdGVVdGMgPSAkaXRlbS5MYXN0V3JpdGVUaW1lVXRjLlRvU3RyaW5nKCdvJyk7IGZldGNoZWRBdCA9IChHZXQtTm93VGV4dCk7IGhvc3QgPSAoW1VyaV0oR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsVXJsJykpLklkbkhvc3QgfSkKICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06Ok1vdmUoJHBhcnQsICRmaW5hbCkKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ3N0YWdlZEZpbGUnKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ3Byb21vdGVkJyB9IH0KICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgKEdldC1Jc29TdGFnZSAkZmluYWwgKFtzdHJpbmddJEUub3BJZCkpCiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQojIFJvbGwgYmFjazogdGhlIEJJVFMgam9iLCBieSB0aGUgSUQgd3JpdHRlbiBkb3duIGZvciBpdCwgYW5kIHRoZSBwYXJ0aWFsIGZpbGUgYW5kIGl0cyBmb2xkZXIuIE5vdGhpbmcgZWxzZSBpcyB0b3VjaGVkOyBhIGZpbmlzaGVkIGltYWdlIGlzIG5ldmVyIGhlcmUuCmZ1bmN0aW9uIFVuZG8tZGVsZXRlX2lzb19wYXJ0KCRFLCAkU3RlcCwgJElkcykgewogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdiaXRzSm9iJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkam9iID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRvLnZhbHVlKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGpvYikgeyBSZW1vdmUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgICAgIFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnCiAgICB9CiAgICAkcGFydCA9IEdldC1Jc29QYXJ0T2YgJEUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRwYXJ0IC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJHIgPSBSZW1vdmUtRmlsZVNhZmVseSAkcGFydCAkSWRzCiAgICAgICAgaWYgKC1ub3QgJHIub2sgLWFuZCBbc3RyaW5nXSRyLnJlYXNvbiAtbmUgJ21pc3NpbmcnKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIHBhcnRpYWwgZmlsZSB3YXMga2VwdDogJyArIFtzdHJpbmddJHIucmVhc29uICsgJy4nKSB9CiAgICB9CiAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChHZXQtSXNvU3RhZ2UgKEdldC1Jc29GaW5hbCAkRSkgKFtzdHJpbmddJEUub3BJZCkpCn0KZnVuY3Rpb24gR2V0LVNhZmUtaXNvX2ZldGNoKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICAkbmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRTdGVwKSB7ICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lIH0KICAgIGlmICgkbmFtZSAtZXEgJ3Byb21vdGUnKSB7CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ2lzb19mZXRjaC5wcm9tb3RlJzsgdGV4dCA9ICdUaGUgaW1hZ2UgaXMgY29tcGxldGUgYW5kIGl0cyBTSEEtMjU2IG1hdGNoZWQuIEl0IGlzIGluIGl0cyBwYXJ0aWFsIGZvbGRlciBhbmQgaXMgcmVuYW1lZCB0byBpdHMgbmFtZSBuZXh0LiBSZXN1bWUgZmluaXNoZXMgdGhhdDsgUm9sbCBiYWNrIGRlbGV0ZXMgaXQuJyB9CiAgICB9CiAgICBpZiAoJG5hbWUgLWVxICdoYXNoJykgewogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2guaGFzaCc7IHRleHQgPSAnVGhlIGltYWdlIGlzIGRvd25sb2FkZWQgYW5kIGlzIGJlaW5nIGNoZWNrZWQuIEl0IGRvZXMgbm90IGhhdmUgaXRzIG5hbWUgeWV0IGFuZCBub3RoaW5nIGNhbiB1c2UgaXQuIFJlc3VtZSBjaGVja3MgaXQgYWdhaW47IFJvbGwgYmFjayBkZWxldGVzIGl0LicgfQogICAgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ2lzb19mZXRjaC5kb3dubG9hZCc7IHRleHQgPSAnVGhlIGltYWdlIGlzIGJlaW5nIGRvd25sb2FkZWQgaW50byBhIHBhcnRpYWwgZmlsZSBpbiBhIGZvbGRlciBvZiBpdHMgb3duLCBhbmQgaGFzIG5vIG5hbWUgeWV0LiBSZXN1bWUgd2F0Y2hlcyB0aGUgc2FtZSBkb3dubG9hZCBqb2IgYnkgaXRzIElELCBvciBkb3dubG9hZHMgYWdhaW4gaWYgaXQgZmFpbGVkOyBSb2xsIGJhY2sgcmVtb3ZlcyB0aGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlLicgfQp9Cg=='))
$HvStepsSha = '56903694c72ef7097de0769c3c796af104eafee3796f3f6b0a9c97d459b1a147'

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
