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
# The await step of a receive: 'done' when a VM with this ID is registered on this host and settled (Hyper-V is not working on it, and its
# configuration is in the folder the receive made); 'notdone' otherwise: not there yet, still arriving, or somewhere else. It only reads.
function Test-VmRegisteredHere([string]$fn_VmId, [string]$fn_Folder) {
    $fn_id = ConvertTo-PlainGuid $fn_VmId
    if ($fn_id -eq '') { return 'notdone' }
    $fn_found = @(Hyper-V\Get-VM -Id ([guid]$fn_id) -ErrorAction SilentlyContinue)
    if ($fn_found.Count -ne 1) { return 'notdone' }
    $fn_vm = $fn_found[0]
    if (Test-VmBusy $fn_vm) { return 'notdone' }
    $fn_root = Get-Text $fn_vm 'ConfigurationLocation'
    if ($fn_root -eq '') { $fn_root = Get-Text $fn_vm 'Path' }
    if (-not (Test-PathInside $fn_root $fn_Folder)) { return 'notdone' }
    return 'done'
}
# True when this host has the VM, registered or planned (a VM Hyper-V is still bringing in is planned first): a receive is then never
# released (vm_arrived).
function Test-VmHereOrPlanned([string]$fn_VmId) {
    $fn_id = ConvertTo-PlainGuid $fn_VmId
    if ($fn_id -eq '') { return $false }
    if (@(Hyper-V\Get-VM -Id ([guid]$fn_id) -ErrorAction SilentlyContinue).Count -gt 0) { return $true }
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
# A step uses it in its Find-Step function; the runner then watches the job by that ID and never starts a second one.
function Find-MigrationJob([string]$fn_VmId, $fn_After) {
    $fn_since = ConvertTo-UtcTime $fn_After
    $fn_want = ConvertTo-PlainGuid $fn_VmId
    if ($null -eq $fn_since -or $fn_want -eq '') { return $null }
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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojIEEgQklUUyBqb2IgYnkgaXRzIElELCBhY3Jvc3MgZXZlcnkgdXNlciBhbmQgc2Vzc2lvbiAodGhlIHJ1bm5lciBpcyBTWVNURU0sIGFuZCBhIHJlc3VtZSBtYXkgY29tZSBmcm9tIGFub3RoZXIgc2Vzc2lvbikuIEdldC1CaXRzVHJhbnNmZXIgY2Fubm90IHRha2UgLUpvYklkCiMgd2l0aCAtQWxsVXNlcnMgb24gV2luZG93cyBQb3dlclNoZWxsIDUuMSAodGhlIHBhcmFtZXRlciBzZXQgY2Fubm90IGJlIHJlc29sdmVkKSwgc28gdGhlIGxpc3QgaXMgZmlsdGVyZWQ7IG5vdCBmb3VuZCBpcyAkbnVsbCwgbmV2ZXIgYW4gZXJyb3IuCmZ1bmN0aW9uIEdldC1CaXRzSm9iQnlJZCgkZm5fSWQpIHsKICAgICRmbl93YW50ID0gKFtzdHJpbmddJGZuX0lkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9oaXQgPSBAKEdldC1CaXRzVHJhbnNmZXIgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSm9iSWQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5faGl0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX2hpdFswXQp9CmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkZm5fb2ssICRmbl9kYXRhLCAkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgICRmbl9yID0gW29yZGVyZWRdQHsgb2sgPSAkZm5fb2s7IHZlcnNpb24gPSAkdmVyc2lvbjsgZGF0YSA9ICRmbl9kYXRhOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgtbm90ICRmbl9vaykgeyAkZm5fci5lcnJvciA9IFtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fY29kZTsgbWVzc2FnZSA9ICRmbl9tZXNzYWdlIH0gfQogICAgW0NvbnNvbGVdOjpPdXQuV3JpdGVMaW5lKCdFQVNZUk1NLVdJTk1PRC1SRVNVTFQtVjEgJyArIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3IgLUNvbXByZXNzIC1EZXB0aCA4KSkKfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICBXcml0ZS1SZXN1bHQgJGZhbHNlICRudWxsICRmbl9jb2RlICRmbl9tZXNzYWdlCiAgICBleGl0IDAKfQpmdW5jdGlvbiBUZXN0LVBhcmFtKCRmbl9uYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAkcC5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkKfQpmdW5jdGlvbiBHZXQtVGV4dCgkZm5fbywgJGZuX25hbWUpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX28gJGZuX25hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl92Cn0KZnVuY3Rpb24gR2V0LVV0Y1RleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl92KS5Ub1VuaXZlcnNhbFRpbWUoKS5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzc1onKQp9CiMgQW4gZW51bSdzIG5hbWUgYXMgc25ha2VfY2FzZSB0ZXh0ICgiUnVubmluZ0NyaXRpY2FsIiBpcyAicnVubmluZ19jcml0aWNhbCIpLiBTdGF0ZXMsIGhlYWx0aCBhbmQgc3RhdHVzZXMgYXJlIHJlYWQgYXMgZW51bXMgYW5kCiMgbmV2ZXIgYXMgdGhlIHdvcmRzIGEgY21kbGV0IHByaW50cywgd2hpY2ggYSBsYW5ndWFnZSBwYWNrIHRyYW5zbGF0ZXMgKEFEUi0wMDk5IHNlY3Rpb24gNS4xKS4KZnVuY3Rpb24gQ29udmVydFRvLUVudW1UZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtyZWdleF06OlJlcGxhY2UoJGZuX3YuVG9TdHJpbmcoKSwgJyg/PD1bYS16MC05XSkoPz1bQS1aXSknLCAnXycpKS5Ub0xvd2VySW52YXJpYW50KCkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tR3VpZFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KIyBBIE1BQyBhcyBhYTpiYjpjYzpkZDplZTpmZiwgb3IgJycgZm9yIGFuIHVuYXNzaWduZWQgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTWFjVGV4dCgkZm5fdikgewogICAgJGZuX3MgPSAoW3N0cmluZ10kZm5fdikuUmVwbGFjZSgnLScsICcnKS5SZXBsYWNlKCc6JywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9zLkxlbmd0aCAtbmUgMTIgLW9yICRmbl9zIC1lcSAnMDAwMDAwMDAwMDAwJykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICgkZm5fcyAtcmVwbGFjZSAnKC4uKSg/ISQpJywgJyQxOicpCn0KIyBDb21wYWN0IEpTT04gb2YgYSB2YWx1ZSBhcyB0ZXh0LCBhdCBtb3N0IDMsOTAwIGNoYXJhY3RlcnMsIGZvciBhIHJlc3VsdCdzIG9sZCBhbmQgbmV3IHZhbHVlcyAodGhlIGF1ZGl0IGNvcGllcyBvbmx5IHRleHQpLgpmdW5jdGlvbiBDb252ZXJ0VG8tQXVkaXRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fdCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdiAtQ29tcHJlc3MgLURlcHRoIDYKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDM5MDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzg5NykgKyAnLi4uJyB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyBBIENJTSBtZXRob2QncyByZXR1cm4gY29kZTogMCBpcyBkb25lLCA0MDk2IHN0YXJ0ZWQgYSBqb2IuIFRoZSBvdGhlcnMgYXJlIEh5cGVyLVYncyBvd24sIG1hcHBlZCBieSBudW1iZXIsIG5ldmVyIGJ5IHRleHQuCmZ1bmN0aW9uIFN0b3AtRm9yQ2ltQ29kZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMzI3NjggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZXBvcnRlZCB0aGF0IHRoZSBvcGVyYXRpb24gZmFpbGVkLicgfQogICAgICAgIDMyNzY5IHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgICAgICAzMjc3MCB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgSHlwZXItViB2ZXJzaW9uIGRvZXMgbm90IHN1cHBvcnQgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3MyB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlZnVzZWQgYSBwYXJhbWV0ZXIgb2YgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NCB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ1RoZSBvYmplY3QgaXMgaW4gdXNlIGJ5IGFub3RoZXIgSHlwZXItViBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzUgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQogICAgICAgIDMyNzc4IHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfbWVtb3J5JyAnVGhlIGhvc3QgZG9lcyBub3QgaGF2ZSBlbm91Z2ggbWVtb3J5IGZvciB0aGlzLicgfQogICAgICAgIDMyNzc5IHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdIeXBlci1WIGNvdWxkIG5vdCBmaW5kIHRoZSBmaWxlLicgfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdIeXBlci1WIHJldHVybmVkIGNvZGUgJyArIFtzdHJpbmddJGZuX0NvZGUgKyAnLicpCn0KIyBBIGNhdWdodCBlcnJvciwgbWFwcGVkIGJ5IHRoZSBleGNlcHRpb24ncyB0eXBlLCBpdHMgZXJyb3IgY2F0ZWdvcnkgKGFuIGVudW0pIGFuZCwgd2hlcmUgaXQgY2FycmllcyBvbmUsIEh5cGVyLVYncyBudW1lcmljCiMgY29kZS4gVGhlIG1lc3NhZ2UgaXMgY29waWVkIGFzIGRpc3BsYXkgdGV4dCBvbmx5IGFuZCBpcyBuZXZlciByZWFkIHRvIGRlY2lkZSBhbnl0aGluZy4KZnVuY3Rpb24gU3RvcC1Gb3JIeXBlclZFcnJvcigkZm5fZXJyKSB7CiAgICAkZm5fZXggPSAkZm5fZXJyLkV4Y2VwdGlvbgogICAgJGZuX3QgPSAkZm5fZXguR2V0VHlwZSgpLk5hbWUKICAgICRmbl9jYXQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyLkNhdGVnb3J5SW5mbykgeyAkZm5fY2F0ID0gJGZuX2Vyci5DYXRlZ29yeUluZm8uQ2F0ZWdvcnkuVG9TdHJpbmcoKSB9CiAgICBpZiAoJGZuX3QgLWVxICdVbmF1dGhvcml6ZWRBY2Nlc3NFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnUGVybWlzc2lvbkRlbmllZCcpIHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgIGlmICgkZm5fdCAtZXEgJ0ZpbGVOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl90IC1lcSAnRGlyZWN0b3J5Tm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnT2JqZWN0Tm90Rm91bmQnKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgaWYgKCRmbl9jYXQgLWVxICdSZXNvdXJjZUV4aXN0cycpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBbiBvYmplY3Qgd2l0aCB0aGF0IG5hbWUgYWxyZWFkeSBleGlzdHMuJyB9CiAgICAkZm5fY29kZSA9IEdldC1Qcm9wICRmbl9leCAnRXJyb3JDb2RlJwogICAgaWYgKCRudWxsIC1uZSAkZm5fY29kZSkgewogICAgICAgICRmbl9uID0gMAogICAgICAgIGlmIChbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fY29kZSwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ2UgMzI3NjggLWFuZCAkZm5fbiAtbGUgMzI3NzkpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9uIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjdGlvbiBmYWlsZWQ6ICcgKyAkZm5fdCArICc6ICcgKyAkZm5fZXguTWVzc2FnZSkKfQoKIyBUaGUgZmlyc3QgbGluZSBvZiBldmVyeSBIeXBlci1WIHNjcmlwdCBleGNlcHQgc3RhdHVzIGFuZCB0b29sc19pbnN0YWxsOiByZWZ1c2VzLCBpbiB0aGlzIG9yZGVyLCBhbiBPUyBvbGRlciB0aGFuIFNlcnZlciAyMDE2LAojIG1pc3NpbmcgUG93ZXJTaGVsbCB0b29scyBhbmQgYSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIHRoYXQgZG9lcyBub3QgcnVuLgpmdW5jdGlvbiBJbXBvcnQtSHlwZXJWIHsKICAgICRmbl9idWlsZCA9IFtpbnRdKEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbSkuQnVpbGROdW1iZXIKICAgIGlmICgkZm5fYnVpbGQgLWx0IDE0MzkzKSB7IFN0b3AtV2l0aCAnb3NfdW5zdXBwb3J0ZWQnICdIeXBlci1WIG1hbmFnZW1lbnQgbmVlZHMgV2luZG93cyBTZXJ2ZXIgMjAxNiBvciBsYXRlci4nIH0KICAgIGlmICgtbm90IChHZXQtTW9kdWxlIC1MaXN0QXZhaWxhYmxlIC1OYW1lIEh5cGVyLVYpKSB7CiAgICAgICAgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ1RoZSBIeXBlci1WIFBvd2VyU2hlbGwgdG9vbHMgYXJlIG5vdCBpbnN0YWxsZWQgb24gdGhpcyBjb21wdXRlci4nCiAgICB9CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgdm1tcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IFN0b3AtV2l0aCAnaHlwZXJ2X25vdF9ydW5uaW5nJyAnVGhlIEh5cGVyLVYgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSBpcyBub3QgcnVubmluZy4nIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgSHlwZXItViAtRXJyb3JBY3Rpb24gU3RvcAp9CgojIE9iamVjdHMgYXJlIGZvdW5kIGJ5IHRoZWlyIElELCBuZXZlciBieSBhIG5hbWUgYSBjbWRsZXQgY291bGQgcmVhZCBhcyBhIHdpbGRjYXJkOiB0aGUgSUQgaXMgcGFyc2VkIGFzIGEgR1VJRCwgdGhlIGNtZGxldCBnZXRzCiMgLUlkLCBhbmQgZXhhY3RseSBvbmUgb2JqZWN0IG11c3QgY29tZSBiYWNrLiBBIG5hbWUgaXMgb25seSBldmVyIGNvbXBhcmVkIHdpdGggLWNlcS4KZnVuY3Rpb24gQ29udmVydFRvLVRhcmdldEd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9nCn0KZnVuY3Rpb24gR2V0LVRhcmdldFZtKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTSAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJGZuX3ZtID0gJGZuX2ZvdW5kWzBdCiAgICBpZiAoJGZuX05hbWUgLW5lICcnIC1hbmQgLW5vdCAoW3N0cmluZ10kZm5fdm0uTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgU3RvcC1XaXRoICd2bV9yZW5hbWVkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBoYXMgYmVlbiByZW5hbWVkLiBSZWFkIHRoZSBsaXN0IGFnYWluLicKICAgIH0KICAgIHJldHVybiAkZm5fdm0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0U3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgc3dpdGNoIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldENoZWNrcG9pbnQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KIyBBbiBhZGFwdGVyIG9yIGFuIGludGVncmF0aW9uIHNlcnZpY2Ugb2Ygb25lIFZNOiBtYXRjaGVkIHdpdGggLWVxIG9uIGl0cyBJRCwgb3Igb24gdGhlIEdVSUQgYXQgdGhlIGVuZCBvZiBpdHMgSUQuCmZ1bmN0aW9uIEdldC1UYXJnZXRBZGFwdGVyKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0SW50ZWdyYXRpb24oJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KCiMgV2hhdCB0aGUgc2VydmVyIGFsc28gY2hlY2tzIG9uIGl0cyBsYXN0IHJlYWQgb2YgdGhlIGhvc3Q6IGEgY2hhbmdlIHRvIGEgY2x1c3RlcmVkIG9yIHNoaWVsZGVkIFZNIGlzIHJlZnVzZWQgaGVyZSB0b28uCiMgVGhlIGNoZWNrcG9pbnQgdGhlIG1hY2hpbmUgaXMgYXQgbm93ICgiTm93IjogdGhlIHBhcmVudCBvZiBpdHMgcmVhbGl6ZWQgc2V0dGluZ3MpLCBhcyBhIEdVSUQgdGV4dCwgb3IgJycgZm9yIG5vbmUuIE5ldmVyIHJlYWQgaXQgZnJvbQojIEdldC1WTSdzIFBhcmVudENoZWNrcG9pbnRJZDogdGhhdCBjYW4gc3RheSBhdCB0aGUgb2xkIHZhbHVlIGZvciBhIGxvbmcgdGltZSBhZnRlciBhIGNoZWNrcG9pbnQgd2FzIGFwcGxpZWQgKHNlZW4gMTUgc2Vjb25kcyBhbmQgbW9yZSwKIyB1bnRpbCBzb21ldGhpbmcgbGlzdHMgdGhlIGNoZWNrcG9pbnRzKSwgd2hlcmUgdGhlIHNldHRpbmdzIG9iamVjdCBzaG93cyB0aGUgbmV3IG9uZSBhdCBvbmNlLgpmdW5jdGlvbiBHZXQtVm1Ob3dDaGVja3BvaW50KCRmbl9WbSkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX2ZvdW5kID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5Db25maWd1cmF0aW9uSUQgLWVxICRmbl9pZCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSAtb3IgJG51bGwgLWVxICRmbl9mb3VuZFswXS5QYXJlbnQpIHsgcmV0dXJuICcnIH0KICAgICRmbl9wYXJlbnRSZWYgPSAkZm5fZm91bmRbMF0uUGFyZW50CiAgICAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZgogICAgaWYgKCRmbl9wYXJlbnRSZWYgLWlzIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5DaW1JbnN0YW5jZV0pIHsgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYuSW5zdGFuY2VJRCB9CiAgICAkZm5faWRNYXRjaCA9IFtyZWdleF06Ok1hdGNoKCRmbl9wYXJlbnRUZXh0LCAnTWljcm9zb2Z0OihbMC05QS1GYS1mXXs4fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXsxMn0pJykKICAgIGlmICgtbm90ICRmbl9pZE1hdGNoLlN1Y2Nlc3MpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9pZE1hdGNoLkdyb3Vwc1sxXS5WYWx1ZSkKfQpmdW5jdGlvbiBUZXN0LVZtU2hpZWxkZWQoJGZuX1ZtKSB7CiAgICB0cnkgeyByZXR1cm4gKChIeXBlci1WXEdldC1WTVNlY3VyaXR5IC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFN0b3ApLlNoaWVsZGVkIC1lcSAkdHJ1ZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbUNoYW5nZWFibGUoJGZuX1ZtKSB7CiAgICBpZiAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGNsdXN0ZXJlZC4gTWFuYWdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4nIH0KICAgIGlmIChUZXN0LVZtU2hpZWxkZWQgJGZuX1ZtKSB7IFN0b3AtV2l0aCAnc2hpZWxkZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBzaGllbGRlZDsgRWFzeVJNTSBkb2VzIG5vdCBjaGFuZ2UgaXQuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nW11dJGZuX0FsbG93ZWQpIHsKICAgIGlmICgkZm5fQWxsb3dlZCAtbm90Y29udGFpbnMgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpKSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtT2ZmKCRmbl9WbSkgewogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1R1cm4gdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgZmlyc3Q7IEh5cGVyLVYgZG9lcyBub3QgYWxsb3cgdGhpcyBjaGFuZ2Ugd2hpbGUgaXQgcnVucy4nIH0KfQojIFZNTVMgbWF5IGJlIG1lcmdpbmcsIGV4cG9ydGluZyBvciBzbmFwc2hvdHRpbmc6IGl0cyBzZWNvbmRhcnkgb3BlcmF0aW9uYWwgc3RhdHVzIChhbiBlbnVtKSBzYXlzIHNvLCBFYXN5Uk1NJ3Mgb3duIHJ1biB0YWJsZSBkb2VzIG5vdC4KZnVuY3Rpb24gVGVzdC1WbUJ1c3koJGZuX1ZtKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9WbS5TZWNvbmRhcnlPcGVyYXRpb25hbFN0YXR1cykpIHsKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ05vbmUnIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ09rJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFzc2VydC1WbU5vdEJ1c3koJGZuX1ZtKSB7CiAgICBpZiAoVGVzdC1WbUJ1c3kgJGZuX1ZtKSB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ0h5cGVyLVYgaXMgc3RpbGwgd29ya2luZyBvbiB0aGlzIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQp9CiMgQSBWTSB0aGF0IGNyZWF0aW9uIGxlZnQgaGFsZi1tYWRlIGNhcnJpZXMgdGhlIG1hcmtlciBpbiBpdHMgbm90ZXMgdW50aWwgdGhlIGxhc3Qgc3RlcC4KZnVuY3Rpb24gVGVzdC1WbUluY29tcGxldGUoJGZuX1ZtKSB7CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX1ZtLk5vdGVzKS5TdGFydHNXaXRoKCdFYXN5Uk1NOmNyZWF0aW5nOicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkKfQojIFdhaXRzIGF0IG1vc3QgdGhpcyBtYW55IHNlY29uZHMgKDYwIGF0IG1vc3QpIGZvciBhIHN0YXRlOyByZXR1cm5zIHRoZSBWTSBhcyBpdCBpcyB0aGVuLgpmdW5jdGlvbiBXYWl0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nXSRmbl9XYW50LCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICBpZiAoJGZuX1NlY29uZHMgLWd0IDYwKSB7ICRmbl9TZWNvbmRzID0gNjAgfQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fY3VyID0gJGZuX1ZtCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fY3VyID0gSHlwZXItVlxHZXQtVk0gLUlkICRmbl9WbS5JZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9jdXIuU3RhdGUpIC1lcSAkZm5fV2FudCAtb3IgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmbl9jdXIgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KCiMgQSBDSU0gbWV0aG9kIHRoYXQgc3RhcnRzIGEgVk1NUyBqb2I6IHRoZSByZXR1cm4gdmFsdWUgMCBpcyBkb25lIGFuZCA0MDk2IGlzIGEgam9iIHRoYXQgVGFza3MgZm9sbG93cy4gVGhlIHJlc3VsdCBpcwojIHtkb25lLCBqb2JJZH07IGFueSBvdGhlciB2YWx1ZSBpcyBhIHJlZnVzYWwuCmZ1bmN0aW9uIEdldC1Kb2JSZXN1bHQoJGZuX1Jlc3VsdCkgewogICAgJGZuX3J2ID0gW2ludF0kZm5fUmVzdWx0LlJldHVyblZhbHVlCiAgICBpZiAoJGZuX3J2IC1lcSAwKSB7IHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGpvYklkID0gJycgfSB9CiAgICBpZiAoJGZuX3J2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fcnYgfQogICAgJGZuX2lkID0gJycKICAgICRmbl9qb2IgPSBHZXQtUHJvcCAkZm5fUmVzdWx0ICdKb2InCiAgICBpZiAoJG51bGwgLW5lICRmbl9qb2IpIHsgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fam9iICdJbnN0YW5jZUlEJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkZmFsc2U7IGpvYklkID0gJGZuX2lkIH0KfQpmdW5jdGlvbiBTdGFydC1WbW1zSm9iKCRmbl9UYXJnZXQsIFtzdHJpbmddJGZuX01ldGhvZCwgJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3IgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkZm5fVGFyZ2V0IC1NZXRob2ROYW1lICRmbl9NZXRob2QgLUFyZ3VtZW50cyAkZm5fQXJndW1lbnRzIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gKEdldC1Kb2JSZXN1bHQgJGZuX3IpCn0KCiMgUGF0aHM6IGEgZml4ZWQgdm9sdW1lLCBub25lIG9mIHRoZSBzeXN0ZW0gZm9sZGVycywgbm8gOC4zIHNob3J0IG5hbWUgYW5kIG5vIHJlcGFyc2UgcG9pbnQsIHNvIHRoZSBwYXRoIG1lYW5zIHdoYXQgaXQgc2F5cy4KIyBQb3dlclNoZWxsIDUuMSBoYXMgbm8gZmluYWwtcGF0aCBjYWxsIHdpdGhvdXQgQWRkLVR5cGUsIHNvIGEgc2hvcnQgbmFtZSBvciBhIGxpbmsgaXMgcmVmdXNlZCwgbm90IHJlc29sdmVkLiBUaGUgdHdvIGRlZmF1bHQKIyBmb2xkZXJzIG9mIEh5cGVyLVYgdW5kZXIgUHJvZ3JhbURhdGEgYXJlIGFsbG93ZWQuCmZ1bmN0aW9uIEdldC1QYXRoUmVhc29uKFtzdHJpbmddJGZuX1BhdGgsIFtib29sXSRmbl9BbGxvd1N0YWdpbmcgPSAkZmFsc2UpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWx0IDMgLW9yICRmbl9QYXRoIC1ub3RtYXRjaCAnXltBLVphLXpdOlxcJykgeyByZXR1cm4gJ1RoZSBwYXRoIG11c3Qgc3RhcnQgd2l0aCBhIGRyaXZlIGxldHRlciwgYXMgQzpcLicgfQogICAgaWYgKCRmbl9QYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJGZuX1BhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAnVGhlIHBhdGggaXMgbm90IHZhbGlkLicgfQogICAgJGZuX2RpID0gJG51bGwKICAgIHRyeSB7ICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDEpKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgZHJpdmUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKCRmbl9kaS5Ecml2ZVR5cGUuVG9TdHJpbmcoKSAtbmUgJ0ZpeGVkJykgeyByZXR1cm4gJ09ubHkgYSBmaXhlZCBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIHVzZWQuJyB9CiAgICAkZm5fc2VnbWVudHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3NlZ21lbnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICAjIEEgZm9sZGVyIHRoYXQgaG9sZHMgYSB3cml0ZSBpbiBwcm9ncmVzcyBpcyBuZXZlciBhIHBsYWNlIHRvIHJlYWQgZnJvbSBvciBidWlsZCBvbiAoQURSLTAwOTkgc2VjdGlvbiAxYi41KS4KICAgICAgICBpZiAoLW5vdCAkZm5fQWxsb3dTdGFnaW5nIC1hbmQgJGZuX3NlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgJGZuX2RhdGEgPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdDb21tb25BcHBsaWNhdGlvbkRhdGEnKQogICAgJGZuX293biA9IEAoKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcSHlwZXItVicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xWaXJ0dWFsIEhhcmQgRGlza3MnKSkKICAgICRmbl9pbk93biA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX28gaW4gJGZuX293bikgeyBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9vLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fbyArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpIHsgJGZuX2luT3duID0gJHRydWUgfSB9CiAgICBpZiAoLW5vdCAkZm5faW5Pd24pIHsKICAgICAgICAkZm5fYmxvY2tlZCA9IEAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnV2luZG93cycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzWDg2JyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdCcpKQogICAgICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBiZWxvbmdzIHRvIFdpbmRvd3Mgb3IgdG8gYSBwcm9ncmFtIGFuZCBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gQXNzZXJ0LUhvc3RQYXRoKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aAogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0KfQoKIyBGcmVlIHNwYWNlIGFmdGVyIGEgd3JpdGUgbXVzdCBzdGF5IGF0IG9yIGFib3ZlIHRoZSBsYXJnZXIgb2YgMTAgcGVyY2VudCBvZiB0aGUgdm9sdW1lIGFuZCAyMCBHaUI6IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IFZNIG9uIGEKIyBmdWxsIHZvbHVtZS4gJGZuX0J5dGVzIGlzIHdoYXQgdGhlIGNoYW5nZSB3aWxsIHdyaXRlLgojIFRoZSBzaXplIGFuZCBmcmVlIHNwYWNlIG9mIHRoZSB2b2x1bWUgb2YgYSBwYXRoIChhIHNlYW06IHRoZSBoYXJuZXNzIHJlcGxhY2VzIGl0IHdpdGggYSBmaXhlZCB2b2x1bWUgc28gdGhlIHJlc2VydmUgaXMgYWx3YXlzIGNoZWNrZWQpLgpmdW5jdGlvbiBHZXQtVm9sdW1lU3BhY2UoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHRvdGFsID0gW2xvbmddJGZuX2RpLlRvdGFsU2l6ZTsgZnJlZSA9IFtsb25nXSRmbl9kaS5BdmFpbGFibGVGcmVlU3BhY2UgfQp9CiMgV2hhdCB0aGUgb3RoZXIgb3BlbiBvcGVyYXRpb25zIGhhdmUgcmVzZXJ2ZWQgb24gdGhlIHZvbHVtZSBvZiBhIHBhdGg6IHRoZSBzZXJ2ZXIgc2VuZHMgX3Jlc2VydmVkIGFzIHsiPGxvd2VyLWNhc2UgZHJpdmUgbGV0dGVyPiI6IGJ5dGVzfQojIChjb250cmFjdCBzZWN0aW9uIDQpOyB0aGUgYm9keSBwYXNzZXMgaXQgaW4gYXMgJGZuX1Jlc2VydmVkIChHZXQtUHJvcCAkcCAnX3Jlc2VydmVkJyksIGJlY2F1c2UgYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwIGl0c2VsZiAodGhlIEFTVCBjaGVjawojIGZvbGxvd3MgYSB2YWx1ZSBtYWRlIGZyb20gJHAgYnkgdmFyaWFibGUgbmFtZSB0aHJvdWdoIHRoZSB3aG9sZSBzY3JpcHQpLiBBICRudWxsLCBhIG1pc3Npbmcga2V5IG9yIGEgdmFsdWUgdGhhdCBpcyBubyBudW1iZXIgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LVJlc2VydmVkQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1Jlc2VydmVkKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpIC1vciAkbnVsbCAtZXEgJGZuX1Jlc2VydmVkKSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl92ID0gR2V0LVByb3AgJGZuX1Jlc2VydmVkICRmbl9QYXRoLlN1YnN0cmluZygwLCAxKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX24gPSBbbG9uZ10wCiAgICBpZiAoLW5vdCBbbG9uZ106OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KSwgW3JlZl0kZm5fbikgLW9yICRmbl9uIC1sdCAwKSB7IHJldHVybiBbbG9uZ10wIH0KICAgIHJldHVybiAkZm5fbgp9CmZ1bmN0aW9uIEdldC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl92b2wgPSBHZXQtVm9sdW1lU3BhY2UgJGZuX1BhdGgKICAgICRmbl9yZXNlcnZlID0gW2xvbmddW21hdGhdOjpNYXgoW2RvdWJsZV0oJGZuX3ZvbC50b3RhbCAvIDEwKSwgW2RvdWJsZV0oMjBHQikpCiAgICAkZm5fb3RoZXIgPSBHZXQtUmVzZXJ2ZWRCeXRlcyAkZm5fUGF0aCAkZm5fUmVzZXJ2ZWQKICAgICRmbl9hZnRlciA9IFtsb25nXSRmbl92b2wuZnJlZSAtICRmbl9vdGhlciAtICRmbl9CeXRlcwogICAgcmV0dXJuIFtvcmRlcmVkXUB7IG9rID0gKCRmbl9hZnRlciAtZ2UgJGZuX3Jlc2VydmUpOyBmcmVlQnl0ZXMgPSBbbG9uZ10kZm5fdm9sLmZyZWU7IHJlc2VydmVCeXRlcyA9ICRmbl9yZXNlcnZlOyByZXNlcnZlZEJ5dGVzID0gJGZuX290aGVyOyBhZnRlckJ5dGVzID0gJGZuX2FmdGVyIH0KfQpmdW5jdGlvbiBBc3NlcnQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fcyA9IEdldC1TcGFjZVJlc2VydmUgJGZuX1BhdGggJGZuX0J5dGVzICRmbl9SZXNlcnZlZAogICAgaWYgKC1ub3QgJGZuX3Mub2spIHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfc3BhY2UnICdUaGVyZSBpcyBub3QgZW5vdWdoIGZyZWUgc3BhY2Ugb24gdGhhdCBkaXNrOyBIeXBlci1WIHBhdXNlcyBldmVyeSB2aXJ0dWFsIG1hY2hpbmUgb24gYSBmdWxsIGRpc2suJyB9Cn0KCiMgRXZlcnkgZmlsZSBhbnkgVk0gb3IgY2hlY2twb2ludCB1c2VzLCBmb3VuZCBvbmNlOiBlYWNoIGhhcmQgZGlzayBhbmQgdGhlIHBhcmVudHMgdXAgaXRzIGNoYWluLCBlYWNoIERWRCwgYW5kIHRoZSBwYXJlbnRzCiMgdGhhdCB1bmF0dGFjaGVkIGRpZmZlcmVuY2luZyBkaXNrcyBpbiB0aGUgdXN1YWwgZm9sZGVycyBuYW1lLiBFYWNoIGZpbGUgbGlzdHMgd2hvIHVzZXMgaXQgKHtraW5kLCBpZCwgbmFtZX06IHZtLCBjaGVja3BvaW50LAojIGR2ZCwgcGFyZW50IG9mIGFuIG93bmVyLCBjaGlsZCBkaXNrKS4gQSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlcnMgaXQgc2NhbnMsIHdob3NlIGNoaWxkIGlzIG5vdCBhdHRhY2hlZCBhbnl3aGVyZSwgaXMgbm90CiMgZm91bmQsIGFuZCB0aGUgZGlhbG9ncyBzYXkgc28uCmZ1bmN0aW9uIEFkZC1EaXNrVXNlKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fVXNlLkZpbGVzWyRmbl9rZXldID0gQCgpIH0KICAgICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gKz0gW3BzY3VzdG9tb2JqZWN0XUB7IGtpbmQgPSAkZm5fS2luZDsgaWQgPSAkZm5fT3duZXJJZDsgbmFtZSA9ICRmbl9Pd25lck5hbWUgfQp9CmZ1bmN0aW9uIEdldC1WaGRJbmZvKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fVXNlLlZoZC5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gJGZuX1VzZS5WaGRbJGZuX2tleV0gfQogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBIeXBlci1WXEdldC1WSEQgLVBhdGggJGZuX1BhdGggLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX1VzZS5WaGRbJGZuX2tleV0gPSAkZm5faW5mbwogICAgcmV0dXJuICRmbl9pbmZvCn0KZnVuY3Rpb24gQWRkLURpc2tDaGFpbigkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgICRmbl9jdXIgPSAkZm5fUGF0aAogICAgJGZuX2tpbmQgPSAkZm5fS2luZAogICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCA2NCAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX2N1cik7ICRmbl9pKyspIHsKICAgICAgICBBZGQtRGlza1VzZSAkZm5fVXNlICRmbl9jdXIgJGZuX2tpbmQgJGZuX093bmVySWQgJGZuX093bmVyTmFtZQogICAgICAgICRmbl9raW5kID0gJ3BhcmVudCcKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2N1cgogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2luZm8pIHsgYnJlYWsgfQogICAgICAgICRmbl9jdXIgPSBbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgKICAgIH0KfQpmdW5jdGlvbiBBZGQtRGlza0ZvbGRlcigkZm5fVXNlLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICAkZm5fZmlsZXMgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5FeHRlbnNpb24gLW1hdGNoICdeXC4odmhkfHZoZHh8YXZoZHxhdmhkeCkkJyB9KQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7CiAgICAgICAgaWYgKCRmbl9Vc2UuU2Nhbm5lZCAtZ2UgMjAwMCkgeyAkZm5fVXNlLlRydW5jYXRlZCA9ICR0cnVlOyByZXR1cm4gfQogICAgICAgICRmbl9Vc2UuU2Nhbm5lZCsrCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faW5mbyAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSkgewogICAgICAgICAgICBBZGQtRGlza0NoYWluICRmbl9Vc2UgKFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkgJ2NoaWxkJyAnJyAkZm5fZi5GdWxsTmFtZQogICAgICAgIH0KICAgIH0KfQpmdW5jdGlvbiBHZXQtRGlza1VzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl91c2UgPSBAeyBGaWxlcyA9IEB7fTsgVmhkID0gQHt9OyBUcnVuY2F0ZWQgPSAkZmFsc2U7IFNjYW5uZWQgPSAwIH0KICAgICRmbl9zY2FuID0gQHt9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICd2bScgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnY2hlY2twb2ludCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl92bS5QYXRoLCBbc3RyaW5nXSRmbl92bS5TbmFwc2hvdEZpbGVMb2NhdGlvbikpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIH0KICAgICRmbl9oID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX2guVmlydHVhbEhhcmREaXNrUGF0aCwgW3N0cmluZ10kZm5faC5WaXJ0dWFsTWFjaGluZVBhdGgpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9Gb2xkZXJzKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bKFtzdHJpbmddJGZuX2YpLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSBbc3RyaW5nXSRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX3NjYW4uVmFsdWVzKSB7IEFkZC1EaXNrRm9sZGVyICRmbl91c2UgJGZuX2YgfQogICAgcmV0dXJuICRmbl91c2UKfQojIFdobyB1c2VzIGEgZmlsZSwgYXMgYW4gYXJyYXkgKGVtcHR5IHdoZW4gbm8gVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiByZWFjaGVzIGl0KS4KZnVuY3Rpb24gR2V0LURpc2tVc2VycygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiBAKCkgfQogICAgcmV0dXJuIEAoJGZuX1VzZS5GaWxlc1skZm5fa2V5XSkKfQoKIyBBIHBhZ2Ugb2Ygcm93czogc29ydGVkIGJ5IG5hbWUgKGlnbm9yaW5nIGNhc2UpIGFuZCB0aGVuIElELCBhZnRlciB0aGUgY3Vyc29yICI8aWQ+fDxuYW1lPiIgb2YgdGhlIGxhc3Qgcm93IG9mIHRoZSBwcmV2aW91cwojIHBhZ2UsIGF0IG1vc3QgJGZuX1NpemUgcm93cywgYW5kIGN1dCBzbyB0aGF0IHRoZSBKU09OIHN0YXlzIHVuZGVyICRmbl9NYXhCeXRlcy4gUmV0dXJucyB7aXRlbXMsIG5leHQsIHRvdGFsfS4KZnVuY3Rpb24gR2V0LVJvd1RleHQoJGZuX1JvdywgW3N0cmluZ10kZm5fS2V5KSB7CiAgICBpZiAoJGZuX1JvdyAtaXMgW1N5c3RlbS5Db2xsZWN0aW9ucy5JRGljdGlvbmFyeV0pIHsKICAgICAgICBpZiAoJGZuX1Jvdy5Db250YWlucygkZm5fS2V5KSkgeyByZXR1cm4gW3N0cmluZ10kZm5fUm93WyRmbl9LZXldIH0KICAgICAgICByZXR1cm4gJycKICAgIH0KICAgIHJldHVybiBHZXQtVGV4dCAkZm5fUm93ICRmbl9LZXkKfQpmdW5jdGlvbiBHZXQtUm93S2V5KFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0lkKSB7IHJldHVybiAoJGZuX05hbWUuVG9Mb3dlckludmFyaWFudCgpICsgW3N0cmluZ11bY2hhcl0xICsgJGZuX0lkKSB9CmZ1bmN0aW9uIEdldC1Tb3J0ZWRSb3dzKCRmbl9Sb3dzKSB7CiAgICAkZm5fcm93cyA9IEAoJGZuX1Jvd3MpCiAgICBpZiAoJGZuX3Jvd3MuQ291bnQgLWx0IDIpIHsgcmV0dXJuICRmbl9yb3dzIH0KICAgICRmbl9rZXlzID0gW3N0cmluZ1tdXUAoJGZuX3Jvd3MgfCBGb3JFYWNoLU9iamVjdCB7IEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRfICduYW1lJykgKEdldC1Sb3dUZXh0ICRfICdpZCcpIH0pCiAgICAkZm5faXRlbXMgPSBbb2JqZWN0W11dJGZuX3Jvd3MKICAgIFtBcnJheV06OlNvcnQoJGZuX2tleXMsICRmbl9pdGVtcywgW1N0cmluZ0NvbXBhcmVyXTo6T3JkaW5hbCkKICAgIHJldHVybiAkZm5faXRlbXMKfQpmdW5jdGlvbiBMaW1pdC1QYWdlKCRmbl9Sb3dzLCBbc3RyaW5nXSRmbl9BZnRlciwgW2ludF0kZm5fU2l6ZSwgW2ludF0kZm5fTWF4Qnl0ZXMpIHsKICAgICRmbl9yb3dzID0gQChHZXQtU29ydGVkUm93cyAkZm5fUm93cykKICAgICRmbl90b3RhbCA9ICRmbl9yb3dzLkNvdW50CiAgICAkZm5fc3RhcnQgPSAwCiAgICBpZiAoJGZuX0FmdGVyLkxlbmd0aCAtZ2UgMzcgLWFuZCAkZm5fQWZ0ZXJbMzZdIC1lcSAnfCcpIHsKICAgICAgICAkZm5fY3Vyc29yID0gR2V0LVJvd0tleSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDM3KSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDAsIDM2KS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAkZm5fc3RhcnQgPSAkZm5fdG90YWwKICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90b3RhbDsgJGZuX2krKykgewogICAgICAgICAgICBpZiAoW3N0cmluZ106OkNvbXBhcmVPcmRpbmFsKChHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ25hbWUnKSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICdpZCcpKSwgJGZuX2N1cnNvcikgLWd0IDApIHsgJGZuX3N0YXJ0ID0gJGZuX2k7IGJyZWFrIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fdGFrZSA9IFttYXRoXTo6TWluKCRmbl9TaXplLCAkZm5fdG90YWwgLSAkZm5fc3RhcnQpCiAgICBpZiAoJGZuX3Rha2UgLWx0IDApIHsgJGZuX3Rha2UgPSAwIH0KICAgICRmbl9wYWdlID0gQCgpCiAgICBpZiAoJGZuX3Rha2UgLWd0IDApIHsgJGZuX3BhZ2UgPSBAKCRmbl9yb3dzWyRmbl9zdGFydC4uKCRmbl9zdGFydCArICRmbl90YWtlIC0gMSldKSB9CiAgICB3aGlsZSAoJGZuX3BhZ2UuQ291bnQgLWd0IDEgLWFuZCAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9wYWdlIC1Db21wcmVzcyAtRGVwdGggNikuTGVuZ3RoIC1ndCAkZm5fTWF4Qnl0ZXMpIHsKICAgICAgICAkZm5fcGFnZSA9IEAoJGZuX3BhZ2VbMC4uKFtpbnRdW21hdGhdOjpGbG9vcigkZm5fcGFnZS5Db3VudCAqIDMgLyA0KSAtIDEpXSkKICAgIH0KICAgICRmbl9uZXh0ID0gJG51bGwKICAgIGlmICgkZm5fc3RhcnQgKyAkZm5fcGFnZS5Db3VudCAtbHQgJGZuX3RvdGFsKSB7CiAgICAgICAgJGZuX2xhc3QgPSAkZm5fcGFnZVskZm5fcGFnZS5Db3VudCAtIDFdCiAgICAgICAgJGZuX25leHQgPSAoW3N0cmluZ10kZm5fbGFzdC5pZCkgKyAnfCcgKyAoW3N0cmluZ10kZm5fbGFzdC5uYW1lKQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGl0ZW1zID0gJGZuX3BhZ2U7IG5leHQgPSAkZm5fbmV4dDsgdG90YWwgPSAkZm5fdG90YWwgfQp9CgojIE9uZSByZWFkIG9mIHRoZSB3aG9sZSBob3N0IGZvciB0aGUgbGlzdHM6IG9uZSBHZXQtVk0sIG9uZSBxdWVyeSBmb3IgdGhlIEJJT1Mgc2VyaWFscyBvZiB0aGUgcmVhbGl6ZWQgc2V0dGluZ3MgYW5kIG9uZQojIEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwgZm9yIHRoZSBNQUNzLiBObyBwZXItVk0gY2FsbCBhbmQgbm8gSVAgYWRkcmVzc2VzICh0aG9zZSBhcmUgaW4gdm1fZ2V0KS4KZnVuY3Rpb24gR2V0LVZtSW5kZXggewogICAgJGZuX3ZtcyA9IEAoSHlwZXItVlxHZXQtVk0pCiAgICAkZm5faWRzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIpKSB7CiAgICAgICAgJGZuX2lkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLlZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyKV0gPSBbcHNjdXN0b21vYmplY3RdQHsgc2VyaWFsID0gW3N0cmluZ10kZm5fcy5CSU9TU2VyaWFsTnVtYmVyOyBndWlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLkJJT1NHVUlEIH0KICAgIH0KICAgICRmbl9tYWNzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCkpIHsKICAgICAgICBpZiAoJGZuX2EuSXNNYW5hZ2VtZW50T3MgLWVxICR0cnVlIC1vciAkbnVsbCAtZXEgJGZuX2EuVk1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2sgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2EuVk1JZAogICAgICAgICRmbl9tID0gQ29udmVydFRvLU1hY1RleHQgJGZuX2EuTWFjQWRkcmVzcwogICAgICAgIGlmICgkZm5fbSAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90ICRmbl9tYWNzLkNvbnRhaW5zS2V5KCRmbl9rKSkgeyAkZm5fbWFjc1skZm5fa10gPSBAKCkgfQogICAgICAgICRmbl9tYWNzWyRmbl9rXSArPSAkZm5fbQogICAgfQogICAgcmV0dXJuIEB7IFZtcyA9ICRmbl92bXM7IElkcyA9ICRmbl9pZHM7IE1hY3MgPSAkZm5fbWFjcyB9Cn0KZnVuY3Rpb24gQ29udmVydFRvLVZtUm93KCRmbl9WbSwgJGZuX0luZGV4KSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fc2VyaWFsID0gJycKICAgIGlmICgkZm5fSW5kZXguSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX3NlcmlhbCA9ICRmbl9JbmRleC5JZHNbJGZuX2lkXS5zZXJpYWwgfQogICAgJGZuX20gPSBAKCkKICAgIGlmICgkZm5fSW5kZXguTWFjcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9tID0gQCgkZm5fSW5kZXguTWFjc1skZm5faWRdKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9ICRmbl9pZAogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lCiAgICAgICAgc3RhdGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlCiAgICAgICAgZ2VuZXJhdGlvbiA9IFtpbnRdJGZuX1ZtLkdlbmVyYXRpb24KICAgICAgICB2ZXJzaW9uID0gW3N0cmluZ10kZm5fVm0uVmVyc2lvbgogICAgICAgIGNwdUNvdW50ID0gW2ludF0kZm5fVm0uUHJvY2Vzc29yQ291bnQKICAgICAgICBjcHVVc2FnZSA9IFtpbnRdJGZuX1ZtLkNQVVVzYWdlCiAgICAgICAgbWVtb3J5QXNzaWduZWQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5QXNzaWduZWQKICAgICAgICBtZW1vcnlEZW1hbmQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5RGVtYW5kCiAgICAgICAgbWVtb3J5U3RhcnR1cCA9IFtsb25nXSRmbl9WbS5NZW1vcnlTdGFydHVwCiAgICAgICAgZHluYW1pY01lbW9yeSA9ICgkZm5fVm0uRHluYW1pY01lbW9yeUVuYWJsZWQgLWVxICR0cnVlKQogICAgICAgIHVwdGltZVNlY29uZHMgPSBbbG9uZ10oW3RpbWVzcGFuXSRmbl9WbS5VcHRpbWUpLlRvdGFsU2Vjb25kcwogICAgICAgIGhlYXJ0YmVhdCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uSGVhcnRiZWF0CiAgICAgICAgcmVwbGljYXRpb25IZWFsdGggPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlJlcGxpY2F0aW9uSGVhbHRoCiAgICAgICAgY2x1c3RlcmVkID0gKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpCiAgICAgICAgaW5jb21wbGV0ZSA9IChUZXN0LVZtSW5jb21wbGV0ZSAkZm5fVm0pCiAgICAgICAgYnVzeSA9IChUZXN0LVZtQnVzeSAkZm5fVm0pCiAgICAgICAgYmlvc1NlcmlhbCA9ICRmbl9zZXJpYWwKICAgICAgICBtYWNzID0gJGZuX20KICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgRmFpbHVyZSBzYWZldHkgKEFEUi0wMDk5IHNlY3Rpb24gMWIsIGRvY3Mvbm90ZXMvaHlwZXJ2LXNhZmV0eS1jb250cmFjdC5tZCk6IHRoZSBqb3VybmFsLCB0aGUgaG9zdCBob2xkLCB0aGUgam9iIHJlYWRlcnMsCiMgdGhlIGZpbGVzIHRoYXQgbXVzdCBub3QgYmUgZGVsZXRlZCwgYW5kIHRoZSBydW5uZXIncyBmaWxlcyBhbmQgdGFzay4gVGhlIGpvdXJuYWwgYW5kIHRoZSBob2xkcyBhcmUgaW4gdGhlIHJlZ2lzdHJ5IHVuZGVyCiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxIeXBlclYsIGFuZCBldmVyeSB3cml0ZXIgdGFrZXMgdGhlIG1hY2hpbmUtd2lkZSBqb3VybmFsIG11dGV4LiBDYWxsIHRoZXNlIGZ1bmN0aW9ucyB3aXRoIHBvc2l0aW9uYWwKIyBhcmd1bWVudHMgb25seTogZ2VuLnNoIHJlbmFtZXMgdGhlIHZhcmlhYmxlcyBvZiB0aGlzIGZpbGUsIHBhcmFtZXRlciBuYW1lcyBpbmNsdWRlZC4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgojIC0tLS0gdGhlIHJlZ2lzdHJ5IGFuZCB0aGUgbXV0ZXg6IGhvc3RydW4ncyBoZWxwZXJzICh3aW5tb2QvaG9zdHJ1bi9zcmMvbGliLnR4dCkgd2l0aCB0aGlzIG1vZHVsZSdzIHJvb3QsIHVuZGVyIHRvZGF5J3MgbmFtZXMgLS0tLQpmdW5jdGlvbiBHZXQtT3BSZWdpc3RyeUJhc2UgeyByZXR1cm4gKEdldC1Ib3N0UnVuQmFzZSkgfQpmdW5jdGlvbiBJbml0aWFsaXplLU9wUmVnaXN0cnkgeyBJbml0aWFsaXplLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyBAKCdPcHMnLCAnVG9tYnN0b25lcycsICdIb2xkJykgfQpmdW5jdGlvbiBPcGVuLU9wS2V5KFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7IHJldHVybiAoT3Blbi1Ib3N0UnVuS2V5ICdIeXBlclYnICRmbl9TdWIgJGZuX1dyaXRlKSB9CmZ1bmN0aW9uIFRlc3QtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoVGVzdC1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gTmV3LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBOZXctSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gUmVtb3ZlLU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBSZW1vdmUtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gR2V0LU9wU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIEdldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQpmdW5jdGlvbiBTZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lICRmbl9UZXh0IH0KZnVuY3Rpb24gUmVhZC1PcEpzb24oW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CiMgRXZlcnkgam91cm5hbCwgdG9tYnN0b25lIGFuZCBob2xkIHdyaXRlciBob2xkcyB0aGlzIG11dGV4IHdoaWxlIGl0IHJlYWRzIGFuZCB3cml0ZXMuIFJldHVybnMgdGhlIG11dGV4OyBVbmxvY2stT3BKb3VybmFsIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stT3BKb3VybmFsIHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ0h5cGVyVicpIH0KZnVuY3Rpb24gVW5sb2NrLU9wSm91cm5hbCgkZm5fTXgpIHsgVW5sb2NrLUhvc3RSdW4gJGZuX014IH0KCiMgLS0tLSB0aGUgaG9zdCBob2xkIChjb250cmFjdCBzZWN0aW9uIDMpOiB3cml0dGVuIGJlZm9yZSB0aGUgam91cm5hbCBlbnRyeSwgcmVhZCBieSB0aGUgaG9zdCdzIG93biBjbG9jayAtLS0tCmZ1bmN0aW9uIE5ldy1Ib3N0SG9sZE9iamVjdChbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WbSwgJGZuX0xpbWl0cykgewogICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgc3RhcnRlZEF0ID0gJGZuX25vdwogICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX25vdwogICAgICAgIHN0YWxsZWRMaW1pdFNlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ3N0YWxsZWRMaW1pdFNlY29uZHMnKSAyODgwMCkKICAgICAgICBjZWlsaW5nU2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnY2VpbGluZ1NlY29uZHMnKSA2MDQ4MDApCiAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgdm0gPSAkZm5fVm0KICAgIH0KfQpmdW5jdGlvbiBXcml0ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkLCAkZm5fSG9sZCkgewogICAgTmV3LU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpCiAgICBTZXQtT3BWYWx1ZSAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fSG9sZCAtQ29tcHJlc3MpCn0KZnVuY3Rpb24gUmVtb3ZlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQpIHsgUmVtb3ZlLU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpIH0KIyBMaXZlIHdoZW4gYm90aCBhcmUgdHJ1ZSBieSB0aGUgaG9zdCdzIGNsb2NrOiB1bmRlciB0aGUgY2VpbGluZyBzaW5jZSBpdCBzdGFydGVkLCBhbmQgbm90IHN0YWxsZWQuIEEgY2xvY2sgdGhhdCB3ZW50IGJhY2sgaXMgbGl2ZS4KIyBBIHZhbHVlIHRoYXQgY2Fubm90IGJlIHJlYWQgaXMgbGl2ZSB0b286IG5vdCBob2xkaW5nIGlzIHRoZSBvbmUgbWlzdGFrZSB0aGF0IG1hdHRlcnMuCmZ1bmN0aW9uIFRlc3QtSG9sZExpdmUoJGZuX0hvbGQsIFtkYXRldGltZV0kZm5fTm93KSB7CiAgICB0cnkgewogICAgICAgICRmbl9zdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQuc3RhcnRlZEF0CiAgICAgICAgJGZuX2xhc3QgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQgLW9yICRudWxsIC1lcSAkZm5fbGFzdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgICRmbl9hZ2UgPSAoJGZuX05vdyAtICRmbl9zdGFydGVkKS5Ub3RhbFNlY29uZHMKICAgICAgICAkZm5faWRsZSA9ICgkZm5fTm93IC0gJGZuX2xhc3QpLlRvdGFsU2Vjb25kcwogICAgICAgIHJldHVybiAoJGZuX2FnZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5jZWlsaW5nU2Vjb25kcyAtYW5kICRmbl9pZGxlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLnN0YWxsZWRMaW1pdFNlY29uZHMpCiAgICB9IGNhdGNoIHsgcmV0dXJuICR0cnVlIH0KfQojIEV2ZXJ5IGhvbGQgb24gdGhpcyBjb21wdXRlcjoge29wSWQsIGhvbGQsIGxpdmUsIGhhc0VudHJ5fS4KZnVuY3Rpb24gR2V0LUhvc3RIb2xkcyB7CiAgICAkZm5fcm93cyA9IEAoKQogICAgJGZuX25vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICRmbl9ob2xkID0gJG51bGwKICAgICAgICAkZm5fbGl2ZSA9ICR0cnVlCiAgICAgICAgdHJ5IHsgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9pZCkgJ2hvbGQnIH0gY2F0Y2ggeyAkZm5faG9sZCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9ob2xkKSB7ICRmbl9saXZlID0gVGVzdC1Ib2xkTGl2ZSAkZm5faG9sZCAkZm5fbm93IH0KICAgICAgICAkZm5fcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb3BJZCA9ICRmbl9pZDsgaG9sZCA9ICRmbl9ob2xkOyBsaXZlID0gJGZuX2xpdmU7IGhhc0VudHJ5ID0gKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9pZCkpIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9yb3dzKQp9CmZ1bmN0aW9uIFRlc3QtSG9zdEhvbGQgewogICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtSG9zdEhvbGRzKSkgeyBpZiAoJGZuX2gubGl2ZSkgeyByZXR1cm4gJHRydWUgfSB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBhIGhvbGQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFNldC1Ib3N0SG9sZEZpZWxkcyhbc3RyaW5nXSRmbl9PcElkLCAkZm5fRmllbGRzKSB7CiAgICAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJwogICAgaWYgKCRudWxsIC1lcSAkZm5faG9sZCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7IFNldC1Qcm9wICRmbl9ob2xkIChbc3RyaW5nXSRmbl9rKSAkZm5fRmllbGRzWyRmbl9rXSB9CiAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAp9CgojIC0tLS0gdGhlIGpvdXJuYWwgZW50cnkgKGNvbnRyYWN0IHNlY3Rpb24gMSkgLS0tLQpmdW5jdGlvbiBSZWFkLU9wRW50cnkoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKFJlYWQtT3BKc29uICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyB0aGUgZW50cnk6IHJldmlzaW9uIHBsdXMgb25lLCB0aGUgYm9vdCB0aW1lIGFuZCB0aGUgdGltZSBvZiB0aGUgd3JpdGUsIGZsdXNoZWQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFdyaXRlLU9wRW50cnkoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdJGZuX0UucmV2aXNpb24gKyAxKQogICAgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkKICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl90ZXh0ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTIKICAgIGlmICgkZm5fdGV4dC5MZW5ndGggLWd0IDI2MjE0NCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHJlY29yZCBvZiB0aGlzIG9wZXJhdGlvbiBpcyB0b28gbGFyZ2UuJyB9CiAgICBTZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkKSAnZW50cnknICRmbl90ZXh0CiAgICByZXR1cm4gJGZuX0UKfQpmdW5jdGlvbiBOZXctT3BTdGVwT2JqZWN0KFtpbnRdJGZuX0luZGV4LCAkZm5fRGVmKSB7CiAgICAkZm5fb25GYWlsID0gJ2ludGVycnVwdCcKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnb25GYWlsJykgLWVxICdlbmQnKSB7ICRmbl9vbkZhaWwgPSAnZW5kJyB9CiAgICAkZm5fcm9sbGJhY2sgPSAkbnVsbAogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIC1uZSAnJykgeyAkZm5fcm9sbGJhY2sgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgaW5kZXggPSAkZm5fSW5kZXgKICAgICAgICBuYW1lID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ25hbWUnKQogICAgICAgIHRpdGxlID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3RpdGxlJykKICAgICAgICBzdGF0ZSA9ICdwZW5kaW5nJwogICAgICAgIHdyaXRpbmcgPSAoKEdldC1GaWVsZCAkZm5fRGVmICd3cml0aW5nJykgLWVxICR0cnVlKQogICAgICAgIGF0b21pYyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F0b21pYycpIC1lcSAkdHJ1ZSkKICAgICAgICBhd2FpdCA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F3YWl0JykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIG9wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICAgICBraW5kID0gW3N0cmluZ10kZm5fRS5raW5kCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10kZm5fRS5hY3Rpb24KICAgICAgICB2bUlkID0gJGZuX0Uudm1JZAogICAgICAgIHN0YXRlID0gW3N0cmluZ10kZm5fRS5zdGF0ZQogICAgICAgIGVuZGVkQXQgPSAkZm5fRS5lbmRlZEF0CiAgICAgICAgZXBvY2ggPSBbaW50XSRmbl9FLmVwb2NoCiAgICAgICAgdG9tYnN0b25lZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIFRoZSBhd2FpdCBzdGVwIG9mIGEgcmVjZWl2ZTogJ2RvbmUnIHdoZW4gYSBWTSB3aXRoIHRoaXMgSUQgaXMgcmVnaXN0ZXJlZCBvbiB0aGlzIGhvc3QgYW5kIHNldHRsZWQgKEh5cGVyLVYgaXMgbm90IHdvcmtpbmcgb24gaXQsIGFuZCBpdHMKIyBjb25maWd1cmF0aW9uIGlzIGluIHRoZSBmb2xkZXIgdGhlIHJlY2VpdmUgbWFkZSk7ICdub3Rkb25lJyBvdGhlcndpc2U6IG5vdCB0aGVyZSB5ZXQsIHN0aWxsIGFycml2aW5nLCBvciBzb21ld2hlcmUgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAoW2d1aWRdJGZuX2lkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkZm5fdm0gPSAkZm5fZm91bmRbMF0KICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fdm0pIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkZm5fcm9vdCA9IEdldC1UZXh0ICRmbl92bSAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJwogICAgaWYgKCRmbl9yb290IC1lcSAnJykgeyAkZm5fcm9vdCA9IEdldC1UZXh0ICRmbl92bSAnUGF0aCcgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aEluc2lkZSAkZm5fcm9vdCAkZm5fRm9sZGVyKSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIHJldHVybiAnZG9uZScKfQojIFRydWUgd2hlbiB0aGlzIGhvc3QgaGFzIHRoZSBWTSwgcmVnaXN0ZXJlZCBvciBwbGFubmVkIChhIFZNIEh5cGVyLVYgaXMgc3RpbGwgYnJpbmdpbmcgaW4gaXMgcGxhbm5lZCBmaXJzdCk6IGEgcmVjZWl2ZSBpcyB0aGVuIG5ldmVyCiMgcmVsZWFzZWQgKHZtX2Fycml2ZWQpLgpmdW5jdGlvbiBUZXN0LVZtSGVyZU9yUGxhbm5lZChbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEh5cGVyLVZcR2V0LVZNIC1JZCAoW2d1aWRdJGZuX2lkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICR0cnVlIH0KICAgIGZvcmVhY2ggKCRmbl9wY3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fcGNzICdOYW1lJykpIC1lcSAkZm5faWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFRoZSBWTSBhIG1pZ3JhdGlvbiBqb2IgbW92ZXM6IGl0cyBWaXJ0dWFsU3lzdGVtTmFtZSwgZWxzZSB0aGUgY29tcHV0ZXIgc3lzdGVtIHRoZSBqb2IgbmFtZXMgYXMgYWZmZWN0ZWQ7ICcnIHdoZW4gbmVpdGhlciBzYXlzLgpmdW5jdGlvbiBHZXQtTWlncmF0aW9uSm9iVm0oJGZuX0opIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9KICdWaXJ0dWFsU3lzdGVtTmFtZScpCiAgICBpZiAoJGZuX2lkIC1uZSAnJykgeyByZXR1cm4gJGZuX2lkIH0KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX0ogLUFzc29jaWF0aW9uIE1zdm1fQWZmZWN0ZWRKb2JFbGVtZW50IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nKSB7IHJldHVybiAoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX2EgJ05hbWUnKSkgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgSW5zdGFuY2VJRCBvZiB0aGUgbmV3ZXN0IG1pZ3JhdGlvbiBqb2IgKE1zdm1fTWlncmF0aW9uSm9iKSBvZiB0aGlzIFZNIHN1Ym1pdHRlZCBhdCBvciBhZnRlciAkZm5fQWZ0ZXIsIG9yICRudWxsLiAkZm5fQWZ0ZXIgaXMgdGhlIHN0ZXAncwojIHN0YXJ0aW5nQXQsIHdoaWNoIHRoZSBqb3VybmFsIGZsdXNoZWQgYmVmb3JlIGFueXRoaW5nIHdhcyBzdGFydGVkLCBzbyBhIGpvYiBmb3VuZCBoZXJlIGlzIHRoZSBzdGVwJ3Mgb3duICh0aGUgY29udHJhY3QncyBsb3N0LUlEIHJ1bGUpLgojIEEgc3RlcCB1c2VzIGl0IGluIGl0cyBGaW5kLVN0ZXAgZnVuY3Rpb247IHRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoZSBqb2IgYnkgdGhhdCBJRCBhbmQgbmV2ZXIgc3RhcnRzIGEgc2Vjb25kIG9uZS4KZnVuY3Rpb24gRmluZC1NaWdyYXRpb25Kb2IoW3N0cmluZ10kZm5fVm1JZCwgJGZuX0FmdGVyKSB7CiAgICAkZm5fc2luY2UgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fQWZ0ZXIKICAgICRmbl93YW50ID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fc2luY2UgLW9yICRmbl93YW50IC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2Jlc3QgPSAkbnVsbAogICAgJGZuX2Jlc3RBdCA9IFtkYXRldGltZV06Ok1pblZhbHVlCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX01pZ3JhdGlvbkpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fYXQgPSBHZXQtUHJvcCAkZm5faiAnVGltZVN1Ym1pdHRlZCcKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9hdCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2F0ID0gKFtkYXRldGltZV0kZm5fYXQpLlRvVW5pdmVyc2FsVGltZSgpCiAgICAgICAgaWYgKCRmbl9hdCAtbHQgJGZuX3NpbmNlIC1vciAkZm5fYXQgLWxlICRmbl9iZXN0QXQpIHsgY29udGludWUgfQogICAgICAgIGlmICgoR2V0LU1pZ3JhdGlvbkpvYlZtICRmbl9qKSAtbmUgJGZuX3dhbnQpIHsgY29udGludWUgfQogICAgICAgICRmbl9iZXN0ID0gW3N0cmluZ10kZm5fai5JbnN0YW5jZUlECiAgICAgICAgJGZuX2Jlc3RBdCA9ICRmbl9hdAogICAgfQogICAgcmV0dXJuICRmbl9iZXN0Cn0KCiMgLS0tLSB3aG8gdXNlcyB3aGljaCBmaWxlLCBhbmQgdGhlIG9ubHkgZnVuY3Rpb25zIHRoYXQgZGVsZXRlIG9uZSAoQURSLTAwOTkgc2VjdGlvbiAxYi43KSAtLS0tCiMgVHJ1ZSB3aGVuIHRoZSBwYXRoLCBvciBhbnkgZm9sZGVyIGFib3ZlIGl0IHRoYXQgZXhpc3RzLCBpcyBhIGxpbms6IGEgbW91bnQgcG9pbnQsIGEganVuY3Rpb24sIGEgc3ltYm9saWMgbGluay4gRXZlcnkgY2x1c3RlciBzaGFyZWQKIyB2b2x1bWUgaXMgb25lIChDOlxDbHVzdGVyU3RvcmFnZVxWb2x1bWVOKSwgc28gbm90aGluZyBpcyBkZWxldGVkIHRoZXJlLgpmdW5jdGlvbiBUZXN0LVJlcGFyc2VVbmRlcihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICAkZm5fcGFydHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3BhcnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9wYXJ0cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQWRkLVVzZWRQYXRoKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fRnUuUm9vdHMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX0Z1LlJvb3RzWyRmbl9rZXldID0gW3BzY3VzdG9tb2JqZWN0XUB7IHBhdGggPSAkZm5fUGF0aDsga2luZCA9ICRmbl9LaW5kOyBvd25lciA9ICRmbl9Pd25lciB9IH0KfQojIEV2ZXJ5IGZvbGRlciBhbmQgZmlsZSB0aGF0IGEgcmVnaXN0ZXJlZCBvciBwbGFubmVkIFZNLCBvciBvbmUgb2YgaXRzIGNoZWNrcG9pbnRzLCB1c2VzLCBhbmQgdGhlIElEcyBvZiB0aG9zZSBWTXMgYW5kCiMgY2hlY2twb2ludHM6IHtSb290cywgSWRzLCBEaXNrfS4gRGlzayBpcyBHZXQtRGlza1VzZSAoZXZlcnkgY2hhaW4sIERWRCBhbmQgdGhlIHBhcmVudHMgdW5hdHRhY2hlZCBkaXNrcyBuYW1lKS4KZnVuY3Rpb24gR2V0LVZtRmlsZVVzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl9mdSA9IEB7IFJvb3RzID0gQHt9OyBJZHMgPSBAe307IERpc2sgPSAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgJGZuX2Z1Lklkc1skZm5faWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3ZtICRmbl9uKSAndm0nICRmbl9pZCB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9mdS5JZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCldID0gJHRydWUKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zICRmbl9uKSAnY2hlY2twb2ludCcgJGZuX2lkIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fcGNzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9wbGFuSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3Bjcy5OYW1lCiAgICAgICAgJGZuX2Z1Lklkc1skZm5fcGxhbklkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX3NldCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9wY3MgLUFzc29jaWF0aW9uIE1zdm1fU2V0dGluZ3NEZWZpbmVTdGF0ZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnQ29uZmlndXJhdGlvbkRhdGFSb290JywgJ1NuYXBzaG90RGF0YVJvb3QnLCAnU3dhcEZpbGVEYXRhUm9vdCcsICdMb2dEYXRhUm9vdCcsICdDb25maWd1cmF0aW9uRmlsZScsICdSZWNvdmVyeUZpbGUnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fc2V0ICRmbl9uKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3NldCAtQXNzb2NpYXRpb24gTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGFDb21wb25lbnQgLVJlc3VsdENsYXNzTmFtZSBNc3ZtX1N0b3JhZ2VBbGxvY2F0aW9uU2V0dGluZ0RhdGEgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5faHIgaW4gQCgkZm5fZC5Ib3N0UmVzb3VyY2UpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKFtzdHJpbmddJGZuX2hyKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZnUuRGlzayA9IEdldC1EaXNrVXNlICRmbl9Gb2xkZXJzCiAgICByZXR1cm4gJGZuX2Z1Cn0KIyAnaW5fdXNlJyBvciAndmhkX2lzX3BhcmVudCcgd2hlbiBhIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gdXNlcyB0aGUgcGF0aCBvciBhbnl0aGluZyB1bmRlciBpdDsgJycgd2hlbiBub25lIGRvZXMuCmZ1bmN0aW9uIEdldC1Vc2VSZWFzb24oJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuRGlzay5GaWxlcy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fdSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzWyRmbl9rZXldKSkgewogICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ3BhcmVudCcgLW9yIFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ2NoaWxkJykgeyByZXR1cm4gJ3ZoZF9pc19wYXJlbnQnIH0KICAgICAgICAgICAgfQogICAgICAgICAgICByZXR1cm4gJ2luX3VzZScKICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIEFub3RoZXIgaG9zdCdzIFZNIGNvdWxkIHVzZSBhIGZvbGRlciBvdmVyIFNNQiwgb3IgaGF2ZSBvbmUgb2YgaXRzIGZpbGVzIG9wZW46IGEgbm9uLXNwZWNpYWwgc2hhcmUgb3ZlciBvciB1bmRlciB0aGUgcGF0aCwgb3IgYW4KIyBvcGVuIGZpbGUgdW5kZXIgaXQsIHJlZnVzZXMuIEEgc2VydmVyIHRoYXQgY2Fubm90IGJlIGFza2VkIHdoaWxlIGl0IHJ1bnMgcmVmdXNlcyBhcyB3ZWxsLgpmdW5jdGlvbiBHZXQtU21iQmxvY2soW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgTGFubWFuU2VydmVyIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgcmV0dXJuICcnIH0KICAgIHRyeSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtU21iU2hhcmUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgkZm5fcy5TcGVjaWFsIC1lcSAkdHJ1ZSkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9zcCA9IChbc3RyaW5nXSRmbl9zLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9zcCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9zcCAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fc3AgKyAnXCcpIC1vciAkZm5fc3AuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl9zaGFyZWRfZm9sZGVyJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LVNtYk9wZW5GaWxlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICAkZm5fZnAgPSAoW3N0cmluZ10kZm5fZi5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fZnAgLWVxICRmbl9jIC1vciAkZm5fZnAuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICAgICAgfQogICAgfSBjYXRjaCB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyBhcyBhIHNldCBvZiA4LWNoYXJhY3RlciBsb3dlci1jYXNlIGhleCBwcmVmaXhlcyBvZiBWTSBJRHMuIFRoZSBzZXJ2ZXIgc2VuZHMgb25lIHRleHQgb2YgcHJlZml4ZXMgd2l0aCBubwojIHNlcGFyYXRvciAodGhlIGJvdW5kIG9uIGEgam9iJ3MgcGFyYW1ldGVycyBob2xkcyBhYm91dCAxLDYwMCBvZiB0aGVtLCBub3QgNDAwIGZ1bGwgSURzKTsgYW4gYXJyYXkgb2YgcHJlZml4ZXMgb3Igb2YgZnVsbCBJRHMgaXMgcmVhZAojIHRoZSBzYW1lIHdheS4gQSBmaWxlIHdob3NlIG5hbWUgc3RhcnRzIHdpdGggYSBsaXN0ZWQgcHJlZml4IGlzIGtlcHQsIHNvIGEgY29sbGlzaW9uIG9ubHkga2VlcHMgYSBmaWxlIHRoYXQgY291bGQgaGF2ZSBiZWVuIGRlbGV0ZWQuCiMgJG51bGwgc3RheXMgJG51bGwgKHRoZSBzZXJ2ZXIgc2VudCBub25lKTsgYW55dGhpbmcgdGhhdCBpcyBub3QgaGV4IGlzIHJlZnVzZWQsIG5ldmVyIHJlYWQgYXMgYW4gZW1wdHkgbGlzdC4KZnVuY3Rpb24gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQoJGZuX0lkcykgewogICAgaWYgKCRudWxsIC1lcSAkZm5fSWRzKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2V0ID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuR2VuZXJpYy5MaXN0W3N0cmluZ10KICAgIGZvcmVhY2ggKCRmbl9lIGluIEAoJGZuX0lkcykpIHsKICAgICAgICAkZm5fdCA9IChbc3RyaW5nXSRmbl9lKS5UcmltKCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgaWYgKCRmbl90IC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1tYXRjaCAnXlswLTlhLWZdezh9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezEyfSQnKSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygwLCA4KSk7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW5vdG1hdGNoICdeWzAtOWEtZl0rJCcgLW9yICgkZm5fdC5MZW5ndGggJSA4KSAtbmUgMCkgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIGxpc3Qgb2YgdmlydHVhbCBtYWNoaW5lcyB0aGUgc2VydmVyIHNlbnQgaXMgbm90IHZhbGlkLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3QuTGVuZ3RoOyAkZm5faSArPSA4KSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygkZm5faSwgOCkpIH0KICAgIH0KICAgIHJldHVybiAsKCRmbl9zZXQuVG9BcnJheSgpKQp9CmZ1bmN0aW9uIE5ldy1GaWxlVmVyZGljdChbYm9vbF0kZm5fT2ssIFtzdHJpbmddJGZuX1JlYXNvbikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX09rOyByZWFzb24gPSAkZm5fUmVhc29uIH0gfQojIFdoZXRoZXIgYSBmaWxlIGxpZXMgdW5kZXIgYSBjb25maWd1cmF0aW9uLCBzbmFwc2hvdCwgc21hcnQgcGFnaW5nIG9yIGNoZWNrcG9pbnQgbG9jYXRpb24gdGhhdCBIeXBlci1WIHJlcG9ydHMgZm9yIHRoZSBWTSAkZm5fSWQgKHRoZSBWTSdzIG93biByb290cywKIyBhbmQgaXRzIGNoZWNrcG9pbnRzJywgd2hpY2ggYXJlIHJlY29yZGVkIHVuZGVyIHRoZSBWTSdzIElEKS4gRm9yIHRoZSBJRCBvZiBhIGNoZWNrcG9pbnQgb3IgYSBwbGFubmVkIFZNLCB3aGljaCBubyByb290IG5hbWVzIGFzIGl0cyBvd25lciwKIyBhbnkgcmVwb3J0ZWQgbG9jYXRpb24gY291bnRzOiB0aGF0IG9ubHkga2VlcHMgbW9yZS4KZnVuY3Rpb24gVGVzdC1MaXZlVm1GaWxlKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fb3duZWQgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoJGZuX0Z1LlJvb3RzLlZhbHVlcykpIHsgaWYgKFtzdHJpbmddJGZuX3Iub3duZXIgLWVxICRmbl9JZCkgeyAkZm5fb3duZWQgPSAkdHJ1ZSB9IH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX293bmVkIC1hbmQgW3N0cmluZ10kZm5fRnUuUm9vdHNbJGZuX2tleV0ub3duZXIgLW5lICRmbl9JZCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fa2V5IC1vciAkZm5fYy5TdGFydHNXaXRoKCRmbl9rZXkgKyAnXCcpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBXaGV0aGVyIG9uZSBmaWxlIG1heSBiZSBkZWxldGVkLCBhbmQgd2h5IG5vdC4gJGZuX1JlZ2lzdGVyZWRJZHMgaXMgdGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgKCRudWxsIHdoZW4gaXQgZGlkIG5vdCBzZW5kIG9uZToKIyB0aGUgZmlsZXMgbmFtZWQgYnkgYSBHVUlEIGFyZSB0aGVuIHJlZnVzZWQpLiBUaGUgdXNlIGlzIHJlYWQgYWdhaW4gaGVyZSwgYXQgdGhlIG1vbWVudCBvZiBhc2tpbmcuCmZ1bmN0aW9uIEdldC1GaWxlVmVyZGljdChbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9QYXRoKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnY3N2X2RlbGV0ZV9yZWZ1c2VkJykgfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aCAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAncGF0aF9yZWZ1c2VkJykgfQogICAgJGZuX2V4dCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEV4dGVuc2lvbigkZm5fUGF0aCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fYnlHdWlkID0gQCgnLnZtY3gnLCAnLnZtcnMnLCAnLnZtZ3MnLCAnLnZzdicsICcuYmluJykgLWNvbnRhaW5zICRmbl9leHQKICAgIGlmICgtbm90ICRmbl9ieUd1aWQgLWFuZCBAKCcudmhkJywgJy52aGR4JywgJy5hdmhkJywgJy5hdmhkeCcsICcuaXNvJykgLW5vdGNvbnRhaW5zICRmbl9leHQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgIyB0aGUgZmlsZSdzIG93biBmb2xkZXIgaXMgcmVhZCB0b286IGEgY2hpbGQgZGlzayBuZXh0IHRvIGl0cyBwYXJlbnQgaXMgdGhlIHVzdWFsIGNhc2UsIGFuZCBpdCBtYXkgYmUgYXR0YWNoZWQgbm93aGVyZQogICAgJGZuX2Z1ID0gR2V0LVZtRmlsZVVzZSBAKFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX1BhdGgpKQogICAgJGZuX3VzZSA9IEdldC1Vc2VSZWFzb24gJGZuX2Z1ICRmbl9QYXRoCiAgICBpZiAoJGZuX3VzZSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl91c2UpIH0KICAgIGlmICgkZm5fYnlHdWlkKSB7CiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fUmVnaXN0ZXJlZElkcyAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkZm5fUGF0aCksIFtyZWZdJGZuX2cpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICAgICAkZm5faWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgJGZuX3ByZWZpeGVzID0gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQgJGZuX1JlZ2lzdGVyZWRJZHMKICAgICAgICBpZiAoJGZuX2Z1Lklkcy5Db250YWluc0tleSgkZm5faWQpKSB7CiAgICAgICAgICAgICMgQSBWTSBvciBjaGVja3BvaW50IHRoaXMgaG9zdCBrbm93czogb25seSBpdHMgb3duIGxpdmUgZmlsZXMgYXJlIGtlcHQsIHRob3NlIHVuZGVyIGEgbG9jYXRpb24gSHlwZXItViByZXBvcnRzIGZvciBpdC4gQSBjb3B5IHdpdGgKICAgICAgICAgICAgIyBpdHMgSUQgaW4gYSBuYW1lIGVsc2V3aGVyZSAoYSBzdGFnZWQgZXhwb3J0KSBpcyBub3QgdGhlIFZNJ3MgZmlsZS4KICAgICAgICAgICAgaWYgKFRlc3QtTGl2ZVZtRmlsZSAkZm5fZnUgJGZuX1BhdGggJGZuX2lkKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgICAgIH0gZWxzZWlmICgkZm5fcHJlZml4ZXMgLWNvbnRhaW5zICRmbl9pZC5TdWJzdHJpbmcoMCwgOCkpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICB9CiAgICAkZm5fc21iID0gR2V0LVNtYkJsb2NrICRmbl9QYXRoCiAgICBpZiAoJGZuX3NtYiAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl9zbWIpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgVGhlIG9uZSBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlIG9mIGEgVk0sIGEgZGlzayBvciBhIGxlZnRvdmVyOiB0aGUgY2hlY2tzIGFib3ZlLCB0aGVuIHRoZSBkZWxldGUuIHtvaywgcmVhc29ufTsgYSBmaWxlIHRoYXQKIyBpcyBub3QgdGhlcmUgaXMge2ZhbHNlLCBtaXNzaW5nfS4KZnVuY3Rpb24gUmVtb3ZlLUZpbGVTYWZlbHkoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgICRmbl92ID0gR2V0LUZpbGVWZXJkaWN0ICRmbl9QYXRoICRmbl9SZWdpc3RlcmVkSWRzCiAgICBpZiAoLW5vdCAkZm5fdi5vaykgeyByZXR1cm4gJGZuX3YgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVBhdGhUeXBlIExlYWYpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnbWlzc2luZycpIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fUGF0aCkgfSBjYXRjaCB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnZmFpbGVkJykgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBBbiBlbXB0eSBmb2xkZXIgZ29lcywgYW5kIG5vdGhpbmcgZWxzZTogbm90IGEgZHJpdmUgcm9vdCwgbm90IHRocm91Z2ggYSBsaW5rLCBub3Qgb25lIHRoZSBwYXRoIHJ1bGVzIHJlZnVzZS4KZnVuY3Rpb24gUmVtb3ZlLUZvbGRlcklmRW1wdHkoW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikgLW9yIChHZXQtUGF0aFJlYXNvbiAkZm5fRm9sZGVyICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1ndCAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX0ZvbGRlciwgJGZhbHNlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQoKIyBUaGUgb3RoZXIgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZTogRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciAlUHJvZ3JhbUZpbGVzJVxFYXN5Uk1NXEh5cGVyViBhbmQgbm90aGluZyBlbHNlIChob3N0cnVuJ3MKIyBSZW1vdmUtSG9zdFJ1bkZpbGUpOiB0aGUgcnVubmVyJ3MgZmlsZXMsIGFuZCB0aGUgZm9sZGVyIGl0c2VsZiBvbmNlIGl0IGlzIGVtcHR5LiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLU93bkZpbGUoW3N0cmluZ10kZm5fUGF0aCkgeyByZXR1cm4gKFJlbW92ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fUGF0aCkgfQojIEV2ZXJ5IGZpbGUgdW5kZXIgYSBmb2xkZXIsIGF0IG1vc3QgZWlnaHQgbGV2ZWxzIGFuZCAyLDAwMCBmaWxlcyBkZWVwIChhIGxlZnRvdmVyJ3Mgb3IgYW4gYXJyaXZpbmcgVk0ncyBmb2xkZXIsIG5ldmVyIGEgd2hvbGUgdm9sdW1lKS4KZnVuY3Rpb24gR2V0LVRyZWVGaWxlcyhbc3RyaW5nXSRmbl9EaXIsICRmbl9BY2MsIFtpbnRdJGZuX0RlcHRoKSB7CiAgICBpZiAoJGZuX0RlcHRoIC1ndCA4IC1vciAkZm5fQWNjLkNvdW50IC1ndCAyMDAwKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkdldEZpbGVzKCRmbl9EaXIpKSB7IFt2b2lkXSRmbl9BY2MuQWRkKCRmbl9mKSB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkdldERpcmVjdG9yaWVzKCRmbl9EaXIpKSB7IEdldC1UcmVlRmlsZXMgJGZuX2QgJGZuX0FjYyAoJGZuX0RlcHRoICsgMSkgfQp9CiMgVGhlIGJ5dGVzIG9mIHRoZSBmaWxlcyB1bmRlciBhIGZvbGRlciAoR2V0LVRyZWVGaWxlcycgYm91bmRzKS4KZnVuY3Rpb24gR2V0LUZvbGRlckJ5dGVzKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9maWxlcyA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdAogICAgR2V0LVRyZWVGaWxlcyAkZm5fUGF0aCAkZm5fZmlsZXMgMAogICAgJGZuX3N1bSA9IFtsb25nXTAKICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9maWxlcykgeyAkZm5fc3VtICs9IChbU3lzdGVtLklPLkZpbGVJbmZvXSRmbl9mKS5MZW5ndGggfQogICAgcmV0dXJuICRmbl9zdW0KfQojIFRoZSB3aG9sZSBqb3VybmFsIGtleSwgd2hlbiBub3RoaW5nIGlzIGxlZnQgdG8ga2VlcCAodGhlIHVuaW5zdGFsbCBydWxlKTogbmV2ZXIgd2hpbGUgYW55IGVudHJ5IGlzIG9wZW4uCmZ1bmN0aW9uIFJlbW92ZS1PcFJlZ2lzdHJ5IHsgUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyB9CgojIC0tLS0gdGhlIHJ1bm5lcidzIGZvbGRlciwgZmlsZXMgYW5kIHRhc2sgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlciAnSHlwZXJWJykgfQpmdW5jdGlvbiBHZXQtUnVubmVyQWNsVGV4dCB7IHJldHVybiAoR2V0LUhvc3RSdW5BY2xUZXh0KSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJUYXNrTmFtZSB7IHJldHVybiAnRWFzeVJNTSBIeXBlci1WIHJ1bm5lcicgfQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyU3RhdGUgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0h5cGVyVicpIH0KZnVuY3Rpb24gTmV3LVJ1bm5lckZvbGRlciB7IE5ldy1Ib3N0UnVuRm9sZGVyICdIeXBlclYnIH0KZnVuY3Rpb24gV3JpdGUtUnVubmVyRmlsZShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsgV3JpdGUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX05hbWUgJGZuX1RleHQgJGZuX1NoYSB9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb24gKGhvc3RydW4ncyBHZXQtSG9zdFJ1bkNvbW1hbmQpOiB0aGUgcnVubmVyIGZpbGUgaHZydW4tPHNoYTg+LnBzMSwgY2hlY2tlZCBpbmxpbmUuCmZ1bmN0aW9uIEdldC1SdW5uZXJDb21tYW5kKFtzdHJpbmddJGZuX0ZvbGRlciwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgpIHsKICAgIHJldHVybiAoR2V0LUhvc3RSdW5Db21tYW5kICRmbl9Gb2xkZXIgKCdodnJ1bi0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9TaGEgJGZuX1ByZWZpeCAnSHZSdW5TaGEnKQp9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgpmdW5jdGlvbiBSZWdpc3Rlci1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgW2Jvb2xdJGZuX0F0U3RhcnR1cCkgewogICAgJGZuX3RyaWdnZXJzID0gQCgpCiAgICBpZiAoJGZuX0F0U3RhcnR1cCkgeyAkZm5fdHJpZ2dlcnMgPSBAKE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwKSB9CiAgICBSZWdpc3Rlci1Ib3N0UnVuVGFzayAkZm5fTmFtZSAkZm5fQ29tbWFuZCAkZm5fdHJpZ2dlcnMgJGZhbHNlCn0KIyBUcnVlIHdoZW4gYSBwcm9jZXNzIGhvbGRzIHRoZSBydW5uZXIncyBtdXRleC4KZnVuY3Rpb24gVGVzdC1PcFJ1bm5lclJ1bm5pbmcgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blJ1bm5pbmcgJ0h5cGVyVicpIH0KIyBNYWtlcyB0aGUgcnVubmVyIHJlYWR5OiB0aGUgZm9sZGVyLCB0aGUgcGlubmVkIHJ1bm5lciBmaWxlIGFuZCB0aGUgc3RlcHMgZmlsZSwgYW5kIHRoZSB0YXNrLiBSZXR1cm5zICcnIHdoZW4gaXQgaXMsIGVsc2UgdGhlCiMgcmVhc29uIHRoZSBydW5uZXIgY2Fubm90IGJlIHVzZWQ6IGFsbF9zaWduZWQsIGZvbGRlcl9hY2wsIGZpbGVzX2NoYW5nZWQgb3Igbm90X2FybWVkLiBJdCBuZXZlciBzdGFydHMgdGhlIHJ1bm5lci4KZnVuY3Rpb24gSW5zdGFsbC1PcFJ1bm5lcihbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyByZXR1cm4gJ2FsbF9zaWduZWQnIH0KICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJGZuX1J1blRleHQpIC1uZSAkZm5fUnVuU2hhIC1vciAoJGZuX1N0ZXBzVGV4dCAtbmUgJycgLWFuZCAoR2V0LVNoYTI1NlRleHQgJGZuX1N0ZXBzVGV4dCkgLW5lICRmbl9TdGVwc1NoYSkpIHsgcmV0dXJuICdmaWxlc19jaGFuZ2VkJyB9CiAgICB0cnkgewogICAgICAgICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctUnVubmVyRm9sZGVyOyAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUgfQogICAgICAgIGlmICgkZm5fc3RhdGUgLW5lICdvaycpIHsgcmV0dXJuICdmb2xkZXJfYWNsJyB9CiAgICAgICAgV3JpdGUtUnVubmVyRmlsZSAoJ2h2cnVuLScgKyAkZm5fUnVuU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgICAgIGlmICgkZm5fU3RlcHNUZXh0IC1uZSAnJykgeyBXcml0ZS1SdW5uZXJGaWxlICgkZm5fU3RlcHNQcmVmaXggKyAnLXN0ZXBzLScgKyAkZm5fU3RlcHNTaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJykgJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEgfQogICAgICAgIFJlZ2lzdGVyLU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRmbl9SdW5TaGEgJycpICR0cnVlCiAgICB9IGNhdGNoIHsgcmV0dXJuICdub3RfYXJtZWQnIH0KICAgIHJldHVybiAnJwp9CiMgUnVucyB0aGUgcnVubmVyIHRhc2sgbm93LiBUaGUgcnVubmVyIGV4aXRzIGF0IG9uY2Ugd2hlbiBhbm90aGVyIHByb2Nlc3MgaG9sZHMgaXRzIG11dGV4LgpmdW5jdGlvbiBTdGFydC1PcFJ1bm5lciB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVJ1bm5lclRhc2tOYW1lKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFdhaXRzIHVwIHRvICRmbl9TZWNvbmRzIGZvciB0aGUgcnVubmVyIHRvIGFja25vd2xlZGdlIGFuIGVudHJ5IChpdCBzZXRzIGFja0F0KTsgdHJ1ZSB3aGVuIGl0IGRpZC4gQSBydW5uZXIgdGhhdCBpcyBmaW5pc2hpbmcgYXMgdGhlIGVudHJ5CiMgaXMgbWFkZSBkb2VzIG5vdCBzZWUgaXQsIHNvIHdoaWxlIG5vbmUgcnVucyB0aGUgdGFzayBpcyBzdGFydGVkIGFnYWluLgpmdW5jdGlvbiBXYWl0LU9wQWNrKFtzdHJpbmddJGZuX09wSWQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl9uZXh0KSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU9wUnVubmVyUnVubmluZykpIHsgJG51bGwgPSBTdGFydC1PcFJ1bm5lciB9CiAgICAgICAgICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyAyNTAKICAgIH0KfQojIFRoZSBzdGFydCBoYW5kc2hha2UgYWZ0ZXIgdGhlIGpvdXJuYWwgZW50cnkgZXhpc3RzIChjb250cmFjdCA2LjQpOiBhcm0gdGhlIHJ1bm5lciwgc3RhcnQgaXQsIHdhaXQgMTUgc2Vjb25kcyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBXaGVuIGl0IG5ldmVyIGNvbWVzIGFuZCB0aGUgcnVubmVyIGlzIG5vdCBydW5uaW5nLCB0aGUgc2NyaXB0IHJlbW92ZXMgaXRzIG93biBuZXZlci1hY2tub3dsZWRnZWQgZW50cnkgYW5kIGhvbGQKIyBhbmQgc2F5cyBzby4gUmV0dXJucyAnJyB3aGVuIHRoZSBvcGVyYXRpb24gaXMgc3RhcnRlZCwgZWxzZSB0aGUgcmVhc29uIChub3RoaW5nIHdhcyBzdGFydGVkKS4KZnVuY3Rpb24gU3RhcnQtT3BXaXRoUnVubmVyKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl93aHkgPSBJbnN0YWxsLU9wUnVubmVyICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICBpZiAoJGZuX3doeSAtZXEgJycpIHsKICAgICAgICBpZiAoLW5vdCAoU3RhcnQtT3BSdW5uZXIpKSB7ICRmbl93aHkgPSAnbm90X2FybWVkJyB9IGVsc2VpZiAoV2FpdC1PcEFjayAkZm5fT3BJZCAxNSkgeyByZXR1cm4gJycgfSBlbHNlIHsgJGZuX3doeSA9ICdub19hY2snIH0KICAgIH0KICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJycgfQogICAgICAgIGlmIChUZXN0LU9wUnVubmVyUnVubmluZykgeyByZXR1cm4gJycgfQogICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgUmVtb3ZlLUhvc3RIb2xkICRmbl9PcElkCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX3doeQp9CiMgVGhlIHN0YXJ0IGJvZHkgb2YgZXZlcnkgb3BlcmF0aW9uLXN0YXJ0aW5nIGFjdGlvbiAoY29udHJhY3QgNi40IGFuZCA3LjEpLCBzbyBubyBwYWNrYWdlIGNvcGllcyBpdC4gQ2FsbCBpdCB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzOgojICAgV3JpdGUtUmVzdWx0ICR0cnVlIChTdGFydC1Idk9wZXJhdGlvbiAnY3JlYXRlJyAndm1fY3JlYXRlJyAoR2V0LVRleHQgJHAgJ29wSWQnKSAoR2V0LVByb3AgJHAgJ19ob2xkJykgJG51bGwgQCgnZGlzaycsICd2bScpICRmbl9wYXJhbXMgJGZuX3N0ZXBzICdOb3RoaW5nIGhhcyBiZWVuIGNyZWF0ZWQgeWV0LicgJGZuX0h2UnVuVGV4dCAkZm5fSHZSdW5TaGEgJGZuX0h2U3RlcHNQcmVmaXggJGZuX0h2U3RlcHNUZXh0ICRmbl9IdlN0ZXBzU2hhKSAkbnVsbCAkbnVsbAojICRmbl9WbSBpcyB0aGUgVk0gb2JqZWN0IHRoZSBvcGVyYXRpb24gbmFtZXMsIG9yICRudWxsLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mIHtuYW1lLCB0aXRsZSwgd3JpdGluZywgYXRvbWljLCBvbkZhaWwsIHJvbGxiYWNrfS4gVGhlIGJvZHkgaGFzCiMgZG9uZSBpdHMgY2hlY2tzIChzcGFjZSwgbmFtZXMsIGJ1c3kpIGJlZm9yZSB0aGlzIGNhbGwgYW5kIHJlZnVzZXMgd2l0aCBhIGNvZGUgb2YgdGhlIGNvbnRyYWN0J3MgNy4xIGxpc3QsIHNvIHRoZSByZWNvcmQgc2V0dGxlcyAibm90CiMgc3RhcnRlZCIuIFRoZSBib2R5IHBhc3NlcyB0aGUgcmVxdWVzdCdzIG9wSWQgYW5kIF9ob2xkIChhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHApLiBUaGlzIGZ1bmN0aW9uIHdyaXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnksIGFybXMgYW5kIHN0YXJ0cyB0aGUgcnVubmVyIGFuZCB3YWl0cyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBUaGUgc2FtZSBvcElkIGEgc2Vjb25kIHRpbWUgY2hhbmdlcyBub3RoaW5nIGFuZCBhbnN3ZXJzIGFscmVhZHlTdGFydGVkLiBJdCByZXR1cm5zIHRoZSBzdGFydCByZXN1bHQKIyB7b3BJZCwgam9iSWQsIHN0YXRlLCByZXZpc2lvbiwgZXBvY2gsIGFscmVhZHlTdGFydGVkfTsgdGhlIHJ1bm5lciBzdGFydHMgdGhlIFZNTVMgam9iLCBzbyBqb2JJZCBpcyBudWxsIGhlcmUuCmZ1bmN0aW9uIFN0YXJ0LUh2T3BlcmF0aW9uKFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX0FjdGlvbiwgW3N0cmluZ10kZm5fT3BJZFRleHQsICRmbl9MaW1pdHMsICRmbl9WbSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX29wSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX09wSWRUZXh0CiAgICBpZiAoJGZuX29wSWQgLWVxICcnKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgcmVxdWVzdCBkb2VzIG5vdCBjYXJyeSB0aGUgb3BlcmF0aW9uJydzIElELicgfQogICAgJGZuX3ZtSWQgPSAnJwogICAgJGZuX3ZtTmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9WbSkgeyAkZm5fdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQ7ICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lIH0KICAgICRmbl9tYWRlID0gTmV3LU9wSm91cm5hbCAkZm5fb3BJZCAkZm5fS2luZCAkZm5fQWN0aW9uICRmbl92bUlkICRmbl92bU5hbWUgJGZuX1BhcnRzICRmbl9QYXJhbXMgJGZuX1N0ZXBzICRmbl9TdGVwc1NoYSAkZm5fUnVuU2hhICRmbl9MaW1pdHMgJGZuX1NhZmVUZXh0CiAgICAkZm5fYWdhaW4gPSAoLW5vdCAkZm5fbWFkZS5jcmVhdGVkKQogICAgaWYgKC1ub3QgJGZuX2FnYWluKSB7CiAgICAgICAgJGZuX3doeSA9IFN0YXJ0LU9wV2l0aFJ1bm5lciAkZm5fb3BJZCAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3J1bm5lcl91bmF2YWlsYWJsZScgKCdUaGUgSHlwZXItViBydW5uZXIgY291bGQgbm90IGJlIHN0YXJ0ZWQgb24gdGhpcyBjb21wdXRlciAoJyArICRmbl93aHkgKyAnKSwgc28gbm90aGluZyB3YXMgc3RhcnRlZC4nKSB9CiAgICB9CiAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fb3BJZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyAkZm5fZSA9ICRmbl9tYWRlLmVudHJ5IH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIG9wSWQgPSAkZm5fb3BJZAogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgcmV2aXNpb24gPSBbaW50XShHZXQtUHJvcCAkZm5fZSAncmV2aXNpb24nKQogICAgICAgIGVwb2NoID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ2Vwb2NoJykKICAgICAgICBhbHJlYWR5U3RhcnRlZCA9ICRmbl9hZ2FpbgogICAgfQp9CiMgV2hhdCB0aGUgcnVubmVyIGxvb2tzIGxpa2Ugbm93LCBmb3Igb3Bfc3RhdHVzIGFuZCBydW5uZXJfcmVwYWlyOiB7YXJtZWQsIGZvbGRlck9rLCB0YXNrUHJlc2VudCwgdGFza0VuYWJsZWQsIGZpbGVzT2ssIHJ1bm5pbmcsIHBpZCwKIyBodnJ1blNoYSwgam91cm5hbFZlcnNpb24sIHJlYXNvbn0uICRmbl9PcGVuIGlzIHdoZXRoZXIgYW4gZW50cnkgaXMgd2FpdGluZyBmb3IgdGhlIHJ1bm5lci4KZnVuY3Rpb24gR2V0LU9wUnVubmVyU3RhdGUoW2Jvb2xdJGZuX09wZW4pIHsKICAgICRmbl9mb2xkZXIgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKQogICAgJGZuX3ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgJGZuX2VuYWJsZWQgPSAoJGZuX3ByZXNlbnQgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSkKICAgICRmbl9zaGEgPSAkbnVsbAogICAgJGZuX2ZpbGVzT2sgPSAkZmFsc2UKICAgIGlmICgkZm5fcHJlc2VudCAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEpIHsKICAgICAgICAkZm5fbSA9IFtyZWdleF06Ok1hdGNoKFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMsICJIdlJ1blNoYT0nKFswLTlhLWZdezY0fSknIikKICAgICAgICBpZiAoJGZuX20uU3VjY2VzcykgewogICAgICAgICAgICAkZm5fc2hhID0gJGZuX20uR3JvdXBzWzFdLlZhbHVlCiAgICAgICAgICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChHZXQtUnVubmVyRm9sZGVyKSAoJ2h2cnVuLScgKyAkZm5fc2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykKICAgICAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2ZpbGUgLVBhdGhUeXBlIExlYWYpIHsKICAgICAgICAgICAgICAgICRmbl9maWxlc09rID0gKChHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX2ZpbGUsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpKSAtZXEgJGZuX3NoYSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9ydW5uaW5nID0gVGVzdC1PcFJ1bm5lclJ1bm5pbmcKICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gUmVhZC1PcEpzb24gJycgJ1J1bm5lcicgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX3Byb2NJZCA9ICRudWxsCiAgICBpZiAoJGZuX3J1bm5pbmcgLWFuZCAkbnVsbCAtbmUgJGZuX2luZm8pIHsgJGZuX3Byb2NJZCA9IEdldC1Qcm9wICRmbl9pbmZvICdwaWQnIH0KICAgICRmbl9yZWFzb24gPSAkbnVsbAogICAgaWYgKCRmbl9mb2xkZXIgLWVxICdhY2wnKSB7ICRmbl9yZWFzb24gPSAnZm9sZGVyX2FjbCcgfQogICAgZWxzZWlmICgkZm5fZm9sZGVyIC1lcSAnbWlzc2luZycgLW9yIC1ub3QgJGZuX3ByZXNlbnQpIHsgJGZuX3JlYXNvbiA9ICdub3RfYXJtZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZW5hYmxlZCkgeyAkZm5fcmVhc29uID0gJ3Rhc2tfZGlzYWJsZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZmlsZXNPaykgeyAkZm5fcmVhc29uID0gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIGVsc2VpZiAoJGZuX09wZW4gLWFuZCAtbm90ICRmbl9ydW5uaW5nKSB7ICRmbl9yZWFzb24gPSAncnVubmVyX2RlYWQnIH0KICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7ICRmbl9yZWFzb24gPSAnYWxsX3NpZ25lZCcgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgYXJtZWQgPSAoJGZuX2ZvbGRlciAtbmUgJ21pc3NpbmcnIC1hbmQgJGZuX3ByZXNlbnQpCiAgICAgICAgZm9sZGVyT2sgPSAoJGZuX2ZvbGRlciAtZXEgJ29rJykKICAgICAgICB0YXNrUHJlc2VudCA9ICRmbl9wcmVzZW50CiAgICAgICAgdGFza0VuYWJsZWQgPSAkZm5fZW5hYmxlZAogICAgICAgIGZpbGVzT2sgPSAkZm5fZmlsZXNPawogICAgICAgIHJ1bm5pbmcgPSAkZm5fcnVubmluZwogICAgICAgIHBpZCA9ICRmbl9wcm9jSWQKICAgICAgICBodnJ1blNoYSA9ICRmbl9zaGEKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICByZWFzb24gPSAkZm5fcmVhc29uCiAgICB9Cn0KCiMgV2hhdCBhIGd1ZXN0IHdyaXRlcyBpcyB1bnRydXN0ZWQgKEFEUi0wMTA0KTogdGV4dCBmcm9tIGEgZ3Vlc3QgaXMgY3V0IGFuZCBzdHJpcHBlZCwgYW5kIHRoZSBPUyBoaW50IGlzIGEgaGludCBvbmx5LgojIFRleHQgdGhhdCBjYW1lIGZyb20gYSBndWVzdCBvciBmcm9tIEh5cGVyLVYncyBvd24gd29yZHM6IGF0IG1vc3QgJGZuX01heCBjaGFyYWN0ZXJzLCBubyBjb250cm9sIGNoYXJhY3RlcnMuCmZ1bmN0aW9uIENvbnZlcnRUby1HdWVzdFRleHQoJGZuX3YsIFtpbnRdJGZuX01heCkgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3NiID0gTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5TdHJpbmdCdWlsZGVyCiAgICBmb3JlYWNoICgkZm5fY2ggaW4gKFtzdHJpbmddJGZuX3YpLlRvQ2hhckFycmF5KCkpIHsKICAgICAgICBpZiAoW2NoYXJdOjpJc0NvbnRyb2woJGZuX2NoKSAtb3IgW2NoYXJdOjpJc1N1cnJvZ2F0ZSgkZm5fY2gpKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3NiLkxlbmd0aCAtZ2UgJGZuX01heCkgeyBicmVhayB9CiAgICAgICAgW3ZvaWRdJGZuX3NiLkFwcGVuZCgkZm5fY2gpCiAgICB9CiAgICByZXR1cm4gJGZuX3NiLlRvU3RyaW5nKCkuVHJpbSgpCn0KCiMgVGhlIGd1ZXN0J3Mga2V5LXZhbHVlIGl0ZW1zIGFzIHtDb250YWN0LCBJbnRyaW5zaWMsIEd1ZXN0fTogbmFtZXMgdG8gZGF0YSwgYXQgbW9zdCA2NCBpdGVtcyBlYWNoLCBlYWNoIHZhbHVlIGN1dCBhdCAyNTYKIyBjaGFyYWN0ZXJzLiBDb250YWN0IGlzIHRydWUgb25seSB3aGVuIHRoZSBLZXktVmFsdWUgUGFpciBFeGNoYW5nZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIGlzIE9LOyBvdGhlcndpc2UgYm90aCBsaXN0cyBhcmUgZW1wdHkuCmZ1bmN0aW9uIEdldC1HdWVzdEt2cCgkZm5fVm0pIHsKICAgICRmbl9vdXQgPSBAeyBDb250YWN0ID0gJGZhbHNlOyBJbnRyaW5zaWMgPSBAe307IEd1ZXN0ID0gQHt9IH0KICAgICRmbl9zdmMgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKSAtY2VxICdLZXktVmFsdWUgUGFpciBFeGNoYW5nZScgfSkKICAgIGlmICgkZm5fc3ZjLkNvdW50IC1uZSAxIC1vciAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9zdmNbMF0uUHJpbWFyeU9wZXJhdGlvbmFsU3RhdHVzKSAtbmUgJ29rJykgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fbnMgPSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQpCiAgICAkZm5fY3MgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICRmbl9ucyAtQ2xhc3NOYW1lIE1zdm1fQ29tcHV0ZXJTeXN0ZW0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWNlcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9jcy5Db3VudCAtbmUgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fa3ZwID0gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fY3NbMF0gLVJlc3VsdENsYXNzTmFtZSBNc3ZtX0t2cEV4Y2hhbmdlQ29tcG9uZW50KQogICAgaWYgKCRmbl9rdnAuQ291bnQgLWx0IDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX291dC5Db250YWN0ID0gJHRydWUKICAgIGZvcmVhY2ggKCRmbl9wYWlyIGluIEAoQCgnR3Vlc3RJbnRyaW5zaWNFeGNoYW5nZUl0ZW1zJywgJ0ludHJpbnNpYycpLCBAKCdHdWVzdEV4Y2hhbmdlSXRlbXMnLCAnR3Vlc3QnKSkpIHsKICAgICAgICAkZm5fY291bnQgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX3htbCBpbiBAKCRmbl9rdnBbMF0uKCRmbl9wYWlyWzBdKSkpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5feG1sIC1vciAkZm5fY291bnQgLWdlIDY0KSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX2NvdW50KysKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9kID0gW3htbF0oW3N0cmluZ10kZm5feG1sKQogICAgICAgICAgICAgICAgJGZuX24gPSAnJwogICAgICAgICAgICAgICAgJGZuX3YgPSAnJwogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Byb3AgaW4gQCgkZm5fZC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ05hbWUnKSB7ICRmbl9uID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnRGF0YScpIHsgJGZuX3YgPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICB9CiAgICAgICAgICAgICAgICBpZiAoJGZuX24gLW5lICcnIC1hbmQgJGZuX24uTGVuZ3RoIC1sZSAyNTUpIHsgJGZuX291dFskZm5fcGFpclsxXV1bJGZuX25dID0gKENvbnZlcnRUby1HdWVzdFRleHQgJGZuX3YgMjU2KSB9CiAgICAgICAgICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX291dAp9CgojIHdpbmRvd3MsIGxpbnV4IG9yIHVua25vd246IGEgaGludCBmcm9tIHRoZSBndWVzdCdzIG93biBPUyBuYW1lLCBub3RoaW5nIG1vcmUuIE91dCBvZiBjb250YWN0LCBpdCBpcyB1bmtub3duLgpmdW5jdGlvbiBHZXQtR3Vlc3RPc0hpbnQoJGZuX0t2cCkgewogICAgaWYgKC1ub3QgJGZuX0t2cC5Db250YWN0KSB7IHJldHVybiAndW5rbm93bicgfQogICAgJGZuX25hbWUgPSAnJwogICAgaWYgKCRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdPU05hbWUnKSkgeyAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX0t2cC5JbnRyaW5zaWNbJ09TTmFtZSddIH0KICAgIGlmICgkZm5fbmFtZS5TdGFydHNXaXRoKCdXaW5kb3dzJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdQcm9kdWN0VHlwZScpKSB7IHJldHVybiAnd2luZG93cycgfQogICAgaWYgKCRmbl9uYW1lIC1uZSAnJykgeyByZXR1cm4gJ2xpbnV4JyB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KCiMgVGhlIHJ1bm5lciBoYXMgbm9ib2R5IHRvIGFuc3dlci4gVGhlc2UgdHdvIHJlcGxhY2UgaHZsaWInczogYSByZWZ1c2FsIGluc2lkZSBhIGZ1bmN0aW9uIGl0IGNhbGxzIGlzIGFuIGV4Y2VwdGlvbiB0aGF0IHRoZSBsb29wCiMgY2F0Y2hlcywgd2l0aCBpdHMgY29kZSBhbmQgdGV4dCBrZXB0OyBhbmQgYSByZXN1bHQgaXMgbmV2ZXIgcHJpbnRlZC4KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRvaywgJGRhdGEsICRjb2RlLCAkbWVzc2FnZSkgeyB9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkY29kZSwgJG1lc3NhZ2UpIHsgdGhyb3cgKCdFQVNZUk1NLVNUT1A6JyArIFtzdHJpbmddJGNvZGUgKyAnOicgKyBbc3RyaW5nXSRtZXNzYWdlKSB9CgojIFRoZSBIeXBlci1WIHJ1bm5lciAoQURSLTAwOTkgc2VjdGlvbiAxYi41LCBkb2NzL25vdGVzL2h5cGVydi1zYWZldHktY29udHJhY3QubWQpLiBJdCBydW5zIG9uIHRoZSBob3N0LCBhcyBTWVNURU0sIGZyb20gYSBzY2hlZHVsZWQgdGFzaywgYW5kCiMgaXQgb25seSB3YXRjaGVzOiBpdCBzdGFydHMgYSBzdGVwLCB3cml0ZXMgdGhlIGpvYidzIElELCBhbmQgcmVhZHMgdGhlIGpvYiBieSBJRC4gQW55dGhpbmcgdGhhdCB0YWtlcyB0aW1lIHJ1bnMgaW4gYSB3b3JrIHRhc2suCiMKIyBSdWxlcyBpdCBrZWVwcywgYW5kIHRoZSBwcm9vZnMgdGhhdCBzaG93IHRoZW0gKHNjcmlwdHMvY2kvdGVzdC1oeXBlcnYtcnVubmVyLnBzMSk6CiMgICAqIEEgYm9vdCBpcyBhbiBpbnRlcnJ1cHRpb24uIFRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgYWZ0ZXIgb25lLgojICAgKiBBIHJ1bm5lciB0aGF0IGZvdW5kIGFuIGVudHJ5IGl0cyBwcmVkZWNlc3NvciBoYWQgYWNrbm93bGVkZ2VkLCBiZXR3ZWVuIHN0ZXBzLCBtYXJrcyBpdCBpbnRlcnJ1cHRlZCBhbmQgc3RhcnRzIG5vdGhpbmcuCiMgICAqIEEgam9iIHRoYXQgdmFuaXNoZWQsIG9yIGVuZGVkIHdoaWxlIG5vIHJ1bm5lciB3YXRjaGVkLCBpcyBuZXZlciAiZG9uZSI6IHRoZSBzdGVwIGlzIGludGVycnVwdGVkLgojICAgKiBBIHdyaXRpbmcgc3RlcCBpcyBkb25lIG9ubHkgd2hlbiB0aGlzIHJ1bm5lciBzYXcgaXRzIGpvYiBhdCBKb2JTdGF0ZSA3IHdpdGggRXJyb3JDb2RlIDAuCiMgICAqIFRoZSBydW5uZXIgbmV2ZXIgY2FuY2VscyBhIGpvYiwgYW5kIG5ldmVyIG1vdmVzIGFuIGVudHJ5IG91dCBvZiBpbnRlcnJ1cHRlZDogb25seSBvcF9yZXN1bWUgYW5kIG9wX3JvbGxiYWNrIGRvLgojCiMgVGhpcyBmaWxlIGhvbGRzIGZ1bmN0aW9uIGRlZmluaXRpb25zIG9ubHkuIGdlbi5zaCBwdXRzIGh2bGliJ3MgZnVuY3Rpb25zIGluIGZyb250IG9mIGl0IGFuZCBvbmUgbGluZSBhZnRlciBpdCwgYW5kIHRoZSB3aG9sZSB0ZXh0IGlzCiMgcGlubmVkIGJ5IFNIQS0yNTYgaW4gdGhlIHRhc2sncyBjb21tYW5kLiBDYWxscyB0byB0aGUgZnVuY3Rpb25zIG9mIGEgc3RlcHMgZmlsZSBnbyB0aHJvdWdoIEludm9rZS1TdGVwRnVuY3Rpb24uCiMKIyBUaGUgc3RlcHMgZmlsZSBvZiBhIHBhY2thZ2UgKDxwYWNrYWdlPi1zdGVwcy08c2hhOD4ucHNtMSkgZGVmaW5lcywgZm9yIGEgc2VxdWVuY2Ugb2Yga2luZCBLIGFuZCBhIHN0ZXAgTiAobmFtZXMgYXMgaW4gY29udHJhY3Qgc2VjdGlvbiA2LjYpOgojICAgSW52b2tlLVN0ZXAtSy1OICAkRSAkU3RlcCAgICAgc3RhcnRzIHRoZSBzdGVwLiBSZXR1cm5zIHtza2lwLCBkb25lLCBqb2JJZCwgam9iS2luZCwgd29ya307IGEgcmVmdXNhbCBpcyBTdG9wLVdpdGguCiMgICBUZXN0LVN0ZXAtSy1OICAgICRFICRTdGVwICAgICBzYXlzICdkb25lJywgJ3J1bm5pbmcnLCAnZmFpbGVkJyBvciAnbm90ZG9uZScgd2l0aG91dCBjaGFuZ2luZyBhbnl0aGluZzogaXQgY2hlY2tzIHRoZSBlZmZlY3QuCiMgICBGaW5kLVN0ZXAtSy1OICAgICRFICRTdGVwICAgICB0aGUgSUQgb2YgdGhlIHN0ZXAncyBvd24gam9iIHdoZW4gdGhlIGpvdXJuYWwgbG9zdCBpdCAoYSBSZXN1bWUgb2YgYSBzdGVwIHRoYXQgaGFkIHN0YXJ0ZWQgb25lKSwgb3IgJG51bGwuCiMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgVGhlIHJ1bm5lciB0aGVuIHdhdGNoZXMgdGhhdCBqb2IgYnkgaXRzIElEIGluc3RlYWQgb2Ygc3RhcnRpbmcgdGhlIHN0ZXAgYWdhaW4gKEZpbmQtTWlncmF0aW9uSm9iLCBodmxpYikuCiMgICBHZXQtUHJvZ3Jlc3MtSy1OICRFICRTdGVwICAgICBmb3IgYW4gYXdhaXQgc3RlcDoge2J5dGVzLCB0b3RhbH0gb2Ygd2hhdCBoYXMgYXJyaXZlZCBzbyBmYXI7IGdyb3d0aCBpcyBwcm9ncmVzcyBhbmQga2VlcHMgdGhlIGhvbGQgbGl2ZS4KIyAgIFVuZG8tPHJvbGxiYWNrPiAgJEUgJFN0ZXAgJElkcyAgd2hhdCBhIHN0ZXAncyByb2xsYmFjayBuYW1lIHNheXM7IElkcyBpcyB0aGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcy4KIyAgIFdvcmstSy1OICAgICAgICAgJEUgJFN0ZXAgICAgIHRoZSBsb25nIHBhcnQsIHJ1biBpbiBhIHdvcmsgdGFzay4gUmV0dXJucyBhIGhhc2h0YWJsZSBvZiByZXN1bHRzLgojICAgR2V0LVNhZmUtSyAgICAgICAkRSAgICAgICAgICAge2NvZGUsIHRleHR9OiB3aGVyZSB0aGUgb3BlcmF0aW9uIGlzIHNhZmVseSBwYXVzZWQsIGluIHBsYWluIEVuZ2xpc2guCiMKIyBBbiBhd2FpdCBzdGVwIChhIHN0ZXAgZGVmaW5lZCB3aXRoIGF3YWl0LCBBRFItMDExNSBzZWN0aW9uIDEuMjogdGhlIHJlY2VpdmUgaGFsZiBvZiBhIG1vdmUgYmV0d2VlbiB0d28gaG9zdHMpIHN0YXJ0cyBubyBqb2IgYW5kIG5vCiMgd29yay4gSXRzIEludm9rZSBmdW5jdGlvbiBpcyBvcHRpb25hbDsgdGhlIHJ1bm5lciBhc2tzIGl0cyBUZXN0IGZ1bmN0aW9uIGV2ZXJ5IHBhc3MgdW50aWwgaXQgc2F5cyBkb25lIChvciBmYWlsZWQpLCBhbmQgcmVhZHMgaXRzCiMgR2V0LVByb2dyZXNzIGZ1bmN0aW9uIGZvciBncm93dGguIE5vdGhpbmcgZW5kcyB0aGUgd2FpdCBidXQgaXRzIGVmZmVjdCwgYSBmYWlsdXJlLCBvcF9wYWlyX2VuZCAodGhlIHNlcnZlcidzIHJlbGVhc2UsIG9wcy9zcmMvbGliLnR4dCksCiMgYSBib290IG9yIGEgc3RvcHBlZCBydW5uZXIgKGludGVycnVwdGVkLCBhcyBmb3IgYW55IHN0ZXApLgoKZnVuY3Rpb24gR2V0LVJ1bm5lclNlY29uZHMgeyByZXR1cm4gNSB9CgojIC0tLS0gY2FsbGluZyBhIGZ1bmN0aW9uIG9mIGEgc3RlcHMgZmlsZSBieSBuYW1lIC0tLS0KZnVuY3Rpb24gSW52b2tlLVN0ZXBGdW5jdGlvbihbc3RyaW5nXSROYW1lLCAkRSwgJFN0ZXAsICRFeHRyYSkgewogICAgJGNtZCA9IEdldC1Db21tYW5kIC1OYW1lICROYW1lIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkY21kKSB7IHJldHVybiAkbnVsbCB9CiAgICAkb3V0ID0gQCgkY21kLlNjcmlwdEJsb2NrLkludm9rZSgkRSwgJFN0ZXAsICRFeHRyYSkpCiAgICBpZiAoJG91dC5Db3VudCAtZXEgMCkgeyByZXR1cm4gJG51bGwgfQogICAgJGxhc3QgPSAkb3V0WyRvdXQuQ291bnQgLSAxXQogICAgIyBhIGhhc2h0YWJsZSBvciBhIHN0cmluZyBjb21lcyBiYWNrIHdyYXBwZWQ7IGEgW3BzY3VzdG9tb2JqZWN0XSBtdXN0IHN0YXkgYXMgaXQgaXMgKGl0cyBCYXNlT2JqZWN0IGhhcyBubyBwcm9wZXJ0aWVzKQogICAgaWYgKCRsYXN0IC1pcyBbU3lzdGVtLk1hbmFnZW1lbnQuQXV0b21hdGlvbi5QU09iamVjdF0pIHsKICAgICAgICAkYmFzZSA9ICRsYXN0LnBzb2JqZWN0LkJhc2VPYmplY3QKICAgICAgICBpZiAoJGJhc2UgLWlzbm90IFtTeXN0ZW0uTWFuYWdlbWVudC5BdXRvbWF0aW9uLlBTQ3VzdG9tT2JqZWN0XSkgeyByZXR1cm4gJGJhc2UgfQogICAgfQogICAgcmV0dXJuICRsYXN0Cn0KZnVuY3Rpb24gVGVzdC1TdGVwRnVuY3Rpb24oW3N0cmluZ10kTmFtZSkgewogICAgcmV0dXJuICgkbnVsbCAtbmUgKEdldC1Db21tYW5kIC1OYW1lICROYW1lIC1Db21tYW5kVHlwZSBGdW5jdGlvbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpCn0KIyB7Y29kZSwgbWVzc2FnZX0gb2YgYW4gZXhjZXB0aW9uIHJhaXNlZCBieSBTdG9wLVdpdGggKGl0IHdyYXBzIHRocm91Z2ggSW52b2tlIGludG8gb3RoZXIgZXhjZXB0aW9ucyksIG9yIGEgZ2VuZXJpYyBvbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1TdG9wRXJyb3IoJEVycikgewogICAgJHRleHQgPSAnJwogICAgJGV4ID0gJEVyci5FeGNlcHRpb24KICAgIHdoaWxlICgkbnVsbCAtbmUgJGV4KSB7ICR0ZXh0ICs9ICcgJyArICRleC5NZXNzYWdlOyAkZXggPSAkZXguSW5uZXJFeGNlcHRpb24gfQogICAgJG0gPSBbcmVnZXhdOjpNYXRjaCgkdGV4dCwgJ0VBU1lSTU0tU1RPUDooW2Etel1bYS16MC05X117MCwzOX0pOihbXiJdKiknKQogICAgaWYgKCRtLlN1Y2Nlc3MpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJG0uR3JvdXBzWzFdLlZhbHVlOyBtZXNzYWdlID0gJG0uR3JvdXBzWzJdLlZhbHVlLlRyaW0oKSB9IH0KICAgICRtc2cgPSBbc3RyaW5nXSRFcnIuRXhjZXB0aW9uLk1lc3NhZ2UKICAgICMgQW4gYWRkcmVzcyBpbiBhbiBlcnJvciBvZiBhIGNtZGxldCBpcyBuZXZlciBzaG93biAoYSBkb3dubG9hZCdzIHNvdXJjZSBtYXkgY2FycnkgYSB0b2tlbik6IGFueSBvbmUgaXMgcmVwbGFjZWQgYmVmb3JlIHRoZSB0ZXh0IGlzIGtlcHQuCiAgICAkbXNnID0gW3JlZ2V4XTo6UmVwbGFjZSgkbXNnLCAnKD9pKVxiW2Etel1bYS16MC05Ky4tXXsxLDl9Oi8vXFMrJywgJyhhZGRyZXNzIGhpZGRlbiknKQogICAgaWYgKCRtc2cuTGVuZ3RoIC1ndCA0MDApIHsgJG1zZyA9ICRtc2cuU3Vic3RyaW5nKDAsIDQwMCkgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ2NvbW1hbmRfZmFpbGVkJzsgbWVzc2FnZSA9ICRtc2cgfQp9CmZ1bmN0aW9uIEdldC1TdGVwc01vZHVsZVBhdGgoJEUpIHsKICAgICRzaGEgPSBbc3RyaW5nXSRFLnN0ZXBzU2hhCiAgICBpZiAoJHNoYS5MZW5ndGggLWx0IDgpIHsgcmV0dXJuICRudWxsIH0KICAgICR0YWlsID0gJy1zdGVwcy0nICsgJHNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzbTEnCiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoIChHZXQtUnVubmVyRm9sZGVyKSAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGYuTmFtZS5FbmRzV2l0aCgkdGFpbCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgeyByZXR1cm4gJGYuRnVsbE5hbWUgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KIyBMb2FkcyB0aGUgc3RlcHMgZmlsZSBhbiBlbnRyeSBydW5zIG9uLCBhZnRlciBpdHMgU0hBLTI1NiBtYXRjaGVkIHRoZSBlbnRyeSdzLiAkZmFsc2Ugd2hlbiBpdCBpcyBub3QgdGhlcmUgb3Igd2FzIGNoYW5nZWQuCmZ1bmN0aW9uIEltcG9ydC1TdGVwc0ZvcigkRSkgewogICAgJHBhdGggPSBHZXQtU3RlcHNNb2R1bGVQYXRoICRFCiAgICBpZiAoJG51bGwgLWVxICRwYXRoKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHRleHQgPSBbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQogICAgaWYgKChHZXQtU2hhMjU2VGV4dCAkdGV4dCkgLW5lIFtzdHJpbmddJEUuc3RlcHNTaGEpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBJbXBvcnQtTW9kdWxlIC1OYW1lICRwYXRoIC1Gb3JjZSAtR2xvYmFsIC1EaXNhYmxlTmFtZUNoZWNraW5nCiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIGVudHJ5IGNoYW5nZXMgKGV2ZXJ5IG9uZSBpcyByZWFkIGFnYWluIHVuZGVyIHRoZSBtdXRleCwgc28gYSByZXF1ZXN0IHRoYXQgY2FtZSBpbiBtZWFud2hpbGUgaXMgbmV2ZXIgb3ZlcndyaXR0ZW4pIC0tLS0KZnVuY3Rpb24gR2V0LUVudHJ5T3BlbigkRSkgeyByZXR1cm4gKFtzdHJpbmddJEUuc3RhdGUgLWVxICdzdGFydGluZycgLW9yIFtzdHJpbmddJEUuc3RhdGUgLWVxICdydW5uaW5nJykgfQpmdW5jdGlvbiBVcGRhdGUtRW50cnlQZXJjZW50KCRFKSB7CiAgICAkc3RlcHMgPSBAKCRFLnN0ZXBzKQogICAgaWYgKCRzdGVwcy5Db3VudCAtZXEgMCkgeyByZXR1cm4gfQogICAgJHN1bSA9IDAKICAgIGZvcmVhY2ggKCRzIGluICRzdGVwcykgewogICAgICAgIGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnZG9uZScgLW9yIFtzdHJpbmddJHMuc3RhdGUgLWVxICdza2lwcGVkJykgeyAkc3VtICs9IDEwMCB9IGVsc2VpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB7ICRzdW0gKz0gW2ludF0kcy5wZXJjZW50IH0KICAgIH0KICAgIFNldC1Qcm9wICRFICdwZXJjZW50JyAoW2ludF1bbWF0aF06OkZsb29yKCRzdW0gLyAkc3RlcHMuQ291bnQpKQp9CmZ1bmN0aW9uIFNldC1FbnRyeVNhZmUoJEUsICRTYWZlKSB7CiAgICBpZiAoJG51bGwgLWVxICRTYWZlKSB7IHJldHVybiB9CiAgICBTZXQtUHJvcCAkRSAnc2FmZVN0YXRlJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSBbc3RyaW5nXSRTYWZlLmNvZGU7IHRleHQgPSBbc3RyaW5nXSRTYWZlLnRleHQgfSkKfQpmdW5jdGlvbiBHZXQtRGVmYXVsdFNhZmUoJEUsICRTdGVwKSB7CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7CiAgICAgICAgY29kZSA9IChbc3RyaW5nXSRFLmtpbmQgKyAnLicgKyBbc3RyaW5nXSRTdGVwLm5hbWUpCiAgICAgICAgdGV4dCA9ICgnVGhlIG9wZXJhdGlvbiBpcyBwYXVzZWQgYXQgdGhlIHN0ZXAgIicgKyBbc3RyaW5nXSRTdGVwLnRpdGxlICsgJyIuIFJlc3VtZSBjb250aW51ZXMgaXQ7IFJvbGwgYmFjayB1bmRvZXMgd2hhdCBpdCBkaWQuJykKICAgIH0KfQojIFRoZSBwbGFjZSB3aGVyZSB0aGUgb3BlcmF0aW9uIGlzIHNhZmVseSBwYXVzZWQgbm93LCBmcm9tIHRoZSBzdGVwcyBmaWxlIHdoZW4gaXQgc2F5cywgZWxzZSBnZW5lcmljLgpmdW5jdGlvbiBVcGRhdGUtRW50cnlTYWZlKCRFLCAkU3RlcCkgewogICAgJHNhZmUgPSAkbnVsbAogICAgJG5hbWUgPSAnR2V0LVNhZmUtJyArIFtzdHJpbmddJEUua2luZAogICAgaWYgKFRlc3QtU3RlcEZ1bmN0aW9uICRuYW1lKSB7CiAgICAgICAgdHJ5IHsgJHNhZmUgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRuYW1lICRFICRTdGVwICRudWxsIH0gY2F0Y2ggeyAkc2FmZSA9ICRudWxsIH0KICAgIH0KICAgIGlmICgkbnVsbCAtZXEgJHNhZmUpIHsgJHNhZmUgPSBHZXQtRGVmYXVsdFNhZmUgJEUgJFN0ZXAgfQogICAgU2V0LUVudHJ5U2FmZSAkRSAkc2FmZQp9CiMgU2F2ZXMgdGhlIGVudHJ5IG9ubHkgaWYgaXQgaXMgc3RpbGwgdGhlIG9uZSB0aGlzIHBhc3MgcmVhZDogYSByZXF1ZXN0IChSZXN1bWUsIENsb3NlKSB0aGF0IGNoYW5nZWQgaXQgbWVhbndoaWxlIHdpbnMuICR0cnVlIHdoZW4gc2F2ZWQuCmZ1bmN0aW9uIFNhdmUtUnVubmVyRW50cnkoJEUsIFtib29sXSRQcm9ncmVzcykgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIGlmICgkbnVsbCAtZXEgJG5vdyAtb3IgW2ludF0kbm93LnJldmlzaW9uIC1uZSBbaW50XSRFLnJldmlzaW9uIC1vciBbaW50XSRub3cuZXBvY2ggLW5lIFtpbnRdJEUuZXBvY2gpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgU2V0LVByb3AgJEUgJ3J1bm5lcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwaWQgPSAkUElEOyBzdGFydGVkQXQgPSAoQ29udmVydFRvLVRpbWVUZXh0IChbU3lzdGVtLkRpYWdub3N0aWNzLlByb2Nlc3NdOjpHZXRDdXJyZW50UHJvY2VzcygpLlN0YXJ0VGltZSkpIH0pCiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICAgICAgaWYgKCRQcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRFLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgQW4gb3BlbiBlbnRyeSBlbmRlZCAoc3VjY2VlZGVkLCBmYWlsZWQsIGNhbmNlbGVkLCByb2xsZWRfYmFjayk6IGl0cyBlbmQgdGltZSwgYW5kIGl0cyBob2xkIGdvZXMuCmZ1bmN0aW9uIFNldC1FbnRyeUVuZGVkKCRFLCBbc3RyaW5nXSRTdGF0ZSkgewogICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAkU3RhdGUKICAgIFNldC1Qcm9wICRFICdlbmRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICBTZXQtUHJvcCAkRSAncGVyY2VudCcgJChpZiAoJFN0YXRlIC1lcSAnc3VjY2VlZGVkJykgeyAxMDAgfSBlbHNlIHsgW2ludF0kRS5wZXJjZW50IH0pCiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkbm93IC1hbmQgW2ludF0kbm93LmVwb2NoIC1lcSBbaW50XSRFLmVwb2NoIC1hbmQgW2ludF0kbm93LnJldmlzaW9uIC1lcSBbaW50XSRFLnJldmlzaW9uKSB7CiAgICAgICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgICAgICBSZW1vdmUtSG9zdEhvbGQgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyBUaGUgZW50cnkgaXMgaW50ZXJydXB0ZWQ6IHRoZSBydW5uZXIgc3RhcnRzIG5vdGhpbmcgbW9yZSBmb3IgaXQuIEl0cyBob2xkIGxhc3RzIHRvIHRoZSBjZWlsaW5nLCBub3QgdG8gYSBzdGFsbCAoY29udHJhY3QgMy4zKS4gVGhlCiMgc3RlcHMgdGhhdCB3ZXJlIHN0YXJ0aW5nIG9yIHJ1bm5pbmcgYXJlIGludGVycnVwdGVkIHRvby4gSXQgcmVhZHMgdGhlIGVudHJ5IGFnYWluIGZpcnN0LCBhbmQgbGVhdmVzIG9uZSBhIHJlcXVlc3QgaGFzIHRha2VuLgpmdW5jdGlvbiBTZXQtRW50cnlJbnRlcnJ1cHRlZChbc3RyaW5nXSRPcElkLCBbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRNZXNzYWdlKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJEUpKSB7IHJldHVybiB9CiAgICAgICAgIyBUaGUgc3RlcHMgZmlsZSBzYXlzIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZDsgd2l0aG91dCBpdCB0aGUgdGV4dCBpcyBnZW5lcmljLgogICAgICAgIHRyeSB7ICRudWxsID0gSW1wb3J0LVN0ZXBzRm9yICRFIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICBmb3JlYWNoICgkcyBpbiBAKCRFLnN0ZXBzKSkgewogICAgICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB7CiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkcyAnc3RhdGUnICdpbnRlcnJ1cHRlZCcKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9KQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgIFNldC1Qcm9wICRFICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9KQogICAgICAgIFNldC1Qcm9wICRFICdsYXN0UHJvZ3Jlc3NBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7IGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSB7IFVwZGF0ZS1FbnRyeVNhZmUgJEUgJHM7IGJyZWFrIH0gfQogICAgICAgICMgdGhlIGhvbGQgZmlyc3Q6IGFueW9uZSB3aG8gc2VlcyB0aGUgZW50cnkgaW50ZXJydXB0ZWQgZmluZHMgdGhlIGhvbGQgYWxyZWFkeSBhdCBpdHMgY2VpbGluZyAoYSByZWFkZXIgdGFrZXMgbm8gbG9jaykKICAgICAgICBpZiAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArICRPcElkKSkgewogICAgICAgICAgICAkaCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJE9wSWQpICdob2xkJwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRoKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAkT3BJZCBAeyBzdGFsbGVkTGltaXRTZWNvbmRzID0gJGguY2VpbGluZ1NlY29uZHM7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgICAgICB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSBhIHByb2Nlc3MgdGhlIGVudHJ5IG5hbWVzIGlzIHN0aWxsIHRoZSBvbmUgdGhhdCB3cm90ZSBpdCAoYW4gaW5saW5lIG9wZXJhdGlvbiwgc3VjaCBhcyB2bV9kZWxldGUsIGhhcyBubyBydW5uZXIpIC0tLS0KZnVuY3Rpb24gVGVzdC1Pd25lckFsaXZlKCRFKSB7CiAgICAkciA9IEdldC1Qcm9wICRFICdydW5uZXInCiAgICBpZiAoJG51bGwgLWVxICRyKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHByb2NJZCA9IFtpbnRdKEdldC1Qcm9wICRyICdwaWQnKQogICAgJHAgPSBHZXQtUHJvY2VzcyAtSWQgJHByb2NJZCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkcCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRzdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRyICdzdGFydGVkQXQnKQogICAgaWYgKCRudWxsIC1lcSAkc3RhcnRlZCkgeyByZXR1cm4gJHRydWUgfQogICAgcmV0dXJuIChbbWF0aF06OkFicygoJHAuU3RhcnRUaW1lLlRvVW5pdmVyc2FsVGltZSgpIC0gJHN0YXJ0ZWQpLlRvdGFsU2Vjb25kcykgLWx0IDUpCn0KCiMgLS0tLSBhdCBzdGFydDogYSBib290LCBvciBhIHJ1bm5lciB0aGF0IHN0b3BwZWQsIGludGVycnVwdHMgZXZlcnkgb3BlbiBlbnRyeTsgbm90aGluZyBpcyBzdGFydGVkIC0tLS0KZnVuY3Rpb24gSW52b2tlLVN0YXJ0dXBTY2FuIHsKICAgICRib290ID0gR2V0LUhvc3RCb290VGltZQogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkZSkpIHsgY29udGludWUgfQogICAgICAgICR3cml0dGVuID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRlICdib290VGltZScpCiAgICAgICAgJHJlYm9vdGVkID0gKCRudWxsIC1uZSAkd3JpdHRlbiAtYW5kICRib290IC1ndCAkd3JpdHRlbi5BZGRTZWNvbmRzKDMwKSkKICAgICAgICBpZiAoJHJlYm9vdGVkKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAnaG9zdF9yZXN0YXJ0ZWQnICdUaGUgaG9zdCByZXN0YXJ0ZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJzsgY29udGludWUgfQogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZS5hY2tBdCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHJ1bm5lciBzdG9wcGVkIHdoaWxlIHRoaXMgb3BlcmF0aW9uIHdhcyBiZXR3ZWVuIHN0ZXBzLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIFVwIHRvIDUgbWludXRlcyBmb3IgdGhlIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgKGFuZCB0aGUgY2x1c3RlciBzZXJ2aWNlIG9uIGEgbm9kZSkgdG8gcnVuOiBubyBjaGVjayBpcyBtYWRlIGJlZm9yZS4KZnVuY3Rpb24gV2FpdC1IeXBlclZTZXJ2aWNlcyB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkTWludXRlcyg1KQogICAgd2hpbGUgKFtkYXRldGltZV06OlV0Y05vdyAtbHQgJHVudGlsKSB7CiAgICAgICAgJG9rID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkbiBpbiBAKCd2bW1zJywgJ0NsdXNTdmMnKSkgewogICAgICAgICAgICAkcyA9IEdldC1TZXJ2aWNlIC1OYW1lICRuIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHMgLWFuZCBbc3RyaW5nXSRzLlN0YXJ0VHlwZSAtbmUgJ0Rpc2FibGVkJyAtYW5kIFtpbnRdJHMuU3RhdHVzIC1uZSA0KSB7ICRvayA9ICRmYWxzZSB9CiAgICAgICAgfQogICAgICAgIGlmICgkb2spIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyA1CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KCiMgLS0tLSBhIHN0ZXAgLS0tLQpmdW5jdGlvbiBDb21wbGV0ZS1TdGVwKCRFLCAkU3RlcCkgewogICAgZm9yZWFjaCAoJGkgaW4gQCgkU3RlcC5vdXRwdXRzKSkgewogICAgICAgICRvID0gQCgkRS5vdXRwdXRzKVtbaW50XSRpXQogICAgICAgIGlmIChbc3RyaW5nXSRvLnN0YXRlIC1lcSAncGxhbm5lZCcpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZXhpc3RzJyB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2RvbmUnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgcGVyY2VudCA9IDEwMCB9CiAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAkbmV4dCA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkbmV4dC5Db3VudCAtZ3QgMCkgeyBVcGRhdGUtRW50cnlTYWZlICRFICRuZXh0WzBdIH0KfQpmdW5jdGlvbiBTdG9wLVN0ZXBGYWlsZWQoJEUsICRTdGVwLCBbc3RyaW5nXSRDb2RlLCBbc3RyaW5nXSRNZXNzYWdlKSB7CiAgICAkZXJyID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnZmFpbGVkJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IGVycm9yID0gJGVyciB9CiAgICBTZXQtUHJvcCAkRSAnZXJyb3InICRlcnIKICAgIGlmIChbc3RyaW5nXSRTdGVwLm9uRmFpbCAtZXEgJ2VuZCcpIHsKICAgICAgICAkc3RhdGUgPSAnZmFpbGVkJwogICAgICAgIGlmICgkQ29kZSAtZXEgJ2NhbmNlbGVkJykgeyAkc3RhdGUgPSAnY2FuY2VsZWQnIH0KICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICBTZXQtRW50cnlFbmRlZCAkRSAkc3RhdGUKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgVGhlIGVudHJ5IHN0YXlzIG9wZW4gYW5kIGludGVycnVwdGVkOiBSZXN1bWUgb3IgUm9sbCBiYWNrIGRlY2lkZSwgYW5kIHRoZSBob2xkIGxhc3RzIHRvIGl0cyBjZWlsaW5nLgogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkQ29kZSAkTWVzc2FnZQp9CmZ1bmN0aW9uIFRlc3QtU3RlcEF3YWl0KCRTdGVwKSB7IHJldHVybiAoKEdldC1Qcm9wICRTdGVwICdhd2FpdCcpIC1lcSAkdHJ1ZSkgfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICR0ZXN0ID0gJ1Rlc3QtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICRhd2FpdCA9IFRlc3QtU3RlcEF3YWl0ICRTdGVwCiAgICAjIEFuIGF3YWl0IHN0ZXAgaXMgaXRzIFRlc3QgZnVuY3Rpb247IGFueSBvdGhlciBzdGVwIGlzIGl0cyBJbnZva2UgZnVuY3Rpb24uCiAgICBpZiAoKCRhd2FpdCAtYW5kIC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICR0ZXN0KSkgLW9yICgtbm90ICRhd2FpdCAtYW5kIC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUsIGFuZCB0aGVuIHdoZXRoZXIgdGhlIGpvYiBpdCBoYWQgc3RhcnRlZAogICAgIyBpcyBzdGlsbCB0aGVyZSB1bmRlciBhbiBJRCB0aGUgam91cm5hbCBsb3N0OiB0aGF0IGpvYiBpcyB3YXRjaGVkLCBhbmQgdGhlIHN0ZXAgaXMgbm90IHN0YXJ0ZWQgYSBzZWNvbmQgdGltZS4KICAgIGlmIChbaW50XSRTdGVwLmF0dGVtcHQgLWd0IDEpIHsKICAgICAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJHRlc3QpIHsKICAgICAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICR0ZXN0ICRFICRTdGVwICRudWxsCiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZG9uZScpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIH0KICAgICAgICAkZmluZCA9ICdGaW5kLVN0ZXAtJyArICRraW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICAgICAgaWYgKC1ub3QgJGF3YWl0IC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICRmaW5kKSkgewogICAgICAgICAgICAkbG9zdCA9ICcnCiAgICAgICAgICAgIHRyeSB7ICRsb3N0ID0gW3N0cmluZ10oSW52b2tlLVN0ZXBGdW5jdGlvbiAkZmluZCAkRSAkU3RlcCAkbnVsbCkgfSBjYXRjaCB7ICRsb3N0ID0gJycgfQogICAgICAgICAgICBpZiAoJGxvc3QgLW5lICcnKSB7CiAgICAgICAgICAgICAgICAjIEF0dGFjaGVkOiB0aGUgSUQgaXMgd3JpdHRlbiwgZmx1c2hlZCwgYmVmb3JlIHRoZSBzdGVwIGlzIGNhbGxlZCBydW5uaW5nLCBhcyBmb3IgYSBqb2IgdGhlIHN0ZXAgc3RhcnRlZCBpdHNlbGYuCiAgICAgICAgICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3N0YXJ0aW5nJzsgZXJyb3IgPSAkbnVsbDsgam9iSWQgPSAkbG9zdDsgam9iS2luZCA9ICd2bW1zJzsgYXR0YWNoZWQgPSAkdHJ1ZSB9CiAgICAgICAgICAgICAgICBVcGRhdGUtRW50cnlTYWZlICRFICRTdGVwCiAgICAgICAgICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZSkpIHsgcmV0dXJuIH0KICAgICAgICAgICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncnVubmluZyc7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgICAgICAgICByZXR1cm4KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBzdGFydGluZ0F0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgJHIgPSAkbnVsbAogICAgaWYgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikgewogICAgICAgIHRyeSB7ICRyID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkZm4gJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7CiAgICAgICAgICAgICR3aHkgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICAgICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgIH0KICAgIGlmICgkYXdhaXQgLWFuZCAkbnVsbCAtbmUgJHIgLWFuZCAoW3N0cmluZ10oR2V0LUZpZWxkICRyICdqb2JJZCcpIC1uZSAnJyAtb3IgJG51bGwgLW5lIChHZXQtRmllbGQgJHIgJ3dvcmsnKSkpIHsKICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ25vdF9zdXBwb3J0ZWQnICdBIHdhaXRpbmcgc3RlcCBzdGFydHMgbm8gam9iLicKICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmICgkbnVsbCAtbmUgJHIgLWFuZCAoR2V0LUZpZWxkICRyICdza2lwJykgLWVxICR0cnVlKSB7CiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdza2lwcGVkJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICByZXR1cm4KICAgIH0KICAgICRqb2JJZCA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRyKSB7ICRqb2JJZCA9IFtzdHJpbmddKEdldC1GaWVsZCAkciAnam9iSWQnKSB9CiAgICAkd29yayA9ICRudWxsCiAgICBpZiAoJG51bGwgLW5lICRyKSB7ICR3b3JrID0gR2V0LUZpZWxkICRyICd3b3JrJyB9CiAgICBpZiAoJGpvYklkIC1uZSAnJykgewogICAgICAgICMgVGhlIGpvYidzIElEIGlzIHdyaXR0ZW4sIGZsdXNoZWQsIGJlZm9yZSB0aGUgc3RlcCBpcyBjYWxsZWQgcnVubmluZy4KICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IGpvYklkID0gJGpvYklkOyBqb2JLaW5kID0gJChpZiAoKEdldC1GaWVsZCAkciAnam9iS2luZCcpIC1lcSAnYml0cycpIHsgJ2JpdHMnIH0gZWxzZSB7ICd2bW1zJyB9KSB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdydW5uaW5nJzsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICBpZiAoJG51bGwgLW5lICR3b3JrKSB7IFN0YXJ0LVdvcmtUYXNrICRFICRTdGVwIH0KICAgIGlmICgkam9iSWQgLWVxICcnIC1hbmQgJG51bGwgLWVxICR3b3JrIC1hbmQgJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnZG9uZScpIC1lcSAkdHJ1ZSkgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwIH0KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gd29yayB0YXNrczogdGhlIGxvbmcgcGFydCBvZiBhIHN0ZXAgKGEgaGFzaCwgYSBsaXN0IGNoZWNrKSBydW5zIGluIGEgdGFzayBvZiBpdHMgb3duLCBhbmQgdGhlIGxvb3Agb25seSB3YXRjaGVzIGl0IC0tLS0KZnVuY3Rpb24gR2V0LVdvcmtUYXNrTmFtZShbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgeyByZXR1cm4gKCdFYXN5Uk1NIEh5cGVyLVYgd29yayAnICsgJE9wSWQgKyAnICcgKyBbc3RyaW5nXSRJbmRleCkgfQpmdW5jdGlvbiBTdGFydC1Xb3JrVGFzaygkRSwgJFN0ZXApIHsKICAgICRuYW1lID0gR2V0LVdvcmtUYXNrTmFtZSAoW3N0cmluZ10kRS5vcElkKSAoW2ludF0kU3RlcC5pbmRleCkKICAgICRwcmVmaXggPSAiYCRIdk1vZGU9J3dvcmsnO2AkSHZPcD0nIiArIFtzdHJpbmddJEUub3BJZCArICInO2AkSHZTdGVwPSIgKyBbc3RyaW5nXSRTdGVwLmluZGV4ICsgJzsnCiAgICBSZWdpc3Rlci1PcFRhc2sgJG5hbWUgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkSHZSdW5TaGEgJHByZWZpeCkgJGZhbHNlCiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHdvcmsgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgdGFzayA9ICRuYW1lOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpOyBzdGF0ZSA9ICdydW5uaW5nJyB9IH0KICAgIFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRuYW1lCn0KZnVuY3Rpb24gUmVtb3ZlLVdvcmtUYXNrKFtzdHJpbmddJE5hbWUpIHsKICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJE5hbWUgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFJ1bnMgaW4gdGhlIHdvcmsgdGFzazogdGhlIHN0ZXBzIGZpbGUncyBXb3JrLUstTiBmdW5jdGlvbiwgdGhlbiB0aGUgcmVzdWx0IGludG8gdGhlIHN0ZXAsIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBJbnZva2UtT3BXb3JrKFtzdHJpbmddJE9wSWQsIFtpbnRdJEluZGV4KSB7CiAgICAkZSA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRlKSkgeyByZXR1cm4gfQogICAgJHN0ZXAgPSBAKCRlLnN0ZXBzKVskSW5kZXhdCiAgICAkc3RhdGUgPSAnZG9uZScKICAgICRyZXN1bHQgPSAkbnVsbAogICAgJGVyciA9ICRudWxsCiAgICB0cnkgeyAkcmVzdWx0ID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1dvcmstJyArIFtzdHJpbmddJGUua2luZCArICctJyArIFtzdHJpbmddJHN0ZXAubmFtZSkgJGUgJHN0ZXAgJG51bGwgfSBjYXRjaCB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICAkZXJyID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgfQogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAkT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJG5vdykgeyByZXR1cm4gfQogICAgICAgICRzID0gQCgkbm93LnN0ZXBzKVskSW5kZXhdCiAgICAgICAgJHcgPSBHZXQtUHJvcCAkcyAnd29yaycKICAgICAgICBpZiAoJG51bGwgLWVxICR3KSB7IHJldHVybiB9CiAgICAgICAgU2V0LVByb3AgJHcgJ3N0YXRlJyAkc3RhdGUKICAgICAgICBTZXQtUHJvcCAkcyAnd29ya1Jlc3VsdCcgJHJlc3VsdAogICAgICAgIGlmICgkbnVsbCAtbmUgJGVycikgeyBTZXQtUHJvcCAkcyAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRlcnIuY29kZTsgbWVzc2FnZSA9ICRlcnIubWVzc2FnZSB9KSB9CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRub3cKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQoKIyAtLS0tIHdhdGNoaW5nIGEgcnVubmluZyBzdGVwIC0tLS0KIyBCSVRTIHNheXMgYSBzaXplIGl0IGRvZXMgbm90IGtub3cgYXMgVUludDY0Lk1heFZhbHVlLCB3aGljaCBkb2VzIG5vdCBmaXQgYSBbbG9uZ106IGl0IGlzIC0xIGhlcmUsIG5ldmVyIGFuIGV4Y2VwdGlvbi4KZnVuY3Rpb24gQ29udmVydFRvLVN0ZXBCeXRlcygkVmFsdWUpIHsKICAgICR1ID0gW3VpbnQ2NF0wCiAgICB0cnkgeyAkdSA9IFt1aW50NjRdJFZhbHVlIH0gY2F0Y2ggeyByZXR1cm4gW2xvbmddLTEgfQogICAgaWYgKCR1IC1ndCBbdWludDY0XVtsb25nXTo6TWF4VmFsdWUpIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIHJldHVybiBbbG9uZ10kdQp9CiMgJEZhY3RzIChhIGhhc2h0YWJsZSB0aGUgY2FsbGVyIGhhbmRzIGluKSBnZXRzIHdoYXQgdGhlIGpvdXJuYWwncyBqb2IgcmVjb3JkIGRvZXMgbm90IGtlZXA6IHRoZSBCSVRTIHN0YXRlJ3MgbmFtZSBhbmQgdGhlIGJ5dGUgY291bnRzLgpmdW5jdGlvbiBSZWFkLVN0ZXBKb2IoJFN0ZXAsICRGYWN0cyA9ICRudWxsKSB7CiAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JLaW5kIC1lcSAnYml0cycpIHsKICAgICAgICAkaiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRqKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgICAgICAjIEJJVFMgc3RhdGVzIG1hcHBlZCB0byB0aGUgQ0lNIGpvYiBzdGF0ZXMgdGhlIGpvdXJuYWwga2VlcHM6IHRyYW5zZmVycmVkIGlzIDcsIGFuIGVycm9yIGlzIDEwLCBjYW5jZWxsZWQgaXMgOC4KICAgICAgICAkc3RhdGUgPSA0CiAgICAgICAgJG5hbWUgPSBbc3RyaW5nXSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKCRuYW1lIC1lcSAnVHJhbnNmZXJyZWQnKSB7ICRzdGF0ZSA9IDcgfSBlbHNlaWYgKCRuYW1lIC1lcSAnRXJyb3InKSB7ICRzdGF0ZSA9IDEwIH0gZWxzZWlmICgkbmFtZSAtZXEgJ0NhbmNlbGxlZCcpIHsgJHN0YXRlID0gOCB9CiAgICAgICAgJGdvdCA9IENvbnZlcnRUby1TdGVwQnl0ZXMgJGouQnl0ZXNUcmFuc2ZlcnJlZAogICAgICAgICR0b3RhbCA9IENvbnZlcnRUby1TdGVwQnl0ZXMgJGouQnl0ZXNUb3RhbAogICAgICAgIGlmICgkbnVsbCAtbmUgJEZhY3RzKSB7ICRGYWN0c1snc3RhdGVOYW1lJ10gPSAkbmFtZTsgJEZhY3RzWydieXRlcyddID0gJGdvdDsgJEZhY3RzWyd0b3RhbCddID0gJHRvdGFsIH0KICAgICAgICAkcGN0ID0gMAogICAgICAgIGlmICgkdG90YWwgLWd0IDAgLWFuZCAkZ290IC1nZSAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDEwMCwgW21hdGhdOjpGbG9vcigxMDAgKiBbZG91YmxlXSRnb3QgLyBbZG91YmxlXSR0b3RhbCkpIH0KICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJHRydWU7IGpvYlN0YXRlID0gJHN0YXRlOyBwZXJjZW50ID0gJHBjdDsgZXJyb3JDb2RlID0gJChpZiAoJHN0YXRlIC1lcSAxMCkgeyAxIH0gZWxzZSB7IDAgfSk7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICB9CiAgICByZXR1cm4gKFJlYWQtSm9iSW5mbyAoW3N0cmluZ10kU3RlcC5qb2JJZCkpCn0KIyBUaGUgYnl0ZSBjYXAgb2YgYSBzdGVwJ3MgQklUUyBqb2I6IG9wdC1pbiwgYW5kIG9ubHkgZm9yIGEgc3RlcCB3aG9zZSBzdGVwcyBmaWxlIGhhcyBhIEdldC1DYXAtPGtpbmQ+LTxzdGVwPiBmdW5jdGlvbi4gSXQgcmV0dXJucwojIHttYXgsIGNvZGUsIHRleHQsIHVua25vd25Db2RlLCB1bmtub3duVGV4dH0uIEEgc3RlcCB3aXRob3V0IG9uZSBpcyB3YXRjaGVkIGFzIGJlZm9yZTogbm8gY2FwLgpmdW5jdGlvbiBHZXQtU3RlcEJ5dGVDYXAoJEUsICRTdGVwKSB7CiAgICAkZm4gPSAnR2V0LUNhcC0nICsgW3N0cmluZ10kRS5raW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICBpZiAoLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkgeyByZXR1cm4gJG51bGwgfQogICAgJGNhcCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJGZuICRFICRTdGVwICRudWxsCiAgICBpZiAoJG51bGwgLWVxICRjYXAgLW9yIFtsb25nXShHZXQtUHJvcCAkY2FwICdtYXgnKSAtbGUgMCkgeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICRjYXAKfQojIFdoYXQgdGhlIGJ5dGUgY291bnRzIHNheSBhZ2FpbnN0IGEgY2FwOiAnJyAod2l0aGluIGl0KSwgJ292ZXInIChtb3JlIHdhcyBmZXRjaGVkLCBvciBhbm5vdW5jZWQsIHRoYW4gdGhlIGNhcCkgb3IgJ3Vua25vd24nIChieXRlcyBhcmUgY29taW5nIGFuZAojIHRoZSBzaXplIHdhcyBuZXZlciBzYWlkKS4gVGhlIGNvdW50cyBhcmUgcmVhZCB3aGlsZSB0aGUgam9iIHJ1bnMsIHNvIGEgam9iIGxhcmdlciB0aGFuIHRoZSBjYXAgaXMgc3RvcHBlZCwgbm90IG9ubHkgZm91bmQgb3V0IGF0IGl0cyBlbmQuCmZ1bmN0aW9uIEdldC1TdGVwQ2FwVmVyZGljdCgkRmFjdHMsICRDYXApIHsKICAgIGlmICgkbnVsbCAtZXEgJENhcCkgeyByZXR1cm4gJycgfQogICAgJG1heCA9IFtsb25nXShHZXQtUHJvcCAkQ2FwICdtYXgnKQogICAgaWYgKFtsb25nXSRGYWN0c1snYnl0ZXMnXSAtZ3QgJG1heCAtb3IgW2xvbmddJEZhY3RzWyd0b3RhbCddIC1ndCAkbWF4KSB7IHJldHVybiAnb3ZlcicgfQogICAgaWYgKFtsb25nXSRGYWN0c1snYnl0ZXMnXSAtZ3QgMCAtYW5kIFtsb25nXSRGYWN0c1sndG90YWwnXSAtbHQgMCAtYW5kIFtzdHJpbmddJEZhY3RzWydzdGF0ZU5hbWUnXSAtZXEgJ1RyYW5zZmVycmluZycpIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJRCBsaXN0IGEgc3RlcCdzIHJvbGxiYWNrIGdldHMgKHRoZSBJRHMgdGhlIGpvdXJuYWwga2VwdCBmb3IgdGhpcyBvcGVyYXRpb24pLCBvciAkbnVsbC4KZnVuY3Rpb24gR2V0LVN0ZXBSb2xsYmFja0lkcygkRSkgewogICAgJHJhdyA9IEdldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRFLm9wSWQpICdpZHMnCiAgICBpZiAoJG51bGwgLW5lICRyYXcgLWFuZCBbc3RyaW5nXSRyYXcgLW5lICcnKSB7IHJldHVybiBAKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRyYXcpKSB9CiAgICByZXR1cm4gJG51bGwKfQojIEEgQklUUyBqb2IgdGhhdCBicm9rZSBpdHMgY2FwOiB0aGUgam9iIGlzIGNhbmNlbGxlZCBieSBpdHMgSUQsIHRoZSBzdGVwJ3Mgb3duIHJvbGxiYWNrIHJlbW92ZXMgd2hhdCBpdCB3cm90ZSAodGhlIHBhcnRpYWwgZmlsZSksIGFuZCB0aGUgc3RlcCBmYWlscyB3aXRoCiMgdGhlIGNhcCdzIGNvZGUuIEEgcm9sbGJhY2sgdGhhdCBjYW5ub3QgZmluaXNoIGlzIGxlZnQgZm9yIFJvbGwgYmFjazsgdGhlIGZhaWx1cmUgaXMgdGhlIHNhbWUuCmZ1bmN0aW9uIFN0b3AtU3RlcE92ZXJDYXAoJEUsICRTdGVwLCAkQ2FwLCBbc3RyaW5nXSRWZXJkaWN0KSB7CiAgICAkY29kZSA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ2NvZGUnKQogICAgJHRleHQgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd0ZXh0JykKICAgIGlmICgkVmVyZGljdCAtZXEgJ3Vua25vd24nKSB7ICRjb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndW5rbm93bkNvZGUnKTsgJHRleHQgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd1bmtub3duVGV4dCcpIH0KICAgIHRyeSB7CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRyYiA9IEdldC1Qcm9wICRTdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVW5kby0nICsgW3N0cmluZ10kcmIpKSkgewogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1VuZG8tJyArIFtzdHJpbmddJHJiKSAkRSAkU3RlcCAoR2V0LVN0ZXBSb2xsYmFja0lkcyAkRSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgfQogICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICRjb2RlICR0ZXh0Cn0KIyBBIEJJVFMgam9iIHRoYXQgaXMgbm90IGdvaW5nOiBTdXNwZW5kZWQgKG5vYm9keSByZXN1bWVzIGEgam9iIG5vYm9keSBzdXNwZW5kZWQpIGlzIHJlc3VtZWQgb25jZTsgb25lIHRoYXQgc3RheXMgU3VzcGVuZGVkLCBvciBpbiBhIHRyYW5zaWVudCBlcnJvcgojIChCSVRTIHJldHJpZXMgYnkgaXRzZWxmKSwgZm9yIGxvbmdlciB0aGFuIGl0cyBncmFjZSBpcyBhIGZhaWx1cmUgb2YgdGhlIHN0ZXAsIG5vdCBhIHdhaXQgdG8gdGhlIGhvbGQncyBjZWlsaW5nLiBSZXR1cm5zICR0cnVlIHdoZW4gdGhlIHN0ZXAgd2FzIHN0b3BwZWQuCmZ1bmN0aW9uIFRlc3QtU3RlcEpvYlN0dWNrKCRFLCAkU3RlcCwgJEZhY3RzKSB7CiAgICAkaWR4ID0gW2ludF0kU3RlcC5pbmRleAogICAgJG5hbWUgPSBbc3RyaW5nXSRGYWN0c1snc3RhdGVOYW1lJ10KICAgIGlmICgkbmFtZSAtbmUgJ1N1c3BlbmRlZCcgLWFuZCAkbmFtZSAtbmUgJ1RyYW5zaWVudEVycm9yJykgewogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRTdGVwICdzdHVja1NpbmNlJykpIHsgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgc3R1Y2tTaW5jZSA9ICRudWxsOyBzdHVja1N0YXRlID0gJG51bGwgfSB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQogICAgJHNpbmNlID0gR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU2luY2UnCiAgICBpZiAoJG51bGwgLWVxICRzaW5jZSAtb3IgW3N0cmluZ10oR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU3RhdGUnKSAtbmUgJG5hbWUpIHsKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBzdHVja1NpbmNlID0gKEdldC1Ob3dUZXh0KTsgc3R1Y2tTdGF0ZSA9ICRuYW1lIH0KICAgICAgICBpZiAoJG5hbWUgLWVxICdTdXNwZW5kZWQnKSB7CiAgICAgICAgICAgIHRyeSB7ICRqID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKTsgaWYgKCRudWxsIC1lcSAkaikgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfTsgJG51bGwgPSBSZXN1bWUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqIC1Bc3luY2hyb25vdXMgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9CiAgICAkZ3JhY2UgPSAxMjAKICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zaWVudEVycm9yJykgeyAkZ3JhY2UgPSA5MDAgfQogICAgaWYgKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAoQ29udmVydFRvLVV0Y1RpbWUgJHNpbmNlKSkuVG90YWxTZWNvbmRzIC1sdCAkZ3JhY2UpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkd2hhdCA9ICdmYWlsaW5nIGFuZCByZXRyeWluZycKICAgIGlmICgkbmFtZSAtZXEgJ1N1c3BlbmRlZCcpIHsgJHdoYXQgPSAnc3VzcGVuZGVkJyB9CiAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgaGFzIGJlZW4gJyArICR3aGF0ICsgJyBmb3IgbW9yZSB0aGFuICcgKyBbc3RyaW5nXVtpbnRdKCRncmFjZSAvIDYwKSArICcgbWludXRlcy4gUmVzdW1lIHN0YXJ0cyBpdCBhZ2FpbjsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJykKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIFdhdGNoLVN0ZXAoJEUsICRTdGVwKSB7CiAgICAkaWR4ID0gW2ludF0kU3RlcC5pbmRleAogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lCiAgICAkdyA9IEdldC1Qcm9wICRTdGVwICd3b3JrJwogICAgaWYgKCRudWxsIC1uZSAkdykgewogICAgICAgICR3c3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkdyAnc3RhdGUnKQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZG9uZScpIHsgUmVtb3ZlLVdvcmtUYXNrIChbc3RyaW5nXSR3LnRhc2spOyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgaWYgKCR3c3RhdGUgLWVxICdmYWlsZWQnKSB7CiAgICAgICAgICAgIFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKQogICAgICAgICAgICAkd2h5ID0gR2V0LVByb3AgJFN0ZXAgJ2Vycm9yJwogICAgICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgKFtzdHJpbmddKEdldC1Qcm9wICR3aHkgJ2NvZGUnKSkgKFtzdHJpbmddKEdldC1Qcm9wICR3aHkgJ21lc3NhZ2UnKSkKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgICR0ID0gR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChbc3RyaW5nXSR3LnRhc2spIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgJHlvdW5nID0gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAoQ29udmVydFRvLVV0Y1RpbWUgJHcuc3RhcnRlZEF0KSkuVG90YWxTZWNvbmRzIC1sdCAzMCkKICAgICAgICBpZiAoLW5vdCAkeW91bmcgLWFuZCAoJG51bGwgLWVxICR0IC1vciBbc3RyaW5nXSR0LlN0YXRlIC1uZSAnUnVubmluZycpKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICd3b3JrX3N0b3BwZWQnICdUaGUgd29yayB0YXNrIHN0b3BwZWQgYmVmb3JlIGl0IGZpbmlzaGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iSWQgLW5lICcnKSB7CiAgICAgICAgJGZhY3RzID0gQHt9CiAgICAgICAgJGluZm8gPSBSZWFkLVN0ZXBKb2IgJFN0ZXAgJGZhY3RzCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgam9iID0gJGluZm8gfQogICAgICAgIGlmICgtbm90ICRpbmZvLmZvdW5kKSB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdqb2JfdmFuaXNoZWQnICdUaGUgam9iIGNhbm5vdCBiZSBmb3VuZCBhbnkgbW9yZSwgYW5kIHdhcyBub3Qgc2VlbiB0byBmaW5pc2guJzsgcmV0dXJuIH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRpbmZvLmpvYlN0YXRlCiAgICAgICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2JpdHMnIC1hbmQgJGZhY3RzLkNvbnRhaW5zS2V5KCdzdGF0ZU5hbWUnKSkgewogICAgICAgICAgICAkY2FwID0gR2V0LVN0ZXBCeXRlQ2FwICRFICRTdGVwCiAgICAgICAgICAgICR2ZXJkaWN0ID0gR2V0LVN0ZXBDYXBWZXJkaWN0ICRmYWN0cyAkY2FwCiAgICAgICAgICAgIGlmICgkdmVyZGljdCAtbmUgJycpIHsgU3RvcC1TdGVwT3ZlckNhcCAkRSAkU3RlcCAkY2FwICR2ZXJkaWN0OyByZXR1cm4gfQogICAgICAgICAgICBpZiAoKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgLWFuZCAoVGVzdC1TdGVwSm9iU3R1Y2sgJEUgJFN0ZXAgJGZhY3RzKSkgeyByZXR1cm4gfQogICAgICAgIH0KICAgICAgICBpZiAoVGVzdC1Kb2JBY3RpdmUgJHN0YXRlKSB7CiAgICAgICAgICAgICRwcm9ncmVzcyA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBwZXJjZW50ID0gW2ludF0kaW5mby5wZXJjZW50IH0KICAgICAgICAgICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHByb2dyZXNzCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA3IC1hbmQgW2ludF0kaW5mby5lcnJvckNvZGUgLWVxIDApIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIGlmICgkc3RhdGUgLWVxIDgpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjYW5jZWxlZCcgJ1RoZSBqb2Igd2FzIGNhbmNlbGVkLic7IHJldHVybiB9CiAgICAgICAgJHRleHQgPSBbc3RyaW5nXSRpbmZvLmVycm9yRGVzY3JpcHRpb24KICAgICAgICBpZiAoJHRleHQgLWVxICcnKSB7ICR0ZXh0ID0gJ1RoZSBqb2IgZW5kZWQgd2l0aCBIeXBlci1WIGVycm9yIGNvZGUgJyArIFtzdHJpbmddJGluZm8uZXJyb3JDb2RlICsgJy4nIH0KICAgICAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAkdGV4dAogICAgICAgIHJldHVybgogICAgfQogICAgIyBBIHN0ZXAgd2l0aCBubyBqb2I6IGFzayBmb3IgaXRzIGVmZmVjdC4KICAgICRzZWVuID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAoJ1Rlc3QtU3RlcC0nICsgJGtpbmQgKyAnLScgKyAkbmFtZSkgJEUgJFN0ZXAgJG51bGwKICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZG9uZScpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdmYWlsZWQnKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICdUaGUgc3RlcCBkaWQgbm90IGhhdmUgdGhlIGVmZmVjdCBpdCBzaG91bGQuJzsgcmV0dXJuIH0KICAgIGlmIChUZXN0LVN0ZXBBd2FpdCAkU3RlcCkgeyBVcGRhdGUtQXdhaXRQcm9ncmVzcyAkRSAkU3RlcCB9Cn0KIyBBbiBhd2FpdCBzdGVwJ3MgcHJvZ3Jlc3M6IHdoYXQgaGFzIGFycml2ZWQgKEdldC1Qcm9ncmVzcy1LLU4pLCBzYXZlZCBvbmx5IHdoZW4gaXQgZ3Jldywgc28gdGhhdCBhIGxvbmcgY29weSBrZWVwcyB0aGUgaG9sZCBsaXZlIGFuZCBhCiMgd2FpdCB3aXRoIG5vdGhpbmcgYXJyaXZpbmcgZG9lcyBub3QgKHRoZSBob2xkIHRoZW4gc3RhbGxzLCBhcyBmb3IgYW55IHN0ZXAgdGhhdCBtYWtlcyBubyBwcm9ncmVzcykuCmZ1bmN0aW9uIFVwZGF0ZS1Bd2FpdFByb2dyZXNzKCRFLCAkU3RlcCkgewogICAgJGZuID0gJ0dldC1Qcm9ncmVzcy0nICsgW3N0cmluZ10kRS5raW5kICsgJy0nICsgW3N0cmluZ10kU3RlcC5uYW1lCiAgICBpZiAoLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkgeyByZXR1cm4gfQogICAgJGdvdCA9ICRudWxsCiAgICB0cnkgeyAkZ290ID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkZm4gJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7IHJldHVybiB9CiAgICBpZiAoJG51bGwgLWVxICRnb3QpIHsgcmV0dXJuIH0KICAgICRieXRlcyA9IFtsb25nXShHZXQtRmllbGQgJGdvdCAnYnl0ZXMnKQogICAgJHRvdGFsID0gW2xvbmddKEdldC1GaWVsZCAkZ290ICd0b3RhbCcpCiAgICAkYmVmb3JlID0gW2xvbmddLTEKICAgICRvbGQgPSBHZXQtUHJvcCAkU3RlcCAncHJvZ3Jlc3MnCiAgICBpZiAoJG51bGwgLW5lICRvbGQpIHsgJGJlZm9yZSA9IFtsb25nXShHZXQtUHJvcCAkb2xkICdieXRlcycpIH0KICAgIGlmICgkYnl0ZXMgLWxlICRiZWZvcmUpIHsgcmV0dXJuIH0KICAgICRwY3QgPSAwCiAgICBpZiAoJHRvdGFsIC1ndCAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDk5LCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGJ5dGVzIC8gW2RvdWJsZV0kdG90YWwpKSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHByb2dyZXNzID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGJ5dGVzID0gJGJ5dGVzOyB0b3RhbCA9ICR0b3RhbDsgYXQgPSAoR2V0LU5vd1RleHQpIH07IHBlcmNlbnQgPSAkcGN0IH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gcm9sbGluZyBiYWNrOiBlYWNoIHRvdWNoZWQgc3RlcCdzIHJvbGxiYWNrLCBuZXdlc3QgZmlyc3QsIGZyb20gdGhlIHNhZmUgc3RhdGU7IG5vdGhpbmcgaXMgZGVsZXRlZCBidXQgdGhyb3VnaCBSZW1vdmUtRmlsZVNhZmVseSAtLS0tCmZ1bmN0aW9uIFN0ZXAtUm9sbGJhY2soJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICAkcGVuZGluZyA9IEAoJHN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3BlbmRpbmcnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3JvbGxlZF9iYWNrJyB9KQogICAgaWYgKCRwZW5kaW5nLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdyb2xsZWRfYmFjayc7IHJldHVybiB9CiAgICAkc3RlcCA9ICRwZW5kaW5nWyRwZW5kaW5nLkNvdW50IC0gMV0KICAgICRyYiA9IEdldC1Qcm9wICRzdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnKSB7CiAgICAgICAgJGlkcyA9IEdldC1TdGVwUm9sbGJhY2tJZHMgJEUKICAgICAgICAkbmFtZSA9ICdVbmRvLScgKyBbc3RyaW5nXSRyYgogICAgICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ25vdF9zdXBwb3J0ZWQnICdUaGlzIHZlcnNpb24gb2YgdGhlIHJ1bm5lciBjYW5ub3QgdW5kbyB0aGF0IHN0ZXAuJzsgcmV0dXJuIH0KICAgICAgICB0cnkgeyAkbnVsbCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJHN0ZXAgJGlkcyB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJHN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3JvbGxlZF9iYWNrJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSBvbmUgcGFzcyBvdmVyIG9uZSBlbnRyeSAtLS0tCmZ1bmN0aW9uIFN0ZXAtT3BFbnRyeSgkRSkgewogICAgaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdzdGFydGluZycgLWFuZCAkbnVsbCAtZXEgJEUuYWNrQXQpIHsKICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdydW5uaW5nJwogICAgICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfSBlbHNlaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdydW5uaW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgICMgQSBSZXN1bWUgb3IgUm9sbCBiYWNrIHNldCB0aGUgc3RhdGUgYW5kIGNsZWFyZWQgdGhlIGFja25vd2xlZGdlbWVudC4KICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgIH0KICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIFtzdHJpbmddJEUuc3RhdGUgLW5lICdydW5uaW5nJykgeyByZXR1cm4gfQogICAgaWYgKC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkRSkpIHsKICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnZmlsZXNfY2hhbmdlZCcgJ1RoZSBzdGVwcyBmaWxlIG9mIHRoaXMgb3BlcmF0aW9uIGlzIG1pc3Npbmcgb3Igd2FzIGNoYW5nZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJEUuZGlyZWN0aW9uIC1lcSAncm9sbGJhY2snKSB7IFN0ZXAtUm9sbGJhY2sgJEU7IHJldHVybiB9CiAgICAkdG9kbyA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkdG9kby5Db3VudCAtZXEgMCkgeyBTZXQtRW50cnlFbmRlZCAkRSAnc3VjY2VlZGVkJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHRvZG9bMF0KICAgIHN3aXRjaCAoW3N0cmluZ10kc3RlcC5zdGF0ZSkgewogICAgICAgICdwZW5kaW5nJyB7IFN0YXJ0LVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgICdydW5uaW5nJyB7IFdhdGNoLVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgIGRlZmF1bHQgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAncnVubmVyX3N0b3BwZWQnICdBIHN0ZXAgd2FzIGxlZnQgaW4gYW4gdW5jbGVhciBzdGF0ZS4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyAtLS0tIGhvdXNla2VlcGluZzogdG9tYnN0b25lcywgb2xkIGZpbGVzLCBhIGhvbGQgd2hvc2UgZW50cnkgaXMgZ29uZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1QcnVuaW5nIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgY29udGludWUgfQogICAgICAgICAgICAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZS5lbmRlZEF0CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzApIHsKICAgICAgICAgICAgICAgIE5ldy1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkKICAgICAgICAgICAgICAgIFNldC1PcFZhbHVlICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChOZXctT3BUb21ic3RvbmUgJGUpIC1Db21wcmVzcykKICAgICAgICAgICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGlkKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUb21ic3RvbmVzJykpIHsKICAgICAgICAgICAgJHQgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJHQgPSAkbnVsbCB9CiAgICAgICAgICAgICRlbmRlZCA9ICRudWxsCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHQpIHsgJGVuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICR0ICdlbmRlZEF0JykgfQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlbmRlZCAtYW5kICgkbm93IC0gJGVuZGVkKS5Ub3RhbERheXMgLWdlIDM2NSkgeyBSZW1vdmUtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkaWQpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yICgtbm90IChHZXQtRW50cnlPcGVuICRlKSAtYW5kIFtzdHJpbmddJGUuc3RhdGUgLW5lICdpbnRlcnJ1cHRlZCcpKSB7IFJlbW92ZS1Ib3N0SG9sZCAkaWQgfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFN0ZXBzIGZpbGVzIGFuZCBvbGRlciBydW5uZXIgZmlsZXMgdGhhdCBubyBvcGVuIGVudHJ5IGFuZCBubyB0YXNrIG5hbWVzIGFyZSByZW1vdmVkIChvbmx5IHRocm91Z2ggUmVtb3ZlLU93bkZpbGUpLgpmdW5jdGlvbiBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyhbc3RyaW5nW11dJEtlZXBTdGVwcykgewogICAgJGRpciA9IEdldC1SdW5uZXJGb2xkZXIKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGRpciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGYuTmFtZSAtbWF0Y2ggJ15odnJ1bi0oWzAtOWEtZl17OH0pXC5wczEkJykgewogICAgICAgICAgICBpZiAoJGYuTmFtZSAtbmUgKCdodnJ1bi0nICsgKFtzdHJpbmddJEh2UnVuU2hhKS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgICAgIH0gZWxzZWlmICgkZi5OYW1lIC1tYXRjaCAnLXN0ZXBzLShbMC05YS1mXXs4fSlcLnBzbTEkJykgewogICAgICAgICAgICBpZiAoQCgkS2VlcFN0ZXBzKSAtbm90Y29udGFpbnMgJE1hdGNoZXNbMV0pIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfQogICAgfQp9CiMgTm90aGluZyBvZiBvdXJzIGlzIGtlcHQgb25jZSB0aGUgYWdlbnQgaXMgZ29uZSBhbmQgbm90aGluZyBpcyBvcGVuOiB0aGUgdGFza3MsIHRoZSBmaWxlcywgdGhlIGpvdXJuYWwsIHRoZSBob2xkcy4KZnVuY3Rpb24gSW52b2tlLVNlbGZDbGVhbiB7CiAgICBpZiAoJG51bGwgLW5lIChHZXQtU2VydmljZSAtTmFtZSBFYXN5Uk1NQWdlbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGUgPSAkbnVsbAogICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZSAtYW5kICgoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpKSB7IHJldHVybiAkZmFsc2UgfQogICAgfQogICAgZm9yZWFjaCAoJHQgaW4gQChHZXQtU2NoZWR1bGVkVGFzayAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLlRhc2tOYW1lLlN0YXJ0c1dpdGgoJ0Vhc3lSTU0gSHlwZXItViAnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpIH0pKSB7IFJlbW92ZS1Xb3JrVGFzayAkdC5UYXNrTmFtZSB9CiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoIChHZXQtUnVubmVyRm9sZGVyKSAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlIChHZXQtUnVubmVyRm9sZGVyKQogICAgUmVtb3ZlLU9wUmVnaXN0cnkKICAgIHJldHVybiAkdHJ1ZQp9CgojIC0tLS0gdGhlIGxvb3AgLS0tLQpmdW5jdGlvbiBXcml0ZS1SdW5uZXJJbmZvIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgICRpbmZvID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBpZCA9ICRQSUQ7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCk7IGh2cnVuU2hhID0gW3N0cmluZ10kSHZSdW5TaGE7IGpvdXJuYWxWZXJzaW9uID0gMSB9CiAgICAgICAgU2V0LU9wVmFsdWUgJycgJ1J1bm5lcicgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkaW5mbyAtQ29tcHJlc3MpCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KIyBPbmUgcGFzczogZXZlcnkgb3BlbiBlbnRyeSBnZXRzIG9uZSBzdGVwIG9mIHdvcmsuIFJldHVybnMgaG93IG1hbnkgZW50cmllcyBhcmUgb3BlbiAocnVubmluZywgb3Igd2FpdGluZyB0byBiZSBhY2tub3dsZWRnZWQpLgpmdW5jdGlvbiBJbnZva2UtUnVubmVyUGFzcygkU2VlbikgewogICAgJG9wZW4gPSAwCiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRTZWVuLkNvbnRhaW5zS2V5KCRpZCkgLWFuZCBbaW50XSRlLnJldmlzaW9uIC1sdCBbaW50XSRTZWVuWyRpZF0pIHsKICAgICAgICAgICAgaWYgKEdldC1FbnRyeU9wZW4gJGUpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdqb3VybmFsX3JvbGxlZF9iYWNrJyAnVGhlIHJlY29yZCBvZiB0aGlzIG9wZXJhdGlvbiB3ZW50IGJhY2sgdG8gYW4gZWFybGllciBzdGF0ZS4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgJFNlZW5bJGlkXSA9IFtpbnRdJGUucmV2aXNpb24KICAgICAgICBpZiAoLW5vdCAoR2V0LUVudHJ5T3BlbiAkZSkpIHsgY29udGludWUgfQogICAgICAgICRvcGVuKysKICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZSAnaW5saW5lJykpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3duZXJBbGl2ZSAkZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBzY3JpcHQgdGhhdCByYW4gdGhpcyBvcGVyYXRpb24gc3RvcHBlZCBiZWZvcmUgaXQgZW5kZWQuJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIHRyeSB7IFN0ZXAtT3BFbnRyeSAkZSB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICR3aHkuY29kZSAkd2h5Lm1lc3NhZ2UKICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJG9wZW4KfQpmdW5jdGlvbiBJbnZva2UtUnVubmVyQm9keSB7CiAgICBXcml0ZS1SdW5uZXJJbmZvCiAgICBJbnZva2UtU3RhcnR1cFNjYW4KICAgICRudWxsID0gV2FpdC1IeXBlclZTZXJ2aWNlcwogICAgJHNlZW4gPSBAe30KICAgICRpZGxlID0gMAogICAgJGxhc3RQcnVuZSA9IFtkYXRldGltZV06Ok1pblZhbHVlCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkb3BlbiA9IEludm9rZS1SdW5uZXJQYXNzICRzZWVuCiAgICAgICAgaWYgKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkbGFzdFBydW5lKS5Ub3RhbE1pbnV0ZXMgLWdlIDYwKSB7CiAgICAgICAgICAgIEludm9rZS1QcnVuaW5nCiAgICAgICAgICAgICRrZWVwID0gQCgpCiAgICAgICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGUgLWFuZCAoKEdldC1FbnRyeU9wZW4gJGUpIC1vciBbc3RyaW5nXSRlLnN0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSkgeyAka2VlcCArPSAoW3N0cmluZ10kZS5zdGVwc1NoYSkuU3Vic3RyaW5nKDAsIFttYXRoXTo6TWluKDgsIChbc3RyaW5nXSRlLnN0ZXBzU2hhKS5MZW5ndGgpKSB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgUmVtb3ZlLVN0YWxlUnVubmVyRmlsZXMgJGtlZXAKICAgICAgICAgICAgJGxhc3RQcnVuZSA9IFtkYXRldGltZV06OlV0Y05vdwogICAgICAgIH0KICAgICAgICBpZiAoJG9wZW4gLWd0IDApIHsgJGlkbGUgPSAwIH0gZWxzZSB7ICRpZGxlICs9IChHZXQtUnVubmVyU2Vjb25kcykgfQogICAgICAgIGlmICgkaWRsZSAtZ2UgMzApIHsKICAgICAgICAgICAgSW52b2tlLVBydW5pbmcKICAgICAgICAgICAgaWYgKEludm9rZS1TZWxmQ2xlYW4pIHsgcmV0dXJuIH0KICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIChHZXQtUnVubmVyU2Vjb25kcykKICAgIH0KfQpmdW5jdGlvbiBJbnZva2UtT3BSdW5uZXIgewogICAgJG14ID0gTmV3LU5hbWVkTXV0ZXggJ0dsb2JhbFxFYXN5Uk1NLUh5cGVyVi1SdW5uZXInCiAgICAkZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZ290ID0gJG14LldhaXRPbmUoMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGdvdCkgeyAkbXguRGlzcG9zZSgpOyByZXR1cm4gfQogICAgdHJ5IHsKICAgICAgICB0cnkgeyBJbnZva2UtUnVubmVyQm9keSB9IGNhdGNoIHsKICAgICAgICAgICAgIyBUaGUgbG9vcCdzIG93biBmYWlsdXJlIGlzIGtlcHQgZm9yIHdob2V2ZXIgbG9va3MsIGFuZCB0aGUgbmV4dCBzdGFydCBvZiB0aGUgcnVubmVyIGJlZ2lucyB3aXRoIHRoZSBzdGFydHVwIHNjYW4uCiAgICAgICAgICAgIHRyeSB7IFNldC1PcFZhbHVlICcnICdSdW5uZXJFcnJvcicgKChHZXQtTm93VGV4dCkgKyAnICcgKyBbc3RyaW5nXSRfLkV4Y2VwdGlvbi5NZXNzYWdlKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsKICAgICAgICB0cnkgeyAkbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICRteC5EaXNwb3NlKCkKICAgIH0KfQojIFdoYXQgdGhlIHRhc2sncyBjb21tYW5kIHNldCAoSHYgdmFyaWFibGVzKSBzYXlzIHRvIGRvOiB0aGUgcnVubmVyLCBvciBvbmUgd29yayB0YXNrLgpmdW5jdGlvbiBTdGFydC1IdkVudHJ5IHsKICAgICRtb2RlID0gR2V0LVZhcmlhYmxlIC1OYW1lIEh2TW9kZSAtVmFsdWVPbmx5IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoW3N0cmluZ10kbW9kZSAtZXEgJ3dvcmsnKSB7CiAgICAgICAgSW52b2tlLU9wV29yayAoW3N0cmluZ10oR2V0LVZhcmlhYmxlIC1OYW1lIEh2T3AgLVZhbHVlT25seSkpIChbaW50XShHZXQtVmFyaWFibGUgLU5hbWUgSHZTdGVwIC1WYWx1ZU9ubHkpKQogICAgICAgIHJldHVybgogICAgfQogICAgSW52b2tlLU9wUnVubmVyCn0KClN0YXJ0LUh2RW50cnkK'))
$HvRunSha = '842f8060cdf29317859d6c57d1eac21eb768b959ace7ea8f6494a705c72f44c8'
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
