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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojIEEgQklUUyBqb2IgYnkgaXRzIElELCBhY3Jvc3MgZXZlcnkgdXNlciBhbmQgc2Vzc2lvbiAodGhlIHJ1bm5lciBpcyBTWVNURU0sIGFuZCBhIHJlc3VtZSBtYXkgY29tZSBmcm9tIGFub3RoZXIgc2Vzc2lvbikuIEdldC1CaXRzVHJhbnNmZXIgY2Fubm90IHRha2UgLUpvYklkCiMgd2l0aCAtQWxsVXNlcnMgb24gV2luZG93cyBQb3dlclNoZWxsIDUuMSAodGhlIHBhcmFtZXRlciBzZXQgY2Fubm90IGJlIHJlc29sdmVkKSwgc28gdGhlIGxpc3QgaXMgZmlsdGVyZWQ7IG5vdCBmb3VuZCBpcyAkbnVsbCwgbmV2ZXIgYW4gZXJyb3IuCmZ1bmN0aW9uIEdldC1CaXRzSm9iQnlJZCgkZm5fSWQpIHsKICAgICRmbl93YW50ID0gKFtzdHJpbmddJGZuX0lkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9oaXQgPSBAKEdldC1CaXRzVHJhbnNmZXIgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSm9iSWQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5faGl0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX2hpdFswXQp9CmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkZm5fb2ssICRmbl9kYXRhLCAkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgICRmbl9yID0gW29yZGVyZWRdQHsgb2sgPSAkZm5fb2s7IHZlcnNpb24gPSAkdmVyc2lvbjsgZGF0YSA9ICRmbl9kYXRhOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgtbm90ICRmbl9vaykgeyAkZm5fci5lcnJvciA9IFtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fY29kZTsgbWVzc2FnZSA9ICRmbl9tZXNzYWdlIH0gfQogICAgW0NvbnNvbGVdOjpPdXQuV3JpdGVMaW5lKCdFQVNZUk1NLVdJTk1PRC1SRVNVTFQtVjEgJyArIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3IgLUNvbXByZXNzIC1EZXB0aCA4KSkKfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICBXcml0ZS1SZXN1bHQgJGZhbHNlICRudWxsICRmbl9jb2RlICRmbl9tZXNzYWdlCiAgICBleGl0IDAKfQpmdW5jdGlvbiBUZXN0LVBhcmFtKCRmbl9uYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAkcC5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkKfQpmdW5jdGlvbiBHZXQtVGV4dCgkZm5fbywgJGZuX25hbWUpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX28gJGZuX25hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl92Cn0KZnVuY3Rpb24gR2V0LVV0Y1RleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl92KS5Ub1VuaXZlcnNhbFRpbWUoKS5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzc1onKQp9CiMgQW4gZW51bSdzIG5hbWUgYXMgc25ha2VfY2FzZSB0ZXh0ICgiUnVubmluZ0NyaXRpY2FsIiBpcyAicnVubmluZ19jcml0aWNhbCIpLiBTdGF0ZXMsIGhlYWx0aCBhbmQgc3RhdHVzZXMgYXJlIHJlYWQgYXMgZW51bXMgYW5kCiMgbmV2ZXIgYXMgdGhlIHdvcmRzIGEgY21kbGV0IHByaW50cywgd2hpY2ggYSBsYW5ndWFnZSBwYWNrIHRyYW5zbGF0ZXMgKEFEUi0wMDk5IHNlY3Rpb24gNS4xKS4KZnVuY3Rpb24gQ29udmVydFRvLUVudW1UZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtyZWdleF06OlJlcGxhY2UoJGZuX3YuVG9TdHJpbmcoKSwgJyg/PD1bYS16MC05XSkoPz1bQS1aXSknLCAnXycpKS5Ub0xvd2VySW52YXJpYW50KCkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tR3VpZFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KIyBBIE1BQyBhcyBhYTpiYjpjYzpkZDplZTpmZiwgb3IgJycgZm9yIGFuIHVuYXNzaWduZWQgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTWFjVGV4dCgkZm5fdikgewogICAgJGZuX3MgPSAoW3N0cmluZ10kZm5fdikuUmVwbGFjZSgnLScsICcnKS5SZXBsYWNlKCc6JywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9zLkxlbmd0aCAtbmUgMTIgLW9yICRmbl9zIC1lcSAnMDAwMDAwMDAwMDAwJykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICgkZm5fcyAtcmVwbGFjZSAnKC4uKSg/ISQpJywgJyQxOicpCn0KIyBDb21wYWN0IEpTT04gb2YgYSB2YWx1ZSBhcyB0ZXh0LCBhdCBtb3N0IDMsOTAwIGNoYXJhY3RlcnMsIGZvciBhIHJlc3VsdCdzIG9sZCBhbmQgbmV3IHZhbHVlcyAodGhlIGF1ZGl0IGNvcGllcyBvbmx5IHRleHQpLgpmdW5jdGlvbiBDb252ZXJ0VG8tQXVkaXRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fdCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdiAtQ29tcHJlc3MgLURlcHRoIDYKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDM5MDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzg5NykgKyAnLi4uJyB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyBBIENJTSBtZXRob2QncyByZXR1cm4gY29kZTogMCBpcyBkb25lLCA0MDk2IHN0YXJ0ZWQgYSBqb2IuIFRoZSBvdGhlcnMgYXJlIEh5cGVyLVYncyBvd24sIG1hcHBlZCBieSBudW1iZXIsIG5ldmVyIGJ5IHRleHQuCmZ1bmN0aW9uIFN0b3AtRm9yQ2ltQ29kZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMzI3NjggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZXBvcnRlZCB0aGF0IHRoZSBvcGVyYXRpb24gZmFpbGVkLicgfQogICAgICAgIDMyNzY5IHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgICAgICAzMjc3MCB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgSHlwZXItViB2ZXJzaW9uIGRvZXMgbm90IHN1cHBvcnQgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3MyB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlZnVzZWQgYSBwYXJhbWV0ZXIgb2YgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NCB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ1RoZSBvYmplY3QgaXMgaW4gdXNlIGJ5IGFub3RoZXIgSHlwZXItViBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzUgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQogICAgICAgIDMyNzc4IHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfbWVtb3J5JyAnVGhlIGhvc3QgZG9lcyBub3QgaGF2ZSBlbm91Z2ggbWVtb3J5IGZvciB0aGlzLicgfQogICAgICAgIDMyNzc5IHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdIeXBlci1WIGNvdWxkIG5vdCBmaW5kIHRoZSBmaWxlLicgfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdIeXBlci1WIHJldHVybmVkIGNvZGUgJyArIFtzdHJpbmddJGZuX0NvZGUgKyAnLicpCn0KIyBBIGNhdWdodCBlcnJvciwgbWFwcGVkIGJ5IHRoZSBleGNlcHRpb24ncyB0eXBlLCBpdHMgZXJyb3IgY2F0ZWdvcnkgKGFuIGVudW0pIGFuZCwgd2hlcmUgaXQgY2FycmllcyBvbmUsIEh5cGVyLVYncyBudW1lcmljCiMgY29kZS4gVGhlIG1lc3NhZ2UgaXMgY29waWVkIGFzIGRpc3BsYXkgdGV4dCBvbmx5IGFuZCBpcyBuZXZlciByZWFkIHRvIGRlY2lkZSBhbnl0aGluZy4KZnVuY3Rpb24gU3RvcC1Gb3JIeXBlclZFcnJvcigkZm5fZXJyKSB7CiAgICAkZm5fZXggPSAkZm5fZXJyLkV4Y2VwdGlvbgogICAgJGZuX3QgPSAkZm5fZXguR2V0VHlwZSgpLk5hbWUKICAgICRmbl9jYXQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyLkNhdGVnb3J5SW5mbykgeyAkZm5fY2F0ID0gJGZuX2Vyci5DYXRlZ29yeUluZm8uQ2F0ZWdvcnkuVG9TdHJpbmcoKSB9CiAgICBpZiAoJGZuX3QgLWVxICdVbmF1dGhvcml6ZWRBY2Nlc3NFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnUGVybWlzc2lvbkRlbmllZCcpIHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgIGlmICgkZm5fdCAtZXEgJ0ZpbGVOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl90IC1lcSAnRGlyZWN0b3J5Tm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnT2JqZWN0Tm90Rm91bmQnKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgaWYgKCRmbl9jYXQgLWVxICdSZXNvdXJjZUV4aXN0cycpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBbiBvYmplY3Qgd2l0aCB0aGF0IG5hbWUgYWxyZWFkeSBleGlzdHMuJyB9CiAgICAkZm5fY29kZSA9IEdldC1Qcm9wICRmbl9leCAnRXJyb3JDb2RlJwogICAgaWYgKCRudWxsIC1uZSAkZm5fY29kZSkgewogICAgICAgICRmbl9uID0gMAogICAgICAgIGlmIChbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fY29kZSwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ2UgMzI3NjggLWFuZCAkZm5fbiAtbGUgMzI3NzkpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9uIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjdGlvbiBmYWlsZWQ6ICcgKyAkZm5fdCArICc6ICcgKyAkZm5fZXguTWVzc2FnZSkKfQoKIyBUaGUgZmlyc3QgbGluZSBvZiBldmVyeSBIeXBlci1WIHNjcmlwdCBleGNlcHQgc3RhdHVzIGFuZCB0b29sc19pbnN0YWxsOiByZWZ1c2VzLCBpbiB0aGlzIG9yZGVyLCBhbiBPUyBvbGRlciB0aGFuIFNlcnZlciAyMDE2LAojIG1pc3NpbmcgUG93ZXJTaGVsbCB0b29scyBhbmQgYSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIHRoYXQgZG9lcyBub3QgcnVuLgpmdW5jdGlvbiBJbXBvcnQtSHlwZXJWIHsKICAgICRmbl9idWlsZCA9IFtpbnRdKEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbSkuQnVpbGROdW1iZXIKICAgIGlmICgkZm5fYnVpbGQgLWx0IDE0MzkzKSB7IFN0b3AtV2l0aCAnb3NfdW5zdXBwb3J0ZWQnICdIeXBlci1WIG1hbmFnZW1lbnQgbmVlZHMgV2luZG93cyBTZXJ2ZXIgMjAxNiBvciBsYXRlci4nIH0KICAgIGlmICgtbm90IChHZXQtTW9kdWxlIC1MaXN0QXZhaWxhYmxlIC1OYW1lIEh5cGVyLVYpKSB7CiAgICAgICAgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ1RoZSBIeXBlci1WIFBvd2VyU2hlbGwgdG9vbHMgYXJlIG5vdCBpbnN0YWxsZWQgb24gdGhpcyBjb21wdXRlci4nCiAgICB9CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgdm1tcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IFN0b3AtV2l0aCAnaHlwZXJ2X25vdF9ydW5uaW5nJyAnVGhlIEh5cGVyLVYgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSBpcyBub3QgcnVubmluZy4nIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgSHlwZXItViAtRXJyb3JBY3Rpb24gU3RvcAp9CgojIE9iamVjdHMgYXJlIGZvdW5kIGJ5IHRoZWlyIElELCBuZXZlciBieSBhIG5hbWUgYSBjbWRsZXQgY291bGQgcmVhZCBhcyBhIHdpbGRjYXJkOiB0aGUgSUQgaXMgcGFyc2VkIGFzIGEgR1VJRCwgdGhlIGNtZGxldCBnZXRzCiMgLUlkLCBhbmQgZXhhY3RseSBvbmUgb2JqZWN0IG11c3QgY29tZSBiYWNrLiBBIG5hbWUgaXMgb25seSBldmVyIGNvbXBhcmVkIHdpdGggLWNlcS4KZnVuY3Rpb24gQ29udmVydFRvLVRhcmdldEd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9nCn0KZnVuY3Rpb24gR2V0LVRhcmdldFZtKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTSAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJGZuX3ZtID0gJGZuX2ZvdW5kWzBdCiAgICBpZiAoJGZuX05hbWUgLW5lICcnIC1hbmQgLW5vdCAoW3N0cmluZ10kZm5fdm0uTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgU3RvcC1XaXRoICd2bV9yZW5hbWVkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBoYXMgYmVlbiByZW5hbWVkLiBSZWFkIHRoZSBsaXN0IGFnYWluLicKICAgIH0KICAgIHJldHVybiAkZm5fdm0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0U3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgc3dpdGNoIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldENoZWNrcG9pbnQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KIyBBbiBhZGFwdGVyIG9yIGFuIGludGVncmF0aW9uIHNlcnZpY2Ugb2Ygb25lIFZNOiBtYXRjaGVkIHdpdGggLWVxIG9uIGl0cyBJRCwgb3Igb24gdGhlIEdVSUQgYXQgdGhlIGVuZCBvZiBpdHMgSUQuCmZ1bmN0aW9uIEdldC1UYXJnZXRBZGFwdGVyKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0SW50ZWdyYXRpb24oJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KCiMgV2hhdCB0aGUgc2VydmVyIGFsc28gY2hlY2tzIG9uIGl0cyBsYXN0IHJlYWQgb2YgdGhlIGhvc3Q6IGEgY2hhbmdlIHRvIGEgY2x1c3RlcmVkIG9yIHNoaWVsZGVkIFZNIGlzIHJlZnVzZWQgaGVyZSB0b28uCmZ1bmN0aW9uIFRlc3QtVm1TaGllbGRlZCgkZm5fVm0pIHsKICAgIHRyeSB7IHJldHVybiAoKEh5cGVyLVZcR2V0LVZNU2VjdXJpdHkgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU3RvcCkuU2hpZWxkZWQgLWVxICR0cnVlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtQ2hhbmdlYWJsZSgkZm5fVm0pIHsKICAgIGlmICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKSB7IFN0b3AtV2l0aCAnY2x1c3RlcmVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgY2x1c3RlcmVkLiBNYW5hZ2UgaXQgaW4gRmFpbG92ZXIgQ2x1c3RlciBNYW5hZ2VyLicgfQogICAgaWYgKFRlc3QtVm1TaGllbGRlZCAkZm5fVm0pIHsgU3RvcC1XaXRoICdzaGllbGRlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIHNoaWVsZGVkOyBFYXN5Uk1NIGRvZXMgbm90IGNoYW5nZSBpdC4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmdbXV0kZm5fQWxsb3dlZCkgewogICAgaWYgKCRmbl9BbGxvd2VkIC1ub3Rjb250YWlucyAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkpIHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1PZmYoJGZuX1ZtKSB7CiAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpIC1uZSAnb2ZmJykgeyBTdG9wLVdpdGggJ3ZtX211c3RfYmVfb2ZmJyAnVHVybiB0aGUgdmlydHVhbCBtYWNoaW5lIG9mZiBmaXJzdDsgSHlwZXItViBkb2VzIG5vdCBhbGxvdyB0aGlzIGNoYW5nZSB3aGlsZSBpdCBydW5zLicgfQp9CiMgVk1NUyBtYXkgYmUgbWVyZ2luZywgZXhwb3J0aW5nIG9yIHNuYXBzaG90dGluZzogaXRzIHNlY29uZGFyeSBvcGVyYXRpb25hbCBzdGF0dXMgKGFuIGVudW0pIHNheXMgc28sIEVhc3lSTU0ncyBvd24gcnVuIHRhYmxlIGRvZXMgbm90LgpmdW5jdGlvbiBUZXN0LVZtQnVzeSgkZm5fVm0pIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1ZtLlNlY29uZGFyeU9wZXJhdGlvbmFsU3RhdHVzKSkgewogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3MgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnTm9uZScgLWFuZCAkZm5fcy5Ub1N0cmluZygpIC1uZSAnT2snKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQXNzZXJ0LVZtTm90QnVzeSgkZm5fVm0pIHsKICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fVm0pIHsgU3RvcC1XaXRoICd2bV9idXN5JyAnSHlwZXItViBpcyBzdGlsbCB3b3JraW5nIG9uIHRoaXMgdmlydHVhbCBtYWNoaW5lLiBGb2xsb3cgaXQgaW4gVGFza3MuJyB9Cn0KIyBBIFZNIHRoYXQgY3JlYXRpb24gbGVmdCBoYWxmLW1hZGUgY2FycmllcyB0aGUgbWFya2VyIGluIGl0cyBub3RlcyB1bnRpbCB0aGUgbGFzdCBzdGVwLgpmdW5jdGlvbiBUZXN0LVZtSW5jb21wbGV0ZSgkZm5fVm0pIHsKICAgIHJldHVybiAoW3N0cmluZ10kZm5fVm0uTm90ZXMpLlN0YXJ0c1dpdGgoJ0Vhc3lSTU06Y3JlYXRpbmc6JywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKQp9CiMgV2FpdHMgYXQgbW9zdCB0aGlzIG1hbnkgc2Vjb25kcyAoNjAgYXQgbW9zdCkgZm9yIGEgc3RhdGU7IHJldHVybnMgdGhlIFZNIGFzIGl0IGlzIHRoZW4uCmZ1bmN0aW9uIFdhaXQtVm1TdGF0ZSgkZm5fVm0sIFtzdHJpbmddJGZuX1dhbnQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgIGlmICgkZm5fU2Vjb25kcyAtZ3QgNjApIHsgJGZuX1NlY29uZHMgPSA2MCB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9jdXIgPSAkZm5fVm0KICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9jdXIgPSBIeXBlci1WXEdldC1WTSAtSWQgJGZuX1ZtLklkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX2N1ci5TdGF0ZSkgLWVxICRmbl9XYW50IC1vciBbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZuX2N1ciB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KfQoKIyBBIENJTSBtZXRob2QgdGhhdCBzdGFydHMgYSBWTU1TIGpvYjogdGhlIHJldHVybiB2YWx1ZSAwIGlzIGRvbmUgYW5kIDQwOTYgaXMgYSBqb2IgdGhhdCBUYXNrcyBmb2xsb3dzLiBUaGUgcmVzdWx0IGlzCiMge2RvbmUsIGpvYklkfTsgYW55IG90aGVyIHZhbHVlIGlzIGEgcmVmdXNhbC4KZnVuY3Rpb24gR2V0LUpvYlJlc3VsdCgkZm5fUmVzdWx0KSB7CiAgICAkZm5fcnYgPSBbaW50XSRmbl9SZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkZm5fcnYgLWVxIDApIHsgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgam9iSWQgPSAnJyB9IH0KICAgIGlmICgkZm5fcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9ydiB9CiAgICAkZm5faWQgPSAnJwogICAgJGZuX2pvYiA9IEdldC1Qcm9wICRmbl9SZXN1bHQgJ0pvYicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2pvYikgeyAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1Qcm9wICRmbl9qb2IgJ0luc3RhbmNlSUQnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICRmYWxzZTsgam9iSWQgPSAkZm5faWQgfQp9CmZ1bmN0aW9uIFN0YXJ0LVZtbXNKb2IoJGZuX1RhcmdldCwgW3N0cmluZ10kZm5fTWV0aG9kLCAkZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRmbl9UYXJnZXQgLU1ldGhvZE5hbWUgJGZuX01ldGhvZCAtQXJndW1lbnRzICRmbl9Bcmd1bWVudHMgLUVycm9yQWN0aW9uIFN0b3AKICAgIHJldHVybiAoR2V0LUpvYlJlc3VsdCAkZm5fcikKfQoKIyBQYXRoczogYSBmaXhlZCB2b2x1bWUsIG5vbmUgb2YgdGhlIHN5c3RlbSBmb2xkZXJzLCBubyA4LjMgc2hvcnQgbmFtZSBhbmQgbm8gcmVwYXJzZSBwb2ludCwgc28gdGhlIHBhdGggbWVhbnMgd2hhdCBpdCBzYXlzLgojIFBvd2VyU2hlbGwgNS4xIGhhcyBubyBmaW5hbC1wYXRoIGNhbGwgd2l0aG91dCBBZGQtVHlwZSwgc28gYSBzaG9ydCBuYW1lIG9yIGEgbGluayBpcyByZWZ1c2VkLCBub3QgcmVzb2x2ZWQuIFRoZSB0d28gZGVmYXVsdAojIGZvbGRlcnMgb2YgSHlwZXItViB1bmRlciBQcm9ncmFtRGF0YSBhcmUgYWxsb3dlZC4KZnVuY3Rpb24gR2V0LVBhdGhSZWFzb24oW3N0cmluZ10kZm5fUGF0aCwgW2Jvb2xdJGZuX0FsbG93U3RhZ2luZyA9ICRmYWxzZSkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtbHQgMyAtb3IgJGZuX1BhdGggLW5vdG1hdGNoICdeW0EtWmEtel06XFwnKSB7IHJldHVybiAnVGhlIHBhdGggbXVzdCBzdGFydCB3aXRoIGEgZHJpdmUgbGV0dGVyLCBhcyBDOlwuJyB9CiAgICBpZiAoJGZuX1BhdGguSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JykpIC1nZSAwIC1vciAkZm5fUGF0aC5JbmRleE9mKCc6JywgMikgLWdlIDApIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0KICAgICRmbl9mdWxsID0gJycKICAgIHRyeSB7ICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgcGF0aCBpcyBub3QgdmFsaWQuJyB9CiAgICAkZm5fZGkgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBkcml2ZSBpcyBub3QgdGhlcmUuJyB9CiAgICBpZiAoJGZuX2RpLkRyaXZlVHlwZS5Ub1N0cmluZygpIC1uZSAnRml4ZWQnKSB7IHJldHVybiAnT25seSBhIGZpeGVkIGRpc2sgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgdXNlZC4nIH0KICAgICRmbl9zZWdtZW50cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fc2VnbWVudHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgICMgQSBmb2xkZXIgdGhhdCBob2xkcyBhIHdyaXRlIGluIHByb2dyZXNzIGlzIG5ldmVyIGEgcGxhY2UgdG8gcmVhZCBmcm9tIG9yIGJ1aWxkIG9uIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpLgogICAgICAgIGlmICgtbm90ICRmbl9BbGxvd1N0YWdpbmcgLWFuZCAkZm5fc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBpcyBzdGlsbCBiZWluZyB3cml0dGVuLCBhbmQgaXMgbm90IHVzZWQuJyB9CiAgICB9CiAgICAkZm5fZGF0YSA9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpCiAgICAkZm5fb3duID0gQCgoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xIeXBlci1WJyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXFZpcnR1YWwgSGFyZCBEaXNrcycpKQogICAgJGZuX2luT3duID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fbyBpbiAkZm5fb3duKSB7IGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX28sICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9vICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkgeyAkZm5faW5Pd24gPSAkdHJ1ZSB9IH0KICAgIGlmICgtbm90ICRmbl9pbk93bikgewogICAgICAgICRmbl9ibG9ja2VkID0gQChbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdXaW5kb3dzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXNYODYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0JykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2IgaW4gJGZuX2Jsb2NrZWQpIHsKICAgICAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGJlbG9uZ3MgdG8gV2luZG93cyBvciB0byBhIHByb2dyYW0gYW5kIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ14oRWFzeVJNTXxFYXN5UGF0Y2gpJykgeyByZXR1cm4gJ0FuIEVhc3lSTU0gZm9sZGVyIGlzIG5vdCB1c2VkIGZvciB2aXJ0dWFsIG1hY2hpbmVzLicgfQogICAgICAgIH0KICAgIH0KICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAnVGhlIHBhdGggZ29lcyB0aHJvdWdoIGEgbGluayAoYSByZXBhcnNlIHBvaW50KSwgd2hpY2ggaXMgbm90IGFsbG93ZWQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBBc3NlcnQtSG9zdFBhdGgoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1QYXRoUmVhc29uICRmbl9QYXRoCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICRmbl93aHkgfQp9CgojIEZyZWUgc3BhY2UgYWZ0ZXIgYSB3cml0ZSBtdXN0IHN0YXkgYXQgb3IgYWJvdmUgdGhlIGxhcmdlciBvZiAxMCBwZXJjZW50IG9mIHRoZSB2b2x1bWUgYW5kIDIwIEdpQjogSHlwZXItViBwYXVzZXMgZXZlcnkgVk0gb24gYQojIGZ1bGwgdm9sdW1lLiAkZm5fQnl0ZXMgaXMgd2hhdCB0aGUgY2hhbmdlIHdpbGwgd3JpdGUuCiMgVGhlIHNpemUgYW5kIGZyZWUgc3BhY2Ugb2YgdGhlIHZvbHVtZSBvZiBhIHBhdGggKGEgc2VhbTogdGhlIGhhcm5lc3MgcmVwbGFjZXMgaXQgd2l0aCBhIGZpeGVkIHZvbHVtZSBzbyB0aGUgcmVzZXJ2ZSBpcyBhbHdheXMgY2hlY2tlZCkuCmZ1bmN0aW9uIEdldC1Wb2x1bWVTcGFjZShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9QYXRoLlN1YnN0cmluZygwLCAxKSkKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgdG90YWwgPSBbbG9uZ10kZm5fZGkuVG90YWxTaXplOyBmcmVlID0gW2xvbmddJGZuX2RpLkF2YWlsYWJsZUZyZWVTcGFjZSB9Cn0KIyBXaGF0IHRoZSBvdGhlciBvcGVuIG9wZXJhdGlvbnMgaGF2ZSByZXNlcnZlZCBvbiB0aGUgdm9sdW1lIG9mIGEgcGF0aDogdGhlIHNlcnZlciBzZW5kcyBfcmVzZXJ2ZWQgYXMgeyI8bG93ZXItY2FzZSBkcml2ZSBsZXR0ZXI+IjogYnl0ZXN9CiMgKGNvbnRyYWN0IHNlY3Rpb24gNCk7IHRoZSBib2R5IHBhc3NlcyBpdCBpbiBhcyAkZm5fUmVzZXJ2ZWQgKEdldC1Qcm9wICRwICdfcmVzZXJ2ZWQnKSwgYmVjYXVzZSBhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHAgaXRzZWxmICh0aGUgQVNUIGNoZWNrCiMgZm9sbG93cyBhIHZhbHVlIG1hZGUgZnJvbSAkcCBieSB2YXJpYWJsZSBuYW1lIHRocm91Z2ggdGhlIHdob2xlIHNjcmlwdCkuIEEgJG51bGwsIGEgbWlzc2luZyBrZXkgb3IgYSB2YWx1ZSB0aGF0IGlzIG5vIG51bWJlciBpcyBub25lLgpmdW5jdGlvbiBHZXQtUmVzZXJ2ZWRCeXRlcyhbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVzZXJ2ZWQpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yICRudWxsIC1lcSAkZm5fUmVzZXJ2ZWQpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fUmVzZXJ2ZWQgJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fbiA9IFtsb25nXTAKICAgIGlmICgtbm90IFtsb25nXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLCBbcmVmXSRmbl9uKSAtb3IgJGZuX24gLWx0IDApIHsgcmV0dXJuIFtsb25nXTAgfQogICAgcmV0dXJuICRmbl9uCn0KZnVuY3Rpb24gR2V0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3ZvbCA9IEdldC1Wb2x1bWVTcGFjZSAkZm5fUGF0aAogICAgJGZuX3Jlc2VydmUgPSBbbG9uZ11bbWF0aF06Ok1heChbZG91YmxlXSgkZm5fdm9sLnRvdGFsIC8gMTApLCBbZG91YmxlXSgyMEdCKSkKICAgICRmbl9vdGhlciA9IEdldC1SZXNlcnZlZEJ5dGVzICRmbl9QYXRoICRmbl9SZXNlcnZlZAogICAgJGZuX2FmdGVyID0gW2xvbmddJGZuX3ZvbC5mcmVlIC0gJGZuX290aGVyIC0gJGZuX0J5dGVzCiAgICByZXR1cm4gW29yZGVyZWRdQHsgb2sgPSAoJGZuX2FmdGVyIC1nZSAkZm5fcmVzZXJ2ZSk7IGZyZWVCeXRlcyA9IFtsb25nXSRmbl92b2wuZnJlZTsgcmVzZXJ2ZUJ5dGVzID0gJGZuX3Jlc2VydmU7IHJlc2VydmVkQnl0ZXMgPSAkZm5fb3RoZXI7IGFmdGVyQnl0ZXMgPSAkZm5fYWZ0ZXIgfQp9CmZ1bmN0aW9uIEFzc2VydC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl9zID0gR2V0LVNwYWNlUmVzZXJ2ZSAkZm5fUGF0aCAkZm5fQnl0ZXMgJGZuX1Jlc2VydmVkCiAgICBpZiAoLW5vdCAkZm5fcy5vaykgeyBTdG9wLVdpdGggJ2luc3VmZmljaWVudF9zcGFjZScgJ1RoZXJlIGlzIG5vdCBlbm91Z2ggZnJlZSBzcGFjZSBvbiB0aGF0IGRpc2s7IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IHZpcnR1YWwgbWFjaGluZSBvbiBhIGZ1bGwgZGlzay4nIH0KfQoKIyBFdmVyeSBmaWxlIGFueSBWTSBvciBjaGVja3BvaW50IHVzZXMsIGZvdW5kIG9uY2U6IGVhY2ggaGFyZCBkaXNrIGFuZCB0aGUgcGFyZW50cyB1cCBpdHMgY2hhaW4sIGVhY2ggRFZELCBhbmQgdGhlIHBhcmVudHMKIyB0aGF0IHVuYXR0YWNoZWQgZGlmZmVyZW5jaW5nIGRpc2tzIGluIHRoZSB1c3VhbCBmb2xkZXJzIG5hbWUuIEVhY2ggZmlsZSBsaXN0cyB3aG8gdXNlcyBpdCAoe2tpbmQsIGlkLCBuYW1lfTogdm0sIGNoZWNrcG9pbnQsCiMgZHZkLCBwYXJlbnQgb2YgYW4gb3duZXIsIGNoaWxkIGRpc2spLiBBIGRpc2sgb3V0c2lkZSB0aGUgZm9sZGVycyBpdCBzY2Fucywgd2hvc2UgY2hpbGQgaXMgbm90IGF0dGFjaGVkIGFueXdoZXJlLCBpcyBub3QKIyBmb3VuZCwgYW5kIHRoZSBkaWFsb2dzIHNheSBzby4KZnVuY3Rpb24gQWRkLURpc2tVc2UoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gPSBAKCkgfQogICAgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSArPSBbcHNjdXN0b21vYmplY3RdQHsga2luZCA9ICRmbl9LaW5kOyBpZCA9ICRmbl9Pd25lcklkOyBuYW1lID0gJGZuX093bmVyTmFtZSB9Cn0KZnVuY3Rpb24gR2V0LVZoZEluZm8oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9Vc2UuVmhkLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiAkZm5fVXNlLlZoZFskZm5fa2V5XSB9CiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IEh5cGVyLVZcR2V0LVZIRCAtUGF0aCAkZm5fUGF0aCAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fVXNlLlZoZFskZm5fa2V5XSA9ICRmbl9pbmZvCiAgICByZXR1cm4gJGZuX2luZm8KfQpmdW5jdGlvbiBBZGQtRGlza0NoYWluKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgJGZuX2N1ciA9ICRmbl9QYXRoCiAgICAkZm5fa2luZCA9ICRmbl9LaW5kCiAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0IDY0IC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fY3VyKTsgJGZuX2krKykgewogICAgICAgIEFkZC1EaXNrVXNlICRmbl9Vc2UgJGZuX2N1ciAkZm5fa2luZCAkZm5fT3duZXJJZCAkZm5fT3duZXJOYW1lCiAgICAgICAgJGZuX2tpbmQgPSAncGFyZW50JwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fY3VyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faW5mbykgeyBicmVhayB9CiAgICAgICAgJGZuX2N1ciA9IFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aAogICAgfQp9CmZ1bmN0aW9uIEFkZC1EaXNrRm9sZGVyKCRmbl9Vc2UsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLkV4dGVuc2lvbiAtbWF0Y2ggJ15cLih2aGR8dmhkeHxhdmhkfGF2aGR4KSQnIH0pCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsKICAgICAgICBpZiAoJGZuX1VzZS5TY2FubmVkIC1nZSAyMDAwKSB7ICRmbl9Vc2UuVHJ1bmNhdGVkID0gJHRydWU7IHJldHVybiB9CiAgICAgICAgJGZuX1VzZS5TY2FubmVkKysKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2YuRnVsbE5hbWUKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9pbmZvIC1hbmQgLW5vdCBbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eShbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpKSB7CiAgICAgICAgICAgIEFkZC1EaXNrQ2hhaW4gJGZuX1VzZSAoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSAnY2hpbGQnICcnICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1EaXNrVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX3VzZSA9IEB7IEZpbGVzID0gQHt9OyBWaGQgPSBAe307IFRydW5jYXRlZCA9ICRmYWxzZTsgU2Nhbm5lZCA9IDAgfQogICAgJGZuX3NjYW4gPSBAe30KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ3ZtJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl92bS5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdjaGVja3BvaW50JyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3MuTmFtZSkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX3ZtLlBhdGgsIFtzdHJpbmddJGZuX3ZtLlNuYXBzaG90RmlsZUxvY2F0aW9uKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgfQogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5faC5WaXJ0dWFsSGFyZERpc2tQYXRoLCBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lUGF0aCkpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZvbGRlcnMpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblsoW3N0cmluZ10kZm5fZikuVG9Mb3dlckludmFyaWFudCgpXSA9IFtzdHJpbmddJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fc2Nhbi5WYWx1ZXMpIHsgQWRkLURpc2tGb2xkZXIgJGZuX3VzZSAkZm5fZiB9CiAgICByZXR1cm4gJGZuX3VzZQp9CiMgV2hvIHVzZXMgYSBmaWxlLCBhcyBhbiBhcnJheSAoZW1wdHkgd2hlbiBubyBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHJlYWNoZXMgaXQpLgpmdW5jdGlvbiBHZXQtRGlza1VzZXJzKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuIEAoKSB9CiAgICByZXR1cm4gQCgkZm5fVXNlLkZpbGVzWyRmbl9rZXldKQp9CgojIEEgcGFnZSBvZiByb3dzOiBzb3J0ZWQgYnkgbmFtZSAoaWdub3JpbmcgY2FzZSkgYW5kIHRoZW4gSUQsIGFmdGVyIHRoZSBjdXJzb3IgIjxpZD58PG5hbWU+IiBvZiB0aGUgbGFzdCByb3cgb2YgdGhlIHByZXZpb3VzCiMgcGFnZSwgYXQgbW9zdCAkZm5fU2l6ZSByb3dzLCBhbmQgY3V0IHNvIHRoYXQgdGhlIEpTT04gc3RheXMgdW5kZXIgJGZuX01heEJ5dGVzLiBSZXR1cm5zIHtpdGVtcywgbmV4dCwgdG90YWx9LgpmdW5jdGlvbiBHZXQtUm93VGV4dCgkZm5fUm93LCBbc3RyaW5nXSRmbl9LZXkpIHsKICAgIGlmICgkZm5fUm93IC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fUm93LkNvbnRhaW5zKCRmbl9LZXkpKSB7IHJldHVybiBbc3RyaW5nXSRmbl9Sb3dbJGZuX0tleV0gfQogICAgICAgIHJldHVybiAnJwogICAgfQogICAgcmV0dXJuIEdldC1UZXh0ICRmbl9Sb3cgJGZuX0tleQp9CmZ1bmN0aW9uIEdldC1Sb3dLZXkoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgkZm5fTmFtZS5Ub0xvd2VySW52YXJpYW50KCkgKyBbc3RyaW5nXVtjaGFyXTEgKyAkZm5fSWQpIH0KZnVuY3Rpb24gR2V0LVNvcnRlZFJvd3MoJGZuX1Jvd3MpIHsKICAgICRmbl9yb3dzID0gQCgkZm5fUm93cykKICAgIGlmICgkZm5fcm93cy5Db3VudCAtbHQgMikgeyByZXR1cm4gJGZuX3Jvd3MgfQogICAgJGZuX2tleXMgPSBbc3RyaW5nW11dQCgkZm5fcm93cyB8IEZvckVhY2gtT2JqZWN0IHsgR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJF8gJ25hbWUnKSAoR2V0LVJvd1RleHQgJF8gJ2lkJykgfSkKICAgICRmbl9pdGVtcyA9IFtvYmplY3RbXV0kZm5fcm93cwogICAgW0FycmF5XTo6U29ydCgkZm5fa2V5cywgJGZuX2l0ZW1zLCBbU3RyaW5nQ29tcGFyZXJdOjpPcmRpbmFsKQogICAgcmV0dXJuICRmbl9pdGVtcwp9CmZ1bmN0aW9uIExpbWl0LVBhZ2UoJGZuX1Jvd3MsIFtzdHJpbmddJGZuX0FmdGVyLCBbaW50XSRmbl9TaXplLCBbaW50XSRmbl9NYXhCeXRlcykgewogICAgJGZuX3Jvd3MgPSBAKEdldC1Tb3J0ZWRSb3dzICRmbl9Sb3dzKQogICAgJGZuX3RvdGFsID0gJGZuX3Jvd3MuQ291bnQKICAgICRmbl9zdGFydCA9IDAKICAgIGlmICgkZm5fQWZ0ZXIuTGVuZ3RoIC1nZSAzNyAtYW5kICRmbl9BZnRlclszNl0gLWVxICd8JykgewogICAgICAgICRmbl9jdXJzb3IgPSBHZXQtUm93S2V5ICRmbl9BZnRlci5TdWJzdHJpbmcoMzcpICRmbl9BZnRlci5TdWJzdHJpbmcoMCwgMzYpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICRmbl9zdGFydCA9ICRmbl90b3RhbAogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3RvdGFsOyAkZm5faSsrKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXTo6Q29tcGFyZU9yZGluYWwoKEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnbmFtZScpIChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ2lkJykpLCAkZm5fY3Vyc29yKSAtZ3QgMCkgeyAkZm5fc3RhcnQgPSAkZm5faTsgYnJlYWsgfQogICAgICAgIH0KICAgIH0KICAgICRmbl90YWtlID0gW21hdGhdOjpNaW4oJGZuX1NpemUsICRmbl90b3RhbCAtICRmbl9zdGFydCkKICAgIGlmICgkZm5fdGFrZSAtbHQgMCkgeyAkZm5fdGFrZSA9IDAgfQogICAgJGZuX3BhZ2UgPSBAKCkKICAgIGlmICgkZm5fdGFrZSAtZ3QgMCkgeyAkZm5fcGFnZSA9IEAoJGZuX3Jvd3NbJGZuX3N0YXJ0Li4oJGZuX3N0YXJ0ICsgJGZuX3Rha2UgLSAxKV0pIH0KICAgIHdoaWxlICgkZm5fcGFnZS5Db3VudCAtZ3QgMSAtYW5kIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3BhZ2UgLUNvbXByZXNzIC1EZXB0aCA2KS5MZW5ndGggLWd0ICRmbl9NYXhCeXRlcykgewogICAgICAgICRmbl9wYWdlID0gQCgkZm5fcGFnZVswLi4oW2ludF1bbWF0aF06OkZsb29yKCRmbl9wYWdlLkNvdW50ICogMyAvIDQpIC0gMSldKQogICAgfQogICAgJGZuX25leHQgPSAkbnVsbAogICAgaWYgKCRmbl9zdGFydCArICRmbl9wYWdlLkNvdW50IC1sdCAkZm5fdG90YWwpIHsKICAgICAgICAkZm5fbGFzdCA9ICRmbl9wYWdlWyRmbl9wYWdlLkNvdW50IC0gMV0KICAgICAgICAkZm5fbmV4dCA9IChbc3RyaW5nXSRmbl9sYXN0LmlkKSArICd8JyArIChbc3RyaW5nXSRmbl9sYXN0Lm5hbWUpCiAgICB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgaXRlbXMgPSAkZm5fcGFnZTsgbmV4dCA9ICRmbl9uZXh0OyB0b3RhbCA9ICRmbl90b3RhbCB9Cn0KCiMgT25lIHJlYWQgb2YgdGhlIHdob2xlIGhvc3QgZm9yIHRoZSBsaXN0czogb25lIEdldC1WTSwgb25lIHF1ZXJ5IGZvciB0aGUgQklPUyBzZXJpYWxzIG9mIHRoZSByZWFsaXplZCBzZXR0aW5ncyBhbmQgb25lCiMgR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCBmb3IgdGhlIE1BQ3MuIE5vIHBlci1WTSBjYWxsIGFuZCBubyBJUCBhZGRyZXNzZXMgKHRob3NlIGFyZSBpbiB2bV9nZXQpLgpmdW5jdGlvbiBHZXQtVm1JbmRleCB7CiAgICAkZm5fdm1zID0gQChIeXBlci1WXEdldC1WTSkKICAgICRmbl9pZHMgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIikpIHsKICAgICAgICAkZm5faWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuVmlydHVhbFN5c3RlbUlkZW50aWZpZXIpXSA9IFtwc2N1c3RvbW9iamVjdF1AeyBzZXJpYWwgPSBbc3RyaW5nXSRmbl9zLkJJT1NTZXJpYWxOdW1iZXI7IGd1aWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuQklPU0dVSUQgfQogICAgfQogICAgJGZuX21hY3MgPSBAe30KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsKSkgewogICAgICAgIGlmICgkZm5fYS5Jc01hbmFnZW1lbnRPcyAtZXEgJHRydWUgLW9yICRudWxsIC1lcSAkZm5fYS5WTUlkKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fayA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fYS5WTUlkCiAgICAgICAgJGZuX20gPSBDb252ZXJ0VG8tTWFjVGV4dCAkZm5fYS5NYWNBZGRyZXNzCiAgICAgICAgaWYgKCRmbl9tIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKC1ub3QgJGZuX21hY3MuQ29udGFpbnNLZXkoJGZuX2spKSB7ICRmbl9tYWNzWyRmbl9rXSA9IEAoKSB9CiAgICAgICAgJGZuX21hY3NbJGZuX2tdICs9ICRmbl9tCiAgICB9CiAgICByZXR1cm4gQHsgVm1zID0gJGZuX3ZtczsgSWRzID0gJGZuX2lkczsgTWFjcyA9ICRmbl9tYWNzIH0KfQpmdW5jdGlvbiBDb252ZXJ0VG8tVm1Sb3coJGZuX1ZtLCAkZm5fSW5kZXgpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9zZXJpYWwgPSAnJwogICAgaWYgKCRmbl9JbmRleC5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fc2VyaWFsID0gJGZuX0luZGV4Lklkc1skZm5faWRdLnNlcmlhbCB9CiAgICAkZm5fbSA9IEAoKQogICAgaWYgKCRmbl9JbmRleC5NYWNzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX20gPSBAKCRmbl9JbmRleC5NYWNzWyRmbl9pZF0pIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGlkID0gJGZuX2lkCiAgICAgICAgbmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUKICAgICAgICBzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUKICAgICAgICBnZW5lcmF0aW9uID0gW2ludF0kZm5fVm0uR2VuZXJhdGlvbgogICAgICAgIHZlcnNpb24gPSBbc3RyaW5nXSRmbl9WbS5WZXJzaW9uCiAgICAgICAgY3B1Q291bnQgPSBbaW50XSRmbl9WbS5Qcm9jZXNzb3JDb3VudAogICAgICAgIGNwdVVzYWdlID0gW2ludF0kZm5fVm0uQ1BVVXNhZ2UKICAgICAgICBtZW1vcnlBc3NpZ25lZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlBc3NpZ25lZAogICAgICAgIG1lbW9yeURlbWFuZCA9IFtsb25nXSRmbl9WbS5NZW1vcnlEZW1hbmQKICAgICAgICBtZW1vcnlTdGFydHVwID0gW2xvbmddJGZuX1ZtLk1lbW9yeVN0YXJ0dXAKICAgICAgICBkeW5hbWljTWVtb3J5ID0gKCRmbl9WbS5EeW5hbWljTWVtb3J5RW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgdXB0aW1lU2Vjb25kcyA9IFtsb25nXShbdGltZXNwYW5dJGZuX1ZtLlVwdGltZSkuVG90YWxTZWNvbmRzCiAgICAgICAgaGVhcnRiZWF0ID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5IZWFydGJlYXQKICAgICAgICByZXBsaWNhdGlvbkhlYWx0aCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uUmVwbGljYXRpb25IZWFsdGgKICAgICAgICBjbHVzdGVyZWQgPSAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkKICAgICAgICBpbmNvbXBsZXRlID0gKFRlc3QtVm1JbmNvbXBsZXRlICRmbl9WbSkKICAgICAgICBidXN5ID0gKFRlc3QtVm1CdXN5ICRmbl9WbSkKICAgICAgICBiaW9zU2VyaWFsID0gJGZuX3NlcmlhbAogICAgICAgIG1hY3MgPSAkZm5fbQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBGYWlsdXJlIHNhZmV0eSAoQURSLTAwOTkgc2VjdGlvbiAxYiwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKTogdGhlIGpvdXJuYWwsIHRoZSBob3N0IGhvbGQsIHRoZSBqb2IgcmVhZGVycywKIyB0aGUgZmlsZXMgdGhhdCBtdXN0IG5vdCBiZSBkZWxldGVkLCBhbmQgdGhlIHJ1bm5lcidzIGZpbGVzIGFuZCB0YXNrLiBUaGUgam91cm5hbCBhbmQgdGhlIGhvbGRzIGFyZSBpbiB0aGUgcmVnaXN0cnkgdW5kZXIKIyBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyViwgYW5kIGV2ZXJ5IHdyaXRlciB0YWtlcyB0aGUgbWFjaGluZS13aWRlIGpvdXJuYWwgbXV0ZXguIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgcmVnaXN0cnkgYW5kIHRoZSBtdXRleDogaG9zdHJ1bidzIGhlbHBlcnMgKHdpbm1vZC9ob3N0cnVuL3NyYy9saWIudHh0KSB3aXRoIHRoaXMgbW9kdWxlJ3Mgcm9vdCwgdW5kZXIgdG9kYXkncyBuYW1lcyAtLS0tCmZ1bmN0aW9uIEdldC1PcFJlZ2lzdHJ5QmFzZSB7IHJldHVybiAoR2V0LUhvc3RSdW5CYXNlKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtT3BSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIEAoJ09wcycsICdUb21ic3RvbmVzJywgJ0hvbGQnKSB9CmZ1bmN0aW9uIE9wZW4tT3BLZXkoW3N0cmluZ10kZm5fU3ViLCBbYm9vbF0kZm5fV3JpdGUpIHsgcmV0dXJuIChPcGVuLUhvc3RSdW5LZXkgJ0h5cGVyVicgJGZuX1N1YiAkZm5fV3JpdGUpIH0KZnVuY3Rpb24gVGVzdC1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBOZXctT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IE5ldy1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBSZW1vdmUtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IFJlbW92ZS1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIgfQpmdW5jdGlvbiBHZXQtT3BTdWJLZXlOYW1lcyhbc3RyaW5nXSRmbl9TdWIpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gR2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CmZ1bmN0aW9uIFNldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgeyBTZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUgJGZuX1RleHQgfQpmdW5jdGlvbiBSZWFkLU9wSnNvbihbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1PcEpvdXJuYWwgbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1PcEpvdXJuYWwgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnSHlwZXJWJykgfQpmdW5jdGlvbiBVbmxvY2stT3BKb3VybmFsKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQoKIyAtLS0tIHRoZSBob3N0IGhvbGQgKGNvbnRyYWN0IHNlY3Rpb24gMyk6IHdyaXR0ZW4gYmVmb3JlIHRoZSBqb3VybmFsIGVudHJ5LCByZWFkIGJ5IHRoZSBob3N0J3Mgb3duIGNsb2NrIC0tLS0KZnVuY3Rpb24gTmV3LUhvc3RIb2xkT2JqZWN0KFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZtLCAkZm5fTGltaXRzKSB7CiAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBzdGFydGVkQXQgPSAkZm5fbm93CiAgICAgICAgbGFzdFByb2dyZXNzQXQgPSAkZm5fbm93CiAgICAgICAgc3RhbGxlZExpbWl0U2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnc3RhbGxlZExpbWl0U2Vjb25kcycpIDI4ODAwKQogICAgICAgIGNlaWxpbmdTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdjZWlsaW5nU2Vjb25kcycpIDYwNDgwMCkKICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICB2bSA9ICRmbl9WbQogICAgfQp9CmZ1bmN0aW9uIFdyaXRlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQsICRmbl9Ib2xkKSB7CiAgICBOZXctT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkKICAgIFNldC1PcFZhbHVlICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9Ib2xkIC1Db21wcmVzcykKfQpmdW5jdGlvbiBSZW1vdmUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCkgeyBSZW1vdmUtT3BTdWJLZXkgKCdIb2xkXCcgKyAkZm5fT3BJZCkgfQojIExpdmUgd2hlbiBib3RoIGFyZSB0cnVlIGJ5IHRoZSBob3N0J3MgY2xvY2s6IHVuZGVyIHRoZSBjZWlsaW5nIHNpbmNlIGl0IHN0YXJ0ZWQsIGFuZCBub3Qgc3RhbGxlZC4gQSBjbG9jayB0aGF0IHdlbnQgYmFjayBpcyBsaXZlLgojIEEgdmFsdWUgdGhhdCBjYW5ub3QgYmUgcmVhZCBpcyBsaXZlIHRvbzogbm90IGhvbGRpbmcgaXMgdGhlIG9uZSBtaXN0YWtlIHRoYXQgbWF0dGVycy4KZnVuY3Rpb24gVGVzdC1Ib2xkTGl2ZSgkZm5fSG9sZCwgW2RhdGV0aW1lXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5zdGFydGVkQXQKICAgICAgICAkZm5fbGFzdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCAtb3IgJG51bGwgLWVxICRmbl9sYXN0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgJGZuX2FnZSA9ICgkZm5fTm93IC0gJGZuX3N0YXJ0ZWQpLlRvdGFsU2Vjb25kcwogICAgICAgICRmbl9pZGxlID0gKCRmbl9Ob3cgLSAkZm5fbGFzdCkuVG90YWxTZWNvbmRzCiAgICAgICAgcmV0dXJuICgkZm5fYWdlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLmNlaWxpbmdTZWNvbmRzIC1hbmQgJGZuX2lkbGUgLWx0IFtkb3VibGVdJGZuX0hvbGQuc3RhbGxlZExpbWl0U2Vjb25kcykKICAgIH0gY2F0Y2ggeyByZXR1cm4gJHRydWUgfQp9CiMgRXZlcnkgaG9sZCBvbiB0aGlzIGNvbXB1dGVyOiB7b3BJZCwgaG9sZCwgbGl2ZSwgaGFzRW50cnl9LgpmdW5jdGlvbiBHZXQtSG9zdEhvbGRzIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICAkZm5fbm93ID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgJGZuX2hvbGQgPSAkbnVsbAogICAgICAgICRmbl9saXZlID0gJHRydWUKICAgICAgICB0cnkgeyAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX2lkKSAnaG9sZCcgfSBjYXRjaCB7ICRmbl9ob2xkID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2hvbGQpIHsgJGZuX2xpdmUgPSBUZXN0LUhvbGRMaXZlICRmbl9ob2xkICRmbl9ub3cgfQogICAgICAgICRmbl9yb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvcElkID0gJGZuX2lkOyBob2xkID0gJGZuX2hvbGQ7IGxpdmUgPSAkZm5fbGl2ZTsgaGFzRW50cnkgPSAoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX2lkKSkgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KZnVuY3Rpb24gVGVzdC1Ib3N0SG9sZCB7CiAgICBmb3JlYWNoICgkZm5faCBpbiBAKEdldC1Ib3N0SG9sZHMpKSB7IGlmICgkZm5faC5saXZlKSB7IHJldHVybiAkdHJ1ZSB9IH0KICAgIHJldHVybiAkZmFsc2UKfQojIENoYW5nZXMgZmllbGRzIG9mIGEgaG9sZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gU2V0LUhvc3RIb2xkRmllbGRzKFtzdHJpbmddJGZuX09wSWQsICRmbl9GaWVsZHMpIHsKICAgICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnCiAgICBpZiAoJG51bGwgLWVxICRmbl9ob2xkKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKCRmbl9GaWVsZHMuS2V5cykpIHsgU2V0LVByb3AgJGZuX2hvbGQgKFtzdHJpbmddJGZuX2spICRmbl9GaWVsZHNbJGZuX2tdIH0KICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCn0KCiMgLS0tLSB0aGUgam91cm5hbCBlbnRyeSAoY29udHJhY3Qgc2VjdGlvbiAxKSAtLS0tCmZ1bmN0aW9uIFJlYWQtT3BFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1PcEpzb24gKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIHRoZSBlbnRyeTogcmV2aXNpb24gcGx1cyBvbmUsIHRoZSBib290IHRpbWUgYW5kIHRoZSB0aW1lIG9mIHRoZSB3cml0ZSwgZmx1c2hlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gV3JpdGUtT3BFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0kZm5fRS5yZXZpc2lvbiArIDEpCiAgICBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3RleHQgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMgogICAgaWYgKCRmbl90ZXh0Lkxlbmd0aCAtZ3QgMjYyMTQ0KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIGlzIHRvbyBsYXJnZS4nIH0KICAgIFNldC1PcFZhbHVlICgnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQpICdlbnRyeScgJGZuX3RleHQKICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFN0ZXBPYmplY3QoW2ludF0kZm5fSW5kZXgsICRmbl9EZWYpIHsKICAgICRmbl9vbkZhaWwgPSAnaW50ZXJydXB0JwogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdvbkZhaWwnKSAtZXEgJ2VuZCcpIHsgJGZuX29uRmFpbCA9ICdlbmQnIH0KICAgICRmbl9yb2xsYmFjayA9ICRudWxsCiAgICBpZiAoW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3JvbGxiYWNrJykgLW5lICcnKSB7ICRmbl9yb2xsYmFjayA9IFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBpbmRleCA9ICRmbl9JbmRleAogICAgICAgIG5hbWUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnbmFtZScpCiAgICAgICAgdGl0bGUgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAndGl0bGUnKQogICAgICAgIHN0YXRlID0gJ3BlbmRpbmcnCiAgICAgICAgd3JpdGluZyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ3dyaXRpbmcnKSAtZXEgJHRydWUpCiAgICAgICAgYXRvbWljID0gKChHZXQtRmllbGQgJGZuX0RlZiAnYXRvbWljJykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIG9wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICAgICBraW5kID0gW3N0cmluZ10kZm5fRS5raW5kCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10kZm5fRS5hY3Rpb24KICAgICAgICB2bUlkID0gJGZuX0Uudm1JZAogICAgICAgIHN0YXRlID0gW3N0cmluZ10kZm5fRS5zdGF0ZQogICAgICAgIGVuZGVkQXQgPSAkZm5fRS5lbmRlZEF0CiAgICAgICAgZXBvY2ggPSBbaW50XSRmbl9FLmVwb2NoCiAgICAgICAgdG9tYnN0b25lZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIGEgam9iIHRoYXQgbG9zdCBpdHMgSUQsIG9yICRudWxsLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KCmZ1bmN0aW9uIEdldC1SdW5uZXJTZWNvbmRzIHsgcmV0dXJuIDUgfQoKIyAtLS0tIGNhbGxpbmcgYSBmdW5jdGlvbiBvZiBhIHN0ZXBzIGZpbGUgYnkgbmFtZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGVwRnVuY3Rpb24oW3N0cmluZ10kTmFtZSwgJEUsICRTdGVwLCAkRXh0cmEpIHsKICAgICRjbWQgPSBHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGNtZCkgeyByZXR1cm4gJG51bGwgfQogICAgJG91dCA9IEAoJGNtZC5TY3JpcHRCbG9jay5JbnZva2UoJEUsICRTdGVwLCAkRXh0cmEpKQogICAgaWYgKCRvdXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgICRsYXN0ID0gJG91dFskb3V0LkNvdW50IC0gMV0KICAgICMgYSBoYXNodGFibGUgb3IgYSBzdHJpbmcgY29tZXMgYmFjayB3cmFwcGVkOyBhIFtwc2N1c3RvbW9iamVjdF0gbXVzdCBzdGF5IGFzIGl0IGlzIChpdHMgQmFzZU9iamVjdCBoYXMgbm8gcHJvcGVydGllcykKICAgIGlmICgkbGFzdCAtaXMgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNPYmplY3RdKSB7CiAgICAgICAgJGJhc2UgPSAkbGFzdC5wc29iamVjdC5CYXNlT2JqZWN0CiAgICAgICAgaWYgKCRiYXNlIC1pc25vdCBbU3lzdGVtLk1hbmFnZW1lbnQuQXV0b21hdGlvbi5QU0N1c3RvbU9iamVjdF0pIHsgcmV0dXJuICRiYXNlIH0KICAgIH0KICAgIHJldHVybiAkbGFzdAp9CmZ1bmN0aW9uIFRlc3QtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUpIHsKICAgIHJldHVybiAoJG51bGwgLW5lIChHZXQtQ29tbWFuZCAtTmFtZSAkTmFtZSAtQ29tbWFuZFR5cGUgRnVuY3Rpb24gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKQp9CiMge2NvZGUsIG1lc3NhZ2V9IG9mIGFuIGV4Y2VwdGlvbiByYWlzZWQgYnkgU3RvcC1XaXRoIChpdCB3cmFwcyB0aHJvdWdoIEludm9rZSBpbnRvIG90aGVyIGV4Y2VwdGlvbnMpLCBvciBhIGdlbmVyaWMgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RvcEVycm9yKCRFcnIpIHsKICAgICR0ZXh0ID0gJycKICAgICRleCA9ICRFcnIuRXhjZXB0aW9uCiAgICB3aGlsZSAoJG51bGwgLW5lICRleCkgeyAkdGV4dCArPSAnICcgKyAkZXguTWVzc2FnZTsgJGV4ID0gJGV4LklubmVyRXhjZXB0aW9uIH0KICAgICRtID0gW3JlZ2V4XTo6TWF0Y2goJHRleHQsICdFQVNZUk1NLVNUT1A6KFthLXpdW2EtejAtOV9dezAsMzl9KTooW14iXSopJykKICAgIGlmICgkbS5TdWNjZXNzKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICRtLkdyb3Vwc1sxXS5WYWx1ZTsgbWVzc2FnZSA9ICRtLkdyb3Vwc1syXS5WYWx1ZS5UcmltKCkgfSB9CiAgICAkbXNnID0gW3N0cmluZ10kRXJyLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICAjIEFuIGFkZHJlc3MgaW4gYW4gZXJyb3Igb2YgYSBjbWRsZXQgaXMgbmV2ZXIgc2hvd24gKGEgZG93bmxvYWQncyBzb3VyY2UgbWF5IGNhcnJ5IGEgdG9rZW4pOiBhbnkgb25lIGlzIHJlcGxhY2VkIGJlZm9yZSB0aGUgdGV4dCBpcyBrZXB0LgogICAgJG1zZyA9IFtyZWdleF06OlJlcGxhY2UoJG1zZywgJyg/aSlcYlthLXpdW2EtejAtOSsuLV17MSw5fTovL1xTKycsICcoYWRkcmVzcyBoaWRkZW4pJykKICAgIGlmICgkbXNnLkxlbmd0aCAtZ3QgNDAwKSB7ICRtc2cgPSAkbXNnLlN1YnN0cmluZygwLCA0MDApIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdjb21tYW5kX2ZhaWxlZCc7IG1lc3NhZ2UgPSAkbXNnIH0KfQpmdW5jdGlvbiBHZXQtU3RlcHNNb2R1bGVQYXRoKCRFKSB7CiAgICAkc2hhID0gW3N0cmluZ10kRS5zdGVwc1NoYQogICAgaWYgKCRzaGEuTGVuZ3RoIC1sdCA4KSB7IHJldHVybiAkbnVsbCB9CiAgICAkdGFpbCA9ICctc3RlcHMtJyArICRzaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJwogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmLk5hbWUuRW5kc1dpdGgoJHRhaWwsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkpIHsgcmV0dXJuICRmLkZ1bGxOYW1lIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgTG9hZHMgdGhlIHN0ZXBzIGZpbGUgYW4gZW50cnkgcnVucyBvbiwgYWZ0ZXIgaXRzIFNIQS0yNTYgbWF0Y2hlZCB0aGUgZW50cnkncy4gJGZhbHNlIHdoZW4gaXQgaXMgbm90IHRoZXJlIG9yIHdhcyBjaGFuZ2VkLgpmdW5jdGlvbiBJbXBvcnQtU3RlcHNGb3IoJEUpIHsKICAgICRwYXRoID0gR2V0LVN0ZXBzTW9kdWxlUGF0aCAkRQogICAgaWYgKCRudWxsIC1lcSAkcGF0aCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR0ZXh0ID0gW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJHBhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJHRleHQpIC1uZSBbc3RyaW5nXSRFLnN0ZXBzU2hhKSB7IHJldHVybiAkZmFsc2UgfQogICAgSW1wb3J0LU1vZHVsZSAtTmFtZSAkcGF0aCAtRm9yY2UgLUdsb2JhbCAtRGlzYWJsZU5hbWVDaGVja2luZwogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSBlbnRyeSBjaGFuZ2VzIChldmVyeSBvbmUgaXMgcmVhZCBhZ2FpbiB1bmRlciB0aGUgbXV0ZXgsIHNvIGEgcmVxdWVzdCB0aGF0IGNhbWUgaW4gbWVhbndoaWxlIGlzIG5ldmVyIG92ZXJ3cml0dGVuKSAtLS0tCmZ1bmN0aW9uIEdldC1FbnRyeU9wZW4oJEUpIHsgcmV0dXJuIChbc3RyaW5nXSRFLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRFLnN0YXRlIC1lcSAncnVubmluZycpIH0KZnVuY3Rpb24gVXBkYXRlLUVudHJ5UGVyY2VudCgkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgIGlmICgkc3RlcHMuQ291bnQgLWVxIDApIHsgcmV0dXJuIH0KICAgICRzdW0gPSAwCiAgICBmb3JlYWNoICgkcyBpbiAkc3RlcHMpIHsKICAgICAgICBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2RvbmUnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc2tpcHBlZCcpIHsgJHN1bSArPSAxMDAgfSBlbHNlaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgeyAkc3VtICs9IFtpbnRdJHMucGVyY2VudCB9CiAgICB9CiAgICBTZXQtUHJvcCAkRSAncGVyY2VudCcgKFtpbnRdW21hdGhdOjpGbG9vcigkc3VtIC8gJHN0ZXBzLkNvdW50KSkKfQpmdW5jdGlvbiBTZXQtRW50cnlTYWZlKCRFLCAkU2FmZSkgewogICAgaWYgKCRudWxsIC1lcSAkU2FmZSkgeyByZXR1cm4gfQogICAgU2V0LVByb3AgJEUgJ3NhZmVTdGF0ZScgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gW3N0cmluZ10kU2FmZS5jb2RlOyB0ZXh0ID0gW3N0cmluZ10kU2FmZS50ZXh0IH0pCn0KZnVuY3Rpb24gR2V0LURlZmF1bHRTYWZlKCRFLCAkU3RlcCkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AewogICAgICAgIGNvZGUgPSAoW3N0cmluZ10kRS5raW5kICsgJy4nICsgW3N0cmluZ10kU3RlcC5uYW1lKQogICAgICAgIHRleHQgPSAoJ1RoZSBvcGVyYXRpb24gaXMgcGF1c2VkIGF0IHRoZSBzdGVwICInICsgW3N0cmluZ10kU3RlcC50aXRsZSArICciLiBSZXN1bWUgY29udGludWVzIGl0OyBSb2xsIGJhY2sgdW5kb2VzIHdoYXQgaXQgZGlkLicpCiAgICB9Cn0KIyBUaGUgcGxhY2Ugd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkIG5vdywgZnJvbSB0aGUgc3RlcHMgZmlsZSB3aGVuIGl0IHNheXMsIGVsc2UgZ2VuZXJpYy4KZnVuY3Rpb24gVXBkYXRlLUVudHJ5U2FmZSgkRSwgJFN0ZXApIHsKICAgICRzYWZlID0gJG51bGwKICAgICRuYW1lID0gJ0dldC1TYWZlLScgKyBbc3RyaW5nXSRFLmtpbmQKICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkgewogICAgICAgIHRyeSB7ICRzYWZlID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgJHNhZmUgPSAkbnVsbCB9CiAgICB9CiAgICBpZiAoJG51bGwgLWVxICRzYWZlKSB7ICRzYWZlID0gR2V0LURlZmF1bHRTYWZlICRFICRTdGVwIH0KICAgIFNldC1FbnRyeVNhZmUgJEUgJHNhZmUKfQojIFNhdmVzIHRoZSBlbnRyeSBvbmx5IGlmIGl0IGlzIHN0aWxsIHRoZSBvbmUgdGhpcyBwYXNzIHJlYWQ6IGEgcmVxdWVzdCAoUmVzdW1lLCBDbG9zZSkgdGhhdCBjaGFuZ2VkIGl0IG1lYW53aGlsZSB3aW5zLiAkdHJ1ZSB3aGVuIHNhdmVkLgpmdW5jdGlvbiBTYXZlLVJ1bm5lckVudHJ5KCRFLCBbYm9vbF0kUHJvZ3Jlc3MpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cgLW9yIFtpbnRdJG5vdy5yZXZpc2lvbiAtbmUgW2ludF0kRS5yZXZpc2lvbiAtb3IgW2ludF0kbm93LmVwb2NoIC1uZSBbaW50XSRFLmVwb2NoKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFNldC1Qcm9wICRFICdydW5uZXInIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKENvbnZlcnRUby1UaW1lVGV4dCAoW1N5c3RlbS5EaWFnbm9zdGljcy5Qcm9jZXNzXTo6R2V0Q3VycmVudFByb2Nlc3MoKS5TdGFydFRpbWUpKSB9KQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgICAgIGlmICgkUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJEUub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9CiAgICByZXR1cm4gJHRydWUKfQojIEFuIG9wZW4gZW50cnkgZW5kZWQgKHN1Y2NlZWRlZCwgZmFpbGVkLCBjYW5jZWxlZCwgcm9sbGVkX2JhY2spOiBpdHMgZW5kIHRpbWUsIGFuZCBpdHMgaG9sZCBnb2VzLgpmdW5jdGlvbiBTZXQtRW50cnlFbmRlZCgkRSwgW3N0cmluZ10kU3RhdGUpIHsKICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJFN0YXRlCiAgICBTZXQtUHJvcCAkRSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnICQoaWYgKCRTdGF0ZSAtZXEgJ3N1Y2NlZWRlZCcpIHsgMTAwIH0gZWxzZSB7IFtpbnRdJEUucGVyY2VudCB9KQogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIGlmICgkbnVsbCAtbmUgJG5vdyAtYW5kIFtpbnRdJG5vdy5lcG9jaCAtZXEgW2ludF0kRS5lcG9jaCAtYW5kIFtpbnRdJG5vdy5yZXZpc2lvbiAtZXEgW2ludF0kRS5yZXZpc2lvbikgewogICAgICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICAgICAgUmVtb3ZlLUhvc3RIb2xkIChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgVGhlIGVudHJ5IGlzIGludGVycnVwdGVkOiB0aGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIG1vcmUgZm9yIGl0LiBJdHMgaG9sZCBsYXN0cyB0byB0aGUgY2VpbGluZywgbm90IHRvIGEgc3RhbGwgKGNvbnRyYWN0IDMuMykuIFRoZQojIHN0ZXBzIHRoYXQgd2VyZSBzdGFydGluZyBvciBydW5uaW5nIGFyZSBpbnRlcnJ1cHRlZCB0b28uIEl0IHJlYWRzIHRoZSBlbnRyeSBhZ2FpbiBmaXJzdCwgYW5kIGxlYXZlcyBvbmUgYSByZXF1ZXN0IGhhcyB0YWtlbi4KZnVuY3Rpb24gU2V0LUVudHJ5SW50ZXJydXB0ZWQoW3N0cmluZ10kT3BJZCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRFIC1vciAtbm90IChHZXQtRW50cnlPcGVuICRFKSkgeyByZXR1cm4gfQogICAgICAgICMgVGhlIHN0ZXBzIGZpbGUgc2F5cyB3aGVyZSB0aGUgb3BlcmF0aW9uIGlzIHNhZmVseSBwYXVzZWQ7IHdpdGhvdXQgaXQgdGhlIHRleHQgaXMgZ2VuZXJpYy4KICAgICAgICB0cnkgeyAkbnVsbCA9IEltcG9ydC1TdGVwc0ZvciAkRSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdzdGFydGluZycgLW9yIFtzdHJpbmddJHMuc3RhdGUgLWVxICdydW5uaW5nJykgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkcyAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdpbnRlcnJ1cHRlZCcKICAgICAgICBTZXQtUHJvcCAkRSAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfSkKICAgICAgICBTZXQtUHJvcCAkRSAnbGFzdFByb2dyZXNzQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBmb3JlYWNoICgkcyBpbiBAKCRFLnN0ZXBzKSkgeyBpZiAoW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBVcGRhdGUtRW50cnlTYWZlICRFICRzOyBicmVhayB9IH0KICAgICAgICAjIHRoZSBob2xkIGZpcnN0OiBhbnlvbmUgd2hvIHNlZXMgdGhlIGVudHJ5IGludGVycnVwdGVkIGZpbmRzIHRoZSBob2xkIGFscmVhZHkgYXQgaXRzIGNlaWxpbmcgKGEgcmVhZGVyIHRha2VzIG5vIGxvY2spCiAgICAgICAgaWYgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyAkT3BJZCkpIHsKICAgICAgICAgICAgJGggPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRPcElkKSAnaG9sZCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkaCkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgJE9wSWQgQHsgc3RhbGxlZExpbWl0U2Vjb25kcyA9ICRoLmNlaWxpbmdTZWNvbmRzOyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJEUubGFzdFByb2dyZXNzQXQgfSB9CiAgICAgICAgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkRQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gYSBwcm9jZXNzIHRoZSBlbnRyeSBuYW1lcyBpcyBzdGlsbCB0aGUgb25lIHRoYXQgd3JvdGUgaXQgKGFuIGlubGluZSBvcGVyYXRpb24sIHN1Y2ggYXMgdm1fZGVsZXRlLCBoYXMgbm8gcnVubmVyKSAtLS0tCmZ1bmN0aW9uIFRlc3QtT3duZXJBbGl2ZSgkRSkgewogICAgJHIgPSBHZXQtUHJvcCAkRSAncnVubmVyJwogICAgaWYgKCRudWxsIC1lcSAkcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICRwcm9jSWQgPSBbaW50XShHZXQtUHJvcCAkciAncGlkJykKICAgICRwID0gR2V0LVByb2Nlc3MgLUlkICRwcm9jSWQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJHApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkciAnc3RhcnRlZEF0JykKICAgIGlmICgkbnVsbCAtZXEgJHN0YXJ0ZWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIHJldHVybiAoW21hdGhdOjpBYnMoKCRwLlN0YXJ0VGltZS5Ub1VuaXZlcnNhbFRpbWUoKSAtICRzdGFydGVkKS5Ub3RhbFNlY29uZHMpIC1sdCA1KQp9CgojIC0tLS0gYXQgc3RhcnQ6IGEgYm9vdCwgb3IgYSBydW5uZXIgdGhhdCBzdG9wcGVkLCBpbnRlcnJ1cHRzIGV2ZXJ5IG9wZW4gZW50cnk7IG5vdGhpbmcgaXMgc3RhcnRlZCAtLS0tCmZ1bmN0aW9uIEludm9rZS1TdGFydHVwU2NhbiB7CiAgICAkYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkd3JpdHRlbiA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZSAnYm9vdFRpbWUnKQogICAgICAgICRyZWJvb3RlZCA9ICgkbnVsbCAtbmUgJHdyaXR0ZW4gLWFuZCAkYm9vdCAtZ3QgJHdyaXR0ZW4uQWRkU2Vjb25kcygzMCkpCiAgICAgICAgaWYgKCRyZWJvb3RlZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2hvc3RfcmVzdGFydGVkJyAnVGhlIGhvc3QgcmVzdGFydGVkLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLic7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZSAnaW5saW5lJykpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3duZXJBbGl2ZSAkZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBzY3JpcHQgdGhhdCByYW4gdGhpcyBvcGVyYXRpb24gc3RvcHBlZCBiZWZvcmUgaXQgZW5kZWQuJyB9CiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGUuYWNrQXQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdydW5uZXJfc3RvcHBlZCcgJ1RoZSBydW5uZXIgc3RvcHBlZCB3aGlsZSB0aGlzIG9wZXJhdGlvbiB3YXMgYmV0d2VlbiBzdGVwcy4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyBVcCB0byA1IG1pbnV0ZXMgZm9yIHRoZSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIChhbmQgdGhlIGNsdXN0ZXIgc2VydmljZSBvbiBhIG5vZGUpIHRvIHJ1bjogbm8gY2hlY2sgaXMgbWFkZSBiZWZvcmUuCmZ1bmN0aW9uIFdhaXQtSHlwZXJWU2VydmljZXMgewogICAgJHVudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZE1pbnV0ZXMoNSkKICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICR1bnRpbCkgewogICAgICAgICRvayA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJG4gaW4gQCgndm1tcycsICdDbHVzU3ZjJykpIHsKICAgICAgICAgICAgJHMgPSBHZXQtU2VydmljZSAtTmFtZSAkbiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRzIC1hbmQgW3N0cmluZ10kcy5TdGFydFR5cGUgLW5lICdEaXNhYmxlZCcgLWFuZCBbaW50XSRzLlN0YXR1cyAtbmUgNCkgeyAkb2sgPSAkZmFsc2UgfQogICAgICAgIH0KICAgICAgICBpZiAoJG9rKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgNQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CgojIC0tLS0gYSBzdGVwIC0tLS0KZnVuY3Rpb24gQ29tcGxldGUtU3RlcCgkRSwgJFN0ZXApIHsKICAgIGZvcmVhY2ggKCRpIGluIEAoJFN0ZXAub3V0cHV0cykpIHsKICAgICAgICAkbyA9IEAoJEUub3V0cHV0cylbW2ludF0kaV0KICAgICAgICBpZiAoW3N0cmluZ10kby5zdGF0ZSAtZXEgJ3BsYW5uZWQnKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2V4aXN0cycgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdkb25lJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCk7IHBlcmNlbnQgPSAxMDAgfQogICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgJG5leHQgPSBAKCRFLnN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ2RvbmUnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIH0pCiAgICBpZiAoJG5leHQuQ291bnQgLWd0IDApIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkbmV4dFswXSB9Cn0KZnVuY3Rpb24gU3RvcC1TdGVwRmFpbGVkKCRFLCAkU3RlcCwgW3N0cmluZ10kQ29kZSwgW3N0cmluZ10kTWVzc2FnZSkgewogICAgJGVyciA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJENvZGU7IG1lc3NhZ2UgPSAkTWVzc2FnZSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ2ZhaWxlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRlcnIgfQogICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAkZXJyCiAgICBpZiAoW3N0cmluZ10kU3RlcC5vbkZhaWwgLWVxICdlbmQnKSB7CiAgICAgICAgJHN0YXRlID0gJ2ZhaWxlZCcKICAgICAgICBpZiAoJENvZGUgLWVxICdjYW5jZWxlZCcpIHsgJHN0YXRlID0gJ2NhbmNlbGVkJyB9CiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgU2V0LUVudHJ5RW5kZWQgJEUgJHN0YXRlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIFRoZSBlbnRyeSBzdGF5cyBvcGVuIGFuZCBpbnRlcnJ1cHRlZDogUmVzdW1lIG9yIFJvbGwgYmFjayBkZWNpZGUsIGFuZCB0aGUgaG9sZCBsYXN0cyB0byBpdHMgY2VpbGluZy4KICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJENvZGUgJE1lc3NhZ2UKfQpmdW5jdGlvbiBTdGFydC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGtpbmQgPSBbc3RyaW5nXSRFLmtpbmQKICAgICRmbiA9ICdJbnZva2UtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGhhcyBubyBzdWNoIHN0ZXAuJzsgcmV0dXJuIH0KICAgICMgQSBzdGVwIHRoYXQgaXMgc3RhcnRlZCBhZ2FpbiAoYWZ0ZXIgYSBSZXN1bWUpIGZpcnN0IGFza3Mgd2hldGhlciBpdHMgZWZmZWN0IGlzIGFscmVhZHkgdGhlcmUuCiAgICBpZiAoW2ludF0kU3RlcC5hdHRlbXB0IC1ndCAxIC1hbmQgKFRlc3QtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkpKSB7CiAgICAgICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZSkgJEUgJFN0ZXAgJG51bGwKICAgICAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBzdGFydGluZ0F0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkbnVsbCB9CiAgICBpZiAoJG51bGwgLWVxICRFLnN0YXJ0ZWRBdCkgeyBTZXQtUHJvcCAkRSAnc3RhcnRlZEF0JyAoR2V0LU5vd1RleHQpIH0KICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgJHIgPSAkbnVsbAogICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoJG51bGwgLW5lICRyIC1hbmQgKEdldC1GaWVsZCAkciAnc2tpcCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc2tpcHBlZCc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAkam9iSWQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkam9iSWQgPSBbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgfQogICAgJHdvcmsgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkcikgeyAkd29yayA9IEdldC1GaWVsZCAkciAnd29yaycgfQogICAgaWYgKCRqb2JJZCAtbmUgJycpIHsKICAgICAgICAjIFRoZSBqb2IncyBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcuCiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBqb2JJZCA9ICRqb2JJZDsgam9iS2luZCA9ICQoaWYgKChHZXQtRmllbGQgJHIgJ2pvYktpbmQnKSAtZXEgJ2JpdHMnKSB7ICdiaXRzJyB9IGVsc2UgeyAndm1tcycgfSkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncnVubmluZyc7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgaWYgKCRudWxsIC1uZSAkd29yaykgeyBTdGFydC1Xb3JrVGFzayAkRSAkU3RlcCB9CiAgICBpZiAoJGpvYklkIC1lcSAnJyAtYW5kICRudWxsIC1lcSAkd29yayAtYW5kICRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ2RvbmUnKSAtZXEgJHRydWUpIHsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcCB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIHdvcmsgdGFza3M6IHRoZSBsb25nIHBhcnQgb2YgYSBzdGVwIChhIGhhc2gsIGEgbGlzdCBjaGVjaykgcnVucyBpbiBhIHRhc2sgb2YgaXRzIG93biwgYW5kIHRoZSBsb29wIG9ubHkgd2F0Y2hlcyBpdCAtLS0tCmZ1bmN0aW9uIEdldC1Xb3JrVGFza05hbWUoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsgcmV0dXJuICgnRWFzeVJNTSBIeXBlci1WIHdvcmsgJyArICRPcElkICsgJyAnICsgW3N0cmluZ10kSW5kZXgpIH0KZnVuY3Rpb24gU3RhcnQtV29ya1Rhc2soJEUsICRTdGVwKSB7CiAgICAkbmFtZSA9IEdldC1Xb3JrVGFza05hbWUgKFtzdHJpbmddJEUub3BJZCkgKFtpbnRdJFN0ZXAuaW5kZXgpCiAgICAkcHJlZml4ID0gImAkSHZNb2RlPSd3b3JrJztgJEh2T3A9JyIgKyBbc3RyaW5nXSRFLm9wSWQgKyAiJztgJEh2U3RlcD0iICsgW3N0cmluZ10kU3RlcC5pbmRleCArICc7JwogICAgUmVnaXN0ZXItT3BUYXNrICRuYW1lIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJEh2UnVuU2hhICRwcmVmaXgpICRmYWxzZQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyB3b3JrID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHRhc2sgPSAkbmFtZTsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgc3RhdGUgPSAncnVubmluZycgfSB9CiAgICBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkbmFtZQp9CmZ1bmN0aW9uIFJlbW92ZS1Xb3JrVGFzayhbc3RyaW5nXSROYW1lKSB7CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICROYW1lIC1Db25maXJtOiRmYWxzZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBSdW5zIGluIHRoZSB3b3JrIHRhc2s6IHRoZSBzdGVwcyBmaWxlJ3MgV29yay1LLU4gZnVuY3Rpb24sIHRoZW4gdGhlIHJlc3VsdCBpbnRvIHRoZSBzdGVwLCB1bmRlciB0aGUgam91cm5hbCBtdXRleC4KZnVuY3Rpb24gSW52b2tlLU9wV29yayhbc3RyaW5nXSRPcElkLCBbaW50XSRJbmRleCkgewogICAgJGUgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkZSkpIHsgcmV0dXJuIH0KICAgICRzdGVwID0gQCgkZS5zdGVwcylbJEluZGV4XQogICAgJHN0YXRlID0gJ2RvbmUnCiAgICAkcmVzdWx0ID0gJG51bGwKICAgICRlcnIgPSAkbnVsbAogICAgdHJ5IHsgJHJlc3VsdCA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdXb3JrLScgKyBbc3RyaW5nXSRlLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRzdGVwLm5hbWUpICRlICRzdGVwICRudWxsIH0gY2F0Y2ggewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgJGVyciA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgIH0KICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgJE9wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRub3cpIHsgcmV0dXJuIH0KICAgICAgICAkcyA9IEAoJG5vdy5zdGVwcylbJEluZGV4XQogICAgICAgICR3ID0gR2V0LVByb3AgJHMgJ3dvcmsnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkdykgeyByZXR1cm4gfQogICAgICAgIFNldC1Qcm9wICR3ICdzdGF0ZScgJHN0YXRlCiAgICAgICAgU2V0LVByb3AgJHMgJ3dvcmtSZXN1bHQnICRyZXN1bHQKICAgICAgICBpZiAoJG51bGwgLW5lICRlcnIpIHsgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkZXJyLmNvZGU7IG1lc3NhZ2UgPSAkZXJyLm1lc3NhZ2UgfSkgfQogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkbm93CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRteCB9Cn0KCiMgLS0tLSB3YXRjaGluZyBhIHJ1bm5pbmcgc3RlcCAtLS0tCiMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZSwgd2hpY2ggZG9lcyBub3QgZml0IGEgW2xvbmddOiBpdCBpcyAtMSBoZXJlLCBuZXZlciBhbiBleGNlcHRpb24uCmZ1bmN0aW9uIENvbnZlcnRUby1TdGVwQnl0ZXMoJFZhbHVlKSB7CiAgICAkdSA9IFt1aW50NjRdMAogICAgdHJ5IHsgJHUgPSBbdWludDY0XSRWYWx1ZSB9IGNhdGNoIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIGlmICgkdSAtZ3QgW3VpbnQ2NF1bbG9uZ106Ok1heFZhbHVlKSB7IHJldHVybiBbbG9uZ10tMSB9CiAgICByZXR1cm4gW2xvbmddJHUKfQojICRGYWN0cyAoYSBoYXNodGFibGUgdGhlIGNhbGxlciBoYW5kcyBpbikgZ2V0cyB3aGF0IHRoZSBqb3VybmFsJ3Mgam9iIHJlY29yZCBkb2VzIG5vdCBrZWVwOiB0aGUgQklUUyBzdGF0ZSdzIG5hbWUgYW5kIHRoZSBieXRlIGNvdW50cy4KZnVuY3Rpb24gUmVhZC1TdGVwSm9iKCRTdGVwLCAkRmFjdHMgPSAkbnVsbCkgewogICAgaWYgKFtzdHJpbmddJFN0ZXAuam9iS2luZCAtZXEgJ2JpdHMnKSB7CiAgICAgICAgJGogPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGZvdW5kID0gJGZhbHNlOyBqb2JTdGF0ZSA9IDA7IHBlcmNlbnQgPSAwOyBlcnJvckNvZGUgPSAwOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfSB9CiAgICAgICAgIyBCSVRTIHN0YXRlcyBtYXBwZWQgdG8gdGhlIENJTSBqb2Igc3RhdGVzIHRoZSBqb3VybmFsIGtlZXBzOiB0cmFuc2ZlcnJlZCBpcyA3LCBhbiBlcnJvciBpcyAxMCwgY2FuY2VsbGVkIGlzIDguCiAgICAgICAgJHN0YXRlID0gNAogICAgICAgICRuYW1lID0gW3N0cmluZ10kai5Kb2JTdGF0ZQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1RyYW5zZmVycmVkJykgeyAkc3RhdGUgPSA3IH0gZWxzZWlmICgkbmFtZSAtZXEgJ0Vycm9yJykgeyAkc3RhdGUgPSAxMCB9IGVsc2VpZiAoJG5hbWUgLWVxICdDYW5jZWxsZWQnKSB7ICRzdGF0ZSA9IDggfQogICAgICAgICRnb3QgPSBDb252ZXJ0VG8tU3RlcEJ5dGVzICRqLkJ5dGVzVHJhbnNmZXJyZWQKICAgICAgICAkdG90YWwgPSBDb252ZXJ0VG8tU3RlcEJ5dGVzICRqLkJ5dGVzVG90YWwKICAgICAgICBpZiAoJG51bGwgLW5lICRGYWN0cykgeyAkRmFjdHNbJ3N0YXRlTmFtZSddID0gJG5hbWU7ICRGYWN0c1snYnl0ZXMnXSA9ICRnb3Q7ICRGYWN0c1sndG90YWwnXSA9ICR0b3RhbCB9CiAgICAgICAgJHBjdCA9IDAKICAgICAgICBpZiAoJHRvdGFsIC1ndCAwIC1hbmQgJGdvdCAtZ2UgMCkgeyAkcGN0ID0gW2ludF1bbWF0aF06Ok1pbigxMDAsIFttYXRoXTo6Rmxvb3IoMTAwICogW2RvdWJsZV0kZ290IC8gW2RvdWJsZV0kdG90YWwpKSB9CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICR0cnVlOyBqb2JTdGF0ZSA9ICRzdGF0ZTsgcGVyY2VudCA9ICRwY3Q7IGVycm9yQ29kZSA9ICQoaWYgKCRzdGF0ZSAtZXEgMTApIHsgMSB9IGVsc2UgeyAwIH0pOyBlcnJvckRlc2NyaXB0aW9uID0gJyc7IHJlYWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgfQogICAgcmV0dXJuIChSZWFkLUpvYkluZm8gKFtzdHJpbmddJFN0ZXAuam9iSWQpKQp9CiMgVGhlIGJ5dGUgY2FwIG9mIGEgc3RlcCdzIEJJVFMgam9iOiBvcHQtaW4sIGFuZCBvbmx5IGZvciBhIHN0ZXAgd2hvc2Ugc3RlcHMgZmlsZSBoYXMgYSBHZXQtQ2FwLTxraW5kPi08c3RlcD4gZnVuY3Rpb24uIEl0IHJldHVybnMKIyB7bWF4LCBjb2RlLCB0ZXh0LCB1bmtub3duQ29kZSwgdW5rbm93blRleHR9LiBBIHN0ZXAgd2l0aG91dCBvbmUgaXMgd2F0Y2hlZCBhcyBiZWZvcmU6IG5vIGNhcC4KZnVuY3Rpb24gR2V0LVN0ZXBCeXRlQ2FwKCRFLCAkU3RlcCkgewogICAgJGZuID0gJ0dldC1DYXAtJyArIFtzdHJpbmddJEUua2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRmbikpIHsgcmV0dXJuICRudWxsIH0KICAgICRjYXAgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbAogICAgaWYgKCRudWxsIC1lcSAkY2FwIC1vciBbbG9uZ10oR2V0LVByb3AgJGNhcCAnbWF4JykgLWxlIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkY2FwCn0KIyBXaGF0IHRoZSBieXRlIGNvdW50cyBzYXkgYWdhaW5zdCBhIGNhcDogJycgKHdpdGhpbiBpdCksICdvdmVyJyAobW9yZSB3YXMgZmV0Y2hlZCwgb3IgYW5ub3VuY2VkLCB0aGFuIHRoZSBjYXApIG9yICd1bmtub3duJyAoYnl0ZXMgYXJlIGNvbWluZyBhbmQKIyB0aGUgc2l6ZSB3YXMgbmV2ZXIgc2FpZCkuIFRoZSBjb3VudHMgYXJlIHJlYWQgd2hpbGUgdGhlIGpvYiBydW5zLCBzbyBhIGpvYiBsYXJnZXIgdGhhbiB0aGUgY2FwIGlzIHN0b3BwZWQsIG5vdCBvbmx5IGZvdW5kIG91dCBhdCBpdHMgZW5kLgpmdW5jdGlvbiBHZXQtU3RlcENhcFZlcmRpY3QoJEZhY3RzLCAkQ2FwKSB7CiAgICBpZiAoJG51bGwgLWVxICRDYXApIHsgcmV0dXJuICcnIH0KICAgICRtYXggPSBbbG9uZ10oR2V0LVByb3AgJENhcCAnbWF4JykKICAgIGlmIChbbG9uZ10kRmFjdHNbJ2J5dGVzJ10gLWd0ICRtYXggLW9yIFtsb25nXSRGYWN0c1sndG90YWwnXSAtZ3QgJG1heCkgeyByZXR1cm4gJ292ZXInIH0KICAgIGlmIChbbG9uZ10kRmFjdHNbJ2J5dGVzJ10gLWd0IDAgLWFuZCBbbG9uZ10kRmFjdHNbJ3RvdGFsJ10gLWx0IDAgLWFuZCBbc3RyaW5nXSRGYWN0c1snc3RhdGVOYW1lJ10gLWVxICdUcmFuc2ZlcnJpbmcnKSB7IHJldHVybiAndW5rbm93bicgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgSUQgbGlzdCBhIHN0ZXAncyByb2xsYmFjayBnZXRzICh0aGUgSURzIHRoZSBqb3VybmFsIGtlcHQgZm9yIHRoaXMgb3BlcmF0aW9uKSwgb3IgJG51bGwuCmZ1bmN0aW9uIEdldC1TdGVwUm9sbGJhY2tJZHMoJEUpIHsKICAgICRyYXcgPSBHZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kRS5vcElkKSAnaWRzJwogICAgaWYgKCRudWxsIC1uZSAkcmF3IC1hbmQgW3N0cmluZ10kcmF3IC1uZSAnJykgeyByZXR1cm4gQChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW3N0cmluZ10kcmF3KSkgfQogICAgcmV0dXJuICRudWxsCn0KIyBBIEJJVFMgam9iIHRoYXQgYnJva2UgaXRzIGNhcDogdGhlIGpvYiBpcyBjYW5jZWxsZWQgYnkgaXRzIElELCB0aGUgc3RlcCdzIG93biByb2xsYmFjayByZW1vdmVzIHdoYXQgaXQgd3JvdGUgKHRoZSBwYXJ0aWFsIGZpbGUpLCBhbmQgdGhlIHN0ZXAgZmFpbHMgd2l0aAojIHRoZSBjYXAncyBjb2RlLiBBIHJvbGxiYWNrIHRoYXQgY2Fubm90IGZpbmlzaCBpcyBsZWZ0IGZvciBSb2xsIGJhY2s7IHRoZSBmYWlsdXJlIGlzIHRoZSBzYW1lLgpmdW5jdGlvbiBTdG9wLVN0ZXBPdmVyQ2FwKCRFLCAkU3RlcCwgJENhcCwgW3N0cmluZ10kVmVyZGljdCkgewogICAgJGNvZGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICdjb2RlJykKICAgICR0ZXh0ID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndGV4dCcpCiAgICBpZiAoJFZlcmRpY3QgLWVxICd1bmtub3duJykgeyAkY29kZSA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3Vua25vd25Db2RlJyk7ICR0ZXh0ID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAndW5rbm93blRleHQnKSB9CiAgICB0cnkgewogICAgICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpCiAgICAgICAgaWYgKCRudWxsIC1uZSAkam9iKSB7IFJlbW92ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGpvYiAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAkcmIgPSBHZXQtUHJvcCAkU3RlcCAncm9sbGJhY2snCiAgICBpZiAoJG51bGwgLW5lICRyYiAtYW5kIFtzdHJpbmddJHJiIC1uZSAnJyAtYW5kIChUZXN0LVN0ZXBGdW5jdGlvbiAoJ1VuZG8tJyArIFtzdHJpbmddJHJiKSkpIHsKICAgICAgICB0cnkgeyAkbnVsbCA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdVbmRvLScgKyBbc3RyaW5nXSRyYikgJEUgJFN0ZXAgKEdldC1TdGVwUm9sbGJhY2tJZHMgJEUpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIH0KICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAkY29kZSAkdGV4dAp9CiMgQSBCSVRTIGpvYiB0aGF0IGlzIG5vdCBnb2luZzogU3VzcGVuZGVkIChub2JvZHkgcmVzdW1lcyBhIGpvYiBub2JvZHkgc3VzcGVuZGVkKSBpcyByZXN1bWVkIG9uY2U7IG9uZSB0aGF0IHN0YXlzIFN1c3BlbmRlZCwgb3IgaW4gYSB0cmFuc2llbnQgZXJyb3IKIyAoQklUUyByZXRyaWVzIGJ5IGl0c2VsZiksIGZvciBsb25nZXIgdGhhbiBpdHMgZ3JhY2UgaXMgYSBmYWlsdXJlIG9mIHRoZSBzdGVwLCBub3QgYSB3YWl0IHRvIHRoZSBob2xkJ3MgY2VpbGluZy4gUmV0dXJucyAkdHJ1ZSB3aGVuIHRoZSBzdGVwIHdhcyBzdG9wcGVkLgpmdW5jdGlvbiBUZXN0LVN0ZXBKb2JTdHVjaygkRSwgJFN0ZXAsICRGYWN0cykgewogICAgJGlkeCA9IFtpbnRdJFN0ZXAuaW5kZXgKICAgICRuYW1lID0gW3N0cmluZ10kRmFjdHNbJ3N0YXRlTmFtZSddCiAgICBpZiAoJG5hbWUgLW5lICdTdXNwZW5kZWQnIC1hbmQgJG5hbWUgLW5lICdUcmFuc2llbnRFcnJvcicpIHsKICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTaW5jZScpKSB7ICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHN0dWNrU2luY2UgPSAkbnVsbDsgc3R1Y2tTdGF0ZSA9ICRudWxsIH0gfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0KICAgICRzaW5jZSA9IEdldC1Qcm9wICRTdGVwICdzdHVja1NpbmNlJwogICAgaWYgKCRudWxsIC1lcSAkc2luY2UgLW9yIFtzdHJpbmddKEdldC1Qcm9wICRTdGVwICdzdHVja1N0YXRlJykgLW5lICRuYW1lKSB7CiAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgc3R1Y2tTaW5jZSA9IChHZXQtTm93VGV4dCk7IHN0dWNrU3RhdGUgPSAkbmFtZSB9CiAgICAgICAgaWYgKCRuYW1lIC1lcSAnU3VzcGVuZGVkJykgewogICAgICAgICAgICB0cnkgeyAkaiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kU3RlcC5qb2JJZCk7IGlmICgkbnVsbCAtZXEgJGopIHsgdGhyb3cgJ1RoZSBkb3dubG9hZCBqb2Igd2FzIG5vdCBmb3VuZC4nIH07ICRudWxsID0gUmVzdW1lLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkaiAtQXN5bmNocm9ub3VzIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICAgICAgcmV0dXJuICRmYWxzZQogICAgfQogICAgJGdyYWNlID0gMTIwCiAgICBpZiAoJG5hbWUgLWVxICdUcmFuc2llbnRFcnJvcicpIHsgJGdyYWNlID0gOTAwIH0KICAgIGlmICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gKENvbnZlcnRUby1VdGNUaW1lICRzaW5jZSkpLlRvdGFsU2Vjb25kcyAtbHQgJGdyYWNlKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHdoYXQgPSAnZmFpbGluZyBhbmQgcmV0cnlpbmcnCiAgICBpZiAoJG5hbWUgLWVxICdTdXNwZW5kZWQnKSB7ICR3aGF0ID0gJ3N1c3BlbmRlZCcgfQogICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGhhcyBiZWVuICcgKyAkd2hhdCArICcgZm9yIG1vcmUgdGhhbiAnICsgW3N0cmluZ11baW50XSgkZ3JhY2UgLyA2MCkgKyAnIG1pbnV0ZXMuIFJlc3VtZSBzdGFydHMgaXQgYWdhaW47IFJvbGwgYmFjayByZW1vdmVzIGl0LicpCiAgICByZXR1cm4gJHRydWUKfQpmdW5jdGlvbiBXYXRjaC1TdGVwKCRFLCAkU3RlcCkgewogICAgJGlkeCA9IFtpbnRdJFN0ZXAuaW5kZXgKICAgICRraW5kID0gW3N0cmluZ10kRS5raW5kCiAgICAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHcgPSBHZXQtUHJvcCAkU3RlcCAnd29yaycKICAgIGlmICgkbnVsbCAtbmUgJHcpIHsKICAgICAgICAkd3N0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJHcgJ3N0YXRlJykKICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2RvbmUnKSB7IFJlbW92ZS1Xb3JrVGFzayAoW3N0cmluZ10kdy50YXNrKTsgQ29tcGxldGUtU3RlcCAkRSAkU3RlcDsgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlOyByZXR1cm4gfQogICAgICAgIGlmICgkd3N0YXRlIC1lcSAnZmFpbGVkJykgewogICAgICAgICAgICBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzaykKICAgICAgICAgICAgJHdoeSA9IEdldC1Qcm9wICRTdGVwICdlcnJvcicKICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdjb2RlJykpIChbc3RyaW5nXShHZXQtUHJvcCAkd2h5ICdtZXNzYWdlJykpCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgICAgICAkdCA9IEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoW3N0cmluZ10kdy50YXNrKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgICR5b3VuZyA9ICgoW2RhdGV0aW1lXTo6VXRjTm93IC0gKENvbnZlcnRUby1VdGNUaW1lICR3LnN0YXJ0ZWRBdCkpLlRvdGFsU2Vjb25kcyAtbHQgMzApCiAgICAgICAgaWYgKC1ub3QgJHlvdW5nIC1hbmQgKCRudWxsIC1lcSAkdCAtb3IgW3N0cmluZ10kdC5TdGF0ZSAtbmUgJ1J1bm5pbmcnKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnd29ya19zdG9wcGVkJyAnVGhlIHdvcmsgdGFzayBzdG9wcGVkIGJlZm9yZSBpdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgICAgICByZXR1cm4KICAgIH0KICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYklkIC1uZSAnJykgewogICAgICAgICRmYWN0cyA9IEB7fQogICAgICAgICRpbmZvID0gUmVhZC1TdGVwSm9iICRTdGVwICRmYWN0cwogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IGpvYiA9ICRpbmZvIH0KICAgICAgICBpZiAoLW5vdCAkaW5mby5mb3VuZCkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnam9iX3ZhbmlzaGVkJyAnVGhlIGpvYiBjYW5ub3QgYmUgZm91bmQgYW55IG1vcmUsIGFuZCB3YXMgbm90IHNlZW4gdG8gZmluaXNoLic7IHJldHVybiB9CiAgICAgICAgJHN0YXRlID0gW2ludF0kaW5mby5qb2JTdGF0ZQogICAgICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJyAtYW5kICRmYWN0cy5Db250YWluc0tleSgnc3RhdGVOYW1lJykpIHsKICAgICAgICAgICAgJGNhcCA9IEdldC1TdGVwQnl0ZUNhcCAkRSAkU3RlcAogICAgICAgICAgICAkdmVyZGljdCA9IEdldC1TdGVwQ2FwVmVyZGljdCAkZmFjdHMgJGNhcAogICAgICAgICAgICBpZiAoJHZlcmRpY3QgLW5lICcnKSB7IFN0b3AtU3RlcE92ZXJDYXAgJEUgJFN0ZXAgJGNhcCAkdmVyZGljdDsgcmV0dXJuIH0KICAgICAgICAgICAgaWYgKChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIC1hbmQgKFRlc3QtU3RlcEpvYlN0dWNrICRFICRTdGVwICRmYWN0cykpIHsgcmV0dXJuIH0KICAgICAgICB9CiAgICAgICAgaWYgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkgewogICAgICAgICAgICAkcHJvZ3Jlc3MgPSBTZXQtT3BTdGVwICRFICRpZHggQHsgcGVyY2VudCA9IFtpbnRdJGluZm8ucGVyY2VudCB9CiAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICAgICAgICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICRwcm9ncmVzcwogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgNyAtYW5kIFtpbnRdJGluZm8uZXJyb3JDb2RlIC1lcSAwKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHN0YXRlIC1lcSA4KSB7IFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY2FuY2VsZWQnICdUaGUgam9iIHdhcyBjYW5jZWxlZC4nOyByZXR1cm4gfQogICAgICAgICR0ZXh0ID0gW3N0cmluZ10kaW5mby5lcnJvckRlc2NyaXB0aW9uCiAgICAgICAgaWYgKCR0ZXh0IC1lcSAnJykgeyAkdGV4dCA9ICdUaGUgam9iIGVuZGVkIHdpdGggSHlwZXItViBlcnJvciBjb2RlICcgKyBbc3RyaW5nXSRpbmZvLmVycm9yQ29kZSArICcuJyB9CiAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJHRleHQKICAgICAgICByZXR1cm4KICAgIH0KICAgICMgQSBzdGVwIHdpdGggbm8gam9iOiBhc2sgZm9yIGl0cyBlZmZlY3QuCiAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gKCdUZXN0LVN0ZXAtJyArICRraW5kICsgJy0nICsgJG5hbWUpICRFICRTdGVwICRudWxsCiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2RvbmUnKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgIGlmIChbc3RyaW5nXSRzZWVuIC1lcSAnZmFpbGVkJykgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHN0ZXAgZGlkIG5vdCBoYXZlIHRoZSBlZmZlY3QgaXQgc2hvdWxkLic7IHJldHVybiB9Cn0KCiMgLS0tLSByb2xsaW5nIGJhY2s6IGVhY2ggdG91Y2hlZCBzdGVwJ3Mgcm9sbGJhY2ssIG5ld2VzdCBmaXJzdCwgZnJvbSB0aGUgc2FmZSBzdGF0ZTsgbm90aGluZyBpcyBkZWxldGVkIGJ1dCB0aHJvdWdoIFJlbW92ZS1GaWxlU2FmZWx5IC0tLS0KZnVuY3Rpb24gU3RlcC1Sb2xsYmFjaygkRSkgewogICAgJHN0ZXBzID0gQCgkRS5zdGVwcykKICAgICRwZW5kaW5nID0gQCgkc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncGVuZGluZycgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAncm9sbGVkX2JhY2snIH0pCiAgICBpZiAoJHBlbmRpbmcuQ291bnQgLWVxIDApIHsgU2V0LUVudHJ5RW5kZWQgJEUgJ3JvbGxlZF9iYWNrJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHBlbmRpbmdbJHBlbmRpbmcuQ291bnQgLSAxXQogICAgJHJiID0gR2V0LVByb3AgJHN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycpIHsKICAgICAgICAkaWRzID0gR2V0LVN0ZXBSb2xsYmFja0lkcyAkRQogICAgICAgICRuYW1lID0gJ1VuZG8tJyArIFtzdHJpbmddJHJiCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtU3RlcEZ1bmN0aW9uICRuYW1lKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiB0aGUgcnVubmVyIGNhbm5vdCB1bmRvIHRoYXQgc3RlcC4nOyByZXR1cm4gfQogICAgICAgIHRyeSB7ICRudWxsID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkbmFtZSAkRSAkc3RlcCAkaWRzIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAkd2h5LmNvZGUgJHdoeS5tZXNzYWdlCiAgICAgICAgICAgIHJldHVybgogICAgICAgIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kc3RlcC5pbmRleCkgQHsgc3RhdGUgPSAncm9sbGVkX2JhY2snOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKfQoKIyAtLS0tIG9uZSBwYXNzIG92ZXIgb25lIGVudHJ5IC0tLS0KZnVuY3Rpb24gU3RlcC1PcEVudHJ5KCRFKSB7CiAgICBpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIFNldC1Qcm9wICRFICdzdGF0ZScgJ3J1bm5pbmcnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRS5zdGFydGVkQXQpIHsgU2V0LVByb3AgJEUgJ3N0YXJ0ZWRBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJGZhbHNlKSkgeyByZXR1cm4gfQogICAgICAgICRFID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICB9IGVsc2VpZiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnIC1hbmQgJG51bGwgLWVxICRFLmFja0F0KSB7CiAgICAgICAgIyBBIFJlc3VtZSBvciBSb2xsIGJhY2sgc2V0IHRoZSBzdGF0ZSBhbmQgY2xlYXJlZCB0aGUgYWNrbm93bGVkZ2VtZW50LgogICAgICAgIFNldC1Qcm9wICRFICdhY2tBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtbmUgJ3J1bm5pbmcnKSB7IHJldHVybiB9CiAgICBpZiAoLW5vdCAoSW1wb3J0LVN0ZXBzRm9yICRFKSkgewogICAgICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdmaWxlc19jaGFuZ2VkJyAnVGhlIHN0ZXBzIGZpbGUgb2YgdGhpcyBvcGVyYXRpb24gaXMgbWlzc2luZyBvciB3YXMgY2hhbmdlZC4gTm90aGluZyB3YXMgc3RhcnRlZC4nCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kRS5kaXJlY3Rpb24gLWVxICdyb2xsYmFjaycpIHsgU3RlcC1Sb2xsYmFjayAkRTsgcmV0dXJuIH0KICAgICR0b2RvID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCR0b2RvLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdzdWNjZWVkZWQnOyByZXR1cm4gfQogICAgJHN0ZXAgPSAkdG9kb1swXQogICAgc3dpdGNoIChbc3RyaW5nXSRzdGVwLnN0YXRlKSB7CiAgICAgICAgJ3BlbmRpbmcnIHsgU3RhcnQtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgJ3J1bm5pbmcnIHsgV2F0Y2gtU3RlcCAkRSAkc3RlcCB9CiAgICAgICAgZGVmYXVsdCB7IFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICdydW5uZXJfc3RvcHBlZCcgJ0Egc3RlcCB3YXMgbGVmdCBpbiBhbiB1bmNsZWFyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgfQp9CgojIC0tLS0gaG91c2VrZWVwaW5nOiB0b21ic3RvbmVzLCBvbGQgZmlsZXMsIGEgaG9sZCB3aG9zZSBlbnRyeSBpcyBnb25lIC0tLS0KZnVuY3Rpb24gSW52b2tlLVBydW5pbmcgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG5vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yIChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRlbmRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRlLmVuZGVkQXQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZW5kZWQgLWFuZCAoJG5vdyAtICRlbmRlZCkuVG90YWxEYXlzIC1nZSAzMCkgewogICAgICAgICAgICAgICAgTmV3LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGlkKQogICAgICAgICAgICAgICAgU2V0LU9wVmFsdWUgKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgKE5ldy1PcFRvbWJzdG9uZSAkZSkgLUNvbXByZXNzKQogICAgICAgICAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkaWQpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RvbWJzdG9uZXMnKSkgewogICAgICAgICAgICAkdCA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICR0ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkaWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkdCA9ICRudWxsIH0KICAgICAgICAgICAgJGVuZGVkID0gJG51bGwKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkdCkgeyAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHQgJ2VuZGVkQXQnKSB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzY1KSB7IFJlbW92ZS1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnSG9sZCcpKSB7CiAgICAgICAgICAgICRlID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZSAtb3IgKC1ub3QgKEdldC1FbnRyeU9wZW4gJGUpIC1hbmQgW3N0cmluZ10kZS5zdGF0ZSAtbmUgJ2ludGVycnVwdGVkJykpIHsgUmVtb3ZlLUhvc3RIb2xkICRpZCB9CiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgU3RlcHMgZmlsZXMgYW5kIG9sZGVyIHJ1bm5lciBmaWxlcyB0aGF0IG5vIG9wZW4gZW50cnkgYW5kIG5vIHRhc2sgbmFtZXMgYXJlIHJlbW92ZWQgKG9ubHkgdGhyb3VnaCBSZW1vdmUtT3duRmlsZSkuCmZ1bmN0aW9uIFJlbW92ZS1TdGFsZVJ1bm5lckZpbGVzKFtzdHJpbmdbXV0kS2VlcFN0ZXBzKSB7CiAgICAkZGlyID0gR2V0LVJ1bm5lckZvbGRlcgogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZGlyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lIC1tYXRjaCAnXmh2cnVuLShbMC05YS1mXXs4fSlcLnBzMSQnKSB7CiAgICAgICAgICAgIGlmICgkZi5OYW1lIC1uZSAoJ2h2cnVuLScgKyAoW3N0cmluZ10kSHZSdW5TaGEpLlN1YnN0cmluZygwLCA4KSArICcucHMxJykpIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfSBlbHNlaWYgKCRmLk5hbWUgLW1hdGNoICctc3RlcHMtKFswLTlhLWZdezh9KVwucHNtMSQnKSB7CiAgICAgICAgICAgIGlmIChAKCRLZWVwU3RlcHMpIC1ub3Rjb250YWlucyAkTWF0Y2hlc1sxXSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICAgICB9CiAgICB9Cn0KIyBOb3RoaW5nIG9mIG91cnMgaXMga2VwdCBvbmNlIHRoZSBhZ2VudCBpcyBnb25lIGFuZCBub3RoaW5nIGlzIG9wZW46IHRoZSB0YXNrcywgdGhlIGZpbGVzLCB0aGUgam91cm5hbCwgdGhlIGhvbGRzLgpmdW5jdGlvbiBJbnZva2UtU2VsZkNsZWFuIHsKICAgIGlmICgkbnVsbCAtbmUgKEdldC1TZXJ2aWNlIC1OYW1lIEVhc3lSTU1BZ2VudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkdCBpbiBAKEdldC1TY2hlZHVsZWRUYXNrIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uVGFza05hbWUuU3RhcnRzV2l0aCgnRWFzeVJNTSBIeXBlci1WICcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkgfSkpIHsgUmVtb3ZlLVdvcmtUYXNrICR0LlRhc2tOYW1lIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICRudWxsID0gUmVtb3ZlLU93bkZpbGUgKEdldC1SdW5uZXJGb2xkZXIpCiAgICBSZW1vdmUtT3BSZWdpc3RyeQogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSB0aGUgbG9vcCAtLS0tCmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckluZm8gewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgJGluZm8gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgaHZydW5TaGEgPSBbc3RyaW5nXSRIdlJ1blNoYTsgam91cm5hbFZlcnNpb24gPSAxIH0KICAgICAgICBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRpbmZvIC1Db21wcmVzcykKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIE9uZSBwYXNzOiBldmVyeSBvcGVuIGVudHJ5IGdldHMgb25lIHN0ZXAgb2Ygd29yay4gUmV0dXJucyBob3cgbWFueSBlbnRyaWVzIGFyZSBvcGVuIChydW5uaW5nLCBvciB3YWl0aW5nIHRvIGJlIGFja25vd2xlZGdlZCkuCmZ1bmN0aW9uIEludm9rZS1SdW5uZXJQYXNzKCRTZWVuKSB7CiAgICAkb3BlbiA9IDAKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJFNlZW4uQ29udGFpbnNLZXkoJGlkKSAtYW5kIFtpbnRdJGUucmV2aXNpb24gLWx0IFtpbnRdJFNlZW5bJGlkXSkgewogICAgICAgICAgICBpZiAoR2V0LUVudHJ5T3BlbiAkZSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2pvdXJuYWxfcm9sbGVkX2JhY2snICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIHdlbnQgYmFjayB0byBhbiBlYXJsaWVyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICAkU2VlblskaWRdID0gW2ludF0kZS5yZXZpc2lvbgogICAgICAgIGlmICgtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJG9wZW4rKwogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgdHJ5IHsgU3RlcC1PcEVudHJ5ICRlIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkb3Blbgp9CmZ1bmN0aW9uIEludm9rZS1SdW5uZXJCb2R5IHsKICAgIFdyaXRlLVJ1bm5lckluZm8KICAgIEludm9rZS1TdGFydHVwU2NhbgogICAgJG51bGwgPSBXYWl0LUh5cGVyVlNlcnZpY2VzCiAgICAkc2VlbiA9IEB7fQogICAgJGlkbGUgPSAwCiAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRvcGVuID0gSW52b2tlLVJ1bm5lclBhc3MgJHNlZW4KICAgICAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRsYXN0UHJ1bmUpLlRvdGFsTWludXRlcyAtZ2UgNjApIHsKICAgICAgICAgICAgSW52b2tlLVBydW5pbmcKICAgICAgICAgICAgJGtlZXAgPSBAKCkKICAgICAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZSAtYW5kICgoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpKSB7ICRrZWVwICs9IChbc3RyaW5nXSRlLnN0ZXBzU2hhKS5TdWJzdHJpbmcoMCwgW21hdGhdOjpNaW4oOCwgKFtzdHJpbmddJGUuc3RlcHNTaGEpLkxlbmd0aCkpIH0KICAgICAgICAgICAgfQogICAgICAgICAgICBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyAka2VlcAogICAgICAgICAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgfQogICAgICAgIGlmICgkb3BlbiAtZ3QgMCkgeyAkaWRsZSA9IDAgfSBlbHNlIHsgJGlkbGUgKz0gKEdldC1SdW5uZXJTZWNvbmRzKSB9CiAgICAgICAgaWYgKCRpZGxlIC1nZSAzMCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICBpZiAoSW52b2tlLVNlbGZDbGVhbikgeyByZXR1cm4gfQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgKEdldC1SdW5uZXJTZWNvbmRzKQogICAgfQp9CmZ1bmN0aW9uIEludm9rZS1PcFJ1bm5lciB7CiAgICAkbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLVJ1bm5lcicKICAgICRnb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRnb3QgPSAkbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRnb3QgPSAkdHJ1ZSB9CiAgICBpZiAoLW5vdCAkZ290KSB7ICRteC5EaXNwb3NlKCk7IHJldHVybiB9CiAgICB0cnkgewogICAgICAgIHRyeSB7IEludm9rZS1SdW5uZXJCb2R5IH0gY2F0Y2ggewogICAgICAgICAgICAjIFRoZSBsb29wJ3Mgb3duIGZhaWx1cmUgaXMga2VwdCBmb3Igd2hvZXZlciBsb29rcywgYW5kIHRoZSBuZXh0IHN0YXJ0IG9mIHRoZSBydW5uZXIgYmVnaW5zIHdpdGggdGhlIHN0YXJ0dXAgc2Nhbi4KICAgICAgICAgICAgdHJ5IHsgU2V0LU9wVmFsdWUgJycgJ1J1bm5lckVycm9yJyAoKEdldC1Ob3dUZXh0KSArICcgJyArIFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgewogICAgICAgIHRyeSB7ICRteC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJG14LkRpc3Bvc2UoKQogICAgfQp9CiMgV2hhdCB0aGUgdGFzaydzIGNvbW1hbmQgc2V0IChIdiB2YXJpYWJsZXMpIHNheXMgdG8gZG86IHRoZSBydW5uZXIsIG9yIG9uZSB3b3JrIHRhc2suCmZ1bmN0aW9uIFN0YXJ0LUh2RW50cnkgewogICAgJG1vZGUgPSBHZXQtVmFyaWFibGUgLU5hbWUgSHZNb2RlIC1WYWx1ZU9ubHkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmIChbc3RyaW5nXSRtb2RlIC1lcSAnd29yaycpIHsKICAgICAgICBJbnZva2UtT3BXb3JrIChbc3RyaW5nXShHZXQtVmFyaWFibGUgLU5hbWUgSHZPcCAtVmFsdWVPbmx5KSkgKFtpbnRdKEdldC1WYXJpYWJsZSAtTmFtZSBIdlN0ZXAgLVZhbHVlT25seSkpCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBJbnZva2UtT3BSdW5uZXIKfQoKU3RhcnQtSHZFbnRyeQo='))
$HvRunSha = '4cde43c013d1f6502dac29cdff22986b2d7fa6ba1c36c38e113f0d2329a8e2a5'
$HvStepsPrefix = 'transfer'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1UOiB0aGUgc3RlcHMgb2YgdGhlIHRyYW5zZmVyIHBhY2thZ2UncyBvcGVyYXRpb25zIChBRFItMDA5OSBzZWN0aW9uIDFiLjU7IGNvbnRyYWN0IHNlY3Rpb24gNi42KS4gVGhlIHJ1bm5lciBpbXBvcnRzIHRoaXMgZmlsZSBieSBpdHMgU0hBLTI1NiBhbmQgY2FsbHMKIyBJbnZva2UtU3RlcC08a2luZD4tPHN0ZXA+LCBUZXN0LVN0ZXAtLi4uLCBVbmRvLTxyb2xsYmFjaz4gYW5kIEdldC1TYWZlLTxraW5kPi4gSXQgcnVucyBhcyBTWVNURU0gaW4gdGhlIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSBwYXJhbWV0ZXIuCgojID09PT0gcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmVzIChXUC1UKTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIFRoZSBzdGVwcyBmaWxlIHJ1bnMgaW4gdGhlIHJ1bm5lciwgd2hlcmUgdGhlcmUgaXMgbm8gJHAsIHNvIG5vdGhpbmcgaGVyZSByZWFkcyBhIHBhcmFtZXRlcjogZXZlcnkgdmFsdWUgY29tZXMgaW4gYXMgYW4gYXJndW1lbnQuCmZ1bmN0aW9uIENvbnZlcnRUby1UeENpbVRleHQoJEluc3RhbmNlKSB7CiAgICAkc2VyID0gW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLlNlcmlhbGl6YXRpb24uQ2ltU2VyaWFsaXplcl06OkNyZWF0ZSgpCiAgICAkYnl0ZXMgPSAkc2VyLlNlcmlhbGl6ZSgkSW5zdGFuY2UsIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5TZXJpYWxpemF0aW9uLkluc3RhbmNlU2VyaWFsaXphdGlvbk9wdGlvbnNdOjpOb25lKQogICAgcmV0dXJuIFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVuaWNvZGUuR2V0U3RyaW5nKCRieXRlcykKfQpmdW5jdGlvbiBHZXQtVHhTZXJ2aWNlIHsKICAgIHJldHVybiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1hbmFnZW1lbnRTZXJ2aWNlKVswXQp9CiMgVGhlIHN5c3RlbSBvZiBhIGNsYXNzIChNc3ZtX0NvbXB1dGVyU3lzdGVtLCBvciBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBmb3IgYSBwbGFubmVkIFZNKSB3aG9zZSBuYW1lIGlzIHRoaXMgSUQsIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtVHhTeXN0ZW0oW3N0cmluZ10kSWQsIFtzdHJpbmddJENsYXNzKSB7CiAgICAkd2FudCA9ICRJZC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgJENsYXNzKSkgewogICAgICAgIGlmICgoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICR3YW50KSB7IHJldHVybiAkcyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhKb2JJZCgkUmVzdWx0KSB7CiAgICAkam9iID0gR2V0LVByb3AgJFJlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1lcSAkam9iKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10oR2V0LVByb3AgJGpvYiAnSW5zdGFuY2VJRCcpCn0KIyBUaGUgZXJyb3JzIGEgZmFpbGVkIG9yIHdhcm5lZCBqb2IgbGlzdHMgKEdldEVycm9yRXgpOiB7Y29kZSwgbWVzc2FnZSwgc291cmNlfS4gY29kZSBpcyBIeXBlci1WJ3Mgb3duIG1lc3NhZ2UgbnVtYmVyLgpmdW5jdGlvbiBHZXQtVHhKb2JJdGVtcygkSm9iKSB7CiAgICAkaXRlbXMgPSBAKCkKICAgIHRyeSB7CiAgICAgICAgJGUgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkSm9iIC1NZXRob2ROYW1lIEdldEVycm9yRXggLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBmb3JlYWNoICgkdCBpbiBAKCRlLkVycm9ycykpIHsKICAgICAgICAgICAgJHggPSBbeG1sXShbc3RyaW5nXSR0KQogICAgICAgICAgICAkY29kZSA9IDAKICAgICAgICAgICAgJG1zZyA9ICcnCiAgICAgICAgICAgICRzcmMgPSAnJwogICAgICAgICAgICBmb3JlYWNoICgkcHIgaW4gQCgkeC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICR2ID0gJycKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHByLlBTT2JqZWN0LlByb3BlcnRpZXNbJ1ZBTFVFJ10pIHsgJHYgPSBbc3RyaW5nXSRwci5WQUxVRSB9CiAgICAgICAgICAgICAgICAkbiA9IFtzdHJpbmddJHByLk5BTUUKICAgICAgICAgICAgICAgIGlmICgkbiAtZXEgJ01lc3NhZ2VJRCcpIHsgJG0gPSAwOyBpZiAoW2ludF06OlRyeVBhcnNlKCR2LCBbcmVmXSRtKSkgeyAkY29kZSA9ICRtIH0gfQogICAgICAgICAgICAgICAgZWxzZWlmICgkbiAtZXEgJ01lc3NhZ2UnKSB7ICRtc2cgPSAkdiB9CiAgICAgICAgICAgICAgICBlbHNlaWYgKCRuIC1lcSAnRXJyb3JTb3VyY2UnKSB7ICRzcmMgPSAkdiB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgJGl0ZW1zICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGNvZGU7IG1lc3NhZ2UgPSAkbXNnOyBzb3VyY2UgPSAkc3JjIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICByZXR1cm4gQCgkaXRlbXMpCn0KIyBXYWl0cyBhdCBtb3N0ICRTZWNvbmRzIGZvciBhIGpvYiB0aGF0IGEgQ0lNIG1ldGhvZCBzdGFydGVkLCByZWFkIGJ5IGl0cyBJRC4gSXQgb25seSB3YXRjaGVzOiBub3RoaW5nIGhlcmUgY2FuY2VscyBhIGpvYi4KIyB7ZG9uZSwgc3RhdGUsIGVycm9yQ29kZSwgdGV4dCwgaXRlbXN9OiBkb25lIGlzIGZhbHNlIHdoZW4gdGhlIGpvYiBpcyBzdGlsbCBnb2luZyBvciBjYW4gbm8gbG9uZ2VyIGJlIGZvdW5kLgpmdW5jdGlvbiBXYWl0LVR4Sm9iKFtzdHJpbmddJEpvYklkLCBbaW50XSRTZWNvbmRzKSB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkU2Vjb25kcykKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRqID0gR2V0LUpvYkJ5SWQgJEpvYklkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gMDsgZXJyb3JDb2RlID0gMDsgdGV4dCA9ICcnOyBpdGVtcyA9IEAoKSB9IH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkpIHsKICAgICAgICAgICAgJGl0ZW1zID0gQCgpCiAgICAgICAgICAgIGlmICgkc3RhdGUgLW5lIDcpIHsgJGl0ZW1zID0gQChHZXQtVHhKb2JJdGVtcyAkaikgfQogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkdHJ1ZTsgc3RhdGUgPSAkc3RhdGU7IGVycm9yQ29kZSA9IFtpbnRdJGouRXJyb3JDb2RlOyB0ZXh0ID0gW3N0cmluZ10kai5FcnJvckRlc2NyaXB0aW9uOyBpdGVtcyA9ICRpdGVtcyB9CiAgICAgICAgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICR1bnRpbCkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gJHN0YXRlOyBlcnJvckNvZGUgPSAwOyB0ZXh0ID0gJyc7IGl0ZW1zID0gQCgpIH0gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KIyBUaGUgYW5zd2VyIG9mIGEgQ0lNIG1ldGhvZCB0aGF0IG11c3QgZmluaXNoIHdpdGhpbiAkU2Vjb25kczogMCBvciBhIGpvYiB0aGF0IGVuZGVkIHdlbGwgaXMgJG51bGw7IGFueXRoaW5nIGVsc2UgaXMgdGhlIHdhaXQncyByZXN1bHQuCmZ1bmN0aW9uIENvbXBsZXRlLVR4Q2FsbCgkUmVzdWx0LCBbaW50XSRTZWNvbmRzKSB7CiAgICAkcnYgPSBbaW50XSRSZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9CiAgICAkdyA9IFdhaXQtVHhKb2IgKEdldC1UeEpvYklkICRSZXN1bHQpICRTZWNvbmRzCiAgICBpZiAoJHcuZG9uZSAtYW5kICR3LnN0YXRlIC1lcSA3KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJHcKfQpmdW5jdGlvbiBHZXQtVHhTZXR0aW5ncygkUGxhbm5lZCkgewogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkUGxhbm5lZCAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEpKSB7IHJldHVybiAkcyB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhQYXJ0cygkU2V0dGluZ3MsIFtzdHJpbmddJENsYXNzKSB7CiAgICByZXR1cm4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkU2V0dGluZ3MgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgJENsYXNzKQp9CiMgQ2hhbmdlcyBvbmUgcmVzb3VyY2Ugc2V0dGluZyBvZiBhIHBsYW5uZWQgVk0gKGEgZGlzaydzIGZpbGUsIGFuIGFkYXB0ZXIncyBzd2l0Y2gpIGFuZCB3YWl0cyBmb3IgSHlwZXItViB0byBmaW5pc2guCmZ1bmN0aW9uIFNldC1UeFJlc291cmNlKCRJbnN0YW5jZSkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgTW9kaWZ5UmVzb3VyY2VTZXR0aW5ncyAtQXJndW1lbnRzIEB7IFJlc291cmNlU2V0dGluZ3MgPSBAKENvbnZlcnRUby1UeENpbVRleHQgJEluc3RhbmNlKSB9IC1FcnJvckFjdGlvbiBTdG9wCiAgICAkdyA9IENvbXBsZXRlLVR4Q2FsbCAkciA2MAogICAgaWYgKCRudWxsIC1uZSAkdykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBjb3VsZCBub3QgY2hhbmdlIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZS4nIH0KfQojIERlc3Ryb3lzIGEgcGxhbm5lZCBWTSBieSBpdHMgSUQ6IG9ubHkgYSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBpcyBldmVyIGxvb2tlZCBhdCwgbmV2ZXIgYSByZWdpc3RlcmVkIFZNLiBUcnVlIHdoZW4gaXQgaXMgZ29uZS4KZnVuY3Rpb24gUmVtb3ZlLVR4UGxhbm5lZChbc3RyaW5nXSRJZCkgewogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkSWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBEZXN0cm95U3lzdGVtIC1Bcmd1bWVudHMgQHsgQWZmZWN0ZWRTeXN0ZW0gPSAkc3lzIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDYwCiAgICByZXR1cm4gKCRudWxsIC1lcSAkdykKfQpmdW5jdGlvbiBUZXN0LVR4SW5zaWRlKFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJFJvb3QpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRSb290KSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmdWxsID0gJycKICAgICRiYXNlID0gJycKICAgIHRyeSB7CiAgICAgICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkUGF0aCkKICAgICAgICAkYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRSb290KS5UcmltRW5kKCdcJykgKyAnXCcKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkZnVsbC5TdGFydHNXaXRoKCRiYXNlLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKQp9CiMgV2hhdCBhIHBsYW5uZWQgVk0gYXR0YWNoZXM6IHtzZXR0aW5nLCBraW5kLCBwYXRofS4ga2luZCBpcyBkaXNrIChhIHZpcnR1YWwgaGFyZCBkaXNrKSwgcGFzc3Rocm91Z2ggKGEgcGh5c2ljYWwgZGlzaykgb3IgcmVtb3ZhYmxlIChhIERWRCBvciBmbG9wcHkgaW1hZ2UpLgpmdW5jdGlvbiBHZXQtVHhEaXNrcygkU2V0dGluZ3MpIHsKICAgICRyb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZCBpbiBAKEdldC1UeFBhcnRzICRTZXR0aW5ncyAnTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhJykpIHsKICAgICAgICAkc3ViID0gW3N0cmluZ10kZC5SZXNvdXJjZVN1YlR5cGUKICAgICAgICAkcGF0aCA9ICcnCiAgICAgICAgJGhyID0gQCgkZC5Ib3N0UmVzb3VyY2UpCiAgICAgICAgaWYgKCRoci5Db3VudCAtZ3QgMCAtYW5kICRudWxsIC1uZSAkaHJbMF0pIHsgJHBhdGggPSBbc3RyaW5nXSRoclswXSB9CiAgICAgICAgJGtpbmQgPSAncmVtb3ZhYmxlJwogICAgICAgIGlmICgkc3ViLkluZGV4T2YoJ1ZpcnR1YWwgSGFyZCBEaXNrJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLWdlIDApIHsgJGtpbmQgPSAnZGlzaycgfQogICAgICAgIGVsc2VpZiAoJHN1Yi5JbmRleE9mKCdQaHlzaWNhbCBEaXNrJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLWdlIDApIHsgJGtpbmQgPSAncGFzc3Rocm91Z2gnIH0KICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdQHsgc2V0dGluZyA9ICRkOyBraW5kID0gJGtpbmQ7IHBhdGggPSAkcGF0aCB9CiAgICB9CiAgICByZXR1cm4gQCgkcm93cykKfQojIEEgZGlzayBmaWxlIGFuIGV4cG9ydCBtYWRlOiBpbiB0aGUgZm9sZGVyJ3MgIlZpcnR1YWwgSGFyZCBEaXNrcyIsIG9yIHRoZSBvbmUgZmlsZSBvZiB0aGF0IG5hbWUgYW55d2hlcmUgdW5kZXIgdGhlIGZvbGRlci4KZnVuY3Rpb24gRmluZC1UeERpc2tGaWxlKFtzdHJpbmddJFJvb3QsIFtzdHJpbmddJE5hbWUpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkTmFtZSkpIHsgcmV0dXJuICcnIH0KICAgICRkaXJlY3QgPSBKb2luLVBhdGggKEpvaW4tUGF0aCAkUm9vdCAnVmlydHVhbCBIYXJkIERpc2tzJykgJE5hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRkaXJlY3QgLVBhdGhUeXBlIExlYWYpIHsgcmV0dXJuICRkaXJlY3QgfQogICAgJGZvdW5kID0gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkUm9vdCAtUmVjdXJzZSAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLk5hbWUuRXF1YWxzKCROYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSB9KQogICAgaWYgKCRmb3VuZC5Db3VudCAtZXEgMSkgeyByZXR1cm4gW3N0cmluZ10kZm91bmRbMF0uRnVsbE5hbWUgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gdGhhdCB1c2VzIHRoZSBmaWxlICgnaW5fdXNlJyksIG5vdCBjb3VudGluZyB0aGUgcGxhbm5lZCBWTSBpdHNlbGY7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVHhPdGhlclVzZSgkRnUsIFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJFBsYW5uZWRJZCkgewogICAgJGMgPSAkUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgka2V5IGluIEAoJEZ1LlJvb3RzLktleXMpKSB7CiAgICAgICAgJHIgPSAkRnUuUm9vdHNbJGtleV0KICAgICAgICBpZiAoW3N0cmluZ10kci5raW5kIC1lcSAncGxhbm5lZCcgLWFuZCBbc3RyaW5nXSRyLm93bmVyIC1lcSAkUGxhbm5lZElkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGtleSAtZXEgJGMpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIH0KICAgIGlmICgkRnUuRGlzay5GaWxlcy5Db250YWluc0tleSgkYykpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIHJldHVybiAnJwp9CiMgV2hlcmUgZWFjaCBmaWxlIHRoZSBwbGFubmVkIFZNIG5hbWVzIHJlYWxseSBpcy4gQW4gZXhwb3J0IGtlZXBzIHRoZSBkaXNrcycgb2xkLCBhYnNvbHV0ZSBwYXRocyBpbiBpdHMgY29uZmlndXJhdGlvbiwgc28gYSBkaXNrIGlzCiMgdGFrZW4gZnJvbSB0aGUgaW1wb3J0IGZvbGRlciAodGhlIGNvcHkgdGhlIGV4cG9ydCBtYWRlKSwgbmV2ZXIgZnJvbSB3aGVyZSB0aGUgb2xkIFZNIGtlcHQgaXQuIEV2ZXJ5IGRpc2sgbXVzdCBlbmQgdXAgaW5zaWRlIHRoZQojIGZvbGRlciwgYmUgYSB2aXJ0dWFsIGhhcmQgZGlzayBmaWxlLCBwYXNzIHRoZSBwYXRoIHJ1bGVzIGFuZCBiZSBubyBvdGhlciBWTSdzLiBBIERWRCBvciBmbG9wcHkgaW1hZ2Ugb3V0c2lkZSB0aGUgZm9sZGVyIGlzIGVqZWN0ZWQuCiMgUmV0dXJucyByb3dzIHtraW5kLCBuYW1lLCBwYXRoLCBzdGF0ZX07IHN0YXRlIGlzIG9rLCByZXBvaW50ZWQsIGVqZWN0ZWQsIG1pc3NpbmcsIG91dHNpZGUsIGluX3VzZSwgbm90X2FfZGlzayBvciBwYXNzdGhyb3VnaC4KIyAkQXBwbHkgd3JpdGVzIHRoZSByZXBvaW50cyBhbmQgZWplY3RzIChNb2RpZnlSZXNvdXJjZVNldHRpbmdzIG9uIHRoZSBwbGFubmVkIFZNKTsgbm90aGluZyBlbHNlIGNoYW5nZXMuCmZ1bmN0aW9uIFJlc29sdmUtVHhEaXNrcygkU2V0dGluZ3MsIFtzdHJpbmddJFJvb3QsICRGdSwgW3N0cmluZ10kUGxhbm5lZElkLCBbYm9vbF0kQXBwbHkpIHsKICAgICRvdXQgPSBAKCkKICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LVR4RGlza3MgJFNldHRpbmdzKSkgewogICAgICAgICRuYW1lID0gJycKICAgICAgICBpZiAoJGQucGF0aCAtbmUgJycpIHsgJG5hbWUgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZC5wYXRoKSB9CiAgICAgICAgJHN0YXRlID0gJ29rJwogICAgICAgICR3YW50ID0gJGQucGF0aAogICAgICAgIGlmICgkZC5raW5kIC1lcSAncGFzc3Rocm91Z2gnKSB7CiAgICAgICAgICAgICRzdGF0ZSA9ICdwYXNzdGhyb3VnaCcKICAgICAgICB9IGVsc2VpZiAoJGQua2luZCAtZXEgJ3JlbW92YWJsZScpIHsKICAgICAgICAgICAgaWYgKCRkLnBhdGggLW5lICcnIC1hbmQgLW5vdCAoKFRlc3QtVHhJbnNpZGUgJGQucGF0aCAkUm9vdCkgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZC5wYXRoIC1QYXRoVHlwZSBMZWFmKSkpIHsKICAgICAgICAgICAgICAgICRzdGF0ZSA9ICdlamVjdGVkJwogICAgICAgICAgICAgICAgaWYgKCRBcHBseSkgeyAkZC5zZXR0aW5nLkhvc3RSZXNvdXJjZSA9IEAoKTsgU2V0LVR4UmVzb3VyY2UgJGQuc2V0dGluZyB9CiAgICAgICAgICAgIH0KICAgICAgICB9IGVsc2UgewogICAgICAgICAgICAkd2FudCA9ICcnCiAgICAgICAgICAgIGlmICgkZC5wYXRoIC1uZSAnJyAtYW5kIChUZXN0LVR4SW5zaWRlICRkLnBhdGggJFJvb3QpIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGQucGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgJHdhbnQgPSAkZC5wYXRoIH0gZWxzZSB7ICR3YW50ID0gRmluZC1UeERpc2tGaWxlICRSb290ICRuYW1lIH0KICAgICAgICAgICAgaWYgKCR3YW50IC1lcSAnJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ291dHNpZGUnCiAgICAgICAgICAgICAgICBpZiAoJGQucGF0aCAtbmUgJycgLWFuZCAoVGVzdC1UeEluc2lkZSAkZC5wYXRoICRSb290KSkgeyAkc3RhdGUgPSAnbWlzc2luZycgfQogICAgICAgICAgICB9IGVsc2VpZiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCR3YW50KS5Ub0xvd2VySW52YXJpYW50KCkgLW5vdG1hdGNoICdeXC4odmhkfHZoZHh8YXZoZHxhdmhkeCkkJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ25vdF9hX2Rpc2snCiAgICAgICAgICAgIH0gZWxzZWlmICgoR2V0LVBhdGhSZWFzb24gJHdhbnQpIC1uZSAnJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ291dHNpZGUnCiAgICAgICAgICAgIH0gZWxzZWlmICgoR2V0LVR4T3RoZXJVc2UgJEZ1ICR3YW50ICRQbGFubmVkSWQpIC1uZSAnJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ2luX3VzZScKICAgICAgICAgICAgfSBlbHNlaWYgKC1ub3QgJHdhbnQuRXF1YWxzKCRkLnBhdGgsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAncmVwb2ludGVkJwogICAgICAgICAgICAgICAgaWYgKCRBcHBseSkgeyAkZC5zZXR0aW5nLkhvc3RSZXNvdXJjZSA9IEAoJHdhbnQpOyBTZXQtVHhSZXNvdXJjZSAkZC5zZXR0aW5nIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkb3V0ICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBraW5kID0gJGQua2luZDsgbmFtZSA9ICRuYW1lOyBwYXRoID0gJHdhbnQ7IHN0YXRlID0gJHN0YXRlIH0KICAgIH0KICAgIHJldHVybiBAKCRvdXQpCn0KIyBUaGUgYWRhcHRlcnMgb2YgYSBwbGFubmVkIFZNOiB7c2V0dGluZywgbmFtZSwgc3dpdGNoSWR9OyBzd2l0Y2hJZCBpcyB0aGUgR1VJRCBvZiB0aGUgc3dpdGNoIHRoZSBhZGFwdGVyIHdhcyBjb25uZWN0ZWQgdG8sIG9yICcnLgpmdW5jdGlvbiBHZXQtVHhBZGFwdGVycygkU2V0dGluZ3MpIHsKICAgICRyb3dzID0gQCgpCiAgICBmb3JlYWNoICgkbiBpbiBAKEdldC1UeFBhcnRzICRTZXR0aW5ncyAnTXN2bV9FdGhlcm5ldFBvcnRBbGxvY2F0aW9uU2V0dGluZ0RhdGEnKSkgewogICAgICAgICRociA9IEAoJG4uSG9zdFJlc291cmNlKQogICAgICAgICRyZWYgPSAnJwogICAgICAgIGlmICgkaHIuQ291bnQgLWd0IDAgLWFuZCAkbnVsbCAtbmUgJGhyWzBdKSB7ICRyZWYgPSBbc3RyaW5nXSRoclswXSB9CiAgICAgICAgJHNpZCA9ICcnCiAgICAgICAgJG0gPSBbcmVnZXhdOjpNYXRjaCgkcmVmLCAnTmFtZT0iKFswLTlBLUZhLWZdezh9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezEyfSkiJykKICAgICAgICBpZiAoJG0uU3VjY2VzcykgeyAkc2lkID0gJG0uR3JvdXBzWzFdLlZhbHVlLlRvTG93ZXJJbnZhcmlhbnQoKSB9CiAgICAgICAgJHJvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IHNldHRpbmcgPSAkbjsgbmFtZSA9IFtzdHJpbmddJG4uRWxlbWVudE5hbWU7IHN3aXRjaElkID0gJHNpZCB9CiAgICB9CiAgICByZXR1cm4gQCgkcm93cykKfQpmdW5jdGlvbiBHZXQtVHhTd2l0Y2hJZHMgewogICAgJHNldCA9IEB7fQogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxFdGhlcm5ldFN3aXRjaCkpIHsgJHNldFsoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCldID0gJHRydWUgfQogICAgcmV0dXJuICRzZXQKfQpmdW5jdGlvbiBHZXQtVHhTd2l0Y2hSZWYoW3N0cmluZ10kU3dpdGNoSWQpIHsKICAgIHJldHVybiAoJ1xcJyArIFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lICsgJ1xyb290XHZpcnR1YWxpemF0aW9uXHYyOk1zdm1fVmlydHVhbEV0aGVybmV0U3dpdGNoLkNyZWF0aW9uQ2xhc3NOYW1lPSJNc3ZtX1ZpcnR1YWxFdGhlcm5ldFN3aXRjaCIsTmFtZT0iJyArICRTd2l0Y2hJZC5Ub1VwcGVySW52YXJpYW50KCkgKyAnIicpCn0KIyBBbiBhZGFwdGVyIHdob3NlIHN3aXRjaCBpcyBub3Qgb24gdGhpcyBob3N0IGlzIGNvbm5lY3RlZCB0byAkU3dpdGNoSWQsIG9yIGxlZnQgZGlzY29ubmVjdGVkIHdoZW4gdGhhdCBpcyAnJy4gUmV0dXJucyByb3dzIHtuYW1lLCBzd2l0Y2hJZCwgc3dpdGNoTWlzc2luZ30uCmZ1bmN0aW9uIFNldC1UeEFkYXB0ZXJzKCRTZXR0aW5ncywgW3N0cmluZ10kU3dpdGNoSWQsIFtib29sXSRBcHBseSkgewogICAgJGtub3duID0gR2V0LVR4U3dpdGNoSWRzCiAgICAkcm93cyA9IEAoKQogICAgZm9yZWFjaCAoJGEgaW4gQChHZXQtVHhBZGFwdGVycyAkU2V0dGluZ3MpKSB7CiAgICAgICAgJG1pc3NpbmcgPSAoJGEuc3dpdGNoSWQgLW5lICcnIC1hbmQgLW5vdCAka25vd24uQ29udGFpbnNLZXkoJGEuc3dpdGNoSWQpKQogICAgICAgIGlmICgkbWlzc2luZyAtYW5kICRBcHBseSkgewogICAgICAgICAgICAjIExlZnQgd2l0aCBubyBzd2l0Y2gsIHRoZSBjb25uZWN0aW9uIGlzIHR1cm5lZCBvZmYgdG9vIChFbmFibGVkU3RhdGUgMywgYXMgRGlzY29ubmVjdC1WTU5ldHdvcmtBZGFwdGVyIGxlYXZlcyBpdCk6IGFuCiAgICAgICAgICAgICMgZW5hYmxlZCBjb25uZWN0aW9uIHRvIG5vIHN3aXRjaCBpcyBvbmUgSHlwZXItViByZWZ1c2VzIHRvIHJlZ2lzdGVyIG9uIGEgaG9zdCB0aGF0IGhhcyBubyBzd2l0Y2ggYXQgYWxsLgogICAgICAgICAgICBpZiAoJFN3aXRjaElkIC1uZSAnJykgeyAkYS5zZXR0aW5nLkhvc3RSZXNvdXJjZSA9IEAoR2V0LVR4U3dpdGNoUmVmICRTd2l0Y2hJZCk7ICRhLnNldHRpbmcuRW5hYmxlZFN0YXRlID0gW3VpbnQxNl0yIH0gZWxzZSB7ICRhLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgpOyAkYS5zZXR0aW5nLkVuYWJsZWRTdGF0ZSA9IFt1aW50MTZdMyB9CiAgICAgICAgICAgIFNldC1UeFJlc291cmNlICRhLnNldHRpbmcKICAgICAgICB9CiAgICAgICAgJHJvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG5hbWUgPSAkYS5uYW1lOyBzd2l0Y2hJZCA9ICRhLnN3aXRjaElkOyBzd2l0Y2hNaXNzaW5nID0gJG1pc3NpbmcgfQogICAgfQogICAgcmV0dXJuIEAoJHJvd3MpCn0KIyBJbXBvcnRzIGEgY29uZmlndXJhdGlvbiBmaWxlIGFzIGEgcGxhbm5lZCBWTSAobm90aGluZyBpcyByZWdpc3RlcmVkKS4gJE5ld0lkIGFza3MgSHlwZXItViBmb3IgYSBuZXcgaWRlbnRpZmllci4gUmV0dXJucyB0aGUgcGxhbm5lZAojIHN5c3RlbSwgb3Igc3RvcHMgd2l0aCB0aGUgcmVmdXNhbDsgYSBwbGFubmVkIFZNIHRoYXQgSHlwZXItViBtYWRlIGFuZCB0aGlzIGNhbm5vdCBuYW1lIGlzIG5ldmVyIGxlZnQgdW5rbm93bjogdGhlIGNhbGxlciBqb3VybmFscyBmaXJzdC4KZnVuY3Rpb24gSW1wb3J0LVR4UGxhbm5lZChbc3RyaW5nXSRWbWN4LCBbc3RyaW5nXSRTbmFwc2hvdHMsIFtib29sXSROZXdJZCkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgSW1wb3J0U3lzdGVtRGVmaW5pdGlvbiAtQXJndW1lbnRzIEB7IFN5c3RlbURlZmluaXRpb25GaWxlID0gJFZtY3g7IFNuYXBzaG90Rm9sZGVyID0gJFNuYXBzaG90czsgR2VuZXJhdGVOZXdTeXN0ZW1JZGVudGlmaWVyID0gJE5ld0lkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDEyMAogICAgaWYgKCRudWxsIC1uZSAkdykgewogICAgICAgICR3aHkgPSBbc3RyaW5nXSR3LnRleHQKICAgICAgICBmb3JlYWNoICgkaSBpbiBAKCR3Lml0ZW1zKSkgewogICAgICAgICAgICAkZmlyc3QgPSBbc3RyaW5nXSRpLm1lc3NhZ2UKICAgICAgICAgICAgaWYgKCRmaXJzdCAtbmUgJycpIHsgJHdoeSA9ICRmaXJzdDsgYnJlYWsgfQogICAgICAgIH0KICAgICAgICBpZiAoJHdoeSAtZXEgJycpIHsgJHdoeSA9ICdIeXBlci1WIGNvdWxkIG5vdCByZWFkIHRoYXQgdmlydHVhbCBtYWNoaW5lLicgfQogICAgICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICR3aHkKICAgIH0KICAgICRwbGFubmVkID0gR2V0LVByb3AgJHIgJ0ltcG9ydGVkU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkcGxhbm5lZCAtb3IgW3N0cmluZ10oR2V0LVByb3AgJHBsYW5uZWQgJ05hbWUnKSAtZXEgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgZGlkIG5vdCBzYXkgd2hpY2ggcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgaXQgbWFkZS4nIH0KICAgICRmb3VuZCA9IEdldC1UeFN5c3RlbSAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKSAnTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRmb3VuZCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCB0aGVyZS4nIH0KICAgIHJldHVybiAkZm91bmQKfQojIEh5cGVyLVYncyBvd24gY2hlY2sgb2YgYSBwbGFubmVkIFZNOiB0aGUgcHJvYmxlbXMgaXQgbGlzdHMsIGFzIHtjb2RlLCBtZXNzYWdlLCBzb3VyY2V9OyBub25lIG1lYW5zIGl0IGNhbiBiZSByZWdpc3RlcmVkLgpmdW5jdGlvbiBUZXN0LVR4UGxhbm5lZCgkUGxhbm5lZCkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgVmFsaWRhdGVQbGFubmVkU3lzdGVtIC1Bcmd1bWVudHMgQHsgUGxhbm5lZFN5c3RlbSA9ICRQbGFubmVkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICRydiA9IFtpbnRdJHIuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLWVxIDApIHsgcmV0dXJuIEAoKSB9CiAgICBpZiAoJHJ2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkcnYgfQogICAgJHcgPSBXYWl0LVR4Sm9iIChHZXQtVHhKb2JJZCAkcikgMTIwCiAgICBpZiAoLW5vdCAkdy5kb25lKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIGRpZCBub3QgZmluaXNoIGNoZWNraW5nIHRoZSB2aXJ0dWFsIG1hY2hpbmUuIEZvbGxvdyBpdCBpbiBUYXNrcy4nIH0KICAgIGlmICgkdy5zdGF0ZSAtZXEgNykgeyByZXR1cm4gQCgpIH0KICAgICRpdGVtcyA9IEAoJHcuaXRlbXMpCiAgICBpZiAoJGl0ZW1zLkNvdW50IC1lcSAwKSB7ICRpdGVtcyA9IEAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAwOyBtZXNzYWdlID0gW3N0cmluZ10kdy50ZXh0OyBzb3VyY2UgPSAnJyB9KSB9CiAgICByZXR1cm4gJGl0ZW1zCn0KIyBUaGUgcmVmdXNhbHMgb2YgYW4gaW1wb3J0LCBpbiBvbmUgcGxhY2Ugc28gdGhlIHNjcmlwdHMgYW5kIHRoZSBzdGVwcyBzYXkgdGhlIHNhbWUgd29yZHMuCmZ1bmN0aW9uIEdldC1UeEJhZERpc2soJFJvd3MpIHsKICAgIGZvcmVhY2ggKCRyb3cgaW4gQCgkUm93cykpIHsKICAgICAgICBpZiAoQCgnbWlzc2luZycsICdvdXRzaWRlJywgJ2luX3VzZScsICdub3RfYV9kaXNrJywgJ3Bhc3N0aHJvdWdoJykgLWNvbnRhaW5zIFtzdHJpbmddJHJvdy5zdGF0ZSkgeyByZXR1cm4gJHJvdyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBTdG9wLVR4RGlza091dHNpZGUoJFJvdykgewogICAgJHdoYXQgPSBbc3RyaW5nXSRSb3cubmFtZQogICAgaWYgKCR3aGF0IC1lcSAnJykgeyAkd2hhdCA9ICdhIGRpc2snIH0KICAgIFN0b3AtV2l0aCAnaW1wb3J0X2Rpc2tfb3V0c2lkZScgKCdUaGUgY29uZmlndXJhdGlvbiBuYW1lcyBhIGRpc2sgdGhhdCBpcyBub3QgaW4gdGhlIGZvbGRlciB5b3UgY2hvc2UsIG9yIHRoYXQgYW5vdGhlciB2aXJ0dWFsIG1hY2hpbmUgdXNlcyAoJyArICR3aGF0ICsgJykuIE5vdGhpbmcgd2FzIHJlZ2lzdGVyZWQuJykKfQpmdW5jdGlvbiBTdG9wLVR4SW5jb21wYXRpYmxlKFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgIGlmICgkTWVzc2FnZSAtZXEgJycpIHsgJE1lc3NhZ2UgPSAnSHlwZXItViByZXBvcnRzIGEgcHJvYmxlbSB3aXRoIHRoZSBjb25maWd1cmF0aW9uLicgfQogICAgU3RvcC1XaXRoICdpbXBvcnRfaW5jb21wYXRpYmxlJyAkTWVzc2FnZQp9CmZ1bmN0aW9uIFN0b3AtVHhDaGFuZ2VkIHsKICAgIFN0b3AtV2l0aCAnaW1wb3J0X2NoYW5nZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIGluIHRoYXQgZm9sZGVyIGlzIG5vdCB0aGUgb25lIHRoYXQgd2FzIGNoZWNrZWQuIENoZWNrIGl0IGFnYWluLicKfQojID09PT0gZW5kIG9mIHRoZSBzaGFyZWQgYmxvY2sgPT09PQojID09PT0gaW1hZ2UgZG93bmxvYWRzIChXUC1JKTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIFRoZSBydWxlcyBvZiBhbiBhZGRyZXNzIGEgZG93bmxvYWQgbWF5IGNvbWUgZnJvbSwgdGhlIG5hbWVzIG9mIHRoZSBwYXJ0aWFsIGZpbGVzLCBhbmQgdGhlIHJlY29yZHMgb2YgdGhlIGltYWdlcyBFYXN5Uk1NIGZldGNoZWQuIFRoZSBzdGVwcyBmaWxlIHJ1bnMgaW4KIyB0aGUgcnVubmVyLCB3aGVyZSB0aGVyZSBpcyBubyAkcCwgc28gbm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4gQ2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzIG9ubHkuCmZ1bmN0aW9uIEdldC1Jc29MaW1pdHMgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBtYXhCeXRlcyA9IFtsb25nXTE3MTc5ODY5MTg0OyBtYXhSZWRpcmVjdHMgPSAzOyBtYXhVcmwgPSAyMDQ4IH0KfQojIFRoZSB0d28gcmVmdXNhbHMgb25seSB0aGUgc3RlcHMgb2YgYSBkb3dubG9hZCBwcmludDogYSBmaWxlIHRoYXQgaXMgbm90IHRoZSBvbmUgYXNrZWQgZm9yLCBhbmQgYSBqb2IgdGhhdCBjYW5ub3QgYmUgZm91bmQgb3IgaGFzIG5vdCBmaW5pc2hlZC4gRWFjaCBpcyBvbmUKIyBjb2RlIHdpdGggb25lIHRleHQgaW4gdGhlIGNvbnNvbGUncyB0YWJsZSAoYSBmdW5jdGlvbiwgc28gYSBjb2RlIGlzIHdyaXR0ZW4gZG93biBvbmNlLCB3aGVyZSB0aGUgY2hlY2tzIG9mIHRoZSBzY3JpcHRzIGNhbiByZWFkIGl0KS4KZnVuY3Rpb24gU3RvcC1Jc29IYXNoTWlzbWF0Y2goW3N0cmluZ10kVGV4dCkgeyBTdG9wLVdpdGggJ2lzb19oYXNoX21pc21hdGNoJyAkVGV4dCB9CmZ1bmN0aW9uIFN0b3AtSXNvSm9iVW5rbm93bihbc3RyaW5nXSRUZXh0KSB7IFN0b3AtV2l0aCAnam9iX3Vua25vd24nICRUZXh0IH0KIyBXaHkgYW4gSVB2NCBhZGRyZXNzIChpdHMgZm91ciBieXRlcykgaXMgbm90IGEgcGxhY2UgYSBkb3dubG9hZCBtYXkgY29tZSBmcm9tLCBvciAnJyBmb3IgYSBwdWJsaWMgb25lLgpmdW5jdGlvbiBHZXQtSXNvVjRSZWFzb24oW2J5dGVbXV0kQnl0ZXMpIHsKICAgICRhID0gW2ludF0kQnl0ZXNbMF0KICAgICRiID0gW2ludF0kQnl0ZXNbMV0KICAgICRjID0gW2ludF0kQnl0ZXNbMl0KICAgIGlmICgkYSAtZXEgMCAtb3IgJGEgLWVxIDEwIC1vciAkYSAtZXEgMTI3IC1vciAkYSAtZ2UgMjI0KSB7IHJldHVybiAnYSBwcml2YXRlLCBsb29wYmFjaywgbXVsdGljYXN0IG9yIHJlc2VydmVkIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTAwIC1hbmQgJGIgLWdlIDY0IC1hbmQgJGIgLWxlIDEyNykgeyByZXR1cm4gJ2EgY2Fycmllci1ncmFkZSBOQVQgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxNjkgLWFuZCAkYiAtZXEgMjU0KSB7IHJldHVybiAnYSBsaW5rLWxvY2FsIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTcyIC1hbmQgJGIgLWdlIDE2IC1hbmQgJGIgLWxlIDMxKSB7IHJldHVybiAnYSBwcml2YXRlIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTkyIC1hbmQgJGIgLWVxIDE2OCkgeyByZXR1cm4gJ2EgcHJpdmF0ZSBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE5MiAtYW5kICRiIC1lcSAwIC1hbmQgKCRjIC1lcSAwIC1vciAkYyAtZXEgMikpIHsgcmV0dXJuICdhIHJlc2VydmVkIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTkyIC1hbmQgJGIgLWVxIDg4IC1hbmQgJGMgLWVxIDk5KSB7IHJldHVybiAnYSByZXNlcnZlZCBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE5OCAtYW5kICgkYiAtZXEgMTggLW9yICRiIC1lcSAxOSkpIHsgcmV0dXJuICdhIGJlbmNobWFya2luZyBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE5OCAtYW5kICRiIC1lcSA1MSAtYW5kICRjIC1lcSAxMDApIHsgcmV0dXJuICdhIGRvY3VtZW50YXRpb24gYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAyMDMgLWFuZCAkYiAtZXEgMCAtYW5kICRjIC1lcSAxMTMpIHsgcmV0dXJuICdhIGRvY3VtZW50YXRpb24gYWRkcmVzcycgfQogICAgcmV0dXJuICcnCn0KIyBXaHkgYW4gYWRkcmVzcyBpcyBub3QgYSBwbGFjZSBhIGRvd25sb2FkIG1heSBjb21lIGZyb20gKHRoZSBTU1JGIGd1YXJkKSwgb3IgJycuIE9ubHkgYSBnbG9iYWwgdW5pY2FzdCBhZGRyZXNzIHBhc3NlczogYSBuYW1lIHRoYXQgcmVzb2x2ZXMgdG8gdGhlCiMgY29tcHV0ZXIgaXRzZWxmLCB0byBhIHByaXZhdGUgbmV0d29yaywgdG8gYSBsaW5rLWxvY2FsLCBjYXJyaWVyLWdyYWRlIE5BVCwgZG9jdW1lbnRhdGlvbiwgbXVsdGljYXN0IG9yIHJlc2VydmVkIHJhbmdlLCBvciB0byBhIHR1bm5lbGxpbmcgb3IKIyB0cmFuc2xhdGlvbiByYW5nZSBpcyByZWZ1c2VkLCBzbyBhIGRvd25sb2FkIGNhbiBuZXZlciBiZSBtYWRlIHRvIHJlYWQgc29tZXRoaW5nIGluc2lkZSB0aGUgbmV0d29yay4KZnVuY3Rpb24gR2V0LUlzb0FkZHJlc3NSZWFzb24oW1N5c3RlbS5OZXQuSVBBZGRyZXNzXSRJcCkgewogICAgJGJ5dGVzID0gJElwLkdldEFkZHJlc3NCeXRlcygpCiAgICBpZiAoJElwLkFkZHJlc3NGYW1pbHkgLWVxIFtTeXN0ZW0uTmV0LlNvY2tldHMuQWRkcmVzc0ZhbWlseV06OkludGVyTmV0d29yaykgeyByZXR1cm4gKEdldC1Jc29WNFJlYXNvbiAkYnl0ZXMpIH0KICAgIGlmICgkSXAuQWRkcmVzc0ZhbWlseSAtbmUgW1N5c3RlbS5OZXQuU29ja2V0cy5BZGRyZXNzRmFtaWx5XTo6SW50ZXJOZXR3b3JrVjYpIHsgcmV0dXJuICdhbiBhZGRyZXNzIG9mIGEga2luZCB0aGF0IGlzIG5vdCBhbGxvd2VkJyB9CiAgICAkbWFwcGVkID0gJHRydWUKICAgIGZvciAoJGkgPSAwOyAkaSAtbHQgMTA7ICRpKyspIHsgaWYgKCRieXRlc1skaV0gLW5lIDApIHsgJG1hcHBlZCA9ICRmYWxzZSB9IH0KICAgIGlmICgkbWFwcGVkIC1hbmQgJGJ5dGVzWzEwXSAtZXEgMjU1IC1hbmQgJGJ5dGVzWzExXSAtZXEgMjU1KSB7IHJldHVybiAoR2V0LUlzb1Y0UmVhc29uIChbYnl0ZVtdXUAoJGJ5dGVzWzEyXSwgJGJ5dGVzWzEzXSwgJGJ5dGVzWzE0XSwgJGJ5dGVzWzE1XSkpKSB9CiAgICBpZiAoKCRieXRlc1swXSAtYmFuZCAyMjQpIC1uZSAzMikgeyByZXR1cm4gJ2FuIGFkZHJlc3MgdGhhdCBpcyBub3QgYSBnbG9iYWwgaW50ZXJuZXQgYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgMzIgLWFuZCAkYnl0ZXNbMV0gLWVxIDEgLWFuZCAkYnl0ZXNbMl0gLWVxIDAgLWFuZCAkYnl0ZXNbM10gLWVxIDApIHsgcmV0dXJuICdhIHR1bm5lbGxpbmcgYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgMzIgLWFuZCAkYnl0ZXNbMV0gLWVxIDEgLWFuZCAkYnl0ZXNbMl0gLWVxIDEzIC1hbmQgJGJ5dGVzWzNdIC1lcSAxODQpIHsgcmV0dXJuICdhIGRvY3VtZW50YXRpb24gYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgMzIgLWFuZCAkYnl0ZXNbMV0gLWVxIDIpIHsgcmV0dXJuICdhIHR1bm5lbGxpbmcgYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgNjMgLWFuZCAkYnl0ZXNbMV0gLWVxIDI1NSAtYW5kICgkYnl0ZXNbMl0gLWJhbmQgMjQwKSAtZXEgMCkgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICByZXR1cm4gJycKfQojIFdoeSBhIHRleHQgaXMgbm90IGFuIGFkZHJlc3MgYSBkb3dubG9hZCBtYXkgdXNlLCBmcm9tIHRoZSB0ZXh0IGFsb25lOiBodHRwcyBvbmx5LCBubyB1c2VyIG5hbWUgb3IgcGFzc3dvcmQsIHBvcnQgNDQzIG9ubHksIGEgbmFtZSBpbiBETlMgYW5kIG5vdCBhCiMgbnVtYmVyLCBubyBuYW1lIHRoYXQgaXMgb25seSB2YWxpZCBpbnNpZGUgYSBuZXR3b3JrLiAnJyB3aGVuIGl0IHBhc3NlcyAodGhlIG5hbWUgaXMgcmVzb2x2ZWQgYXBhcnQsIGJ5IEdldC1Jc29Ib3N0UmVhc29uKS4KZnVuY3Rpb24gR2V0LUlzb1VybFJlYXNvbihbc3RyaW5nXSRVcmwpIHsKICAgICRsaW0gPSBHZXQtSXNvTGltaXRzCiAgICBpZiAoJFVybC5MZW5ndGggLWd0ICRsaW0ubWF4VXJsKSB7IHJldHVybiAnVGhlIGFkZHJlc3MgaXMgdG9vIGxvbmcuJyB9CiAgICAkdSA9ICRudWxsCiAgICBpZiAoLW5vdCBbVXJpXTo6VHJ5Q3JlYXRlKCRVcmwsIFtVcmlLaW5kXTo6QWJzb2x1dGUsIFtyZWZdJHUpKSB7IHJldHVybiAnVGhpcyBpcyBub3QgYW4gYWRkcmVzcy4nIH0KICAgIGlmICgkdS5TY2hlbWUgLW5lICdodHRwcycpIHsgcmV0dXJuICdPbmx5IGh0dHBzIGFkZHJlc3NlcyBhcmUgYWxsb3dlZC4nIH0KICAgIGlmICgkdS5Vc2VySW5mbyAtbmUgJycpIHsgcmV0dXJuICdUaGUgYWRkcmVzcyBtdXN0IG5vdCBjYXJyeSBhIHVzZXIgbmFtZSBvciBhIHBhc3N3b3JkLicgfQogICAgaWYgKCR1LlBvcnQgLW5lIDQ0MykgeyByZXR1cm4gJ09ubHkgdGhlIHN0YW5kYXJkIGh0dHBzIHBvcnQgKDQ0MykgaXMgYWxsb3dlZC4nIH0KICAgIGlmICgkdS5Ib3N0TmFtZVR5cGUgLW5lIFtTeXN0ZW0uVXJpSG9zdE5hbWVUeXBlXTo6RG5zKSB7IHJldHVybiAnR2l2ZSB0aGUgYWRkcmVzcyB3aXRoIGEgbmFtZSwgbm90IGEgbnVtYmVyLicgfQogICAgJG5hbWUgPSAkdS5JZG5Ib3N0LlRvTG93ZXJJbnZhcmlhbnQoKS5UcmltRW5kKCcuJykKICAgIGlmICgkbmFtZSAtbm90bWF0Y2ggJ15bYS16MC05XShbYS16MC05LV0qW2EtejAtOV0pPyhcLlthLXowLTldKFthLXowLTktXSpbYS16MC05XSk/KSskJykgeyByZXR1cm4gJ1RoZSBhZGRyZXNzIG11c3QgbmFtZSBhIGhvc3Qgb24gdGhlIGludGVybmV0LicgfQogICAgaWYgKCRuYW1lIC1tYXRjaCAnXC4oWzAtOV0rfDB4WzAtOWEtZl0qKSQnKSB7IHJldHVybiAnR2l2ZSB0aGUgYWRkcmVzcyB3aXRoIGEgbmFtZSwgbm90IGEgbnVtYmVyLicgfQogICAgZm9yZWFjaCAoJHN1ZmZpeCBpbiBAKCcubG9jYWxob3N0JywgJy5sb2NhbCcsICcubG9jYWxkb21haW4nLCAnLmludGVybmFsJywgJy5pbnRyYW5ldCcsICcubGFuJywgJy5ob21lJywgJy5jb3JwJywgJy5wcml2YXRlJywgJy5ob21lLmFycGEnLCAnLnRlc3QnLCAnLmludmFsaWQnLCAnLmV4YW1wbGUnKSkgewogICAgICAgIGlmICgkbmFtZS5FbmRzV2l0aCgkc3VmZml4LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAnVGhlIGFkZHJlc3MgbmFtZXMgYSBob3N0IGluc2lkZSBhIG5ldHdvcmssIG5vdCBvbiB0aGUgaW50ZXJuZXQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFdoeSBhIGhvc3QgbmFtZSBpcyBub3Qgb25lIGEgZG93bmxvYWQgbWF5IGNvbWUgZnJvbTogaXQgbXVzdCByZXNvbHZlLCBhbmQgZXZlcnkgYWRkcmVzcyBpdCByZXNvbHZlcyB0byBtdXN0IHBhc3MgR2V0LUlzb0FkZHJlc3NSZWFzb24uICcnIHdoZW4gaXQgZG9lcy4KZnVuY3Rpb24gR2V0LUlzb0hvc3RSZWFzb24oW3N0cmluZ10kSG9zdE5hbWUpIHsKICAgICRmb3VuZCA9IEAoKQogICAgdHJ5IHsgJGZvdW5kID0gQChbU3lzdGVtLk5ldC5EbnNdOjpHZXRIb3N0QWRkcmVzc2VzKCRIb3N0TmFtZSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBuYW1lIG9mIHRoZSBob3N0IGRvZXMgbm90IHJlc29sdmUuJyB9CiAgICBpZiAoJGZvdW5kLkNvdW50IC1lcSAwKSB7IHJldHVybiAnVGhlIG5hbWUgb2YgdGhlIGhvc3QgZG9lcyBub3QgcmVzb2x2ZS4nIH0KICAgIGZvcmVhY2ggKCRpcCBpbiAkZm91bmQpIHsKICAgICAgICAkd2h5ID0gR2V0LUlzb0FkZHJlc3NSZWFzb24gJGlwCiAgICAgICAgaWYgKCR3aHkgLW5lICcnKSB7IHJldHVybiAoJ1RoZSBuYW1lIG9mIHRoZSBob3N0IHJlc29sdmVzIHRvICcgKyAkd2h5ICsgJy4nKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIEJvdGg6IHRoZSB0ZXh0LCB0aGVuIHRoZSBuYW1lLgpmdW5jdGlvbiBHZXQtSXNvVGFyZ2V0UmVhc29uKFtzdHJpbmddJFVybCkgewogICAgJHdoeSA9IEdldC1Jc29VcmxSZWFzb24gJFVybAogICAgaWYgKCR3aHkgLW5lICcnKSB7IHJldHVybiAkd2h5IH0KICAgIHJldHVybiAoR2V0LUlzb0hvc3RSZWFzb24gKFtVcmldJFVybCkuSWRuSG9zdCkKfQojIFdoeSBhIGZpbGUgbmFtZSBtYXkgbm90IGJlIHRoZSBuYW1lIG9mIGEgZG93bmxvYWRlZCBpbWFnZSwgb3IgJycuCmZ1bmN0aW9uIEdldC1Jc29OYW1lUmVhc29uKFtzdHJpbmddJE5hbWUpIHsKICAgIGlmICgkTmFtZSAtbm90bWF0Y2ggJ15bQS1aYS16MC05XVtBLVphLXowLTkgLl8oKSstXXswLDk1fVwuaXNvJCcpIHsgcmV0dXJuICdVc2UgYSBwbGFpbiBmaWxlIG5hbWUgZW5kaW5nIGluIC5pc28uJyB9CiAgICBpZiAoJE5hbWUuRW5kc1dpdGgoJy5wYXJ0LmlzbycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnQSBuYW1lIGVuZGluZyBpbiAucGFydC5pc28gaXMgdGhlIG5hbWUgb2YgYSBkb3dubG9hZCB0aGF0IGlzIG5vdCBmaW5pc2hlZC4nIH0KICAgIGlmICgkTmFtZS5Db250YWlucygnLi4nKSAtb3IgJE5hbWUuVHJpbUVuZCgpLkxlbmd0aCAtbmUgJE5hbWUuTGVuZ3RoKSB7IHJldHVybiAnVGhlIG5hbWUgbXVzdCBub3QgY29udGFpbiAuLiBvciBlbmQgd2l0aCBhIHNwYWNlLicgfQogICAgcmV0dXJuICcnCn0KIyBXaGVyZSBhIGRvd25sb2FkIGlzIHdyaXR0ZW4gdW50aWwgaXQgaXMgY2hlY2tlZDogYSBzdGFnaW5nIGZvbGRlciBvZiBpdHMgb3duIGJlc2lkZSB0aGUgZmluYWwgZmlsZSAoZXZlcnkgb3RoZXIgYWN0aW9uIHJlZnVzZXMgc3VjaCBhIGZvbGRlciksIGFuZCBpbiBpdAojIHRoZSBuYW1lIHdpdGggLnBhcnQgYmVmb3JlIC5pc28uIFRoZSBmaW5hbCBuYW1lIGlzIG9ubHkgZXZlciBtYWRlIGJ5IGEgcmVuYW1lIG9mIHRoaXMgZmlsZS4KZnVuY3Rpb24gR2V0LUlzb1N0YWdlKFtzdHJpbmddJEZpbmFsUGF0aCwgW3N0cmluZ10kT3BJZCkgewogICAgcmV0dXJuIChKb2luLVBhdGggKFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJEZpbmFsUGF0aCkpICgnLmVhc3lybW0tcGFydGlhbC0nICsgJE9wSWQuU3Vic3RyaW5nKDAsIDgpKSkKfQpmdW5jdGlvbiBHZXQtSXNvUGFydFBhdGgoW3N0cmluZ10kRmluYWxQYXRoLCBbc3RyaW5nXSRPcElkKSB7CiAgICByZXR1cm4gKEpvaW4tUGF0aCAoR2V0LUlzb1N0YWdlICRGaW5hbFBhdGggJE9wSWQpIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJEZpbmFsUGF0aCkgKyAnLnBhcnQuaXNvJykpCn0KIyBUaGUgcmVjb3JkIG9mIGEgY2hlY2tlZCBpbWFnZToga2VwdCBpbiB0aGUgam91cm5hbCBrZXkgdW5kZXIgSXNvXDxmaXJzdCAyNCBoZXggb2YgdGhlIFNIQS0yNTYgb2YgdGhlIGxvd2VyLWNhc2UgcGF0aD4sIGFuZCB1c2VkIG9ubHkgd2hpbGUgdGhlIGZpbGUgc3RpbGwgaGFzIHRoZQojIHNpemUgYW5kIHRpbWUgaXQgaGFkIHdoZW4gaXQgd2FzIGNoZWNrZWQuCmZ1bmN0aW9uIEdldC1Jc29SZWNvcmRLZXkoW3N0cmluZ10kUGF0aCkgewogICAgJHNoYSA9IFtTeXN0ZW0uU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpCiAgICAkaGV4ID0gJycKICAgIHRyeSB7ICRoZXggPSBbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJHNoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRQYXRoLlRvTG93ZXJJbnZhcmlhbnQoKSkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSB9IGZpbmFsbHkgeyAkc2hhLkRpc3Bvc2UoKSB9CiAgICByZXR1cm4gKCdJc29cJyArICRoZXguU3Vic3RyaW5nKDAsIDI0KSkKfQpmdW5jdGlvbiBSZWFkLUlzb1JlY29yZChbc3RyaW5nXSRQYXRoKSB7CiAgICBpZiAoLW5vdCAoVGVzdC1PcFN1YktleSAoR2V0LUlzb1JlY29yZEtleSAkUGF0aCkpKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFJlYWQtT3BKc29uIChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSAncmVjb3JkJykKfQpmdW5jdGlvbiBXcml0ZS1Jc29SZWNvcmQoW3N0cmluZ10kUGF0aCwgJFJlY29yZCkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgTmV3LU9wU3ViS2V5IChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKQogICAgICAgIFNldC1PcFZhbHVlIChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSAncmVjb3JkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRSZWNvcmQgLUNvbXByZXNzIC1EZXB0aCA0KQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CmZ1bmN0aW9uIFJlbW92ZS1Jc29SZWNvcmQoW3N0cmluZ10kUGF0aCkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7IFJlbW92ZS1PcFN1YktleSAoR2V0LUlzb1JlY29yZEtleSAkUGF0aCkgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgPT09PSBlbmQgb2YgdGhlIGltYWdlIGJsb2NrID09PT0KCiMgLS0tLSBoZWxwZXJzIG9mIHRoZSBzdGVwcyAtLS0tCmZ1bmN0aW9uIEdldC1UeE91dHB1dFZhbHVlKCRFLCBbc3RyaW5nXSRLaW5kKSB7CiAgICAkdmFsdWUgPSAnJwogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICRLaW5kIC1hbmQgW3N0cmluZ10kby5zdGF0ZSAtbmUgJ2dvbmUnKSB7ICR2YWx1ZSA9IFtzdHJpbmddJG8udmFsdWUgfQogICAgfQogICAgcmV0dXJuICR2YWx1ZQp9CmZ1bmN0aW9uIFNldC1UeE91dHB1dHNHb25lKCRFLCBbc3RyaW5nXSRLaW5kKSB7CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1UeFBhcmFtKCRFLCBbc3RyaW5nXSROYW1lKSB7CiAgICByZXR1cm4gW3N0cmluZ10oR2V0LVByb3AgJEUucGFyYW1zICROYW1lKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHdyaXRlOiB2bV9leHBvcnQgYW5kIGNoZWNrcG9pbnRfZXhwb3J0LiBTdGVwcyBqb2IgKHdyaXRlcyBpbnRvIGEgc3RhZ2luZyBmb2xkZXIpLCBwcm9tb3RlIChtb3ZlcyB0aGUgZmluaXNoZWQgZXhwb3J0IHRvIGl0cyBuYW1lKS4KIyBIeXBlci1WJ3MgRXhwb3J0U3lzdGVtRGVmaW5pdGlvbiBqb2Igd3JpdGVzIHRoZSBleHBvcnQ7IHRoaXMgZmlsZSBzdGFydHMgaXQgYW5kIHRoZSBydW5uZXIgd2F0Y2hlcyBpdC4gTm90aGluZyBjYW5jZWxzIGl0LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4U3RhZ2UoJEUpIHsKICAgIHJldHVybiAoSm9pbi1QYXRoIChHZXQtVHhQYXJhbSAkRSAncGF0aCcpICgnLmVhc3lybW0tcGFydGlhbC0nICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSkKfQpmdW5jdGlvbiBHZXQtVHhDaGVja3BvaW50U2V0dGluZyhbc3RyaW5nXSRJZCkgewogICAgJHdhbnQgPSAoJ01pY3Jvc29mdDonICsgJElkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRzLkluc3RhbmNlSUQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJHdhbnQpIHsgcmV0dXJuICRzIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXdyaXRlLWpvYigkRSwgJFN0ZXAsICRYKSB7CiAgICAkZm9sZGVyID0gR2V0LVR4UGFyYW0gJEUgJ3BhdGgnCiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmb2xkZXIpIC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoYXQgZm9sZGVyIGNhbm5vdCBiZSB1c2VkLicgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBleHBvcnQgZm9sZGVyIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4nIH0KICAgICRzdGFnZSA9IEdldC1UeFN0YWdlICRFCiAgICAjIEEgc3RlcCBzdGFydGVkIGFnYWluIHdyaXRlcyBpbnRvIGEgZm9sZGVyIG9mIGl0cyBvd246IHdoYXQgYW4gZWFybGllciB0cnkgbGVmdCBpcyBhIGxlZnRvdmVyLCBuZXZlciByZXVzZWQuCiAgICAkaW50byA9IEpvaW4tUGF0aCAkc3RhZ2UgKCdhJyArIFtzdHJpbmddJFN0ZXAuYXR0ZW1wdCkKICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdzdGFnaW5nRm9sZGVyJyAkc3RhZ2UgMCAkdHJ1ZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRpbnRvKQogICAgJHZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1UeFBhcmFtICRFICd2bUlkJykKICAgICRzeXMgPSBHZXQtVHhTeXN0ZW0gJHZtSWQgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRzeXMpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgdmlydHVhbCBtYWNoaW5lIHdhcyBub3QgZm91bmQuJyB9CiAgICAkcHJvcHMgPSBAeyBDb3B5U25hcHNob3RDb25maWd1cmF0aW9uID0gW2J5dGVdMTsgQ29weVZtUnVudGltZUluZm9ybWF0aW9uID0gJHRydWU7IENvcHlWbVN0b3JhZ2UgPSAkdHJ1ZTsgQ3JlYXRlVm1FeHBvcnRTdWJkaXJlY3RvcnkgPSAkdHJ1ZTsgQ2FwdHVyZUxpdmVTdGF0ZSA9IFtieXRlXTAgfQogICAgaWYgKFtzdHJpbmddJEUuYWN0aW9uIC1lcSAnY2hlY2twb2ludF9leHBvcnQnKSB7CiAgICAgICAgJGNrID0gR2V0LVR4Q2hlY2twb2ludFNldHRpbmcgKEdldC1UeFBhcmFtICRFICdjaGVja3BvaW50SWQnKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGNrKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGNoZWNrcG9pbnQgd2FzIG5vdCBmb3VuZC4nIH0KICAgICAgICAkcHJvcHMuQ29weVNuYXBzaG90Q29uZmlndXJhdGlvbiA9IFtieXRlXTIKICAgICAgICAkcHJvcHMuU25hcHNob3RWaXJ0dWFsU3lzdGVtID0gKCdNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YS5JbnN0YW5jZUlEPSInICsgW3N0cmluZ10kY2suSW5zdGFuY2VJRCArICciJykKICAgIH0gZWxzZSB7CiAgICAgICAgIyBBIHJ1bm5pbmcgb3IgcGF1c2VkIFZNIGlzIGV4cG9ydGVkIHdpdGggaXRzIHN0YXRlIGNhcHR1cmVkIHdoaWxlIGl0IGtlZXBzIHJ1bm5pbmcgKENhcHR1cmVMaXZlU3RhdGUgMTsgMCBmYWlscyBmb3IgYSBydW5uaW5nIFZNKS4KICAgICAgICAkdm0gPSBIeXBlci1WXEdldC1WTSAtSWQgKFtndWlkXSR2bUlkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtbmUgJHZtKSB7CiAgICAgICAgICAgICRzdGF0ZSA9IENvbnZlcnRUby1FbnVtVGV4dCAkdm0uU3RhdGUKICAgICAgICAgICAgaWYgKCRzdGF0ZSAtZXEgJ3J1bm5pbmcnIC1vciAkc3RhdGUgLWVxICdwYXVzZWQnKSB7ICRwcm9wcy5DYXB0dXJlTGl2ZVN0YXRlID0gW2J5dGVdMSB9CiAgICAgICAgfQogICAgfQogICAgJHNkID0gTmV3LUNpbUluc3RhbmNlIC1DbGllbnRPbmx5IC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtRXhwb3J0U2V0dGluZ0RhdGEgLVByb3BlcnR5ICRwcm9wcwogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgRXhwb3J0U3lzdGVtRGVmaW5pdGlvbiAtQXJndW1lbnRzIEB7IENvbXB1dGVyU3lzdGVtID0gJHN5czsgRXhwb3J0RGlyZWN0b3J5ID0gJGludG87IEV4cG9ydFNldHRpbmdEYXRhID0gKENvbnZlcnRUby1UeENpbVRleHQgJHNkKSB9IC1FcnJvckFjdGlvbiBTdG9wCiAgICBpZiAoW2ludF0kci5SZXR1cm5WYWx1ZSAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgKFtpbnRdJHIuUmV0dXJuVmFsdWUpIH0KICAgIHJldHVybiBAeyBqb2JJZCA9IChHZXQtVHhKb2JJZCAkcik7IGpvYktpbmQgPSAndm1tcycgfQp9CiMgVGhlIGZvbGRlciBIeXBlci1WIG1hZGUgaW5zaWRlIHRoZSBzdGFnaW5nIHRyeSB0aGF0IGhvbGRzIHRoZSBmaW5pc2hlZCBleHBvcnQuCmZ1bmN0aW9uIEdldC1UeEV4cG9ydGVkKCRFKSB7CiAgICAkam9iID0gQCgkRS5zdGVwcylbMF0KICAgICRpbnRvID0gSm9pbi1QYXRoIChHZXQtVHhTdGFnZSAkRSkgKCdhJyArIFtzdHJpbmddJGpvYi5hdHRlbXB0KQogICAgJHN1YnMgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRpbnRvIC1EaXJlY3RvcnkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJHN1YnMuQ291bnQgLWVxIDEpIHsgcmV0dXJuICRzdWJzWzBdIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIFRlc3QtU3RlcC13cml0ZS1wcm9tb3RlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRmaW5hbCA9IEdldC1UeE91dHB1dFZhbHVlICRFICdmb2xkZXInCiAgICBpZiAoJGZpbmFsIC1uZSAnJyAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCAtUGF0aFR5cGUgQ29udGFpbmVyKSAtYW5kICRudWxsIC1lcSAoR2V0LVR4RXhwb3J0ZWQgJEUpKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXdyaXRlLXByb21vdGUoJEUsICRTdGVwLCAkWCkgewogICAgJG1hZGUgPSBHZXQtVHhFeHBvcnRlZCAkRQogICAgaWYgKCRudWxsIC1lcSAkbWFkZSkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIGZpbmlzaGVkIGV4cG9ydCBpcyBub3QgaW4gdGhlIHN0YWdpbmcgZm9sZGVyLicgfQogICAgJGZpbmFsID0gSm9pbi1QYXRoIChHZXQtVHhQYXJhbSAkRSAncGF0aCcpIChbc3RyaW5nXSRtYWRlLk5hbWUpCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBIGZvbGRlciBvZiB0aGF0IG5hbWUgYXBwZWFyZWQgaW4gdGhlIGV4cG9ydCBmb2xkZXIsIHNvIG5vdGhpbmcgd2FzIG1vdmVkLiBUaGUgZmluaXNoZWQgZXhwb3J0IHN0YXlzIGluIHRoZSBzdGFnaW5nIGZvbGRlci4nIH0KICAgICMgSm91cm5hbGVkIGJlZm9yZSBpdCBpcyB3cml0dGVuIChpdCBpcyB0aGUgZmluYWwgbmFtZSBvZiB0aGUgZXhwb3J0KS4KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmb2xkZXInICRmaW5hbCAxICRmYWxzZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICBbU3lzdGVtLklPLkRpcmVjdG9yeV06Ok1vdmUoW3N0cmluZ10kbWFkZS5GdWxsTmFtZSwgJGZpbmFsKQogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgeyBpZiAoW3N0cmluZ10kby5raW5kIC1lcSAnc3RhZ2luZ0ZvbGRlcicpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAncHJvbW90ZWQnIH0gfQogICAgJHN0YWdlID0gR2V0LVR4U3RhZ2UgJEUKICAgICRqb2IgPSBAKCRFLnN0ZXBzKVswXQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoSm9pbi1QYXRoICRzdGFnZSAoJ2EnICsgW3N0cmluZ10kam9iLmF0dGVtcHQpKQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkc3RhZ2UKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CiMgUm9sbCBiYWNrOiB0aGUgc3RhZ2luZyBmb2xkZXIgYW5kIHdoYXQgYSB0cnkgd3JvdGUgaW50byBpdCwgdGhyb3VnaCBSZW1vdmUtRmlsZVNhZmVseSBvbmx5LiBUaGUgZXhwb3J0IHRoYXQgd2FzIG1vdmVkIHRvIGl0cyBuYW1lIHN0YXlzLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9zdGFnZWQoJEUsICRTdGVwLCAkSWRzKSB7CiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHN0YWdlIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRzdGFnZSAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRzdGFnZSAtUmVjdXJzZSAtRmlsZSAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJHIgPSBSZW1vdmUtRmlsZVNhZmVseSAoW3N0cmluZ10kZi5GdWxsTmFtZSkgJElkcwogICAgICAgIGlmICgtbm90ICRyLm9rIC1hbmQgW3N0cmluZ10kci5yZWFzb24gLW5lICdtaXNzaW5nJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ0EgZmlsZSBvZiB0aGUgc3RhZ2luZyBmb2xkZXIgd2FzIGtlcHQ6ICcgKyBbc3RyaW5nXSRyLnJlYXNvbiArICcuJykgfQogICAgfQogICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkc3RhZ2UgLVJlY3Vyc2UgLURpcmVjdG9yeSAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBTb3J0LU9iamVjdCB7ICRfLkZ1bGxOYW1lLkxlbmd0aCB9IC1EZXNjZW5kaW5nKSkgewogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgKFtzdHJpbmddJGQuRnVsbE5hbWUpCiAgICB9CiAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRzdGFnZQp9CmZ1bmN0aW9uIEdldC1TYWZlLXdyaXRlKCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICAkbmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRTdGVwKSB7ICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lIH0KICAgIGlmICgkbmFtZSAtZXEgJ3Byb21vdGUnKSB7CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnByb21vdGUnOyB0ZXh0ID0gJ1RoZSBleHBvcnQgaXMgY29tcGxldGUsIGluIHRoZSBzdGFnaW5nIGZvbGRlciwgYW5kIGlzIG1vdmVkIHRvIGl0cyBmaW5hbCBuYW1lIG5leHQuIFJlc3VtZSBmaW5pc2hlcyB0aGUgbW92ZTsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIHN0YWdlZCBleHBvcnQuJyB9CiAgICB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnd3JpdGUuc3RhZ2VkJzsgdGV4dCA9ICdUaGUgZXhwb3J0IG1heSBiZSBwYXJ0bHkgd3JpdHRlbiBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuIFJlc3VtZSB3cml0ZXMgaXQgYWdhaW47IFJvbGwgYmFjayBkZWxldGVzIHRoZSBwYXJ0aWFsIGV4cG9ydC4nIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBzdG9yYWdlX21vdmU6IHZtX21vdmVfc3RvcmFnZS4gT25lIHN0ZXAsIG1vdmU6IEh5cGVyLVYncyBzdG9yYWdlIG1pZ3JhdGlvbiB0byB0aGlzIGhvc3QsIHN0YXJ0ZWQgYW5kIHRoZW4gd2F0Y2hlZC4KIyBUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBjaGFuZ2VkIHVudGlsIEh5cGVyLVYgc2F5cyB0aGUgbW92ZSBpcyBkb25lLiBCb3RoIGZvbGRlcnMgYXJlIHJlY29yZGVkIGJlZm9yZSBhbnl0aGluZyBpcyB3cml0dGVuLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4TWlncmF0aW9uU2V0dGluZ3MoW2ludF0kVHlwZSkgewogICAgZm9yZWFjaCAoJGkgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1NaWdyYXRpb25TZXR0aW5nRGF0YSkpIHsKICAgICAgICBpZiAoW2ludF0kaS5NaWdyYXRpb25UeXBlIC1lcSAkVHlwZSkgeyByZXR1cm4gJGkgfQogICAgfQogICAgcmV0dXJuICRudWxsCn0KIyBXaGV0aGVyIHRoZSBWTSBhbHJlYWR5IGlzIHdoZXJlIHRoZSBtb3ZlIHdhcyB0byBwdXQgaXQ6IHRoZSBjb25maWd1cmF0aW9uIHJvb3QgYW5kIGV2ZXJ5IGRpc2sgdW5kZXIgdGhlIGRlc3RpbmF0aW9uLgpmdW5jdGlvbiBUZXN0LVR4TW92ZWQoW3N0cmluZ10kVm1JZCwgW3N0cmluZ10kRGVzdCkgewogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkVm1JZCAnTXN2bV9Db21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJHN5cykgeyByZXR1cm4gJGZhbHNlIH0KICAgICRzZXR0aW5ncyA9IEdldC1UeFNldHRpbmdzICRzeXMKICAgIGlmICgkbnVsbCAtZXEgJHNldHRpbmdzKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFtzdHJpbmddJHNldHRpbmdzLkNvbmZpZ3VyYXRpb25EYXRhUm9vdCkuVHJpbUVuZCgnXCcpLkVxdWFscygkRGVzdC5UcmltRW5kKCdcJyksIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MpKSB7CiAgICAgICAgaWYgKCRkLmtpbmQgLWVxICdkaXNrJyAtYW5kIC1ub3QgKFRlc3QtVHhJbnNpZGUgJGQucGF0aCAkRGVzdCkpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB9CiAgICByZXR1cm4gJHRydWUKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1zdG9yYWdlX21vdmUtbW92ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZGVzdCA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZGVzdCkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICAkdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKQogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkdm1JZCAnTXN2bV9Db21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJHN5cykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRzZXR0aW5ncyA9IEdldC1UeFNldHRpbmdzICRzeXMKICAgICRzb3VyY2UgPSBbc3RyaW5nXSRzZXR0aW5ncy5Db25maWd1cmF0aW9uRGF0YVJvb3QKICAgICMgQm90aCBmb2xkZXJzIGFyZSBsZWZ0b3ZlciBjYW5kaWRhdGVzICh0aGUgc291cmNlIGtlZXBzIHdoYXQgdGhlIG1vdmUgZGlkIG5vdCB0YWtlOyB0aGUgdGFyZ2V0IGhvbGRzIGEgaGFsZiBtb3ZlKS4gVGhlIGhvc3QncyB0d28KICAgICMgZGVmYXVsdCBmb2xkZXJzIGFyZSBuZXZlciBvZmZlcmVkLgogICAgJGRlZmF1bHRzID0gQCgpCiAgICAkaCA9IEh5cGVyLVZcR2V0LVZNSG9zdAogICAgZm9yZWFjaCAoJGYgaW4gQChbc3RyaW5nXSRoLlZpcnR1YWxNYWNoaW5lUGF0aCwgW3N0cmluZ10kaC5WaXJ0dWFsSGFyZERpc2tQYXRoKSkgeyBpZiAoJGYgLW5lICcnKSB7ICRkZWZhdWx0cyArPSAkZi5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpIH0gfQogICAgaWYgKCRzb3VyY2UgLW5lICcnIC1hbmQgJGRlZmF1bHRzIC1ub3Rjb250YWlucyAkc291cmNlLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkpIHsgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZvbGRlcicgJHNvdXJjZSAwICR0cnVlICRudWxsIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmb2xkZXInICRkZXN0IDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgJGRpc2tzID0gSm9pbi1QYXRoICRkZXN0ICdWaXJ0dWFsIEhhcmQgRGlza3MnCiAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRkaXNrcykKICAgICR1c2VkID0gQHt9CiAgICAkcmVzID0gQCgpCiAgICBmb3JlYWNoICgkYSBpbiBAKEdldC1UeERpc2tzICRzZXR0aW5ncykpIHsKICAgICAgICBpZiAoJGEua2luZCAtbmUgJ2Rpc2snKSB7IGNvbnRpbnVlIH0KICAgICAgICAkbGVhZiA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRhLnBhdGgpCiAgICAgICAgJHRyeSA9IDEKICAgICAgICB3aGlsZSAoJHVzZWQuQ29udGFpbnNLZXkoJGxlYWYuVG9Mb3dlckludmFyaWFudCgpKSkgewogICAgICAgICAgICAkdHJ5KysKICAgICAgICAgICAgJGxlYWYgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGEucGF0aCkgKyAnXycgKyBbc3RyaW5nXSR0cnkgKyBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGEucGF0aCkKICAgICAgICB9CiAgICAgICAgJHVzZWRbJGxlYWYuVG9Mb3dlckludmFyaWFudCgpXSA9ICR0cnVlCiAgICAgICAgJGEuc2V0dGluZy5Ib3N0UmVzb3VyY2UgPSBAKChKb2luLVBhdGggJGRpc2tzICRsZWFmKSkKICAgICAgICAkcmVzICs9IChDb252ZXJ0VG8tVHhDaW1UZXh0ICRhLnNldHRpbmcpCiAgICB9CiAgICAkc2V0dGluZ3MuQ29uZmlndXJhdGlvbkRhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5TbmFwc2hvdERhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5Td2FwRmlsZURhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5HdWVzdFN0YXRlRGF0YVJvb3QgPSAkZGVzdAogICAgJG1zID0gR2V0LVR4TWlncmF0aW9uU2V0dGluZ3MgMzI3NjkKICAgIGlmICgkbnVsbCAtZXEgJG1zKSB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiBIeXBlci1WIGNhbm5vdCBtb3ZlIGEgdmlydHVhbCBtYWNoaW5lJydzIHN0b3JhZ2UgdGhpcyB3YXkuJyB9CiAgICAkbWlnID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1NaWdyYXRpb25TZXJ2aWNlKVswXQogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkbWlnIC1NZXRob2ROYW1lIE1pZ3JhdGVWaXJ0dWFsU3lzdGVtVG9Ib3N0IC1Bcmd1bWVudHMgQHsgQ29tcHV0ZXJTeXN0ZW0gPSAkc3lzOyBNaWdyYXRpb25TZXR0aW5nRGF0YSA9IChDb252ZXJ0VG8tVHhDaW1UZXh0ICRtcyk7IE5ld1N5c3RlbVNldHRpbmdEYXRhID0gKENvbnZlcnRUby1UeENpbVRleHQgJHNldHRpbmdzKTsgTmV3UmVzb3VyY2VTZXR0aW5nRGF0YSA9ICRyZXMgfSAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtpbnRdJHIuUmV0dXJuVmFsdWUgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlIChbaW50XSRyLlJldHVyblZhbHVlKSB9CiAgICByZXR1cm4gQHsgam9iSWQgPSAoR2V0LVR4Sm9iSWQgJHIpOyBqb2JLaW5kID0gJ3ZtbXMnIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtc3RvcmFnZV9tb3ZlLW1vdmUoJEUsICRTdGVwLCAkWCkgewogICAgaWYgKFRlc3QtVHhNb3ZlZCAoQ29udmVydFRvLUd1aWRUZXh0IChHZXQtVHhQYXJhbSAkRSAndm1JZCcpKSAoR2V0LVR4UGFyYW0gJEUgJ3BhdGgnKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBHZXQtU2FmZS1zdG9yYWdlX21vdmUoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdzdG9yYWdlX21vdmUubW92ZSc7IHRleHQgPSAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgY2hhbmdlZCB1bnRpbCBIeXBlci1WIHJlcG9ydHMgdGhlIG1vdmUgZG9uZTogaXRzIGZpbGVzIGFyZSBpbiB0aGUgb2xkIGZvbGRlciBvciBpbiB0aGUgbmV3IG9uZS4gUmVzdW1lIGxvb2tzIGF0IHdoaWNoLCBhbmQgZmluaXNoZXMgdGhlIG1vdmUgaWYgaXQgaXMgbm90IHlldCBkb25lLicgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIGltcG9ydDogdm1faW1wb3J0LiBTdGVwcyBkZWZpbmUgKGEgcGxhbm5lZCBWTSBmcm9tIHRoZSBjb25maWd1cmF0aW9uKSwgY2hlY2tfZGlza3MsIGFkYXB0ZXJzLCByZWFsaXplLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4UGxhbm5lZE9mKCRFKSB7CiAgICAkaWQgPSBHZXQtVHhPdXRwdXRWYWx1ZSAkRSAncGxhbm5lZFZtJwogICAgaWYgKCRpZCAtZXEgJycpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGVyZSBpcyBubyBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBmb3IgdGhpcyBpbXBvcnQuJyB9CiAgICAkcGxhbm5lZCA9IEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkcGxhbm5lZCkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICByZXR1cm4gJHBsYW5uZWQKfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0LWRlZmluZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtVHhPdXRwdXRWYWx1ZSAkRSAncGxhbm5lZFZtJwogICAgaWYgKCRpZCAtbmUgJycgLWFuZCAkbnVsbCAtbmUgKEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJykpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LWRlZmluZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkdm1jeCA9IEdldC1UeFBhcmFtICRFICd2bWN4JwogICAgJHJvb3QgPSBHZXQtVHhQYXJhbSAkRSAncm9vdCcKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJHZtY3gpIC1uZSAnJyAtb3IgKEdldC1QYXRoUmVhc29uICRyb290KSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICR2bWN4IC1QYXRoVHlwZSBMZWFmKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjb25maWd1cmF0aW9uIGZpbGUgaXMgbm90IHRoZXJlIGFueSBtb3JlLicgfQogICAgJG5ld0lkID0gKChHZXQtVHhQYXJhbSAkRSAnbW9kZScpIC1lcSAnbmV3SWQnKQogICAgIyBBIGtlcHQgSUQgaXMgdGhlIGNvbmZpZ3VyYXRpb24gZmlsZSdzIG5hbWUsIHNvIHRoZSBwbGFubmVkIFZNIGlzIGpvdXJuYWxlZCBiZWZvcmUgaXQgZXhpc3RzLiBBIG5ldyBJRCBpcyBrbm93biBvbmx5IG9uY2UgaXQgZG9lcy4KICAgICRleHBlY3QgPSAnJwogICAgaWYgKC1ub3QgJG5ld0lkKSB7CiAgICAgICAgJGcgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCR2bWN4KSwgW3JlZl0kZykpIHsgJGV4cGVjdCA9ICRnLlRvU3RyaW5nKCkgfQogICAgfQogICAgaWYgKCRleHBlY3QgLW5lICcnKSB7CiAgICAgICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3BsYW5uZWRWbScgJGV4cGVjdCAwICR0cnVlICRudWxsCiAgICAgICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICB9CiAgICAkcGxhbm5lZCA9IEltcG9ydC1UeFBsYW5uZWQgJHZtY3ggKEpvaW4tUGF0aCAkcm9vdCAnU25hcHNob3RzJykgJG5ld0lkCiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddJHBsYW5uZWQuTmFtZSkKICAgIGlmICgkaWQgLW5lICRleHBlY3QpIHsKICAgICAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAncGxhbm5lZFZtJyAkaWQgMCAkdHJ1ZSAkbnVsbAogICAgICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgfQogICAgaWYgKC1ub3QgKFtzdHJpbmddJHBsYW5uZWQuRWxlbWVudE5hbWUpLkVxdWFscygoR2V0LVR4UGFyYW0gJEUgJ3ZtTmFtZScpLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgaWYgKFJlbW92ZS1UeFBsYW5uZWQgJGlkKSB7IFNldC1UeE91dHB1dHNHb25lICRFICdwbGFubmVkVm0nIH0KICAgICAgICBTdG9wLVR4Q2hhbmdlZAogICAgfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LWNoZWNrX2Rpc2tzKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwbGFubmVkID0gR2V0LVR4UGxhbm5lZE9mICRFCiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddJHBsYW5uZWQuTmFtZSkKICAgICRyb290ID0gR2V0LVR4UGFyYW0gJEUgJ3Jvb3QnCiAgICAkc2V0dGluZ3MgPSBHZXQtVHhTZXR0aW5ncyAkcGxhbm5lZAogICAgJGZ1ID0gR2V0LVZtRmlsZVVzZSBAKCRyb290KQogICAgJGJhZCA9IEdldC1UeEJhZERpc2sgKFJlc29sdmUtVHhEaXNrcyAkc2V0dGluZ3MgJHJvb3QgJGZ1ICRpZCAkZmFsc2UpCiAgICBpZiAoJG51bGwgLW5lICRiYWQpIHsKICAgICAgICAjIEEgY29uZmlndXJhdGlvbiB0aGF0IG5hbWVzIGEgZGlzayBvdXRzaWRlIHRoZSBmb2xkZXIgaXMgbmV2ZXIgdXNlZDogdGhlIHBsYW5uZWQgVk0gaXMgZGVzdHJveWVkLCBub3RoaW5nIGlzIHJlZ2lzdGVyZWQuCiAgICAgICAgaWYgKFJlbW92ZS1UeFBsYW5uZWQgJGlkKSB7IFNldC1UeE91dHB1dHNHb25lICRFICdwbGFubmVkVm0nIH0KICAgICAgICBTdG9wLVR4RGlza091dHNpZGUgJGJhZAogICAgfQogICAgJG51bGwgPSBSZXNvbHZlLVR4RGlza3MgJHNldHRpbmdzICRyb290ICRmdSAkaWQgJHRydWUKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydC1hZGFwdGVycygkRSwgJFN0ZXAsICRYKSB7CiAgICAkcGxhbm5lZCA9IEdldC1UeFBsYW5uZWRPZiAkRQogICAgJHNldHRpbmdzID0gR2V0LVR4U2V0dGluZ3MgJHBsYW5uZWQKICAgICRudWxsID0gU2V0LVR4QWRhcHRlcnMgJHNldHRpbmdzIChHZXQtVHhQYXJhbSAkRSAnc3dpdGNoSWQnKSAkdHJ1ZQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLWltcG9ydC1yZWFsaXplKCRFLCAkU3RlcCwgJFgpIHsKICAgICRpZCA9IEdldC1UeE91dHB1dFZhbHVlICRFICdwbGFubmVkVm0nCiAgICBpZiAoJGlkIC1uZSAnJyAtYW5kICRudWxsIC1uZSAoR2V0LVR4U3lzdGVtICRpZCAnTXN2bV9Db21wdXRlclN5c3RlbScpIC1hbmQgJG51bGwgLWVxIChHZXQtVHhTeXN0ZW0gJGlkICdNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbScpKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydC1yZWFsaXplKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwbGFubmVkID0gR2V0LVR4UGxhbm5lZE9mICRFCiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddJHBsYW5uZWQuTmFtZSkKICAgICRpdGVtcyA9IEAoVGVzdC1UeFBsYW5uZWQgJHBsYW5uZWQpCiAgICBpZiAoJGl0ZW1zLkNvdW50IC1ndCAwKSB7IFN0b3AtVHhJbmNvbXBhdGlibGUgKFtzdHJpbmddJGl0ZW1zWzBdLm1lc3NhZ2UpIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICd2bScgJGlkIDMgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgKEdldC1UeFNlcnZpY2UpIC1NZXRob2ROYW1lIFJlYWxpemVQbGFubmVkU3lzdGVtIC1Bcmd1bWVudHMgQHsgUGxhbm5lZFN5c3RlbSA9ICRwbGFubmVkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbaW50XSRyLlJldHVyblZhbHVlIC1lcSAwKSB7IHJldHVybiBAeyBkb25lID0gJHRydWUgfSB9CiAgICBpZiAoW2ludF0kci5SZXR1cm5WYWx1ZSAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgKFtpbnRdJHIuUmV0dXJuVmFsdWUpIH0KICAgIHJldHVybiBAeyBqb2JJZCA9IChHZXQtVHhKb2JJZCAkcik7IGpvYktpbmQgPSAndm1tcycgfQp9CiMgUm9sbCBiYWNrOiB0aGUgcGxhbm5lZCBWTSBpcyBkZXN0cm95ZWQgKG9ubHkgYSBwbGFubmVkIFZNLCBieSBpdHMgSUQpLiBBIHZpcnR1YWwgbWFjaGluZSB0aGF0IHdhcyByZWFsaXplZCBpcyBuZXZlciB0b3VjaGVkLgpmdW5jdGlvbiBVbmRvLWRlc3Ryb3lfcGxhbm5lZCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAncGxhbm5lZFZtJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAoW3N0cmluZ10kby52YWx1ZSkpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScgfSBlbHNlIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgY291bGQgbm90IHJlbW92ZSB0aGUgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtaW1wb3J0KCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICAkbmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRTdGVwKSB7ICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lIH0KICAgICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkICh1bnJlZ2lzdGVyZWQpIHZpcnR1YWwgbWFjaGluZSBtYXkgZXhpc3Q6IFJlc3VtZSBtYWtlcyBpdCBhZ2FpbiwgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJwogICAgaWYgKCRuYW1lIC1lcSAnY2hlY2tfZGlza3MnKSB7ICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBleGlzdHMsIGFuZCBpdHMgZGlza3MgYXJlIGJlaW5nIGNoZWNrZWQuIFJlc3VtZSBnb2VzIG9uOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgIGlmICgkbmFtZSAtZXEgJ2FkYXB0ZXJzJykgeyAkdGV4dCA9ICdOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIEEgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgZXhpc3RzIHdpdGggaXRzIGRpc2tzIGNoZWNrZWQsIGFuZCBpdHMgbmV0d29yayBhZGFwdGVycyBhcmUgYmVpbmcgc2V0LiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJyB9CiAgICBpZiAoJG5hbWUgLWVxICdyZWFsaXplJykgeyAkdGV4dCA9ICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIGJlaW5nIHJlZ2lzdGVyZWQuIFJlc3VtZSBjaGVja3Mgd2hldGhlciBpdCBpcyBhbmQgZmluaXNoZXM7IFJvbGwgYmFjayByZW1vdmVzIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpZiBpdCBpcyBub3QgcmVnaXN0ZXJlZCB5ZXQuJyB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaW1wb3J0LicgKyAkbmFtZTsgdGV4dCA9ICR0ZXh0IH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBpc29fZmV0Y2g6IGlzb19mZXRjaCAoV1AtSSkuIFN0ZXBzOiBkb3dubG9hZCAoYSBCSVRTIGpvYiB3cml0ZXMgdGhlIGltYWdlIGludG8gYSBwYXJ0aWFsIGZpbGUgaW4gYSBzdGFnaW5nIGZvbGRlciBvZiBpdHMgb3duKSwgY29tcGxldGUKIyAodGhlIGpvYiBpcyBmaW5pc2hlZCwgYnkgaXRzIElEKSwgaGFzaCAodGhlIFNIQS0yNTYgb2YgdGhlIHBhcnRpYWwgZmlsZSwgaW4gYSB3b3JrIHRhc2spLCBwcm9tb3RlICh0aGUgY2hlY2tlZCBmaWxlIGlzIHJlbmFtZWQgdG8gaXRzIG5hbWUpLgojIFRoZSBJRCBvZiB0aGUgQklUUyBqb2IgaXMgd3JpdHRlbiBkb3duLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcsIGFuZCBpdCBpcyB0aGUgb25seSB3YXkgdGhlIGpvYiBpcyBmb3VuZCBhZ2FpbjogbmV2ZXIgYnkKIyBuYW1lIG9yIGJ5IHBvc2l0aW9uLiBBIGpvYiB0aGF0IGNhbm5vdCBiZSBmb3VuZCBpcyBub3QgImZhaWxlZCIgYW5kIG5vdCAiZG9uZSI6IHRoZSBzdGVwIGlzIGludGVycnVwdGVkIGFuZCBhIHBlcnNvbiBkZWNpZGVzLiBUaGUgaW1hZ2UgaGFzCiMgaXRzIG5hbWUgb25seSBhZnRlciBpdHMgU0hBLTI1NiBtYXRjaGVkIHRoZSBvbmUgdGhlIHJlcXVlc3QgY2FycmllZDsgdGhlIHN0YXRlIG9mIGEgam9iIGFsb25lIG5ldmVyIG1ha2VzIGl0IHJlYWR5LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LUlzb0ZpbmFsKCRFKSB7IHJldHVybiAoR2V0LVR4UGFyYW0gJEUgJ3BhdGgnKSB9CmZ1bmN0aW9uIEdldC1Jc29QYXJ0T2YoJEUpIHsgcmV0dXJuIChHZXQtSXNvUGFydFBhdGggKEdldC1Jc29GaW5hbCAkRSkgKFtzdHJpbmddJEUub3BJZCkpIH0KZnVuY3Rpb24gQWRkLUlzb091dHB1dE9uY2UoJEUsIFtzdHJpbmddJEtpbmQsIFtzdHJpbmddJFZhbHVlLCBbaW50XSRTdGVwKSB7CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQgLWFuZCBbc3RyaW5nXSRvLnZhbHVlIC1lcSAkVmFsdWUgLWFuZCBbc3RyaW5nXSRvLnN0YXRlIC1uZSAnZ29uZScpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICRLaW5kICRWYWx1ZSAkU3RlcCAkdHJ1ZSAkbnVsbAp9CiMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZTsgdGhhdCBpcyAtMSBoZXJlLCBhbmQgbmV2ZXIgYW4gb3ZlcmZsb3cgb2YgYSBbbG9uZ10uCmZ1bmN0aW9uIENvbnZlcnRUby1Jc29CeXRlcygkVmFsdWUpIHsKICAgICR1ID0gW3VpbnQ2NF0wCiAgICB0cnkgeyAkdSA9IFt1aW50NjRdJFZhbHVlIH0gY2F0Y2ggeyByZXR1cm4gW2xvbmddLTEgfQogICAgaWYgKCR1IC1ndCBbdWludDY0XVtsb25nXTo6TWF4VmFsdWUpIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIHJldHVybiBbbG9uZ10kdQp9CiMgVGFrZXMgYXdheSB3aGF0IGFuIGltYWdlIGRvd25sb2FkIG1hZGUsIGJ5IHRoZSBJRCB3cml0dGVuIGRvd24gZm9yIGl0OiB0aGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFuZCBpdHMgZm9sZGVyICh0aGUgcm9sbGJhY2sgb2YgdGhlIGRvd25sb2FkIHN0ZXAsIHdpdGgKIyB0aGUgSURzIHRoZSBqb3VybmFsIGtlcHQpLiBBIGZhaWx1cmUgb2YgaXQgaXMgbm90IGhpZGRlbiBieSBhIHJlZnVzYWwgdGhhdCBmb2xsb3dzOiB0aGUgcmVmdXNhbCBpcyB0aGUgYW5zd2VyLCBSb2xsIGJhY2sgZmluaXNoZXMgdGhlIHJlc3QuCmZ1bmN0aW9uIFJlbW92ZS1Jc29QYXJ0aWFsKCRFKSB7CiAgICAkaWRzID0gJG51bGwKICAgICRyYXcgPSBHZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kRS5vcElkKSAnaWRzJwogICAgaWYgKCRudWxsIC1uZSAkcmF3IC1hbmQgW3N0cmluZ10kcmF3IC1uZSAnJykgeyAkaWRzID0gQChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW3N0cmluZ10kcmF3KSkgfQogICAgdHJ5IHsgVW5kby1kZWxldGVfaXNvX3BhcnQgJEUgJG51bGwgJGlkcyB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBUaGUgc2l6ZSBjYXAgb2YgdGhlIGRvd25sb2FkIHN0ZXAsIHJlYWQgYnkgdGhlIHJ1bm5lciB3aGlsZSB0aGUgam9iIGdvZXMgKG9wdC1pbjogb25seSBhIHN0ZXAgd2l0aCBhIEdldC1DYXAtPGtpbmQ+LTxzdGVwPiBmdW5jdGlvbiBoYXMgb25lKS4gQWJvdmUgaXQgdGhlCiMgam9iIGlzIGNhbmNlbGxlZCBhbmQgdGhlIHBhcnRpYWwgZmlsZSByZW1vdmVkIGF0IG9uY2UsIG5vdCBhdCB0aGUgZW5kOyBhIGpvYiB0aGF0IHNlbmRzIGJ5dGVzIGFuZCBuZXZlciBzYXlzIGhvdyBtYW55IHRoZXJlIHdpbGwgYmUgaXMgc3RvcHBlZCB0aGUgc2FtZSB3YXkuCmZ1bmN0aW9uIEdldC1DYXAtaXNvX2ZldGNoLWRvd25sb2FkKCRFLCAkU3RlcCwgJFgpIHsKICAgICRsaW0gPSBHZXQtSXNvTGltaXRzCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgbWF4ID0gW2xvbmddJGxpbS5tYXhCeXRlcwogICAgICAgIGNvZGUgPSAnaXNvX3Rvb19sYXJnZScKICAgICAgICB0ZXh0ID0gJ1RoZSBkb3dubG9hZCBpcyBsYXJnZXIgdGhhbiB0aGUgc2l6ZSBhbGxvd2VkLCBzbyBpdCB3YXMgc3RvcHBlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgICAgIHVua25vd25Db2RlID0gJ2lzb19zaXplX3Vua25vd24nCiAgICAgICAgdW5rbm93blRleHQgPSAnVGhlIHNlcnZlciBkaWQgbm90IHNheSBob3cgbGFyZ2UgdGhlIGZpbGUgaXMsIHNvIHRoZSBkb3dubG9hZCB3YXMgc3RvcHBlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQp9CiMgVGVsbHMgYSBCSVRTIGpvYiAoYnkgaXRzIElEKSB0byByZWZ1c2UgZXZlcnkgcmVkaXJlY3Q6IElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zOjpTZXRTZWN1cml0eUZsYWdzIHdpdGggQkdfSFRUUF9SRURJUkVDVF9QT0xJQ1lfRElTQUxMT1cgKDB4MjAwIG9mCiMgdGhlIHJlZGlyZWN0IG1hc2sgMHg3MDApLCB0aGVuIHJlYWRzIHRoZSBmbGFncyBiYWNrLiAkdHJ1ZSBvbmx5IHdoZW4gdGhlIHJlYWQtYmFjayBzYXlzIGl0IGlzIHNldC4gQklUUyBoYXMgbm8gY21kbGV0IGZvciB0aGlzOyB0aGUgaW50ZXJmYWNlIGlzIG5vdAojIElEaXNwYXRjaCwgc28gaXQgaXMgZGVjbGFyZWQgYmVsb3cgKHRoZSBvcmRlciBvZiB0aGUgbWV0aG9kcyBpcyB0aGUgb3JkZXIgb2YgdGhlIGludGVyZmFjZSdzIHRhYmxlLCBhbmQgdGhlIG9uZXMgYmVmb3JlIFNldFNlY3VyaXR5RmxhZ3MgYXJlIHBsYWNlaG9sZGVycykuCiMgQSBmYWlsdXJlIG9mIGFueSBjYWxsIGlzIGFuIGV4Y2VwdGlvbiwgd2hpY2ggdGhlIGRvd25sb2FkIHN0ZXAgdHJlYXRzIGFzICJub3Qgc2V0Ii4gTk9UIHByb3ZlbiBvbiBhIHJlYWwgaG9zdCB5ZXQgKHRoZSBzdGFuZC1pbnMgcmVwbGFjZSB0aGlzIGZ1bmN0aW9uKS4KZnVuY3Rpb24gU2V0LUlzb0JpdHNOb1JlZGlyZWN0KFtzdHJpbmddJEpvYklkKSB7CiAgICBpZiAoLW5vdCAoJ0Vhc3lSbW0uQml0c0h0dHAnIC1hcyBbdHlwZV0pKSB7CiAgICAgICAgQWRkLVR5cGUgLVR5cGVEZWZpbml0aW9uIEAnCnVzaW5nIFN5c3RlbTsKdXNpbmcgU3lzdGVtLlJ1bnRpbWUuSW50ZXJvcFNlcnZpY2VzOwpuYW1lc3BhY2UgRWFzeVJtbSB7CiAgICBbQ29tSW1wb3J0LCBHdWlkKCI1Q0UzNEMwRC0wREM5LTRDMUYtODk3Qy1EQUExQjc4Q0VFN0MiKSwgSW50ZXJmYWNlVHlwZShDb21JbnRlcmZhY2VUeXBlLkludGVyZmFjZUlzSVVua25vd24pXQogICAgaW50ZXJmYWNlIElCYWNrZ3JvdW5kQ29weU1hbmFnZXIgewogICAgICAgIHZvaWQgQ3JlYXRlSm9iKFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5MUFdTdHIpXSBzdHJpbmcgZGlzcGxheU5hbWUsIGludCB0eXBlLCBvdXQgR3VpZCBqb2JJZCwgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLklVbmtub3duKV0gb3V0IG9iamVjdCBqb2IpOwogICAgICAgIHZvaWQgR2V0Sm9iKHJlZiBHdWlkIGpvYklkLCBbTWFyc2hhbEFzKFVubWFuYWdlZFR5cGUuSVVua25vd24pXSBvdXQgb2JqZWN0IGpvYik7CiAgICAgICAgdm9pZCBFbnVtSm9icyhpbnQgZmxhZ3MsIFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5JVW5rbm93bildIG91dCBvYmplY3Qgam9icyk7CiAgICAgICAgdm9pZCBHZXRFcnJvckRlc2NyaXB0aW9uKGludCBocmVzdWx0LCBpbnQgbGFuZ3VhZ2VJZCwgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLkxQV1N0cildIG91dCBzdHJpbmcgdGV4dCk7CiAgICB9CiAgICBbQ29tSW1wb3J0LCBHdWlkKCJGMUJEMTA3OS05RjAxLTRCREMtODAzNi1GMDlCNzAwOTUwNjYiKSwgSW50ZXJmYWNlVHlwZShDb21JbnRlcmZhY2VUeXBlLkludGVyZmFjZUlzSVVua25vd24pXQogICAgaW50ZXJmYWNlIElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zIHsKICAgICAgICB2b2lkIFNldENsaWVudENlcnRpZmljYXRlQnlJRCgpOwogICAgICAgIHZvaWQgU2V0Q2xpZW50Q2VydGlmaWNhdGVCeU5hbWUoKTsKICAgICAgICB2b2lkIFJlbW92ZUNsaWVudENlcnRpZmljYXRlKCk7CiAgICAgICAgdm9pZCBHZXRDbGllbnRDZXJ0aWZpY2F0ZSgpOwogICAgICAgIHZvaWQgU2V0Q3VzdG9tSGVhZGVycygpOwogICAgICAgIHZvaWQgR2V0Q3VzdG9tSGVhZGVycygpOwogICAgICAgIHZvaWQgU2V0U2VjdXJpdHlGbGFncyh1aW50IGZsYWdzKTsKICAgICAgICB2b2lkIEdldFNlY3VyaXR5RmxhZ3Mob3V0IHVpbnQgZmxhZ3MpOwogICAgfQogICAgcHVibGljIHN0YXRpYyBjbGFzcyBCaXRzSHR0cCB7CiAgICAgICAgcHVibGljIHN0YXRpYyB1aW50IERpc2FsbG93UmVkaXJlY3RzKHN0cmluZyBqb2JJZCkgewogICAgICAgICAgICBUeXBlIHQgPSBUeXBlLkdldFR5cGVGcm9tQ0xTSUQobmV3IEd1aWQoIjQ5OTFEMzRCLTgwQTEtNDI5MS04M0I2LTMzMjgzNjZCOTA5NyIpKTsKICAgICAgICAgICAgSUJhY2tncm91bmRDb3B5TWFuYWdlciBtZ3IgPSAoSUJhY2tncm91bmRDb3B5TWFuYWdlcilBY3RpdmF0b3IuQ3JlYXRlSW5zdGFuY2UodCk7CiAgICAgICAgICAgIEd1aWQgaWQgPSBuZXcgR3VpZChqb2JJZCk7CiAgICAgICAgICAgIG9iamVjdCBqb2I7CiAgICAgICAgICAgIG1nci5HZXRKb2IocmVmIGlkLCBvdXQgam9iKTsKICAgICAgICAgICAgSUJhY2tncm91bmRDb3B5Sm9iSHR0cE9wdGlvbnMgaHR0cCA9IChJQmFja2dyb3VuZENvcHlKb2JIdHRwT3B0aW9ucylqb2I7CiAgICAgICAgICAgIHVpbnQgZmxhZ3M7CiAgICAgICAgICAgIGh0dHAuR2V0U2VjdXJpdHlGbGFncyhvdXQgZmxhZ3MpOwogICAgICAgICAgICBmbGFncyA9IChmbGFncyAmIH4weDA3MDB1KSB8IDB4MDIwMHU7CiAgICAgICAgICAgIGh0dHAuU2V0U2VjdXJpdHlGbGFncyhmbGFncyk7CiAgICAgICAgICAgIHVpbnQgbm93OwogICAgICAgICAgICBodHRwLkdldFNlY3VyaXR5RmxhZ3Mob3V0IG5vdyk7CiAgICAgICAgICAgIHJldHVybiBub3c7CiAgICAgICAgfQogICAgfQp9CidACiAgICB9CiAgICAkZmxhZ3MgPSBbdWludDMyXVtFYXN5Um1tLkJpdHNIdHRwXTo6RGlzYWxsb3dSZWRpcmVjdHMoJEpvYklkKQogICAgcmV0dXJuICgoJGZsYWdzIC1iYW5kIDB4MDcwMCkgLWVxIDB4MDIwMCkKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtZG93bmxvYWQoJEUsICRTdGVwLCAkWCkgewogICAgJGZpbmFsID0gR2V0LUlzb0ZpbmFsICRFCiAgICAkd2h5ID0gR2V0LUlzb1RhcmdldFJlYXNvbiAoR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsVXJsJykKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3VybF9yZWZ1c2VkJyAkd2h5IH0KICAgICR3aHkgPSBHZXQtSXNvTmFtZVJlYXNvbiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZpbmFsKSkKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAkd2h5IH0KICAgICRmb2xkZXIgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmaW5hbCkKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZvbGRlcikgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGZvbGRlciBmb3IgdGhlIGltYWdlIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4nIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZmlsZSBvZiB0aGF0IG5hbWUgaXMgdGhlcmUgYWxyZWFkeSwgc28gbm90aGluZyB3YXMgZG93bmxvYWRlZC4nIH0KICAgICRzdGFnZSA9IEdldC1Jc29TdGFnZSAkZmluYWwgKFtzdHJpbmddJEUub3BJZCkKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQpIHsgU3RvcC1XaXRoICdzdGFnaW5nX3BhdGgnICdBIHBhcnRpYWwgZmlsZSBvZiB0aGlzIGRvd25sb2FkIGlzIHN0aWxsIHRoZXJlLiBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgICMgQSBqb2Igb2YgYW4gZWFybGllciB0cnkgdGhhdCBlbmRlZCBpbiBhbiBlcnJvciBpcyByZW1vdmVkLCBieSB0aGUgSUQgd3JpdHRlbiBkb3duIGZvciBpdCwgYmVmb3JlIGFub3RoZXIgaXMgbWFkZS4gT25lIHRoYXQgc3RpbGwgZ29lcyBpcyBuZXZlcgogICAgIyByZXBsYWNlZDogYSByZXN1bWUgd2F0Y2hlcyBpdCAoUmVzZXQtU3RlcEZvclJlc3VtZSksIGFuZCByZWFjaGluZyB0aGlzIHBvaW50IHdpdGggaXQgdGhlcmUgaXMgYSByZWZ1c2FsLgogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdiaXRzSm9iJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb2xkID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRvLnZhbHVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJG9sZCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJzsgY29udGludWUgfQogICAgICAgIGlmIChbc3RyaW5nXSRvbGQuSm9iU3RhdGUgLWVxICdFcnJvcicgLW9yIFtzdHJpbmddJG9sZC5Kb2JTdGF0ZSAtZXEgJ0NhbmNlbGxlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkb2xkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgICAgIFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnCiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIFN0b3AtSXNvSm9iVW5rbm93biAnQSBkb3dubG9hZCBqb2Igb2YgdGhpcyBvcGVyYXRpb24gaXMgc3RpbGwgdGhlcmUgYW5kIGlzIG5vdCBmaW5pc2hlZC4gSXQgaXMgd2F0Y2hlZCwgbm90IHJlcGxhY2VkLicKICAgIH0KICAgICMgV3JpdHRlbiBkb3duLCBhbmQgc2F2ZWQsIGJlZm9yZSBhbnl0aGluZyBpcyBtYWRlLgogICAgQWRkLUlzb091dHB1dE9uY2UgJEUgJ3N0YWdpbmdGb2xkZXInICRzdGFnZSAwCiAgICBBZGQtSXNvT3V0cHV0T25jZSAkRSAnc3RhZ2VkRmlsZScgJHBhcnQgMAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRzdGFnZSkKICAgICMgQW4gZXJyb3Igb2YgdGhlIGNtZGxldCBpcyBuZXZlciBjb3BpZWQ6IGl0cyB0ZXh0IG1heSBob2xkIHRoZSBhZGRyZXNzICh3aGljaCBpcyBzaG93biBub3doZXJlKSwgc28gb25seSB0aGUga2luZCBvZiB0aGUgZXJyb3IgaXMgc2FpZC4KICAgICRqb2IgPSAkbnVsbAogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsKICAgICAgICAkam9iID0gU3RhcnQtQml0c1RyYW5zZmVyIC1Tb3VyY2UgKEdldC1UeFBhcmFtICRFICdmaW5hbFVybCcpIC1EZXN0aW5hdGlvbiAkcGFydCAtQXN5bmNocm9ub3VzIC1UcmFuc2ZlclR5cGUgRG93bmxvYWQgLVByaW9yaXR5IEZvcmVncm91bmQgLVJldHJ5SW50ZXJ2YWwgNjAgLVJldHJ5VGltZW91dCAzNjAwIC1Qcm94eVVzYWdlIFN5c3RlbURlZmF1bHQgLURpc3BsYXlOYW1lICgnRWFzeVJNTSBpbWFnZSAnICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgkbnVsbCAtZXEgJGpvYikgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHN0YXJ0ZWQgKCcgKyAka2luZCArICcpLicpIH0KICAgICRpZCA9IChbZ3VpZF0kam9iLkpvYklkKS5Ub1N0cmluZygpCiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnYml0c0pvYicgJGlkIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgIyBCSVRTIG1ha2VzIGl0cyBvd24gcmVxdWVzdCBhbmQgZm9sbG93cyBpdHMgb3duIHJlZGlyZWN0cywgb3V0c2lkZSB0aGUgY2hlY2tzIG9mIHRoaXMgc2NyaXB0LiBUaGUgYWRkcmVzcyBpdCB3YXMgZ2l2ZW4gd2FzIHJlYWQgYW5kIHBhc3NlZCB0aG9zZSBjaGVja3M7CiAgICAjIG5vdyB0aGUgam9iIGlzIHRvbGQgdG8gcmVmdXNlIGV2ZXJ5IHJlZGlyZWN0LCBzbyBpdCBjYW5ub3QgYmUgc2VudCBhbnl3aGVyZSBlbHNlLiBUaGUgam9iIGlzIGhlbGQgKHN1c3BlbmRlZCkgd2hpbGUgdGhhdCBpcyBzZXQgYW5kIHJlYWQgYmFjaywgYW5kIGdvZXMKICAgICMgb24gb25seSB3aGVuIGl0IGlzLiBBIGpvYiB0aGF0IGNhbm5vdCBiZSBzZXQgaXMgcmVtb3ZlZCBhbmQgbm90aGluZyBpcyBkb3dubG9hZGVkOiB0aGUgZG93bmxvYWQgbmV2ZXIgcnVucyB3aXRoIHJlZGlyZWN0cyBhbGxvd2VkLgogICAgJHNldCA9ICRmYWxzZQogICAgJHdoeSA9ICd0aGUgZmxhZyB3YXMgbm90IHNldCcKICAgIHRyeSB7CiAgICAgICAgJGhlbGQgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaGVsZCkgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfQogICAgICAgICRudWxsID0gU3VzcGVuZC1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGhlbGQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAkc2V0ID0gKFNldC1Jc29CaXRzTm9SZWRpcmVjdCAkaWQpIC1lcSAkdHJ1ZQogICAgICAgIGlmICgkc2V0KSB7CiAgICAgICAgICAgICRhZ2FpbiA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkYWdhaW4pIHsgdGhyb3cgJ1RoZSBkb3dubG9hZCBqb2Igd2FzIG5vdCBmb3VuZC4nIH0KICAgICAgICAgICAgJG51bGwgPSBSZXN1bWUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRhZ2FpbiAtQXN5bmNocm9ub3VzIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgfQogICAgfSBjYXRjaCB7ICRzZXQgPSAkZmFsc2U7ICR3aHkgPSAkXy5FeGNlcHRpb24uR2V0VHlwZSgpLk5hbWUgfQogICAgaWYgKC1ub3QgJHNldCkgewogICAgICAgICRnb25lID0gJGZhbHNlCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGJhZCA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkYmFkKSB7IFJlbW92ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGJhZCAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ2JpdHNKb2InIC1hbmQgW3N0cmluZ10kby52YWx1ZSAtZXEgJGlkKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnIH0gfQogICAgICAgICAgICAkZ29uZSA9ICR0cnVlCiAgICAgICAgfSBjYXRjaCB7ICRnb25lID0gJGZhbHNlIH0KICAgICAgICBpZiAoJGdvbmUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGNvdWxkIG5vdCBiZSB0b2xkIHRvIHJlZnVzZSByZWRpcmVjdHMsIHNvIGl0IHdhcyByZW1vdmVkIGFuZCBub3RoaW5nIHdhcyBkb3dubG9hZGVkICgnICsgJHdoeSArICcpLicpIH0KICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHRvbGQgdG8gcmVmdXNlIHJlZGlyZWN0cyBhbmQgY291bGQgbm90IGJlIHJlbW92ZWQgKCcgKyAkd2h5ICsgJykuIEl0IGlzIGhlbGQ7IFJvbGwgYmFjayByZW1vdmVzIGl0LicpCiAgICB9CiAgICAjIFRoZSBydW5uZXIgd3JpdGVzIHRoaXMgSUQgaW50byB0aGUgc3RlcCwgZmx1c2hlZCwgYmVmb3JlIGl0IGNhbGxzIHRoZSBzdGVwIHJ1bm5pbmcuCiAgICByZXR1cm4gQHsgam9iSWQgPSAkaWQ7IGpvYktpbmQgPSAnYml0cycgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWlzb19mZXRjaC1jb21wbGV0ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbGltID0gR2V0LUlzb0xpbWl0cwogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICAkaWQgPSBbc3RyaW5nXShHZXQtUHJvcCAoQCgkRS5zdGVwcylbMF0pICdqb2JJZCcpCiAgICBpZiAoJGlkIC1lcSAnJykgeyBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBJRCBvZiB0aGUgZG93bmxvYWQgam9iIHdhcyBub3Qgd3JpdHRlbiBkb3duLCBzbyB0aGUgam9iIGNhbm5vdCBiZSBmb3VuZC4gTm90aGluZyBpcyBhc3N1bWVkOiBSb2xsIGJhY2ssIG9yIHN0YXJ0IHRoZSBkb3dubG9hZCBhZ2Fpbi4nIH0KICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICBpZiAoJG51bGwgLWVxICRqb2IpIHsKICAgICAgICAjIFRoZSBqb2IgbWF5IGhhdmUgYmVlbiBmaW5pc2hlZCBieSBhbiBlYXJsaWVyIHRyeSBvZiB0aGlzIHN0ZXAgYmVmb3JlIHRoZSByZWNvcmQgb2YgaXQgd2FzIHNhdmVkOiB0aGUgZmlsZSBpcyB0aGVuIHRoZXJlLCBhbmQgdGhlIG5leHQgc3RlcCBzdGlsbCBjaGVja3MgaXQuCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpIHsgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9IH0KICAgICAgICBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBkb3dubG9hZCBqb2IgY2Fubm90IGJlIGZvdW5kLCBhbmQgdGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUuIE5vdGhpbmcgaXMgYXNzdW1lZDogUm9sbCBiYWNrLCBvciBzdGFydCB0aGUgZG93bmxvYWQgYWdhaW4uJwogICAgfQogICAgaWYgKFtzdHJpbmddJGpvYi5Kb2JTdGF0ZSAtbmUgJ1RyYW5zZmVycmVkJykgeyBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBkb3dubG9hZCBqb2IgaGFzIG5vdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZSwgd2hpY2ggZG9lcyBub3QgZml0IGEgW2xvbmddOiBpdCBpcyAtMSBoZXJlIChuZXZlciBhbiBleGNlcHRpb24pLCBhbmQgYSBzaXplIHRoYXQgd2FzIG5ldmVyIHNhaWQgaXMKICAgICMgbm90IGEgc2l6ZSB0aGF0IGNhbiBiZSBjaGVja2VkIGFnYWluc3QgdGhlIGNhcCwgc28gdGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSBhcmUgcmVtb3ZlZC4KICAgICR0b3RhbCA9IENvbnZlcnRUby1Jc29CeXRlcyAkam9iLkJ5dGVzVG90YWwKICAgICRnb3QgPSBDb252ZXJ0VG8tSXNvQnl0ZXMgJGpvYi5CeXRlc1RyYW5zZmVycmVkCiAgICBpZiAoJHRvdGFsIC1sdCAwIC1vciAkZ290IC1sdCAwKSB7CiAgICAgICAgUmVtb3ZlLUlzb1BhcnRpYWwgJEUKICAgICAgICBTdG9wLVdpdGggJ2lzb19zaXplX3Vua25vd24nICdUaGUgc2l6ZSBvZiB0aGUgZG93bmxvYWQgd2FzIG5ldmVyIHNhaWQsIHNvIGl0IGNhbm5vdCBiZSBjaGVja2VkIGFnYWluc3QgdGhlIHNpemUgYWxsb3dlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQogICAgaWYgKCR0b3RhbCAtZ3QgJGxpbS5tYXhCeXRlcyAtb3IgJGdvdCAtZ3QgJGxpbS5tYXhCeXRlcykgewogICAgICAgIFJlbW92ZS1Jc29QYXJ0aWFsICRFCiAgICAgICAgU3RvcC1XaXRoICdpc29fdG9vX2xhcmdlJyAnVGhlIGRvd25sb2FkIGlzIGxhcmdlciB0aGFuIHRoZSBzaXplIGFsbG93ZWQsIHNvIGl0IHdhcyBub3QgZmluaXNoZWQuIFRoZSBqb2IgYW5kIHRoZSBwYXJ0aWFsIGZpbGUgd2VyZSByZW1vdmVkLicKICAgIH0KICAgICMgVGhlIHRleHQgb2YgYW4gZXJyb3Igb2YgdGhpcyBjbWRsZXQgaXMgbm90IGNvcGllZCBlaXRoZXIgKHRoZSBqb2Iga25vd3MgdGhlIGFkZHJlc3MpLgogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsgQ29tcGxldGUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgka2luZCAtbmUgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGNvdWxkIG5vdCBiZSBmaW5pc2hlZCAoJyArICRraW5kICsgJykuJykgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgZG93bmxvYWQgam9iIGZpbmlzaGVkLCBidXQgdGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUuJyB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtaGFzaCgkRSwgJFN0ZXAsICRYKSB7CiAgICByZXR1cm4gQHsgd29yayA9IEB7IG5hbWUgPSAnaGFzaCcgfSB9Cn0KIyBSdW5zIGluIGEgd29yayB0YXNrOiB0aGUgU0hBLTI1NiBvZiB0aGUgd2hvbGUgcGFydGlhbCBmaWxlLCBjb21wYXJlZCB3aXRoIHRoZSBvbmUgdGhlIHJlcXVlc3QgY2FycmllZC4gQSBmaWxlIHRoYXQgaXMgbm90IHRoZSBvbmUgYXNrZWQgZm9yIGlzIG9mIG5vIHVzZQojIHRvIGFueW9uZSBhbmQgaXMgZGVsZXRlZCBhdCBvbmNlLCB0aHJvdWdoIHRoZSBtb2R1bGUncyBvbmUgZGVsZXRpbmcgaGVscGVyOyB0aGUgc3RlcCB0aGVuIGVuZHMgdGhlIG9wZXJhdGlvbiAob25GYWlsIGVuZCkuCmZ1bmN0aW9uIFdvcmstaXNvX2ZldGNoLWhhc2goJEUsICRTdGVwLCAkWCkgewogICAgJGxpbSA9IEdldC1Jc29MaW1pdHMKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUgdG8gYmUgY2hlY2tlZC4nIH0KICAgICRpdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRwYXJ0IC1Gb3JjZQogICAgaWYgKFtsb25nXSRpdGVtLkxlbmd0aCAtbGUgMCkgeyBTdG9wLUlzb0hhc2hNaXNtYXRjaCAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBlbXB0eS4nIH0KICAgIGlmIChbbG9uZ10kaXRlbS5MZW5ndGggLWd0ICRsaW0ubWF4Qnl0ZXMpIHsgU3RvcC1XaXRoICdpc29fdG9vX2xhcmdlJyAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBsYXJnZXIgdGhhbiB0aGUgc2l6ZSBhbGxvd2VkLicgfQogICAgJHdhbnQgPSAoR2V0LVR4UGFyYW0gJEUgJ3NoYTI1NicpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGdvdCA9IChHZXQtRmlsZUhhc2ggLUxpdGVyYWxQYXRoICRwYXJ0IC1BbGdvcml0aG0gU0hBMjU2IC1FcnJvckFjdGlvbiBTdG9wKS5IYXNoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRnb3QgLW5lICR3YW50KSB7CiAgICAgICAgJGdvbmUgPSBSZW1vdmUtRmlsZVNhZmVseSAkcGFydCAkbnVsbAogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgKEdldC1Jc29TdGFnZSAoR2V0LUlzb0ZpbmFsICRFKSAoW3N0cmluZ10kRS5vcElkKSkKICAgICAgICBpZiAoJGdvbmUub2spIHsgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZGVkIGZpbGUgaXMgbm90IHRoZSBvbmUgdGhhdCB3YXMgYXNrZWQgZm9yOiBpdHMgU0hBLTI1NiBpcyBkaWZmZXJlbnQuIFRoZSBmaWxlIHdhcyBkZWxldGVkLicgfQogICAgICAgIFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgZG93bmxvYWRlZCBmaWxlIGlzIG5vdCB0aGUgb25lIHRoYXQgd2FzIGFza2VkIGZvcjogaXRzIFNIQS0yNTYgaXMgZGlmZmVyZW50LiBUaGUgZmlsZSBpcyBrZXB0IGluIGl0cyBwYXJ0aWFsIGZvbGRlcjsgaXQgaXMgbmV2ZXIgdXNlZC4nCiAgICB9CiAgICByZXR1cm4gQHsgc2hhMjU2ID0gJGdvdDsgc2l6ZUJ5dGVzID0gW2xvbmddJGl0ZW0uTGVuZ3RoOyBsYXN0V3JpdGVUaWNrcyA9IFtsb25nXSRpdGVtLkxhc3RXcml0ZVRpbWVVdGMuVGlja3MgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pc29fZmV0Y2gtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgIGlmICgoR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZpbGUnKSAtZXEgJGZpbmFsIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsIC1QYXRoVHlwZSBMZWFmKSAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggKEdldC1Jc29QYXJ0T2YgJEUpKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgJHdhbnQgPSAoR2V0LVR4UGFyYW0gJEUgJ3NoYTI1NicpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgIyBOZXZlciByZWFkeSBmcm9tIHRoZSBqb2IncyBzdGF0ZTogb25seSBhIGhhc2ggdGhhdCB3YXMgY29tcHV0ZWQsIGFuZCB0aGF0IG1hdGNoZWQsIGFuZCBhIGZpbGUgdGhhdCBpcyB0aGUgb25lIGl0IHdhcyBjb21wdXRlZCBvbi4KICAgICRjaGVja2VkID0gR2V0LVByb3AgKEAoJEUuc3RlcHMpWzJdKSAnd29ya1Jlc3VsdCcKICAgIGlmICgkbnVsbCAtZXEgJGNoZWNrZWQgLW9yIFtzdHJpbmddKEdldC1Qcm9wICRjaGVja2VkICdzaGEyNTYnKSAtbmUgJHdhbnQpIHsgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZCB3YXMgbm90IGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicgfQogICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJHBhcnQgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRpdGVtKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIGNoZWNrZWQgcGFydGlhbCBmaWxlIGlzIG5vdCB0aGVyZS4nIH0KICAgIGlmIChbbG9uZ10kaXRlbS5MZW5ndGggLW5lIFtsb25nXShHZXQtUHJvcCAkY2hlY2tlZCAnc2l6ZUJ5dGVzJykgLW9yIFtsb25nXSRpdGVtLkxhc3RXcml0ZVRpbWVVdGMuVGlja3MgLW5lIFtsb25nXShHZXQtUHJvcCAkY2hlY2tlZCAnbGFzdFdyaXRlVGlja3MnKSkgewogICAgICAgIFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgcGFydGlhbCBmaWxlIGNoYW5nZWQgYWZ0ZXIgaXQgd2FzIGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicKICAgIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZmlsZSBvZiB0aGF0IG5hbWUgYXBwZWFyZWQsIHNvIG5vdGhpbmcgd2FzIG1vdmVkLiBUaGUgY2hlY2tlZCBkb3dubG9hZCBzdGF5cyBpbiBpdHMgcGFydGlhbCBmb2xkZXIuJyB9CiAgICAjIEpvdXJuYWxlZCBiZWZvcmUgaXQgaXMgbWFkZSAoaXQgaXMgdGhlIGZpbmFsIG5hbWUpLCBhbmQgdGhlIHJlY29yZCBvZiB0aGUgY2hlY2sgaXMga2VwdCBmb3IgdGhlIGxpc3QuIEEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIHdyaXR0ZW4gY29zdHMgb25seSB0aGUgc2hvd24gaGFzaC4KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmaWxlJyAkZmluYWwgMyAkZmFsc2UgKFtsb25nXSRpdGVtLkxlbmd0aCkKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgdHJ5IHsKICAgICAgICBXcml0ZS1Jc29SZWNvcmQgJGZpbmFsIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9ICRmaW5hbDsgc2hhMjU2ID0gJHdhbnQ7IHNpemVCeXRlcyA9IFtsb25nXSRpdGVtLkxlbmd0aDsgbGFzdFdyaXRlVXRjID0gJGl0ZW0uTGFzdFdyaXRlVGltZVV0Yy5Ub1N0cmluZygnbycpOyBmZXRjaGVkQXQgPSAoR2V0LU5vd1RleHQpOyBob3N0ID0gKFtVcmldKEdldC1UeFBhcmFtICRFICdmaW5hbFVybCcpKS5JZG5Ib3N0IH0pCiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpNb3ZlKCRwYXJ0LCAkZmluYWwpCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7IGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICdzdGFnZWRGaWxlJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChHZXQtSXNvU3RhZ2UgJGZpbmFsIChbc3RyaW5nXSRFLm9wSWQpKQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2s6IHRoZSBCSVRTIGpvYiwgYnkgdGhlIElEIHdyaXR0ZW4gZG93biBmb3IgaXQsIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFuZCBpdHMgZm9sZGVyLiBOb3RoaW5nIGVsc2UgaXMgdG91Y2hlZDsgYSBmaW5pc2hlZCBpbWFnZSBpcyBuZXZlciBoZXJlLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9pc29fcGFydCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAnYml0c0pvYicgLW9yIFtzdHJpbmddJG8uc3RhdGUgLWVxICdnb25lJykgeyBjb250aW51ZSB9CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kby52YWx1ZSkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJwogICAgfQogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRyID0gUmVtb3ZlLUZpbGVTYWZlbHkgJHBhcnQgJElkcwogICAgICAgIGlmICgtbm90ICRyLm9rIC1hbmQgW3N0cmluZ10kci5yZWFzb24gLW5lICdtaXNzaW5nJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBwYXJ0aWFsIGZpbGUgd2FzIGtlcHQ6ICcgKyBbc3RyaW5nXSRyLnJlYXNvbiArICcuJykgfQogICAgfQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoR2V0LUlzb1N0YWdlIChHZXQtSXNvRmluYWwgJEUpIChbc3RyaW5nXSRFLm9wSWQpKQp9CmZ1bmN0aW9uIEdldC1TYWZlLWlzb19mZXRjaCgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgJG5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkU3RlcCkgeyAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZSB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgewogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2gucHJvbW90ZSc7IHRleHQgPSAnVGhlIGltYWdlIGlzIGNvbXBsZXRlIGFuZCBpdHMgU0hBLTI1NiBtYXRjaGVkLiBJdCBpcyBpbiBpdHMgcGFydGlhbCBmb2xkZXIgYW5kIGlzIHJlbmFtZWQgdG8gaXRzIG5hbWUgbmV4dC4gUmVzdW1lIGZpbmlzaGVzIHRoYXQ7IFJvbGwgYmFjayBkZWxldGVzIGl0LicgfQogICAgfQogICAgaWYgKCRuYW1lIC1lcSAnaGFzaCcpIHsKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaXNvX2ZldGNoLmhhc2gnOyB0ZXh0ID0gJ1RoZSBpbWFnZSBpcyBkb3dubG9hZGVkIGFuZCBpcyBiZWluZyBjaGVja2VkLiBJdCBkb2VzIG5vdCBoYXZlIGl0cyBuYW1lIHlldCBhbmQgbm90aGluZyBjYW4gdXNlIGl0LiBSZXN1bWUgY2hlY2tzIGl0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyBpdC4nIH0KICAgIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2guZG93bmxvYWQnOyB0ZXh0ID0gJ1RoZSBpbWFnZSBpcyBiZWluZyBkb3dubG9hZGVkIGludG8gYSBwYXJ0aWFsIGZpbGUgaW4gYSBmb2xkZXIgb2YgaXRzIG93biwgYW5kIGhhcyBubyBuYW1lIHlldC4gUmVzdW1lIHdhdGNoZXMgdGhlIHNhbWUgZG93bmxvYWQgam9iIGJ5IGl0cyBJRCwgb3IgZG93bmxvYWRzIGFnYWluIGlmIGl0IGZhaWxlZDsgUm9sbCBiYWNrIHJlbW92ZXMgdGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZS4nIH0KfQo='))
$HvStepsSha = 'd7d6776131adcd16c5b5487337dec609151f015f16dc8db05a637b57ea021197'

