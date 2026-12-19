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
        'reverse|replica|failed_over_waiting_completion',
        'reverse|replica|failed_over',
        'remove|primary|ready_for_initial_replication',
        'remove|primary|initial_replication_in_progress',
        'remove|primary|waiting_for_initial_replication',
        'remove|primary|replicating',
        'remove|primary|suspended',
        'remove|primary|error',
        'remove|primary|resynchronize_suspended',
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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojIEEgQklUUyBqb2IgYnkgaXRzIElELCBhY3Jvc3MgZXZlcnkgdXNlciBhbmQgc2Vzc2lvbiAodGhlIHJ1bm5lciBpcyBTWVNURU0sIGFuZCBhIHJlc3VtZSBtYXkgY29tZSBmcm9tIGFub3RoZXIgc2Vzc2lvbikuIEdldC1CaXRzVHJhbnNmZXIgY2Fubm90IHRha2UgLUpvYklkCiMgd2l0aCAtQWxsVXNlcnMgb24gV2luZG93cyBQb3dlclNoZWxsIDUuMSAodGhlIHBhcmFtZXRlciBzZXQgY2Fubm90IGJlIHJlc29sdmVkKSwgc28gdGhlIGxpc3QgaXMgZmlsdGVyZWQ7IG5vdCBmb3VuZCBpcyAkbnVsbCwgbmV2ZXIgYW4gZXJyb3IuCmZ1bmN0aW9uIEdldC1CaXRzSm9iQnlJZCgkZm5fSWQpIHsKICAgICRmbl93YW50ID0gKFtzdHJpbmddJGZuX0lkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9oaXQgPSBAKEdldC1CaXRzVHJhbnNmZXIgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSm9iSWQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5faGl0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX2hpdFswXQp9CmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkZm5fb2ssICRmbl9kYXRhLCAkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgICRmbl9yID0gW29yZGVyZWRdQHsgb2sgPSAkZm5fb2s7IHZlcnNpb24gPSAkdmVyc2lvbjsgZGF0YSA9ICRmbl9kYXRhOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgtbm90ICRmbl9vaykgeyAkZm5fci5lcnJvciA9IFtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fY29kZTsgbWVzc2FnZSA9ICRmbl9tZXNzYWdlIH0gfQogICAgW0NvbnNvbGVdOjpPdXQuV3JpdGVMaW5lKCdFQVNZUk1NLVdJTk1PRC1SRVNVTFQtVjEgJyArIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3IgLUNvbXByZXNzIC1EZXB0aCA4KSkKfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICBXcml0ZS1SZXN1bHQgJGZhbHNlICRudWxsICRmbl9jb2RlICRmbl9tZXNzYWdlCiAgICBleGl0IDAKfQpmdW5jdGlvbiBUZXN0LVBhcmFtKCRmbl9uYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAkcC5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkKfQpmdW5jdGlvbiBHZXQtVGV4dCgkZm5fbywgJGZuX25hbWUpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX28gJGZuX25hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl92Cn0KZnVuY3Rpb24gR2V0LVV0Y1RleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl92KS5Ub1VuaXZlcnNhbFRpbWUoKS5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzc1onKQp9CiMgQW4gZW51bSdzIG5hbWUgYXMgc25ha2VfY2FzZSB0ZXh0ICgiUnVubmluZ0NyaXRpY2FsIiBpcyAicnVubmluZ19jcml0aWNhbCIpLiBTdGF0ZXMsIGhlYWx0aCBhbmQgc3RhdHVzZXMgYXJlIHJlYWQgYXMgZW51bXMgYW5kCiMgbmV2ZXIgYXMgdGhlIHdvcmRzIGEgY21kbGV0IHByaW50cywgd2hpY2ggYSBsYW5ndWFnZSBwYWNrIHRyYW5zbGF0ZXMgKEFEUi0wMDk5IHNlY3Rpb24gNS4xKS4KZnVuY3Rpb24gQ29udmVydFRvLUVudW1UZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtyZWdleF06OlJlcGxhY2UoJGZuX3YuVG9TdHJpbmcoKSwgJyg/PD1bYS16MC05XSkoPz1bQS1aXSknLCAnXycpKS5Ub0xvd2VySW52YXJpYW50KCkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tR3VpZFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KIyBBIE1BQyBhcyBhYTpiYjpjYzpkZDplZTpmZiwgb3IgJycgZm9yIGFuIHVuYXNzaWduZWQgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTWFjVGV4dCgkZm5fdikgewogICAgJGZuX3MgPSAoW3N0cmluZ10kZm5fdikuUmVwbGFjZSgnLScsICcnKS5SZXBsYWNlKCc6JywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9zLkxlbmd0aCAtbmUgMTIgLW9yICRmbl9zIC1lcSAnMDAwMDAwMDAwMDAwJykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICgkZm5fcyAtcmVwbGFjZSAnKC4uKSg/ISQpJywgJyQxOicpCn0KIyBDb21wYWN0IEpTT04gb2YgYSB2YWx1ZSBhcyB0ZXh0LCBhdCBtb3N0IDMsOTAwIGNoYXJhY3RlcnMsIGZvciBhIHJlc3VsdCdzIG9sZCBhbmQgbmV3IHZhbHVlcyAodGhlIGF1ZGl0IGNvcGllcyBvbmx5IHRleHQpLgpmdW5jdGlvbiBDb252ZXJ0VG8tQXVkaXRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fdCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdiAtQ29tcHJlc3MgLURlcHRoIDYKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDM5MDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzg5NykgKyAnLi4uJyB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyBBIENJTSBtZXRob2QncyByZXR1cm4gY29kZTogMCBpcyBkb25lLCA0MDk2IHN0YXJ0ZWQgYSBqb2IuIFRoZSBvdGhlcnMgYXJlIEh5cGVyLVYncyBvd24sIG1hcHBlZCBieSBudW1iZXIsIG5ldmVyIGJ5IHRleHQuCmZ1bmN0aW9uIFN0b3AtRm9yQ2ltQ29kZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMzI3NjggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZXBvcnRlZCB0aGF0IHRoZSBvcGVyYXRpb24gZmFpbGVkLicgfQogICAgICAgIDMyNzY5IHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgICAgICAzMjc3MCB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgSHlwZXItViB2ZXJzaW9uIGRvZXMgbm90IHN1cHBvcnQgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3MyB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlZnVzZWQgYSBwYXJhbWV0ZXIgb2YgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NCB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ1RoZSBvYmplY3QgaXMgaW4gdXNlIGJ5IGFub3RoZXIgSHlwZXItViBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzUgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQogICAgICAgIDMyNzc4IHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfbWVtb3J5JyAnVGhlIGhvc3QgZG9lcyBub3QgaGF2ZSBlbm91Z2ggbWVtb3J5IGZvciB0aGlzLicgfQogICAgICAgIDMyNzc5IHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdIeXBlci1WIGNvdWxkIG5vdCBmaW5kIHRoZSBmaWxlLicgfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdIeXBlci1WIHJldHVybmVkIGNvZGUgJyArIFtzdHJpbmddJGZuX0NvZGUgKyAnLicpCn0KIyBBIGNhdWdodCBlcnJvciwgbWFwcGVkIGJ5IHRoZSBleGNlcHRpb24ncyB0eXBlLCBpdHMgZXJyb3IgY2F0ZWdvcnkgKGFuIGVudW0pIGFuZCwgd2hlcmUgaXQgY2FycmllcyBvbmUsIEh5cGVyLVYncyBudW1lcmljCiMgY29kZS4gVGhlIG1lc3NhZ2UgaXMgY29waWVkIGFzIGRpc3BsYXkgdGV4dCBvbmx5IGFuZCBpcyBuZXZlciByZWFkIHRvIGRlY2lkZSBhbnl0aGluZy4KZnVuY3Rpb24gU3RvcC1Gb3JIeXBlclZFcnJvcigkZm5fZXJyKSB7CiAgICAkZm5fZXggPSAkZm5fZXJyLkV4Y2VwdGlvbgogICAgJGZuX3QgPSAkZm5fZXguR2V0VHlwZSgpLk5hbWUKICAgICRmbl9jYXQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyLkNhdGVnb3J5SW5mbykgeyAkZm5fY2F0ID0gJGZuX2Vyci5DYXRlZ29yeUluZm8uQ2F0ZWdvcnkuVG9TdHJpbmcoKSB9CiAgICBpZiAoJGZuX3QgLWVxICdVbmF1dGhvcml6ZWRBY2Nlc3NFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnUGVybWlzc2lvbkRlbmllZCcpIHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgIGlmICgkZm5fdCAtZXEgJ0ZpbGVOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl90IC1lcSAnRGlyZWN0b3J5Tm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnT2JqZWN0Tm90Rm91bmQnKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgaWYgKCRmbl9jYXQgLWVxICdSZXNvdXJjZUV4aXN0cycpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBbiBvYmplY3Qgd2l0aCB0aGF0IG5hbWUgYWxyZWFkeSBleGlzdHMuJyB9CiAgICAkZm5fY29kZSA9IEdldC1Qcm9wICRmbl9leCAnRXJyb3JDb2RlJwogICAgaWYgKCRudWxsIC1uZSAkZm5fY29kZSkgewogICAgICAgICRmbl9uID0gMAogICAgICAgIGlmIChbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fY29kZSwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ2UgMzI3NjggLWFuZCAkZm5fbiAtbGUgMzI3NzkpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9uIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjdGlvbiBmYWlsZWQ6ICcgKyAkZm5fdCArICc6ICcgKyAkZm5fZXguTWVzc2FnZSkKfQoKIyBUaGUgZmlyc3QgbGluZSBvZiBldmVyeSBIeXBlci1WIHNjcmlwdCBleGNlcHQgc3RhdHVzIGFuZCB0b29sc19pbnN0YWxsOiByZWZ1c2VzLCBpbiB0aGlzIG9yZGVyLCBhbiBPUyBvbGRlciB0aGFuIFNlcnZlciAyMDE2LAojIG1pc3NpbmcgUG93ZXJTaGVsbCB0b29scyBhbmQgYSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIHRoYXQgZG9lcyBub3QgcnVuLgpmdW5jdGlvbiBJbXBvcnQtSHlwZXJWIHsKICAgICRmbl9idWlsZCA9IFtpbnRdKEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbSkuQnVpbGROdW1iZXIKICAgIGlmICgkZm5fYnVpbGQgLWx0IDE0MzkzKSB7IFN0b3AtV2l0aCAnb3NfdW5zdXBwb3J0ZWQnICdIeXBlci1WIG1hbmFnZW1lbnQgbmVlZHMgV2luZG93cyBTZXJ2ZXIgMjAxNiBvciBsYXRlci4nIH0KICAgIGlmICgtbm90IChHZXQtTW9kdWxlIC1MaXN0QXZhaWxhYmxlIC1OYW1lIEh5cGVyLVYpKSB7CiAgICAgICAgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ1RoZSBIeXBlci1WIFBvd2VyU2hlbGwgdG9vbHMgYXJlIG5vdCBpbnN0YWxsZWQgb24gdGhpcyBjb21wdXRlci4nCiAgICB9CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgdm1tcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IFN0b3AtV2l0aCAnaHlwZXJ2X25vdF9ydW5uaW5nJyAnVGhlIEh5cGVyLVYgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSBpcyBub3QgcnVubmluZy4nIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgSHlwZXItViAtRXJyb3JBY3Rpb24gU3RvcAp9CgojIE9iamVjdHMgYXJlIGZvdW5kIGJ5IHRoZWlyIElELCBuZXZlciBieSBhIG5hbWUgYSBjbWRsZXQgY291bGQgcmVhZCBhcyBhIHdpbGRjYXJkOiB0aGUgSUQgaXMgcGFyc2VkIGFzIGEgR1VJRCwgdGhlIGNtZGxldCBnZXRzCiMgLUlkLCBhbmQgZXhhY3RseSBvbmUgb2JqZWN0IG11c3QgY29tZSBiYWNrLiBBIG5hbWUgaXMgb25seSBldmVyIGNvbXBhcmVkIHdpdGggLWNlcS4KZnVuY3Rpb24gQ29udmVydFRvLVRhcmdldEd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9nCn0KZnVuY3Rpb24gR2V0LVRhcmdldFZtKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTSAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJGZuX3ZtID0gJGZuX2ZvdW5kWzBdCiAgICBpZiAoJGZuX05hbWUgLW5lICcnIC1hbmQgLW5vdCAoW3N0cmluZ10kZm5fdm0uTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgU3RvcC1XaXRoICd2bV9yZW5hbWVkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBoYXMgYmVlbiByZW5hbWVkLiBSZWFkIHRoZSBsaXN0IGFnYWluLicKICAgIH0KICAgIHJldHVybiAkZm5fdm0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0U3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgc3dpdGNoIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldENoZWNrcG9pbnQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KIyBBbiBhZGFwdGVyIG9yIGFuIGludGVncmF0aW9uIHNlcnZpY2Ugb2Ygb25lIFZNOiBtYXRjaGVkIHdpdGggLWVxIG9uIGl0cyBJRCwgb3Igb24gdGhlIEdVSUQgYXQgdGhlIGVuZCBvZiBpdHMgSUQuCmZ1bmN0aW9uIEdldC1UYXJnZXRBZGFwdGVyKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0SW50ZWdyYXRpb24oJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KCiMgV2hhdCB0aGUgc2VydmVyIGFsc28gY2hlY2tzIG9uIGl0cyBsYXN0IHJlYWQgb2YgdGhlIGhvc3Q6IGEgY2hhbmdlIHRvIGEgY2x1c3RlcmVkIG9yIHNoaWVsZGVkIFZNIGlzIHJlZnVzZWQgaGVyZSB0b28uCmZ1bmN0aW9uIFRlc3QtVm1TaGllbGRlZCgkZm5fVm0pIHsKICAgIHRyeSB7IHJldHVybiAoKEh5cGVyLVZcR2V0LVZNU2VjdXJpdHkgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU3RvcCkuU2hpZWxkZWQgLWVxICR0cnVlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtQ2hhbmdlYWJsZSgkZm5fVm0pIHsKICAgIGlmICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKSB7IFN0b3AtV2l0aCAnY2x1c3RlcmVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgY2x1c3RlcmVkLiBNYW5hZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLicgfQogICAgaWYgKFRlc3QtVm1TaGllbGRlZCAkZm5fVm0pIHsgU3RvcC1XaXRoICdzaGllbGRlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIHNoaWVsZGVkOyBFYXN5Uk1NIGRvZXMgbm90IGNoYW5nZSBpdC4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmdbXV0kZm5fQWxsb3dlZCkgewogICAgaWYgKCRmbl9BbGxvd2VkIC1ub3Rjb250YWlucyAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkpIHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1PZmYoJGZuX1ZtKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpIC1uZSAnb2ZmJykgeyBTdG9wLVdpdGggJ3ZtX211c3RfYmVfb2ZmJyAnVHVybiB0aGUgdmlydHVhbCBtYWNoaW5lIG9mZiBmaXJzdDsgSHlwZXItViBkb2VzIG5vdCBhbGxvdyB0aGlzIGNoYW5nZSB3aGlsZSBpdCBydW5zLicgfQp9CiMgVk1NUyBtYXkgYmUgbWVyZ2luZywgZXhwb3J0aW5nIG9yIHNuYXBzaG90dGluZzogaXRzIHNlY29uZGFyeSBvcGVyYXRpb25hbCBzdGF0dXMgKGFuIGVudW0pIHNheXMgc28sIEVhc3lSTU0ncyBvd24gcnVuIHRhYmxlIGRvZXMgbm90LgpmdW5jdGlvbiBUZXN0LVZtQnVzeSgkZm5fVm0pIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1ZtLlNlY29uZGFyeU9wZXJhdGlvbmFsU3RhdHVzKSkgewogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3MgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnTm9uZScgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnT2snKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQXNzZXJ0LVZtTm90QnVzeSgkZm5fVm0pIHsKICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fVm0pIHsgU3RvcC1XaXRoICd2bV9idXN5JyAnSHlwZXItViBpcyBzdGlsbCB3b3JraW5nIG9uIHRoaXMgdmlydHVhbCBtYWNoaW5lLiBGb2xsb3cgaXQgaW4gVGFza3MuJyB9Cn0KIyBBIFZNIHRoYXQgY3JlYXRpb24gbGVmdCBoYWxmLW1hZGUgY2FycmllcyB0aGUgbWFya2VyIGluIGl0cyBub3RlcyB1bnRpbCB0aGUgbGFzdCBzdGVwLgpmdW5jdGlvbiBUZXN0LVZtSW5jb21wbGV0ZSgkZm5fVm0pIHsKICAgIHJldHVybiAoW3N0cmluZ10kZm5fVm0uTm90ZXMpLlN0YXJ0c1dpdGgoJ0Vhc3lSTU06Y3JlYXRpbmc6JywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKQp9CiMgV2FpdHMgYXQgbW9zdCB0aGlzIG1hbnkgc2Vjb25kcyAoNjAgYXQgbW9zdCkgZm9yIGEgc3RhdGU7IHJldHVybnMgdGhlIFZNIGFzIGl0IGlzIHRoZW4uCmZ1bmN0aW9uIFdhaXQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmddJGZuX1dhbnQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgIGlmICgkZm5fU2Vjb25kcyAtZ3QgNjApIHsgJGZuX1NlY29uZHMgPSA2MCB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9jdXIgPSAkZm5fVm0KICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9jdXIgPSBIeXBlci1WXEdldC1WTSAtSWQgJGZuX1ZtLklkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX2N1ci5TdGF0ZSkgLWVxICRmbl9XYW50IC1vciBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZuX2N1ciB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KfQoKIyBBIENJTSBtZXRob2QgdGhhdCBzdGFydHMgYSBWTU1TIGpvYjogdGhlIHJldHVybiB2YWx1ZSAwIGlzIGRvbmUgYW5kIDQwOTYgaXMgYSBqb2IgdGhhdCBUYXNrcyBmb2xsb3dzLiBUaGUgcmVzdWx0IGlzCiMge2RvbmUsIGpvYklkfTsgYW55IG90aGVyIHZhbHVlIGlzIGEgcmVmdXNhbC4KZnVuY3Rpb24gR2V0LUpvYlJlc3VsdCgkZm5fUmVzdWx0KSB7CiAgICAkZm5fcnYgPSBbaW50XSRmbl9SZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkZm5fcnYgLWVxIDApIHsgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgam9iSWQgPSAnJyB9IH0KICAgIGlmICgkZm5fcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9ydiB9CiAgICAkZm5faWQgPSAnJwogICAgJGZuX2pvYiA9IEdldC1Qcm9wICRmbl9SZXN1bHQgJ0pvYicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2pvYikgeyAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9qb2IgJ0luc3RhbmNlSUQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICRmYWxzZTsgam9iSWQgPSAkZm5faWQgfQp9CmZ1bmN0aW9uIFN0YXJ0LVZtbXNKb2IoJGZuX1RhcmdldCwgW3N0cmluZ10kZm5fTWV0aG9kLCAkZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmbl9UYXJnZXQgLU1ldGhvZE5hbWUgJGZuX01ldGhvZCAtQXJndW1lbnRzICRmbl9Bcmd1bWVudHMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiAoR2V0LUpvYlJlc3VsdCAkZm5fcikKfQoKIyBQYXRoczogYSBmaXhlZCB2b2x1bWUsIG5vbmUgb2YgdGhlIHN5c3RlbSBmb2xkZXJzLCBubyA4LjMgc2hvcnQgbmFtZSBhbmQgbm8gcmVwYXJzZSBwb2ludCwgc28gdGhlIHBhdGggbWVhbnMgd2hhdCBpdCBzYXlzLgojIFBvd2VyU2hlbGwgNS4xIGhhcyBubyBmaW5hbC1wYXRoIGNhbGwgd2l0aG91dCBBZGQtVHlwZSwgc28gYSBzaG9ydCBuYW1lIG9yIGEgbGluayBpcyByZWZ1c2VkLCBub3QgcmVzb2x2ZWQuIFRoZSB0d28gZGVmYXVsdAojIGZvbGRlcnMgb2YgSHlwZXItViB1bmRlciBQcm9ncmFtRGF0YSBhcmUgYWxsb3dlZC4KZnVuY3Rpb24gR2V0LVBhdGhSZWFzb24oW3N0cmluZ10kZm5fUGF0aCwgW2Jvb2xdJGZuX0FsbG93U3RhZ2luZyA9ICRmYWxzZSkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtbHQgMyAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnVGhlIHBhdGggbXVzdCBzdGFydCB3aXRoIGEgZHJpdmUgbGV0dGVyLCBhcyBDOlwuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgICRmbl9mdWxsID0gJycKICAgIHRyeSB7ICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgcGF0aCBpcyBub3QgdmFsaWQuJyB9CiAgICAkZm5fZGkgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBkcml2ZSBpcyBub3QgdGhlcmUuJyB9CiAgICBpZiAoJGZuX2RpLkRyaXZlVHlwZS5Ub1N0cmluZygpIC1uZSAnRml4ZWQnKSB7IHJldHVybiAnT25seSBhIGZpeGVkIGRpc2sgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgdXNlZC4nIH0KICAgICRmbl9zZWdtZW50cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fc2VnbWVudHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgICMgQSBmb2xkZXIgdGhhdCBob2xkcyBhIHdyaXRlIGluIHByb2dyZXNzIGlzIG5ldmVyIGEgcGxhY2UgdG8gcmVhZCBmcm9tIG9yIGJ1aWxkIG9uIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpLgogICAgICAgIGlmICgtbm90ICRmbl9BbGxvd1N0YWdpbmcgLWFuZCAkZm5fc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICB9CiAgICAkZm5fZGF0YSA9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpCiAgICAkZm5fb3duID0gQCgoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xIeXBlci1WJyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXFZpcnR1YWwgSGFyZCBEaXNrcycpKQogICAgJGZuX2luT3duID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbyBpbiAkZm5fb3duKSB7IGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX28sICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9vICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyAkZm5faW5Pd24gPSAkdHJ1ZSB9IH0KICAgIGlmICgtbm90ICRmbl9pbk93bikgewogICAgICAgICRmbl9ibG9ja2VkID0gQChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdXaW5kb3dzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXNYODYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0JykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2IgaW4gJGZuX2Jsb2NrZWQpIHsKICAgICAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGJlbG9uZ3MgdG8gV2luZG93cyBvciB0byBhIHByb2dyYW0gYW5kIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ14oRWFzeVJNTXxFYXN5UGF0Y2gpJykgeyByZXR1cm4gJ0FuIEVhc3lSTU0gZm9sZGVyIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBBc3NlcnQtSG9zdFBhdGgoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1QYXRoUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQp9CgojIEZyZWUgc3BhY2UgYWZ0ZXIgYSB3cml0ZSBtdXN0IHN0YXkgYXQgb3IgYWJvdmUgdGhlIGxhcmdlciBvZiAxMCBwZXJjZW50IG9mIHRoZSB2b2x1bWUgYW5kIDIwIEdpQjogSHlwZXItViBwYXVzZXMgZXZlcnkgVk0gb24gYQojIGZ1bGwgdm9sdW1lLiAkZm5fQnl0ZXMgaXMgd2hhdCB0aGUgY2hhbmdlIHdpbGwgd3JpdGUuCiMgVGhlIHNpemUgYW5kIGZyZWUgc3BhY2Ugb2YgdGhlIHZvbHVtZSBvZiBhIHBhdGggKGEgc2VhbTogdGhlIGhhcm5lc3MgcmVwbGFjZXMgaXQgd2l0aCBhIGZpeGVkIHZvbHVtZSBzbyB0aGUgcmVzZXJ2ZSBpcyBhbHdheXMgY2hlY2tlZCkuCmZ1bmN0aW9uIEdldC1Wb2x1bWVTcGFjZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9QYXRoLlN1YnN0cmluZygwLCAxKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdG90YWwgPSBbbG9uZ10kZm5fZGkuVG90YWxTaXplOyBmcmVlID0gW2xvbmddJGZuX2RpLkF2YWlsYWJsZUZyZWVTcGFjZSB9Cn0KIyBXaGF0IHRoZSBvdGhlciBvcGVuIG9wZXJhdGlvbnMgaGF2ZSByZXNlcnZlZCBvbiB0aGUgdm9sdW1lIG9mIGEgcGF0aDogdGhlIHNlcnZlciBzZW5kcyBfcmVzZXJ2ZWQgYXMgeyI8bG93ZXItY2FzZSBkcml2ZSBsZXR0ZXI+IjogYnl0ZXN9CiMgKGNvbnRyYWN0IHNlY3Rpb24gNCk7IHRoZSBib2R5IHBhc3NlcyBpdCBpbiBhcyAkZm5fUmVzZXJ2ZWQgKEdldC1Qcm9wICRwICdfcmVzZXJ2ZWQnKSwgYmVjYXVzZSBhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHAgaXRzZWxmICh0aGUgQVNUIGNoZWNrCiMgZm9sbG93cyBhIHZhbHVlIG1hZGUgZnJvbSAkcCBieSB2YXJpYWJsZSBuYW1lIHRocm91Z2ggdGhlIHdob2xlIHNjcmlwdCkuIEEgJG51bGwsIGEgbWlzc2luZyBrZXkgb3IgYSB2YWx1ZSB0aGF0IGlzIG5vIG51bWJlciBpcyBub25lLgpmdW5jdGlvbiBHZXQtUmVzZXJ2ZWRCeXRlcyhbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVzZXJ2ZWQpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yICRudWxsIC1lcSAkZm5fUmVzZXJ2ZWQpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fUmVzZXJ2ZWQgJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fbiA9IFtsb25nXTAKICAgIGlmICgtbm90IFtsb25nXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLCBbcmVmXSRmbl9uKSAtb3IgJGZuX24gLWx0IDApIHsgcmV0dXJuIFtsb25nXTAgfQogICAgcmV0dXJuICRmbl9uCn0KZnVuY3Rpb24gR2V0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3ZvbCA9IEdldC1Wb2x1bWVTcGFjZSAkZm5fUGF0aAogICAgJGZuX3Jlc2VydmUgPSBbbG9uZ11bbWF0aF06Ok1heChbZG91YmxlXSgkZm5fdm9sLnRvdGFsIC8gMTApLCBbZG91YmxlXSgyMEdCKSkKICAgICRmbl9vdGhlciA9IEdldC1SZXNlcnZlZEJ5dGVzICRmbl9QYXRoICRmbl9SZXNlcnZlZAogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX290aGVyIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IHJlc2VydmVkQnl0ZXMgPSAkZm5fb3RoZXI7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl9zID0gR2V0LVNwYWNlUmVzZXJ2ZSAkZm5fUGF0aCAkZm5fQnl0ZXMgJGZuX1Jlc2VydmVkCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIG9wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICAgICBraW5kID0gW3N0cmluZ10kZm5fRS5raW5kCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10kZm5fRS5hY3Rpb24KICAgICAgICB2bUlkID0gJGZuX0Uudm1JZAogICAgICAgIHN0YXRlID0gW3N0cmluZ10kZm5fRS5zdGF0ZQogICAgICAgIGVuZGVkQXQgPSAkZm5fRS5lbmRlZEF0CiAgICAgICAgZXBvY2ggPSBbaW50XSRmbl9FLmVwb2NoCiAgICAgICAgdG9tYnN0b25lZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIGEgam9iIHRoYXQgbG9zdCBpdHMgSUQsIG9yICRudWxsLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KCmZ1bmN0aW9uIEdldC1SdW5uZXJTZWNvbmRzIHsgcmV0dXJuIDUgfQoKIyAtLS0tIGNhbGxpbmcgYSBmdW5jdGlvbiBvZiBhIHN0ZXBzIGZpbGUgYnkgbmFtZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGVwRnVuY3Rpb24oW3N0cmluZ10kTmFtZSwgJEUsICRTdGVwLCAkRXh0cmEpIHsKICAgICRjbWQgPSBHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGNtZCkgeyByZXR1cm4gJG51bGwgfQogICAgJG91dCA9IEAoJGNtZC5TY3JpcHRCbG9jay5JbnZva2UoJEUsICRTdGVwLCAkRXh0cmEpKQogICAgaWYgKCRvdXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgICRsYXN0ID0gJG91dFskb3V0LkNvdW50IC0gMV0KICAgICMgYSBoYXNodGFibGUgb3IgYSBzdHJpbmcgY29tZXMgYmFjayB3cmFwcGVkOyBhIFtwc2N1c3RvbW9iamVjdF0gbXVzdCBzdGF5IGFzIGl0IGlzIChpdHMgQmFzZU9iamVjdCBoYXMgbm8gcHJvcGVydGllcykKICAgIGlmICgkbGFzdCAtaXMgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNPYmplY3RdKSB7CiAgICAgICAgJGJhc2UgPSAkbGFzdC5wc29iamVjdC5CYXNlT2JqZWN0CiAgICAgICAgaWYgKCRiYXNlIC1pc25vdCBbU3lzdGVtLk1hbmFnZW1lbnQuQXV0b21hdGlvbi5QU0N1c3RvbU9iamVjdF0pIHsgcmV0dXJuICRiYXNlIH0KICAgIH0KICAgIHJldHVybiAkbGFzdAp9CmZ1bmN0aW9uIFRlc3QtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKQp9CiMge2NvZGUsIG1lc3NhZ2V9IG9mIGFuIGV4Y2VwdGlvbiByYWlzZWQgYnkgU3RvcC1XaXRoIChpdCB3cmFwcyB0aHJvdWdoIEludm9rZSBpbnRvIG90aGVyIGV4Y2VwdGlvbnMpLCBvciBhIGdlbmVyaWMgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RvcEVycm9yKCRFcnIpIHsKICAgICR0ZXh0ID0gJycKICAgICRleCA9ICRFcnIuRXhjZXB0aW9uCiAgICB3aGlsZSAoJG51bGwgLW5lICRleCkgeyAkdGV4dCArPSAnICcgKyAkZXguTWVzc2FnZTsgJGV4ID0gJGV4LklubmVyRXhjZXB0aW9uIH0KICAgICRtID0gW3JlZ2V4XTo6TWF0Y2goJHRleHQsICdFQVNZUk1NLVNUT1A6KFthLXpdW2EtejAtOV9dezAsMzl9KTooW14iXSopJykKICAgIGlmICgkbS5TdWNjZXNzKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICRtLkdyb3Vwc1sxXS5WYWx1ZTsgbWVzc2FnZSA9ICRtLkdyb3Vwc1syXS5WYWx1ZS5UcmltKCkgfSB9CiAgICAkbXNnID0gW3N0cmluZ10kRXJyLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICAjIEFuIGFkZHJlc3MgaW4gYW4gZXJyb3Igb2YgYSBjbWRsZXQgaXMgbmV2ZXIgc2hvd24gKGEgZG93bmxvYWQncyBzb3VyY2UgbWF5IGNhcnJ5IGEgdG9rZW4pOiBhbnkgb25lIGlzIHJlcGxhY2VkIGJlZm9yZSB0aGUgdGV4dCBpcyBrZXB0LgogICAgJG1zZyA9IFtyZWdleF06OlJlcGxhY2UoJG1zZywgJyg/aSlcYlthLXpdW2EtejAtOSsuLV17MSw5fTovL1xTKycsICcoYWRkcmVzcyBoaWRkZW4pJykKICAgIGlmICgkbXNnLkxlbmd0aCAtZ3QgNDAwKSB7ICRtc2cgPSAkbXNnLlN1YnN0cmluZygwLCA0MDApIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdjb21tYW5kX2ZhaWxlZCc7IG1lc3NhZ2UgPSAkbXNnIH0KfQpmdW5jdGlvbiBHZXQtU3RlcHNNb2R1bGVQYXRoKCRFKSB7CiAgICAkc2hhID0gW3N0cmluZ10kRS5zdGVwc1NoYQogICAgaWYgKCRzaGEuTGVuZ3RoIC1sdCA4KSB7IHJldHVybiAkbnVsbCB9CiAgICAkdGFpbCA9ICctc3RlcHMtJyArICRzaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJwogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmLk5hbWUuRW5kc1dpdGgoJHRhaWwsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmLkZ1bGxOYW1lIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgTG9hZHMgdGhlIHN0ZXBzIGZpbGUgYW4gZW50cnkgcnVucyBvbiwgYWZ0ZXIgaXRzIFNIQS0yNTYgbWF0Y2hlZCB0aGUgZW50cnkncy4gJGZhbHNlIHdoZW4gaXQgaXMgbm90IHRoZXJlIG9yIHdhcyBjaGFuZ2VkLgpmdW5jdGlvbiBJbXBvcnQtU3RlcHNGb3IoJEUpIHsKICAgICRwYXRoID0gR2V0LVN0ZXBzTW9kdWxlUGF0aCAkRQogICAgaWYgKCRudWxsIC1lcSAkcGF0aCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR0ZXh0ID0gW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJHBhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJHRleHQpIC1uZSBbc3RyaW5nXSRFLnN0ZXBzU2hhKSB7IHJldHVybiAkZmFsc2UgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSAkcGF0aCAtRm9yY2UgLUdsb2JhbCAtRGlzYWJsZU5hbWVDaGVja2luZwogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSBlbnRyeSBjaGFuZ2VzIChldmVyeSBvbmUgaXMgcmVhZCBhZ2FpbiB1bmRlciB0aGUgbXV0ZXgsIHNvIGEgcmVxdWVzdCB0aGF0IGNhbWUgaW4gbWVhbndoaWxlIGlzIG5ldmVyIG92ZXJ3cml0dGVuKSAtLS0tCmZ1bmN0aW9uIEdldC1FbnRyeU9wZW4oJEUpIHsgcmV0dXJuIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRFLnN0YXRlIC1lcSAncnVubmluZycpIH0KZnVuY3Rpb24gVXBkYXRlLUVudHJ5UGVyY2VudCgkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgIGlmICgkc3RlcHMuQ291bnQgLWVxIDApIHsgcmV0dXJuIH0KICAgICRzdW0gPSAwCiAgICBmb3JlYWNoICgkcyBpbiAkc3RlcHMpIHsKICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2RvbmUnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc2tpcHBlZCcpIHsgJHN1bSArPSAxMDAgfSBlbHNlaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgeyAkc3VtICs9IFtpbnRdJHMucGVyY2VudCB9CiAgICB9CiAgICBTZXQtUHJvcCAkRSAncGVyY2VudCcgKFtpbnRdW21hdGhdOjpGbG9vcigkc3VtIC8gJHN0ZXBzLkNvdW50KSkKfQpmdW5jdGlvbiBTZXQtRW50cnlTYWZlKCRFLCAkU2FmZSkgewogICAgaWYgKCRudWxsIC1lcSAkU2FmZSkgeyByZXR1cm4gfQogICAgU2V0LVByb3AgJEUgJ3NhZmVTdGF0ZScgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gW3N0cmluZ10kU2FmZS5jb2RlOyB0ZXh0ID0gW3N0cmluZ10kU2FmZS50ZXh0IH0pCn0KZnVuY3Rpb24gR2V0LURlZmF1bHRTYWZlKCRFLCAkU3RlcCkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AewogICAgICAgIGNvZGUgPSAoW3N0cmluZ10kRS5raW5kICsgJy4nICsgW3N0cmluZ10kU3RlcC5uYW1lKQogICAgICAgIHRleHQgPSAoJ1RoZSBvcGVyYXRpb24gaXMgcGF1c2VkIGF0IHRoZSBzdGVwICInICsgW3N0cmluZ10kU3RlcC50aXRsZSArICciLiBSZXN1bWUgY29udGludWVzIGl0OyBSb2xsIGJhY2sgdW5kb2VzIHdoYXQgaXQgZGlkLicpCiAgICB9Cn0KIyBUaGUgcGxhY2Ugd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkIG5vdywgZnJvbSB0aGUgc3RlcHMgZmlsZSB3aGVuIGl0IHNheXMsIGVsc2UgZ2VuZXJpYy4KZnVuY3Rpb24gVXBkYXRlLUVudHJ5U2FmZSgkRSwgJFN0ZXApIHsKICAgICRzYWZlID0gJG51bGwKICAgICRuYW1lID0gJ0dldC1TYWZlLScgKyBbc3RyaW5nXSRFLmtpbmQKICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkgewogICAgICAgIHRyeSB7ICRzYWZlID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgJHNhZmUgPSAkbnVsbCB9CiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRzYWZlKSB7ICRzYWZlID0gR2V0LURlZmF1bHRTYWZlICRFICRTdGVwIH0KICAgIFNldC1FbnRyeVNhZmUgJEUgJHNhZmUKfQojIFNhdmVzIHRoZSBlbnRyeSBvbmx5IGlmIGl0IGlzIHN0aWxsIHRoZSBvbmUgdGhpcyBwYXNzIHJlYWQ6IGEgcmVxdWVzdCAoUmVzdW1lLCBDbG9zZSkgdGhhdCBjaGFuZ2VkIGl0IG1lYW53aGlsZSB3aW5zLiAkdHJ1ZSB3aGVuIHNhdmVkLgpmdW5jdGlvbiBTYXZlLVJ1bm5lckVudHJ5KCRFLCBbYm9vbF0kUHJvZ3Jlc3MpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cgLW9yIFtpbnRdJG5vdy5yZXZpc2lvbiAtbmUgW2ludF0kRS5yZXZpc2lvbiAtb3IgW2ludF0kbm93LmVwb2NoIC1uZSBbaW50XSRFLmVwb2NoKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFNldC1Qcm9wICRFICdydW5uZXInIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKENvbnZlcnRUby1UaW1lVGV4dCAoW1N5c3RlbS5EaWFnbm9zdGljcy5Qcm9jZXNzXTo6R2V0Q3VycmVudFByb2Nlc3MoKS5TdGFydFRpbWUpKSB9KQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgIGlmICgkUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJEUub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9CiAgICByZXR1cm4gJHRydWUKfQojIEFuIG9wZW4gZW50cnkgZW5kZWQgKHN1Y2NlZWRlZCwgZmFpbGVkLCBjYW5jZWxlZCwgcm9sbGVkX2JhY2spOiBpdHMgZW5kIHRpbWUsIGFuZCBpdHMgaG9sZCBnb2VzLgpmdW5jdGlvbiBTZXQtRW50cnlFbmRlZCgkRSwgW3N0cmluZ10kU3RhdGUpIHsKICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJFN0YXRlCiAgICBTZXQtUHJvcCAkRSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnICQoaWYgKCRTdGF0ZSAtZXEgJ3N1Y2NlZWRlZCcpIHsgMTAwIH0gZWxzZSB7IFtpbnRdJEUucGVyY2VudCB9KQogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIGlmICgkbnVsbCAtbmUgJG5vdyAtYW5kIFtpbnRdJG5vdy5lcG9jaCAtZXEgW2ludF0kRS5lcG9jaCAtYW5kIFtpbnRdJG5vdy5yZXZpc2lvbiAtZXEgW2ludF0kRS5yZXZpc2lvbikgewogICAgICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICAgICAgUmVtb3ZlLUhvc3RIb2xkIChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgVGhlIGVudHJ5IGlzIGludGVycnVwdGVkOiB0aGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIG1vcmUgZm9yIGl0LiBJdHMgaG9sZCBsYXN0cyB0byB0aGUgY2VpbGluZywgbm90IHRvIGEgc3RhbGwgKGNvbnRyYWN0IDMuMykuIFRoZQojIHN0ZXBzIHRoYXQgd2VyZSBzdGFydGluZyBvciBydW5uaW5nIGFyZSBpbnRlcnJ1cHRlZCB0b28uIEl0IHJlYWRzIHRoZSBlbnRyeSBhZ2FpbiBmaXJzdCwgYW5kIGxlYXZlcyBvbmUgYSByZXF1ZXN0IGhhcyB0YWtlbi4KZnVuY3Rpb24gU2V0LUVudHJ5SW50ZXJydXB0ZWQoW3N0cmluZ10kT3BJZCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRFIC1vciAtbm90IChHZXQtRW50cnlPcGVuICRFKSkgeyByZXR1cm4gfQogICAgICAgICMgVGhlIHN0ZXBzIGZpbGUgc2F5cyB3aGVyZSB0aGUgb3BlcmF0aW9uIGlzIHNhZmVseSBwYXVzZWQ7IHdpdGhvdXQgaXQgdGhlIHRleHQgaXMgZ2VuZXJpYy4KICAgICAgICB0cnkgeyAkbnVsbCA9IEltcG9ydC1TdGVwc0ZvciAkRSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdzdGFydGluZycgLW9yIFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkcyAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdpbnRlcnJ1cHRlZCcKICAgICAgICBTZXQtUHJvcCAkRSAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfSkKICAgICAgICBTZXQtUHJvcCAkRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBmb3JlYWNoICgkcyBpbiBAKCRFLnN0ZXBzKSkgeyBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBVcGRhdGUtRW50cnlTYWZlICRFICRzOyBicmVhayB9IH0KICAgICAgICAjIHRoZSBob2xkIGZpcnN0OiBhbnlvbmUgd2hvIHNlZXMgdGhlIGVudHJ5IGludGVycnVwdGVkIGZpbmRzIHRoZSBob2xkIGFscmVhZHkgYXQgaXRzIGNlaWxpbmcgKGEgcmVhZGVyIHRha2VzIG5vIGxvY2spCiAgICAgICAgaWYgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyAkT3BJZCkpIHsKICAgICAgICAgICAgJGggPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRPcElkKSAnaG9sZCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkaCkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgJE9wSWQgQHsgc3RhbGxlZExpbWl0U2Vjb25kcyA9ICRoLmNlaWxpbmdTZWNvbmRzOyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICAgICAgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gYSBwcm9jZXNzIHRoZSBlbnRyeSBuYW1lcyBpcyBzdGlsbCB0aGUgb25lIHRoYXQgd3JvdGUgaXQgKGFuIGlubGluZSBvcGVyYXRpb24sIHN1Y2ggYXMgdm1fZGVsZXRlLCBoYXMgbm8gcnVubmVyKSAtLS0tCmZ1bmN0aW9uIFRlc3QtT3duZXJBbGl2ZSgkRSkgewogICAgJHIgPSBHZXQtUHJvcCAkRSAncnVubmVyJwogICAgaWYgKCRudWxsIC1lcSAkcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICRwcm9jSWQgPSBbaW50XShHZXQtUHJvcCAkciAncGlkJykKICAgICRwID0gR2V0LVByb2Nlc3MgLUlkICRwcm9jSWQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJHApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkciAnc3RhcnRlZEF0JykKICAgIGlmICgkbnVsbCAtZXEgJHN0YXJ0ZWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIHJldHVybiAoW21hdGhdOjpBYnMoKCRwLlN0YXJ0VGltZS5Ub1VuaXZlcnNhbFRpbWUoKSAtICRzdGFydGVkKS5Ub3RhbFNlY29uZHMpIC1sdCA1KQp9CgojIC0tLS0gYXQgc3RhcnQ6IGEgYm9vdCwgb3IgYSBydW5uZXIgdGhhdCBzdG9wcGVkLCBpbnRlcnJ1cHRzIGV2ZXJ5IG9wZW4gZW50cnk7IG5vdGhpbmcgaXMgc3RhcnRlZCAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGFydHVwU2NhbiB7CiAgICAkYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkd3JpdHRlbiA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZSAnYm9vdFRpbWUnKQogICAgICAgICRyZWJvb3RlZCA9ICgkbnVsbCAtbmUgJHdyaXR0ZW4gLWFuZCAkYm9vdCAtZ3QgJHdyaXR0ZW4uQWRkU2Vjb25kcygzMCkpCiAgICAgICAgaWYgKCRyZWJvb3RlZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2hvc3RfcmVzdGFydGVkJyAnVGhlIGhvc3QgcmVzdGFydGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLic7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZSAnaW5saW5lJykpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3duZXJBbGl2ZSAkZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBzY3JpcHQgdGhhdCByYW4gdGhpcyBvcGVyYXRpb24gc3RvcHBlZCBiZWZvcmUgaXQgZW5kZWQuJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUuYWNrQXQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBydW5uZXIgc3RvcHBlZCB3aGlsZSB0aGlzIG9wZXJhdGlvbiB3YXMgYmV0d2VlbiBzdGVwcy4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyBVcCB0byA1IG1pbnV0ZXMgZm9yIHRoZSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIChhbmQgdGhlIGNsdXN0ZXIgc2VydmljZSBvbiBhIG5vZGUpIHRvIHJ1bjogbm8gY2hlY2sgaXMgbWFkZSBiZWZvcmUuCmZ1bmN0aW9uIFdhaXQtSHlwZXJWU2VydmljZXMgewogICAgJHVudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZE1pbnV0ZXMoNSkKICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICR1bnRpbCkgewogICAgICAgICRvayA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJG4gaW4gQCgndm1tcycsICdDbHVzU3ZjJykpIHsKICAgICAgICAgICAgJHMgPSBHZXQtU2VydmljZSAtTmFtZSAkbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRzIC1hbmQgW3N0cmluZ10kcy5TdGFydFR5cGUgLW5lICdEaXNhYmxlZCcgLWFuZCBbaW50XSRzLlN0YXR1cyAtbmUgNCkgeyAkb2sgPSAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICBpZiAoJG9rKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIC0tLS0gYSBzdGVwIC0tLS0KZnVuY3Rpb24gQ29tcGxldGUtU3RlcCgkRSwgJFN0ZXApIHsKICAgIGZvcmVhY2ggKCRpIGluIEAoJFN0ZXAub3V0cHV0cykpIHsKICAgICAgICAkbyA9IEAoJEUub3V0cHV0cylbW2ludF0kaV0KICAgICAgICBpZiAoW3N0cmluZ10kby5zdGF0ZSAtZXEgJ3BsYW5uZWQnKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2V4aXN0cycgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdkb25lJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IHBlcmNlbnQgPSAxMDAgfQogICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgJG5leHQgPSBAKCRFLnN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ2RvbmUnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIH0pCiAgICBpZiAoJG5leHQuQ291bnQgLWd0IDApIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkbmV4dFswXSB9Cn0KZnVuY3Rpb24gU3RvcC1TdGVwRmFpbGVkKCRFLCAkU3RlcCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJGVyciA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2ZhaWxlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRlcnIgfQogICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAkZXJyCiAgICBpZiAoW3N0cmluZ10kU3RlcC5vbkZhaWwgLWVxICdlbmQnKSB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICBpZiAoJENvZGUgLWVxICdjYW5jZWxlZCcpIHsgJHN0YXRlID0gJ2NhbmNlbGVkJyB9CiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgU2V0LUVudHJ5RW5kZWQgJEUgJHN0YXRlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIFRoZSBlbnRyeSBzdGF5cyBvcGVuIGFuZCBpbnRlcnJ1cHRlZDogUmVzdW1lIG9yIFJvbGwgYmFjayBkZWNpZGUsIGFuZCB0aGUgaG9sZCBsYXN0cyB0byBpdHMgY2VpbGluZy4KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJENvZGUgJE1lc3NhZ2UKfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUuCiAgICBpZiAoW2ludF0kU3RlcC5hdHRlbXB0IC1ndCAxIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkpKSB7CiAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkgJEUgJFN0ZXAgJG51bGwKICAgICAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBzdGFydGluZ0F0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgJHIgPSAkbnVsbAogICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnc2tpcCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc2tpcHBlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAkam9iSWQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkam9iSWQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgfQogICAgJHdvcmsgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkd29yayA9IEdldC1GaWVsZCAkciAnd29yaycgfQogICAgaWYgKCRqb2JJZCAtbmUgJycpIHsKICAgICAgICAjIFRoZSBqb2IncyBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcuCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBqb2JJZCA9ICRqb2JJZDsgam9iS2luZCA9ICQoaWYgKChHZXQtRmllbGQgJHIgJ2pvYktpbmQnKSAtZXEgJ2JpdHMnKSB7ICdiaXRzJyB9IGVsc2UgeyAndm1tcycgfSkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncnVubmluZyc7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgaWYgKCRudWxsIC1uZSAkd29yaykgeyBTdGFydC1Xb3JrVGFzayAkRSAkU3RlcCB9CiAgICBpZiAoJGpvYklkIC1lcSAnJyAtYW5kICRudWxsIC1lcSAkd29yayAtYW5kICRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ2RvbmUnKSAtZXEgJHRydWUpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcCB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIHdvcmsgdGFza3M6IHRoZSBsb25nIHBhcnQgb2YgYSBzdGVwIChhIGhhc2gsIGEgbGlzdCBjaGVjaykgcnVucyBpbiBhIHRhc2sgb2YgaXRzIG93biwgYW5kIHRoZSBsb29wIG9ubHkgd2F0Y2hlcyBpdCAtLS0tCmZ1bmN0aW9uIEdldC1Xb3JrVGFza05hbWUoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsgcmV0dXJuICgnRWFzeVJNTSBIeXBlci1WIHdvcmsgJyArICRPcElkICsgJyAnICsgW3N0cmluZ10kSW5kZXgpIH0KZnVuY3Rpb24gU3RhcnQtV29ya1Rhc2soJEUsICRTdGVwKSB7CiAgICAkbmFtZSA9IEdldC1Xb3JrVGFza05hbWUgKFtzdHJpbmddJEUub3BJZCkgKFtpbnRdJFN0ZXAuaW5kZXgpCiAgICAkcHJlZml4ID0gImAkSHZNb2RlPSd3b3JrJztgJEh2T3A9JyIgKyBbc3RyaW5nXSRFLm9wSWQgKyAiJztgJEh2U3RlcD0iICsgW3N0cmluZ10kU3RlcC5pbmRleCArICc7JwogICAgUmVnaXN0ZXItT3BUYXNrICRuYW1lIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJEh2UnVuU2hhICRwcmVmaXgpICRmYWxzZQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyB3b3JrID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHRhc2sgPSAkbmFtZTsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgc3RhdGUgPSAncnVubmluZycgfSB9CiAgICBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZQp9CmZ1bmN0aW9uIFJlbW92ZS1Xb3JrVGFzayhbc3RyaW5nXSROYW1lKSB7CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICROYW1lIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBSdW5zIGluIHRoZSB3b3JrIHRhc2s6IHRoZSBzdGVwcyBmaWxlJ3MgV29yay1LLU4gZnVuY3Rpb24sIHRoZW4gdGhlIHJlc3VsdCBpbnRvIHRoZSBzdGVwLCB1bmRlciB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gSW52b2tlLU9wV29yayhbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgewogICAgJGUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkZSkpIHsgcmV0dXJuIH0KICAgICRzdGVwID0gQCgkZS5zdGVwcylbJEluZGV4XQogICAgJHN0YXRlID0gJ2RvbmUnCiAgICAkcmVzdWx0ID0gJG51bGwKICAgICRlcnIgPSAkbnVsbAogICAgdHJ5IHsgJHJlc3VsdCA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdXb3JrLScgKyBbc3RyaW5nXSRlLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRzdGVwLm5hbWUpICRlICRzdGVwICRudWxsIH0gY2F0Y2ggewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgJGVyciA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgIH0KICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cpIHsgcmV0dXJuIH0KICAgICAgICAkcyA9IEAoJG5vdy5zdGVwcylbJEluZGV4XQogICAgICAgICR3ID0gR2V0LVByb3AgJHMgJ3dvcmsnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkdykgeyByZXR1cm4gfQogICAgICAgIFNldC1Qcm9wICR3ICdzdGF0ZScgJHN0YXRlCiAgICAgICAgU2V0LVByb3AgJHMgJ3dvcmtSZXN1bHQnICRyZXN1bHQKICAgICAgICBpZiAoJG51bGwgLW5lICRlcnIpIHsgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkZXJyLmNvZGU7IG1lc3NhZ2UgPSAkZXJyLm1lc3NhZ2UgfSkgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkbm93CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSB3YXRjaGluZyBhIHJ1bm5pbmcgc3RlcCAtLS0tCiMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZSwgd2hpY2ggZG9lcyBub3QgZml0IGEgW2xvbmddOiBpdCBpcyAtMSBoZXJlLCBuZXZlciBhbiBleGNlcHRpb24uCmZ1bmN0aW9uIENvbnZlcnRUby1TdGVwQnl0ZXMoJFZhbHVlKSB7CiAgICAkdSA9IFt1aW50NjRdMAogICAgdHJ5IHsgJHUgPSBbdWludDY0XSRWYWx1ZSB9IGNhdGNoIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIGlmICgkdSAtZ3QgW3VpbnQ2NF1bbG9uZ106Ok1heFZhbHVlKSB7IHJldHVybiBbbG9uZ10tMSB9CiAgICByZXR1cm4gW2xvbmddJHUKfQojICRGYWN0cyAoYSBoYXNodGFibGUgdGhlIGNhbGxlciBoYW5kcyBpbikgZ2V0cyB3aGF0IHRoZSBqb3VybmFsJ3Mgam9iIHJlY29yZCBkb2VzIG5vdCBrZWVwOiB0aGUgQklUUyBzdGF0ZSdzIG5hbWUgYW5kIHRoZSBieXRlIGNvdW50cy4KZnVuY3Rpb24gUmVhZC1TdGVwSm9iKCRTdGVwLCAkRmFjdHMgPSAkbnVsbCkgewogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2JpdHMnKSB7CiAgICAgICAgJGogPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBqb2JTdGF0ZSA9IDA7IHBlcmNlbnQgPSAwOyBlcnJvckNvZGUgPSAwOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfSB9CiAgICAgICAgIyBCSVRTIHN0YXRlcyBtYXBwZWQgdG8gdGhlIENJTSBqb2Igc3RhdGVzIHRoZSBqb3VybmFsIGtlZXBzOiB0cmFuc2ZlcnJlZCBpcyA3LCBhbiBlcnJvciBpcyAxMCwgY2FuY2VsbGVkIGlzIDguCiAgICAgICAgJHN0YXRlID0gNAogICAgICAgICRuYW1lID0gW3N0cmluZ10kai5Kb2JTdGF0ZQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zZmVycmVkJykgeyAkc3RhdGUgPSA3IH0gZWxzZWlmICgkbmFtZSAtZXEgJ0Vycm9yJykgeyAkc3RhdGUgPSAxMCB9IGVsc2VpZiAoJG5hbWUgLWVxICdDYW5jZWxsZWQnKSB7ICRzdGF0ZSA9IDggfQogICAgICAgICRnb3QgPSBDb252ZXJ0VG8tU3RlcEJ5dGVzICRqLkJ5dGVzVHJhbnNmZXJyZWQKICAgICAgICAkdG90YWwgPSBDb252ZXJ0VG8tU3RlcEJ5dGVzICRqLkJ5dGVzVG90YWwKICAgICAgICBpZiAoJG51bGwgLW5lICRGYWN0cykgeyAkRmFjdHNbJ3N0YXRlTmFtZSddID0gJG5hbWU7ICRGYWN0c1snYnl0ZXMnXSA9ICRnb3Q7ICRGYWN0c1sndG90YWwnXSA9ICR0b3RhbCB9CiAgICAgICAgJHBjdCA9IDAKICAgICAgICBpZiAoJHRvdGFsIC1ndCAwIC1hbmQgJGdvdCAtZ2UgMCkgeyAkcGN0ID0gW2ludF1bbWF0aF06Ok1pbigxMDAsIFttYXRoXTo6Rmxvb3IoMTAwICogW2RvdWJsZV0kZ290IC8gW2RvdWJsZV0kdG90YWwpKSB9CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICR0cnVlOyBqb2JTdGF0ZSA9ICRzdGF0ZTsgcGVyY2VudCA9ICRwY3Q7IGVycm9yQ29kZSA9ICQoaWYgKCRzdGF0ZSAtZXEgMTApIHsgMSB9IGVsc2UgeyAwIH0pOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgfQogICAgcmV0dXJuIChSZWFkLUpvYkluZm8gKFtzdHJpbmddJFN0ZXAuam9iSWQpKQp9CiMgVGhlIGJ5dGUgY2FwIG9mIGEgc3RlcCdzIEJJVFMgam9iOiBvcHQtaW4sIGFuZCBvbmx5IGZvciBhIHN0ZXAgd2hvc2Ugc3RlcHMgZmlsZSBoYXMgYSBHZXQtQ2FwLTxraW5kPi08c3RlcD4gZnVuY3Rpb24uIEl0IHJldHVybnMKIyB7bWF4LCBjb2RlLCB0ZXh0LCB1bmtub3duQ29kZSwgdW5rbm93blRleHR9LiBBIHN0ZXAgd2l0aG91dCBvbmUgaXMgd2F0Y2hlZCBhcyBiZWZvcmU6IG5vIGNhcC4KZnVuY3Rpb24gR2V0LVN0ZXBCeXRlQ2FwKCRFLCAkU3RlcCkgewogICAgJGZuID0gJ0dldC1DYXAtJyArIFtzdHJpbmddJEUua2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpIHsgcmV0dXJuICRudWxsIH0KICAgICRjYXAgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbAogICAgaWYgKCRudWxsIC1lcSAkY2FwIC1vciBbbG9uZ10oR2V0LVByb3AgJGNhcCAnbWF4JykgLWxlIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkY2FwCn0KIyBXaGF0IHRoZSBieXRlIGNvdW50cyBzYXkgYWdhaW5zdCBhIGNhcDogJycgKHdpdGhpbiBpdCksICdvdmVyJyAobW9yZSB3YXMgZmV0Y2hlZCwgb3IgYW5ub3VuY2VkLCB0aGFuIHRoZSBjYXApIG9yICd1bmtub3duJyAoYnl0ZXMgYXJlIGNvbWluZyBhbmQKIyB0aGUgc2l6ZSB3YXMgbmV2ZXIgc2FpZCkuIFRoZSBjb3VudHMgYXJlIHJlYWQgd2hpbGUgdGhlIGpvYiBydW5zLCBzbyBhIGpvYiBsYXJnZXIgdGhhbiB0aGUgY2FwIGlzIHN0b3BwZWQsIG5vdCBvbmx5IGZvdW5kIG91dCBhdCBpdHMgZW5kLgpmdW5jdGlvbiBHZXQtU3RlcENhcFZlcmRpY3QoJEZhY3RzLCAkQ2FwKSB7CiAgICBpZiAoJG51bGwgLWVxICRDYXApIHsgcmV0dXJuICcnIH0KICAgICRtYXggPSBbbG9uZ10oR2V0LVByb3AgJENhcCAnbWF4JykKICAgIGlmIChbbG9uZ10kRmFjdHNbJ2J5dGVzJ10gLWd0ICRtYXggLW9yIFtsb25nXSRGYWN0c1sndG90YWwnXSAtZ3QgJG1heCkgeyByZXR1cm4gJ292ZXInIH0KICAgIGlmIChbbG9uZ10kRmFjdHNbJ2J5dGVzJ10gLWd0IDAgLWFuZCBbbG9uZ10kRmFjdHNbJ3RvdGFsJ10gLWx0IDAgLWFuZCBbc3RyaW5nXSRGYWN0c1snc3RhdGVOYW1lJ10gLWVxICdUcmFuc2ZlcnJpbmcnKSB7IHJldHVybiAndW5rbm93bicgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgSUQgbGlzdCBhIHN0ZXAncyByb2xsYmFjayBnZXRzICh0aGUgSURzIHRoZSBqb3VybmFsIGtlcHQgZm9yIHRoaXMgb3BlcmF0aW9uKSwgb3IgJG51bGwuCmZ1bmN0aW9uIEdldC1TdGVwUm9sbGJhY2tJZHMoJEUpIHsKICAgICRyYXcgPSBHZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kRS5vcElkKSAnaWRzJwogICAgaWYgKCRudWxsIC1uZSAkcmF3IC1hbmQgW3N0cmluZ10kcmF3IC1uZSAnJykgeyByZXR1cm4gQChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW3N0cmluZ10kcmF3KSkgfQogICAgcmV0dXJuICRudWxsCn0KIyBBIEJJVFMgam9iIHRoYXQgYnJva2UgaXRzIGNhcDogdGhlIGpvYiBpcyBjYW5jZWxsZWQgYnkgaXRzIElELCB0aGUgc3RlcCdzIG93biByb2xsYmFjayByZW1vdmVzIHdoYXQgaXQgd3JvdGUgKHRoZSBwYXJ0aWFsIGZpbGUpLCBhbmQgdGhlIHN0ZXAgZmFpbHMgd2l0aAojIHRoZSBjYXAncyBjb2RlLiBBIHJvbGxiYWNrIHRoYXQgY2Fubm90IGZpbmlzaCBpcyBsZWZ0IGZvciBSb2xsIGJhY2s7IHRoZSBmYWlsdXJlIGlzIHRoZSBzYW1lLgpmdW5jdGlvbiBTdG9wLVN0ZXBPdmVyQ2FwKCRFLCAkU3RlcCwgJENhcCwgW3N0cmluZ10kVmVyZGljdCkgewogICAgJGNvZGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICdjb2RlJykKICAgICR0ZXh0ID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndGV4dCcpCiAgICBpZiAoJFZlcmRpY3QgLWVxICd1bmtub3duJykgeyAkY29kZSA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3Vua25vd25Db2RlJyk7ICR0ZXh0ID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndW5rbm93blRleHQnKSB9CiAgICB0cnkgewogICAgICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkam9iKSB7IFJlbW92ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGpvYiAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAkcmIgPSBHZXQtUHJvcCAkU3RlcCAncm9sbGJhY2snCiAgICBpZiAoJG51bGwgLW5lICRyYiAtYW5kIFtzdHJpbmddJHJiIC1uZSAnJyAtYW5kIChUZXN0LVN0ZXBGdW5jdGlvbiAoJ1VuZG8tJyArIFtzdHJpbmddJHJiKSkpIHsKICAgICAgICB0cnkgeyAkbnVsbCA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdVbmRvLScgKyBbc3RyaW5nXSRyYikgJEUgJFN0ZXAgKEdldC1TdGVwUm9sbGJhY2tJZHMgJEUpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIH0KICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkY29kZSAkdGV4dAp9CiMgQSBCSVRTIGpvYiB0aGF0IGlzIG5vdCBnb2luZzogU3VzcGVuZGVkIChub2JvZHkgcmVzdW1lcyBhIGpvYiBub2JvZHkgc3VzcGVuZGVkKSBpcyByZXN1bWVkIG9uY2U7IG9uZSB0aGF0IHN0YXlzIFN1c3BlbmRlZCwgb3IgaW4gYSB0cmFuc2llbnQgZXJyb3IKIyAoQklUUyByZXRyaWVzIGJ5IGl0c2VsZiksIGZvciBsb25nZXIgdGhhbiBpdHMgZ3JhY2UgaXMgYSBmYWlsdXJlIG9mIHRoZSBzdGVwLCBub3QgYSB3YWl0IHRvIHRoZSBob2xkJ3MgY2VpbGluZy4gUmV0dXJucyAkdHJ1ZSB3aGVuIHRoZSBzdGVwIHdhcyBzdG9wcGVkLgpmdW5jdGlvbiBUZXN0LVN0ZXBKb2JTdHVjaygkRSwgJFN0ZXAsICRGYWN0cykgewogICAgJGlkeCA9IFtpbnRdJFN0ZXAuaW5kZXgKICAgICRuYW1lID0gW3N0cmluZ10kRmFjdHNbJ3N0YXRlTmFtZSddCiAgICBpZiAoJG5hbWUgLW5lICdTdXNwZW5kZWQnIC1hbmQgJG5hbWUgLW5lICdUcmFuc2llbnRFcnJvcicpIHsKICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTaW5jZScpKSB7ICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHN0dWNrU2luY2UgPSAkbnVsbDsgc3R1Y2tTdGF0ZSA9ICRudWxsIH0gfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0KICAgICRzaW5jZSA9IEdldC1Qcm9wICRTdGVwICdzdHVja1NpbmNlJwogICAgaWYgKCRudWxsIC1lcSAkc2luY2UgLW9yIFtzdHJpbmddKEdldC1Qcm9wICRTdGVwICdzdHVja1N0YXRlJykgLW5lICRuYW1lKSB7CiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgc3R1Y2tTaW5jZSA9IChHZXQtTm93VGV4dCk7IHN0dWNrU3RhdGUgPSAkbmFtZSB9CiAgICAgICAgaWYgKCRuYW1lIC1lcSAnU3VzcGVuZGVkJykgewogICAgICAgICAgICB0cnkgeyAkaiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCk7IGlmICgkbnVsbCAtZXEgJGopIHsgdGhyb3cgJ1RoZSBkb3dubG9hZCBqb2Igd2FzIG5vdCBmb3VuZC4nIH07ICRudWxsID0gUmVzdW1lLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkaiAtQXN5bmNocm9ub3VzIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQogICAgJGdyYWNlID0gMTIwCiAgICBpZiAoJG5hbWUgLWVxICdUcmFuc2llbnRFcnJvcicpIHsgJGdyYWNlID0gOTAwIH0KICAgIGlmICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gKENvbnZlcnRUby1VdGNUaW1lICRzaW5jZSkpLlRvdGFsU2Vjb25kcyAtbHQgJGdyYWNlKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHdoYXQgPSAnZmFpbGluZyBhbmQgcmV0cnlpbmcnCiAgICBpZiAoJG5hbWUgLWVxICdTdXNwZW5kZWQnKSB7ICR3aGF0ID0gJ3N1c3BlbmRlZCcgfQogICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGhhcyBiZWVuICcgKyAkd2hhdCArICcgZm9yIG1vcmUgdGhhbiAnICsgW3N0cmluZ11baW50XSgkZ3JhY2UgLyA2MCkgKyAnIG1pbnV0ZXMuIFJlc3VtZSBzdGFydHMgaXQgYWdhaW47IFJvbGwgYmFjayByZW1vdmVzIGl0LicpCiAgICByZXR1cm4gJHRydWUKfQpmdW5jdGlvbiBXYXRjaC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGlkeCA9IFtpbnRdJFN0ZXAuaW5kZXgKICAgICRraW5kID0gW3N0cmluZ10kRS5raW5kCiAgICAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHcgPSBHZXQtUHJvcCAkU3RlcCAnd29yaycKICAgIGlmICgkbnVsbCAtbmUgJHcpIHsKICAgICAgICAkd3N0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJHcgJ3N0YXRlJykKICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2RvbmUnKSB7IFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKTsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZmFpbGVkJykgewogICAgICAgICAgICBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzaykKICAgICAgICAgICAgJHdoeSA9IEdldC1Qcm9wICRTdGVwICdlcnJvcicKICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdjb2RlJykpIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdtZXNzYWdlJykpCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICAkdCA9IEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoW3N0cmluZ10kdy50YXNrKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICR5b3VuZyA9ICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gKENvbnZlcnRUby1VdGNUaW1lICR3LnN0YXJ0ZWRBdCkpLlRvdGFsU2Vjb25kcyAtbHQgMzApCiAgICAgICAgaWYgKC1ub3QgJHlvdW5nIC1hbmQgKCRudWxsIC1lcSAkdCAtb3IgW3N0cmluZ10kdC5TdGF0ZSAtbmUgJ1J1bm5pbmcnKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnd29ya19zdG9wcGVkJyAnVGhlIHdvcmsgdGFzayBzdG9wcGVkIGJlZm9yZSBpdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYklkIC1uZSAnJykgewogICAgICAgICRmYWN0cyA9IEB7fQogICAgICAgICRpbmZvID0gUmVhZC1TdGVwSm9iICRTdGVwICRmYWN0cwogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IGpvYiA9ICRpbmZvIH0KICAgICAgICBpZiAoLW5vdCAkaW5mby5mb3VuZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnam9iX3ZhbmlzaGVkJyAnVGhlIGpvYiBjYW5ub3QgYmUgZm91bmQgYW55IG1vcmUsIGFuZCB3YXMgbm90IHNlZW4gdG8gZmluaXNoLic7IHJldHVybiB9CiAgICAgICAgJHN0YXRlID0gW2ludF0kaW5mby5qb2JTdGF0ZQogICAgICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJyAtYW5kICRmYWN0cy5Db250YWluc0tleSgnc3RhdGVOYW1lJykpIHsKICAgICAgICAgICAgJGNhcCA9IEdldC1TdGVwQnl0ZUNhcCAkRSAkU3RlcAogICAgICAgICAgICAkdmVyZGljdCA9IEdldC1TdGVwQ2FwVmVyZGljdCAkZmFjdHMgJGNhcAogICAgICAgICAgICBpZiAoJHZlcmRpY3QgLW5lICcnKSB7IFN0b3AtU3RlcE92ZXJDYXAgJEUgJFN0ZXAgJGNhcCAkdmVyZGljdDsgcmV0dXJuIH0KICAgICAgICAgICAgaWYgKChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIC1hbmQgKFRlc3QtU3RlcEpvYlN0dWNrICRFICRTdGVwICRmYWN0cykpIHsgcmV0dXJuIH0KICAgICAgICB9CiAgICAgICAgaWYgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgewogICAgICAgICAgICAkcHJvZ3Jlc3MgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgcGVyY2VudCA9IFtpbnRdJGluZm8ucGVyY2VudCB9CiAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICRwcm9ncmVzcwogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgNyAtYW5kIFtpbnRdJGluZm8uZXJyb3JDb2RlIC1lcSAwKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA4KSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY2FuY2VsZWQnICdUaGUgam9iIHdhcyBjYW5jZWxlZC4nOyByZXR1cm4gfQogICAgICAgICR0ZXh0ID0gW3N0cmluZ10kaW5mby5lcnJvckRlc2NyaXB0aW9uCiAgICAgICAgaWYgKCR0ZXh0IC1lcSAnJykgeyAkdGV4dCA9ICdUaGUgam9iIGVuZGVkIHdpdGggSHlwZXItViBlcnJvciBjb2RlICcgKyBbc3RyaW5nXSRpbmZvLmVycm9yQ29kZSArICcuJyB9CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJHRleHQKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgQSBzdGVwIHdpdGggbm8gam9iOiBhc2sgZm9yIGl0cyBlZmZlY3QuCiAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdUZXN0LVN0ZXAtJyArICRraW5kICsgJy0nICsgJG5hbWUpICRFICRTdGVwICRudWxsCiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZmFpbGVkJykgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHN0ZXAgZGlkIG5vdCBoYXZlIHRoZSBlZmZlY3QgaXQgc2hvdWxkLic7IHJldHVybiB9Cn0KCiMgLS0tLSByb2xsaW5nIGJhY2s6IGVhY2ggdG91Y2hlZCBzdGVwJ3Mgcm9sbGJhY2ssIG5ld2VzdCBmaXJzdCwgZnJvbSB0aGUgc2FmZSBzdGF0ZTsgbm90aGluZyBpcyBkZWxldGVkIGJ1dCB0aHJvdWdoIFJlbW92ZS1GaWxlU2FmZWx5IC0tLS0KZnVuY3Rpb24gU3RlcC1Sb2xsYmFjaygkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgICRwZW5kaW5nID0gQCgkc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncGVuZGluZycgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncm9sbGVkX2JhY2snIH0pCiAgICBpZiAoJHBlbmRpbmcuQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3JvbGxlZF9iYWNrJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHBlbmRpbmdbJHBlbmRpbmcuQ291bnQgLSAxXQogICAgJHJiID0gR2V0LVByb3AgJHN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycpIHsKICAgICAgICAkaWRzID0gR2V0LVN0ZXBSb2xsYmFja0lkcyAkRQogICAgICAgICRuYW1lID0gJ1VuZG8tJyArIFtzdHJpbmddJHJiCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRuYW1lKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGNhbm5vdCB1bmRvIHRoYXQgc3RlcC4nOyByZXR1cm4gfQogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkc3RlcCAkaWRzIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kc3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncm9sbGVkX2JhY2snOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIG9uZSBwYXNzIG92ZXIgb25lIGVudHJ5IC0tLS0KZnVuY3Rpb24gU3RlcC1PcEVudHJ5KCRFKSB7CiAgICBpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ3J1bm5pbmcnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRS5zdGFydGVkQXQpIHsgU2V0LVByb3AgJEUgJ3N0YXJ0ZWRBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgICAgICRFID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICB9IGVsc2VpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnIC1hbmQgJG51bGwgLWVxICRFLmFja0F0KSB7CiAgICAgICAgIyBBIFJlc3VtZSBvciBSb2xsIGJhY2sgc2V0IHRoZSBzdGF0ZSBhbmQgY2xlYXJlZCB0aGUgYWNrbm93bGVkZ2VtZW50LgogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtbmUgJ3J1bm5pbmcnKSB7IHJldHVybiB9CiAgICBpZiAoLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRFKSkgewogICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdmaWxlc19jaGFuZ2VkJyAnVGhlIHN0ZXBzIGZpbGUgb2YgdGhpcyBvcGVyYXRpb24gaXMgbWlzc2luZyBvciB3YXMgY2hhbmdlZC4gTm90aGluZyB3YXMgc3RhcnRlZC4nCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kRS5kaXJlY3Rpb24gLWVxICdyb2xsYmFjaycpIHsgU3RlcC1Sb2xsYmFjayAkRTsgcmV0dXJuIH0KICAgICR0b2RvID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCR0b2RvLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdzdWNjZWVkZWQnOyByZXR1cm4gfQogICAgJHN0ZXAgPSAkdG9kb1swXQogICAgc3dpdGNoIChbc3RyaW5nXSRzdGVwLnN0YXRlKSB7CiAgICAgICAgJ3BlbmRpbmcnIHsgU3RhcnQtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgJ3J1bm5pbmcnIHsgV2F0Y2gtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgZGVmYXVsdCB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdydW5uZXJfc3RvcHBlZCcgJ0Egc3RlcCB3YXMgbGVmdCBpbiBhbiB1bmNsZWFyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIC0tLS0gaG91c2VrZWVwaW5nOiB0b21ic3RvbmVzLCBvbGQgZmlsZXMsIGEgaG9sZCB3aG9zZSBlbnRyeSBpcyBnb25lIC0tLS0KZnVuY3Rpb24gSW52b2tlLVBydW5pbmcgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRlbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRlLmVuZGVkQXQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZW5kZWQgLWFuZCAoJG5vdyAtICRlbmRlZCkuVG90YWxEYXlzIC1nZSAzMCkgewogICAgICAgICAgICAgICAgTmV3LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGlkKQogICAgICAgICAgICAgICAgU2V0LU9wVmFsdWUgKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKE5ldy1PcFRvbWJzdG9uZSAkZSkgLUNvbXByZXNzKQogICAgICAgICAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkaWQpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICAgICAkdCA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICR0ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkdCA9ICRudWxsIH0KICAgICAgICAgICAgJGVuZGVkID0gJG51bGwKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkdCkgeyAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHQgJ2VuZGVkQXQnKSB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzY1KSB7IFJlbW92ZS1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpIC1hbmQgW3N0cmluZ10kZS5zdGF0ZSAtbmUgJ2ludGVycnVwdGVkJykpIHsgUmVtb3ZlLUhvc3RIb2xkICRpZCB9CiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgU3RlcHMgZmlsZXMgYW5kIG9sZGVyIHJ1bm5lciBmaWxlcyB0aGF0IG5vIG9wZW4gZW50cnkgYW5kIG5vIHRhc2sgbmFtZXMgYXJlIHJlbW92ZWQgKG9ubHkgdGhyb3VnaCBSZW1vdmUtT3duRmlsZSkuCmZ1bmN0aW9uIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzKFtzdHJpbmdbXV0kS2VlcFN0ZXBzKSB7CiAgICAkZGlyID0gR2V0LVJ1bm5lckZvbGRlcgogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZGlyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lIC1tYXRjaCAnXmh2cnVuLShbMC05YS1mXXs4fSlcLnBzMSQnKSB7CiAgICAgICAgICAgIGlmICgkZi5OYW1lIC1uZSAoJ2h2cnVuLScgKyAoW3N0cmluZ10kSHZSdW5TaGEpLlN1YnN0cmluZygwLCA4KSArICcucHMxJykpIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfSBlbHNlaWYgKCRmLk5hbWUgLW1hdGNoICctc3RlcHMtKFswLTlhLWZdezh9KVwucHNtMSQnKSB7CiAgICAgICAgICAgIGlmIChAKCRLZWVwU3RlcHMpIC1ub3Rjb250YWlucyAkTWF0Y2hlc1sxXSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICAgICB9CiAgICB9Cn0KIyBOb3RoaW5nIG9mIG91cnMgaXMga2VwdCBvbmNlIHRoZSBhZ2VudCBpcyBnb25lIGFuZCBub3RoaW5nIGlzIG9wZW46IHRoZSB0YXNrcywgdGhlIGZpbGVzLCB0aGUgam91cm5hbCwgdGhlIGhvbGRzLgpmdW5jdGlvbiBJbnZva2UtU2VsZkNsZWFuIHsKICAgIGlmICgkbnVsbCAtbmUgKEdldC1TZXJ2aWNlIC1OYW1lIEVhc3lSTU1BZ2VudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkdCBpbiBAKEdldC1TY2hlZHVsZWRUYXNrIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uVGFza05hbWUuU3RhcnRzV2l0aCgnRWFzeVJNTSBIeXBlci1WICcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkgfSkpIHsgUmVtb3ZlLVdvcmtUYXNrICR0LlRhc2tOYW1lIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICRudWxsID0gUmVtb3ZlLU93bkZpbGUgKEdldC1SdW5uZXJGb2xkZXIpCiAgICBSZW1vdmUtT3BSZWdpc3RyeQogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSB0aGUgbG9vcCAtLS0tCmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckluZm8gewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgJGluZm8gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgaHZydW5TaGEgPSBbc3RyaW5nXSRIdlJ1blNoYTsgam91cm5hbFZlcnNpb24gPSAxIH0KICAgICAgICBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRpbmZvIC1Db21wcmVzcykKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIE9uZSBwYXNzOiBldmVyeSBvcGVuIGVudHJ5IGdldHMgb25lIHN0ZXAgb2Ygd29yay4gUmV0dXJucyBob3cgbWFueSBlbnRyaWVzIGFyZSBvcGVuIChydW5uaW5nLCBvciB3YWl0aW5nIHRvIGJlIGFja25vd2xlZGdlZCkuCmZ1bmN0aW9uIEludm9rZS1SdW5uZXJQYXNzKCRTZWVuKSB7CiAgICAkb3BlbiA9IDAKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJFNlZW4uQ29udGFpbnNLZXkoJGlkKSAtYW5kIFtpbnRdJGUucmV2aXNpb24gLWx0IFtpbnRdJFNlZW5bJGlkXSkgewogICAgICAgICAgICBpZiAoR2V0LUVudHJ5T3BlbiAkZSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2pvdXJuYWxfcm9sbGVkX2JhY2snICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIHdlbnQgYmFjayB0byBhbiBlYXJsaWVyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICAkU2VlblskaWRdID0gW2ludF0kZS5yZXZpc2lvbgogICAgICAgIGlmICgtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJG9wZW4rKwogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgdHJ5IHsgU3RlcC1PcEVudHJ5ICRlIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkb3Blbgp9CmZ1bmN0aW9uIEludm9rZS1SdW5uZXJCb2R5IHsKICAgIFdyaXRlLVJ1bm5lckluZm8KICAgIEludm9rZS1TdGFydHVwU2NhbgogICAgJG51bGwgPSBXYWl0LUh5cGVyVlNlcnZpY2VzCiAgICAkc2VlbiA9IEB7fQogICAgJGlkbGUgPSAwCiAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRvcGVuID0gSW52b2tlLVJ1bm5lclBhc3MgJHNlZW4KICAgICAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRsYXN0UHJ1bmUpLlRvdGFsTWludXRlcyAtZ2UgNjApIHsKICAgICAgICAgICAgSW52b2tlLVBydW5pbmcKICAgICAgICAgICAgJGtlZXAgPSBAKCkKICAgICAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZSAtYW5kICgoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpKSB7ICRrZWVwICs9IChbc3RyaW5nXSRlLnN0ZXBzU2hhKS5TdWJzdHJpbmcoMCwgW21hdGhdOjpNaW4oOCwgKFtzdHJpbmddJGUuc3RlcHNTaGEpLkxlbmd0aCkpIH0KICAgICAgICAgICAgfQogICAgICAgICAgICBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyAka2VlcAogICAgICAgICAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgfQogICAgICAgIGlmICgkb3BlbiAtZ3QgMCkgeyAkaWRsZSA9IDAgfSBlbHNlIHsgJGlkbGUgKz0gKEdldC1SdW5uZXJTZWNvbmRzKSB9CiAgICAgICAgaWYgKCRpZGxlIC1nZSAzMCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICBpZiAoSW52b2tlLVNlbGZDbGVhbikgeyByZXR1cm4gfQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgKEdldC1SdW5uZXJTZWNvbmRzKQogICAgfQp9CmZ1bmN0aW9uIEludm9rZS1PcFJ1bm5lciB7CiAgICAkbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLVJ1bm5lcicKICAgICRnb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRnb3QgPSAkbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRnb3QgPSAkdHJ1ZSB9CiAgICBpZiAoLW5vdCAkZ290KSB7ICRteC5EaXNwb3NlKCk7IHJldHVybiB9CiAgICB0cnkgewogICAgICAgIHRyeSB7IEludm9rZS1SdW5uZXJCb2R5IH0gY2F0Y2ggewogICAgICAgICAgICAjIFRoZSBsb29wJ3Mgb3duIGZhaWx1cmUgaXMga2VwdCBmb3Igd2hvZXZlciBsb29rcywgYW5kIHRoZSBuZXh0IHN0YXJ0IG9mIHRoZSBydW5uZXIgYmVnaW5zIHdpdGggdGhlIHN0YXJ0dXAgc2Nhbi4KICAgICAgICAgICAgdHJ5IHsgU2V0LU9wVmFsdWUgJycgJ1J1bm5lckVycm9yJyAoKEdldC1Ob3dUZXh0KSArICcgJyArIFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgewogICAgICAgIHRyeSB7ICRteC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJG14LkRpc3Bvc2UoKQogICAgfQp9CiMgV2hhdCB0aGUgdGFzaydzIGNvbW1hbmQgc2V0IChIdiB2YXJpYWJsZXMpIHNheXMgdG8gZG86IHRoZSBydW5uZXIsIG9yIG9uZSB3b3JrIHRhc2suCmZ1bmN0aW9uIFN0YXJ0LUh2RW50cnkgewogICAgJG1vZGUgPSBHZXQtVmFyaWFibGUgLU5hbWUgSHZNb2RlIC1WYWx1ZU9ubHkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmIChbc3RyaW5nXSRtb2RlIC1lcSAnd29yaycpIHsKICAgICAgICBJbnZva2UtT3BXb3JrIChbc3RyaW5nXShHZXQtVmFyaWFibGUgLU5hbWUgSHZPcCAtVmFsdWVPbmx5KSkgKFtpbnRdKEdldC1WYXJpYWJsZSAtTmFtZSBIdlN0ZXAgLVZhbHVlT25seSkpCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBJbnZva2UtT3BSdW5uZXIKfQoKU3RhcnQtSHZFbnRyeQo='))
$HvRunSha = '4cde43c013d1f6502dac29cdff22986b2d7fa6ba1c36c38e113f0d2329a8e2a5'
$HvStepsPrefix = 'replica'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1SOiB0aGUgc3RlcHMgb2YgdGhlIHJlcGxpY2EgcGFja2FnZSdzIGZvdXIgb3BlcmF0aW9ucyAoQURSLTAwOTkgc2VjdGlvbiAxYi41OyBjb250cmFjdCBzZWN0aW9uIDYuNjsgQURSLTAxMTcpLiBUaGUgcnVubmVyIGltcG9ydHMgdGhpcyBmaWxlIGJ5CiMgaXRzIFNIQS0yNTYgYW5kIGNhbGxzIEludm9rZS1TdGVwLTxraW5kPi08c3RlcD4sIFRlc3QtU3RlcC0uLi4sIFdvcmstPGtpbmQ+LTxzdGVwPiwgVW5kby08cm9sbGJhY2s+IGFuZCBHZXQtU2FmZS08a2luZD4uIEl0IHJ1bnMgYXMgU1lTVEVNIGluIHRoZQojIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSByZXF1ZXN0IHBhcmFtZXRlcjsgdGhlIHZhbHVlcyB0aGUgcmVxdWVzdCBjYXJyaWVkIGFyZSBpbiB0aGUgZW50cnkncyBwYXJhbXMuCiMKIyBXaGF0IHRoZXNlIHN0ZXBzIGtlZXAgdG86CiMgICAqIHRoZSBWTSBpcyBmb3VuZCBieSBpdHMgSUQgYW5kIGl0cyBSRUFMIHJlcGxpY2F0aW9uIGlzIHJlYWQgYWdhaW4gYmVmb3JlIGV2ZXJ5IGNoYW5nZSwgYW5kIG9ubHkgdGhlIHRhYmxlJ3MgdHJhbnNpdGlvbnMgYXJlIG1hZGU7CiMgICAqIGEgcmVzdGFydCBvZiB0aGUgaG9zdCBpcyBhbiBpbnRlcnJ1cHRpb246IHRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgYWZ0ZXIgaXQsIGFuZCBSZXN1bWUgYXNrcyBlYWNoIHN0ZXAncyBUZXN0LVN0ZXAgZmlyc3Q7CiMgICAqIHRoZSBsb25nIGNhbGxzICh0aGUgbGFzdCBkZWx0YSBvZiBhIHBsYW5uZWQgZmFpbG92ZXIsIHRoZSBmYWlsb3ZlciBpdHNlbGYpIHJ1biBpbiBhIHdvcmsgdGFzayBvZiB0aGUgcnVubmVyLCBuZXZlciBpbiBpdHMgbG9vcDsKIyAgICogbm90aGluZyBpcyBkZWxldGVkLCBubyBmaWxlIGlzIHJlY29yZGVkIGFzIGEgbGVmdG92ZXIsIGFuZCBhIFZNIGlzIG5ldmVyIHJlbW92ZWQ6IHRoZSBvbmx5IHJlbW92YWwgaXMgUmVtb3ZlLVZNUmVwbGljYXRpb24sIGFuZAojICAgICBTdG9wLVZNRmFpbG92ZXIgKHdoaWNoIEh5cGVyLVYgaXRzZWxmIHVzZXMgdG8gZW5kIGEgdGVzdCBmYWlsb3ZlciBvciBhIHByZXBhcmVkIG9uZSkuCgojID09PT0gcmVwbGljYSBydWxlcyAoV1AtUik6IHRoZSBibG9jayBiZXR3ZWVuIHRoZSB0d28gIj09PT0iIGxpbmVzIGlzIHRoZSBzYW1lIGluIHNyYy9saWIudHh0IGFuZCBpbiBzcmMvc3RlcHMucHNtMSwgYW5kIGEgdGVzdCBjb21wYXJlcyBpdCA9PT09CiMgVGhlIHN0ZXBzIGZpbGUgcnVucyBpbiB0aGUgcnVubmVyLCB3aGVyZSB0aGVyZSBpcyBubyAkcCwgc28gbm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4KIyBPbmUgcm93IGlzICI8YWN0aW9uPnw8bW9kZT58PHN0YXRlPiI6IHRoZSBhY3Rpb24gbWF5IHN0YXJ0IHdoZW4gdGhlIFZNJ3MgcmVwbGljYXRpb24gbW9kZSBhbmQgc3RhdGUgYXJlIHRoZXNlIChlbnVtIG5hbWVzIGluIHNuYWtlCiMgY2FzZSkuIEFueXRoaW5nIG5vdCBsaXN0ZWQgaXMgcmVmdXNlZC4gVGhlIHNhbWUgcm93cyBhcmUgaW4gdGFibGUuZ28uCmZ1bmN0aW9uIEdldC1ScFRhYmxlIHsKICAgIHJldHVybiBAKAogICAgICAgICdlbmFibGV8bm9uZXxkaXNhYmxlZCcsCiAgICAgICAgJ2ZhaWxvdmVyX3Rlc3Rfc3RhcnR8cmVwbGljYXxyZXBsaWNhdGluZycsCiAgICAgICAgJ2ZhaWxvdmVyX3Rlc3Rfc3RvcHxyZXBsaWNhfHJlcGxpY2F0aW5nJywKICAgICAgICAnZmFpbG92ZXJfcHJlcGFyZXxwcmltYXJ5fHJlcGxpY2F0aW5nJywKICAgICAgICAnZmFpbG92ZXJfY2FuY2VsfHByaW1hcnl8cHJlcGFyZWRfZm9yX2ZhaWxvdmVyJywKICAgICAgICAnZmFpbG92ZXJfc3dpdGNofHJlcGxpY2F8cmVwbGljYXRpbmcnLAogICAgICAgICdyZXZlcnNlfHJlcGxpY2F8ZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywKICAgICAgICAncmV2ZXJzZXxyZXBsaWNhfGZhaWxlZF9vdmVyJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8cmVhZHlfZm9yX2luaXRpYWxfcmVwbGljYXRpb24nLAogICAgICAgICdyZW1vdmV8cHJpbWFyeXxpbml0aWFsX3JlcGxpY2F0aW9uX2luX3Byb2dyZXNzJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8d2FpdGluZ19mb3JfaW5pdGlhbF9yZXBsaWNhdGlvbicsCiAgICAgICAgJ3JlbW92ZXxwcmltYXJ5fHJlcGxpY2F0aW5nJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8c3VzcGVuZGVkJywKICAgICAgICAncmVtb3ZlfHByaW1hcnl8ZXJyb3InLAogICAgICAgICdyZW1vdmV8cHJpbWFyeXxyZXN5bmNocm9uaXplX3N1c3BlbmRlZCcsCiAgICAgICAgJ3JlbW92ZXxyZXBsaWNhfHJlcGxpY2F0aW5nJywKICAgICAgICAncmVtb3ZlfHJlcGxpY2F8c3VzcGVuZGVkJywKICAgICAgICAncmVtb3ZlfHJlcGxpY2F8ZXJyb3InLAogICAgICAgICdyZW1vdmV8cmVwbGljYXxyZXN5bmNocm9uaXplX3N1c3BlbmRlZCcsCiAgICAgICAgJ3JlbW92ZXxyZXBsaWNhfGZhaWxlZF9vdmVyJwogICAgKQp9CiMgVGhlIFZNJ3MgUkVBTCByZXBsaWNhdGlvbiwgcmVhZCBmcm9tIEh5cGVyLVYgbm93IGJ5IHRoZSBWTSdzIElEIChhIGZyZXNoIHJlYWQgZWFjaCB0aW1lKToge3ZtLCBpZCwgc3RhdGUsIG1vZGUsIGhlYWx0aH0uCmZ1bmN0aW9uIEdldC1ScFNuYXBzaG90KFtzdHJpbmddJFZtSWQpIHsKICAgICRnID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkVm1JZCwgW3JlZl0kZykpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAkZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkdiA9ICRmb3VuZFswXQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIHZtID0gJHYKICAgICAgICBpZCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJHYuSWQpCiAgICAgICAgc3RhdGUgPSAoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkdiAnUmVwbGljYXRpb25TdGF0ZScpKQogICAgICAgIG1vZGUgPSAoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkdiAnUmVwbGljYXRpb25Nb2RlJykpCiAgICAgICAgaGVhbHRoID0gKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJHYgJ1JlcGxpY2F0aW9uSGVhbHRoJykpCiAgICB9Cn0KZnVuY3Rpb24gVGVzdC1ScEFsbG93ZWQoW3N0cmluZ10kQWN0aW9uLCAkU25hcCkgewogICAgcmV0dXJuIChAKEdldC1ScFRhYmxlKSAtY29udGFpbnMgKCRBY3Rpb24gKyAnfCcgKyBbc3RyaW5nXSRTbmFwLm1vZGUgKyAnfCcgKyBbc3RyaW5nXSRTbmFwLnN0YXRlKSkKfQpmdW5jdGlvbiBBc3NlcnQtUnBBbGxvd2VkKFtzdHJpbmddJEFjdGlvbiwgJFNuYXApIHsKICAgIGlmICgtbm90IChUZXN0LVJwQWxsb3dlZCAkQWN0aW9uICRTbmFwKSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9zdGF0ZScgKCdUaGUgcmVwbGljYXRpb24gb2YgdGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgaW4gbW9kZSAiJyArIFtzdHJpbmddJFNuYXAubW9kZSArICciLCBzdGF0ZSAiJyArIFtzdHJpbmddJFNuYXAuc3RhdGUgKyAnIiwgd2hpY2ggZG9lcyBub3QgYWxsb3cgdGhpcy4nKQogICAgfQp9CiMgVGhlIGFjdGlvbnMgdGhhdCBtYXkgc3RhcnQgb24gdGhpcyBzbmFwc2hvdCwgc29ydGVkLgpmdW5jdGlvbiBHZXQtUnBBbGxvd2VkTGlzdCgkU25hcCkgewogICAgJG91dCA9IEAoKQogICAgZm9yZWFjaCAoJHJvdyBpbiBAKEdldC1ScFRhYmxlKSkgewogICAgICAgICRwYXJ0ID0gJHJvdy5TcGxpdCgnfCcpCiAgICAgICAgaWYgKCRwYXJ0WzFdIC1lcSBbc3RyaW5nXSRTbmFwLm1vZGUgLWFuZCAkcGFydFsyXSAtZXEgW3N0cmluZ10kU25hcC5zdGF0ZSAtYW5kICRvdXQgLW5vdGNvbnRhaW5zICRwYXJ0WzBdKSB7ICRvdXQgKz0gJHBhcnRbMF0gfQogICAgfQogICAgcmV0dXJuIEAoJG91dCB8IFNvcnQtT2JqZWN0KQp9CiMgSHlwZXItVidzIG93biBydWxlIGZvciB0aGUgS2VyYmVyb3MgKEhUVFApIGxpc3RlbmVyLCBmb3VuZCBieSBpdHMgaW50ZXJuYWwgbmFtZSwgbmV2ZXIgYnkgaXRzICh0cmFuc2xhdGVkKSBkaXNwbGF5IG5hbWUuCmZ1bmN0aW9uIEdldC1ScEZpcmV3YWxsUnVsZSB7CiAgICByZXR1cm4gKEAoR2V0LU5ldEZpcmV3YWxsUnVsZSAtTmFtZSAnVklSVC1IVlJIVFRQTC1Jbi1UQ1AtTm9TY29wZScgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpIHwgU2VsZWN0LU9iamVjdCAtRmlyc3QgMSkKfQpmdW5jdGlvbiBUZXN0LVJwUnVsZUVuYWJsZWQoJFJ1bGUpIHsKICAgICRlID0gR2V0LVByb3AgJFJ1bGUgJ0VuYWJsZWQnCiAgICByZXR1cm4gKCRudWxsIC1uZSAkZSAtYW5kICRlLlRvU3RyaW5nKCkgLWVxICdUcnVlJykKfQojIFRoZSBwbGFubmVkIHN3aXRjaC1vdmVyIHJldmVyc2VzIHRoZSByZXBsaWNhdGlvbiwgd2hpY2ggbWFrZXMgVEhJUyBob3N0ICh0aGUgb2xkIHByaW1hcnkpIHRoZSByZWNlaXZlciBvZiB0aGUgbmV3IHByaW1hcnkncyByZXBsaWNhdGlvbi4gSHlwZXItVgojIGxldHMgaXQgZG8gdGhhdCBvbmx5IHdoZW4gdGhpcyBob3N0IGlzIGEgcmVwbGljYXRpb24gc2VydmVyIHRoYXQgYWNjZXB0cyB0aGUgbmV3IHByaW1hcnkgKEtlcmJlcm9zIG92ZXIgSFRUUCBwb3J0IDgwLCB0aGUgbGlzdGVuZXIncyBmaXJld2FsbAojIHJ1bGUsIGFuIGF1dGhvcml6YXRpb24gZW50cnkgZm9yIHRoZSBuZXcgcHJpbWFyeSkgQU5EIHRoZSB2aXJ0dWFsIG1hY2hpbmUgaXRzZWxmIG5hbWVzIHRoZSBuZXcgcHJpbWFyeSBhcyBhbGxvd2VkIChpdHMgQWxsb3dlZFByaW1hcnlTZXJ2ZXIpLgojIFRoZSBlbnRyeSBmb3IgdGhlIG5ldyBwcmltYXJ5LCBmb3VuZCB0aGUgd2F5IEh5cGVyLVYgbmFtZXMgaXQgKHRoZSBmdWxsIG5hbWUsIG9yIHRoZSBzYW1lIGZpcnN0IGxhYmVsKSwgb3IgJG51bGwuCmZ1bmN0aW9uIEZpbmQtUnBSZXZlcnNlRW50cnkoW3N0cmluZ10kU2VydmVyKSB7CiAgICAkc2hvcnQgPSAkU2VydmVyLlNwbGl0KCcuJylbMF0KICAgIGZvcmVhY2ggKCRlIGluIEAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkbiA9IFtzdHJpbmddKEdldC1Qcm9wICRlICdBbGxvd2VkUHJpbWFyeVNlcnZlcicpCiAgICAgICAgaWYgKCRuIC1uZSAnJyAtYW5kICgkbi5FcXVhbHMoJFNlcnZlciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRuLlNwbGl0KCcuJylbMF0uRXF1YWxzKCRzaG9ydCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpKSB7IHJldHVybiAkZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFJlZnVzZXMgKHJlcGxpY2FfcmV2ZXJzZV9ub3RfcmVhZHkpIHVubGVzcyB0aGlzIGhvc3QgY2FuIHJlY2VpdmUgdGhlIHJldmVyc2VkIHJlcGxpY2F0aW9uIGZyb20gJE5ld1ByaW1hcnk7IHJldHVybnMgdGhlIGF1dGhvcml6YXRpb24gZW50cnkuCmZ1bmN0aW9uIEFzc2VydC1ScFJldmVyc2VSZWFkeShbc3RyaW5nXSROZXdQcmltYXJ5KSB7CiAgICBpZiAoJE5ld1ByaW1hcnkgLWVxICcnKSB7IFN0b3AtV2l0aCAncmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeScgJ1RoZSByZXBsaWNhIHNlcnZlciBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBub3Qga25vd24sIHNvIHRoZSByZXZlcnNlZCByZXBsaWNhdGlvbiBjYW5ub3QgYmUgcHJlcGFyZWQuJyB9CiAgICAkc3J2ID0gSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvblNlcnZlcgogICAgJG9rID0gKChHZXQtUHJvcCAkc3J2ICdSZXBsaWNhdGlvbkVuYWJsZWQnKSAtZXEgJHRydWUgLWFuZCBbaW50XShHZXQtUHJvcCAkc3J2ICdLZXJiZXJvc0F1dGhlbnRpY2F0aW9uUG9ydCcpIC1lcSA4MCAtYW5kIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1Qcm9wICRzcnYgJ0FsbG93ZWRBdXRoZW50aWNhdGlvblR5cGUnKSkuQ29udGFpbnMoJ2tlcmJlcm9zJykpCiAgICBpZiAoLW5vdCAkb2spIHsgU3RvcC1XaXRoICdyZXBsaWNhX3JldmVyc2Vfbm90X3JlYWR5JyAoJ1RoaXMgY29tcHV0ZXIgY2Fubm90IHJlY2VpdmUgdGhlIHJldmVyc2VkIHJlcGxpY2F0aW9uOiBpdCBpcyBub3Qgc2V0IHVwIGFzIGEgcmVwbGljYXRpb24gc2VydmVyIGZvciBLZXJiZXJvcyBvdmVyIEhUVFAgKHBvcnQgODApLiBVc2UgIkFsbG93IHRoaXMgaG9zdCB0byByZWNlaXZlIHJlcGxpY2FzIiBvbiB0aGlzIGNvbXB1dGVyLCBuYW1pbmcgJyArICROZXdQcmltYXJ5ICsgJyBhcyB0aGUgcHJpbWFyeSwgYW5kIHRyeSBhZ2Fpbi4gTm90aGluZyB3YXMgY2hhbmdlZC4nKSB9CiAgICAkcnVsZSA9IEdldC1ScEZpcmV3YWxsUnVsZQogICAgaWYgKCRudWxsIC1lcSAkcnVsZSAtb3IgLW5vdCAoVGVzdC1ScFJ1bGVFbmFibGVkICRydWxlKSkgeyBTdG9wLVdpdGggJ3JlcGxpY2FfcmV2ZXJzZV9ub3RfcmVhZHknICgnVGhpcyBjb21wdXRlciBjYW5ub3QgcmVjZWl2ZSB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb246IHRoZSBmaXJld2FsbCBydWxlIGZvciB0aGUgSHlwZXItViBSZXBsaWNhIEhUVFAgbGlzdGVuZXIgaXMgbWlzc2luZyBvciBvZmYuIFVzZSAiQWxsb3cgdGhpcyBob3N0IHRvIHJlY2VpdmUgcmVwbGljYXMiIG9uIHRoaXMgY29tcHV0ZXIsIG5hbWluZyAnICsgJE5ld1ByaW1hcnkgKyAnIGFzIHRoZSBwcmltYXJ5LCBhbmQgdHJ5IGFnYWluLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicpIH0KICAgICRlbnRyeSA9IEZpbmQtUnBSZXZlcnNlRW50cnkgJE5ld1ByaW1hcnkKICAgIGlmICgkbnVsbCAtZXEgJGVudHJ5KSB7IFN0b3AtV2l0aCAncmVwbGljYV9yZXZlcnNlX25vdF9yZWFkeScgKCdUaGlzIGNvbXB1dGVyIGRvZXMgbm90IGFsbG93ICcgKyAkTmV3UHJpbWFyeSArICcgYXMgYSBwcmltYXJ5IHNlcnZlciwgc28gaXQgY2Fubm90IHJlY2VpdmUgdGhlIHJldmVyc2VkIHJlcGxpY2F0aW9uLiBVc2UgIkFsbG93IHRoaXMgaG9zdCB0byByZWNlaXZlIHJlcGxpY2FzIiBvbiB0aGlzIGNvbXB1dGVyLCBuYW1pbmcgJyArICROZXdQcmltYXJ5ICsgJyBhcyB0aGUgcHJpbWFyeSwgYW5kIHRyeSBhZ2Fpbi4gTm90aGluZyB3YXMgY2hhbmdlZC4nKSB9CiAgICByZXR1cm4gJGVudHJ5Cn0KIyA9PT09IGVuZCBvZiB0aGUgc2hhcmVkIGJsb2NrID09PT0KCmZ1bmN0aW9uIEdldC1ScFBhcmFtKCRFLCBbc3RyaW5nXSROYW1lKSB7IHJldHVybiAoR2V0LVByb3AgJEUucGFyYW1zICROYW1lKSB9CmZ1bmN0aW9uIEdldC1ScFZtSWQoJEUpIHsgcmV0dXJuIChDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1ScFBhcmFtICRFICd2bUlkJykpIH0KIyBXaGV0aGVyIHRoZSBWTSAoYnkgSUQpIGlzIGluIHRoaXMgSHlwZXItViBzdGF0ZSwgdGhlIG51bWVyaWMtZnJlZSB3YXk6IHRoZSBlbnVtJ3MgbmFtZSBhcyBzbmFrZSBjYXNlIHRleHQuCmZ1bmN0aW9uIEdldC1ScFZtUnVuKFtzdHJpbmddJFZtSWQpIHsgcmV0dXJuIChDb252ZXJ0VG8tRW51bVRleHQgKEdldC1ScFNuYXBzaG90ICRWbUlkKS52bS5TdGF0ZSkgfQojIFRoZSBWTSdzIE1zdm1fQ29tcHV0ZXJTeXN0ZW0sIHBpY2tlZCBvdXQgb2YgdGhlIGFuc3dlciBieSBpdHMgSUQgKGEgQ0lNIGZpbHRlciBpcyBhIGxpdGVyYWwgb25seSkuCmZ1bmN0aW9uIEdldC1ScFZtU3lzdGVtKFtzdHJpbmddJFZtSWQpIHsKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRmlsdGVyICJDYXB0aW9uPSdWaXJ0dWFsIE1hY2hpbmUnIikpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJHMuTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkVm1JZCkgeyByZXR1cm4gJHMgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KIyBTdGFydHMgdGhlIFZNOiB0aGUgcmVxdWVzdCBnb2VzIHRvIEh5cGVyLVYgYW5kIHJldHVybnM7IHRoZSBzdGVwJ3MgVGVzdC1TdGVwIHNlZXMgdGhlIHN0YXRlLgpmdW5jdGlvbiBTdGFydC1ScFZtKFtzdHJpbmddJFZtSWQpIHsKICAgICRzeXMgPSBHZXQtUnBWbVN5c3RlbSAkVm1JZAogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkc3lzIC1NZXRob2ROYW1lIFJlcXVlc3RTdGF0ZUNoYW5nZSAtQXJndW1lbnRzIEB7IFJlcXVlc3RlZFN0YXRlID0gW3VpbnQxNl0yIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICRydiA9IFtpbnRdJHIuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLW5lIDAgLWFuZCAkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9Cn0KIyBBc2tzIHRoZSBndWVzdCB0byBzaHV0IGRvd24gKGl0IG5ldmVyIHR1cm5zIHRoZSBWTSBvZmYsIGFuZCBub3RoaW5nIGhlcmUgZXNjYWxhdGVzIHRvIGl0KSwgYW5kIHJldHVybnMgYXQgb25jZS4KZnVuY3Rpb24gU3RhcnQtUnBHdWVzdFNodXRkb3duKFtzdHJpbmddJFZtSWQpIHsKICAgICRmb3VuZCA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fU2h1dGRvd25Db21wb25lbnQgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5TeXN0ZW1OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICRWbUlkIH0pCiAgICBpZiAoJGZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm9faW50ZWdyYXRpb24nICdUaGUgdmlydHVhbCBtYWNoaW5lIGNhbm5vdCBiZSBhc2tlZCB0byBzaHV0IGRvd246IGl0cyBTaHV0ZG93biBpbnRlZ3JhdGlvbiBzZXJ2aWNlIGlzIG5vdCBhbnN3ZXJpbmcuJyB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmb3VuZFswXSAtTWV0aG9kTmFtZSBJbml0aWF0ZVNodXRkb3duIC1Bcmd1bWVudHMgQHsgRm9yY2UgPSAkdHJ1ZTsgUmVhc29uID0gJ0Vhc3lSTU0nIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICRydiA9IFtpbnRdJHIuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLW5lIDAgLWFuZCAkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9Cn0KZnVuY3Rpb24gR2V0LVJwTWludXRlc1NpbmNlKCRUaW1lKSB7CiAgICAkdCA9IENvbnZlcnRUby1VdGNUaW1lICRUaW1lCiAgICBpZiAoJG51bGwgLWVxICR0KSB7IHJldHVybiAwIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXTo6VXRjTm93IC0gJHQpLlRvdGFsTWludXRlcwp9CmZ1bmN0aW9uIEdldC1ScFNhZmUoW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kVGV4dCkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkQ29kZTsgdGV4dCA9ICRUZXh0IH0gfQoKIyBNNTogYSByb2xsYmFjayB0aGF0IGNvbWVzIHdoaWxlIHRoZSBzdGVwJ3Mgd29yayB0YXNrIHN0aWxsIHJ1bnMgbXVzdCBub3QgbGV0IHRoZSBsYXRlIHRhc2sgZmluaXNoIGEgZmFpbG92ZXIuIFRoZSB0YXNrIGlzIHN0b3BwZWQgYW5kIHJlbW92ZWQsCiMgYW5kIHRoZSBzdGVwJ3Mgd29yayBpcyBtYXJrZWQgc3RvcHBlZCB3aXRoIHRoZSB0aW1lOyB0aGUgcm9sbGJhY2sgaXMgdGhlbiBpbnRlcnJ1cHRlZCwgYmVjYXVzZSBIeXBlci1WIGdvZXMgb24gd2l0aCB3aGF0IHRoZSB0YXNrIGJlZ2FuIGZvciBhCiMgbW9tZW50IGFmdGVyIHRoZSB0YXNrIGlzIGdvbmUgYW5kIHRoZSBydW5uZXIncyBsb29wIG5ldmVyIHdhaXRzLiBBIHBlcnNvbiByb2xscyBiYWNrIGFnYWluIGFmdGVyIGEgbWludXRlLCBhbmQgb25seSB0aGVuIGlzIHRoZSBWTSdzIHJlcGxpY2F0aW9uCiMgcmVhZCBhbmQgYWN0ZWQgb24uIEEgdGFzayB0aGF0IHdpbGwgbm90IHN0b3AgaXMgYW4gaW50ZXJydXB0aW9uIHRvby4gTm90aGluZyBoZXJlIHNsZWVwcy4KZnVuY3Rpb24gU3RvcC1ScFdvcmsoJEUsICRTdGVwKSB7CiAgICAkdyA9IEdldC1Qcm9wICRTdGVwICd3b3JrJwogICAgaWYgKCRudWxsIC1lcSAkdykgeyByZXR1cm4gfQogICAgJG5hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAndGFzaycpCiAgICAkc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAnc3RhdGUnKQogICAgaWYgKCRzdGF0ZSAtZXEgJ3J1bm5pbmcnIC1hbmQgJG5hbWUgLW5lICcnKSB7CiAgICAgICAgdHJ5IHsgU3RvcC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJHQgPSBHZXQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJG5hbWUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLW5lICR0IC1hbmQgW3N0cmluZ10kdC5TdGF0ZSAtZXEgJ1J1bm5pbmcnKSB7IFN0b3AtV2l0aCAncmVwbGljYV93b3JrX3J1bm5pbmcnICdUaGUgd29yayB0YXNrIG9mIHRoaXMgc3RlcCBpcyBzdGlsbCBydW5uaW5nIGFuZCBkaWQgbm90IHN0b3AuIE5vdGhpbmcgd2FzIHJvbGxlZCBiYWNrLiBUcnkgYWdhaW4gaW4gYSBtaW51dGUuJyB9CiAgICAgICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgd29yayA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB0YXNrID0gJG5hbWU7IHN0YXJ0ZWRBdCA9IChHZXQtUHJvcCAkdyAnc3RhcnRlZEF0Jyk7IHN0YXRlID0gJ3N0b3BwZWQnOyBzdG9wcGVkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9ub3Rfc2V0dGxlZCcgJ1RoZSBmYWlsb3ZlciB0YXNrIHdhcyBzdG9wcGVkLCBhbmQgSHlwZXItViBuZWVkcyBhIG1pbnV0ZSB0byBmaW5pc2ggd2hhdCBpdCBiZWdhbi4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2sgeWV0OiByb2xsIGJhY2sgYWdhaW4gaW4gYSBtaW51dGUuJwogICAgfQogICAgaWYgKCRzdGF0ZSAtZXEgJ3N0b3BwZWQnIC1hbmQgKEdldC1ScE1pbnV0ZXNTaW5jZSAoR2V0LVByb3AgJHcgJ3N0b3BwZWRBdCcpKSAtbHQgMSkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9ub3Rfc2V0dGxlZCcgJ1RoZSBmYWlsb3ZlciB0YXNrIHdhcyBzdG9wcGVkIGEgbW9tZW50IGFnby4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2sgeWV0OiByb2xsIGJhY2sgYWdhaW4gaW4gYSBtaW51dGUuJwogICAgfQp9CgojIEY0OiB0aGUgcmVwbGljYXRpb24gc3RhdGVzIHRoYXQgYXJlIFNFVFRMRUQgKEh5cGVyLVYgaXMgbm90IGluIHRoZSBtaWRkbGUgb2YgY2hhbmdpbmcgdGhlbSkuIEEgcm9sbGJhY2sgb2YgYSBmYWlsb3ZlciwgYSByZXZlcnNhbCBvciBhCiMgcHJlcGFyYXRpb24gYWN0cyBvbmx5IG9uIGEgc2V0dGxlZCBzdGF0ZTsgb24gYW55dGhpbmcgZWxzZSAtLSBhIHRyYW5zaXRpb25hbCBzdGF0ZSBzdWNoIGFzIHJlY292ZXJ5X2luX3Byb2dyZXNzLCBvciBvbmUgdGhpcyBydW5uZXIgZG9lcyBub3QKIyBrbm93IC0tIGl0IHJlZnVzZXMgcmVwbGljYV9ub3Rfc2V0dGxlZCBhbmQgdGhlIHN0ZXAgc3RheXMgaW50ZXJydXB0ZWQsIHNvIGEgbGF0ZSBjaGFuZ2UgY2FuIG5ldmVyIHNsaXAgcGFzdCBhIG5vLW9wIHJvbGxiYWNrIGFuZCBmaW5pc2ggYQojIGZhaWxvdmVyIGJlaGluZCBpdCAod2hpY2ggd291bGQgcmFpc2UgYSBjb3B5IGhlcmUgd2hpbGUgdGhlIHByaW1hcnkgaXMgY2FuY2VsbGVkKS4gQSBXSElURUxJU1QsIHNvIGEgbmV3IG9yIHVua25vd24gc3RhdGUgZmFpbHMgc2FmZSAocmVmdXNlZCkuCmZ1bmN0aW9uIEdldC1ScFNldHRsZWRTdGF0ZXMgewogICAgcmV0dXJuIEAoJ2Rpc2FibGVkJywgJ3JlYWR5X2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywgJ3JlcGxpY2F0aW5nJywgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicsCiAgICAgICAgJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicsICdmYWlsZWRfb3ZlcicsICdzdXNwZW5kZWQnLCAnZXJyb3InLCAncmVzeW5jaHJvbml6ZV9zdXNwZW5kZWQnKQp9CmZ1bmN0aW9uIFRlc3QtUnBTZXR0bGVkKCRTbmFwKSB7IHJldHVybiAoKEdldC1ScFNldHRsZWRTdGF0ZXMpIC1jb250YWlucyBbc3RyaW5nXSRTbmFwLnN0YXRlKSB9CmZ1bmN0aW9uIEFzc2VydC1ScFNldHRsZWQoJFNuYXApIHsKICAgIGlmICgtbm90IChUZXN0LVJwU2V0dGxlZCAkU25hcCkpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2Ffbm90X3NldHRsZWQnICgnVGhlIHJlcGxpY2F0aW9uIGlzIGluIHN0YXRlICInICsgW3N0cmluZ10kU25hcC5zdGF0ZSArICciLCB3aGljaCBpcyBzdGlsbCBjaGFuZ2luZy4gTm90aGluZyB3YXMgcm9sbGVkIGJhY2sgeWV0OiB0cnkgYWdhaW4gaW4gYSBtaW51dGUsIHdoZW4gaXQgaGFzIHNldHRsZWQuJykKICAgIH0KfQojIFRoZSBsYXN0IHRpbWUgYSByZXBsaWNhdGlvbiB3YXMgYXBwbGllZCB0byB0aGlzIHZpcnR1YWwgbWFjaGluZSBhcyBhIHJlcGxpY2EsIG9yICRudWxsIHdoZW4gaXQgY2Fubm90IGJlIHJlYWQuCmZ1bmN0aW9uIEdldC1ScExhc3RSZXBsaWNhdGlvbigkVm0pIHsKICAgICRtID0gJG51bGwKICAgIHRyeSB7ICRtID0gSHlwZXItVlxNZWFzdXJlLVZNUmVwbGljYXRpb24gLVZNICRWbSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRuIGluIEAoJ0xhc3RSZXBsaWNhdGlvblRpbWUnLCAnTFJlcGxUaW1lJykpIHsKICAgICAgICAkdiA9IEdldC1Qcm9wICRtICRuCiAgICAgICAgaWYgKCRudWxsIC1uZSAkdikgewogICAgICAgICAgICAkdCA9IENvbnZlcnRUby1VdGNUaW1lICR2CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHQgLWFuZCAkdC5ZZWFyIC1ndCAyMDAwKSB7IHJldHVybiAkdCB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGtpbmQgcmVwbGljYV9jb25maWd1cmU6IHJlcGxpY2FfY29uZmlndXJlX2hvc3QuIE9uZSBzdGVwLCBjb25maWd1cmU6IHRoZSByZXBsaWNhdGlvbiBzZXJ2ZXIgYWNjZXB0cyBLZXJiZXJvcyBvdmVyIEhUVFAgKHBvcnQgODApLCB0aGUKIyBwcmltYXJ5IGlzIGF1dGhvcml6ZWQsIEh5cGVyLVYncyBmaXJld2FsbCBydWxlIGZvciB0aGUgbGlzdGVuZXIgaXMgb24uIFdoYXQgd2FzIHRoZXJlIGJlZm9yZSBpcyBpbiBwYXJhbXMuYmVmb3JlLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfY29uZmlndXJlLWNvbmZpZ3VyZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkcHJpbWFyeSA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdwcmltYXJ5U2VydmVyJykKICAgICRzcnYgPSBIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uU2VydmVyCiAgICBpZiAoKEdldC1Qcm9wICRzcnYgJ1JlcGxpY2F0aW9uRW5hYmxlZCcpIC1uZSAkdHJ1ZSAtb3IgW2ludF0oR2V0LVByb3AgJHNydiAnS2VyYmVyb3NBdXRoZW50aWNhdGlvblBvcnQnKSAtbmUgODApIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICBpZiAoLW5vdCAoQ29udmVydFRvLUVudW1UZXh0IChHZXQtUHJvcCAkc3J2ICdBbGxvd2VkQXV0aGVudGljYXRpb25UeXBlJykpLkNvbnRhaW5zKCdrZXJiZXJvcycpKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgJGhhdmUgPSBAKEh5cGVyLVZcR2V0LVZNUmVwbGljYXRpb25BdXRob3JpemF0aW9uRW50cnkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5BbGxvd2VkUHJpbWFyeVNlcnZlcikuRXF1YWxzKCRwcmltYXJ5LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSB9KQogICAgaWYgKCRoYXZlLkNvdW50IC1lcSAwKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgJHJ1bGUgPSBHZXQtUnBGaXJld2FsbFJ1bGUKICAgIGlmICgkbnVsbCAtZXEgJHJ1bGUgLW9yIC1ub3QgKFRlc3QtUnBSdWxlRW5hYmxlZCAkcnVsZSkpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9jb25maWd1cmUtY29uZmlndXJlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwcmltYXJ5ID0gW3N0cmluZ10oR2V0LVJwUGFyYW0gJEUgJ3ByaW1hcnlTZXJ2ZXInKQogICAgJHN0b3JhZ2UgPSBbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAnc3RvcmFnZVBhdGgnKQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkc3RvcmFnZSkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICAkcnVsZSA9IEdldC1ScEZpcmV3YWxsUnVsZQogICAgaWYgKCRudWxsIC1lcSAkcnVsZSkgeyBTdG9wLVdpdGggJ3JlcGxpY2FfZmlyZXdhbGxfbWlzc2luZycgJ1RoaXMgY29tcHV0ZXIgaGFzIG5vIGZpcmV3YWxsIHJ1bGUgZm9yIHRoZSBIeXBlci1WIFJlcGxpY2EgSFRUUCBsaXN0ZW5lciwgc28gaXQgY2Fubm90IHJlY2VpdmUgcmVwbGljYXMuJyB9CiAgICAkc3J2ID0gSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvblNlcnZlcgogICAgaWYgKChHZXQtUHJvcCAkc3J2ICdSZXBsaWNhdGlvbkVuYWJsZWQnKSAtZXEgJHRydWUgLWFuZCBbaW50XShHZXQtUHJvcCAkc3J2ICdLZXJiZXJvc0F1dGhlbnRpY2F0aW9uUG9ydCcpIC1uZSA4MCkgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9wb3J0X2RpZmZlcnMnICdSZXBsaWNhdGlvbiBpcyBhbHJlYWR5IG9uIHdpdGggYW5vdGhlciBwb3J0LiBFYXN5Uk1NIHVzZXMgcG9ydCA4MDsgY2hhbmdlIGl0IGluIEh5cGVyLVYgTWFuYWdlciBmaXJzdC4nCiAgICB9CiAgICAjIENlcnRpZmljYXRlIHJlcGxpY2F0aW9uIHRoYXQgaXMgc2V0IHVwIGFscmVhZHkgc3RheXM6IHRoZSBob3N0IHRoZW4gYWNjZXB0cyBib3RoLgogICAgJGF1dGggPSAnS2VyYmVyb3MnCiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAoR2V0LVByb3AgJHNydiAnQWxsb3dlZEF1dGhlbnRpY2F0aW9uVHlwZScpKS5Db250YWlucygnY2VydGlmaWNhdGUnKSkgeyAkYXV0aCA9ICdDZXJ0aWZpY2F0ZUFuZEtlcmJlcm9zJyB9CiAgICBIeXBlci1WXFNldC1WTVJlcGxpY2F0aW9uU2VydmVyIC1SZXBsaWNhdGlvbkVuYWJsZWQgJHRydWUgLUFsbG93ZWRBdXRoZW50aWNhdGlvblR5cGUgJGF1dGggLUtlcmJlcm9zQXV0aGVudGljYXRpb25Qb3J0IDgwIC1FcnJvckFjdGlvbiBTdG9wCiAgICAkaGF2ZSA9IEAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLkFsbG93ZWRQcmltYXJ5U2VydmVyKS5FcXVhbHMoJHByaW1hcnksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pCiAgICBpZiAoJGhhdmUuQ291bnQgLWVxIDApIHsgSHlwZXItVlxOZXctVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtQWxsb3dlZFByaW1hcnlTZXJ2ZXIgJHByaW1hcnkgLVJlcGxpY2FTdG9yYWdlTG9jYXRpb24gJHN0b3JhZ2UgLVRydXN0R3JvdXAgJ0Vhc3lSTU0nIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIGlmICgtbm90IChUZXN0LVJwUnVsZUVuYWJsZWQgJHJ1bGUpKSB7IEVuYWJsZS1OZXRGaXJld2FsbFJ1bGUgLU5hbWUgJ1ZJUlQtSFZSSFRUUEwtSW4tVENQLU5vU2NvcGUnIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CiMgUHV0cyBiYWNrIHdoYXQgcGFyYW1zLmJlZm9yZSBzYXlzIHdhcyB0aGVyZTogYW4gZW50cnkgdGhpcyBvcGVyYXRpb24gbWFkZSBnb2VzLCB0aGUgbGlzdGVuZXIncyBydWxlIGdvZXMgb2ZmIGlmIGl0IHdhcyBvZmYsIGFuZCB0aGUKIyBzZXJ2ZXIgZ29lcyBiYWNrIHRvIGl0cyBhdXRoZW50aWNhdGlvbiAob3Igb2ZmIGlmIGl0IHdhcyBvZmYpLiBOb3RoaW5nIGVsc2UgaXMgdG91Y2hlZC4KZnVuY3Rpb24gVW5kby1yZXBsaWNhX3VuZG9fY29uZmlndXJlKCRFLCAkU3RlcCwgJElkcykgewogICAgJGIgPSBHZXQtUnBQYXJhbSAkRSAnYmVmb3JlJwogICAgJHByaW1hcnkgPSBbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncHJpbWFyeVNlcnZlcicpCiAgICBpZiAoKEdldC1Qcm9wICRiICdlbnRyeUV4aXN0ZWQnKSAtbmUgJHRydWUpIHsKICAgICAgICAkaGF2ZSA9IEAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbkF1dGhvcml6YXRpb25FbnRyeSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLkFsbG93ZWRQcmltYXJ5U2VydmVyKS5FcXVhbHMoJHByaW1hcnksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pCiAgICAgICAgaWYgKCRoYXZlLkNvdW50IC1ndCAwKSB7IEh5cGVyLVZcUmVtb3ZlLVZNUmVwbGljYXRpb25BdXRob3JpemF0aW9uRW50cnkgLUFsbG93ZWRQcmltYXJ5U2VydmVyICRwcmltYXJ5IC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICB9CiAgICAkcnVsZSA9IEdldC1ScEZpcmV3YWxsUnVsZQogICAgaWYgKCRudWxsIC1uZSAkcnVsZSAtYW5kIChHZXQtUHJvcCAkYiAnZmlyZXdhbGxFbmFibGVkJykgLW5lICR0cnVlIC1hbmQgKFRlc3QtUnBSdWxlRW5hYmxlZCAkcnVsZSkpIHsgRGlzYWJsZS1OZXRGaXJld2FsbFJ1bGUgLU5hbWUgJ1ZJUlQtSFZSSFRUUEwtSW4tVENQLU5vU2NvcGUnIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIGlmICgoR2V0LVByb3AgJGIgJ2VuYWJsZWQnKSAtbmUgJHRydWUpIHsKICAgICAgICBIeXBlci1WXFNldC1WTVJlcGxpY2F0aW9uU2VydmVyIC1SZXBsaWNhdGlvbkVuYWJsZWQgJGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wCiAgICB9IGVsc2UgewogICAgICAgICR3YXMgPSBbc3RyaW5nXShHZXQtUHJvcCAkYiAnYXV0aGVudGljYXRpb24nKQogICAgICAgICRhdXRoID0gJ0tlcmJlcm9zJwogICAgICAgIGlmICgkd2FzIC1lcSAnY2VydGlmaWNhdGUnKSB7ICRhdXRoID0gJ0NlcnRpZmljYXRlJyB9IGVsc2VpZiAoJHdhcyAtZXEgJ2NlcnRpZmljYXRlX2FuZF9rZXJiZXJvcycpIHsgJGF1dGggPSAnQ2VydGlmaWNhdGVBbmRLZXJiZXJvcycgfQogICAgICAgIEh5cGVyLVZcU2V0LVZNUmVwbGljYXRpb25TZXJ2ZXIgLUFsbG93ZWRBdXRoZW50aWNhdGlvblR5cGUgJGF1dGggLUVycm9yQWN0aW9uIFN0b3AKICAgIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1yZXBsaWNhX2NvbmZpZ3VyZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2NvbmZpZ3VyZS5jb25maWd1cmUnICdUaGUgaG9zdCBhY2NlcHRzIHJlcGxpY2FzIG9ubHkgd2hlbiBhbGwgb2YgaXQgaXMgc2V0OiB0aGUgc2VydmVyLCB0aGUgYXV0aG9yaXplZCBwcmltYXJ5IGFuZCB0aGUgZmlyZXdhbGwgcnVsZS4gUmVzdW1lIGZpbmlzaGVzIHdoYXQgaXMgbWlzc2luZzsgUm9sbCBiYWNrIHB1dHMgYmFjayB3aGF0IHdhcyB0aGVyZSBiZWZvcmUuJykKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX2VuYWJsZTogcmVwbGljYV9lbmFibGUuIFN0ZXBzIGVuYWJsZSAocmVwbGljYXRpb24gb24sIGZpcnN0IGNvcHkgbm90IHN0YXJ0ZWQpIGFuZCBzdGFydF9pbml0aWFsICh0aGUgZmlyc3QgY29weSBiZWdpbnM7CiMgSHlwZXItViBnb2VzIG9uIHdpdGggaXQgYnkgaXRzZWxmLCBhbmQgaXQgc3Vydml2ZXMgYSByZXN0YXJ0IG9mIGVpdGhlciBob3N0KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2VuYWJsZS1lbmFibGUoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtbmUgJ2Rpc2FibGVkJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX2VuYWJsZS1lbmFibGUoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAkaWQKICAgIEFzc2VydC1ScEFsbG93ZWQgJ2VuYWJsZScgJHNuYXAKICAgICMgVGhlIFZNIGlzIHdyaXR0ZW4gZG93biwgYW5kIHNhdmVkLCBiZWZvcmUgdGhlIGVmZmVjdCB0aGF0IG1ha2VzIHRoZSByZXBsaWNhdGlvbjsgaXQgaXMgYSByZWdpc3RlcmVkIFZNLCBuZXZlciBhIGxlZnRvdmVyIGNhbmRpZGF0ZS4KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICd2bScgJGlkIDAgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRzcGVjID0gQHsKICAgICAgICBSZXBsaWNhU2VydmVyTmFtZSA9IFtzdHJpbmddKEdldC1ScFBhcmFtICRFICdyZXBsaWNhU2VydmVyJykKICAgICAgICBSZXBsaWNhU2VydmVyUG9ydCA9IDgwCiAgICAgICAgQXV0aGVudGljYXRpb25UeXBlID0gJ0tlcmJlcm9zJwogICAgICAgIFJlcGxpY2F0aW9uRnJlcXVlbmN5U2VjID0gW2ludF0oR2V0LVJwUGFyYW0gJEUgJ2ZyZXF1ZW5jeVNlY29uZHMnKQogICAgICAgIENvbXByZXNzaW9uRW5hYmxlZCA9ICgoR2V0LVJwUGFyYW0gJEUgJ2NvbXByZXNzaW9uJykgLWVxICR0cnVlKQogICAgfQogICAgJHBvaW50cyA9IFtpbnRdKEdldC1ScFBhcmFtICRFICdyZWNvdmVyeVBvaW50cycpCiAgICBpZiAoJHBvaW50cyAtZ3QgMCkgeyAkc3BlY1snUmVjb3ZlcnlIaXN0b3J5J10gPSAkcG9pbnRzIH0KICAgIEh5cGVyLVZcRW5hYmxlLVZNUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIEBzcGVjIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9lbmFibGUtc3RhcnRfaW5pdGlhbCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKEAoJ2luaXRpYWxfcmVwbGljYXRpb25faW5fcHJvZ3Jlc3MnLCAnd2FpdGluZ19mb3JfaW5pdGlhbF9yZXBsaWNhdGlvbicsICdyZXBsaWNhdGluZycpIC1jb250YWlucyAkc25hcC5zdGF0ZSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX2VuYWJsZS1zdGFydF9pbml0aWFsKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoJHNuYXAubW9kZSAtbmUgJ3ByaW1hcnknKSB7IFN0b3AtV2l0aCAncmVwbGljYV9zdGF0ZScgKCdUaGUgcmVwbGljYXRpb24gb2YgdGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgaW4gbW9kZSAiJyArICRzbmFwLm1vZGUgKyAnIiwgc3RhdGUgIicgKyAkc25hcC5zdGF0ZSArICciLCB3aGljaCBkb2VzIG5vdCBhbGxvdyB0aGlzLicpIH0KICAgIGlmICgkc25hcC5zdGF0ZSAtZXEgJ3JlYWR5X2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJykgewogICAgICAgIEh5cGVyLVZcU3RhcnQtVk1Jbml0aWFsUmVwbGljYXRpb24gLVZNICRzbmFwLnZtIC1FcnJvckFjdGlvbiBTdG9wCiAgICB9IGVsc2VpZiAoQCgnaW5pdGlhbF9yZXBsaWNhdGlvbl9pbl9wcm9ncmVzcycsICd3YWl0aW5nX2Zvcl9pbml0aWFsX3JlcGxpY2F0aW9uJywgJ3JlcGxpY2F0aW5nJykgLW5vdGNvbnRhaW5zICRzbmFwLnN0YXRlKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgJHNuYXAubW9kZSArICciLCBzdGF0ZSAiJyArICRzbmFwLnN0YXRlICsgJyIsIHdoaWNoIGRvZXMgbm90IGFsbG93IHRoaXMuJykKICAgIH0KICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CiMgUm9sbCBiYWNrIGlzICJ0dXJuIHRoZSByZXBsaWNhdGlvbiBvZmYgYWdhaW4iOiB0aGUgcmVwbGljYSB2aXJ0dWFsIG1hY2hpbmUgb24gdGhlIG90aGVyIGhvc3QgaXMgbGVmdCBhcyBpdCBpcyAoYSByZWdpc3RlcmVkIFZNKS4KZnVuY3Rpb24gVW5kby1yZXBsaWNhX3VuZG9fZW5hYmxlKCRFLCAkU3RlcCwgJElkcykgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtbmUgJ2Rpc2FibGVkJykgewogICAgICAgICMgUGlwZWQgYnkgdGhlIHJlcGxpY2F0aW9uIG9iamVjdDogUmVtb3ZlLVZNUmVwbGljYXRpb24gLVZNIDxvYmplY3Q+IHRocm93cyBhIE51bGxSZWZlcmVuY2UgVmlydHVhbGl6YXRpb25FeGNlcHRpb24gb24gYSByZWFsIGhvc3QuCiAgICAgICAgJHJlcCA9IEAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbiAtVk0gJHNuYXAudm0gLUVycm9yQWN0aW9uIFN0b3ApCiAgICAgICAgaWYgKCRyZXAuQ291bnQgLWd0IDApIHsgJHJlcCB8IEh5cGVyLVZcUmVtb3ZlLVZNUmVwbGljYXRpb24gLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0KfQpmdW5jdGlvbiBHZXQtU2FmZS1yZXBsaWNhX2VuYWJsZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgaWYgKCRudWxsIC1uZSAkU3RlcCAtYW5kIFtzdHJpbmddJFN0ZXAubmFtZSAtZXEgJ3N0YXJ0X2luaXRpYWwnKSB7CiAgICAgICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2VuYWJsZS5zdGFydF9pbml0aWFsJyAnUmVwbGljYXRpb24gaXMgb24gYW5kIHRoZSBmaXJzdCBjb3B5IGlzIGJlaW5nIHN0YXJ0ZWQuIEh5cGVyLVYgZG9lcyB0aGUgY29weSBpdHNlbGYuIFJlc3VtZSBzdGFydHMgaXQgaWYgaXQgZGlkIG5vdCBzdGFydDsgUm9sbCBiYWNrIHR1cm5zIHRoZSByZXBsaWNhdGlvbiBvZmYuJykKICAgIH0KICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9lbmFibGUuZW5hYmxlJyAnTm90aGluZyBpcyBjb3BpZWQgeWV0LiBSZXN1bWUgdHVybnMgcmVwbGljYXRpb24gb247IFJvbGwgYmFjayBsZWF2ZXMgdGhlIHZpcnR1YWwgbWFjaGluZSBhcyBpdCB3YXMuJykKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQ6IHRoZSBwcmltYXJ5J3MgaGFsZiBvZiBhIHBsYW5uZWQgZmFpbG92ZXIuIG1vZGUgcHJlcGFyZTogcXVpZXNjZSAodGhlIGd1ZXN0IGlzIHNodXQgZG93biksIHNlbmRfZGVsdGEKIyAodGhlIGxhc3QgY2hhbmdlcyBnbyB0byB0aGUgcmVwbGljYTsgdGhlIFZNIGlzIHRoZW4gInByZXBhcmVkIGZvciBmYWlsb3ZlciIpLiBtb2RlIGNhbmNlbDogY2FuY2VsICh0aGUgcHJlcGFyYXRpb24gaXMgY2FuY2VsbGVkIGFuZAojIHJlcGxpY2F0aW9uIGdvZXMgb24pLCBzdGFydCAodGhlIFZNIGlzIHN0YXJ0ZWQgYWdhaW4gd2hlbiBhc2tlZCkuIFRoZSByZXBsaWNhIGlzIHN3aXRjaGVkIG92ZXIgYnkgcmVwbGljYV9yZXZlcnNlLCBvbiB0aGUgb3RoZXIgaG9zdCwKIyBhbmQgb25seSBhZnRlciB0aGlzIG9wZXJhdGlvbiBoYXMgc3VjY2VlZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1xdWllc2NlKCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmICgoR2V0LVJwVm1SdW4gKEdldC1ScFZtSWQgJEUpKSAtZXEgJ29mZicpIHsgcmV0dXJuICdkb25lJyB9CiAgICAjIEEgZ3Vlc3QgdGhhdCBkb2VzIG5vdCBzaHV0IGRvd24gaW4gYSBxdWFydGVyIG9mIGFuIGhvdXIgaXMgbm90IHR1cm5lZCBvZmY6IHRoZSBvcGVyYXRpb24gaXMgaW50ZXJydXB0ZWQgYW5kIGEgcGVyc29uIGRlY2lkZXMuCiAgICBpZiAoKEdldC1ScE1pbnV0ZXNTaW5jZSAoR2V0LVByb3AgJFN0ZXAgJ3N0YXJ0aW5nQXQnKSkgLWd0IDE1KSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXF1aWVzY2UoJEUsICRTdGVwLCAkWCkgewogICAgJGlkID0gR2V0LVJwVm1JZCAkRQogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAkaWQKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRzbmFwLnZtLlN0YXRlKSAtZXEgJ29mZicpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgIEFzc2VydC1ScEFsbG93ZWQgJ2ZhaWxvdmVyX3ByZXBhcmUnICRzbmFwCiAgICBTdGFydC1ScEd1ZXN0U2h1dGRvd24gJGlkCiAgICByZXR1cm4gQHsgam9iSWQgPSAnJzsgZG9uZSA9ICRmYWxzZSB9Cn0KZnVuY3Rpb24gVW5kby1yZXBsaWNhX3VuZG9fcXVpZXNjZSgkRSwgJFN0ZXAsICRJZHMpIHsKICAgICRpZCA9IEdldC1ScFZtSWQgJEUKICAgIGlmICgoR2V0LVJwUGFyYW0gJEUgJ3dhc1J1bm5pbmcnKSAtZXEgJHRydWUgLWFuZCAoR2V0LVJwVm1SdW4gJGlkKSAtZXEgJ29mZicpIHsgU3RhcnQtUnBWbSAkaWQgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtc2VuZF9kZWx0YSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgaWYgKCRzbmFwLm1vZGUgLWVxICdwcmltYXJ5JyAtYW5kICRzbmFwLnN0YXRlIC1lcSAncHJlcGFyZWRfZm9yX2ZhaWxvdmVyJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIGlmICgkc25hcC5zdGF0ZSAtZXEgJ2Vycm9yJykgeyByZXR1cm4gJ2ZhaWxlZCcgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1zZW5kX2RlbHRhKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkc25hcC52bS5TdGF0ZSkgLW5lICdvZmYnKSB7IFN0b3AtV2l0aCAndm1fbXVzdF9iZV9vZmYnICdUaGUgdmlydHVhbCBtYWNoaW5lIG11c3QgYmUgb2ZmIGJlZm9yZSB0aGUgbGFzdCBjaGFuZ2VzIGFyZSBzZW50LicgfQogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZmFpbG92ZXJfcHJlcGFyZScgJHNuYXAKICAgIHJldHVybiBAeyB3b3JrID0gJHRydWUgfQp9CiMgUnVucyBpbiBhIHdvcmsgdGFzayBvZiB0aGUgcnVubmVyOiB0aGUgY2FsbCByZXR1cm5zIHdoZW4gdGhlIGxhc3QgY2hhbmdlcyBoYXZlIHJlYWNoZWQgdGhlIHJlcGxpY2EuCmZ1bmN0aW9uIFdvcmstcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXNlbmRfZGVsdGEoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicpIHsgcmV0dXJuIEB7IHByZXBhcmVkID0gJHRydWUgfSB9CiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9wcmVwYXJlJyAkc25hcAogICAgSHlwZXItVlxTdGFydC1WTUZhaWxvdmVyIC1WTSAkc25hcC52bSAtUHJlcGFyZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBwcmVwYXJlZCA9ICR0cnVlIH0KfQojIFRoZSBsYXN0IHN0ZXAgb2YgdGhlIHByZXBhcmF0aW9uOiB0aGUgdmlydHVhbCBtYWNoaW5lIChwcmVwYXJlZCwgb2ZmLCBzdGlsbCB0aGlzIGhvc3QncykgaXMgdG9sZCB0aGF0IHRoZSBuZXcgcHJpbWFyeSBtYXkgcmVwbGljYXRlIHRvIGl0LCB3aGljaCBpcwojIHdoYXQgbGV0cyB0aGUgcmV2ZXJzYWwgb24gdGhlIG90aGVyIGhvc3QgcmVhY2ggdGhpcyBvbmUgKEh5cGVyLVY6ICJkb2VzIG5vdCBoYXZlIHRoZSBBbGxvd2VkUHJpbWFyeVNlcnZlciBwcm9wZXJ0eSBzZXQiIG90aGVyd2lzZSkuIEl0IHJ1bnMgd2hpbGUKIyB0aGUgZmFpbG92ZXIgaXMgb25seSBQUkVQQVJFRCwgc28gYSBmYWlsdXJlIGxlYXZlcyB0aGlzIGhvc3QgdGhlIHByaW1hcnk6IFJvbGwgYmFjayBjYW5jZWxzIHRoZSBwcmVwYXJhdGlvbiBhbmQgbm90aGluZyBoYXMgYmVlbiBzd2l0Y2hlZCBvdmVyLgojIE5vIHJvbGxiYWNrIG9mIGl0cyBvd246IHRoZSBhbGxvd2VkIHByaW1hcnkgb24gdGhlIHZpcnR1YWwgbWFjaGluZSBpcyBoYXJtbGVzcyB3aGlsZSBpdCByZXBsaWNhdGVzIHRoZSBvdGhlciB3YXkuCmZ1bmN0aW9uIFRlc3QtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtYXV0aG9yaXplX3JldmVyc2UoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgtbm90ICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicpKSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgJHdhbnQgPSBbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncmV2ZXJzZVByaW1hcnknKQogICAgJGhhdmUgPSBbc3RyaW5nXShHZXQtUHJvcCAoSHlwZXItVlxHZXQtVk1SZXBsaWNhdGlvbiAtVk0gJHNuYXAudm0gLUVycm9yQWN0aW9uIFN0b3AgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAxKSAnQWxsb3dlZFByaW1hcnlTZXJ2ZXInKQogICAgaWYgKCR3YW50IC1uZSAnJyAtYW5kICRoYXZlIC1uZSAnJyAtYW5kICRoYXZlLlNwbGl0KCcuJylbMF0uRXF1YWxzKCR3YW50LlNwbGl0KCcuJylbMF0sIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1hdXRob3JpemVfcmV2ZXJzZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgIyBPbmx5IGEgcHJlcGFyZWQgZmFpbG92ZXIgb2YgYSBwcmltYXJ5OiBhbnl0aGluZyBlbHNlIGlzIG5vdCB0aGUgc3RhdGUgdGhpcyBzdGVwIHdhcyBtYWRlIGZvci4KICAgIGlmICgtbm90ICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ3ByZXBhcmVkX2Zvcl9mYWlsb3ZlcicpKSB7CiAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3N0YXRlJyAoJ1RoZSByZXBsaWNhdGlvbiBvZiB0aGlzIHZpcnR1YWwgbWFjaGluZSBpcyBpbiBtb2RlICInICsgW3N0cmluZ10kc25hcC5tb2RlICsgJyIsIHN0YXRlICInICsgW3N0cmluZ10kc25hcC5zdGF0ZSArICciLCB3aGljaCBkb2VzIG5vdCBhbGxvdyB0aGlzLicpCiAgICB9CiAgICAkbmFtZWQgPSBbc3RyaW5nXShHZXQtUnBQYXJhbSAkRSAncmV2ZXJzZVByaW1hcnknKQogICAgJG5vdyA9IFtzdHJpbmddKEdldC1Qcm9wIChIeXBlci1WXEdldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtRXJyb3JBY3Rpb24gU3RvcCB8IFNlbGVjdC1PYmplY3QgLUZpcnN0IDEpICdSZXBsaWNhU2VydmVyTmFtZScpCiAgICAjIFRoZSBvdGhlciBob3N0IGlzIHRoZSBvbmUgdGhlIHByZXBhcmF0aW9uIG5hbWVkOyBhIHJlcGxpY2F0aW9uIHRoYXQgcG9pbnRzIGVsc2V3aGVyZSBub3cgaXMgbm90IGF1dGhvcml6ZWQgZm9yLgogICAgaWYgKCRuYW1lZCAtZXEgJycgLW9yIC1ub3QgJG5vdy5TcGxpdCgnLicpWzBdLkVxdWFscygkbmFtZWQuU3BsaXQoJy4nKVswXSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICBTdG9wLVdpdGggJ3JlcGxpY2FfcmV2ZXJzZV9ub3RfcmVhZHknICdUaGUgcmVwbGljYSBzZXJ2ZXIgb2YgdGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IHRoZSBvbmUgdGhlIHByZXBhcmF0aW9uIG5hbWVkLCBzbyB0aGUgcmV2ZXJzZWQgcmVwbGljYXRpb24gaXMgbm90IGF1dGhvcml6ZWQuIFJvbGwgYmFjayBhbmQgcHJlcGFyZSBhZ2Fpbi4nCiAgICB9CiAgICAkZW50cnkgPSBBc3NlcnQtUnBSZXZlcnNlUmVhZHkgJG5hbWVkCiAgICBIeXBlci1WXFNldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtQWxsb3dlZFByaW1hcnlTZXJ2ZXIgKFtzdHJpbmddKEdldC1Qcm9wICRlbnRyeSAnQWxsb3dlZFByaW1hcnlTZXJ2ZXInKSkgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CiMgUm9sbCBiYWNrIGJlZm9yZSB0aGUgc3dpdGNoLW92ZXI6IHRoZSBwcmVwYXJhdGlvbiBpcyBjYW5jZWxsZWQgYW5kIHJlcGxpY2F0aW9uIGdvZXMgb24uIChBbiBvcGVyYXRpb24gdGhhdCBoYXMgc3VjY2VlZGVkIGNhbm5vdCBiZSByb2xsZWQKIyBiYWNrOyBtb2RlIGNhbmNlbCBpcyB0aGUgd2F5IG91dCBvZiBpdCwgYW5kIHRoZSBzZXJ2ZXIgcmVmdXNlcyBpdCBvbmNlIHJlcGxpY2FfcmV2ZXJzZSBoYXMgc3RhcnRlZCBvbiB0aGUgb3RoZXIgaG9zdC4pCmZ1bmN0aW9uIFVuZG8tcmVwbGljYV91bmRvX3ByZXBhcmUoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICBTdG9wLVJwV29yayAkRSAkU3RlcAogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAkaWQKICAgICMgRjQ6IG5ldmVyIGRpc21pc3MgKG9yIGFjdCBvbikgYSBzdGF0ZSB0aGF0IGlzIHN0aWxsIGNoYW5naW5nIC0tIGEgdHJhbnNpdGlvbmFsIHN0YXRlIGhlcmUgY291bGQgc3RpbGwgc2V0dGxlIGludG8gcHJlcGFyZWRfZm9yX2ZhaWxvdmVyLAogICAgIyBhbmQgYSBuby1vcCByb2xsYmFjayB3b3VsZCBsZWF2ZSB0aGUgcHJpbWFyeSBwcmVwYXJlZCB3aGlsZSB0aGUgcmVjb3JkIHNhaWQgcm9sbGVkIGJhY2suCiAgICBBc3NlcnQtUnBTZXR0bGVkICRzbmFwCiAgICBpZiAoJHNuYXAubW9kZSAtZXEgJ3ByaW1hcnknIC1hbmQgJHNuYXAuc3RhdGUgLWVxICdwcmVwYXJlZF9mb3JfZmFpbG92ZXInKSB7IEh5cGVyLVZcU3RvcC1WTUZhaWxvdmVyIC1WTSAkc25hcC52bSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3A7IHJldHVybiB9CiAgICAjIEFueSBvdGhlciBzZXR0bGVkIHN0YXRlICh0aGUgcHJlcGFyYXRpb24gZGlkIG5vdCB0YWtlLCBvciB3YXMgYWxyZWFkeSBjYW5jZWxsZWQpOiBub3RoaW5nIHRvIHVuZG8uCn0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1jYW5jZWwoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ3JlcGxpY2F0aW5nJykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1yZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQtY2FuY2VsKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9jYW5jZWwnICRzbmFwCiAgICBIeXBlci1WXFN0b3AtVk1GYWlsb3ZlciAtVk0gJHNuYXAudm0gLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkLXN0YXJ0KCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmICgoR2V0LVJwVm1SdW4gKEdldC1ScFZtSWQgJEUpKSAtZXEgJ3J1bm5pbmcnKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC1zdGFydCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICBpZiAoKEdldC1ScFBhcmFtICRFICdzdGFydEFmdGVyJykgLW5lICR0cnVlIC1vciAoR2V0LVJwVm1SdW4gJGlkKSAtbmUgJ29mZicpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgIFN0YXJ0LVJwVm0gJGlkCiAgICByZXR1cm4gQHsgam9iSWQgPSAnJzsgZG9uZSA9ICRmYWxzZSB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtcmVwbGljYV9mYWlsb3Zlcl9wbGFubmVkKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnc2VuZF9kZWx0YScpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC5zZW5kX2RlbHRhJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBvZmYgYW5kIGl0cyByZXBsaWNhIGlzIG5lYXJseSB1cCB0byBkYXRlLiBOb3RoaW5nIGhhcyBiZWVuIHN3aXRjaGVkIG92ZXI6IHRoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgc3RpbGwgdGhpcyBob3N0JydzLiBSZXN1bWUgc2VuZHMgdGhlIGxhc3QgY2hhbmdlczsgUm9sbCBiYWNrIGNhbmNlbHMgdGhlIHByZXBhcmF0aW9uIGFuZCBzdGFydHMgdGhlIG1hY2hpbmUgYWdhaW4uJykKICAgIH0KICAgIGlmICgkbnVsbCAtbmUgJFN0ZXAgLWFuZCBbc3RyaW5nXSRTdGVwLm5hbWUgLWVxICdhdXRob3JpemVfcmV2ZXJzZScpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC5hdXRob3JpemVfcmV2ZXJzZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgb2ZmIGFuZCBwcmVwYXJlZCwgYW5kIGl0cyBsYXN0IGNoYW5nZXMgYXJlIG9uIHRoZSByZXBsaWNhLiBOb3RoaW5nIGhhcyBiZWVuIHN3aXRjaGVkIG92ZXI6IHRoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgc3RpbGwgdGhpcyBob3N0JydzLiBSZXN1bWUgbGV0cyB0aGUgb3RoZXIgaG9zdCByZXBsaWNhdGUgYmFjayB0byBpdDsgUm9sbCBiYWNrIGNhbmNlbHMgdGhlIHByZXBhcmF0aW9uIGFuZCBzdGFydHMgdGhlIG1hY2hpbmUgYWdhaW4uJykKICAgIH0KICAgIGlmICgkbnVsbCAtbmUgJFN0ZXAgLWFuZCBAKCdjYW5jZWwnLCAnc3RhcnQnKSAtY29udGFpbnMgW3N0cmluZ10kU3RlcC5uYW1lKSB7CiAgICAgICAgcmV0dXJuIChHZXQtUnBTYWZlICdyZXBsaWNhX2ZhaWxvdmVyX3BsYW5uZWQuY2FuY2VsJyAnVGhlIGZhaWxvdmVyIGlzIGJlaW5nIGNhbmNlbGxlZCBhbmQgbm90aGluZyBoYXMgYmVlbiBzd2l0Y2hlZCBvdmVyLiBSZXN1bWUgY2FycmllcyBvbiBjYW5jZWxsaW5nLicpCiAgICB9CiAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfZmFpbG92ZXJfcGxhbm5lZC5xdWllc2NlJyAnVGhlIGd1ZXN0IGlzIGJlaW5nIGFza2VkIHRvIHNodXQgZG93bi4gTm90aGluZyBoYXMgYmVlbiBzZW50IG9yIHN3aXRjaGVkIG92ZXIuIFJlc3VtZSBhc2tzIGFnYWluOyBSb2xsIGJhY2sgc3RhcnRzIHRoZSBtYWNoaW5lIGFnYWluIGlmIGl0IGhhZCBiZWVuIHJ1bm5pbmcuJykKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCByZXBsaWNhX3JldmVyc2U6IHRoZSByZXBsaWNhJ3MgaGFsZiBvZiBhIHBsYW5uZWQgZmFpbG92ZXIsIG9yIG9ubHkgdGhlIHJldmVyc2FsIG9mIGEgcmVwbGljYXRpb24gdGhhdCBoYXMgZmFpbGVkIG92ZXIgYWxyZWFkeS4KIyBTdGVwcyBmYWlsX292ZXIgKHRoZSByZXBsaWNhIGJlY29tZXMgdGhlIHZpcnR1YWwgbWFjaGluZTsgc2tpcHBlZCB3aGVuIHN3aXRjaE92ZXIgaXMgZmFsc2UpLCByZXZlcnNlICh0aGUgb2xkIHByaW1hcnkgYmVjb21lcyB0aGUKIyByZXBsaWNhKSwgc3RhcnQgKHRoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgc3RhcnRlZCB3aGVuIGFza2VkKS4gQmVmb3JlIGZhaWxfb3ZlciwgUm9sbCBiYWNrIGNhbmNlbHM7IGFmdGVyIHJldmVyc2UsIG5vdGhpbmcgY2FuIGJlIHVuZG9uZSBoZXJlLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gVGVzdC1TdGVwLXJlcGxpY2FfcmV2ZXJzZS1mYWlsX292ZXIoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmIChAKCdmYWlsZWRfb3Zlcl93YWl0aW5nX2NvbXBsZXRpb24nLCAnZmFpbGVkX292ZXInKSAtY29udGFpbnMgJHNuYXAuc3RhdGUpIHsgcmV0dXJuICdkb25lJyB9CiAgICBpZiAoJHNuYXAubW9kZSAtZXEgJ3ByaW1hcnknKSB7IHJldHVybiAnZG9uZScgfQogICAgaWYgKCRzbmFwLnN0YXRlIC1lcSAnZXJyb3InKSB7IHJldHVybiAnZmFpbGVkJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9yZXZlcnNlLWZhaWxfb3ZlcigkRSwgJFN0ZXAsICRYKSB7CiAgICBpZiAoKEdldC1ScFBhcmFtICRFICdzd2l0Y2hPdmVyJykgLW5lICR0cnVlKSB7IHJldHVybiBAeyBza2lwID0gJHRydWUgfSB9CiAgICAkc25hcCA9IEdldC1ScFNuYXBzaG90IChHZXQtUnBWbUlkICRFKQogICAgQXNzZXJ0LVJwQWxsb3dlZCAnZmFpbG92ZXJfc3dpdGNoJyAkc25hcAogICAgcmV0dXJuIEB7IHdvcmsgPSAkdHJ1ZSB9Cn0KIyBSdW5zIGluIGEgd29yayB0YXNrIG9mIHRoZSBydW5uZXIuIEl0IG5ldmVyIHN0YXJ0cyB0aGUgdmlydHVhbCBtYWNoaW5lIGFuZCBuZXZlciByZW1vdmVzIHRoZSByZXBsaWNhdGlvbi4KZnVuY3Rpb24gV29yay1yZXBsaWNhX3JldmVyc2UtZmFpbF9vdmVyKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgKEdldC1ScFZtSWQgJEUpCiAgICBpZiAoQCgnZmFpbGVkX292ZXJfd2FpdGluZ19jb21wbGV0aW9uJywgJ2ZhaWxlZF9vdmVyJykgLWNvbnRhaW5zICRzbmFwLnN0YXRlKSB7IHJldHVybiBAeyBmYWlsZWRPdmVyID0gJHRydWUgfSB9CiAgICBBc3NlcnQtUnBBbGxvd2VkICdmYWlsb3Zlcl9zd2l0Y2gnICRzbmFwCiAgICAjIEYxIGRlZmVuY2UgaW4gZGVwdGg6IGluIGEgcGxhbm5lZCBmYWlsb3ZlciB0aGUgcHJpbWFyeSBpcyBvZmYgYW5kIHByZXBhcmVkLCBzbyBpdCBzZW5kcyB0aGlzIHJlcGxpY2Egbm90aGluZyBtb3JlLiBBIHJlcGxpY2F0aW9uIHRoYXQgYXJyaXZlcwogICAgIyBBRlRFUiB0aGlzIHN0ZXAgYmVnYW4gKHN0YXJ0aW5nQXQpIHRoZXJlZm9yZSBtZWFucyB0aGUgcHJpbWFyeSBpcyBsaXZlIGFnYWluIC0tIGl0cyBwcmVwYXJhdGlvbiB3YXMgY2FuY2VsbGVkIG91dHNpZGUgRWFzeVJNTSAtLSBhbmQgZmFpbGluZwogICAgIyBvdmVyIG5vdyB3b3VsZCByYWlzZSBhbiBvdXQtb2YtZGF0ZSBjb3B5IGFuZCBzcGxpdCB0aGUgYnJhaW4uIFRoZSBzZXJ2ZXIncyBmcmVzaCBleGVjdXRpb24tdGltZSByZWFkIG9mIHRoZSBwcmltYXJ5IGlzIHRoZSBtYWluIGd1YXJkOyB0aGlzCiAgICAjIGlzIGEgbGFzdCwgbG9jYWwgY2hlY2sgb24gdGhlIHJlcGxpY2EgaXRzZWxmLiBCZXN0LWVmZm9ydDogaXQgY2F0Y2hlcyBhIGxpdmUgcHJpbWFyeSBvbmx5IGlmIGl0cyByZXBsaWNhdGlvbiBjeWNsZSBmaXJlcyBpbiB0aGlzIHdpbmRvdywgYW5kCiAgICAjIG9ubHkgd2hlbiB0aGUgdGltZSBjYW4gYmUgcmVhZDsgaXQgbmV2ZXIgcmVmdXNlcyBhIGdlbnVpbmUgcHJlcGFyZWQgZmFpbG92ZXIgKHRoZSBwcmltYXJ5IGlzIG9mZiwgc28gbm8gcmVwbGljYXRpb24gYXJyaXZlcyBhZnRlciB0aGUgc3RlcCkuCiAgICAkc3RhcnRlZEF0ID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRTdGVwICdzdGFydGluZ0F0JykKICAgIGlmICgkbnVsbCAtbmUgJHN0YXJ0ZWRBdCkgewogICAgICAgICRsYXN0ID0gR2V0LVJwTGFzdFJlcGxpY2F0aW9uICRzbmFwLnZtCiAgICAgICAgaWYgKCRudWxsIC1uZSAkbGFzdCAtYW5kICRsYXN0IC1ndCAkc3RhcnRlZEF0LkFkZFNlY29uZHMoNSkpIHsKICAgICAgICAgICAgU3RvcC1XaXRoICdyZXBsaWNhX3ByaW1hcnlfbGl2ZScgJ1RoZSBwcmltYXJ5IGlzIHN0aWxsIHJlcGxpY2F0aW5nIHRvIHRoaXMgaG9zdCAoYSByZXBsaWNhdGlvbiBhcnJpdmVkIGFmdGVyIHRoZSBmYWlsb3ZlciBiZWdhbiksIHNvIGl0IGlzIHN0aWxsIGxpdmUuIEZhaWxpbmcgb3ZlciBub3cgd291bGQgcmFpc2UgYW4gb3V0LW9mLWRhdGUgY29weS4gQ2FuY2VsIHRoZSBwcmVwYXJhdGlvbiBvbiB0aGUgcHJpbWFyeSAob3Igc2h1dCB0aGUgcHJpbWFyeSBkb3duKSBhbmQgdHJ5IGFnYWluLicKICAgICAgICB9CiAgICB9CiAgICBIeXBlci1WXFN0YXJ0LVZNRmFpbG92ZXIgLVZNICRzbmFwLnZtIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIEB7IGZhaWxlZE92ZXIgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gVW5kby1yZXBsaWNhX3VuZG9fZmFpbG92ZXIoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICAjIFRoZSB3b3JrIHRhc2sgdGhhdCBydW5zIFN0YXJ0LVZNRmFpbG92ZXIgaXMgc3RvcHBlZCBmaXJzdCwgYW5kIHRoZSBzdGF0ZSBpcyByZWFkIGFmdGVyIGl0IGhhcyBzZXR0bGVkOiBhIHJvbGxiYWNrIG5ldmVyIGxlYXZlcyBhIGxhdGUKICAgICMgZmFpbG92ZXIgdG8gZmluaXNoIGJlaGluZCBpdCAodGhhdCB3b3VsZCByYWlzZSBhIGNvcHkgaGVyZSB3aGlsZSB0aGUgcHJpbWFyeSBpcyBjYW5jZWxsZWQpLgogICAgU3RvcC1ScFdvcmsgJEUgJFN0ZXAKICAgICRzbmFwID0gR2V0LVJwU25hcHNob3QgJGlkCiAgICAjIEY0OiByZWZ1c2Ugb24gYW55IHN0YXRlIHRoYXQgaXMgc3RpbGwgY2hhbmdpbmcsIHJhdGhlciB0aGFuIHJlYWRpbmcgYSB0cmFuc2l0aW9uYWwgc3RhdGUgKGUuZy4gcmVjb3ZlcnlfaW5fcHJvZ3Jlc3MpIGFzICJub3RoaW5nIGhhcHBlbmVkIgogICAgIyBhbmQgZG9pbmcgYSBuby1vcCByb2xsYmFjayB3aGlsZSBIeXBlci1WIGdvZXMgb24gdG8gZmluaXNoIHRoZSBmYWlsb3ZlciBiZWhpbmQgaXQgKHNwbGl0IGJyYWluKS4gVGhlIHN0ZXAgc3RheXMgaW50ZXJydXB0ZWQgYW5kIGlzIHJldHJpZWQuCiAgICBBc3NlcnQtUnBTZXR0bGVkICRzbmFwCiAgICAjIEEgZmFpbG92ZXIgdGhhdCBoYXMgYmVlbiBjb21wbGV0ZWQgY2Fubm90IGJlIHRha2VuIGJhY2sgaGVyZTogdGhpcyBob3N0IGhvbGRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUsIGFuZCB0aGUgd2F5IG9uIGlzIHRvIHJldmVyc2UuCiAgICBpZiAoJHNuYXAubW9kZSAtZXEgJ3ByaW1hcnknIC1vciAkc25hcC5zdGF0ZSAtZXEgJ2ZhaWxlZF9vdmVyJykgewogICAgICAgIFN0b3AtV2l0aCAncmVwbGljYV9jYW5ub3RfdW5kbycgJ1RoZSBmYWlsb3ZlciBoYXMgYmVlbiBjb21wbGV0ZWQgb24gdGhpcyBob3N0LCBzbyBpdCBjYW5ub3QgYmUgdW5kb25lIGZyb20gaGVyZS4gUmVzdW1lIHRoZSBvcGVyYXRpb24gdG8gcmV2ZXJzZSB0aGUgcmVwbGljYXRpb24sIG9yIHJ1biBhIHBsYW5uZWQgZmFpbG92ZXIgYmFjayBmcm9tIHRoZSBvdGhlciBob3N0LicKICAgIH0KICAgICMgQSBoYWxmIGZhaWxvdmVyIHRoYXQgaXMgb25seSB3YWl0aW5nIGZvciBjb21wbGV0aW9uIGlzIGNhbmNlbGxlZCwgc28gdGhpcyBob3N0IGlzIGEgcmVwbGljYSBhZ2Fpbi4KICAgIGlmICgkc25hcC5tb2RlIC1lcSAncmVwbGljYScgLWFuZCAkc25hcC5zdGF0ZSAtZXEgJ2ZhaWxlZF9vdmVyX3dhaXRpbmdfY29tcGxldGlvbicpIHsgSHlwZXItVlxTdG9wLVZNRmFpbG92ZXIgLVZNICRzbmFwLnZtIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU3RvcDsgcmV0dXJuIH0KICAgICMgQW55IG90aGVyIHNldHRsZWQgcmVwbGljYSBzdGF0ZSAocmVwbGljYXRpbmcsIHN1c3BlbmRlZCwgLi4uKTogdGhlIGZhaWxvdmVyIGRpZCBub3QgdGFrZSBlZmZlY3QsIHNvIHRoZXJlIGlzIG5vdGhpbmcgdG8gdW5kby4KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9yZXZlcnNlLXJldmVyc2UoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncHJpbWFyeScpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtcmVwbGljYV9yZXZlcnNlLXJldmVyc2UoJEUsICRTdGVwLCAkWCkgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgIEFzc2VydC1ScEFsbG93ZWQgJ3JldmVyc2UnICRzbmFwCiAgICBIeXBlci1WXFNldC1WTVJlcGxpY2F0aW9uIC1WTSAkc25hcC52bSAtUmV2ZXJzZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CiMgQSByZXZlcnNlZCByZXBsaWNhdGlvbiBpcyBub3QgdW5kb25lIGJ5IHRoaXMgb3BlcmF0aW9uOiB0aGUgd2F5IGJhY2sgaXMgYSBwbGFubmVkIGZhaWxvdmVyIGZyb20gdGhlIG90aGVyIGhvc3QuCiMgV2hpbGUgdGhlIFZNJ3MgbW9kZSBpcyBzdGlsbCAicmVwbGljYSIgdGhlIHJldmVyc2FsIGRpZCBub3QgaGFwcGVuLCBzbyB0aGVyZSBpcyBub3RoaW5nIHRvIHVuZG8gYW5kIHRoZSByb2xsYmFjayBnb2VzIG9uIHRvIHRoZSBmYWlsb3ZlciAoQjE6CiMgYSByZWZ1c2FsIGhlcmUgd291bGQgc3RyYW5kIHRoZSBwcmltYXJ5IG9mZiBhbmQgcHJlcGFyZWQsIHdpdGggdGhlIHJlcGxpY2EgaG9zdCBmYWlsZWQgb3ZlciBhbmQgbm8gd2F5IGJhY2spLgpmdW5jdGlvbiBVbmRvLXJlcGxpY2FfdW5kb19yZXZlcnNlKCRFLCAkU3RlcCwgJElkcykgewogICAgJHNuYXAgPSBHZXQtUnBTbmFwc2hvdCAoR2V0LVJwVm1JZCAkRSkKICAgICMgRjQ6IGEgcmV2ZXJzYWwgaW4gcHJvZ3Jlc3MgKGEgc3RhdGUgc3RpbGwgY2hhbmdpbmcpIG11c3Qgbm90IGJlIHJlYWQgYXMgIm5vdCByZXZlcnNlZCB5ZXQiIGFuZCBza2lwcGVkOyBpdCBzdGF5cyBpbnRlcnJ1cHRlZCBhbmQgaXMgcmV0cmllZC4KICAgIEFzc2VydC1ScFNldHRsZWQgJHNuYXAKICAgIGlmICgkc25hcC5tb2RlIC1lcSAncmVwbGljYScpIHsgcmV0dXJuIH0KICAgIFN0b3AtV2l0aCAncmVwbGljYV9jYW5ub3RfdW5kbycgJ1RoZSByZXBsaWNhdGlvbiBoYXMgYmVlbiByZXZlcnNlZC4gSXQgY2Fubm90IGJlIHVuZG9uZSBmcm9tIGhlcmU6IHJ1biBhIHBsYW5uZWQgZmFpbG92ZXIgZnJvbSB0aGUgb3RoZXIgaG9zdCB0byBnbyBiYWNrLicKfQpmdW5jdGlvbiBUZXN0LVN0ZXAtcmVwbGljYV9yZXZlcnNlLXN0YXJ0KCRFLCAkU3RlcCwgJFgpIHsKICAgIGlmICgoR2V0LVJwVm1SdW4gKEdldC1ScFZtSWQgJEUpKSAtZXEgJ3J1bm5pbmcnKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXJlcGxpY2FfcmV2ZXJzZS1zdGFydCgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtUnBWbUlkICRFCiAgICBpZiAoKEdldC1ScFBhcmFtICRFICdzdGFydFZtJykgLW5lICR0cnVlIC1vciAoR2V0LVJwVm1SdW4gJGlkKSAtbmUgJ29mZicpIHsgcmV0dXJuIEB7IHNraXAgPSAkdHJ1ZSB9IH0KICAgIFN0YXJ0LVJwVm0gJGlkCiAgICByZXR1cm4gQHsgam9iSWQgPSAnJzsgZG9uZSA9ICRmYWxzZSB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtcmVwbGljYV9yZXZlcnNlKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAnZmFpbF9vdmVyJykgewogICAgICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9yZXZlcnNlLmZhaWxfb3ZlcicgJ1RoZSByZXBsaWNhIGlzIGJlaW5nIG1hZGUgdGhlIHZpcnR1YWwgbWFjaGluZS4gVGhlIHByaW1hcnkgaGFzIG5vdCBiZWVuIGNoYW5nZWQgYW5kIGlzIHN0aWxsIHByZXBhcmVkLiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIGNhbmNlbHMgdGhlIGZhaWxvdmVyLicpCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRTdGVwIC1hbmQgW3N0cmluZ10kU3RlcC5uYW1lIC1lcSAncmV2ZXJzZScpIHsKICAgICAgICByZXR1cm4gKEdldC1ScFNhZmUgJ3JlcGxpY2FfcmV2ZXJzZS5yZXZlcnNlJyAnVGhpcyBob3N0IGhvbGRzIHRoZSB2aXJ0dWFsIG1hY2hpbmUgbm93LiBSZXN1bWUgcmV2ZXJzZXMgdGhlIHJlcGxpY2F0aW9uOyBpdCBjYW5ub3QgYmUgcm9sbGVkIGJhY2suJykKICAgIH0KICAgIHJldHVybiAoR2V0LVJwU2FmZSAncmVwbGljYV9yZXZlcnNlLnN0YXJ0JyAnVGhlIGZhaWxvdmVyIGFuZCB0aGUgcmV2ZXJzYWwgYXJlIGRvbmUuIFJlc3VtZSBzdGFydHMgdGhlIHZpcnR1YWwgbWFjaGluZSBpZiBpdCBkaWQgbm90IHN0YXJ0LicpCn0K'))
$HvStepsSha = '04c8cfe9463a48bfda021c12ae6cf4615b4fbe3d8a182a3c705a9cafbc11b753'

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