# @runner
try {
    Import-HyperV
    foreach ($need in @('url', 'sha256', 'path', 'opId')) {
        if (-not (Test-Param $need)) { Stop-With 'invalid_params' 'The request does not carry the address, the SHA-256, the path and the operation ID.' }
    }
    # An operation ID that is in the journal already is answered from its record: it is never started again, and the checks below are not repeated.
    $again = Test-IsoOpKnown (ConvertTo-GuidText (Get-Text $p 'opId'))
    $sha = (Get-Text $p 'sha256').ToLowerInvariant()
    if ($sha -notmatch '^[0-9a-f]{64}$') { Stop-With 'invalid_params' 'The SHA-256 must be 64 hexadecimal digits.' }
    $final = Get-Text $p 'path'
    $why = Get-IsoNameReason ([System.IO.Path]::GetFileName($final))
    if ($why -ne '') { Stop-With 'invalid_params' $why }
    $folder = [System.IO.Path]::GetDirectoryName($final)
    $address = Get-Text $p 'url'
    $length = [long]0
    if (-not $again) {
        Assert-HostPath $folder
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) { Stop-With 'not_found' 'That folder does not exist. Create it first, or pick another.' }
        if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A file of that name is there already. Pick another name.' }
        if ($null -ne (Get-IsoFetchOpen $final)) { Stop-With 'iso_busy' 'Another download of EasyRMM is writing to this file. Follow it in Tasks.' }
        # The address is read before anything is downloaded: https only, no number, no private or internal name, a redirect only through addresses that pass the same
        # rules (three at most), a stated size, and not above the cap. The download is started from the last address read.
        $head = Read-IsoHead $address
        if (-not $head.ok) {
            switch ([string]$head.code) {
                'url_unreachable' { Stop-With 'url_unreachable' $head.text }
                'iso_size_unknown' { Stop-With 'iso_size_unknown' $head.text }
                'iso_too_large' { Stop-With 'iso_too_large' $head.text }
                default { Stop-With 'url_refused' $head.text }
            }
        }
        $address = [string]$head.url
        $length = [long]$head.length
        Assert-SpaceReserve $folder $length (Get-Prop $p '_reserved')
    }
    $steps = @(
        [pscustomobject]@{ name = 'download'; title = 'Download the image into a partial file'; writing = $true; rollback = 'delete_iso_part' }
        [pscustomobject]@{ name = 'complete'; title = 'Finish the download job' }
        [pscustomobject]@{ name = 'hash'; title = 'Check the SHA-256 of the file'; onFail = 'end' }
        [pscustomobject]@{ name = 'promote'; title = 'Give the checked file its name'; atomic = $true }
    )
    $params = [pscustomobject]@{ finalUrl = $address; sha256 = $sha; path = $final; sizeBytes = $length }
    Write-Result $true (Start-HvOperation 'iso_fetch' 'iso_fetch' (Get-Text $p 'opId') (Get-Prop $p '_hold') $null @('iso') $params $steps 'Nothing has been downloaded yet.' $HvRunText $HvRunSha $HvStepsPrefix $HvStepsText $HvStepsSha) $null $null
} catch {
    Stop-IsoFetchError $_
}
