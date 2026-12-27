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

$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojIEEgQklUUyBqb2IgYnkgaXRzIElELCBhY3Jvc3MgZXZlcnkgdXNlciBhbmQgc2Vzc2lvbiAodGhlIHJ1bm5lciBpcyBTWVNURU0sIGFuZCBhIHJlc3VtZSBtYXkgY29tZSBmcm9tIGFub3RoZXIgc2Vzc2lvbikuIEdldC1CaXRzVHJhbnNmZXIgY2Fubm90IHRha2UgLUpvYklkCiMgd2l0aCAtQWxsVXNlcnMgb24gV2luZG93cyBQb3dlclNoZWxsIDUuMSAodGhlIHBhcmFtZXRlciBzZXQgY2Fubm90IGJlIHJlc29sdmVkKSwgc28gdGhlIGxpc3QgaXMgZmlsdGVyZWQ7IG5vdCBmb3VuZCBpcyAkbnVsbCwgbmV2ZXIgYW4gZXJyb3IuCmZ1bmN0aW9uIEdldC1CaXRzSm9iQnlJZCgkZm5fSWQpIHsKICAgICRmbl93YW50ID0gKFtzdHJpbmddJGZuX0lkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9oaXQgPSBAKEdldC1CaXRzVHJhbnNmZXIgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSm9iSWQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5faGl0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX2hpdFswXQp9CmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkZm5fb2ssICRmbl9kYXRhLCAkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgICRmbl9yID0gW29yZGVyZWRdQHsgb2sgPSAkZm5fb2s7IHZlcnNpb24gPSAkdmVyc2lvbjsgZGF0YSA9ICRmbl9kYXRhOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgtbm90ICRmbl9vaykgeyAkZm5fci5lcnJvciA9IFtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fY29kZTsgbWVzc2FnZSA9ICRmbl9tZXNzYWdlIH0gfQogICAgW0NvbnNvbGVdOjpPdXQuV3JpdGVMaW5lKCdFQVNZUk1NLVdJTk1PRC1SRVNVTFQtVjEgJyArIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3IgLUNvbXByZXNzIC1EZXB0aCA4KSkKfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICBXcml0ZS1SZXN1bHQgJGZhbHNlICRudWxsICRmbl9jb2RlICRmbl9tZXNzYWdlCiAgICBleGl0IDAKfQpmdW5jdGlvbiBUZXN0LVBhcmFtKCRmbl9uYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAkcC5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkKfQpmdW5jdGlvbiBHZXQtVGV4dCgkZm5fbywgJGZuX25hbWUpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX28gJGZuX25hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl92Cn0KZnVuY3Rpb24gR2V0LVV0Y1RleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl92KS5Ub1VuaXZlcnNhbFRpbWUoKS5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzc1onKQp9CiMgQW4gZW51bSdzIG5hbWUgYXMgc25ha2VfY2FzZSB0ZXh0ICgiUnVubmluZ0NyaXRpY2FsIiBpcyAicnVubmluZ19jcml0aWNhbCIpLiBTdGF0ZXMsIGhlYWx0aCBhbmQgc3RhdHVzZXMgYXJlIHJlYWQgYXMgZW51bXMgYW5kCiMgbmV2ZXIgYXMgdGhlIHdvcmRzIGEgY21kbGV0IHByaW50cywgd2hpY2ggYSBsYW5ndWFnZSBwYWNrIHRyYW5zbGF0ZXMgKEFEUi0wMDk5IHNlY3Rpb24gNS4xKS4KZnVuY3Rpb24gQ29udmVydFRvLUVudW1UZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtyZWdleF06OlJlcGxhY2UoJGZuX3YuVG9TdHJpbmcoKSwgJyg/PD1bYS16MC05XSkoPz1bQS1aXSknLCAnXycpKS5Ub0xvd2VySW52YXJpYW50KCkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tR3VpZFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KIyBBIE1BQyBhcyBhYTpiYjpjYzpkZDplZTpmZiwgb3IgJycgZm9yIGFuIHVuYXNzaWduZWQgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTWFjVGV4dCgkZm5fdikgewogICAgJGZuX3MgPSAoW3N0cmluZ10kZm5fdikuUmVwbGFjZSgnLScsICcnKS5SZXBsYWNlKCc6JywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9zLkxlbmd0aCAtbmUgMTIgLW9yICRmbl9zIC1lcSAnMDAwMDAwMDAwMDAwJykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICgkZm5fcyAtcmVwbGFjZSAnKC4uKSg/ISQpJywgJyQxOicpCn0KIyBDb21wYWN0IEpTT04gb2YgYSB2YWx1ZSBhcyB0ZXh0LCBhdCBtb3N0IDMsOTAwIGNoYXJhY3RlcnMsIGZvciBhIHJlc3VsdCdzIG9sZCBhbmQgbmV3IHZhbHVlcyAodGhlIGF1ZGl0IGNvcGllcyBvbmx5IHRleHQpLgpmdW5jdGlvbiBDb252ZXJ0VG8tQXVkaXRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fdCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdiAtQ29tcHJlc3MgLURlcHRoIDYKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDM5MDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzg5NykgKyAnLi4uJyB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyBBIENJTSBtZXRob2QncyByZXR1cm4gY29kZTogMCBpcyBkb25lLCA0MDk2IHN0YXJ0ZWQgYSBqb2IuIFRoZSBvdGhlcnMgYXJlIEh5cGVyLVYncyBvd24sIG1hcHBlZCBieSBudW1iZXIsIG5ldmVyIGJ5IHRleHQuCmZ1bmN0aW9uIFN0b3AtRm9yQ2ltQ29kZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMzI3NjggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZXBvcnRlZCB0aGF0IHRoZSBvcGVyYXRpb24gZmFpbGVkLicgfQogICAgICAgIDMyNzY5IHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgICAgICAzMjc3MCB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgSHlwZXItViB2ZXJzaW9uIGRvZXMgbm90IHN1cHBvcnQgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3MyB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlZnVzZWQgYSBwYXJhbWV0ZXIgb2YgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NCB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ1RoZSBvYmplY3QgaXMgaW4gdXNlIGJ5IGFub3RoZXIgSHlwZXItViBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzUgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQogICAgICAgIDMyNzc4IHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfbWVtb3J5JyAnVGhlIGhvc3QgZG9lcyBub3QgaGF2ZSBlbm91Z2ggbWVtb3J5IGZvciB0aGlzLicgfQogICAgICAgIDMyNzc5IHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdIeXBlci1WIGNvdWxkIG5vdCBmaW5kIHRoZSBmaWxlLicgfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdIeXBlci1WIHJldHVybmVkIGNvZGUgJyArIFtzdHJpbmddJGZuX0NvZGUgKyAnLicpCn0KIyBBIGNhdWdodCBlcnJvciwgbWFwcGVkIGJ5IHRoZSBleGNlcHRpb24ncyB0eXBlLCBpdHMgZXJyb3IgY2F0ZWdvcnkgKGFuIGVudW0pIGFuZCwgd2hlcmUgaXQgY2FycmllcyBvbmUsIEh5cGVyLVYncyBudW1lcmljCiMgY29kZS4gVGhlIG1lc3NhZ2UgaXMgY29waWVkIGFzIGRpc3BsYXkgdGV4dCBvbmx5IGFuZCBpcyBuZXZlciByZWFkIHRvIGRlY2lkZSBhbnl0aGluZy4KZnVuY3Rpb24gU3RvcC1Gb3JIeXBlclZFcnJvcigkZm5fZXJyKSB7CiAgICAkZm5fZXggPSAkZm5fZXJyLkV4Y2VwdGlvbgogICAgJGZuX3QgPSAkZm5fZXguR2V0VHlwZSgpLk5hbWUKICAgICRmbl9jYXQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyLkNhdGVnb3J5SW5mbykgeyAkZm5fY2F0ID0gJGZuX2Vyci5DYXRlZ29yeUluZm8uQ2F0ZWdvcnkuVG9TdHJpbmcoKSB9CiAgICBpZiAoJGZuX3QgLWVxICdVbmF1dGhvcml6ZWRBY2Nlc3NFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnUGVybWlzc2lvbkRlbmllZCcpIHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgIGlmICgkZm5fdCAtZXEgJ0ZpbGVOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl90IC1lcSAnRGlyZWN0b3J5Tm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnT2JqZWN0Tm90Rm91bmQnKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgaWYgKCRmbl9jYXQgLWVxICdSZXNvdXJjZUV4aXN0cycpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBbiBvYmplY3Qgd2l0aCB0aGF0IG5hbWUgYWxyZWFkeSBleGlzdHMuJyB9CiAgICAkZm5fY29kZSA9IEdldC1Qcm9wICRmbl9leCAnRXJyb3JDb2RlJwogICAgaWYgKCRudWxsIC1uZSAkZm5fY29kZSkgewogICAgICAgICRmbl9uID0gMAogICAgICAgIGlmIChbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fY29kZSwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ2UgMzI3NjggLWFuZCAkZm5fbiAtbGUgMzI3NzkpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9uIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjdGlvbiBmYWlsZWQ6ICcgKyAkZm5fdCArICc6ICcgKyAkZm5fZXguTWVzc2FnZSkKfQoKIyBUaGUgZmlyc3QgbGluZSBvZiBldmVyeSBIeXBlci1WIHNjcmlwdCBleGNlcHQgc3RhdHVzIGFuZCB0b29sc19pbnN0YWxsOiByZWZ1c2VzLCBpbiB0aGlzIG9yZGVyLCBhbiBPUyBvbGRlciB0aGFuIFNlcnZlciAyMDE2LAojIG1pc3NpbmcgUG93ZXJTaGVsbCB0b29scyBhbmQgYSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIHRoYXQgZG9lcyBub3QgcnVuLgpmdW5jdGlvbiBJbXBvcnQtSHlwZXJWIHsKICAgICRmbl9idWlsZCA9IFtpbnRdKEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbSkuQnVpbGROdW1iZXIKICAgIGlmICgkZm5fYnVpbGQgLWx0IDE0MzkzKSB7IFN0b3AtV2l0aCAnb3NfdW5zdXBwb3J0ZWQnICdIeXBlci1WIG1hbmFnZW1lbnQgbmVlZHMgV2luZG93cyBTZXJ2ZXIgMjAxNiBvciBsYXRlci4nIH0KICAgIGlmICgtbm90IChHZXQtTW9kdWxlIC1MaXN0QXZhaWxhYmxlIC1OYW1lIEh5cGVyLVYpKSB7CiAgICAgICAgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ1RoZSBIeXBlci1WIFBvd2VyU2hlbGwgdG9vbHMgYXJlIG5vdCBpbnN0YWxsZWQgb24gdGhpcyBjb21wdXRlci4nCiAgICB9CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgdm1tcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IFN0b3AtV2l0aCAnaHlwZXJ2X25vdF9ydW5uaW5nJyAnVGhlIEh5cGVyLVYgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSBpcyBub3QgcnVubmluZy4nIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgSHlwZXItViAtRXJyb3JBY3Rpb24gU3RvcAp9CgojIE9iamVjdHMgYXJlIGZvdW5kIGJ5IHRoZWlyIElELCBuZXZlciBieSBhIG5hbWUgYSBjbWRsZXQgY291bGQgcmVhZCBhcyBhIHdpbGRjYXJkOiB0aGUgSUQgaXMgcGFyc2VkIGFzIGEgR1VJRCwgdGhlIGNtZGxldCBnZXRzCiMgLUlkLCBhbmQgZXhhY3RseSBvbmUgb2JqZWN0IG11c3QgY29tZSBiYWNrLiBBIG5hbWUgaXMgb25seSBldmVyIGNvbXBhcmVkIHdpdGggLWNlcS4KZnVuY3Rpb24gQ29udmVydFRvLVRhcmdldEd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9nCn0KZnVuY3Rpb24gR2V0LVRhcmdldFZtKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTSAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJGZuX3ZtID0gJGZuX2ZvdW5kWzBdCiAgICBpZiAoJGZuX05hbWUgLW5lICcnIC1hbmQgLW5vdCAoW3N0cmluZ10kZm5fdm0uTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgU3RvcC1XaXRoICd2bV9yZW5hbWVkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBoYXMgYmVlbiByZW5hbWVkLiBSZWFkIHRoZSBsaXN0IGFnYWluLicKICAgIH0KICAgIHJldHVybiAkZm5fdm0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0U3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgc3dpdGNoIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldENoZWNrcG9pbnQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KIyBBbiBhZGFwdGVyIG9yIGFuIGludGVncmF0aW9uIHNlcnZpY2Ugb2Ygb25lIFZNOiBtYXRjaGVkIHdpdGggLWVxIG9uIGl0cyBJRCwgb3Igb24gdGhlIEdVSUQgYXQgdGhlIGVuZCBvZiBpdHMgSUQuCmZ1bmN0aW9uIEdldC1UYXJnZXRBZGFwdGVyKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0SW50ZWdyYXRpb24oJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KCiMgV2hhdCB0aGUgc2VydmVyIGFsc28gY2hlY2tzIG9uIGl0cyBsYXN0IHJlYWQgb2YgdGhlIGhvc3Q6IGEgY2hhbmdlIHRvIGEgY2x1c3RlcmVkIG9yIHNoaWVsZGVkIFZNIGlzIHJlZnVzZWQgaGVyZSB0b28uCiMgVGhlIGNoZWNrcG9pbnQgdGhlIG1hY2hpbmUgaXMgYXQgbm93ICgiTm93IjogdGhlIHBhcmVudCBvZiBpdHMgcmVhbGl6ZWQgc2V0dGluZ3MpLCBhcyBhIEdVSUQgdGV4dCwgb3IgJycgZm9yIG5vbmUuIE5ldmVyIHJlYWQgaXQgZnJvbQojIEdldC1WTSdzIFBhcmVudENoZWNrcG9pbnRJZDogdGhhdCBjYW4gc3RheSBhdCB0aGUgb2xkIHZhbHVlIGZvciBhIGxvbmcgdGltZSBhZnRlciBhIGNoZWNrcG9pbnQgd2FzIGFwcGxpZWQgKHNlZW4gMTUgc2Vjb25kcyBhbmQgbW9yZSwKIyB1bnRpbCBzb21ldGhpbmcgbGlzdHMgdGhlIGNoZWNrcG9pbnRzKSwgd2hlcmUgdGhlIHNldHRpbmdzIG9iamVjdCBzaG93cyB0aGUgbmV3IG9uZSBhdCBvbmNlLgpmdW5jdGlvbiBHZXQtVm1Ob3dDaGVja3BvaW50KCRmbl9WbSkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX2ZvdW5kID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5Db25maWd1cmF0aW9uSUQgLWVxICRmbl9pZCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSAtb3IgJG51bGwgLWVxICRmbl9mb3VuZFswXS5QYXJlbnQpIHsgcmV0dXJuICcnIH0KICAgICRmbl9wYXJlbnRSZWYgPSAkZm5fZm91bmRbMF0uUGFyZW50CiAgICAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZgogICAgaWYgKCRmbl9wYXJlbnRSZWYgLWlzIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5DaW1JbnN0YW5jZV0pIHsgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYuSW5zdGFuY2VJRCB9CiAgICAkZm5faWRNYXRjaCA9IFtyZWdleF06Ok1hdGNoKCRmbl9wYXJlbnRUZXh0LCAnTWljcm9zb2Z0OihbMC05QS1GYS1mXXs4fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXsxMn0pJykKICAgIGlmICgtbm90ICRmbl9pZE1hdGNoLlN1Y2Nlc3MpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9pZE1hdGNoLkdyb3Vwc1sxXS5WYWx1ZSkKfQpmdW5jdGlvbiBUZXN0LVZtU2hpZWxkZWQoJGZuX1ZtKSB7CiAgICB0cnkgeyByZXR1cm4gKChIeXBlci1WXEdldC1WTVNlY3VyaXR5IC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFN0b3ApLlNoaWVsZGVkIC1lcSAkdHJ1ZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbUNoYW5nZWFibGUoJGZuX1ZtKSB7CiAgICBpZiAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGNsdXN0ZXJlZC4gTWFuYWdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4nIH0KICAgIGlmIChUZXN0LVZtU2hpZWxkZWQgJGZuX1ZtKSB7IFN0b3AtV2l0aCAnc2hpZWxkZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBzaGllbGRlZDsgRWFzeVJNTSBkb2VzIG5vdCBjaGFuZ2UgaXQuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nW11dJGZuX0FsbG93ZWQpIHsKICAgIGlmICgkZm5fQWxsb3dlZCAtbm90Y29udGFpbnMgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpKSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtT2ZmKCRmbl9WbSkgewogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1R1cm4gdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgZmlyc3Q7IEh5cGVyLVYgZG9lcyBub3QgYWxsb3cgdGhpcyBjaGFuZ2Ugd2hpbGUgaXQgcnVucy4nIH0KfQojIFZNTVMgbWF5IGJlIG1lcmdpbmcsIGV4cG9ydGluZyBvciBzbmFwc2hvdHRpbmc6IGl0cyBzZWNvbmRhcnkgb3BlcmF0aW9uYWwgc3RhdHVzIChhbiBlbnVtKSBzYXlzIHNvLCBFYXN5Uk1NJ3Mgb3duIHJ1biB0YWJsZSBkb2VzIG5vdC4KZnVuY3Rpb24gVGVzdC1WbUJ1c3koJGZuX1ZtKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9WbS5TZWNvbmRhcnlPcGVyYXRpb25hbFN0YXR1cykpIHsKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ05vbmUnIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ09rJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFzc2VydC1WbU5vdEJ1c3koJGZuX1ZtKSB7CiAgICBpZiAoVGVzdC1WbUJ1c3kgJGZuX1ZtKSB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ0h5cGVyLVYgaXMgc3RpbGwgd29ya2luZyBvbiB0aGlzIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQp9CiMgQSBWTSB0aGF0IGNyZWF0aW9uIGxlZnQgaGFsZi1tYWRlIGNhcnJpZXMgdGhlIG1hcmtlciBpbiBpdHMgbm90ZXMgdW50aWwgdGhlIGxhc3Qgc3RlcC4KZnVuY3Rpb24gVGVzdC1WbUluY29tcGxldGUoJGZuX1ZtKSB7CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX1ZtLk5vdGVzKS5TdGFydHNXaXRoKCdFYXN5Uk1NOmNyZWF0aW5nOicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkKfQojIFdhaXRzIGF0IG1vc3QgdGhpcyBtYW55IHNlY29uZHMgKDYwIGF0IG1vc3QpIGZvciBhIHN0YXRlOyByZXR1cm5zIHRoZSBWTSBhcyBpdCBpcyB0aGVuLgpmdW5jdGlvbiBXYWl0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nXSRmbl9XYW50LCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICBpZiAoJGZuX1NlY29uZHMgLWd0IDYwKSB7ICRmbl9TZWNvbmRzID0gNjAgfQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fY3VyID0gJGZuX1ZtCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fY3VyID0gSHlwZXItVlxHZXQtVk0gLUlkICRmbl9WbS5JZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9jdXIuU3RhdGUpIC1lcSAkZm5fV2FudCAtb3IgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmbl9jdXIgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KCiMgQSBDSU0gbWV0aG9kIHRoYXQgc3RhcnRzIGEgVk1NUyBqb2I6IHRoZSByZXR1cm4gdmFsdWUgMCBpcyBkb25lIGFuZCA0MDk2IGlzIGEgam9iIHRoYXQgVGFza3MgZm9sbG93cy4gVGhlIHJlc3VsdCBpcwojIHtkb25lLCBqb2JJZH07IGFueSBvdGhlciB2YWx1ZSBpcyBhIHJlZnVzYWwuCmZ1bmN0aW9uIEdldC1Kb2JSZXN1bHQoJGZuX1Jlc3VsdCkgewogICAgJGZuX3J2ID0gW2ludF0kZm5fUmVzdWx0LlJldHVyblZhbHVlCiAgICBpZiAoJGZuX3J2IC1lcSAwKSB7IHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGpvYklkID0gJycgfSB9CiAgICBpZiAoJGZuX3J2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fcnYgfQogICAgJGZuX2lkID0gJycKICAgICRmbl9qb2IgPSBHZXQtUHJvcCAkZm5fUmVzdWx0ICdKb2InCiAgICBpZiAoJG51bGwgLW5lICRmbl9qb2IpIHsgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fam9iICdJbnN0YW5jZUlEJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkZmFsc2U7IGpvYklkID0gJGZuX2lkIH0KfQpmdW5jdGlvbiBTdGFydC1WbW1zSm9iKCRmbl9UYXJnZXQsIFtzdHJpbmddJGZuX01ldGhvZCwgJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3IgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkZm5fVGFyZ2V0IC1NZXRob2ROYW1lICRmbl9NZXRob2QgLUFyZ3VtZW50cyAkZm5fQXJndW1lbnRzIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gKEdldC1Kb2JSZXN1bHQgJGZuX3IpCn0KCiMgUGF0aHM6IGEgZml4ZWQgdm9sdW1lLCBub25lIG9mIHRoZSBzeXN0ZW0gZm9sZGVycywgbm8gOC4zIHNob3J0IG5hbWUgYW5kIG5vIHJlcGFyc2UgcG9pbnQsIHNvIHRoZSBwYXRoIG1lYW5zIHdoYXQgaXQgc2F5cy4KIyBQb3dlclNoZWxsIDUuMSBoYXMgbm8gZmluYWwtcGF0aCBjYWxsIHdpdGhvdXQgQWRkLVR5cGUsIHNvIGEgc2hvcnQgbmFtZSBvciBhIGxpbmsgaXMgcmVmdXNlZCwgbm90IHJlc29sdmVkLiBUaGUgdHdvIGRlZmF1bHQKIyBmb2xkZXJzIG9mIEh5cGVyLVYgdW5kZXIgUHJvZ3JhbURhdGEgYXJlIGFsbG93ZWQuCmZ1bmN0aW9uIEdldC1QYXRoUmVhc29uKFtzdHJpbmddJGZuX1BhdGgsIFtib29sXSRmbl9BbGxvd1N0YWdpbmcgPSAkZmFsc2UpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWx0IDMgLW9yICRmbl9QYXRoIC1ub3RtYXRjaCAnXltBLVphLXpdOlxcJykgeyByZXR1cm4gJ1RoZSBwYXRoIG11c3Qgc3RhcnQgd2l0aCBhIGRyaXZlIGxldHRlciwgYXMgQzpcLicgfQogICAgaWYgKCRmbl9QYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJGZuX1BhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAnVGhlIHBhdGggaXMgbm90IHZhbGlkLicgfQogICAgJGZuX2RpID0gJG51bGwKICAgIHRyeSB7ICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDEpKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgZHJpdmUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKCRmbl9kaS5Ecml2ZVR5cGUuVG9TdHJpbmcoKSAtbmUgJ0ZpeGVkJykgeyByZXR1cm4gJ09ubHkgYSBmaXhlZCBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIHVzZWQuJyB9CiAgICAkZm5fc2VnbWVudHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3NlZ21lbnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICAjIEEgZm9sZGVyIHRoYXQgaG9sZHMgYSB3cml0ZSBpbiBwcm9ncmVzcyBpcyBuZXZlciBhIHBsYWNlIHRvIHJlYWQgZnJvbSBvciBidWlsZCBvbiAoQURSLTAwOTkgc2VjdGlvbiAxYi41KS4KICAgICAgICBpZiAoLW5vdCAkZm5fQWxsb3dTdGFnaW5nIC1hbmQgJGZuX3NlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgJGZuX2RhdGEgPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdDb21tb25BcHBsaWNhdGlvbkRhdGEnKQogICAgJGZuX293biA9IEAoKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcSHlwZXItVicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xWaXJ0dWFsIEhhcmQgRGlza3MnKSkKICAgICRmbl9pbk93biA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX28gaW4gJGZuX293bikgeyBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9vLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fbyArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpIHsgJGZuX2luT3duID0gJHRydWUgfSB9CiAgICBpZiAoLW5vdCAkZm5faW5Pd24pIHsKICAgICAgICAkZm5fYmxvY2tlZCA9IEAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnV2luZG93cycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzWDg2JyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdCcpKQogICAgICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBiZWxvbmdzIHRvIFdpbmRvd3Mgb3IgdG8gYSBwcm9ncmFtIGFuZCBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gQXNzZXJ0LUhvc3RQYXRoKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aAogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0KfQoKIyBGcmVlIHNwYWNlIGFmdGVyIGEgd3JpdGUgbXVzdCBzdGF5IGF0IG9yIGFib3ZlIHRoZSBsYXJnZXIgb2YgMTAgcGVyY2VudCBvZiB0aGUgdm9sdW1lIGFuZCAyMCBHaUI6IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IFZNIG9uIGEKIyBmdWxsIHZvbHVtZS4gJGZuX0J5dGVzIGlzIHdoYXQgdGhlIGNoYW5nZSB3aWxsIHdyaXRlLgojIFRoZSBzaXplIGFuZCBmcmVlIHNwYWNlIG9mIHRoZSB2b2x1bWUgb2YgYSBwYXRoIChhIHNlYW06IHRoZSBoYXJuZXNzIHJlcGxhY2VzIGl0IHdpdGggYSBmaXhlZCB2b2x1bWUgc28gdGhlIHJlc2VydmUgaXMgYWx3YXlzIGNoZWNrZWQpLgpmdW5jdGlvbiBHZXQtVm9sdW1lU3BhY2UoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHRvdGFsID0gW2xvbmddJGZuX2RpLlRvdGFsU2l6ZTsgZnJlZSA9IFtsb25nXSRmbl9kaS5BdmFpbGFibGVGcmVlU3BhY2UgfQp9CiMgV2hhdCB0aGUgb3RoZXIgb3BlbiBvcGVyYXRpb25zIGhhdmUgcmVzZXJ2ZWQgb24gdGhlIHZvbHVtZSBvZiBhIHBhdGg6IHRoZSBzZXJ2ZXIgc2VuZHMgX3Jlc2VydmVkIGFzIHsiPGxvd2VyLWNhc2UgZHJpdmUgbGV0dGVyPiI6IGJ5dGVzfQojIChjb250cmFjdCBzZWN0aW9uIDQpOyB0aGUgYm9keSBwYXNzZXMgaXQgaW4gYXMgJGZuX1Jlc2VydmVkIChHZXQtUHJvcCAkcCAnX3Jlc2VydmVkJyksIGJlY2F1c2UgYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwIGl0c2VsZiAodGhlIEFTVCBjaGVjawojIGZvbGxvd3MgYSB2YWx1ZSBtYWRlIGZyb20gJHAgYnkgdmFyaWFibGUgbmFtZSB0aHJvdWdoIHRoZSB3aG9sZSBzY3JpcHQpLiBBICRudWxsLCBhIG1pc3Npbmcga2V5IG9yIGEgdmFsdWUgdGhhdCBpcyBubyBudW1iZXIgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LVJlc2VydmVkQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1Jlc2VydmVkKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpIC1vciAkbnVsbCAtZXEgJGZuX1Jlc2VydmVkKSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl92ID0gR2V0LVByb3AgJGZuX1Jlc2VydmVkICRmbl9QYXRoLlN1YnN0cmluZygwLCAxKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX24gPSBbbG9uZ10wCiAgICBpZiAoLW5vdCBbbG9uZ106OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KSwgW3JlZl0kZm5fbikgLW9yICRmbl9uIC1sdCAwKSB7IHJldHVybiBbbG9uZ10wIH0KICAgIHJldHVybiAkZm5fbgp9CmZ1bmN0aW9uIEdldC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl92b2wgPSBHZXQtVm9sdW1lU3BhY2UgJGZuX1BhdGgKICAgICRmbl9yZXNlcnZlID0gW2xvbmddW21hdGhdOjpNYXgoW2RvdWJsZV0oJGZuX3ZvbC50b3RhbCAvIDEwKSwgW2RvdWJsZV0oMjBHQikpCiAgICAkZm5fb3RoZXIgPSBHZXQtUmVzZXJ2ZWRCeXRlcyAkZm5fUGF0aCAkZm5fUmVzZXJ2ZWQKICAgICRmbl9hZnRlciA9IFtsb25nXSRmbl92b2wuZnJlZSAtICRmbl9vdGhlciAtICRmbl9CeXRlcwogICAgcmV0dXJuIFtvcmRlcmVkXUB7IG9rID0gKCRmbl9hZnRlciAtZ2UgJGZuX3Jlc2VydmUpOyBmcmVlQnl0ZXMgPSBbbG9uZ10kZm5fdm9sLmZyZWU7IHJlc2VydmVCeXRlcyA9ICRmbl9yZXNlcnZlOyByZXNlcnZlZEJ5dGVzID0gJGZuX290aGVyOyBhZnRlckJ5dGVzID0gJGZuX2FmdGVyIH0KfQpmdW5jdGlvbiBBc3NlcnQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fcyA9IEdldC1TcGFjZVJlc2VydmUgJGZuX1BhdGggJGZuX0J5dGVzICRmbl9SZXNlcnZlZAogICAgaWYgKC1ub3QgJGZuX3Mub2spIHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfc3BhY2UnICdUaGVyZSBpcyBub3QgZW5vdWdoIGZyZWUgc3BhY2Ugb24gdGhhdCBkaXNrOyBIeXBlci1WIHBhdXNlcyBldmVyeSB2aXJ0dWFsIG1hY2hpbmUgb24gYSBmdWxsIGRpc2suJyB9Cn0KCiMgRXZlcnkgZmlsZSBhbnkgVk0gb3IgY2hlY2twb2ludCB1c2VzLCBmb3VuZCBvbmNlOiBlYWNoIGhhcmQgZGlzayBhbmQgdGhlIHBhcmVudHMgdXAgaXRzIGNoYWluLCBlYWNoIERWRCwgYW5kIHRoZSBwYXJlbnRzCiMgdGhhdCB1bmF0dGFjaGVkIGRpZmZlcmVuY2luZyBkaXNrcyBpbiB0aGUgdXN1YWwgZm9sZGVycyBuYW1lLiBFYWNoIGZpbGUgbGlzdHMgd2hvIHVzZXMgaXQgKHtraW5kLCBpZCwgbmFtZX06IHZtLCBjaGVja3BvaW50LAojIGR2ZCwgcGFyZW50IG9mIGFuIG93bmVyLCBjaGlsZCBkaXNrKS4gQSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlcnMgaXQgc2NhbnMsIHdob3NlIGNoaWxkIGlzIG5vdCBhdHRhY2hlZCBhbnl3aGVyZSwgaXMgbm90CiMgZm91bmQsIGFuZCB0aGUgZGlhbG9ncyBzYXkgc28uCmZ1bmN0aW9uIEFkZC1EaXNrVXNlKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fVXNlLkZpbGVzWyRmbl9rZXldID0gQCgpIH0KICAgICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gKz0gW3BzY3VzdG9tb2JqZWN0XUB7IGtpbmQgPSAkZm5fS2luZDsgaWQgPSAkZm5fT3duZXJJZDsgbmFtZSA9ICRmbl9Pd25lck5hbWUgfQp9CmZ1bmN0aW9uIEdldC1WaGRJbmZvKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fVXNlLlZoZC5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gJGZuX1VzZS5WaGRbJGZuX2tleV0gfQogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBIeXBlci1WXEdldC1WSEQgLVBhdGggJGZuX1BhdGggLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX1VzZS5WaGRbJGZuX2tleV0gPSAkZm5faW5mbwogICAgcmV0dXJuICRmbl9pbmZvCn0KZnVuY3Rpb24gQWRkLURpc2tDaGFpbigkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgICRmbl9jdXIgPSAkZm5fUGF0aAogICAgJGZuX2tpbmQgPSAkZm5fS2luZAogICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCA2NCAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX2N1cik7ICRmbl9pKyspIHsKICAgICAgICBBZGQtRGlza1VzZSAkZm5fVXNlICRmbl9jdXIgJGZuX2tpbmQgJGZuX093bmVySWQgJGZuX093bmVyTmFtZQogICAgICAgICRmbl9raW5kID0gJ3BhcmVudCcKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2N1cgogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2luZm8pIHsgYnJlYWsgfQogICAgICAgICRmbl9jdXIgPSBbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgKICAgIH0KfQpmdW5jdGlvbiBBZGQtRGlza0ZvbGRlcigkZm5fVXNlLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICAkZm5fZmlsZXMgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5FeHRlbnNpb24gLW1hdGNoICdeXC4odmhkfHZoZHh8YXZoZHxhdmhkeCkkJyB9KQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7CiAgICAgICAgaWYgKCRmbl9Vc2UuU2Nhbm5lZCAtZ2UgMjAwMCkgeyAkZm5fVXNlLlRydW5jYXRlZCA9ICR0cnVlOyByZXR1cm4gfQogICAgICAgICRmbl9Vc2UuU2Nhbm5lZCsrCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faW5mbyAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSkgewogICAgICAgICAgICBBZGQtRGlza0NoYWluICRmbl9Vc2UgKFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkgJ2NoaWxkJyAnJyAkZm5fZi5GdWxsTmFtZQogICAgICAgIH0KICAgIH0KfQpmdW5jdGlvbiBHZXQtRGlza1VzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl91c2UgPSBAeyBGaWxlcyA9IEB7fTsgVmhkID0gQHt9OyBUcnVuY2F0ZWQgPSAkZmFsc2U7IFNjYW5uZWQgPSAwIH0KICAgICRmbl9zY2FuID0gQHt9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICd2bScgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnY2hlY2twb2ludCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl92bS5QYXRoLCBbc3RyaW5nXSRmbl92bS5TbmFwc2hvdEZpbGVMb2NhdGlvbikpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIH0KICAgICRmbl9oID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX2guVmlydHVhbEhhcmREaXNrUGF0aCwgW3N0cmluZ10kZm5faC5WaXJ0dWFsTWFjaGluZVBhdGgpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9Gb2xkZXJzKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bKFtzdHJpbmddJGZuX2YpLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSBbc3RyaW5nXSRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX3NjYW4uVmFsdWVzKSB7IEFkZC1EaXNrRm9sZGVyICRmbl91c2UgJGZuX2YgfQogICAgcmV0dXJuICRmbl91c2UKfQojIFdobyB1c2VzIGEgZmlsZSwgYXMgYW4gYXJyYXkgKGVtcHR5IHdoZW4gbm8gVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiByZWFjaGVzIGl0KS4KZnVuY3Rpb24gR2V0LURpc2tVc2VycygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiBAKCkgfQogICAgcmV0dXJuIEAoJGZuX1VzZS5GaWxlc1skZm5fa2V5XSkKfQoKIyBBIHBhZ2Ugb2Ygcm93czogc29ydGVkIGJ5IG5hbWUgKGlnbm9yaW5nIGNhc2UpIGFuZCB0aGVuIElELCBhZnRlciB0aGUgY3Vyc29yICI8aWQ+fDxuYW1lPiIgb2YgdGhlIGxhc3Qgcm93IG9mIHRoZSBwcmV2aW91cwojIHBhZ2UsIGF0IG1vc3QgJGZuX1NpemUgcm93cywgYW5kIGN1dCBzbyB0aGF0IHRoZSBKU09OIHN0YXlzIHVuZGVyICRmbl9NYXhCeXRlcy4gUmV0dXJucyB7aXRlbXMsIG5leHQsIHRvdGFsfS4KZnVuY3Rpb24gR2V0LVJvd1RleHQoJGZuX1JvdywgW3N0cmluZ10kZm5fS2V5KSB7CiAgICBpZiAoJGZuX1JvdyAtaXMgW1N5c3RlbS5Db2xsZWN0aW9ucy5JRGljdGlvbmFyeV0pIHsKICAgICAgICBpZiAoJGZuX1Jvdy5Db250YWlucygkZm5fS2V5KSkgeyByZXR1cm4gW3N0cmluZ10kZm5fUm93WyRmbl9LZXldIH0KICAgICAgICByZXR1cm4gJycKICAgIH0KICAgIHJldHVybiBHZXQtVGV4dCAkZm5fUm93ICRmbl9LZXkKfQpmdW5jdGlvbiBHZXQtUm93S2V5KFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0lkKSB7IHJldHVybiAoJGZuX05hbWUuVG9Mb3dlckludmFyaWFudCgpICsgW3N0cmluZ11bY2hhcl0xICsgJGZuX0lkKSB9CmZ1bmN0aW9uIEdldC1Tb3J0ZWRSb3dzKCRmbl9Sb3dzKSB7CiAgICAkZm5fcm93cyA9IEAoJGZuX1Jvd3MpCiAgICBpZiAoJGZuX3Jvd3MuQ291bnQgLWx0IDIpIHsgcmV0dXJuICRmbl9yb3dzIH0KICAgICRmbl9rZXlzID0gW3N0cmluZ1tdXUAoJGZuX3Jvd3MgfCBGb3JFYWNoLU9iamVjdCB7IEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRfICduYW1lJykgKEdldC1Sb3dUZXh0ICRfICdpZCcpIH0pCiAgICAkZm5faXRlbXMgPSBbb2JqZWN0W11dJGZuX3Jvd3MKICAgIFtBcnJheV06OlNvcnQoJGZuX2tleXMsICRmbl9pdGVtcywgW1N0cmluZ0NvbXBhcmVyXTo6T3JkaW5hbCkKICAgIHJldHVybiAkZm5faXRlbXMKfQpmdW5jdGlvbiBMaW1pdC1QYWdlKCRmbl9Sb3dzLCBbc3RyaW5nXSRmbl9BZnRlciwgW2ludF0kZm5fU2l6ZSwgW2ludF0kZm5fTWF4Qnl0ZXMpIHsKICAgICRmbl9yb3dzID0gQChHZXQtU29ydGVkUm93cyAkZm5fUm93cykKICAgICRmbl90b3RhbCA9ICRmbl9yb3dzLkNvdW50CiAgICAkZm5fc3RhcnQgPSAwCiAgICBpZiAoJGZuX0FmdGVyLkxlbmd0aCAtZ2UgMzcgLWFuZCAkZm5fQWZ0ZXJbMzZdIC1lcSAnfCcpIHsKICAgICAgICAkZm5fY3Vyc29yID0gR2V0LVJvd0tleSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDM3KSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDAsIDM2KS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAkZm5fc3RhcnQgPSAkZm5fdG90YWwKICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90b3RhbDsgJGZuX2krKykgewogICAgICAgICAgICBpZiAoW3N0cmluZ106OkNvbXBhcmVPcmRpbmFsKChHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ25hbWUnKSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICdpZCcpKSwgJGZuX2N1cnNvcikgLWd0IDApIHsgJGZuX3N0YXJ0ID0gJGZuX2k7IGJyZWFrIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fdGFrZSA9IFttYXRoXTo6TWluKCRmbl9TaXplLCAkZm5fdG90YWwgLSAkZm5fc3RhcnQpCiAgICBpZiAoJGZuX3Rha2UgLWx0IDApIHsgJGZuX3Rha2UgPSAwIH0KICAgICRmbl9wYWdlID0gQCgpCiAgICBpZiAoJGZuX3Rha2UgLWd0IDApIHsgJGZuX3BhZ2UgPSBAKCRmbl9yb3dzWyRmbl9zdGFydC4uKCRmbl9zdGFydCArICRmbl90YWtlIC0gMSldKSB9CiAgICB3aGlsZSAoJGZuX3BhZ2UuQ291bnQgLWd0IDEgLWFuZCAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9wYWdlIC1Db21wcmVzcyAtRGVwdGggNikuTGVuZ3RoIC1ndCAkZm5fTWF4Qnl0ZXMpIHsKICAgICAgICAkZm5fcGFnZSA9IEAoJGZuX3BhZ2VbMC4uKFtpbnRdW21hdGhdOjpGbG9vcigkZm5fcGFnZS5Db3VudCAqIDMgLyA0KSAtIDEpXSkKICAgIH0KICAgICRmbl9uZXh0ID0gJG51bGwKICAgIGlmICgkZm5fc3RhcnQgKyAkZm5fcGFnZS5Db3VudCAtbHQgJGZuX3RvdGFsKSB7CiAgICAgICAgJGZuX2xhc3QgPSAkZm5fcGFnZVskZm5fcGFnZS5Db3VudCAtIDFdCiAgICAgICAgJGZuX25leHQgPSAoW3N0cmluZ10kZm5fbGFzdC5pZCkgKyAnfCcgKyAoW3N0cmluZ10kZm5fbGFzdC5uYW1lKQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGl0ZW1zID0gJGZuX3BhZ2U7IG5leHQgPSAkZm5fbmV4dDsgdG90YWwgPSAkZm5fdG90YWwgfQp9CgojIE9uZSByZWFkIG9mIHRoZSB3aG9sZSBob3N0IGZvciB0aGUgbGlzdHM6IG9uZSBHZXQtVk0sIG9uZSBxdWVyeSBmb3IgdGhlIEJJT1Mgc2VyaWFscyBvZiB0aGUgcmVhbGl6ZWQgc2V0dGluZ3MgYW5kIG9uZQojIEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwgZm9yIHRoZSBNQUNzLiBObyBwZXItVk0gY2FsbCBhbmQgbm8gSVAgYWRkcmVzc2VzICh0aG9zZSBhcmUgaW4gdm1fZ2V0KS4KZnVuY3Rpb24gR2V0LVZtSW5kZXggewogICAgJGZuX3ZtcyA9IEAoSHlwZXItVlxHZXQtVk0pCiAgICAkZm5faWRzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIpKSB7CiAgICAgICAgJGZuX2lkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLlZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyKV0gPSBbcHNjdXN0b21vYmplY3RdQHsgc2VyaWFsID0gW3N0cmluZ10kZm5fcy5CSU9TU2VyaWFsTnVtYmVyOyBndWlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLkJJT1NHVUlEIH0KICAgIH0KICAgICRmbl9tYWNzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCkpIHsKICAgICAgICBpZiAoJGZuX2EuSXNNYW5hZ2VtZW50T3MgLWVxICR0cnVlIC1vciAkbnVsbCAtZXEgJGZuX2EuVk1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2sgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2EuVk1JZAogICAgICAgICRmbl9tID0gQ29udmVydFRvLU1hY1RleHQgJGZuX2EuTWFjQWRkcmVzcwogICAgICAgIGlmICgkZm5fbSAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90ICRmbl9tYWNzLkNvbnRhaW5zS2V5KCRmbl9rKSkgeyAkZm5fbWFjc1skZm5fa10gPSBAKCkgfQogICAgICAgICRmbl9tYWNzWyRmbl9rXSArPSAkZm5fbQogICAgfQogICAgcmV0dXJuIEB7IFZtcyA9ICRmbl92bXM7IElkcyA9ICRmbl9pZHM7IE1hY3MgPSAkZm5fbWFjcyB9Cn0KZnVuY3Rpb24gQ29udmVydFRvLVZtUm93KCRmbl9WbSwgJGZuX0luZGV4KSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fc2VyaWFsID0gJycKICAgIGlmICgkZm5fSW5kZXguSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX3NlcmlhbCA9ICRmbl9JbmRleC5JZHNbJGZuX2lkXS5zZXJpYWwgfQogICAgJGZuX20gPSBAKCkKICAgIGlmICgkZm5fSW5kZXguTWFjcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9tID0gQCgkZm5fSW5kZXguTWFjc1skZm5faWRdKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9ICRmbl9pZAogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lCiAgICAgICAgc3RhdGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlCiAgICAgICAgZ2VuZXJhdGlvbiA9IFtpbnRdJGZuX1ZtLkdlbmVyYXRpb24KICAgICAgICB2ZXJzaW9uID0gW3N0cmluZ10kZm5fVm0uVmVyc2lvbgogICAgICAgIGNwdUNvdW50ID0gW2ludF0kZm5fVm0uUHJvY2Vzc29yQ291bnQKICAgICAgICBjcHVVc2FnZSA9IFtpbnRdJGZuX1ZtLkNQVVVzYWdlCiAgICAgICAgbWVtb3J5QXNzaWduZWQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5QXNzaWduZWQKICAgICAgICBtZW1vcnlEZW1hbmQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5RGVtYW5kCiAgICAgICAgbWVtb3J5U3RhcnR1cCA9IFtsb25nXSRmbl9WbS5NZW1vcnlTdGFydHVwCiAgICAgICAgZHluYW1pY01lbW9yeSA9ICgkZm5fVm0uRHluYW1pY01lbW9yeUVuYWJsZWQgLWVxICR0cnVlKQogICAgICAgIHVwdGltZVNlY29uZHMgPSBbbG9uZ10oW3RpbWVzcGFuXSRmbl9WbS5VcHRpbWUpLlRvdGFsU2Vjb25kcwogICAgICAgIGhlYXJ0YmVhdCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uSGVhcnRiZWF0CiAgICAgICAgcmVwbGljYXRpb25IZWFsdGggPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlJlcGxpY2F0aW9uSGVhbHRoCiAgICAgICAgY2x1c3RlcmVkID0gKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpCiAgICAgICAgaW5jb21wbGV0ZSA9IChUZXN0LVZtSW5jb21wbGV0ZSAkZm5fVm0pCiAgICAgICAgYnVzeSA9IChUZXN0LVZtQnVzeSAkZm5fVm0pCiAgICAgICAgYmlvc1NlcmlhbCA9ICRmbl9zZXJpYWwKICAgICAgICBtYWNzID0gJGZuX20KICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgRmFpbHVyZSBzYWZldHkgKEFEUi0wMDk5IHNlY3Rpb24gMWIsIGRvY3Mvbm90ZXMvaHlwZXJ2LXNhZmV0eS1jb250cmFjdC5tZCk6IHRoZSBqb3VybmFsLCB0aGUgaG9zdCBob2xkLCB0aGUgam9iIHJlYWRlcnMsCiMgdGhlIGZpbGVzIHRoYXQgbXVzdCBub3QgYmUgZGVsZXRlZCwgYW5kIHRoZSBydW5uZXIncyBmaWxlcyBhbmQgdGFzay4gVGhlIGpvdXJuYWwgYW5kIHRoZSBob2xkcyBhcmUgaW4gdGhlIHJlZ2lzdHJ5IHVuZGVyCiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxIeXBlclYsIGFuZCBldmVyeSB3cml0ZXIgdGFrZXMgdGhlIG1hY2hpbmUtd2lkZSBqb3VybmFsIG11dGV4LiBDYWxsIHRoZXNlIGZ1bmN0aW9ucyB3aXRoIHBvc2l0aW9uYWwKIyBhcmd1bWVudHMgb25seTogZ2VuLnNoIHJlbmFtZXMgdGhlIHZhcmlhYmxlcyBvZiB0aGlzIGZpbGUsIHBhcmFtZXRlciBuYW1lcyBpbmNsdWRlZC4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgojIC0tLS0gdGhlIHJlZ2lzdHJ5IGFuZCB0aGUgbXV0ZXg6IGhvc3RydW4ncyBoZWxwZXJzICh3aW5tb2QvaG9zdHJ1bi9zcmMvbGliLnR4dCkgd2l0aCB0aGlzIG1vZHVsZSdzIHJvb3QsIHVuZGVyIHRvZGF5J3MgbmFtZXMgLS0tLQpmdW5jdGlvbiBHZXQtT3BSZWdpc3RyeUJhc2UgeyByZXR1cm4gKEdldC1Ib3N0UnVuQmFzZSkgfQpmdW5jdGlvbiBJbml0aWFsaXplLU9wUmVnaXN0cnkgeyBJbml0aWFsaXplLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyBAKCdPcHMnLCAnVG9tYnN0b25lcycsICdIb2xkJykgfQpmdW5jdGlvbiBPcGVuLU9wS2V5KFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7IHJldHVybiAoT3Blbi1Ib3N0UnVuS2V5ICdIeXBlclYnICRmbl9TdWIgJGZuX1dyaXRlKSB9CmZ1bmN0aW9uIFRlc3QtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoVGVzdC1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gTmV3LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBOZXctSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gUmVtb3ZlLU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBSZW1vdmUtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gR2V0LU9wU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIEdldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQpmdW5jdGlvbiBTZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lICRmbl9UZXh0IH0KZnVuY3Rpb24gUmVhZC1PcEpzb24oW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CiMgRXZlcnkgam91cm5hbCwgdG9tYnN0b25lIGFuZCBob2xkIHdyaXRlciBob2xkcyB0aGlzIG11dGV4IHdoaWxlIGl0IHJlYWRzIGFuZCB3cml0ZXMuIFJldHVybnMgdGhlIG11dGV4OyBVbmxvY2stT3BKb3VybmFsIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stT3BKb3VybmFsIHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ0h5cGVyVicpIH0KZnVuY3Rpb24gVW5sb2NrLU9wSm91cm5hbCgkZm5fTXgpIHsgVW5sb2NrLUhvc3RSdW4gJGZuX014IH0KCiMgLS0tLSB0aGUgaG9zdCBob2xkIChjb250cmFjdCBzZWN0aW9uIDMpOiB3cml0dGVuIGJlZm9yZSB0aGUgam91cm5hbCBlbnRyeSwgcmVhZCBieSB0aGUgaG9zdCdzIG93biBjbG9jayAtLS0tCmZ1bmN0aW9uIE5ldy1Ib3N0SG9sZE9iamVjdChbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WbSwgJGZuX0xpbWl0cykgewogICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgc3RhcnRlZEF0ID0gJGZuX25vdwogICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX25vdwogICAgICAgIHN0YWxsZWRMaW1pdFNlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ3N0YWxsZWRMaW1pdFNlY29uZHMnKSAyODgwMCkKICAgICAgICBjZWlsaW5nU2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnY2VpbGluZ1NlY29uZHMnKSA2MDQ4MDApCiAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgdm0gPSAkZm5fVm0KICAgIH0KfQpmdW5jdGlvbiBXcml0ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkLCAkZm5fSG9sZCkgewogICAgTmV3LU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpCiAgICBTZXQtT3BWYWx1ZSAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fSG9sZCAtQ29tcHJlc3MpCn0KZnVuY3Rpb24gUmVtb3ZlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQpIHsgUmVtb3ZlLU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpIH0KIyBMaXZlIHdoZW4gYm90aCBhcmUgdHJ1ZSBieSB0aGUgaG9zdCdzIGNsb2NrOiB1bmRlciB0aGUgY2VpbGluZyBzaW5jZSBpdCBzdGFydGVkLCBhbmQgbm90IHN0YWxsZWQuIEEgY2xvY2sgdGhhdCB3ZW50IGJhY2sgaXMgbGl2ZS4KIyBBIHZhbHVlIHRoYXQgY2Fubm90IGJlIHJlYWQgaXMgbGl2ZSB0b286IG5vdCBob2xkaW5nIGlzIHRoZSBvbmUgbWlzdGFrZSB0aGF0IG1hdHRlcnMuCmZ1bmN0aW9uIFRlc3QtSG9sZExpdmUoJGZuX0hvbGQsIFtkYXRldGltZV0kZm5fTm93KSB7CiAgICB0cnkgewogICAgICAgICRmbl9zdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQuc3RhcnRlZEF0CiAgICAgICAgJGZuX2xhc3QgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQgLW9yICRudWxsIC1lcSAkZm5fbGFzdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgICRmbl9hZ2UgPSAoJGZuX05vdyAtICRmbl9zdGFydGVkKS5Ub3RhbFNlY29uZHMKICAgICAgICAkZm5faWRsZSA9ICgkZm5fTm93IC0gJGZuX2xhc3QpLlRvdGFsU2Vjb25kcwogICAgICAgIHJldHVybiAoJGZuX2FnZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5jZWlsaW5nU2Vjb25kcyAtYW5kICRmbl9pZGxlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLnN0YWxsZWRMaW1pdFNlY29uZHMpCiAgICB9IGNhdGNoIHsgcmV0dXJuICR0cnVlIH0KfQojIEV2ZXJ5IGhvbGQgb24gdGhpcyBjb21wdXRlcjoge29wSWQsIGhvbGQsIGxpdmUsIGhhc0VudHJ5fS4KZnVuY3Rpb24gR2V0LUhvc3RIb2xkcyB7CiAgICAkZm5fcm93cyA9IEAoKQogICAgJGZuX25vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICRmbl9ob2xkID0gJG51bGwKICAgICAgICAkZm5fbGl2ZSA9ICR0cnVlCiAgICAgICAgdHJ5IHsgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9pZCkgJ2hvbGQnIH0gY2F0Y2ggeyAkZm5faG9sZCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9ob2xkKSB7ICRmbl9saXZlID0gVGVzdC1Ib2xkTGl2ZSAkZm5faG9sZCAkZm5fbm93IH0KICAgICAgICAkZm5fcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb3BJZCA9ICRmbl9pZDsgaG9sZCA9ICRmbl9ob2xkOyBsaXZlID0gJGZuX2xpdmU7IGhhc0VudHJ5ID0gKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9pZCkpIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9yb3dzKQp9CmZ1bmN0aW9uIFRlc3QtSG9zdEhvbGQgewogICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtSG9zdEhvbGRzKSkgeyBpZiAoJGZuX2gubGl2ZSkgeyByZXR1cm4gJHRydWUgfSB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBhIGhvbGQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFNldC1Ib3N0SG9sZEZpZWxkcyhbc3RyaW5nXSRmbl9PcElkLCAkZm5fRmllbGRzKSB7CiAgICAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJwogICAgaWYgKCRudWxsIC1lcSAkZm5faG9sZCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7IFNldC1Qcm9wICRmbl9ob2xkIChbc3RyaW5nXSRmbl9rKSAkZm5fRmllbGRzWyRmbl9rXSB9CiAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAp9CgojIC0tLS0gdGhlIGpvdXJuYWwgZW50cnkgKGNvbnRyYWN0IHNlY3Rpb24gMSkgLS0tLQpmdW5jdGlvbiBSZWFkLU9wRW50cnkoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKFJlYWQtT3BKc29uICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyB0aGUgZW50cnk6IHJldmlzaW9uIHBsdXMgb25lLCB0aGUgYm9vdCB0aW1lIGFuZCB0aGUgdGltZSBvZiB0aGUgd3JpdGUsIGZsdXNoZWQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFdyaXRlLU9wRW50cnkoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdJGZuX0UucmV2aXNpb24gKyAxKQogICAgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkKICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl90ZXh0ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTIKICAgIGlmICgkZm5fdGV4dC5MZW5ndGggLWd0IDI2MjE0NCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHJlY29yZCBvZiB0aGlzIG9wZXJhdGlvbiBpcyB0b28gbGFyZ2UuJyB9CiAgICBTZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkKSAnZW50cnknICRmbl90ZXh0CiAgICByZXR1cm4gJGZuX0UKfQpmdW5jdGlvbiBOZXctT3BTdGVwT2JqZWN0KFtpbnRdJGZuX0luZGV4LCAkZm5fRGVmKSB7CiAgICAkZm5fb25GYWlsID0gJ2ludGVycnVwdCcKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnb25GYWlsJykgLWVxICdlbmQnKSB7ICRmbl9vbkZhaWwgPSAnZW5kJyB9CiAgICAkZm5fcm9sbGJhY2sgPSAkbnVsbAogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIC1uZSAnJykgeyAkZm5fcm9sbGJhY2sgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgaW5kZXggPSAkZm5fSW5kZXgKICAgICAgICBuYW1lID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ25hbWUnKQogICAgICAgIHRpdGxlID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3RpdGxlJykKICAgICAgICBzdGF0ZSA9ICdwZW5kaW5nJwogICAgICAgIHdyaXRpbmcgPSAoKEdldC1GaWVsZCAkZm5fRGVmICd3cml0aW5nJykgLWVxICR0cnVlKQogICAgICAgIGF0b21pYyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F0b21pYycpIC1lcSAkdHJ1ZSkKICAgICAgICBhd2FpdCA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F3YWl0JykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIG9wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICAgICBraW5kID0gW3N0cmluZ10kZm5fRS5raW5kCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10kZm5fRS5hY3Rpb24KICAgICAgICB2bUlkID0gJGZuX0Uudm1JZAogICAgICAgIHN0YXRlID0gW3N0cmluZ10kZm5fRS5zdGF0ZQogICAgICAgIGVuZGVkQXQgPSAkZm5fRS5lbmRlZEF0CiAgICAgICAgZXBvY2ggPSBbaW50XSRmbl9FLmVwb2NoCiAgICAgICAgdG9tYnN0b25lZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIEEgVk0gYnkgaXRzIElEIGFzIEh5cGVyLVYncyBXTUkgc2hvd3MgaXQgYXQgdGhpcyBtb21lbnQ6IHtzdGF0dXNlcyAoT3BlcmF0aW9uYWxTdGF0dXMpLCBlbmFibGVkU3RhdGUsIHJvb3QgKHdoZXJlIGl0cyBjb25maWd1cmF0aW9uIGlzKX0sCiMgb3IgJG51bGwgd2hlbiB0aGlzIGhvc3QgaGFzIG5vIHN1Y2ggVk0uIE5ldmVyIGZyb20gR2V0LVZNOiBpbiBhIHByb2Nlc3MgdGhhdCBsaXZlcyBvbiAodGhlIHJ1bm5lciksIEdldC1WTSBoYW5kcyBiYWNrIHRoZSBvYmplY3QgaXQgbWFkZQojIGJlZm9yZSwgYW5kIGEgVk0gdGhhdCBhcnJpdmVkIGR1cmluZyBhIG1vdmUga2VwdCAibWlncmF0aW5nIiB0aGVyZSBmb3IgZ29vZCAoc2VlbiBvbiB0aGUgbGFiLCBXMy0zKTsgTXN2bV9Db21wdXRlclN5c3RlbSBpcyByZWFkIGFuZXcuCmZ1bmN0aW9uIEdldC1WbUNpbU5vdyhbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkXyAnTmFtZScpKSAtZXEgJGZuX2lkIH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9ICcnCiAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9zZXQgJ1ZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyJykpIC1lcSAkZm5faWQpIHsgJGZuX3Jvb3QgPSBHZXQtVGV4dCAkZm5fc2V0ICdDb25maWd1cmF0aW9uRGF0YVJvb3QnIH0KICAgIH0KICAgICRmbl9zdGF0dXNlcyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3YgaW4gQChHZXQtUHJvcCAkZm5fY3NbMF0gJ09wZXJhdGlvbmFsU3RhdHVzJykpIHsgaWYgKCRudWxsIC1uZSAkZm5fdikgeyAkZm5fc3RhdHVzZXMgKz0gW2ludF0kZm5fdiB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc3RhdHVzZXMgPSAkZm5fc3RhdHVzZXM7IGVuYWJsZWRTdGF0ZSA9IFtpbnRdKEdldC1Qcm9wICRmbl9jc1swXSAnRW5hYmxlZFN0YXRlJyk7IHJvb3QgPSAkZm5fcm9vdCB9Cn0KIyBUaGUgYXdhaXQgc3RlcCBvZiBhIHJlY2VpdmU6ICdkb25lJyB3aGVuIGEgVk0gd2l0aCB0aGlzIElEIGlzIHJlZ2lzdGVyZWQgb24gdGhpcyBob3N0IGFuZCBzZXR0bGVkIChubyBzZWNvbmRhcnkgc3RhdHVzOiBIeXBlci1WIGlzIG5vdAojIHdvcmtpbmcgb24gaXQpLCBhbmQgaXRzIGNvbmZpZ3VyYXRpb24gaXMgaW4gdGhlIGZvbGRlciB0aGUgcmVjZWl2ZSBtYWRlOyAnbm90ZG9uZScgb3RoZXJ3aXNlOiBub3QgdGhlcmUgeWV0LCBzdGlsbCBhcnJpdmluZywgb3Igc29tZXdoZXJlCiMgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX25vdyA9IEdldC1WbUNpbU5vdyAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fbm93KSB7IHJldHVybiAnbm90ZG9uZScgfQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fbm93LnN0YXR1c2VzKSkgeyBpZiAoJGZuX3MgLWdlIDMyNzY4KSB7IHJldHVybiAnbm90ZG9uZScgfSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoSW5zaWRlIChbc3RyaW5nXSRmbl9ub3cucm9vdCkgJGZuX0ZvbGRlcikpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICByZXR1cm4gJ2RvbmUnCn0KIyBUcnVlIHdoZW4gdGhpcyBob3N0IGhhcyB0aGUgVk0sIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCAoYSBWTSBIeXBlci1WIGlzIHN0aWxsIGJyaW5naW5nIGluIGlzIHBsYW5uZWQgZmlyc3QpOiBhIHJlY2VpdmUgaXMgdGhlbiBuZXZlcgojIHJlbGVhc2VkICh2bV9hcnJpdmVkKS4KZnVuY3Rpb24gVGVzdC1WbUhlcmVPclBsYW5uZWQoW3N0cmluZ10kZm5fVm1JZCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJG51bGwgLW5lIChHZXQtVm1DaW1Ob3cgJGZuX2lkKSkgeyByZXR1cm4gJHRydWUgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9wY3MgJ05hbWUnKSkgLWVxICRmbl9pZCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgVGhlIFZNIGEgbWlncmF0aW9uIGpvYiBtb3ZlczogaXRzIFZpcnR1YWxTeXN0ZW1OYW1lLCBlbHNlIHRoZSBjb21wdXRlciBzeXN0ZW0gdGhlIGpvYiBuYW1lcyBhcyBhZmZlY3RlZDsgJycgd2hlbiBuZWl0aGVyIHNheXMuCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25Kb2JWbSgkZm5fSikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX0ogJ1ZpcnR1YWxTeXN0ZW1OYW1lJykKICAgIGlmICgkZm5faWQgLW5lICcnKSB7IHJldHVybiAkZm5faWQgfQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fSiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX2EuQ2ltQ2xhc3MuQ2ltQ2xhc3NOYW1lIC1lcSAnTXN2bV9Db21wdXRlclN5c3RlbScpIHsgcmV0dXJuIChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fYSAnTmFtZScpKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFRoZSBJbnN0YW5jZUlEIG9mIHRoZSBuZXdlc3QgbWlncmF0aW9uIGpvYiAoTXN2bV9NaWdyYXRpb25Kb2IpIG9mIHRoaXMgVk0gc3VibWl0dGVkIGF0IG9yIGFmdGVyICRmbl9BZnRlciwgb3IgJG51bGwuICRmbl9BZnRlciBpcyB0aGUgc3RlcCdzCiMgc3RhcnRpbmdBdCwgd2hpY2ggdGhlIGpvdXJuYWwgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgd2FzIHN0YXJ0ZWQsIHNvIGEgam9iIGZvdW5kIGhlcmUgaXMgdGhlIHN0ZXAncyBvd24gKHRoZSBjb250cmFjdCdzIGxvc3QtSUQgcnVsZSkuCiMgSHlwZXItViBnaXZlcyBUaW1lU3VibWl0dGVkIGluIHdob2xlIHNlY29uZHMgKGEgam9iIHN1Ym1pdHRlZCAwLjQgcyBhZnRlciBzdGFydGluZ0F0IHNob3dzIHRoZSBzZWNvbmQgYmVmb3JlIGl0KSwgc28gdGhlIHR3byBhcmUKIyBjb21wYXJlZCB0byB0aGUgc2Vjb25kLiBBIHN0ZXAgdXNlcyBpdCBpbiBpdHMgRmluZC1TdGVwIGZ1bmN0aW9uOyB0aGUgcnVubmVyIHRoZW4gd2F0Y2hlcyB0aGUgam9iIGJ5IHRoYXQgSUQgYW5kIG5ldmVyIHN0YXJ0cyBhIHNlY29uZCBvbmUuCmZ1bmN0aW9uIEZpbmQtTWlncmF0aW9uSm9iKFtzdHJpbmddJGZuX1ZtSWQsICRmbl9BZnRlcikgewogICAgJGZuX3NpbmNlID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0FmdGVyCiAgICAkZm5fd2FudCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX3NpbmNlIC1vciAkZm5fd2FudCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zaW5jZSA9ICRmbl9zaW5jZS5BZGRUaWNrcygtKCRmbl9zaW5jZS5UaWNrcyAlIFtUaW1lU3Bhbl06OlRpY2tzUGVyU2Vjb25kKSkKICAgICRmbl9iZXN0ID0gJG51bGwKICAgICRmbl9iZXN0QXQgPSBbZGF0ZXRpbWVdOjpNaW5WYWx1ZQogICAgZm9yZWFjaCAoJGZuX2ogaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9NaWdyYXRpb25Kb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX2F0ID0gR2V0LVByb3AgJGZuX2ogJ1RpbWVTdWJtaXR0ZWQnCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYXQpIHsgY29udGludWUgfQogICAgICAgICRmbl9hdCA9IChbZGF0ZXRpbWVdJGZuX2F0KS5Ub1VuaXZlcnNhbFRpbWUoKQogICAgICAgIGlmICgkZm5fYXQgLWx0ICRmbl9zaW5jZSAtb3IgJGZuX2F0IC1sZSAkZm5fYmVzdEF0KSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKEdldC1NaWdyYXRpb25Kb2JWbSAkZm5faikgLW5lICRmbl93YW50KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYmVzdCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICRmbl9iZXN0QXQgPSAkZm5fYXQKICAgIH0KICAgIHJldHVybiAkZm5fYmVzdAp9CgojIC0tLS0gd2hvIHVzZXMgd2hpY2ggZmlsZSwgYW5kIHRoZSBvbmx5IGZ1bmN0aW9ucyB0aGF0IGRlbGV0ZSBvbmUgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNykgLS0tLQojIFRydWUgd2hlbiB0aGUgcGF0aCwgb3IgYW55IGZvbGRlciBhYm92ZSBpdCB0aGF0IGV4aXN0cywgaXMgYSBsaW5rOiBhIG1vdW50IHBvaW50LCBhIGp1bmN0aW9uLCBhIHN5bWJvbGljIGxpbmsuIEV2ZXJ5IGNsdXN0ZXIgc2hhcmVkCiMgdm9sdW1lIGlzIG9uZSAoQzpcQ2x1c3RlclN0b3JhZ2VcVm9sdW1lTiksIHNvIG5vdGhpbmcgaXMgZGVsZXRlZCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1SZXBhcnNlVW5kZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgJGZuX3BhcnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9wYXJ0cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fcGFydHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFkZC1Vc2VkUGF0aCgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpKSB7IHJldHVybiB9CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX0Z1LlJvb3RzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7ICRmbl9GdS5Sb290c1skZm5fa2V5XSA9IFtwc2N1c3RvbW9iamVjdF1AeyBwYXRoID0gJGZuX1BhdGg7IGtpbmQgPSAkZm5fS2luZDsgb3duZXIgPSAkZm5fT3duZXIgfSB9Cn0KIyBFdmVyeSBmb2xkZXIgYW5kIGZpbGUgdGhhdCBhIHJlZ2lzdGVyZWQgb3IgcGxhbm5lZCBWTSwgb3Igb25lIG9mIGl0cyBjaGVja3BvaW50cywgdXNlcywgYW5kIHRoZSBJRHMgb2YgdGhvc2UgVk1zIGFuZAojIGNoZWNrcG9pbnRzOiB7Um9vdHMsIElkcywgRGlza30uIERpc2sgaXMgR2V0LURpc2tVc2UgKGV2ZXJ5IGNoYWluLCBEVkQgYW5kIHRoZSBwYXJlbnRzIHVuYXR0YWNoZWQgZGlza3MgbmFtZSkuCmZ1bmN0aW9uIEdldC1WbUZpbGVVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fZnUgPSBAeyBSb290cyA9IEB7fTsgSWRzID0gQHt9OyBEaXNrID0gJG51bGwgfQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgICRmbl9mdS5JZHNbJGZuX2lkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl92bSAkZm5fbikgJ3ZtJyAkZm5faWQgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAkZm5fZnUuSWRzWyhDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3MuSWQpXSA9ICR0cnVlCiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fcyAkZm5fbikgJ2NoZWNrcG9pbnQnICRmbl9pZCB9CiAgICAgICAgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3BjcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fcGxhbklkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9wY3MuTmFtZQogICAgICAgICRmbl9mdS5JZHNbJGZuX3BsYW5JZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fcGNzIC1Bc3NvY2lhdGlvbiBNc3ZtX1NldHRpbmdzRGVmaW5lU3RhdGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcsICdTbmFwc2hvdERhdGFSb290JywgJ1N3YXBGaWxlRGF0YVJvb3QnLCAnTG9nRGF0YVJvb3QnLCAnQ29uZmlndXJhdGlvbkZpbGUnLCAnUmVjb3ZlcnlGaWxlJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3NldCAkZm5fbikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9zZXQgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2hyIGluIEAoJGZuX2QuSG9zdFJlc291cmNlKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChbc3RyaW5nXSRmbl9ocikgJ3BsYW5uZWQnICRmbl9wbGFuSWQgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2Z1LkRpc2sgPSBHZXQtRGlza1VzZSAkZm5fRm9sZGVycwogICAgcmV0dXJuICRmbl9mdQp9CiMgJ2luX3VzZScgb3IgJ3ZoZF9pc19wYXJlbnQnIHdoZW4gYSBWTSwgY2hlY2twb2ludCBvciBkaXNrIGNoYWluIHVzZXMgdGhlIHBhdGggb3IgYW55dGhpbmcgdW5kZXIgaXQ7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVXNlUmVhc29uKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlJyB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LkRpc2suRmlsZXMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3UgaW4gQCgkZm5fRnUuRGlzay5GaWxlc1skZm5fa2V5XSkpIHsKICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdwYXJlbnQnIC1vciBbc3RyaW5nXSRmbl91LmtpbmQgLWVxICdjaGlsZCcpIHsgcmV0dXJuICd2aGRfaXNfcGFyZW50JyB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgcmV0dXJuICdpbl91c2UnCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIGhvc3QncyBWTSBjb3VsZCB1c2UgYSBmb2xkZXIgb3ZlciBTTUIsIG9yIGhhdmUgb25lIG9mIGl0cyBmaWxlcyBvcGVuOiBhIG5vbi1zcGVjaWFsIHNoYXJlIG92ZXIgb3IgdW5kZXIgdGhlIHBhdGgsIG9yIGFuCiMgb3BlbiBmaWxlIHVuZGVyIGl0LCByZWZ1c2VzLiBBIHNlcnZlciB0aGF0IGNhbm5vdCBiZSBhc2tlZCB3aGlsZSBpdCBydW5zIHJlZnVzZXMgYXMgd2VsbC4KZnVuY3Rpb24gR2V0LVNtYkJsb2NrKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIExhbm1hblNlcnZlciAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IHJldHVybiAnJyB9CiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoR2V0LVNtYlNoYXJlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICBpZiAoJGZuX3MuU3BlY2lhbCAtZXEgJHRydWUpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc3AgPSAoW3N0cmluZ10kZm5fcy5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fc3AgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fc3AgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX3NwICsgJ1wnKSAtb3IgJGZuX3NwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fc2hhcmVkX2ZvbGRlcicgfQogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1TbWJPcGVuRmlsZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgJGZuX2ZwID0gKFtzdHJpbmddJGZuX2YuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX2ZwIC1lcSAkZm5fYyAtb3IgJGZuX2ZwLlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgYXMgYSBzZXQgb2YgOC1jaGFyYWN0ZXIgbG93ZXItY2FzZSBoZXggcHJlZml4ZXMgb2YgVk0gSURzLiBUaGUgc2VydmVyIHNlbmRzIG9uZSB0ZXh0IG9mIHByZWZpeGVzIHdpdGggbm8KIyBzZXBhcmF0b3IgKHRoZSBib3VuZCBvbiBhIGpvYidzIHBhcmFtZXRlcnMgaG9sZHMgYWJvdXQgMSw2MDAgb2YgdGhlbSwgbm90IDQwMCBmdWxsIElEcyk7IGFuIGFycmF5IG9mIHByZWZpeGVzIG9yIG9mIGZ1bGwgSURzIGlzIHJlYWQKIyB0aGUgc2FtZSB3YXkuIEEgZmlsZSB3aG9zZSBuYW1lIHN0YXJ0cyB3aXRoIGEgbGlzdGVkIHByZWZpeCBpcyBrZXB0LCBzbyBhIGNvbGxpc2lvbiBvbmx5IGtlZXBzIGEgZmlsZSB0aGF0IGNvdWxkIGhhdmUgYmVlbiBkZWxldGVkLgojICRudWxsIHN0YXlzICRudWxsICh0aGUgc2VydmVyIHNlbnQgbm9uZSk7IGFueXRoaW5nIHRoYXQgaXMgbm90IGhleCBpcyByZWZ1c2VkLCBuZXZlciByZWFkIGFzIGFuIGVtcHR5IGxpc3QuCmZ1bmN0aW9uIENvbnZlcnRUby1SZWdpc3RlcmVkU2V0KCRmbl9JZHMpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX0lkcykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NldCA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkdlbmVyaWMuTGlzdFtzdHJpbmddCiAgICBmb3JlYWNoICgkZm5fZSBpbiBAKCRmbl9JZHMpKSB7CiAgICAgICAgJGZuX3QgPSAoW3N0cmluZ10kZm5fZSkuVHJpbSgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbWF0Y2ggJ15bMC05YS1mXXs4fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXs0fS1bMC05YS1mXXsxMn0kJykgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoMCwgOCkpOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1ub3RtYXRjaCAnXlswLTlhLWZdKyQnIC1vciAoJGZuX3QuTGVuZ3RoICUgOCkgLW5lIDApIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSBsaXN0IG9mIHZpcnR1YWwgbWFjaGluZXMgdGhlIHNlcnZlciBzZW50IGlzIG5vdCB2YWxpZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90Lkxlbmd0aDsgJGZuX2kgKz0gOCkgeyAkZm5fc2V0LkFkZCgkZm5fdC5TdWJzdHJpbmcoJGZuX2ksIDgpKSB9CiAgICB9CiAgICByZXR1cm4gLCgkZm5fc2V0LlRvQXJyYXkoKSkKfQpmdW5jdGlvbiBOZXctRmlsZVZlcmRpY3QoW2Jvb2xdJGZuX09rLCBbc3RyaW5nXSRmbl9SZWFzb24pIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBvayA9ICRmbl9PazsgcmVhc29uID0gJGZuX1JlYXNvbiB9IH0KIyBXaGV0aGVyIGEgZmlsZSBsaWVzIHVuZGVyIGEgY29uZmlndXJhdGlvbiwgc25hcHNob3QsIHNtYXJ0IHBhZ2luZyBvciBjaGVja3BvaW50IGxvY2F0aW9uIHRoYXQgSHlwZXItViByZXBvcnRzIGZvciB0aGUgVk0gJGZuX0lkICh0aGUgVk0ncyBvd24gcm9vdHMsCiMgYW5kIGl0cyBjaGVja3BvaW50cycsIHdoaWNoIGFyZSByZWNvcmRlZCB1bmRlciB0aGUgVk0ncyBJRCkuIEZvciB0aGUgSUQgb2YgYSBjaGVja3BvaW50IG9yIGEgcGxhbm5lZCBWTSwgd2hpY2ggbm8gcm9vdCBuYW1lcyBhcyBpdHMgb3duZXIsCiMgYW55IHJlcG9ydGVkIGxvY2F0aW9uIGNvdW50czogdGhhdCBvbmx5IGtlZXBzIG1vcmUuCmZ1bmN0aW9uIFRlc3QtTGl2ZVZtRmlsZSgkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX293bmVkID0gJGZhbHNlCiAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9GdS5Sb290cy5WYWx1ZXMpKSB7IGlmIChbc3RyaW5nXSRmbl9yLm93bmVyIC1lcSAkZm5fSWQpIHsgJGZuX293bmVkID0gJHRydWUgfSB9CiAgICBmb3JlYWNoICgkZm5fa2V5IGluIEAoJGZuX0Z1LlJvb3RzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9vd25lZCAtYW5kIFtzdHJpbmddJGZuX0Z1LlJvb3RzWyRmbl9rZXldLm93bmVyIC1uZSAkZm5fSWQpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX2tleSAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fa2V5ICsgJ1wnKSkgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CiMgV2hldGhlciBvbmUgZmlsZSBtYXkgYmUgZGVsZXRlZCwgYW5kIHdoeSBub3QuICRmbl9SZWdpc3RlcmVkSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzICgkbnVsbCB3aGVuIGl0IGRpZCBub3Qgc2VuZCBvbmU6CiMgdGhlIGZpbGVzIG5hbWVkIGJ5IGEgR1VJRCBhcmUgdGhlbiByZWZ1c2VkKS4gVGhlIHVzZSBpcyByZWFkIGFnYWluIGhlcmUsIGF0IHRoZSBtb21lbnQgb2YgYXNraW5nLgpmdW5jdGlvbiBHZXQtRmlsZVZlcmRpY3QoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgIGlmIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fUGF0aCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2Nzdl9kZWxldGVfcmVmdXNlZCcpIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZuX1BhdGggJHRydWUpIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3BhdGhfcmVmdXNlZCcpIH0KICAgICRmbl9leHQgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJGZuX1BhdGgpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2J5R3VpZCA9IEAoJy52bWN4JywgJy52bXJzJywgJy52bWdzJywgJy52c3YnLCAnLmJpbicpIC1jb250YWlucyAkZm5fZXh0CiAgICBpZiAoLW5vdCAkZm5fYnlHdWlkIC1hbmQgQCgnLnZoZCcsICcudmhkeCcsICcuYXZoZCcsICcuYXZoZHgnLCAnLmlzbycpIC1ub3Rjb250YWlucyAkZm5fZXh0KSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICMgdGhlIGZpbGUncyBvd24gZm9sZGVyIGlzIHJlYWQgdG9vOiBhIGNoaWxkIGRpc2sgbmV4dCB0byBpdHMgcGFyZW50IGlzIHRoZSB1c3VhbCBjYXNlLCBhbmQgaXQgbWF5IGJlIGF0dGFjaGVkIG5vd2hlcmUKICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQChbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9QYXRoKSkKICAgICRmbl91c2UgPSBHZXQtVXNlUmVhc29uICRmbl9mdSAkZm5fUGF0aAogICAgaWYgKCRmbl91c2UgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fdXNlKSB9CiAgICBpZiAoJGZuX2J5R3VpZCkgewogICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX1JlZ2lzdGVyZWRJZHMgLW9yIC1ub3QgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGZuX1BhdGgpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAgICAgJGZuX2lkID0gJGZuX2cuVG9TdHJpbmcoKQogICAgICAgICRmbl9wcmVmaXhlcyA9IENvbnZlcnRUby1SZWdpc3RlcmVkU2V0ICRmbl9SZWdpc3RlcmVkSWRzCiAgICAgICAgaWYgKCRmbl9mdS5JZHMuQ29udGFpbnNLZXkoJGZuX2lkKSkgewogICAgICAgICAgICAjIEEgVk0gb3IgY2hlY2twb2ludCB0aGlzIGhvc3Qga25vd3M6IG9ubHkgaXRzIG93biBsaXZlIGZpbGVzIGFyZSBrZXB0LCB0aG9zZSB1bmRlciBhIGxvY2F0aW9uIEh5cGVyLVYgcmVwb3J0cyBmb3IgaXQuIEEgY29weSB3aXRoCiAgICAgICAgICAgICMgaXRzIElEIGluIGEgbmFtZSBlbHNld2hlcmUgKGEgc3RhZ2VkIGV4cG9ydCkgaXMgbm90IHRoZSBWTSdzIGZpbGUuCiAgICAgICAgICAgIGlmIChUZXN0LUxpdmVWbUZpbGUgJGZuX2Z1ICRmbl9QYXRoICRmbl9pZCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgICAgICB9IGVsc2VpZiAoJGZuX3ByZWZpeGVzIC1jb250YWlucyAkZm5faWQuU3Vic3RyaW5nKDAsIDgpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgfQogICAgJGZuX3NtYiA9IEdldC1TbWJCbG9jayAkZm5fUGF0aAogICAgaWYgKCRmbl9zbWIgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAkZm5fc21iKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIFRoZSBvbmUgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZSBvZiBhIFZNLCBhIGRpc2sgb3IgYSBsZWZ0b3ZlcjogdGhlIGNoZWNrcyBhYm92ZSwgdGhlbiB0aGUgZGVsZXRlLiB7b2ssIHJlYXNvbn07IGEgZmlsZSB0aGF0CiMgaXMgbm90IHRoZXJlIGlzIHtmYWxzZSwgbWlzc2luZ30uCmZ1bmN0aW9uIFJlbW92ZS1GaWxlU2FmZWx5KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICAkZm5fdiA9IEdldC1GaWxlVmVyZGljdCAkZm5fUGF0aCAkZm5fUmVnaXN0ZXJlZElkcwogICAgaWYgKC1ub3QgJGZuX3Yub2spIHsgcmV0dXJuICRmbl92IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ21pc3NpbmcnKSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX1BhdGgpIH0gY2F0Y2ggeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2ZhaWxlZCcpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgQW4gZW1wdHkgZm9sZGVyIGdvZXMsIGFuZCBub3RoaW5nIGVsc2U6IG5vdCBhIGRyaXZlIHJvb3QsIG5vdCB0aHJvdWdoIGEgbGluaywgbm90IG9uZSB0aGUgcGF0aCBydWxlcyByZWZ1c2UuCmZ1bmN0aW9uIFJlbW92ZS1Gb2xkZXJJZkVtcHR5KFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpIC1vciAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKS5MZW5ndGggLWxlIDIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9Gb2xkZXIpIC1vciAoR2V0LVBhdGhSZWFzb24gJGZuX0ZvbGRlciAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9Gb2xkZXIsICRmYWxzZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgVGhlIG90aGVyIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGU6IEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVxIeXBlclYgYW5kIG5vdGhpbmcgZWxzZSAoaG9zdHJ1bidzCiMgUmVtb3ZlLUhvc3RSdW5GaWxlKTogdGhlIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eS4gSXQgbmV2ZXIgZm9sbG93cyBhIGxpbmsuCmZ1bmN0aW9uIFJlbW92ZS1Pd25GaWxlKFtzdHJpbmddJGZuX1BhdGgpIHsgcmV0dXJuIChSZW1vdmUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX1BhdGgpIH0KIyBFdmVyeSBmaWxlIHVuZGVyIGEgZm9sZGVyLCBhdCBtb3N0IGVpZ2h0IGxldmVscyBhbmQgMiwwMDAgZmlsZXMgZGVlcCAoYSBsZWZ0b3ZlcidzIG9yIGFuIGFycml2aW5nIFZNJ3MgZm9sZGVyLCBuZXZlciBhIHdob2xlIHZvbHVtZSkuCmZ1bmN0aW9uIEdldC1UcmVlRmlsZXMoW3N0cmluZ10kZm5fRGlyLCAkZm5fQWNjLCBbaW50XSRmbl9EZXB0aCkgewogICAgaWYgKCRmbl9EZXB0aCAtZ3QgOCAtb3IgJGZuX0FjYy5Db3VudCAtZ3QgMjAwMCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXRGaWxlcygkZm5fRGlyKSkgeyBbdm9pZF0kZm5fQWNjLkFkZCgkZm5fZikgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRGlyKSkgeyBHZXQtVHJlZUZpbGVzICRmbl9kICRmbl9BY2MgKCRmbl9EZXB0aCArIDEpIH0KfQojIFRoZSBieXRlcyBvZiB0aGUgZmlsZXMgdW5kZXIgYSBmb2xkZXIgKEdldC1UcmVlRmlsZXMnIGJvdW5kcykuCmZ1bmN0aW9uIEdldC1Gb2xkZXJCeXRlcyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZmlsZXMgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIEdldC1UcmVlRmlsZXMgJGZuX1BhdGggJGZuX2ZpbGVzIDAKICAgICRmbl9zdW0gPSBbbG9uZ10wCiAgICBmb3JlYWNoICgkZm5fZiBpbiAkZm5fZmlsZXMpIHsgJGZuX3N1bSArPSAoW1N5c3RlbS5JTy5GaWxlSW5mb10kZm5fZikuTGVuZ3RoIH0KICAgIHJldHVybiAkZm5fc3VtCn0KIyBUaGUgd2hvbGUgam91cm5hbCBrZXksIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtT3BSZWdpc3RyeSB7IFJlbW92ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgfQoKIyAtLS0tIHRoZSBydW5uZXIncyBmb2xkZXIsIGZpbGVzIGFuZCB0YXNrIChBRFItMDA5OSBzZWN0aW9uIDFiLjUpIC0tLS0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlciB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckFjbFRleHQgeyByZXR1cm4gKEdldC1Ib3N0UnVuQWNsVGV4dCkgfQpmdW5jdGlvbiBHZXQtUnVubmVyVGFza05hbWUgeyByZXR1cm4gJ0Vhc3lSTU0gSHlwZXItViBydW5uZXInIH0KZnVuY3Rpb24gR2V0LVJ1bm5lckZvbGRlclN0YXRlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdIeXBlclYnKSB9CmZ1bmN0aW9uIE5ldy1SdW5uZXJGb2xkZXIgeyBOZXctSG9zdFJ1bkZvbGRlciAnSHlwZXJWJyB9CmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7IFdyaXRlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9OYW1lICRmbl9UZXh0ICRmbl9TaGEgfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uIChob3N0cnVuJ3MgR2V0LUhvc3RSdW5Db21tYW5kKTogdGhlIHJ1bm5lciBmaWxlIGh2cnVuLTxzaGE4Pi5wczEsIGNoZWNrZWQgaW5saW5lLgpmdW5jdGlvbiBHZXQtUnVubmVyQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1NoYSwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICByZXR1cm4gKEdldC1Ib3N0UnVuQ29tbWFuZCAkZm5fRm9sZGVyICgnaHZydW4tJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fU2hhICRmbl9QcmVmaXggJ0h2UnVuU2hhJykKfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KZnVuY3Rpb24gUmVnaXN0ZXItT3BUYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsIFtib29sXSRmbl9BdFN0YXJ0dXApIHsKICAgICRmbl90cmlnZ2VycyA9IEAoKQogICAgaWYgKCRmbl9BdFN0YXJ0dXApIHsgJGZuX3RyaWdnZXJzID0gQChOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cCkgfQogICAgUmVnaXN0ZXItSG9zdFJ1blRhc2sgJGZuX05hbWUgJGZuX0NvbW1hbmQgJGZuX3RyaWdnZXJzICRmYWxzZQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcnVubmVyJ3MgbXV0ZXguCmZ1bmN0aW9uIFRlc3QtT3BSdW5uZXJSdW5uaW5nIHsgcmV0dXJuIChUZXN0LUhvc3RSdW5SdW5uaW5nICdIeXBlclYnKSB9CiMgTWFrZXMgdGhlIHJ1bm5lciByZWFkeTogdGhlIGZvbGRlciwgdGhlIHBpbm5lZCBydW5uZXIgZmlsZSBhbmQgdGhlIHN0ZXBzIGZpbGUsIGFuZCB0aGUgdGFzay4gUmV0dXJucyAnJyB3aGVuIGl0IGlzLCBlbHNlIHRoZQojIHJlYXNvbiB0aGUgcnVubmVyIGNhbm5vdCBiZSB1c2VkOiBhbGxfc2lnbmVkLCBmb2xkZXJfYWNsLCBmaWxlc19jaGFuZ2VkIG9yIG5vdF9hcm1lZC4gSXQgbmV2ZXIgc3RhcnRzIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEluc3RhbGwtT3BSdW5uZXIoW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgcmV0dXJuICdhbGxfc2lnbmVkJyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSAtb3IgKCRmbl9TdGVwc1RleHQgLW5lICcnIC1hbmQgKEdldC1TaGEyNTZUZXh0ICRmbl9TdGVwc1RleHQpIC1uZSAkZm5fU3RlcHNTaGEpKSB7IHJldHVybiAnZmlsZXNfY2hhbmdlZCcgfQogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICAgICBpZiAoJGZuX3N0YXRlIC1lcSAnbWlzc2luZycpIHsgTmV3LVJ1bm5lckZvbGRlcjsgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlIH0KICAgICAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHJldHVybiAnZm9sZGVyX2FjbCcgfQogICAgICAgIFdyaXRlLVJ1bm5lckZpbGUgKCdodnJ1bi0nICsgJGZuX1J1blNoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEKICAgICAgICBpZiAoJGZuX1N0ZXBzVGV4dCAtbmUgJycpIHsgV3JpdGUtUnVubmVyRmlsZSAoJGZuX1N0ZXBzUHJlZml4ICsgJy1zdGVwcy0nICsgJGZuX1N0ZXBzU2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScpICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhIH0KICAgICAgICBSZWdpc3Rlci1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkgKEdldC1SdW5uZXJDb21tYW5kIChHZXQtUnVubmVyRm9sZGVyKSAkZm5fUnVuU2hhICcnKSAkdHJ1ZQogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FybWVkJyB9CiAgICByZXR1cm4gJycKfQojIFJ1bnMgdGhlIHJ1bm5lciB0YXNrIG5vdy4gVGhlIHJ1bm5lciBleGl0cyBhdCBvbmNlIHdoZW4gYW5vdGhlciBwcm9jZXNzIGhvbGRzIGl0cyBtdXRleC4KZnVuY3Rpb24gU3RhcnQtT3BSdW5uZXIgewogICAgdHJ5IHsgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1SdW5uZXJUYXNrTmFtZSkgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICR0cnVlCn0KIyBXYWl0cyB1cCB0byAkZm5fU2Vjb25kcyBmb3IgdGhlIHJ1bm5lciB0byBhY2tub3dsZWRnZSBhbiBlbnRyeSAoaXQgc2V0cyBhY2tBdCk7IHRydWUgd2hlbiBpdCBkaWQuIEEgcnVubmVyIHRoYXQgaXMgZmluaXNoaW5nIGFzIHRoZSBlbnRyeQojIGlzIG1hZGUgZG9lcyBub3Qgc2VlIGl0LCBzbyB3aGlsZSBub25lIHJ1bnMgdGhlIHRhc2sgaXMgc3RhcnRlZCBhZ2Fpbi4KZnVuY3Rpb24gV2FpdC1PcEFjayhbc3RyaW5nXSRmbl9PcElkLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkZm5fU2Vjb25kcykKICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl91bnRpbCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fbmV4dCkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpKSB7ICRudWxsID0gU3RhcnQtT3BSdW5uZXIgfQogICAgICAgICAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICAgICAgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgMjUwCiAgICB9Cn0KIyBUaGUgc3RhcnQgaGFuZHNoYWtlIGFmdGVyIHRoZSBqb3VybmFsIGVudHJ5IGV4aXN0cyAoY29udHJhY3QgNi40KTogYXJtIHRoZSBydW5uZXIsIHN0YXJ0IGl0LCB3YWl0IDE1IHNlY29uZHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gV2hlbiBpdCBuZXZlciBjb21lcyBhbmQgdGhlIHJ1bm5lciBpcyBub3QgcnVubmluZywgdGhlIHNjcmlwdCByZW1vdmVzIGl0cyBvd24gbmV2ZXItYWNrbm93bGVkZ2VkIGVudHJ5IGFuZCBob2xkCiMgYW5kIHNheXMgc28uIFJldHVybnMgJycgd2hlbiB0aGUgb3BlcmF0aW9uIGlzIHN0YXJ0ZWQsIGVsc2UgdGhlIHJlYXNvbiAobm90aGluZyB3YXMgc3RhcnRlZCkuCmZ1bmN0aW9uIFN0YXJ0LU9wV2l0aFJ1bm5lcihbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fd2h5ID0gSW5zdGFsbC1PcFJ1bm5lciAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgaWYgKC1ub3QgKFN0YXJ0LU9wUnVubmVyKSkgeyAkZm5fd2h5ID0gJ25vdF9hcm1lZCcgfSBlbHNlaWYgKFdhaXQtT3BBY2sgJGZuX09wSWQgMTUpIHsgcmV0dXJuICcnIH0gZWxzZSB7ICRmbl93aHkgPSAnbm9fYWNrJyB9CiAgICB9CiAgICAkZm5fbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICcnIH0KICAgICAgICBpZiAoVGVzdC1PcFJ1bm5lclJ1bm5pbmcpIHsgcmV0dXJuICcnIH0KICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKQogICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAkZm5fT3BJZAogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQogICAgcmV0dXJuICRmbl93aHkKfQojIFRoZSBzdGFydCBib2R5IG9mIGV2ZXJ5IG9wZXJhdGlvbi1zdGFydGluZyBhY3Rpb24gKGNvbnRyYWN0IDYuNCBhbmQgNy4xKSwgc28gbm8gcGFja2FnZSBjb3BpZXMgaXQuIENhbGwgaXQgd2l0aCBwb3NpdGlvbmFsIGFyZ3VtZW50czoKIyAgIFdyaXRlLVJlc3VsdCAkdHJ1ZSAoU3RhcnQtSHZPcGVyYXRpb24gJ2NyZWF0ZScgJ3ZtX2NyZWF0ZScgKEdldC1UZXh0ICRwICdvcElkJykgKEdldC1Qcm9wICRwICdfaG9sZCcpICRudWxsIEAoJ2Rpc2snLCAndm0nKSAkZm5fcGFyYW1zICRmbl9zdGVwcyAnTm90aGluZyBoYXMgYmVlbiBjcmVhdGVkIHlldC4nICRmbl9IdlJ1blRleHQgJGZuX0h2UnVuU2hhICRmbl9IdlN0ZXBzUHJlZml4ICRmbl9IdlN0ZXBzVGV4dCAkZm5fSHZTdGVwc1NoYSkgJG51bGwgJG51bGwKIyAkZm5fVm0gaXMgdGhlIFZNIG9iamVjdCB0aGUgb3BlcmF0aW9uIG5hbWVzLCBvciAkbnVsbC4gJGZuX1N0ZXBzIGlzIGEgbGlzdCBvZiB7bmFtZSwgdGl0bGUsIHdyaXRpbmcsIGF0b21pYywgb25GYWlsLCByb2xsYmFja30uIFRoZSBib2R5IGhhcwojIGRvbmUgaXRzIGNoZWNrcyAoc3BhY2UsIG5hbWVzLCBidXN5KSBiZWZvcmUgdGhpcyBjYWxsIGFuZCByZWZ1c2VzIHdpdGggYSBjb2RlIG9mIHRoZSBjb250cmFjdCdzIDcuMSBsaXN0LCBzbyB0aGUgcmVjb3JkIHNldHRsZXMgIm5vdAojIHN0YXJ0ZWQiLiBUaGUgYm9keSBwYXNzZXMgdGhlIHJlcXVlc3QncyBvcElkIGFuZCBfaG9sZCAoYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwKS4gVGhpcyBmdW5jdGlvbiB3cml0ZXMgdGhlIGhvbGQgYW5kIHRoZW4gdGhlIGVudHJ5LCBhcm1zIGFuZCBzdGFydHMgdGhlIHJ1bm5lciBhbmQgd2FpdHMgZm9yIGl0cwojIGFja25vd2xlZGdlbWVudC4gVGhlIHNhbWUgb3BJZCBhIHNlY29uZCB0aW1lIGNoYW5nZXMgbm90aGluZyBhbmQgYW5zd2VycyBhbHJlYWR5U3RhcnRlZC4gSXQgcmV0dXJucyB0aGUgc3RhcnQgcmVzdWx0CiMge29wSWQsIGpvYklkLCBzdGF0ZSwgcmV2aXNpb24sIGVwb2NoLCBhbHJlYWR5U3RhcnRlZH07IHRoZSBydW5uZXIgc3RhcnRzIHRoZSBWTU1TIGpvYiwgc28gam9iSWQgaXMgbnVsbCBoZXJlLgpmdW5jdGlvbiBTdGFydC1Idk9wZXJhdGlvbihbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9BY3Rpb24sIFtzdHJpbmddJGZuX09wSWRUZXh0LCAkZm5fTGltaXRzLCAkZm5fVm0sIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU2FmZVRleHQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9vcElkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9PcElkVGV4dAogICAgaWYgKCRmbl9vcElkIC1lcSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIHJlcXVlc3QgZG9lcyBub3QgY2FycnkgdGhlIG9wZXJhdGlvbicncyBJRC4nIH0KICAgICRmbl92bUlkID0gJycKICAgICRmbl92bU5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fVm0pIHsgJGZuX3ZtSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkOyAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZSB9CiAgICAkZm5fbWFkZSA9IE5ldy1PcEpvdXJuYWwgJGZuX29wSWQgJGZuX0tpbmQgJGZuX0FjdGlvbiAkZm5fdm1JZCAkZm5fdm1OYW1lICRmbl9QYXJ0cyAkZm5fUGFyYW1zICRmbl9TdGVwcyAkZm5fU3RlcHNTaGEgJGZuX1J1blNoYSAkZm5fTGltaXRzICRmbl9TYWZlVGV4dAogICAgJGZuX2FnYWluID0gKC1ub3QgJGZuX21hZGUuY3JlYXRlZCkKICAgIGlmICgtbm90ICRmbl9hZ2FpbikgewogICAgICAgICRmbl93aHkgPSBTdGFydC1PcFdpdGhSdW5uZXIgJGZuX29wSWQgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdydW5uZXJfdW5hdmFpbGFibGUnICgnVGhlIEh5cGVyLVYgcnVubmVyIGNvdWxkIG5vdCBiZSBzdGFydGVkIG9uIHRoaXMgY29tcHV0ZXIgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIHN0YXJ0ZWQuJykgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX29wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgJGZuX2UgPSAkZm5fbWFkZS5lbnRyeSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBvcElkID0gJGZuX29wSWQKICAgICAgICBqb2JJZCA9ICRudWxsCiAgICAgICAgc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgICAgIHJldmlzaW9uID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ3JldmlzaW9uJykKICAgICAgICBlcG9jaCA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdlcG9jaCcpCiAgICAgICAgYWxyZWFkeVN0YXJ0ZWQgPSAkZm5fYWdhaW4KICAgIH0KfQojIFdoYXQgdGhlIHJ1bm5lciBsb29rcyBsaWtlIG5vdywgZm9yIG9wX3N0YXR1cyBhbmQgcnVubmVyX3JlcGFpcjoge2FybWVkLCBmb2xkZXJPaywgdGFza1ByZXNlbnQsIHRhc2tFbmFibGVkLCBmaWxlc09rLCBydW5uaW5nLCBwaWQsCiMgaHZydW5TaGEsIGpvdXJuYWxWZXJzaW9uLCByZWFzb259LiAkZm5fT3BlbiBpcyB3aGV0aGVyIGFuIGVudHJ5IGlzIHdhaXRpbmcgZm9yIHRoZSBydW5uZXIuCmZ1bmN0aW9uIEdldC1PcFJ1bm5lclN0YXRlKFtib29sXSRmbl9PcGVuKSB7CiAgICAkZm5fZm9sZGVyID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgKEdldC1SdW5uZXJUYXNrTmFtZSkKICAgICRmbl9wcmVzZW50ID0gKCRudWxsIC1uZSAkZm5fdGFzaykKICAgICRmbl9lbmFibGVkID0gKCRmbl9wcmVzZW50IC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUpCiAgICAkZm5fc2hhID0gJG51bGwKICAgICRmbl9maWxlc09rID0gJGZhbHNlCiAgICBpZiAoJGZuX3ByZXNlbnQgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxKSB7CiAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaChbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzLCAiSHZSdW5TaGE9JyhbMC05YS1mXXs2NH0pJyIpCiAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgJGZuX3NoYSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZQogICAgICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoR2V0LVJ1bm5lckZvbGRlcikgKCdodnJ1bi0nICsgJGZuX3NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpCiAgICAgICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9maWxlIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgICAgICAgICAkZm5fZmlsZXNPayA9ICgoR2V0LVNoYTI1NlRleHQgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9maWxlLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpKSkgLWVxICRmbl9zaGEpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fcnVubmluZyA9IFRlc3QtT3BSdW5uZXJSdW5uaW5nCiAgICAkZm5faW5mbyA9ICRudWxsCiAgICB0cnkgeyAkZm5faW5mbyA9IFJlYWQtT3BKc29uICcnICdSdW5uZXInIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9wcm9jSWQgPSAkbnVsbAogICAgaWYgKCRmbl9ydW5uaW5nIC1hbmQgJG51bGwgLW5lICRmbl9pbmZvKSB7ICRmbl9wcm9jSWQgPSBHZXQtUHJvcCAkZm5faW5mbyAncGlkJyB9CiAgICAkZm5fcmVhc29uID0gJG51bGwKICAgIGlmICgkZm5fZm9sZGVyIC1lcSAnYWNsJykgeyAkZm5fcmVhc29uID0gJ2ZvbGRlcl9hY2wnIH0KICAgIGVsc2VpZiAoJGZuX2ZvbGRlciAtZXEgJ21pc3NpbmcnIC1vciAtbm90ICRmbl9wcmVzZW50KSB7ICRmbl9yZWFzb24gPSAnbm90X2FybWVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2VuYWJsZWQpIHsgJGZuX3JlYXNvbiA9ICd0YXNrX2Rpc2FibGVkJyB9CiAgICBlbHNlaWYgKC1ub3QgJGZuX2ZpbGVzT2spIHsgJGZuX3JlYXNvbiA9ICdmaWxlc19jaGFuZ2VkJyB9CiAgICBlbHNlaWYgKCRmbl9PcGVuIC1hbmQgLW5vdCAkZm5fcnVubmluZykgeyAkZm5fcmVhc29uID0gJ3J1bm5lcl9kZWFkJyB9CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyAkZm5fcmVhc29uID0gJ2FsbF9zaWduZWQnIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGFybWVkID0gKCRmbl9mb2xkZXIgLW5lICdtaXNzaW5nJyAtYW5kICRmbl9wcmVzZW50KQogICAgICAgIGZvbGRlck9rID0gKCRmbl9mb2xkZXIgLWVxICdvaycpCiAgICAgICAgdGFza1ByZXNlbnQgPSAkZm5fcHJlc2VudAogICAgICAgIHRhc2tFbmFibGVkID0gJGZuX2VuYWJsZWQKICAgICAgICBmaWxlc09rID0gJGZuX2ZpbGVzT2sKICAgICAgICBydW5uaW5nID0gJGZuX3J1bm5pbmcKICAgICAgICBwaWQgPSAkZm5fcHJvY0lkCiAgICAgICAgaHZydW5TaGEgPSAkZm5fc2hhCiAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgcmVhc29uID0gJGZuX3JlYXNvbgogICAgfQp9CgojIFdoYXQgYSBndWVzdCB3cml0ZXMgaXMgdW50cnVzdGVkIChBRFItMDEwNCk6IHRleHQgZnJvbSBhIGd1ZXN0IGlzIGN1dCBhbmQgc3RyaXBwZWQsIGFuZCB0aGUgT1MgaGludCBpcyBhIGhpbnQgb25seS4KIyBUZXh0IHRoYXQgY2FtZSBmcm9tIGEgZ3Vlc3Qgb3IgZnJvbSBIeXBlci1WJ3Mgb3duIHdvcmRzOiBhdCBtb3N0ICRmbl9NYXggY2hhcmFjdGVycywgbm8gY29udHJvbCBjaGFyYWN0ZXJzLgpmdW5jdGlvbiBDb252ZXJ0VG8tR3Vlc3RUZXh0KCRmbl92LCBbaW50XSRmbl9NYXgpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgICRmbl9zYiA9IE5ldy1PYmplY3QgU3lzdGVtLlRleHQuU3RyaW5nQnVpbGRlcgogICAgZm9yZWFjaCAoJGZuX2NoIGluIChbc3RyaW5nXSRmbl92KS5Ub0NoYXJBcnJheSgpKSB7CiAgICAgICAgaWYgKFtjaGFyXTo6SXNDb250cm9sKCRmbl9jaCkgLW9yIFtjaGFyXTo6SXNTdXJyb2dhdGUoJGZuX2NoKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9zYi5MZW5ndGggLWdlICRmbl9NYXgpIHsgYnJlYWsgfQogICAgICAgIFt2b2lkXSRmbl9zYi5BcHBlbmQoJGZuX2NoKQogICAgfQogICAgcmV0dXJuICRmbl9zYi5Ub1N0cmluZygpLlRyaW0oKQp9CgojIFRoZSBndWVzdCdzIGtleS12YWx1ZSBpdGVtcyBhcyB7Q29udGFjdCwgSW50cmluc2ljLCBHdWVzdH06IG5hbWVzIHRvIGRhdGEsIGF0IG1vc3QgNjQgaXRlbXMgZWFjaCwgZWFjaCB2YWx1ZSBjdXQgYXQgMjU2CiMgY2hhcmFjdGVycy4gQ29udGFjdCBpcyB0cnVlIG9ubHkgd2hlbiB0aGUgS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UgaW50ZWdyYXRpb24gc2VydmljZSBpcyBPSzsgb3RoZXJ3aXNlIGJvdGggbGlzdHMgYXJlIGVtcHR5LgpmdW5jdGlvbiBHZXQtR3Vlc3RLdnAoJGZuX1ZtKSB7CiAgICAkZm5fb3V0ID0gQHsgQ29udGFjdCA9ICRmYWxzZTsgSW50cmluc2ljID0gQHt9OyBHdWVzdCA9IEB7fSB9CiAgICAkZm5fc3ZjID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkgLWNlcSAnS2V5LVZhbHVlIFBhaXIgRXhjaGFuZ2UnIH0pCiAgICBpZiAoJGZuX3N2Yy5Db3VudCAtbmUgMSAtb3IgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fc3ZjWzBdLlByaW1hcnlPcGVyYXRpb25hbFN0YXR1cykgLW5lICdvaycpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX25zID0gJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInCiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkKQogICAgJGZuX2NzID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAkZm5fbnMgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uTmFtZSkuVG9Mb3dlckludmFyaWFudCgpIC1jZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX2t2cCA9IEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX2NzWzBdIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9LdnBFeGNoYW5nZUNvbXBvbmVudCkKICAgIGlmICgkZm5fa3ZwLkNvdW50IC1sdCAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9vdXQuQ29udGFjdCA9ICR0cnVlCiAgICBmb3JlYWNoICgkZm5fcGFpciBpbiBAKEAoJ0d1ZXN0SW50cmluc2ljRXhjaGFuZ2VJdGVtcycsICdJbnRyaW5zaWMnKSwgQCgnR3Vlc3RFeGNoYW5nZUl0ZW1zJywgJ0d1ZXN0JykpKSB7CiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl94bWwgaW4gQCgkZm5fa3ZwWzBdLigkZm5fcGFpclswXSkpKSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3htbCAtb3IgJGZuX2NvdW50IC1nZSA2NCkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAkZm5fZCA9IFt4bWxdKFtzdHJpbmddJGZuX3htbCkKICAgICAgICAgICAgICAgICRmbl9uID0gJycKICAgICAgICAgICAgICAgICRmbl92ID0gJycKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9wcm9wIGluIEAoJGZuX2QuSU5TVEFOQ0UuUFJPUEVSVFkpKSB7CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdOYW1lJykgeyAkZm5fbiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ0RhdGEnKSB7ICRmbl92ID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgfQogICAgICAgICAgICAgICAgaWYgKCRmbl9uIC1uZSAnJyAtYW5kICRmbl9uLkxlbmd0aCAtbGUgMjU1KSB7ICRmbl9vdXRbJGZuX3BhaXJbMV1dWyRmbl9uXSA9IChDb252ZXJ0VG8tR3Vlc3RUZXh0ICRmbl92IDI1NikgfQogICAgICAgICAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9vdXQKfQoKIyB3aW5kb3dzLCBsaW51eCBvciB1bmtub3duOiBhIGhpbnQgZnJvbSB0aGUgZ3Vlc3QncyBvd24gT1MgbmFtZSwgbm90aGluZyBtb3JlLiBPdXQgb2YgY29udGFjdCwgaXQgaXMgdW5rbm93bi4KZnVuY3Rpb24gR2V0LUd1ZXN0T3NIaW50KCRmbl9LdnApIHsKICAgIGlmICgtbm90ICRmbl9LdnAuQ29udGFjdCkgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgICRmbl9uYW1lID0gJycKICAgIGlmICgkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnT1NOYW1lJykpIHsgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9LdnAuSW50cmluc2ljWydPU05hbWUnXSB9CiAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnV2luZG93cycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fS3ZwLkludHJpbnNpYy5Db250YWluc0tleSgnUHJvZHVjdFR5cGUnKSkgeyByZXR1cm4gJ3dpbmRvd3MnIH0KICAgIGlmICgkZm5fbmFtZSAtbmUgJycpIHsgcmV0dXJuICdsaW51eCcgfQogICAgcmV0dXJuICd1bmtub3duJwp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgSHlwZXItViBydW5uZXIgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSwgZG9jcy9ub3Rlcy9oeXBlcnYtc2FmZXR5LWNvbnRyYWN0Lm1kKS4gSXQgcnVucyBvbiB0aGUgaG9zdCwgYXMgU1lTVEVNLCBmcm9tIGEgc2NoZWR1bGVkIHRhc2ssIGFuZAojIGl0IG9ubHkgd2F0Y2hlczogaXQgc3RhcnRzIGEgc3RlcCwgd3JpdGVzIHRoZSBqb2IncyBJRCwgYW5kIHJlYWRzIHRoZSBqb2IgYnkgSUQuIEFueXRoaW5nIHRoYXQgdGFrZXMgdGltZSBydW5zIGluIGEgd29yayB0YXNrLgojCiMgUnVsZXMgaXQga2VlcHMsIGFuZCB0aGUgcHJvb2ZzIHRoYXQgc2hvdyB0aGVtIChzY3JpcHRzL2NpL3Rlc3QtaHlwZXJ2LXJ1bm5lci5wczEpOgojICAgKiBBIGJvb3QgaXMgYW4gaW50ZXJydXB0aW9uLiBUaGUgcnVubmVyIHN0YXJ0cyBub3RoaW5nIGFmdGVyIG9uZS4KIyAgICogQSBydW5uZXIgdGhhdCBmb3VuZCBhbiBlbnRyeSBpdHMgcHJlZGVjZXNzb3IgaGFkIGFja25vd2xlZGdlZCwgYmV0d2VlbiBzdGVwcywgbWFya3MgaXQgaW50ZXJydXB0ZWQgYW5kIHN0YXJ0cyBub3RoaW5nLgojICAgKiBBIGpvYiB0aGF0IHZhbmlzaGVkLCBvciBlbmRlZCB3aGlsZSBubyBydW5uZXIgd2F0Y2hlZCwgaXMgbmV2ZXIgImRvbmUiOiB0aGUgc3RlcCBpcyBpbnRlcnJ1cHRlZC4KIyAgICogQSB3cml0aW5nIHN0ZXAgaXMgZG9uZSBvbmx5IHdoZW4gdGhpcyBydW5uZXIgc2F3IGl0cyBqb2IgYXQgSm9iU3RhdGUgNyB3aXRoIEVycm9yQ29kZSAwLgojICAgKiBUaGUgcnVubmVyIG5ldmVyIGNhbmNlbHMgYSBqb2IsIGFuZCBuZXZlciBtb3ZlcyBhbiBlbnRyeSBvdXQgb2YgaW50ZXJydXB0ZWQ6IG9ubHkgb3BfcmVzdW1lIGFuZCBvcF9yb2xsYmFjayBkby4KIwojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5LiBnZW4uc2ggcHV0cyBodmxpYidzIGZ1bmN0aW9ucyBpbiBmcm9udCBvZiBpdCBhbmQgb25lIGxpbmUgYWZ0ZXIgaXQsIGFuZCB0aGUgd2hvbGUgdGV4dCBpcwojIHBpbm5lZCBieSBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZC4gQ2FsbHMgdG8gdGhlIGZ1bmN0aW9ucyBvZiBhIHN0ZXBzIGZpbGUgZ28gdGhyb3VnaCBJbnZva2UtU3RlcEZ1bmN0aW9uLgojCiMgVGhlIHN0ZXBzIGZpbGUgb2YgYSBwYWNrYWdlICg8cGFja2FnZT4tc3RlcHMtPHNoYTg+LnBzbTEpIGRlZmluZXMsIGZvciBhIHNlcXVlbmNlIG9mIGtpbmQgSyBhbmQgYSBzdGVwIE4gKG5hbWVzIGFzIGluIGNvbnRyYWN0IHNlY3Rpb24gNi42KToKIyAgIEludm9rZS1TdGVwLUstTiAgJEUgJFN0ZXAgICAgIHN0YXJ0cyB0aGUgc3RlcC4gUmV0dXJucyB7c2tpcCwgZG9uZSwgam9iSWQsIGpvYktpbmQsIHdvcmt9OyBhIHJlZnVzYWwgaXMgU3RvcC1XaXRoLgojICAgVGVzdC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgc2F5cyAnZG9uZScsICdydW5uaW5nJywgJ2ZhaWxlZCcgb3IgJ25vdGRvbmUnIHdpdGhvdXQgY2hhbmdpbmcgYW55dGhpbmc6IGl0IGNoZWNrcyB0aGUgZWZmZWN0LgojICAgRmluZC1TdGVwLUstTiAgICAkRSAkU3RlcCAgICAgdGhlIElEIG9mIHRoZSBzdGVwJ3Mgb3duIGpvYiB3aGVuIHRoZSBqb3VybmFsIGxvc3QgaXQgKGEgUmVzdW1lIG9mIGEgc3RlcCB0aGF0IGhhZCBzdGFydGVkIG9uZSksIG9yICRudWxsLgojICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIFRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoYXQgam9iIGJ5IGl0cyBJRCBpbnN0ZWFkIG9mIHN0YXJ0aW5nIHRoZSBzdGVwIGFnYWluIChGaW5kLU1pZ3JhdGlvbkpvYiwgaHZsaWIpLgojICAgR2V0LVByb2dyZXNzLUstTiAkRSAkU3RlcCAgICAgZm9yIGFuIGF3YWl0IHN0ZXA6IHtieXRlcywgdG90YWx9IG9mIHdoYXQgaGFzIGFycml2ZWQgc28gZmFyOyBncm93dGggaXMgcHJvZ3Jlc3MgYW5kIGtlZXBzIHRoZSBob2xkIGxpdmUuCiMgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAge2FsaXZlOiB0cnVlfSBzYXlzIHRoZSB3b3JrIGdvZXMgb24gd2l0aCBub3RoaW5nIG5ldyB0byBjb3VudDogcHJvZ3Jlc3MgbW92ZXMgb25jZSBhIG1pbnV0ZSB0aGVuLgojICAgVW5kby08cm9sbGJhY2s+ICAkRSAkU3RlcCAkSWRzICB3aGF0IGEgc3RlcCdzIHJvbGxiYWNrIG5hbWUgc2F5czsgSWRzIGlzIHRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzLgojICAgV29yay1LLU4gICAgICAgICAkRSAkU3RlcCAgICAgdGhlIGxvbmcgcGFydCwgcnVuIGluIGEgd29yayB0YXNrLiBSZXR1cm5zIGEgaGFzaHRhYmxlIG9mIHJlc3VsdHMuCiMgICBHZXQtU2FmZS1LICAgICAgICRFICAgICAgICAgICB7Y29kZSwgdGV4dH06IHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCwgaW4gcGxhaW4gRW5nbGlzaC4KIwojIEFuIGF3YWl0IHN0ZXAgKGEgc3RlcCBkZWZpbmVkIHdpdGggYXdhaXQsIEFEUi0wMTE1IHNlY3Rpb24gMS4yOiB0aGUgcmVjZWl2ZSBoYWxmIG9mIGEgbW92ZSBiZXR3ZWVuIHR3byBob3N0cykgc3RhcnRzIG5vIGpvYiBhbmQgbm8KIyB3b3JrLiBJdHMgSW52b2tlIGZ1bmN0aW9uIGlzIG9wdGlvbmFsOyB0aGUgcnVubmVyIGFza3MgaXRzIFRlc3QgZnVuY3Rpb24gZXZlcnkgcGFzcyB1bnRpbCBpdCBzYXlzIGRvbmUgKG9yIGZhaWxlZCksIGFuZCByZWFkcyBpdHMKIyBHZXQtUHJvZ3Jlc3MgZnVuY3Rpb24gZm9yIGdyb3d0aC4gTm90aGluZyBlbmRzIHRoZSB3YWl0IGJ1dCBpdHMgZWZmZWN0LCBhIGZhaWx1cmUsIG9wX3BhaXJfZW5kICh0aGUgc2VydmVyJ3MgcmVsZWFzZSwgb3BzL3NyYy9saWIudHh0KSwKIyBhIGJvb3Qgb3IgYSBzdG9wcGVkIHJ1bm5lciAoaW50ZXJydXB0ZWQsIGFzIGZvciBhbnkgc3RlcCkuCgpmdW5jdGlvbiBHZXQtUnVubmVyU2Vjb25kcyB7IHJldHVybiA1IH0KCiMgLS0tLSBjYWxsaW5nIGEgZnVuY3Rpb24gb2YgYSBzdGVwcyBmaWxlIGJ5IG5hbWUgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RlcEZ1bmN0aW9uKFtzdHJpbmddJE5hbWUsICRFLCAkU3RlcCwgJEV4dHJhKSB7CiAgICAkY21kID0gR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRjbWQpIHsgcmV0dXJuICRudWxsIH0KICAgICRvdXQgPSBAKCRjbWQuU2NyaXB0QmxvY2suSW52b2tlKCRFLCAkU3RlcCwgJEV4dHJhKSkKICAgIGlmICgkb3V0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICAkbGFzdCA9ICRvdXRbJG91dC5Db3VudCAtIDFdCiAgICAjIGEgaGFzaHRhYmxlIG9yIGEgc3RyaW5nIGNvbWVzIGJhY2sgd3JhcHBlZDsgYSBbcHNjdXN0b21vYmplY3RdIG11c3Qgc3RheSBhcyBpdCBpcyAoaXRzIEJhc2VPYmplY3QgaGFzIG5vIHByb3BlcnRpZXMpCiAgICBpZiAoJGxhc3QgLWlzIFtTeXN0ZW0uTWFuYWdlbWVudC5BdXRvbWF0aW9uLlBTT2JqZWN0XSkgewogICAgICAgICRiYXNlID0gJGxhc3QucHNvYmplY3QuQmFzZU9iamVjdAogICAgICAgIGlmICgkYmFzZSAtaXNub3QgW1N5c3RlbS5NYW5hZ2VtZW50LkF1dG9tYXRpb24uUFNDdXN0b21PYmplY3RdKSB7IHJldHVybiAkYmFzZSB9CiAgICB9CiAgICByZXR1cm4gJGxhc3QKfQpmdW5jdGlvbiBUZXN0LVN0ZXBGdW5jdGlvbihbc3RyaW5nXSROYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAoR2V0LUNvbW1hbmQgLU5hbWUgJE5hbWUgLUNvbW1hbmRUeXBlIEZ1bmN0aW9uIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkKfQojIHtjb2RlLCBtZXNzYWdlfSBvZiBhbiBleGNlcHRpb24gcmFpc2VkIGJ5IFN0b3AtV2l0aCAoaXQgd3JhcHMgdGhyb3VnaCBJbnZva2UgaW50byBvdGhlciBleGNlcHRpb25zKSwgb3IgYSBnZW5lcmljIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVN0b3BFcnJvcigkRXJyKSB7CiAgICAkdGV4dCA9ICcnCiAgICAkZXggPSAkRXJyLkV4Y2VwdGlvbgogICAgd2hpbGUgKCRudWxsIC1uZSAkZXgpIHsgJHRleHQgKz0gJyAnICsgJGV4Lk1lc3NhZ2U7ICRleCA9ICRleC5Jbm5lckV4Y2VwdGlvbiB9CiAgICAkbSA9IFtyZWdleF06Ok1hdGNoKCR0ZXh0LCAnRUFTWVJNTS1TVE9QOihbYS16XVthLXowLTlfXXswLDM5fSk6KFteIl0qKScpCiAgICBpZiAoJG0uU3VjY2VzcykgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkbS5Hcm91cHNbMV0uVmFsdWU7IG1lc3NhZ2UgPSAkbS5Hcm91cHNbMl0uVmFsdWUuVHJpbSgpIH0gfQogICAgJG1zZyA9IFtzdHJpbmddJEVyci5FeGNlcHRpb24uTWVzc2FnZQogICAgIyBBbiBhZGRyZXNzIGluIGFuIGVycm9yIG9mIGEgY21kbGV0IGlzIG5ldmVyIHNob3duIChhIGRvd25sb2FkJ3Mgc291cmNlIG1heSBjYXJyeSBhIHRva2VuKTogYW55IG9uZSBpcyByZXBsYWNlZCBiZWZvcmUgdGhlIHRleHQgaXMga2VwdC4KICAgICRtc2cgPSBbcmVnZXhdOjpSZXBsYWNlKCRtc2csICcoP2kpXGJbYS16XVthLXowLTkrLi1dezEsOX06Ly9cUysnLCAnKGFkZHJlc3MgaGlkZGVuKScpCiAgICBpZiAoJG1zZy5MZW5ndGggLWd0IDQwMCkgeyAkbXNnID0gJG1zZy5TdWJzdHJpbmcoMCwgNDAwKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnY29tbWFuZF9mYWlsZWQnOyBtZXNzYWdlID0gJG1zZyB9Cn0KZnVuY3Rpb24gR2V0LVN0ZXBzTW9kdWxlUGF0aCgkRSkgewogICAgJHNoYSA9IFtzdHJpbmddJEUuc3RlcHNTaGEKICAgIGlmICgkc2hhLkxlbmd0aCAtbHQgOCkgeyByZXR1cm4gJG51bGwgfQogICAgJHRhaWwgPSAnLXN0ZXBzLScgKyAkc2hhLlN1YnN0cmluZygwLCA4KSArICcucHNtMScKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZi5OYW1lLkVuZHNXaXRoKCR0YWlsLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAkZi5GdWxsTmFtZSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIExvYWRzIHRoZSBzdGVwcyBmaWxlIGFuIGVudHJ5IHJ1bnMgb24sIGFmdGVyIGl0cyBTSEEtMjU2IG1hdGNoZWQgdGhlIGVudHJ5J3MuICRmYWxzZSB3aGVuIGl0IGlzIG5vdCB0aGVyZSBvciB3YXMgY2hhbmdlZC4KZnVuY3Rpb24gSW1wb3J0LVN0ZXBzRm9yKCRFKSB7CiAgICAkcGF0aCA9IEdldC1TdGVwc01vZHVsZVBhdGggJEUKICAgIGlmICgkbnVsbCAtZXEgJHBhdGgpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkdGV4dCA9IFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRwYXRoLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICR0ZXh0KSAtbmUgW3N0cmluZ10kRS5zdGVwc1NoYSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgJHBhdGggLUZvcmNlIC1HbG9iYWwgLURpc2FibGVOYW1lQ2hlY2tpbmcKICAgIHJldHVybiAkdHJ1ZQp9CgojIC0tLS0gZW50cnkgY2hhbmdlcyAoZXZlcnkgb25lIGlzIHJlYWQgYWdhaW4gdW5kZXIgdGhlIG11dGV4LCBzbyBhIHJlcXVlc3QgdGhhdCBjYW1lIGluIG1lYW53aGlsZSBpcyBuZXZlciBvdmVyd3JpdHRlbikgLS0tLQpmdW5jdGlvbiBHZXQtRW50cnlPcGVuKCRFKSB7IHJldHVybiAoW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgW3N0cmluZ10kRS5zdGF0ZSAtZXEgJ3J1bm5pbmcnKSB9CmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVBlcmNlbnQoJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICBpZiAoJHN0ZXBzLkNvdW50IC1lcSAwKSB7IHJldHVybiB9CiAgICAkc3VtID0gMAogICAgZm9yZWFjaCAoJHMgaW4gJHN0ZXBzKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdkb25lJyAtb3IgW3N0cmluZ10kcy5zdGF0ZSAtZXEgJ3NraXBwZWQnKSB7ICRzdW0gKz0gMTAwIH0gZWxzZWlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsgJHN1bSArPSBbaW50XSRzLnBlcmNlbnQgfQogICAgfQogICAgU2V0LVByb3AgJEUgJ3BlcmNlbnQnIChbaW50XVttYXRoXTo6Rmxvb3IoJHN1bSAvICRzdGVwcy5Db3VudCkpCn0KZnVuY3Rpb24gU2V0LUVudHJ5U2FmZSgkRSwgJFNhZmUpIHsKICAgIGlmICgkbnVsbCAtZXEgJFNhZmUpIHsgcmV0dXJuIH0KICAgIFNldC1Qcm9wICRFICdzYWZlU3RhdGUnIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9IFtzdHJpbmddJFNhZmUuY29kZTsgdGV4dCA9IFtzdHJpbmddJFNhZmUudGV4dCB9KQp9CmZ1bmN0aW9uIEdldC1EZWZhdWx0U2FmZSgkRSwgJFN0ZXApIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsKICAgICAgICBjb2RlID0gKFtzdHJpbmddJEUua2luZCArICcuJyArIFtzdHJpbmddJFN0ZXAubmFtZSkKICAgICAgICB0ZXh0ID0gKCdUaGUgb3BlcmF0aW9uIGlzIHBhdXNlZCBhdCB0aGUgc3RlcCAiJyArIFtzdHJpbmddJFN0ZXAudGl0bGUgKyAnIi4gUmVzdW1lIGNvbnRpbnVlcyBpdDsgUm9sbCBiYWNrIHVuZG9lcyB3aGF0IGl0IGRpZC4nKQogICAgfQp9CiMgVGhlIHBsYWNlIHdoZXJlIHRoZSBvcGVyYXRpb24gaXMgc2FmZWx5IHBhdXNlZCBub3csIGZyb20gdGhlIHN0ZXBzIGZpbGUgd2hlbiBpdCBzYXlzLCBlbHNlIGdlbmVyaWMuCmZ1bmN0aW9uIFVwZGF0ZS1FbnRyeVNhZmUoJEUsICRTdGVwKSB7CiAgICAkc2FmZSA9ICRudWxsCiAgICAkbmFtZSA9ICdHZXQtU2FmZS0nICsgW3N0cmluZ10kRS5raW5kCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJG5hbWUpIHsKICAgICAgICB0cnkgeyAkc2FmZSA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJFN0ZXAgJG51bGwgfSBjYXRjaCB7ICRzYWZlID0gJG51bGwgfQogICAgfQogICAgaWYgKCRudWxsIC1lcSAkc2FmZSkgeyAkc2FmZSA9IEdldC1EZWZhdWx0U2FmZSAkRSAkU3RlcCB9CiAgICBTZXQtRW50cnlTYWZlICRFICRzYWZlCn0KIyBTYXZlcyB0aGUgZW50cnkgb25seSBpZiBpdCBpcyBzdGlsbCB0aGUgb25lIHRoaXMgcGFzcyByZWFkOiBhIHJlcXVlc3QgKFJlc3VtZSwgQ2xvc2UpIHRoYXQgY2hhbmdlZCBpdCBtZWFud2hpbGUgd2lucy4gJHRydWUgd2hlbiBzYXZlZC4KZnVuY3Rpb24gU2F2ZS1SdW5uZXJFbnRyeSgkRSwgW2Jvb2xdJFByb2dyZXNzKSB7CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5IChbc3RyaW5nXSRFLm9wSWQpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93IC1vciBbaW50XSRub3cucmV2aXNpb24gLW5lIFtpbnRdJEUucmV2aXNpb24gLW9yIFtpbnRdJG5vdy5lcG9jaCAtbmUgW2ludF0kRS5lcG9jaCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBTZXQtUHJvcCAkRSAncnVubmVyJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBpZCA9ICRQSUQ7IHN0YXJ0ZWRBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgKFtTeXN0ZW0uRGlhZ25vc3RpY3MuUHJvY2Vzc106OkdldEN1cnJlbnRQcm9jZXNzKCkuU3RhcnRUaW1lKSkgfSkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgICAgICBpZiAoJFByb2dyZXNzIC1hbmQgKFRlc3QtT3BTdWJLZXkgKCdIb2xkXCcgKyBbc3RyaW5nXSRFLm9wSWQpKSkgeyBTZXQtSG9zdEhvbGRGaWVsZHMgKFtzdHJpbmddJEUub3BJZCkgQHsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQogICAgcmV0dXJuICR0cnVlCn0KIyBBbiBvcGVuIGVudHJ5IGVuZGVkIChzdWNjZWVkZWQsIGZhaWxlZCwgY2FuY2VsZWQsIHJvbGxlZF9iYWNrKTogaXRzIGVuZCB0aW1lLCBhbmQgaXRzIGhvbGQgZ29lcy4KZnVuY3Rpb24gU2V0LUVudHJ5RW5kZWQoJEUsIFtzdHJpbmddJFN0YXRlKSB7CiAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICRTdGF0ZQogICAgU2V0LVByb3AgJEUgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgIFNldC1Qcm9wICRFICdwZXJjZW50JyAkKGlmICgkU3RhdGUgLWVxICdzdWNjZWVkZWQnKSB7IDEwMCB9IGVsc2UgeyBbaW50XSRFLnBlcmNlbnQgfSkKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgICAgICBpZiAoJG51bGwgLW5lICRub3cgLWFuZCBbaW50XSRub3cuZXBvY2ggLWVxIFtpbnRdJEUuZXBvY2ggLWFuZCBbaW50XSRub3cucmV2aXNpb24gLWVxIFtpbnRdJEUucmV2aXNpb24pIHsKICAgICAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRFCiAgICAgICAgICAgIFJlbW92ZS1Ib3N0SG9sZCAoW3N0cmluZ10kRS5vcElkKQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFRoZSBlbnRyeSBpcyBpbnRlcnJ1cHRlZDogdGhlIHJ1bm5lciBzdGFydHMgbm90aGluZyBtb3JlIGZvciBpdC4gSXRzIGhvbGQgbGFzdHMgdG8gdGhlIGNlaWxpbmcsIG5vdCB0byBhIHN0YWxsIChjb250cmFjdCAzLjMpLiBUaGUKIyBzdGVwcyB0aGF0IHdlcmUgc3RhcnRpbmcgb3IgcnVubmluZyBhcmUgaW50ZXJydXB0ZWQgdG9vLiBJdCByZWFkcyB0aGUgZW50cnkgYWdhaW4gZmlyc3QsIGFuZCBsZWF2ZXMgb25lIGEgcmVxdWVzdCBoYXMgdGFrZW4uCmZ1bmN0aW9uIFNldC1FbnRyeUludGVycnVwdGVkKFtzdHJpbmddJE9wSWQsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRFID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkRSAtb3IgLW5vdCAoR2V0LUVudHJ5T3BlbiAkRSkpIHsgcmV0dXJuIH0KICAgICAgICAjIFRoZSBzdGVwcyBmaWxlIHNheXMgd2hlcmUgdGhlIG9wZXJhdGlvbiBpcyBzYWZlbHkgcGF1c2VkOyB3aXRob3V0IGl0IHRoZSB0ZXh0IGlzIGdlbmVyaWMuCiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbXBvcnQtU3RlcHNGb3IgJEUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIGZvcmVhY2ggKCRzIGluIEAoJEUuc3RlcHMpKSB7CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRzLnN0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciBbc3RyaW5nXSRzLnN0YXRlIC1lcSAncnVubmluZycpIHsKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRzICdzdGF0ZScgJ2ludGVycnVwdGVkJwogICAgICAgICAgICAgICAgU2V0LVByb3AgJHMgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJEUgJ3N0YXRlJyAnaW50ZXJydXB0ZWQnCiAgICAgICAgU2V0LVByb3AgJEUgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkQ29kZTsgbWVzc2FnZSA9ICRNZXNzYWdlIH0pCiAgICAgICAgU2V0LVByb3AgJEUgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgZm9yZWFjaCAoJHMgaW4gQCgkRS5zdGVwcykpIHsgaWYgKFtzdHJpbmddJHMuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgVXBkYXRlLUVudHJ5U2FmZSAkRSAkczsgYnJlYWsgfSB9CiAgICAgICAgIyB0aGUgaG9sZCBmaXJzdDogYW55b25lIHdobyBzZWVzIHRoZSBlbnRyeSBpbnRlcnJ1cHRlZCBmaW5kcyB0aGUgaG9sZCBhbHJlYWR5IGF0IGl0cyBjZWlsaW5nIChhIHJlYWRlciB0YWtlcyBubyBsb2NrKQogICAgICAgIGlmIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgJE9wSWQpKSB7CiAgICAgICAgICAgICRoID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkT3BJZCkgJ2hvbGQnCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGgpIHsgU2V0LUhvc3RIb2xkRmllbGRzICRPcElkIEB7IHN0YWxsZWRMaW1pdFNlY29uZHMgPSAkaC5jZWlsaW5nU2Vjb25kczsgbGFzdFByb2dyZXNzQXQgPSBbc3RyaW5nXSRFLmxhc3RQcm9ncmVzc0F0IH0gfQogICAgICAgIH0KICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJEUKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQoKIyAtLS0tIGEgcHJvY2VzcyB0aGUgZW50cnkgbmFtZXMgaXMgc3RpbGwgdGhlIG9uZSB0aGF0IHdyb3RlIGl0IChhbiBpbmxpbmUgb3BlcmF0aW9uLCBzdWNoIGFzIHZtX2RlbGV0ZSwgaGFzIG5vIHJ1bm5lcikgLS0tLQpmdW5jdGlvbiBUZXN0LU93bmVyQWxpdmUoJEUpIHsKICAgICRyID0gR2V0LVByb3AgJEUgJ3J1bm5lcicKICAgIGlmICgkbnVsbCAtZXEgJHIpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkcHJvY0lkID0gW2ludF0oR2V0LVByb3AgJHIgJ3BpZCcpCiAgICAkcCA9IEdldC1Qcm9jZXNzIC1JZCAkcHJvY0lkIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRwKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHN0YXJ0ZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJHIgJ3N0YXJ0ZWRBdCcpCiAgICBpZiAoJG51bGwgLWVxICRzdGFydGVkKSB7IHJldHVybiAkdHJ1ZSB9CiAgICByZXR1cm4gKFttYXRoXTo6QWJzKCgkcC5TdGFydFRpbWUuVG9Vbml2ZXJzYWxUaW1lKCkgLSAkc3RhcnRlZCkuVG90YWxTZWNvbmRzKSAtbHQgNSkKfQoKIyAtLS0tIGF0IHN0YXJ0OiBhIGJvb3QsIG9yIGEgcnVubmVyIHRoYXQgc3RvcHBlZCwgaW50ZXJydXB0cyBldmVyeSBvcGVuIGVudHJ5OyBub3RoaW5nIGlzIHN0YXJ0ZWQgLS0tLQpmdW5jdGlvbiBJbnZva2UtU3RhcnR1cFNjYW4gewogICAgJGJvb3QgPSBHZXQtSG9zdEJvb3RUaW1lCiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJHdyaXR0ZW4gPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJGUgJ2Jvb3RUaW1lJykKICAgICAgICAkcmVib290ZWQgPSAoJG51bGwgLW5lICR3cml0dGVuIC1hbmQgJGJvb3QgLWd0ICR3cml0dGVuLkFkZFNlY29uZHMoMzApKQogICAgICAgIGlmICgkcmVib290ZWQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgJGlkICdob3N0X3Jlc3RhcnRlZCcgJ1RoZSBob3N0IHJlc3RhcnRlZC4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nOyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGUgJ2lubGluZScpKSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU93bmVyQWxpdmUgJGUpKSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgc2NyaXB0IHRoYXQgcmFuIHRoaXMgb3BlcmF0aW9uIHN0b3BwZWQgYmVmb3JlIGl0IGVuZGVkLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlLmFja0F0KSB7IFNldC1FbnRyeUludGVycnVwdGVkICRpZCAncnVubmVyX3N0b3BwZWQnICdUaGUgcnVubmVyIHN0b3BwZWQgd2hpbGUgdGhpcyBvcGVyYXRpb24gd2FzIGJldHdlZW4gc3RlcHMuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICB9Cn0KCiMgVXAgdG8gNSBtaW51dGVzIGZvciB0aGUgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSAoYW5kIHRoZSBjbHVzdGVyIHNlcnZpY2Ugb24gYSBub2RlKSB0byBydW46IG5vIGNoZWNrIGlzIG1hZGUgYmVmb3JlLgpmdW5jdGlvbiBXYWl0LUh5cGVyVlNlcnZpY2VzIHsKICAgICR1bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRNaW51dGVzKDUpCiAgICB3aGlsZSAoW2RhdGV0aW1lXTo6VXRjTm93IC1sdCAkdW50aWwpIHsKICAgICAgICAkb2sgPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRuIGluIEAoJ3ZtbXMnLCAnQ2x1c1N2YycpKSB7CiAgICAgICAgICAgICRzID0gR2V0LVNlcnZpY2UgLU5hbWUgJG4gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkcyAtYW5kIFtzdHJpbmddJHMuU3RhcnRUeXBlIC1uZSAnRGlzYWJsZWQnIC1hbmQgW2ludF0kcy5TdGF0dXMgLW5lIDQpIHsgJG9rID0gJGZhbHNlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRvaykgeyByZXR1cm4gJHRydWUgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDUKICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQoKIyAtLS0tIGEgc3RlcCAtLS0tCmZ1bmN0aW9uIENvbXBsZXRlLVN0ZXAoJEUsICRTdGVwKSB7CiAgICBmb3JlYWNoICgkaSBpbiBAKCRTdGVwLm91dHB1dHMpKSB7CiAgICAgICAgJG8gPSBAKCRFLm91dHB1dHMpW1tpbnRdJGldCiAgICAgICAgaWYgKFtzdHJpbmddJG8uc3RhdGUgLWVxICdwbGFubmVkJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdleGlzdHMnIH0KICAgIH0KICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnZG9uZSc7IGVuZGVkQXQgPSAoR2V0LU5vd1RleHQpOyBwZXJjZW50ID0gMTAwIH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRuZXh0ID0gQCgkRS5zdGVwcyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uc3RhdGUgLW5lICdkb25lJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdza2lwcGVkJyB9KQogICAgaWYgKCRuZXh0LkNvdW50IC1ndCAwKSB7IFVwZGF0ZS1FbnRyeVNhZmUgJEUgJG5leHRbMF0gfQp9CmZ1bmN0aW9uIFN0b3AtU3RlcEZhaWxlZCgkRSwgJFN0ZXAsIFtzdHJpbmddJENvZGUsIFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgICRlcnIgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRDb2RlOyBtZXNzYWdlID0gJE1lc3NhZ2UgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdmYWlsZWQnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgZXJyb3IgPSAkZXJyIH0KICAgIFNldC1Qcm9wICRFICdlcnJvcicgJGVycgogICAgaWYgKFtzdHJpbmddJFN0ZXAub25GYWlsIC1lcSAnZW5kJykgewogICAgICAgICRzdGF0ZSA9ICdmYWlsZWQnCiAgICAgICAgaWYgKCRDb2RlIC1lcSAnY2FuY2VsZWQnKSB7ICRzdGF0ZSA9ICdjYW5jZWxlZCcgfQogICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgIFNldC1FbnRyeUVuZGVkICRFICRzdGF0ZQogICAgICAgIHJldHVybgogICAgfQogICAgIyBUaGUgZW50cnkgc3RheXMgb3BlbiBhbmQgaW50ZXJydXB0ZWQ6IFJlc3VtZSBvciBSb2xsIGJhY2sgZGVjaWRlLCBhbmQgdGhlIGhvbGQgbGFzdHMgdG8gaXRzIGNlaWxpbmcuCiAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgIFNldC1FbnRyeUludGVycnVwdGVkIChbc3RyaW5nXSRFLm9wSWQpICRDb2RlICRNZXNzYWdlCn0KZnVuY3Rpb24gVGVzdC1TdGVwQXdhaXQoJFN0ZXApIHsgcmV0dXJuICgoR2V0LVByb3AgJFN0ZXAgJ2F3YWl0JykgLWVxICR0cnVlKSB9CmZ1bmN0aW9uIFN0YXJ0LVN0ZXAoJEUsICRTdGVwKSB7CiAgICAka2luZCA9IFtzdHJpbmddJEUua2luZAogICAgJGZuID0gJ0ludm9rZS1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgJHRlc3QgPSAnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArIFtzdHJpbmddJFN0ZXAubmFtZQogICAgJGF3YWl0ID0gVGVzdC1TdGVwQXdhaXQgJFN0ZXAKICAgICMgQW4gYXdhaXQgc3RlcCBpcyBpdHMgVGVzdCBmdW5jdGlvbjsgYW55IG90aGVyIHN0ZXAgaXMgaXRzIEludm9rZSBmdW5jdGlvbi4KICAgIGlmICgoJGF3YWl0IC1hbmQgLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJHRlc3QpKSAtb3IgKC1ub3QgJGF3YWl0IC1hbmQgLW5vdCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSkpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdub3Rfc3VwcG9ydGVkJyAnVGhpcyB2ZXJzaW9uIG9mIHRoZSBydW5uZXIgaGFzIG5vIHN1Y2ggc3RlcC4nOyByZXR1cm4gfQogICAgIyBBIHN0ZXAgdGhhdCBpcyBzdGFydGVkIGFnYWluIChhZnRlciBhIFJlc3VtZSkgZmlyc3QgYXNrcyB3aGV0aGVyIGl0cyBlZmZlY3QgaXMgYWxyZWFkeSB0aGVyZSwgYW5kIHRoZW4gd2hldGhlciB0aGUgam9iIGl0IGhhZCBzdGFydGVkCiAgICAjIGlzIHN0aWxsIHRoZXJlIHVuZGVyIGFuIElEIHRoZSBqb3VybmFsIGxvc3Q6IHRoYXQgam9iIGlzIHdhdGNoZWQsIGFuZCB0aGUgc3RlcCBpcyBub3Qgc3RhcnRlZCBhIHNlY29uZCB0aW1lLgogICAgaWYgKFtpbnRdJFN0ZXAuYXR0ZW1wdCAtZ3QgMSkgewogICAgICAgIGlmIChUZXN0LVN0ZXBGdW5jdGlvbiAkdGVzdCkgewogICAgICAgICAgICAkc2VlbiA9IEludm9rZS1TdGVwRnVuY3Rpb24gJHRlc3QgJEUgJFN0ZXAgJG51bGwKICAgICAgICAgICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdkb25lJykgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgfQogICAgICAgICRmaW5kID0gJ0ZpbmQtU3RlcC0nICsgJGtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICAgICBpZiAoLW5vdCAkYXdhaXQgLWFuZCAoVGVzdC1TdGVwRnVuY3Rpb24gJGZpbmQpKSB7CiAgICAgICAgICAgICRsb3N0ID0gJycKICAgICAgICAgICAgdHJ5IHsgJGxvc3QgPSBbc3RyaW5nXShJbnZva2UtU3RlcEZ1bmN0aW9uICRmaW5kICRFICRTdGVwICRudWxsKSB9IGNhdGNoIHsgJGxvc3QgPSAnJyB9CiAgICAgICAgICAgIGlmICgkbG9zdCAtbmUgJycpIHsKICAgICAgICAgICAgICAgICMgQXR0YWNoZWQ6IHRoZSBJRCBpcyB3cml0dGVuLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcsIGFzIGZvciBhIGpvYiB0aGUgc3RlcCBzdGFydGVkIGl0c2VsZi4KICAgICAgICAgICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgc3RhdGUgPSAnc3RhcnRpbmcnOyBlcnJvciA9ICRudWxsOyBqb2JJZCA9ICRsb3N0OyBqb2JLaW5kID0gJ3ZtbXMnOyBhdHRhY2hlZCA9ICR0cnVlIH0KICAgICAgICAgICAgICAgIFVwZGF0ZS1FbnRyeVNhZmUgJEUgJFN0ZXAKICAgICAgICAgICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlKSkgeyByZXR1cm4gfQogICAgICAgICAgICAgICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdydW5uaW5nJzsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgICAgICAgICAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUKICAgICAgICAgICAgICAgIHJldHVybgogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJG51bGwgPSBTZXQtT3BTdGVwICRFIChbaW50XSRTdGVwLmluZGV4KSBAeyBzdGF0ZSA9ICdzdGFydGluZyc7IHN0YXJ0aW5nQXQgPSAoR2V0LU5vd1RleHQpOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgVXBkYXRlLUVudHJ5U2FmZSAkRSAkU3RlcAogICAgaWYgKC1ub3QgKFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWUpKSB7IHJldHVybiB9CiAgICAkciA9ICRudWxsCiAgICBpZiAoVGVzdC1TdGVwRnVuY3Rpb24gJGZuKSB7CiAgICAgICAgdHJ5IHsgJHIgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICR3aHkuY29kZSAkd2h5Lm1lc3NhZ2UKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgfQogICAgaWYgKCRhd2FpdCAtYW5kICRudWxsIC1uZSAkciAtYW5kIChbc3RyaW5nXShHZXQtRmllbGQgJHIgJ2pvYklkJykgLW5lICcnIC1vciAkbnVsbCAtbmUgKEdldC1GaWVsZCAkciAnd29yaycpKSkgewogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnbm90X3N1cHBvcnRlZCcgJ0Egd2FpdGluZyBzdGVwIHN0YXJ0cyBubyBqb2IuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKCRudWxsIC1uZSAkciAtYW5kIChHZXQtRmllbGQgJHIgJ3NraXAnKSAtZXEgJHRydWUpIHsKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3NraXBwZWQnOyBlbmRlZEF0ID0gKEdldC1Ob3dUZXh0KSB9CiAgICAgICAgVXBkYXRlLUVudHJ5UGVyY2VudCAkRQogICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQogICAgICAgIHJldHVybgogICAgfQogICAgJGpvYklkID0gJycKICAgIGlmICgkbnVsbCAtbmUgJHIpIHsgJGpvYklkID0gW3N0cmluZ10oR2V0LUZpZWxkICRyICdqb2JJZCcpIH0KICAgICR3b3JrID0gJG51bGwKICAgIGlmICgkbnVsbCAtbmUgJHIpIHsgJHdvcmsgPSBHZXQtRmllbGQgJHIgJ3dvcmsnIH0KICAgIGlmICgkam9iSWQgLW5lICcnKSB7CiAgICAgICAgIyBUaGUgam9iJ3MgSUQgaXMgd3JpdHRlbiwgZmx1c2hlZCwgYmVmb3JlIHRoZSBzdGVwIGlzIGNhbGxlZCBydW5uaW5nLgogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgam9iSWQgPSAkam9iSWQ7IGpvYktpbmQgPSAkKGlmICgoR2V0LUZpZWxkICRyICdqb2JLaW5kJykgLWVxICdiaXRzJykgeyAnYml0cycgfSBlbHNlIHsgJ3ZtbXMnIH0pIH0KICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3J1bm5pbmcnOyBzdGFydGVkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIGlmICgkbnVsbCAtbmUgJHdvcmspIHsgU3RhcnQtV29ya1Rhc2sgJEUgJFN0ZXAgfQogICAgaWYgKCRqb2JJZCAtZXEgJycgLWFuZCAkbnVsbCAtZXEgJHdvcmsgLWFuZCAkbnVsbCAtbmUgJHIgLWFuZCAoR2V0LUZpZWxkICRyICdkb25lJykgLWVxICR0cnVlKSB7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXAgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSB3b3JrIHRhc2tzOiB0aGUgbG9uZyBwYXJ0IG9mIGEgc3RlcCAoYSBoYXNoLCBhIGxpc3QgY2hlY2spIHJ1bnMgaW4gYSB0YXNrIG9mIGl0cyBvd24sIGFuZCB0aGUgbG9vcCBvbmx5IHdhdGNoZXMgaXQgLS0tLQpmdW5jdGlvbiBHZXQtV29ya1Rhc2tOYW1lKFtzdHJpbmddJE9wSWQsIFtpbnRdJEluZGV4KSB7IHJldHVybiAoJ0Vhc3lSTU0gSHlwZXItViB3b3JrICcgKyAkT3BJZCArICcgJyArIFtzdHJpbmddJEluZGV4KSB9CmZ1bmN0aW9uIFN0YXJ0LVdvcmtUYXNrKCRFLCAkU3RlcCkgewogICAgJG5hbWUgPSBHZXQtV29ya1Rhc2tOYW1lIChbc3RyaW5nXSRFLm9wSWQpIChbaW50XSRTdGVwLmluZGV4KQogICAgJHByZWZpeCA9ICJgJEh2TW9kZT0nd29yayc7YCRIdk9wPSciICsgW3N0cmluZ10kRS5vcElkICsgIic7YCRIdlN0ZXA9IiArIFtzdHJpbmddJFN0ZXAuaW5kZXggKyAnOycKICAgIFJlZ2lzdGVyLU9wVGFzayAkbmFtZSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRIdlJ1blNoYSAkcHJlZml4KSAkZmFsc2UKICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAoW2ludF0kU3RlcC5pbmRleCkgQHsgd29yayA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyB0YXNrID0gJG5hbWU7IHN0YXJ0ZWRBdCA9IChHZXQtTm93VGV4dCk7IHN0YXRlID0gJ3J1bm5pbmcnIH0gfQogICAgU3RhcnQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJG5hbWUKfQpmdW5jdGlvbiBSZW1vdmUtV29ya1Rhc2soW3N0cmluZ10kTmFtZSkgewogICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkTmFtZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgUnVucyBpbiB0aGUgd29yayB0YXNrOiB0aGUgc3RlcHMgZmlsZSdzIFdvcmstSy1OIGZ1bmN0aW9uLCB0aGVuIHRoZSByZXN1bHQgaW50byB0aGUgc3RlcCwgdW5kZXIgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIEludm9rZS1PcFdvcmsoW3N0cmluZ10kT3BJZCwgW2ludF0kSW5kZXgpIHsKICAgICRlID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICBpZiAoJG51bGwgLWVxICRlIC1vciAtbm90IChJbXBvcnQtU3RlcHNGb3IgJGUpKSB7IHJldHVybiB9CiAgICAkc3RlcCA9IEAoJGUuc3RlcHMpWyRJbmRleF0KICAgICRzdGF0ZSA9ICdkb25lJwogICAgJHJlc3VsdCA9ICRudWxsCiAgICAkZXJyID0gJG51bGwKICAgIHRyeSB7ICRyZXN1bHQgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnV29yay0nICsgW3N0cmluZ10kZS5raW5kICsgJy0nICsgW3N0cmluZ10kc3RlcC5uYW1lKSAkZSAkc3RlcCAkbnVsbCB9IGNhdGNoIHsKICAgICAgICAkc3RhdGUgPSAnZmFpbGVkJwogICAgICAgICRlcnIgPSBDb252ZXJ0VG8tU3RvcEVycm9yICRfCiAgICB9CiAgICAkbXggPSBMb2NrLU9wSm91cm5hbAogICAgdHJ5IHsKICAgICAgICAkbm93ID0gUmVhZC1PcEVudHJ5ICRPcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkbm93KSB7IHJldHVybiB9CiAgICAgICAgJHMgPSBAKCRub3cuc3RlcHMpWyRJbmRleF0KICAgICAgICAkdyA9IEdldC1Qcm9wICRzICd3b3JrJwogICAgICAgIGlmICgkbnVsbCAtZXEgJHcpIHsgcmV0dXJuIH0KICAgICAgICBTZXQtUHJvcCAkdyAnc3RhdGUnICRzdGF0ZQogICAgICAgIFNldC1Qcm9wICRzICd3b3JrUmVzdWx0JyAkcmVzdWx0CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZXJyKSB7IFNldC1Qcm9wICRzICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGVyci5jb2RlOyBtZXNzYWdlID0gJGVyci5tZXNzYWdlIH0pIH0KICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJG5vdwogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CgojIC0tLS0gd2F0Y2hpbmcgYSBydW5uaW5nIHN0ZXAgLS0tLQojIEJJVFMgc2F5cyBhIHNpemUgaXQgZG9lcyBub3Qga25vdyBhcyBVSW50NjQuTWF4VmFsdWUsIHdoaWNoIGRvZXMgbm90IGZpdCBhIFtsb25nXTogaXQgaXMgLTEgaGVyZSwgbmV2ZXIgYW4gZXhjZXB0aW9uLgpmdW5jdGlvbiBDb252ZXJ0VG8tU3RlcEJ5dGVzKCRWYWx1ZSkgewogICAgJHUgPSBbdWludDY0XTAKICAgIHRyeSB7ICR1ID0gW3VpbnQ2NF0kVmFsdWUgfSBjYXRjaCB7IHJldHVybiBbbG9uZ10tMSB9CiAgICBpZiAoJHUgLWd0IFt1aW50NjRdW2xvbmddOjpNYXhWYWx1ZSkgeyByZXR1cm4gW2xvbmddLTEgfQogICAgcmV0dXJuIFtsb25nXSR1Cn0KIyAkRmFjdHMgKGEgaGFzaHRhYmxlIHRoZSBjYWxsZXIgaGFuZHMgaW4pIGdldHMgd2hhdCB0aGUgam91cm5hbCdzIGpvYiByZWNvcmQgZG9lcyBub3Qga2VlcDogdGhlIEJJVFMgc3RhdGUncyBuYW1lIGFuZCB0aGUgYnl0ZSBjb3VudHMuCmZ1bmN0aW9uIFJlYWQtU3RlcEpvYigkU3RlcCwgJEZhY3RzID0gJG51bGwpIHsKICAgIGlmIChbc3RyaW5nXSRTdGVwLmpvYktpbmQgLWVxICdiaXRzJykgewogICAgICAgICRqID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGopIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgICAgICMgQklUUyBzdGF0ZXMgbWFwcGVkIHRvIHRoZSBDSU0gam9iIHN0YXRlcyB0aGUgam91cm5hbCBrZWVwczogdHJhbnNmZXJyZWQgaXMgNywgYW4gZXJyb3IgaXMgMTAsIGNhbmNlbGxlZCBpcyA4LgogICAgICAgICRzdGF0ZSA9IDQKICAgICAgICAkbmFtZSA9IFtzdHJpbmddJGouSm9iU3RhdGUKICAgICAgICBpZiAoJG5hbWUgLWVxICdUcmFuc2ZlcnJlZCcpIHsgJHN0YXRlID0gNyB9IGVsc2VpZiAoJG5hbWUgLWVxICdFcnJvcicpIHsgJHN0YXRlID0gMTAgfSBlbHNlaWYgKCRuYW1lIC1lcSAnQ2FuY2VsbGVkJykgeyAkc3RhdGUgPSA4IH0KICAgICAgICAkZ290ID0gQ29udmVydFRvLVN0ZXBCeXRlcyAkai5CeXRlc1RyYW5zZmVycmVkCiAgICAgICAgJHRvdGFsID0gQ29udmVydFRvLVN0ZXBCeXRlcyAkai5CeXRlc1RvdGFsCiAgICAgICAgaWYgKCRudWxsIC1uZSAkRmFjdHMpIHsgJEZhY3RzWydzdGF0ZU5hbWUnXSA9ICRuYW1lOyAkRmFjdHNbJ2J5dGVzJ10gPSAkZ290OyAkRmFjdHNbJ3RvdGFsJ10gPSAkdG90YWwgfQogICAgICAgICRwY3QgPSAwCiAgICAgICAgaWYgKCR0b3RhbCAtZ3QgMCAtYW5kICRnb3QgLWdlIDApIHsgJHBjdCA9IFtpbnRdW21hdGhdOjpNaW4oMTAwLCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGdvdCAvIFtkb3VibGVdJHRvdGFsKSkgfQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkdHJ1ZTsgam9iU3RhdGUgPSAkc3RhdGU7IHBlcmNlbnQgPSAkcGN0OyBlcnJvckNvZGUgPSAkKGlmICgkc3RhdGUgLWVxIDEwKSB7IDEgfSBlbHNlIHsgMCB9KTsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0KICAgIH0KICAgIHJldHVybiAoUmVhZC1Kb2JJbmZvIChbc3RyaW5nXSRTdGVwLmpvYklkKSkKfQojIFRoZSBieXRlIGNhcCBvZiBhIHN0ZXAncyBCSVRTIGpvYjogb3B0LWluLCBhbmQgb25seSBmb3IgYSBzdGVwIHdob3NlIHN0ZXBzIGZpbGUgaGFzIGEgR2V0LUNhcC08a2luZD4tPHN0ZXA+IGZ1bmN0aW9uLiBJdCByZXR1cm5zCiMge21heCwgY29kZSwgdGV4dCwgdW5rbm93bkNvZGUsIHVua25vd25UZXh0fS4gQSBzdGVwIHdpdGhvdXQgb25lIGlzIHdhdGNoZWQgYXMgYmVmb3JlOiBubyBjYXAuCmZ1bmN0aW9uIEdldC1TdGVwQnl0ZUNhcCgkRSwgJFN0ZXApIHsKICAgICRmbiA9ICdHZXQtQ2FwLScgKyBbc3RyaW5nXSRFLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IHJldHVybiAkbnVsbCB9CiAgICAkY2FwID0gSW52b2tlLVN0ZXBGdW5jdGlvbiAkZm4gJEUgJFN0ZXAgJG51bGwKICAgIGlmICgkbnVsbCAtZXEgJGNhcCAtb3IgW2xvbmddKEdldC1Qcm9wICRjYXAgJ21heCcpIC1sZSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGNhcAp9CiMgV2hhdCB0aGUgYnl0ZSBjb3VudHMgc2F5IGFnYWluc3QgYSBjYXA6ICcnICh3aXRoaW4gaXQpLCAnb3ZlcicgKG1vcmUgd2FzIGZldGNoZWQsIG9yIGFubm91bmNlZCwgdGhhbiB0aGUgY2FwKSBvciAndW5rbm93bicgKGJ5dGVzIGFyZSBjb21pbmcgYW5kCiMgdGhlIHNpemUgd2FzIG5ldmVyIHNhaWQpLiBUaGUgY291bnRzIGFyZSByZWFkIHdoaWxlIHRoZSBqb2IgcnVucywgc28gYSBqb2IgbGFyZ2VyIHRoYW4gdGhlIGNhcCBpcyBzdG9wcGVkLCBub3Qgb25seSBmb3VuZCBvdXQgYXQgaXRzIGVuZC4KZnVuY3Rpb24gR2V0LVN0ZXBDYXBWZXJkaWN0KCRGYWN0cywgJENhcCkgewogICAgaWYgKCRudWxsIC1lcSAkQ2FwKSB7IHJldHVybiAnJyB9CiAgICAkbWF4ID0gW2xvbmddKEdldC1Qcm9wICRDYXAgJ21heCcpCiAgICBpZiAoW2xvbmddJEZhY3RzWydieXRlcyddIC1ndCAkbWF4IC1vciBbbG9uZ10kRmFjdHNbJ3RvdGFsJ10gLWd0ICRtYXgpIHsgcmV0dXJuICdvdmVyJyB9CiAgICBpZiAoW2xvbmddJEZhY3RzWydieXRlcyddIC1ndCAwIC1hbmQgW2xvbmddJEZhY3RzWyd0b3RhbCddIC1sdCAwIC1hbmQgW3N0cmluZ10kRmFjdHNbJ3N0YXRlTmFtZSddIC1lcSAnVHJhbnNmZXJyaW5nJykgeyByZXR1cm4gJ3Vua25vd24nIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIElEIGxpc3QgYSBzdGVwJ3Mgcm9sbGJhY2sgZ2V0cyAodGhlIElEcyB0aGUgam91cm5hbCBrZXB0IGZvciB0aGlzIG9wZXJhdGlvbiksIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtU3RlcFJvbGxiYWNrSWRzKCRFKSB7CiAgICAkcmF3ID0gR2V0LU9wVmFsdWUgKCdPcHNcJyArIFtzdHJpbmddJEUub3BJZCkgJ2lkcycKICAgIGlmICgkbnVsbCAtbmUgJHJhdyAtYW5kIFtzdHJpbmddJHJhdyAtbmUgJycpIHsgcmV0dXJuIEAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJHJhdykpIH0KICAgIHJldHVybiAkbnVsbAp9CiMgQSBCSVRTIGpvYiB0aGF0IGJyb2tlIGl0cyBjYXA6IHRoZSBqb2IgaXMgY2FuY2VsbGVkIGJ5IGl0cyBJRCwgdGhlIHN0ZXAncyBvd24gcm9sbGJhY2sgcmVtb3ZlcyB3aGF0IGl0IHdyb3RlICh0aGUgcGFydGlhbCBmaWxlKSwgYW5kIHRoZSBzdGVwIGZhaWxzIHdpdGgKIyB0aGUgY2FwJ3MgY29kZS4gQSByb2xsYmFjayB0aGF0IGNhbm5vdCBmaW5pc2ggaXMgbGVmdCBmb3IgUm9sbCBiYWNrOyB0aGUgZmFpbHVyZSBpcyB0aGUgc2FtZS4KZnVuY3Rpb24gU3RvcC1TdGVwT3ZlckNhcCgkRSwgJFN0ZXAsICRDYXAsIFtzdHJpbmddJFZlcmRpY3QpIHsKICAgICRjb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJENhcCAnY29kZScpCiAgICAkdGV4dCA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3RleHQnKQogICAgaWYgKCRWZXJkaWN0IC1lcSAndW5rbm93bicpIHsgJGNvZGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkQ2FwICd1bmtub3duQ29kZScpOyAkdGV4dCA9IFtzdHJpbmddKEdldC1Qcm9wICRDYXAgJ3Vua25vd25UZXh0JykgfQogICAgdHJ5IHsKICAgICAgICAkam9iID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRTdGVwLmpvYklkKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGpvYikgeyBSZW1vdmUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJHJiID0gR2V0LVByb3AgJFN0ZXAgJ3JvbGxiYWNrJwogICAgaWYgKCRudWxsIC1uZSAkcmIgLWFuZCBbc3RyaW5nXSRyYiAtbmUgJycgLWFuZCAoVGVzdC1TdGVwRnVuY3Rpb24gKCdVbmRvLScgKyBbc3RyaW5nXSRyYikpKSB7CiAgICAgICAgdHJ5IHsgJG51bGwgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVW5kby0nICsgW3N0cmluZ10kcmIpICRFICRTdGVwIChHZXQtU3RlcFJvbGxiYWNrSWRzICRFKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICB9CiAgICBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJGNvZGUgJHRleHQKfQojIEEgQklUUyBqb2IgdGhhdCBpcyBub3QgZ29pbmc6IFN1c3BlbmRlZCAobm9ib2R5IHJlc3VtZXMgYSBqb2Igbm9ib2R5IHN1c3BlbmRlZCkgaXMgcmVzdW1lZCBvbmNlOyBvbmUgdGhhdCBzdGF5cyBTdXNwZW5kZWQsIG9yIGluIGEgdHJhbnNpZW50IGVycm9yCiMgKEJJVFMgcmV0cmllcyBieSBpdHNlbGYpLCBmb3IgbG9uZ2VyIHRoYW4gaXRzIGdyYWNlIGlzIGEgZmFpbHVyZSBvZiB0aGUgc3RlcCwgbm90IGEgd2FpdCB0byB0aGUgaG9sZCdzIGNlaWxpbmcuIFJldHVybnMgJHRydWUgd2hlbiB0aGUgc3RlcCB3YXMgc3RvcHBlZC4KZnVuY3Rpb24gVGVzdC1TdGVwSm9iU3R1Y2soJEUsICRTdGVwLCAkRmFjdHMpIHsKICAgICRpZHggPSBbaW50XSRTdGVwLmluZGV4CiAgICAkbmFtZSA9IFtzdHJpbmddJEZhY3RzWydzdGF0ZU5hbWUnXQogICAgaWYgKCRuYW1lIC1uZSAnU3VzcGVuZGVkJyAtYW5kICRuYW1lIC1uZSAnVHJhbnNpZW50RXJyb3InKSB7CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJFN0ZXAgJ3N0dWNrU2luY2UnKSkgeyAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBzdHVja1NpbmNlID0gJG51bGw7IHN0dWNrU3RhdGUgPSAkbnVsbCB9IH0KICAgICAgICByZXR1cm4gJGZhbHNlCiAgICB9CiAgICAkc2luY2UgPSBHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTaW5jZScKICAgIGlmICgkbnVsbCAtZXEgJHNpbmNlIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkU3RlcCAnc3R1Y2tTdGF0ZScpIC1uZSAkbmFtZSkgewogICAgICAgICRudWxsID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHN0dWNrU2luY2UgPSAoR2V0LU5vd1RleHQpOyBzdHVja1N0YXRlID0gJG5hbWUgfQogICAgICAgIGlmICgkbmFtZSAtZXEgJ1N1c3BlbmRlZCcpIHsKICAgICAgICAgICAgdHJ5IHsgJGogPSBHZXQtQml0c0pvYkJ5SWQgKFtzdHJpbmddJFN0ZXAuam9iSWQpOyBpZiAoJG51bGwgLWVxICRqKSB7IHRocm93ICdUaGUgZG93bmxvYWQgam9iIHdhcyBub3QgZm91bmQuJyB9OyAkbnVsbCA9IFJlc3VtZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGogLUFzeW5jaHJvbm91cyAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfQogICAgICAgIHJldHVybiAkZmFsc2UKICAgIH0KICAgICRncmFjZSA9IDEyMAogICAgaWYgKCRuYW1lIC1lcSAnVHJhbnNpZW50RXJyb3InKSB7ICRncmFjZSA9IDkwMCB9CiAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtIChDb252ZXJ0VG8tVXRjVGltZSAkc2luY2UpKS5Ub3RhbFNlY29uZHMgLWx0ICRncmFjZSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICR3aGF0ID0gJ2ZhaWxpbmcgYW5kIHJldHJ5aW5nJwogICAgaWYgKCRuYW1lIC1lcSAnU3VzcGVuZGVkJykgeyAkd2hhdCA9ICdzdXNwZW5kZWQnIH0KICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGRvd25sb2FkIGpvYiBoYXMgYmVlbiAnICsgJHdoYXQgKyAnIGZvciBtb3JlIHRoYW4gJyArIFtzdHJpbmddW2ludF0oJGdyYWNlIC8gNjApICsgJyBtaW51dGVzLiBSZXN1bWUgc3RhcnRzIGl0IGFnYWluOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gV2F0Y2gtU3RlcCgkRSwgJFN0ZXApIHsKICAgICRpZHggPSBbaW50XSRTdGVwLmluZGV4CiAgICAka2luZCA9IFtzdHJpbmddJEUua2luZAogICAgJG5hbWUgPSBbc3RyaW5nXSRTdGVwLm5hbWUKICAgICR3ID0gR2V0LVByb3AgJFN0ZXAgJ3dvcmsnCiAgICBpZiAoJG51bGwgLW5lICR3KSB7CiAgICAgICAgJHdzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICR3ICdzdGF0ZScpCiAgICAgICAgaWYgKCR3c3RhdGUgLWVxICdkb25lJykgeyBSZW1vdmUtV29ya1Rhc2sgKFtzdHJpbmddJHcudGFzayk7IENvbXBsZXRlLVN0ZXAgJEUgJFN0ZXA7ICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICBpZiAoJHdzdGF0ZSAtZXEgJ2ZhaWxlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLVdvcmtUYXNrIChbc3RyaW5nXSR3LnRhc2spCiAgICAgICAgICAgICR3aHkgPSBHZXQtUHJvcCAkU3RlcCAnZXJyb3InCiAgICAgICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAoW3N0cmluZ10oR2V0LVByb3AgJHdoeSAnY29kZScpKSAoW3N0cmluZ10oR2V0LVByb3AgJHdoeSAnbWVzc2FnZScpKQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgJHQgPSBHZXQtU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKFtzdHJpbmddJHcudGFzaykgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICAkeW91bmcgPSAoKFtkYXRldGltZV06OlV0Y05vdyAtIChDb252ZXJ0VG8tVXRjVGltZSAkdy5zdGFydGVkQXQpKS5Ub3RhbFNlY29uZHMgLWx0IDMwKQogICAgICAgIGlmICgtbm90ICR5b3VuZyAtYW5kICgkbnVsbCAtZXEgJHQgLW9yIFtzdHJpbmddJHQuU3RhdGUgLW5lICdSdW5uaW5nJykpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ3dvcmtfc3RvcHBlZCcgJ1RoZSB3b3JrIHRhc2sgc3RvcHBlZCBiZWZvcmUgaXQgZmluaXNoZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQgYWdhaW4uJyB9CiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JJZCAtbmUgJycpIHsKICAgICAgICAkZmFjdHMgPSBAe30KICAgICAgICAkaW5mbyA9IFJlYWQtU3RlcEpvYiAkU3RlcCAkZmFjdHMKICAgICAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgJGlkeCBAeyBqb2IgPSAkaW5mbyB9CiAgICAgICAgaWYgKC1ub3QgJGluZm8uZm91bmQpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ2pvYl92YW5pc2hlZCcgJ1RoZSBqb2IgY2Fubm90IGJlIGZvdW5kIGFueSBtb3JlLCBhbmQgd2FzIG5vdCBzZWVuIHRvIGZpbmlzaC4nOyByZXR1cm4gfQogICAgICAgICRzdGF0ZSA9IFtpbnRdJGluZm8uam9iU3RhdGUKICAgICAgICBpZiAoW3N0cmluZ10kU3RlcC5qb2JLaW5kIC1lcSAnYml0cycgLWFuZCAkZmFjdHMuQ29udGFpbnNLZXkoJ3N0YXRlTmFtZScpKSB7CiAgICAgICAgICAgICRjYXAgPSBHZXQtU3RlcEJ5dGVDYXAgJEUgJFN0ZXAKICAgICAgICAgICAgJHZlcmRpY3QgPSBHZXQtU3RlcENhcFZlcmRpY3QgJGZhY3RzICRjYXAKICAgICAgICAgICAgaWYgKCR2ZXJkaWN0IC1uZSAnJykgeyBTdG9wLVN0ZXBPdmVyQ2FwICRFICRTdGVwICRjYXAgJHZlcmRpY3Q7IHJldHVybiB9CiAgICAgICAgICAgIGlmICgoVGVzdC1Kb2JBY3RpdmUgJHN0YXRlKSAtYW5kIChUZXN0LVN0ZXBKb2JTdHVjayAkRSAkU3RlcCAkZmFjdHMpKSB7IHJldHVybiB9CiAgICAgICAgfQogICAgICAgIGlmIChUZXN0LUpvYkFjdGl2ZSAkc3RhdGUpIHsKICAgICAgICAgICAgJHByb2dyZXNzID0gU2V0LU9wU3RlcCAkRSAkaWR4IEB7IHBlcmNlbnQgPSBbaW50XSRpbmZvLnBlcmNlbnQgfQogICAgICAgICAgICBVcGRhdGUtRW50cnlQZXJjZW50ICRFCiAgICAgICAgICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkcHJvZ3Jlc3MKICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgfQogICAgICAgIGlmICgkc3RhdGUgLWVxIDcgLWFuZCBbaW50XSRpbmZvLmVycm9yQ29kZSAtZXEgMCkgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICAgICAgaWYgKCRzdGF0ZSAtZXEgOCkgeyBTdG9wLVN0ZXBGYWlsZWQgJEUgJFN0ZXAgJ2NhbmNlbGVkJyAnVGhlIGpvYiB3YXMgY2FuY2VsZWQuJzsgcmV0dXJuIH0KICAgICAgICAkdGV4dCA9IFtzdHJpbmddJGluZm8uZXJyb3JEZXNjcmlwdGlvbgogICAgICAgIGlmICgkdGV4dCAtZXEgJycpIHsgJHRleHQgPSAnVGhlIGpvYiBlbmRlZCB3aXRoIEh5cGVyLVYgZXJyb3IgY29kZSAnICsgW3N0cmluZ10kaW5mby5lcnJvckNvZGUgKyAnLicgfQogICAgICAgIFN0b3AtU3RlcEZhaWxlZCAkRSAkU3RlcCAnY29tbWFuZF9mYWlsZWQnICR0ZXh0CiAgICAgICAgcmV0dXJuCiAgICB9CiAgICAjIEEgc3RlcCB3aXRoIG5vIGpvYjogYXNrIGZvciBpdHMgZWZmZWN0LgogICAgJHNlZW4gPSBJbnZva2UtU3RlcEZ1bmN0aW9uICgnVGVzdC1TdGVwLScgKyAka2luZCArICctJyArICRuYW1lKSAkRSAkU3RlcCAkbnVsbAogICAgaWYgKFtzdHJpbmddJHNlZW4gLWVxICdkb25lJykgeyBDb21wbGV0ZS1TdGVwICRFICRTdGVwOyAkbnVsbCA9IFNhdmUtUnVubmVyRW50cnkgJEUgJHRydWU7IHJldHVybiB9CiAgICBpZiAoW3N0cmluZ10kc2VlbiAtZXEgJ2ZhaWxlZCcpIHsgU3RvcC1TdGVwRmFpbGVkICRFICRTdGVwICdjb21tYW5kX2ZhaWxlZCcgJ1RoZSBzdGVwIGRpZCBub3QgaGF2ZSB0aGUgZWZmZWN0IGl0IHNob3VsZC4nOyByZXR1cm4gfQogICAgaWYgKFRlc3QtU3RlcEF3YWl0ICRTdGVwKSB7IFVwZGF0ZS1Bd2FpdFByb2dyZXNzICRFICRTdGVwIH0KfQojIEFuIGF3YWl0IHN0ZXAncyBwcm9ncmVzczogd2hhdCBoYXMgYXJyaXZlZCAoR2V0LVByb2dyZXNzLUstTiksIHNhdmVkIG9ubHkgd2hlbiBpdCBncmV3LCBzbyB0aGF0IGEgbG9uZyBjb3B5IGtlZXBzIHRoZSBob2xkIGxpdmUgYW5kIGEKIyB3YWl0IHdpdGggbm90aGluZyBhcnJpdmluZyBkb2VzIG5vdCAodGhlIGhvbGQgdGhlbiBzdGFsbHMsIGFzIGZvciBhbnkgc3RlcCB0aGF0IG1ha2VzIG5vIHByb2dyZXNzKS4KZnVuY3Rpb24gVXBkYXRlLUF3YWl0UHJvZ3Jlc3MoJEUsICRTdGVwKSB7CiAgICAkZm4gPSAnR2V0LVByb2dyZXNzLScgKyBbc3RyaW5nXSRFLmtpbmQgKyAnLScgKyBbc3RyaW5nXSRTdGVwLm5hbWUKICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkZm4pKSB7IHJldHVybiB9CiAgICAkZ290ID0gJG51bGwKICAgIHRyeSB7ICRnb3QgPSBJbnZva2UtU3RlcEZ1bmN0aW9uICRmbiAkRSAkU3RlcCAkbnVsbCB9IGNhdGNoIHsgcmV0dXJuIH0KICAgIGlmICgkbnVsbCAtZXEgJGdvdCkgeyByZXR1cm4gfQogICAgJGJ5dGVzID0gW2xvbmddKEdldC1GaWVsZCAkZ290ICdieXRlcycpCiAgICAkdG90YWwgPSBbbG9uZ10oR2V0LUZpZWxkICRnb3QgJ3RvdGFsJykKICAgICRiZWZvcmUgPSBbbG9uZ10tMQogICAgJG9sZCA9IEdldC1Qcm9wICRTdGVwICdwcm9ncmVzcycKICAgIGlmICgkbnVsbCAtbmUgJG9sZCkgeyAkYmVmb3JlID0gW2xvbmddKEdldC1Qcm9wICRvbGQgJ2J5dGVzJykgfQogICAgaWYgKCRieXRlcyAtbGUgJGJlZm9yZSkgewogICAgICAgICMgTm90aGluZyBuZXcgYXJyaXZlZC4gQSBzdGVwIHRoYXQgc2F5cyBpdHMgd29yayBpcyBzdGlsbCBhbGl2ZSAoe2FsaXZlOiB0cnVlfTogYSBtb3ZlJ3MgbWVtb3J5IHBoYXNlIGNvcGllcyBubyBmaWxlLCBBRFItMDExNQogICAgICAgICMgVzMtM2EpIG1vdmVzIGl0cyBwcm9ncmVzcyB0aW1lIG9uY2UgYSBtaW51dGUsIHNvIHRoZSBob2xkIGRvZXMgbm90IHN0YWxsIHdoaWxlIEh5cGVyLVYgd29ya3MuCiAgICAgICAgaWYgKChHZXQtRmllbGQgJGdvdCAnYWxpdmUnKSAtbmUgJHRydWUpIHsgcmV0dXJuIH0KICAgICAgICAkYXQgPSBDb252ZXJ0VG8tVXRjVGltZSAoR2V0LVByb3AgJG9sZCAnYXQnKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGF0IC1hbmQgKFtkYXRldGltZV06OlV0Y05vdyAtICRhdCkuVG90YWxTZWNvbmRzIC1sdCA2MCkgeyByZXR1cm4gfQogICAgICAgICRieXRlcyA9ICRiZWZvcmUKICAgIH0KICAgICRwY3QgPSAwCiAgICBpZiAoJHRvdGFsIC1ndCAwKSB7ICRwY3QgPSBbaW50XVttYXRoXTo6TWluKDk5LCBbbWF0aF06OkZsb29yKDEwMCAqIFtkb3VibGVdJGJ5dGVzIC8gW2RvdWJsZV0kdG90YWwpKSB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJFN0ZXAuaW5kZXgpIEB7IHByb2dyZXNzID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGJ5dGVzID0gJGJ5dGVzOyB0b3RhbCA9ICR0b3RhbDsgYXQgPSAoR2V0LU5vd1RleHQpIH07IHBlcmNlbnQgPSAkcGN0IH0KICAgIFVwZGF0ZS1FbnRyeVBlcmNlbnQgJEUKICAgICRudWxsID0gU2F2ZS1SdW5uZXJFbnRyeSAkRSAkdHJ1ZQp9CgojIC0tLS0gcm9sbGluZyBiYWNrOiBlYWNoIHRvdWNoZWQgc3RlcCdzIHJvbGxiYWNrLCBuZXdlc3QgZmlyc3QsIGZyb20gdGhlIHNhZmUgc3RhdGU7IG5vdGhpbmcgaXMgZGVsZXRlZCBidXQgdGhyb3VnaCBSZW1vdmUtRmlsZVNhZmVseSAtLS0tCmZ1bmN0aW9uIFN0ZXAtUm9sbGJhY2soJEUpIHsKICAgICRzdGVwcyA9IEAoJEUuc3RlcHMpCiAgICAkcGVuZGluZyA9IEAoJHN0ZXBzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3BlbmRpbmcnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3NraXBwZWQnIC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtbmUgJ3JvbGxlZF9iYWNrJyB9KQogICAgaWYgKCRwZW5kaW5nLkNvdW50IC1lcSAwKSB7IFNldC1FbnRyeUVuZGVkICRFICdyb2xsZWRfYmFjayc7IHJldHVybiB9CiAgICAkc3RlcCA9ICRwZW5kaW5nWyRwZW5kaW5nLkNvdW50IC0gMV0KICAgICRyYiA9IEdldC1Qcm9wICRzdGVwICdyb2xsYmFjaycKICAgIGlmICgkbnVsbCAtbmUgJHJiIC1hbmQgW3N0cmluZ10kcmIgLW5lICcnKSB7CiAgICAgICAgJGlkcyA9IEdldC1TdGVwUm9sbGJhY2tJZHMgJEUKICAgICAgICAkbmFtZSA9ICdVbmRvLScgKyBbc3RyaW5nXSRyYgogICAgICAgIGlmICgtbm90IChUZXN0LVN0ZXBGdW5jdGlvbiAkbmFtZSkpIHsgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJ25vdF9zdXBwb3J0ZWQnICdUaGlzIHZlcnNpb24gb2YgdGhlIHJ1bm5lciBjYW5ub3QgdW5kbyB0aGF0IHN0ZXAuJzsgcmV0dXJuIH0KICAgICAgICB0cnkgeyAkbnVsbCA9IEludm9rZS1TdGVwRnVuY3Rpb24gJG5hbWUgJEUgJHN0ZXAgJGlkcyB9IGNhdGNoIHsKICAgICAgICAgICAgJHdoeSA9IENvbnZlcnRUby1TdG9wRXJyb3IgJF8KICAgICAgICAgICAgU2V0LUVudHJ5SW50ZXJydXB0ZWQgKFtzdHJpbmddJEUub3BJZCkgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICB9CiAgICAkbnVsbCA9IFNldC1PcFN0ZXAgJEUgKFtpbnRdJHN0ZXAuaW5kZXgpIEB7IHN0YXRlID0gJ3JvbGxlZF9iYWNrJzsgZW5kZWRBdCA9IChHZXQtTm93VGV4dCkgfQogICAgJG51bGwgPSBTYXZlLVJ1bm5lckVudHJ5ICRFICR0cnVlCn0KCiMgLS0tLSBvbmUgcGFzcyBvdmVyIG9uZSBlbnRyeSAtLS0tCmZ1bmN0aW9uIFN0ZXAtT3BFbnRyeSgkRSkgewogICAgaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdzdGFydGluZycgLWFuZCAkbnVsbCAtZXEgJEUuYWNrQXQpIHsKICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBTZXQtUHJvcCAkRSAnc3RhdGUnICdydW5uaW5nJwogICAgICAgIGlmICgkbnVsbCAtZXEgJEUuc3RhcnRlZEF0KSB7IFNldC1Qcm9wICRFICdzdGFydGVkQXQnIChHZXQtTm93VGV4dCkgfQogICAgICAgIGlmICgtbm90IChTYXZlLVJ1bm5lckVudHJ5ICRFICRmYWxzZSkpIHsgcmV0dXJuIH0KICAgICAgICAkRSA9IFJlYWQtT3BFbnRyeSAoW3N0cmluZ10kRS5vcElkKQogICAgfSBlbHNlaWYgKFtzdHJpbmddJEUuc3RhdGUgLWVxICdydW5uaW5nJyAtYW5kICRudWxsIC1lcSAkRS5hY2tBdCkgewogICAgICAgICMgQSBSZXN1bWUgb3IgUm9sbCBiYWNrIHNldCB0aGUgc3RhdGUgYW5kIGNsZWFyZWQgdGhlIGFja25vd2xlZGdlbWVudC4KICAgICAgICBTZXQtUHJvcCAkRSAnYWNrQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBpZiAoLW5vdCAoU2F2ZS1SdW5uZXJFbnRyeSAkRSAkZmFsc2UpKSB7IHJldHVybiB9CiAgICAgICAgJEUgPSBSZWFkLU9wRW50cnkgKFtzdHJpbmddJEUub3BJZCkKICAgIH0KICAgIGlmICgkbnVsbCAtZXEgJEUgLW9yIFtzdHJpbmddJEUuc3RhdGUgLW5lICdydW5uaW5nJykgeyByZXR1cm4gfQogICAgaWYgKC1ub3QgKEltcG9ydC1TdGVwc0ZvciAkRSkpIHsKICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAnZmlsZXNfY2hhbmdlZCcgJ1RoZSBzdGVwcyBmaWxlIG9mIHRoaXMgb3BlcmF0aW9uIGlzIG1pc3Npbmcgb3Igd2FzIGNoYW5nZWQuIE5vdGhpbmcgd2FzIHN0YXJ0ZWQuJwogICAgICAgIHJldHVybgogICAgfQogICAgaWYgKFtzdHJpbmddJEUuZGlyZWN0aW9uIC1lcSAncm9sbGJhY2snKSB7IFN0ZXAtUm9sbGJhY2sgJEU7IHJldHVybiB9CiAgICAkdG9kbyA9IEAoJEUuc3RlcHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZG9uZScgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnc2tpcHBlZCcgfSkKICAgIGlmICgkdG9kby5Db3VudCAtZXEgMCkgeyBTZXQtRW50cnlFbmRlZCAkRSAnc3VjY2VlZGVkJzsgcmV0dXJuIH0KICAgICRzdGVwID0gJHRvZG9bMF0KICAgIHN3aXRjaCAoW3N0cmluZ10kc3RlcC5zdGF0ZSkgewogICAgICAgICdwZW5kaW5nJyB7IFN0YXJ0LVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgICdydW5uaW5nJyB7IFdhdGNoLVN0ZXAgJEUgJHN0ZXAgfQogICAgICAgIGRlZmF1bHQgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAoW3N0cmluZ10kRS5vcElkKSAncnVubmVyX3N0b3BwZWQnICdBIHN0ZXAgd2FzIGxlZnQgaW4gYW4gdW5jbGVhciBzdGF0ZS4gTm90aGluZyB3YXMgc3RhcnRlZCBhZ2Fpbi4nIH0KICAgIH0KfQoKIyAtLS0tIGhvdXNla2VlcGluZzogdG9tYnN0b25lcywgb2xkIGZpbGVzLCBhIGhvbGQgd2hvc2UgZW50cnkgaXMgZ29uZSAtLS0tCmZ1bmN0aW9uIEludm9rZS1QcnVuaW5nIHsKICAgICRteCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgICAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAgICAgJGUgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRlIC1vciAoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIHsgY29udGludWUgfQogICAgICAgICAgICAkZW5kZWQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZS5lbmRlZEF0CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGVuZGVkIC1hbmQgKCRub3cgLSAkZW5kZWQpLlRvdGFsRGF5cyAtZ2UgMzApIHsKICAgICAgICAgICAgICAgIE5ldy1PcFN1YktleSAoJ1RvbWJzdG9uZXNcJyArICRpZCkKICAgICAgICAgICAgICAgIFNldC1PcFZhbHVlICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChOZXctT3BUb21ic3RvbmUgJGUpIC1Db21wcmVzcykKICAgICAgICAgICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGlkKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUb21ic3RvbmVzJykpIHsKICAgICAgICAgICAgJHQgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkdCA9IFJlYWQtT3BKc29uICgnVG9tYnN0b25lc1wnICsgJGlkKSAndG9tYnN0b25lJyB9IGNhdGNoIHsgJHQgPSAkbnVsbCB9CiAgICAgICAgICAgICRlbmRlZCA9ICRudWxsCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHQpIHsgJGVuZGVkID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICR0ICdlbmRlZEF0JykgfQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRlbmRlZCAtYW5kICgkbm93IC0gJGVuZGVkKS5Ub3RhbERheXMgLWdlIDM2NSkgeyBSZW1vdmUtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkaWQpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgIHRyeSB7ICRlID0gUmVhZC1PcEVudHJ5ICRpZCB9IGNhdGNoIHsgJGUgPSAkbnVsbCB9CiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGUgLW9yICgtbm90IChHZXQtRW50cnlPcGVuICRlKSAtYW5kIFtzdHJpbmddJGUuc3RhdGUgLW5lICdpbnRlcnJ1cHRlZCcpKSB7IFJlbW92ZS1Ib3N0SG9sZCAkaWQgfQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIFN0ZXBzIGZpbGVzIGFuZCBvbGRlciBydW5uZXIgZmlsZXMgdGhhdCBubyBvcGVuIGVudHJ5IGFuZCBubyB0YXNrIG5hbWVzIGFyZSByZW1vdmVkIChvbmx5IHRocm91Z2ggUmVtb3ZlLU93bkZpbGUpLgpmdW5jdGlvbiBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyhbc3RyaW5nW11dJEtlZXBTdGVwcykgewogICAgJGRpciA9IEdldC1SdW5uZXJGb2xkZXIKICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGRpciAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGYuTmFtZSAtbWF0Y2ggJ15odnJ1bi0oWzAtOWEtZl17OH0pXC5wczEkJykgewogICAgICAgICAgICBpZiAoJGYuTmFtZSAtbmUgKCdodnJ1bi0nICsgKFtzdHJpbmddJEh2UnVuU2hhKS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpKSB7ICRudWxsID0gUmVtb3ZlLU93bkZpbGUgJGYuRnVsbE5hbWUgfQogICAgICAgIH0gZWxzZWlmICgkZi5OYW1lIC1tYXRjaCAnLXN0ZXBzLShbMC05YS1mXXs4fSlcLnBzbTEkJykgewogICAgICAgICAgICBpZiAoQCgkS2VlcFN0ZXBzKSAtbm90Y29udGFpbnMgJE1hdGNoZXNbMV0pIHsgJG51bGwgPSBSZW1vdmUtT3duRmlsZSAkZi5GdWxsTmFtZSB9CiAgICAgICAgfQogICAgfQp9CiMgTm90aGluZyBvZiBvdXJzIGlzIGtlcHQgb25jZSB0aGUgYWdlbnQgaXMgZ29uZSBhbmQgbm90aGluZyBpcyBvcGVuOiB0aGUgdGFza3MsIHRoZSBmaWxlcywgdGhlIGpvdXJuYWwsIHRoZSBob2xkcy4KZnVuY3Rpb24gSW52b2tlLVNlbGZDbGVhbiB7CiAgICBpZiAoJG51bGwgLW5lIChHZXQtU2VydmljZSAtTmFtZSBFYXN5Uk1NQWdlbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7IHJldHVybiAkZmFsc2UgfQogICAgIyBBIHRydXN0IHRoYXQgaGFzIG5vdCBlbmRlZCBpcyBzdGlsbCB0byBiZSB0YWtlbiBiYWNrIGJ5IGl0cyBvd24gdGFzayAoQURSLTAxMTUgc2VjdGlvbiAyLjMpLCB3aGljaCBuZWVkcyBpdHMgcmVjb3JkLgogICAgaWYgKEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RydXN0JykuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICBmb3JlYWNoICgkaWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGUgPSBSZWFkLU9wRW50cnkgJGlkIH0gY2F0Y2ggeyAkZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRlIC1hbmQgKChHZXQtRW50cnlPcGVuICRlKSAtb3IgW3N0cmluZ10kZS5zdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB9CiAgICBmb3JlYWNoICgkdCBpbiBAKEdldC1TY2hlZHVsZWRUYXNrIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uVGFza05hbWUuU3RhcnRzV2l0aCgnRWFzeVJNTSBIeXBlci1WICcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkgfSkpIHsgUmVtb3ZlLVdvcmtUYXNrICR0LlRhc2tOYW1lIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEdldC1SdW5uZXJGb2xkZXIpIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkbnVsbCA9IFJlbW92ZS1Pd25GaWxlICRmLkZ1bGxOYW1lIH0KICAgICRudWxsID0gUmVtb3ZlLU93bkZpbGUgKEdldC1SdW5uZXJGb2xkZXIpCiAgICBSZW1vdmUtT3BSZWdpc3RyeQogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSB0aGUgbG9vcCAtLS0tCmZ1bmN0aW9uIFdyaXRlLVJ1bm5lckluZm8gewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICAgICAgJGluZm8gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGlkID0gJFBJRDsgc3RhcnRlZEF0ID0gKEdldC1Ob3dUZXh0KTsgaHZydW5TaGEgPSBbc3RyaW5nXSRIdlJ1blNoYTsgam91cm5hbFZlcnNpb24gPSAxIH0KICAgICAgICBTZXQtT3BWYWx1ZSAnJyAnUnVubmVyJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRpbmZvIC1Db21wcmVzcykKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJG14IH0KfQojIE9uZSBwYXNzOiBldmVyeSBvcGVuIGVudHJ5IGdldHMgb25lIHN0ZXAgb2Ygd29yay4gUmV0dXJucyBob3cgbWFueSBlbnRyaWVzIGFyZSBvcGVuIChydW5uaW5nLCBvciB3YWl0aW5nIHRvIGJlIGFja25vd2xlZGdlZCkuCmZ1bmN0aW9uIEludm9rZS1SdW5uZXJQYXNzKCRTZWVuKSB7CiAgICAkb3BlbiA9IDAKICAgIGZvcmVhY2ggKCRpZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdPcHMnKSkgewogICAgICAgICRlID0gJG51bGwKICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRlKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJFNlZW4uQ29udGFpbnNLZXkoJGlkKSAtYW5kIFtpbnRdJGUucmV2aXNpb24gLWx0IFtpbnRdJFNlZW5bJGlkXSkgewogICAgICAgICAgICBpZiAoR2V0LUVudHJ5T3BlbiAkZSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ2pvdXJuYWxfcm9sbGVkX2JhY2snICdUaGUgcmVjb3JkIG9mIHRoaXMgb3BlcmF0aW9uIHdlbnQgYmFjayB0byBhbiBlYXJsaWVyIHN0YXRlLiBOb3RoaW5nIHdhcyBzdGFydGVkIGFnYWluLicgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICAkU2VlblskaWRdID0gW2ludF0kZS5yZXZpc2lvbgogICAgICAgIGlmICgtbm90IChHZXQtRW50cnlPcGVuICRlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJG9wZW4rKwogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRlICdpbmxpbmUnKSkgewogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1Pd25lckFsaXZlICRlKSkgeyBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJ3J1bm5lcl9zdG9wcGVkJyAnVGhlIHNjcmlwdCB0aGF0IHJhbiB0aGlzIG9wZXJhdGlvbiBzdG9wcGVkIGJlZm9yZSBpdCBlbmRlZC4nIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgdHJ5IHsgU3RlcC1PcEVudHJ5ICRlIH0gY2F0Y2ggewogICAgICAgICAgICAkd2h5ID0gQ29udmVydFRvLVN0b3BFcnJvciAkXwogICAgICAgICAgICBTZXQtRW50cnlJbnRlcnJ1cHRlZCAkaWQgJHdoeS5jb2RlICR3aHkubWVzc2FnZQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkb3Blbgp9CmZ1bmN0aW9uIEludm9rZS1SdW5uZXJCb2R5IHsKICAgIFdyaXRlLVJ1bm5lckluZm8KICAgIEludm9rZS1TdGFydHVwU2NhbgogICAgJG51bGwgPSBXYWl0LUh5cGVyVlNlcnZpY2VzCiAgICAkc2VlbiA9IEB7fQogICAgJGlkbGUgPSAwCiAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRvcGVuID0gSW52b2tlLVJ1bm5lclBhc3MgJHNlZW4KICAgICAgICBpZiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRsYXN0UHJ1bmUpLlRvdGFsTWludXRlcyAtZ2UgNjApIHsKICAgICAgICAgICAgSW52b2tlLVBydW5pbmcKICAgICAgICAgICAgJGtlZXAgPSBAKCkKICAgICAgICAgICAgZm9yZWFjaCAoJGlkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgICAgICAgICAkZSA9ICRudWxsCiAgICAgICAgICAgICAgICB0cnkgeyAkZSA9IFJlYWQtT3BFbnRyeSAkaWQgfSBjYXRjaCB7ICRlID0gJG51bGwgfQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZSAtYW5kICgoR2V0LUVudHJ5T3BlbiAkZSkgLW9yIFtzdHJpbmddJGUuc3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpKSB7ICRrZWVwICs9IChbc3RyaW5nXSRlLnN0ZXBzU2hhKS5TdWJzdHJpbmcoMCwgW21hdGhdOjpNaW4oOCwgKFtzdHJpbmddJGUuc3RlcHNTaGEpLkxlbmd0aCkpIH0KICAgICAgICAgICAgfQogICAgICAgICAgICBSZW1vdmUtU3RhbGVSdW5uZXJGaWxlcyAka2VlcAogICAgICAgICAgICAkbGFzdFBydW5lID0gW2RhdGV0aW1lXTo6VXRjTm93CiAgICAgICAgfQogICAgICAgIGlmICgkb3BlbiAtZ3QgMCkgeyAkaWRsZSA9IDAgfSBlbHNlIHsgJGlkbGUgKz0gKEdldC1SdW5uZXJTZWNvbmRzKSB9CiAgICAgICAgaWYgKCRpZGxlIC1nZSAzMCkgewogICAgICAgICAgICBJbnZva2UtUHJ1bmluZwogICAgICAgICAgICBpZiAoSW52b2tlLVNlbGZDbGVhbikgeyByZXR1cm4gfQogICAgICAgICAgICByZXR1cm4KICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgKEdldC1SdW5uZXJTZWNvbmRzKQogICAgfQp9CmZ1bmN0aW9uIEludm9rZS1PcFJ1bm5lciB7CiAgICAkbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLVJ1bm5lcicKICAgICRnb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRnb3QgPSAkbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRnb3QgPSAkdHJ1ZSB9CiAgICBpZiAoLW5vdCAkZ290KSB7ICRteC5EaXNwb3NlKCk7IHJldHVybiB9CiAgICB0cnkgewogICAgICAgIHRyeSB7IEludm9rZS1SdW5uZXJCb2R5IH0gY2F0Y2ggewogICAgICAgICAgICAjIFRoZSBsb29wJ3Mgb3duIGZhaWx1cmUgaXMga2VwdCBmb3Igd2hvZXZlciBsb29rcywgYW5kIHRoZSBuZXh0IHN0YXJ0IG9mIHRoZSBydW5uZXIgYmVnaW5zIHdpdGggdGhlIHN0YXJ0dXAgc2Nhbi4KICAgICAgICAgICAgdHJ5IHsgU2V0LU9wVmFsdWUgJycgJ1J1bm5lckVycm9yJyAoKEdldC1Ob3dUZXh0KSArICcgJyArIFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9IGZpbmFsbHkgewogICAgICAgIHRyeSB7ICRteC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJG14LkRpc3Bvc2UoKQogICAgfQp9CiMgV2hhdCB0aGUgdGFzaydzIGNvbW1hbmQgc2V0IChIdiB2YXJpYWJsZXMpIHNheXMgdG8gZG86IHRoZSBydW5uZXIsIG9yIG9uZSB3b3JrIHRhc2suCmZ1bmN0aW9uIFN0YXJ0LUh2RW50cnkgewogICAgJG1vZGUgPSBHZXQtVmFyaWFibGUgLU5hbWUgSHZNb2RlIC1WYWx1ZU9ubHkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmIChbc3RyaW5nXSRtb2RlIC1lcSAnd29yaycpIHsKICAgICAgICBJbnZva2UtT3BXb3JrIChbc3RyaW5nXShHZXQtVmFyaWFibGUgLU5hbWUgSHZPcCAtVmFsdWVPbmx5KSkgKFtpbnRdKEdldC1WYXJpYWJsZSAtTmFtZSBIdlN0ZXAgLVZhbHVlT25seSkpCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBJbnZva2UtT3BSdW5uZXIKfQoKU3RhcnQtSHZFbnRyeQo='))
$HvRunSha = 'c7fe12da1576a8bbd83761b3563173615ea06468e9895f358af29ab1122600b4'
$HvStepsPrefix = 'transfer'
$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('IyBXUC1UOiB0aGUgc3RlcHMgb2YgdGhlIHRyYW5zZmVyIHBhY2thZ2UncyBvcGVyYXRpb25zIChBRFItMDA5OSBzZWN0aW9uIDFiLjU7IGNvbnRyYWN0IHNlY3Rpb24gNi42KS4gVGhlIHJ1bm5lciBpbXBvcnRzIHRoaXMgZmlsZSBieSBpdHMgU0hBLTI1NiBhbmQgY2FsbHMKIyBJbnZva2UtU3RlcC08a2luZD4tPHN0ZXA+LCBUZXN0LVN0ZXAtLi4uLCBVbmRvLTxyb2xsYmFjaz4gYW5kIEdldC1TYWZlLTxraW5kPi4gSXQgcnVucyBhcyBTWVNURU0gaW4gdGhlIHJ1bm5lciwgd2hpY2ggaGFzIG5vICRwOiBub3RoaW5nIGhlcmUgcmVhZHMgYSBwYXJhbWV0ZXIuCgojID09PT0gcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmVzIChXUC1UKTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIFRoZSBzdGVwcyBmaWxlIHJ1bnMgaW4gdGhlIHJ1bm5lciwgd2hlcmUgdGhlcmUgaXMgbm8gJHAsIHNvIG5vdGhpbmcgaGVyZSByZWFkcyBhIHBhcmFtZXRlcjogZXZlcnkgdmFsdWUgY29tZXMgaW4gYXMgYW4gYXJndW1lbnQuCmZ1bmN0aW9uIENvbnZlcnRUby1UeENpbVRleHQoJEluc3RhbmNlKSB7CiAgICAkc2VyID0gW01pY3Jvc29mdC5NYW5hZ2VtZW50LkluZnJhc3RydWN0dXJlLlNlcmlhbGl6YXRpb24uQ2ltU2VyaWFsaXplcl06OkNyZWF0ZSgpCiAgICAkYnl0ZXMgPSAkc2VyLlNlcmlhbGl6ZSgkSW5zdGFuY2UsIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5TZXJpYWxpemF0aW9uLkluc3RhbmNlU2VyaWFsaXphdGlvbk9wdGlvbnNdOjpOb25lKQogICAgcmV0dXJuIFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVuaWNvZGUuR2V0U3RyaW5nKCRieXRlcykKfQpmdW5jdGlvbiBHZXQtVHhTZXJ2aWNlIHsKICAgIHJldHVybiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1hbmFnZW1lbnRTZXJ2aWNlKVswXQp9CiMgVGhlIHN5c3RlbSBvZiBhIGNsYXNzIChNc3ZtX0NvbXB1dGVyU3lzdGVtLCBvciBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBmb3IgYSBwbGFubmVkIFZNKSB3aG9zZSBuYW1lIGlzIHRoaXMgSUQsIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtVHhTeXN0ZW0oW3N0cmluZ10kSWQsIFtzdHJpbmddJENsYXNzKSB7CiAgICAkd2FudCA9ICRJZC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgJENsYXNzKSkgewogICAgICAgIGlmICgoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWVxICR3YW50KSB7IHJldHVybiAkcyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhKb2JJZCgkUmVzdWx0KSB7CiAgICAkam9iID0gR2V0LVByb3AgJFJlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1lcSAkam9iKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10oR2V0LVByb3AgJGpvYiAnSW5zdGFuY2VJRCcpCn0KIyBUaGUgZXJyb3JzIGEgZmFpbGVkIG9yIHdhcm5lZCBqb2IgbGlzdHMgKEdldEVycm9yRXgpOiB7Y29kZSwgbWVzc2FnZSwgc291cmNlfS4gY29kZSBpcyBIeXBlci1WJ3Mgb3duIG1lc3NhZ2UgbnVtYmVyLgpmdW5jdGlvbiBHZXQtVHhKb2JJdGVtcygkSm9iKSB7CiAgICAkaXRlbXMgPSBAKCkKICAgIHRyeSB7CiAgICAgICAgJGUgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkSm9iIC1NZXRob2ROYW1lIEdldEVycm9yRXggLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBmb3JlYWNoICgkdCBpbiBAKCRlLkVycm9ycykpIHsKICAgICAgICAgICAgJHggPSBbeG1sXShbc3RyaW5nXSR0KQogICAgICAgICAgICAkY29kZSA9IDAKICAgICAgICAgICAgJG1zZyA9ICcnCiAgICAgICAgICAgICRzcmMgPSAnJwogICAgICAgICAgICBmb3JlYWNoICgkcHIgaW4gQCgkeC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICR2ID0gJycKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJHByLlBTT2JqZWN0LlByb3BlcnRpZXNbJ1ZBTFVFJ10pIHsgJHYgPSBbc3RyaW5nXSRwci5WQUxVRSB9CiAgICAgICAgICAgICAgICAkbiA9IFtzdHJpbmddJHByLk5BTUUKICAgICAgICAgICAgICAgIGlmICgkbiAtZXEgJ01lc3NhZ2VJRCcpIHsgJG0gPSAwOyBpZiAoW2ludF06OlRyeVBhcnNlKCR2LCBbcmVmXSRtKSkgeyAkY29kZSA9ICRtIH0gfQogICAgICAgICAgICAgICAgZWxzZWlmICgkbiAtZXEgJ01lc3NhZ2UnKSB7ICRtc2cgPSAkdiB9CiAgICAgICAgICAgICAgICBlbHNlaWYgKCRuIC1lcSAnRXJyb3JTb3VyY2UnKSB7ICRzcmMgPSAkdiB9CiAgICAgICAgICAgIH0KICAgICAgICAgICAgJGl0ZW1zICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGNvZGU7IG1lc3NhZ2UgPSAkbXNnOyBzb3VyY2UgPSAkc3JjIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICByZXR1cm4gQCgkaXRlbXMpCn0KIyBXYWl0cyBhdCBtb3N0ICRTZWNvbmRzIGZvciBhIGpvYiB0aGF0IGEgQ0lNIG1ldGhvZCBzdGFydGVkLCByZWFkIGJ5IGl0cyBJRC4gSXQgb25seSB3YXRjaGVzOiBub3RoaW5nIGhlcmUgY2FuY2VscyBhIGpvYi4KIyB7ZG9uZSwgc3RhdGUsIGVycm9yQ29kZSwgdGV4dCwgaXRlbXN9OiBkb25lIGlzIGZhbHNlIHdoZW4gdGhlIGpvYiBpcyBzdGlsbCBnb2luZyBvciBjYW4gbm8gbG9uZ2VyIGJlIGZvdW5kLgpmdW5jdGlvbiBXYWl0LVR4Sm9iKFtzdHJpbmddJEpvYklkLCBbaW50XSRTZWNvbmRzKSB7CiAgICAkdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygkU2Vjb25kcykKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRqID0gR2V0LUpvYkJ5SWQgJEpvYklkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gMDsgZXJyb3JDb2RlID0gMDsgdGV4dCA9ICcnOyBpdGVtcyA9IEAoKSB9IH0KICAgICAgICAkc3RhdGUgPSBbaW50XSRqLkpvYlN0YXRlCiAgICAgICAgaWYgKC1ub3QgKFRlc3QtSm9iQWN0aXZlICRzdGF0ZSkpIHsKICAgICAgICAgICAgJGl0ZW1zID0gQCgpCiAgICAgICAgICAgIGlmICgkc3RhdGUgLW5lIDcpIHsgJGl0ZW1zID0gQChHZXQtVHhKb2JJdGVtcyAkaikgfQogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkdHJ1ZTsgc3RhdGUgPSAkc3RhdGU7IGVycm9yQ29kZSA9IFtpbnRdJGouRXJyb3JDb2RlOyB0ZXh0ID0gW3N0cmluZ10kai5FcnJvckRlc2NyaXB0aW9uOyBpdGVtcyA9ICRpdGVtcyB9CiAgICAgICAgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICR1bnRpbCkgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGRvbmUgPSAkZmFsc2U7IHN0YXRlID0gJHN0YXRlOyBlcnJvckNvZGUgPSAwOyB0ZXh0ID0gJyc7IGl0ZW1zID0gQCgpIH0gfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KIyBUaGUgYW5zd2VyIG9mIGEgQ0lNIG1ldGhvZCB0aGF0IG11c3QgZmluaXNoIHdpdGhpbiAkU2Vjb25kczogMCBvciBhIGpvYiB0aGF0IGVuZGVkIHdlbGwgaXMgJG51bGw7IGFueXRoaW5nIGVsc2UgaXMgdGhlIHdhaXQncyByZXN1bHQuCmZ1bmN0aW9uIENvbXBsZXRlLVR4Q2FsbCgkUmVzdWx0LCBbaW50XSRTZWNvbmRzKSB7CiAgICAkcnYgPSBbaW50XSRSZXN1bHQuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkcnYgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlICRydiB9CiAgICAkdyA9IFdhaXQtVHhKb2IgKEdldC1UeEpvYklkICRSZXN1bHQpICRTZWNvbmRzCiAgICBpZiAoJHcuZG9uZSAtYW5kICR3LnN0YXRlIC1lcSA3KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJHcKfQpmdW5jdGlvbiBHZXQtVHhTZXR0aW5ncygkUGxhbm5lZCkgewogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkUGxhbm5lZCAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1SZXN1bHRDbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEpKSB7IHJldHVybiAkcyB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBHZXQtVHhQYXJ0cygkU2V0dGluZ3MsIFtzdHJpbmddJENsYXNzKSB7CiAgICByZXR1cm4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkU2V0dGluZ3MgLUFzc29jaWF0aW9uIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhQ29tcG9uZW50IC1SZXN1bHRDbGFzc05hbWUgJENsYXNzKQp9CiMgQ2hhbmdlcyBvbmUgcmVzb3VyY2Ugc2V0dGluZyBvZiBhIHBsYW5uZWQgVk0gKGEgZGlzaydzIGZpbGUsIGFuIGFkYXB0ZXIncyBzd2l0Y2gpIGFuZCB3YWl0cyBmb3IgSHlwZXItViB0byBmaW5pc2guCmZ1bmN0aW9uIFNldC1UeFJlc291cmNlKCRJbnN0YW5jZSkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgTW9kaWZ5UmVzb3VyY2VTZXR0aW5ncyAtQXJndW1lbnRzIEB7IFJlc291cmNlU2V0dGluZ3MgPSBAKENvbnZlcnRUby1UeENpbVRleHQgJEluc3RhbmNlKSB9IC1FcnJvckFjdGlvbiBTdG9wCiAgICAkdyA9IENvbXBsZXRlLVR4Q2FsbCAkciA2MAogICAgaWYgKCRudWxsIC1uZSAkdykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViBjb3VsZCBub3QgY2hhbmdlIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZS4nIH0KfQojIERlc3Ryb3lzIGEgcGxhbm5lZCBWTSBieSBpdHMgSUQ6IG9ubHkgYSBNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbSBpcyBldmVyIGxvb2tlZCBhdCwgbmV2ZXIgYSByZWdpc3RlcmVkIFZNLiBUcnVlIHdoZW4gaXQgaXMgZ29uZS4KZnVuY3Rpb24gUmVtb3ZlLVR4UGxhbm5lZChbc3RyaW5nXSRJZCkgewogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkSWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBEZXN0cm95U3lzdGVtIC1Bcmd1bWVudHMgQHsgQWZmZWN0ZWRTeXN0ZW0gPSAkc3lzIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDYwCiAgICByZXR1cm4gKCRudWxsIC1lcSAkdykKfQpmdW5jdGlvbiBUZXN0LVR4SW5zaWRlKFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJFJvb3QpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRSb290KSkgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmdWxsID0gJycKICAgICRiYXNlID0gJycKICAgIHRyeSB7CiAgICAgICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkUGF0aCkKICAgICAgICAkYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRSb290KS5UcmltRW5kKCdcJykgKyAnXCcKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkZnVsbC5TdGFydHNXaXRoKCRiYXNlLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKQp9CiMgV2hhdCBhIHBsYW5uZWQgVk0gYXR0YWNoZXM6IHtzZXR0aW5nLCBraW5kLCBwYXRofS4ga2luZCBpcyBkaXNrIChhIHZpcnR1YWwgaGFyZCBkaXNrKSwgcGFzc3Rocm91Z2ggKGEgcGh5c2ljYWwgZGlzaykgb3IgcmVtb3ZhYmxlIChhIERWRCBvciBmbG9wcHkgaW1hZ2UpLgpmdW5jdGlvbiBHZXQtVHhEaXNrcygkU2V0dGluZ3MpIHsKICAgICRyb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZCBpbiBAKEdldC1UeFBhcnRzICRTZXR0aW5ncyAnTXN2bV9TdG9yYWdlQWxsb2NhdGlvblNldHRpbmdEYXRhJykpIHsKICAgICAgICAkc3ViID0gW3N0cmluZ10kZC5SZXNvdXJjZVN1YlR5cGUKICAgICAgICAkcGF0aCA9ICcnCiAgICAgICAgJGhyID0gQCgkZC5Ib3N0UmVzb3VyY2UpCiAgICAgICAgaWYgKCRoci5Db3VudCAtZ3QgMCAtYW5kICRudWxsIC1uZSAkaHJbMF0pIHsgJHBhdGggPSBbc3RyaW5nXSRoclswXSB9CiAgICAgICAgJGtpbmQgPSAncmVtb3ZhYmxlJwogICAgICAgIGlmICgkc3ViLkluZGV4T2YoJ1ZpcnR1YWwgSGFyZCBEaXNrJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLWdlIDApIHsgJGtpbmQgPSAnZGlzaycgfQogICAgICAgIGVsc2VpZiAoJHN1Yi5JbmRleE9mKCdQaHlzaWNhbCBEaXNrJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLWdlIDApIHsgJGtpbmQgPSAncGFzc3Rocm91Z2gnIH0KICAgICAgICAkcm93cyArPSBbcHNjdXN0b21vYmplY3RdQHsgc2V0dGluZyA9ICRkOyBraW5kID0gJGtpbmQ7IHBhdGggPSAkcGF0aCB9CiAgICB9CiAgICByZXR1cm4gQCgkcm93cykKfQojIEEgZGlzayBmaWxlIGFuIGV4cG9ydCBtYWRlOiBpbiB0aGUgZm9sZGVyJ3MgIlZpcnR1YWwgSGFyZCBEaXNrcyIsIG9yIHRoZSBvbmUgZmlsZSBvZiB0aGF0IG5hbWUgYW55d2hlcmUgdW5kZXIgdGhlIGZvbGRlci4KZnVuY3Rpb24gRmluZC1UeERpc2tGaWxlKFtzdHJpbmddJFJvb3QsIFtzdHJpbmddJE5hbWUpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkTmFtZSkpIHsgcmV0dXJuICcnIH0KICAgICRkaXJlY3QgPSBKb2luLVBhdGggKEpvaW4tUGF0aCAkUm9vdCAnVmlydHVhbCBIYXJkIERpc2tzJykgJE5hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRkaXJlY3QgLVBhdGhUeXBlIExlYWYpIHsgcmV0dXJuICRkaXJlY3QgfQogICAgJGZvdW5kID0gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkUm9vdCAtUmVjdXJzZSAtRmlsZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7ICRfLk5hbWUuRXF1YWxzKCROYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSB9KQogICAgaWYgKCRmb3VuZC5Db3VudCAtZXEgMSkgeyByZXR1cm4gW3N0cmluZ10kZm91bmRbMF0uRnVsbE5hbWUgfQogICAgcmV0dXJuICcnCn0KIyBBbm90aGVyIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gdGhhdCB1c2VzIHRoZSBmaWxlICgnaW5fdXNlJyksIG5vdCBjb3VudGluZyB0aGUgcGxhbm5lZCBWTSBpdHNlbGY7ICcnIHdoZW4gbm9uZSBkb2VzLgpmdW5jdGlvbiBHZXQtVHhPdGhlclVzZSgkRnUsIFtzdHJpbmddJFBhdGgsIFtzdHJpbmddJFBsYW5uZWRJZCkgewogICAgJGMgPSAkUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBmb3JlYWNoICgka2V5IGluIEAoJEZ1LlJvb3RzLktleXMpKSB7CiAgICAgICAgJHIgPSAkRnUuUm9vdHNbJGtleV0KICAgICAgICBpZiAoW3N0cmluZ10kci5raW5kIC1lcSAncGxhbm5lZCcgLWFuZCBbc3RyaW5nXSRyLm93bmVyIC1lcSAkUGxhbm5lZElkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGtleSAtZXEgJGMpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIH0KICAgIGlmICgkRnUuRGlzay5GaWxlcy5Db250YWluc0tleSgkYykpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIHJldHVybiAnJwp9CiMgV2hlcmUgZWFjaCBmaWxlIHRoZSBwbGFubmVkIFZNIG5hbWVzIHJlYWxseSBpcy4gQW4gZXhwb3J0IGtlZXBzIHRoZSBkaXNrcycgb2xkLCBhYnNvbHV0ZSBwYXRocyBpbiBpdHMgY29uZmlndXJhdGlvbiwgc28gYSBkaXNrIGlzCiMgdGFrZW4gZnJvbSB0aGUgaW1wb3J0IGZvbGRlciAodGhlIGNvcHkgdGhlIGV4cG9ydCBtYWRlKSwgbmV2ZXIgZnJvbSB3aGVyZSB0aGUgb2xkIFZNIGtlcHQgaXQuIEV2ZXJ5IGRpc2sgbXVzdCBlbmQgdXAgaW5zaWRlIHRoZQojIGZvbGRlciwgYmUgYSB2aXJ0dWFsIGhhcmQgZGlzayBmaWxlLCBwYXNzIHRoZSBwYXRoIHJ1bGVzIGFuZCBiZSBubyBvdGhlciBWTSdzLiBBIERWRCBvciBmbG9wcHkgaW1hZ2Ugb3V0c2lkZSB0aGUgZm9sZGVyIGlzIGVqZWN0ZWQuCiMgUmV0dXJucyByb3dzIHtraW5kLCBuYW1lLCBwYXRoLCBzdGF0ZX07IHN0YXRlIGlzIG9rLCByZXBvaW50ZWQsIGVqZWN0ZWQsIG1pc3NpbmcsIG91dHNpZGUsIGluX3VzZSwgbm90X2FfZGlzayBvciBwYXNzdGhyb3VnaC4KIyAkQXBwbHkgd3JpdGVzIHRoZSByZXBvaW50cyBhbmQgZWplY3RzIChNb2RpZnlSZXNvdXJjZVNldHRpbmdzIG9uIHRoZSBwbGFubmVkIFZNKTsgbm90aGluZyBlbHNlIGNoYW5nZXMuCmZ1bmN0aW9uIFJlc29sdmUtVHhEaXNrcygkU2V0dGluZ3MsIFtzdHJpbmddJFJvb3QsICRGdSwgW3N0cmluZ10kUGxhbm5lZElkLCBbYm9vbF0kQXBwbHkpIHsKICAgICRvdXQgPSBAKCkKICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LVR4RGlza3MgJFNldHRpbmdzKSkgewogICAgICAgICRuYW1lID0gJycKICAgICAgICBpZiAoJGQucGF0aCAtbmUgJycpIHsgJG5hbWUgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZC5wYXRoKSB9CiAgICAgICAgJHN0YXRlID0gJ29rJwogICAgICAgICR3YW50ID0gJGQucGF0aAogICAgICAgIGlmICgkZC5raW5kIC1lcSAncGFzc3Rocm91Z2gnKSB7CiAgICAgICAgICAgICRzdGF0ZSA9ICdwYXNzdGhyb3VnaCcKICAgICAgICB9IGVsc2VpZiAoJGQua2luZCAtZXEgJ3JlbW92YWJsZScpIHsKICAgICAgICAgICAgaWYgKCRkLnBhdGggLW5lICcnIC1hbmQgLW5vdCAoKFRlc3QtVHhJbnNpZGUgJGQucGF0aCAkUm9vdCkgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZC5wYXRoIC1QYXRoVHlwZSBMZWFmKSkpIHsKICAgICAgICAgICAgICAgICRzdGF0ZSA9ICdlamVjdGVkJwogICAgICAgICAgICAgICAgaWYgKCRBcHBseSkgeyAkZC5zZXR0aW5nLkhvc3RSZXNvdXJjZSA9IEAoKTsgU2V0LVR4UmVzb3VyY2UgJGQuc2V0dGluZyB9CiAgICAgICAgICAgIH0KICAgICAgICB9IGVsc2UgewogICAgICAgICAgICAkd2FudCA9ICcnCiAgICAgICAgICAgIGlmICgkZC5wYXRoIC1uZSAnJyAtYW5kIChUZXN0LVR4SW5zaWRlICRkLnBhdGggJFJvb3QpIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGQucGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgJHdhbnQgPSAkZC5wYXRoIH0gZWxzZSB7ICR3YW50ID0gRmluZC1UeERpc2tGaWxlICRSb290ICRuYW1lIH0KICAgICAgICAgICAgaWYgKCR3YW50IC1lcSAnJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ291dHNpZGUnCiAgICAgICAgICAgICAgICBpZiAoJGQucGF0aCAtbmUgJycgLWFuZCAoVGVzdC1UeEluc2lkZSAkZC5wYXRoICRSb290KSkgeyAkc3RhdGUgPSAnbWlzc2luZycgfQogICAgICAgICAgICB9IGVsc2VpZiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCR3YW50KS5Ub0xvd2VySW52YXJpYW50KCkgLW5vdG1hdGNoICdeXC4odmhkfHZoZHh8YXZoZHxhdmhkeCkkJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ25vdF9hX2Rpc2snCiAgICAgICAgICAgIH0gZWxzZWlmICgoR2V0LVBhdGhSZWFzb24gJHdhbnQpIC1uZSAnJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ291dHNpZGUnCiAgICAgICAgICAgIH0gZWxzZWlmICgoR2V0LVR4T3RoZXJVc2UgJEZ1ICR3YW50ICRQbGFubmVkSWQpIC1uZSAnJykgewogICAgICAgICAgICAgICAgJHN0YXRlID0gJ2luX3VzZScKICAgICAgICAgICAgfSBlbHNlaWYgKC1ub3QgJHdhbnQuRXF1YWxzKCRkLnBhdGgsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgICAgICAkc3RhdGUgPSAncmVwb2ludGVkJwogICAgICAgICAgICAgICAgaWYgKCRBcHBseSkgeyAkZC5zZXR0aW5nLkhvc3RSZXNvdXJjZSA9IEAoJHdhbnQpOyBTZXQtVHhSZXNvdXJjZSAkZC5zZXR0aW5nIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkb3V0ICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBraW5kID0gJGQua2luZDsgbmFtZSA9ICRuYW1lOyBwYXRoID0gJHdhbnQ7IHN0YXRlID0gJHN0YXRlIH0KICAgIH0KICAgIHJldHVybiBAKCRvdXQpCn0KIyBUaGUgYWRhcHRlcnMgb2YgYSBwbGFubmVkIFZNOiB7c2V0dGluZywgbmFtZSwgc3dpdGNoSWR9OyBzd2l0Y2hJZCBpcyB0aGUgR1VJRCBvZiB0aGUgc3dpdGNoIHRoZSBhZGFwdGVyIHdhcyBjb25uZWN0ZWQgdG8sIG9yICcnLgpmdW5jdGlvbiBHZXQtVHhBZGFwdGVycygkU2V0dGluZ3MpIHsKICAgICRyb3dzID0gQCgpCiAgICBmb3JlYWNoICgkbiBpbiBAKEdldC1UeFBhcnRzICRTZXR0aW5ncyAnTXN2bV9FdGhlcm5ldFBvcnRBbGxvY2F0aW9uU2V0dGluZ0RhdGEnKSkgewogICAgICAgICRociA9IEAoJG4uSG9zdFJlc291cmNlKQogICAgICAgICRyZWYgPSAnJwogICAgICAgIGlmICgkaHIuQ291bnQgLWd0IDAgLWFuZCAkbnVsbCAtbmUgJGhyWzBdKSB7ICRyZWYgPSBbc3RyaW5nXSRoclswXSB9CiAgICAgICAgJHNpZCA9ICcnCiAgICAgICAgJG0gPSBbcmVnZXhdOjpNYXRjaCgkcmVmLCAnTmFtZT0iKFswLTlBLUZhLWZdezh9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezR9LVswLTlBLUZhLWZdezEyfSkiJykKICAgICAgICBpZiAoJG0uU3VjY2VzcykgeyAkc2lkID0gJG0uR3JvdXBzWzFdLlZhbHVlLlRvTG93ZXJJbnZhcmlhbnQoKSB9CiAgICAgICAgJHJvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IHNldHRpbmcgPSAkbjsgbmFtZSA9IFtzdHJpbmddJG4uRWxlbWVudE5hbWU7IHN3aXRjaElkID0gJHNpZCB9CiAgICB9CiAgICByZXR1cm4gQCgkcm93cykKfQpmdW5jdGlvbiBHZXQtVHhTd2l0Y2hJZHMgewogICAgJHNldCA9IEB7fQogICAgZm9yZWFjaCAoJHMgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxFdGhlcm5ldFN3aXRjaCkpIHsgJHNldFsoW3N0cmluZ10kcy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCldID0gJHRydWUgfQogICAgcmV0dXJuICRzZXQKfQpmdW5jdGlvbiBHZXQtVHhTd2l0Y2hSZWYoW3N0cmluZ10kU3dpdGNoSWQpIHsKICAgIHJldHVybiAoJ1xcJyArIFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lICsgJ1xyb290XHZpcnR1YWxpemF0aW9uXHYyOk1zdm1fVmlydHVhbEV0aGVybmV0U3dpdGNoLkNyZWF0aW9uQ2xhc3NOYW1lPSJNc3ZtX1ZpcnR1YWxFdGhlcm5ldFN3aXRjaCIsTmFtZT0iJyArICRTd2l0Y2hJZC5Ub1VwcGVySW52YXJpYW50KCkgKyAnIicpCn0KIyBBbiBhZGFwdGVyIHdob3NlIHN3aXRjaCBpcyBub3Qgb24gdGhpcyBob3N0IGlzIGNvbm5lY3RlZCB0byAkU3dpdGNoSWQsIG9yIGxlZnQgZGlzY29ubmVjdGVkIHdoZW4gdGhhdCBpcyAnJy4gUmV0dXJucyByb3dzIHtuYW1lLCBzd2l0Y2hJZCwgc3dpdGNoTWlzc2luZ30uCmZ1bmN0aW9uIFNldC1UeEFkYXB0ZXJzKCRTZXR0aW5ncywgW3N0cmluZ10kU3dpdGNoSWQsIFtib29sXSRBcHBseSkgewogICAgJGtub3duID0gR2V0LVR4U3dpdGNoSWRzCiAgICAkcm93cyA9IEAoKQogICAgZm9yZWFjaCAoJGEgaW4gQChHZXQtVHhBZGFwdGVycyAkU2V0dGluZ3MpKSB7CiAgICAgICAgJG1pc3NpbmcgPSAoJGEuc3dpdGNoSWQgLW5lICcnIC1hbmQgLW5vdCAka25vd24uQ29udGFpbnNLZXkoJGEuc3dpdGNoSWQpKQogICAgICAgIGlmICgkbWlzc2luZyAtYW5kICRBcHBseSkgewogICAgICAgICAgICAjIExlZnQgd2l0aCBubyBzd2l0Y2gsIHRoZSBjb25uZWN0aW9uIGlzIHR1cm5lZCBvZmYgdG9vIChFbmFibGVkU3RhdGUgMywgYXMgRGlzY29ubmVjdC1WTU5ldHdvcmtBZGFwdGVyIGxlYXZlcyBpdCk6IGFuCiAgICAgICAgICAgICMgZW5hYmxlZCBjb25uZWN0aW9uIHRvIG5vIHN3aXRjaCBpcyBvbmUgSHlwZXItViByZWZ1c2VzIHRvIHJlZ2lzdGVyIG9uIGEgaG9zdCB0aGF0IGhhcyBubyBzd2l0Y2ggYXQgYWxsLgogICAgICAgICAgICBpZiAoJFN3aXRjaElkIC1uZSAnJykgeyAkYS5zZXR0aW5nLkhvc3RSZXNvdXJjZSA9IEAoR2V0LVR4U3dpdGNoUmVmICRTd2l0Y2hJZCk7ICRhLnNldHRpbmcuRW5hYmxlZFN0YXRlID0gW3VpbnQxNl0yIH0gZWxzZSB7ICRhLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgpOyAkYS5zZXR0aW5nLkVuYWJsZWRTdGF0ZSA9IFt1aW50MTZdMyB9CiAgICAgICAgICAgIFNldC1UeFJlc291cmNlICRhLnNldHRpbmcKICAgICAgICB9CiAgICAgICAgJHJvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG5hbWUgPSAkYS5uYW1lOyBzd2l0Y2hJZCA9ICRhLnN3aXRjaElkOyBzd2l0Y2hNaXNzaW5nID0gJG1pc3NpbmcgfQogICAgfQogICAgcmV0dXJuIEAoJHJvd3MpCn0KIyBJbXBvcnRzIGEgY29uZmlndXJhdGlvbiBmaWxlIGFzIGEgcGxhbm5lZCBWTSAobm90aGluZyBpcyByZWdpc3RlcmVkKS4gJE5ld0lkIGFza3MgSHlwZXItViBmb3IgYSBuZXcgaWRlbnRpZmllci4gUmV0dXJucyB0aGUgcGxhbm5lZAojIHN5c3RlbSwgb3Igc3RvcHMgd2l0aCB0aGUgcmVmdXNhbDsgYSBwbGFubmVkIFZNIHRoYXQgSHlwZXItViBtYWRlIGFuZCB0aGlzIGNhbm5vdCBuYW1lIGlzIG5ldmVyIGxlZnQgdW5rbm93bjogdGhlIGNhbGxlciBqb3VybmFscyBmaXJzdC4KZnVuY3Rpb24gSW1wb3J0LVR4UGxhbm5lZChbc3RyaW5nXSRWbWN4LCBbc3RyaW5nXSRTbmFwc2hvdHMsIFtib29sXSROZXdJZCkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgSW1wb3J0U3lzdGVtRGVmaW5pdGlvbiAtQXJndW1lbnRzIEB7IFN5c3RlbURlZmluaXRpb25GaWxlID0gJFZtY3g7IFNuYXBzaG90Rm9sZGVyID0gJFNuYXBzaG90czsgR2VuZXJhdGVOZXdTeXN0ZW1JZGVudGlmaWVyID0gJE5ld0lkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICR3ID0gQ29tcGxldGUtVHhDYWxsICRyIDEyMAogICAgaWYgKCRudWxsIC1uZSAkdykgewogICAgICAgICR3aHkgPSBbc3RyaW5nXSR3LnRleHQKICAgICAgICBmb3JlYWNoICgkaSBpbiBAKCR3Lml0ZW1zKSkgewogICAgICAgICAgICAkZmlyc3QgPSBbc3RyaW5nXSRpLm1lc3NhZ2UKICAgICAgICAgICAgaWYgKCRmaXJzdCAtbmUgJycpIHsgJHdoeSA9ICRmaXJzdDsgYnJlYWsgfQogICAgICAgIH0KICAgICAgICBpZiAoJHdoeSAtZXEgJycpIHsgJHdoeSA9ICdIeXBlci1WIGNvdWxkIG5vdCByZWFkIHRoYXQgdmlydHVhbCBtYWNoaW5lLicgfQogICAgICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICR3aHkKICAgIH0KICAgICRwbGFubmVkID0gR2V0LVByb3AgJHIgJ0ltcG9ydGVkU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkcGxhbm5lZCAtb3IgW3N0cmluZ10oR2V0LVByb3AgJHBsYW5uZWQgJ05hbWUnKSAtZXEgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgZGlkIG5vdCBzYXkgd2hpY2ggcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgaXQgbWFkZS4nIH0KICAgICRmb3VuZCA9IEdldC1UeFN5c3RlbSAoW3N0cmluZ10kcGxhbm5lZC5OYW1lKSAnTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0nCiAgICBpZiAoJG51bGwgLWVxICRmb3VuZCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHBsYW5uZWQgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCB0aGVyZS4nIH0KICAgIHJldHVybiAkZm91bmQKfQojIEh5cGVyLVYncyBvd24gY2hlY2sgb2YgYSBwbGFubmVkIFZNOiB0aGUgcHJvYmxlbXMgaXQgbGlzdHMsIGFzIHtjb2RlLCBtZXNzYWdlLCBzb3VyY2V9OyBub25lIG1lYW5zIGl0IGNhbiBiZSByZWdpc3RlcmVkLgpmdW5jdGlvbiBUZXN0LVR4UGxhbm5lZCgkUGxhbm5lZCkgewogICAgJHIgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAoR2V0LVR4U2VydmljZSkgLU1ldGhvZE5hbWUgVmFsaWRhdGVQbGFubmVkU3lzdGVtIC1Bcmd1bWVudHMgQHsgUGxhbm5lZFN5c3RlbSA9ICRQbGFubmVkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgICRydiA9IFtpbnRdJHIuUmV0dXJuVmFsdWUKICAgIGlmICgkcnYgLWVxIDApIHsgcmV0dXJuIEAoKSB9CiAgICBpZiAoJHJ2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkcnYgfQogICAgJHcgPSBXYWl0LVR4Sm9iIChHZXQtVHhKb2JJZCAkcikgMTIwCiAgICBpZiAoLW5vdCAkdy5kb25lKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIGRpZCBub3QgZmluaXNoIGNoZWNraW5nIHRoZSB2aXJ0dWFsIG1hY2hpbmUuIEZvbGxvdyBpdCBpbiBUYXNrcy4nIH0KICAgIGlmICgkdy5zdGF0ZSAtZXEgNykgeyByZXR1cm4gQCgpIH0KICAgICRpdGVtcyA9IEAoJHcuaXRlbXMpCiAgICBpZiAoJGl0ZW1zLkNvdW50IC1lcSAwKSB7ICRpdGVtcyA9IEAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAwOyBtZXNzYWdlID0gW3N0cmluZ10kdy50ZXh0OyBzb3VyY2UgPSAnJyB9KSB9CiAgICByZXR1cm4gJGl0ZW1zCn0KIyBUaGUgcmVmdXNhbHMgb2YgYW4gaW1wb3J0LCBpbiBvbmUgcGxhY2Ugc28gdGhlIHNjcmlwdHMgYW5kIHRoZSBzdGVwcyBzYXkgdGhlIHNhbWUgd29yZHMuCmZ1bmN0aW9uIEdldC1UeEJhZERpc2soJFJvd3MpIHsKICAgIGZvcmVhY2ggKCRyb3cgaW4gQCgkUm93cykpIHsKICAgICAgICBpZiAoQCgnbWlzc2luZycsICdvdXRzaWRlJywgJ2luX3VzZScsICdub3RfYV9kaXNrJywgJ3Bhc3N0aHJvdWdoJykgLWNvbnRhaW5zIFtzdHJpbmddJHJvdy5zdGF0ZSkgeyByZXR1cm4gJHJvdyB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQpmdW5jdGlvbiBTdG9wLVR4RGlza091dHNpZGUoJFJvdykgewogICAgJHdoYXQgPSBbc3RyaW5nXSRSb3cubmFtZQogICAgaWYgKCR3aGF0IC1lcSAnJykgeyAkd2hhdCA9ICdhIGRpc2snIH0KICAgIFN0b3AtV2l0aCAnaW1wb3J0X2Rpc2tfb3V0c2lkZScgKCdUaGUgY29uZmlndXJhdGlvbiBuYW1lcyBhIGRpc2sgdGhhdCBpcyBub3QgaW4gdGhlIGZvbGRlciB5b3UgY2hvc2UsIG9yIHRoYXQgYW5vdGhlciB2aXJ0dWFsIG1hY2hpbmUgdXNlcyAoJyArICR3aGF0ICsgJykuIE5vdGhpbmcgd2FzIHJlZ2lzdGVyZWQuJykKfQpmdW5jdGlvbiBTdG9wLVR4SW5jb21wYXRpYmxlKFtzdHJpbmddJE1lc3NhZ2UpIHsKICAgIGlmICgkTWVzc2FnZSAtZXEgJycpIHsgJE1lc3NhZ2UgPSAnSHlwZXItViByZXBvcnRzIGEgcHJvYmxlbSB3aXRoIHRoZSBjb25maWd1cmF0aW9uLicgfQogICAgU3RvcC1XaXRoICdpbXBvcnRfaW5jb21wYXRpYmxlJyAkTWVzc2FnZQp9CmZ1bmN0aW9uIFN0b3AtVHhDaGFuZ2VkIHsKICAgIFN0b3AtV2l0aCAnaW1wb3J0X2NoYW5nZWQnICdUaGUgdmlydHVhbCBtYWNoaW5lIGluIHRoYXQgZm9sZGVyIGlzIG5vdCB0aGUgb25lIHRoYXQgd2FzIGNoZWNrZWQuIENoZWNrIGl0IGFnYWluLicKfQojID09PT0gZW5kIG9mIHRoZSBzaGFyZWQgYmxvY2sgPT09PQojID09PT0gc2hhcmUgZXhwb3J0IGFuZCBpbXBvcnQgd2l0aCBjb3B5IChXMy01KTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIEEgc2hhcmUgaXMgcmVhY2hlZCBhcyB0aGlzIGNvbXB1dGVyJ3Mgb3duIGFjY291bnQuIE5vdGhpbmcgaGVyZSByZWFkcyBhIHBhcmFtZXRlcjogZXZlcnkgdmFsdWUgY29tZXMgaW4gYXMgYW4gYXJndW1lbnQuIENhbGwgdGhlc2Ugd2l0aAojIHBvc2l0aW9uYWwgYXJndW1lbnRzIG9ubHkuIEdldC1QYXRoUmVhc29uIGFuZCBSZW1vdmUtRmlsZVNhZmVseSBhcmUgZm9yIGxvY2FsIGRpc2tzIG9ubHk7IGEgcGF0aCBvbiBhIHNoYXJlIGhhcyBpdHMgb3duIHJ1bGVzIGJlbG93LgojIFxcc2VydmVyXHNoYXJlXGZvbGRlci4uLjoge3NlcnZlciwgc2hhcmUsIHNlZ21lbnRzfSwgb3IgJG51bGwgd2hlbiB0aGUgdGV4dCBpcyBub3Qgc3VjaCBhIHBhdGguCmZ1bmN0aW9uIEdldC1TaGFyZVBhcnRzKFtzdHJpbmddJFBhdGgpIHsKICAgICRtID0gW3JlZ2V4XTo6TWF0Y2goJFBhdGgsICdeXFxcXChbQS1aYS16MC05XVtBLVphLXowLTkuXy1dKilcXChbXlxcXSspKCg/OlxcW15cXF0rKSopXFw/JCcpCiAgICBpZiAoLW5vdCAkbS5TdWNjZXNzKSB7IHJldHVybiAkbnVsbCB9CiAgICAkc2VnbWVudHMgPSBAKCRtLkdyb3Vwc1szXS5WYWx1ZS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHNlcnZlciA9ICRtLkdyb3Vwc1sxXS5WYWx1ZTsgc2hhcmUgPSAkbS5Hcm91cHNbMl0uVmFsdWU7IHNlZ21lbnRzID0gJHNlZ21lbnRzIH0KfQojIFdoeSBvbmUgbmFtZSBvZiBhIHBhdGggY2Fubm90IGJlIHVzZWQsIG9yICcnLgpmdW5jdGlvbiBHZXQtU2hhcmVOYW1lUmVhc29uKFtzdHJpbmddJE5hbWUpIHsKICAgIGlmICgkTmFtZSAtZXEgJycgLW9yICROYW1lIC1lcSAnLicgLW9yICROYW1lIC1lcSAnLi4nIC1vciAkTmFtZS5FbmRzV2l0aCgnLicpIC1vciAkTmFtZS5FbmRzV2l0aCgnICcpKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgcGFydCB0aGF0IGlzIG5vdCBhIHBsYWluIG5hbWUuJyB9CiAgICBpZiAoJE5hbWUuSW5kZXhPZkFueShbY2hhcltdXUAoJ1snLCAnXScsICdgJywgJyonLCAnPycsICciJywgJzwnLCAnPicsICd8JywgJzonLCAnLycsICdcJykpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICBmb3JlYWNoICgkYyBpbiAkTmFtZS5Ub0NoYXJBcnJheSgpKSB7IGlmIChbY2hhcl06OklzQ29udHJvbCgkYykpIHsgcmV0dXJuICdUaGUgcGF0aCBoYXMgYSBjaGFyYWN0ZXIgdGhhdCBpcyBub3QgYWxsb3dlZC4nIH0gfQogICAgaWYgKCROYW1lIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgIHJldHVybiAnJwp9CiMgQSBmb2xkZXIgb24gYSBzaGFyZTogYSBzZXJ2ZXIgbmFtZSwgYSBzaGFyZSB0aGF0IGlzIG5vdCBhbiBhZG1pbmlzdHJhdGl2ZSBvbmUsIGFuZCBhdCBsZWFzdCBvbmUgZm9sZGVyIHVuZGVyIGl0LgpmdW5jdGlvbiBHZXQtU2hhcmVQYXRoUmVhc29uKFtzdHJpbmddJFBhdGgsIFtib29sXSRBbGxvd1N0YWdpbmcpIHsKICAgIGlmICgkUGF0aC5MZW5ndGggLWd0IDI2MCkgeyByZXR1cm4gJ1RoZSBwYXRoIGlzIHRvbyBsb25nLicgfQogICAgJHBhcnRzID0gR2V0LVNoYXJlUGFydHMgJFBhdGgKICAgIGlmICgkbnVsbCAtZXEgJHBhcnRzKSB7IHJldHVybiAnVXNlIGEgZm9sZGVyIG9uIGEgc2hhcmUsIGFzIFxcc2VydmVyXHNoYXJlXGZvbGRlci4nIH0KICAgIGlmICgkcGFydHMuc2hhcmUgLW1hdGNoICdeKFtBLVphLXpdfEFETUlOfElQQ3xQUklOVHxGQVgpXCQkJykgeyByZXR1cm4gJ0FuIGFkbWluaXN0cmF0aXZlIHNoYXJlIGlzIG5vdCB1c2VkLicgfQogICAgaWYgKChHZXQtU2hhcmVOYW1lUmVhc29uICRwYXJ0cy5zaGFyZSkgLW5lICcnKSB7IHJldHVybiAnVGhlIHNoYXJlIG5hbWUgaXMgbm90IHZhbGlkLicgfQogICAgaWYgKCRwYXJ0cy5zZWdtZW50cy5Db3VudCAtbHQgMSkgeyByZXR1cm4gJ0Nob29zZSBhIGZvbGRlciBpbnNpZGUgdGhlIHNoYXJlLCBub3QgdGhlIHNoYXJlIGl0c2VsZi4nIH0KICAgIGZvcmVhY2ggKCRzZWcgaW4gJHBhcnRzLnNlZ21lbnRzKSB7CiAgICAgICAgJHdoeSA9IEdldC1TaGFyZU5hbWVSZWFzb24gJHNlZwogICAgICAgIGlmICgkd2h5IC1uZSAnJykgeyByZXR1cm4gJHdoeSB9CiAgICAgICAgaWYgKC1ub3QgJEFsbG93U3RhZ2luZyAtYW5kICRzZWcuU3RhcnRzV2l0aCgnLmVhc3lybW0tcGFydGlhbC0nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGhvbGRzIGEgZmlsZSB0aGF0IGlzIHN0aWxsIGJlaW5nIHdyaXR0ZW4sIGFuZCBpcyBub3QgdXNlZC4nIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgV2hldGhlciBhIGZvbGRlciBvZiBhIHNoYXJlIGNhbiBiZSByZWFkOyBhIHNoYXJlIHRoaXMgY29tcHV0ZXIncyBhY2NvdW50IG1heSBub3Qgb3BlbiBhbnN3ZXJzIGFzIG9uZSB0aGF0IGlzIG5vdCB0aGVyZS4KZnVuY3Rpb24gVGVzdC1TaGFyZUZvbGRlcihbc3RyaW5nXSRQYXRoKSB7CiAgICB0cnkgeyByZXR1cm4gKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJFBhdGggLVBhdGhUeXBlIENvbnRhaW5lciAtRXJyb3JBY3Rpb24gU3RvcCkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIE9wZW4tU2hhcmVGb2xkZXIoW3N0cmluZ10kUGF0aCkgewogICAgaWYgKFRlc3QtU2hhcmVGb2xkZXIgJFBhdGgpIHsgcmV0dXJuIH0KICAgICRwYXJ0cyA9IEdldC1TaGFyZVBhcnRzICRQYXRoCiAgICBpZiAoVGVzdC1TaGFyZUZvbGRlciAoJ1xcJyArICRwYXJ0cy5zZXJ2ZXIgKyAnXCcgKyAkcGFydHMuc2hhcmUpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhhdCBmb2xkZXIgaXMgbm90IG9uIHRoZSBzaGFyZS4gQ3JlYXRlIGl0IGZpcnN0LCBvciBjaGVjayB0aGUgbmFtZS4nIH0KICAgIFN0b3AtV2l0aCAnc2hhcmVfdW5yZWFjaGFibGUnICdUaGUgc2hhcmUgY291bGQgbm90IGJlIG9wZW5lZC4gVGhpcyBjb21wdXRlcicncyBvd24gYWNjb3VudCAodGhlIGNvbXB1dGVyIG5hbWUgZm9sbG93ZWQgYnkgJCkgbmVlZHMgcmlnaHRzIG9uIHRoZSBzaGFyZSBhbmQgb24gaXRzIGZvbGRlciwgYW5kIHRoZSBjb21wdXRlciB0aGF0IHNlcnZlcyBpdCBtdXN0IGFjY2VwdCBmaWxlIHNoYXJpbmcuJwp9CiMgV2hhdCB0aGUgY29ubmVjdGlvbiB0byB0aGUgc2hhcmUncyBzZXJ2ZXIgaXMsIGFzIHRoaXMgY29tcHV0ZXIncyBvd24gU01CIGNsaWVudCByZXBvcnRzIGl0IGFmdGVyIHRoZSBzaGFyZSB3YXMgb3BlbmVkOiBlbmNyeXB0ZWQsIHBsYWluIG9yCiMgdW5rbm93biAobm8gY29ubmVjdGlvbiBpcyBsaXN0ZWQsIHNvIG5vdGhpbmcgY2FuIGJlIHNhaWQpLgpmdW5jdGlvbiBHZXQtU2hhcmVFbmNyeXB0aW9uKFtzdHJpbmddJFBhdGgpIHsKICAgICRwYXJ0cyA9IEdldC1TaGFyZVBhcnRzICRQYXRoCiAgICAkZm91bmQgPSBAKCkKICAgIHRyeSB7ICRmb3VuZCA9IEAoR2V0LVNtYkNvbm5lY3Rpb24gLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5TZXJ2ZXJOYW1lKS5FcXVhbHMoJHBhcnRzLnNlcnZlciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLWFuZCAoW3N0cmluZ10kXy5TaGFyZU5hbWUpLkVxdWFscygkcGFydHMuc2hhcmUsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pIH0gY2F0Y2ggeyByZXR1cm4gJ3Vua25vd24nIH0KICAgIGlmICgkZm91bmQuQ291bnQgLWVxIDApIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICBmb3JlYWNoICgkYyBpbiAkZm91bmQpIHsgaWYgKCRjLkVuY3J5cHRlZCAtbmUgJHRydWUpIHsgcmV0dXJuICdwbGFpbicgfSB9CiAgICByZXR1cm4gJ2VuY3J5cHRlZCcKfQpmdW5jdGlvbiBBc3NlcnQtU2hhcmVFbmNyeXB0aW9uKFtzdHJpbmddJFBhdGgsIFtib29sXSRSZXF1aXJlKSB7CiAgICBpZiAoLW5vdCAkUmVxdWlyZSkgeyByZXR1cm4gfQogICAgJHN0YXRlID0gR2V0LVNoYXJlRW5jcnlwdGlvbiAkUGF0aAogICAgaWYgKCRzdGF0ZSAtZXEgJ2VuY3J5cHRlZCcpIHsgcmV0dXJuIH0KICAgIFN0b3AtV2l0aCAnc2hhcmVfdW5lbmNyeXB0ZWQnICdUaGlzIG9yZ2FuaXphdGlvbiBkb2VzIG5vdCBhbGxvdyB1bmVuY3J5cHRlZCBIeXBlci1WIHRyYWZmaWMsIGFuZCB0aGUgY29ubmVjdGlvbiB0byB0aGUgc2hhcmUgaXMgbm90IGVuY3J5cHRlZC4gVHVybiBvbiBlbmNyeXB0aW9uIGZvciB0aGUgc2hhcmUgb24gdGhlIGNvbXB1dGVyIHRoYXQgc2VydmVzIGl0LCB0aGVuIHRyeSBhZ2Fpbi4nCn0KZnVuY3Rpb24gVGVzdC1MaW5rSXRlbShbc3RyaW5nXSRQYXRoKSB7CiAgICB0cnkgeyByZXR1cm4gKChbaW50XVtTeXN0ZW0uSU8uRmlsZV06OkdldEF0dHJpYnV0ZXMoJFBhdGgpIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQojIFdoZXRoZXIgYW55IGZvbGRlciBvZiBhIHNoYXJlIHBhdGgsIGJlbG93IHRoZSBzaGFyZSBpdHNlbGYsIGlzIGEgbGluay4gVGhlIHNlcnZlciBmb2xsb3dzIGEgbGluaywgc28gYSBwYXRoIHRocm91Z2ggb25lIGlzIG5vdCB3aGF0IGl0IHNheXMuCmZ1bmN0aW9uIFRlc3QtU2hhcmVMaW5rVW5kZXIoW3N0cmluZ10kUGF0aCkgewogICAgJHBhcnRzID0gR2V0LVNoYXJlUGFydHMgJFBhdGgKICAgIGlmICgkbnVsbCAtZXEgJHBhcnRzKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAkd2FsayA9ICdcXCcgKyAkcGFydHMuc2VydmVyICsgJ1wnICsgJHBhcnRzLnNoYXJlCiAgICBmb3JlYWNoICgkc2VnIGluICRwYXJ0cy5zZWdtZW50cykgewogICAgICAgICR3YWxrID0gJHdhbGsgKyAnXCcgKyAkc2VnCiAgICAgICAgaWYgKFRlc3QtTGlua0l0ZW0gJHdhbGspIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFRoZSBmaWxlcyBhbmQgZm9sZGVycyB1bmRlciBhIGZvbGRlciBvZiBhIHNoYXJlLCBuZXZlciBnb2luZyBpbnRvIGEgbGluazoge2ZpbGVzLCBmb2xkZXJzLCBsaW5rc30uIEF0IG1vc3QgOCBsZXZlbHMgYW5kIDIsMDAwIGZpbGVzLgpmdW5jdGlvbiBBZGQtU2hhcmVUcmVlKFtzdHJpbmddJERpciwgJEFjYywgW2ludF0kRGVwdGgpIHsKICAgIGlmICgkRGVwdGggLWd0IDggLW9yICRBY2MuZmlsZXMuQ291bnQgLWd0IDIwMDApIHsgJEFjYy5saW5rcy5BZGQoJERpcikgfCBPdXQtTnVsbDsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RmlsZXMoJERpcikpIHsKICAgICAgICBpZiAoVGVzdC1MaW5rSXRlbSAkZikgeyBbdm9pZF0kQWNjLmxpbmtzLkFkZCgkZikgfSBlbHNlIHsgW3ZvaWRdJEFjYy5maWxlcy5BZGQoJGYpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRkIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJERpcikpIHsKICAgICAgICBpZiAoVGVzdC1MaW5rSXRlbSAkZCkgeyBbdm9pZF0kQWNjLmxpbmtzLkFkZCgkZCk7IGNvbnRpbnVlIH0KICAgICAgICBbdm9pZF0kQWNjLmZvbGRlcnMuQWRkKCRkKQogICAgICAgIEFkZC1TaGFyZVRyZWUgJGQgJEFjYyAoJERlcHRoICsgMSkKICAgIH0KfQpmdW5jdGlvbiBHZXQtU2hhcmVUcmVlKFtzdHJpbmddJFJvb3QpIHsKICAgICRhY2MgPSBbcHNjdXN0b21vYmplY3RdQHsgZmlsZXMgPSAoTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0KTsgZm9sZGVycyA9IChOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QpOyBsaW5rcyA9IChOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QpIH0KICAgIEFkZC1TaGFyZVRyZWUgJFJvb3QgJGFjYyAwCiAgICByZXR1cm4gJGFjYwp9CiMgVGhlIG9ubHkga2luZHMgb2YgZmlsZSBhbiBleHBvcnQgaG9sZHMsIGFuZCBzbyB0aGUgb25seSBvbmVzIGNvcGllZCBvciBkZWxldGVkLgpmdW5jdGlvbiBUZXN0LUV4cG9ydEZpbGVLaW5kKFtzdHJpbmddJFBhdGgpIHsKICAgIHJldHVybiAoQCgnLnZtY3gnLCAnLnZtcnMnLCAnLnZtZ3MnLCAnLnZzdicsICcuYmluJywgJy52aGQnLCAnLnZoZHgnLCAnLmF2aGQnLCAnLmF2aGR4JywgJy5pc28nKSAtY29udGFpbnMgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRQYXRoKS5Ub0xvd2VySW52YXJpYW50KCkpCn0KIyBBIGZpbGUgb2YgYSBtYW5pZmVzdCwgcmVsYXRpdmUgdG8gdGhlIGV4cG9ydCdzIGZvbGRlci4KZnVuY3Rpb24gR2V0LVNoYXJlUmVsYXRpdmVSZWFzb24oW3N0cmluZ10kUmVsKSB7CiAgICBpZiAoJFJlbCAtZXEgJycgLW9yICRSZWwuTGVuZ3RoIC1ndCAyMDAgLW9yICRSZWwuU3RhcnRzV2l0aCgnXCcpIC1vciAkUmVsLkVuZHNXaXRoKCdcJykpIHsgcmV0dXJuICdUaGUgbGlzdCBvZiBmaWxlcyBuYW1lcyBhIGZpbGUgdGhhdCBjYW5ub3QgYmUgdXNlZC4nIH0KICAgICRwYXJ0cyA9ICRSZWwuU3BsaXQoW2NoYXJbXV1AKCdcJykpCiAgICBpZiAoJHBhcnRzLkNvdW50IC1ndCA0KSB7IHJldHVybiAnVGhlIGxpc3Qgb2YgZmlsZXMgbmFtZXMgYSBmaWxlIHRoYXQgY2Fubm90IGJlIHVzZWQuJyB9CiAgICBmb3JlYWNoICgkc2VnIGluICRwYXJ0cykgeyBpZiAoKEdldC1TaGFyZU5hbWVSZWFzb24gJHNlZykgLW5lICcnIC1vciAkc2VnLlN0YXJ0c1dpdGgoJy5lYXN5cm1tLXBhcnRpYWwtJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICdUaGUgbGlzdCBvZiBmaWxlcyBuYW1lcyBhIGZpbGUgdGhhdCBjYW5ub3QgYmUgdXNlZC4nIH0gfQogICAgaWYgKC1ub3QgKFRlc3QtRXhwb3J0RmlsZUtpbmQgJFJlbCkpIHsgcmV0dXJuICdUaGUgbGlzdCBvZiBmaWxlcyBuYW1lcyBhIGtpbmQgb2YgZmlsZSB0aGF0IGFuIGV4cG9ydCBkb2VzIG5vdCBob2xkLicgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gU3RvcC1TaGFyZU1hbmlmZXN0KFtzdHJpbmddJFdoeSkgewogICAgU3RvcC1XaXRoICdzaGFyZV9tYW5pZmVzdF9pbnZhbGlkJyAoJ1RoZSBsaXN0IG9mIGZpbGVzIGluIHRoYXQgZm9sZGVyIChlYXN5cm1tLWV4cG9ydC5qc29uKSBpcyBub3QgdmFsaWQ6ICcgKyAkV2h5ICsgJyBOb3RoaW5nIHdhcyBjb3BpZWQuJykKfQojIFRoZSBsaXN0IG9mIGZpbGVzIHRoYXQgYW4gZXhwb3J0IHRvIGEgc2hhcmUgd3JpdGVzIGJlc2lkZSBpdHNlbGY6IHt2bUlkLCB2bU5hbWUsIGdlbmVyYXRpb24sIGZpbGVzOiBbe3BhdGgsIHNpemUsIHNoYTI1Nn1dLCB0b3RhbEJ5dGVzfS4KIyBJdCBpcyBkYXRhIGZyb20gYSBzaGFyZSwgc28gZXZlcnkgdmFsdWUgaXMgY2hlY2tlZCBiZWZvcmUgYW55dGhpbmcgaXMgZG9uZSB3aXRoIGl0LgpmdW5jdGlvbiBSZWFkLVNoYXJlTWFuaWZlc3QoW3N0cmluZ10kRm9sZGVyKSB7CiAgICAkZmlsZSA9ICRGb2xkZXIuVHJpbUVuZCgnXCcpICsgJ1xlYXN5cm1tLWV4cG9ydC5qc29uJwogICAgJHRoZXJlID0gJGZhbHNlCiAgICB0cnkgeyAkdGhlcmUgPSBUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaWxlIC1QYXRoVHlwZSBMZWFmIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkdGhlcmUgPSAkZmFsc2UgfQogICAgaWYgKC1ub3QgJHRoZXJlKSB7IFN0b3AtV2l0aCAnaW1wb3J0X25vX21hbmlmZXN0JyAnVGhhdCBmb2xkZXIgaGFzIG5vIGxpc3Qgb2YgZmlsZXMgKGVhc3lybW0tZXhwb3J0Lmpzb24pLiBPbmx5IGFuIGV4cG9ydCB0aGF0IEVhc3lSTU0gbWFkZSB0byBhIHNoYXJlIGNhbiBiZSBjb3BpZWQgZnJvbSBpdC4gQ29weSB0aGUgZm9sZGVyIHRvIHRoaXMgY29tcHV0ZXIgeW91cnNlbGYsIHRoZW4gaW1wb3J0IGl0IGZyb20gdGhlcmUuJyB9CiAgICBpZiAoKFRlc3QtTGlua0l0ZW0gJGZpbGUpIC1vciAoW1N5c3RlbS5JTy5GaWxlSW5mb10kZmlsZSkuTGVuZ3RoIC1ndCAxMDQ4NTc2KSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnaXQgaXMgYSBsaW5rIG9yIHRvbyBsYXJnZS4nIH0KICAgICRtID0gJG51bGwKICAgIHRyeSB7ICRtID0gQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtTeXN0ZW0uSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmaWxlKSkgfSBjYXRjaCB7ICRtID0gJG51bGwgfQogICAgaWYgKCRudWxsIC1lcSAkbSAtb3IgW3N0cmluZ10oR2V0LVByb3AgJG0gJ3ZlcnNpb24nKSAtbmUgJzEnKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnaXQgY2Fubm90IGJlIHJlYWQuJyB9CiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddKEdldC1Qcm9wICRtICd2bUlkJykpCiAgICAkbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wICRtICd2bU5hbWUnKQogICAgaWYgKCRpZCAtZXEgJycgLW9yICRuYW1lIC1lcSAnJyAtb3IgJG5hbWUuTGVuZ3RoIC1ndCAxMDAgLW9yIChHZXQtU2hhcmVOYW1lUmVhc29uICRuYW1lKSAtbmUgJycpIHsgU3RvcC1TaGFyZU1hbmlmZXN0ICd0aGUgdmlydHVhbCBtYWNoaW5lJydzIElEIG9yIG5hbWUgaXMgbm90IHZhbGlkLicgfQogICAgJGZpbGVzID0gQCgpCiAgICAkc2VlbiA9IEB7fQogICAgJHRvdGFsID0gW2xvbmddMAogICAgJGNvbmZpZ3MgPSAwCiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1Qcm9wICRtICdmaWxlcycpKSB7CiAgICAgICAgJHJlbCA9IFtzdHJpbmddKEdldC1Qcm9wICRmICdwYXRoJykKICAgICAgICBpZiAoKEdldC1TaGFyZVJlbGF0aXZlUmVhc29uICRyZWwpIC1uZSAnJykgeyBTdG9wLVNoYXJlTWFuaWZlc3QgKEdldC1TaGFyZVJlbGF0aXZlUmVhc29uICRyZWwpIH0KICAgICAgICBpZiAoJHNlZW4uQ29udGFpbnNLZXkoJHJlbC5Ub0xvd2VySW52YXJpYW50KCkpKSB7IFN0b3AtU2hhcmVNYW5pZmVzdCAnaXQgbmFtZXMgYSBmaWxlIHR3aWNlLicgfQogICAgICAgICRzZWVuWyRyZWwuVG9Mb3dlckludmFyaWFudCgpXSA9ICR0cnVlCiAgICAgICAgJHNpemUgPSBbbG9uZ10tMQogICAgICAgIHRyeSB7ICRzaXplID0gW2xvbmddKEdldC1Qcm9wICRmICdzaXplJykgfSBjYXRjaCB7ICRzaXplID0gLTEgfQogICAgICAgICRoYXNoID0gKFtzdHJpbmddKEdldC1Qcm9wICRmICdzaGEyNTYnKSkuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgaWYgKCRzaXplIC1sdCAwIC1vciAkaGFzaCAtbm90bWF0Y2ggJ15bMC05YS1mXXs2NH0kJykgeyBTdG9wLVNoYXJlTWFuaWZlc3QgJ2EgZmlsZSBoYXMgbm8gc2l6ZSBvciBjaGVja3N1bS4nIH0KICAgICAgICAkdG90YWwgKz0gJHNpemUKICAgICAgICBpZiAoJHJlbCAtbWF0Y2ggJ15WaXJ0dWFsIE1hY2hpbmVzXFxbXlxcXStcLnZtY3gkJykgeyAkY29uZmlncysrIH0KICAgICAgICAkZmlsZXMgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBhdGggPSAkcmVsOyBzaXplID0gJHNpemU7IHNoYTI1NiA9ICRoYXNoIH0KICAgIH0KICAgIGlmICgkZmlsZXMuQ291bnQgLWx0IDEgLW9yICRmaWxlcy5Db3VudCAtZ3QgNTAwIC1vciAkY29uZmlncyAtbmUgMSkgeyBTdG9wLVNoYXJlTWFuaWZlc3QgJ2l0IGRvZXMgbm90IGhvbGQgZXhhY3RseSBvbmUgdmlydHVhbCBtYWNoaW5lLicgfQogICAgJGdlbiA9IDAKICAgIHRyeSB7ICRnZW4gPSBbaW50XShHZXQtUHJvcCAkbSAnZ2VuZXJhdGlvbicpIH0gY2F0Y2ggeyAkZ2VuID0gMCB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHZtSWQgPSAkaWQ7IHZtTmFtZSA9ICRuYW1lOyBnZW5lcmF0aW9uID0gJGdlbjsgZmlsZXMgPSBAKCRmaWxlcyk7IHRvdGFsQnl0ZXMgPSAkdG90YWwgfQp9CiMgVGhlIGZpbGVzIG9mIGEgbWFuaWZlc3QgdGhhdCBhcmUgbm90IHRoZXJlLCBvciBub3Qgb2YgdGhlIHNpemUgdGhlIG1hbmlmZXN0IHNheXM6IHRoZWlyIHJlbGF0aXZlIHBhdGhzLgpmdW5jdGlvbiBHZXQtU2hhcmVNaXNzaW5nKFtzdHJpbmddJEZvbGRlciwgJEZpbGVzKSB7CiAgICAkYmFkID0gQCgpCiAgICBmb3JlYWNoICgkZiBpbiBAKCRGaWxlcykpIHsKICAgICAgICAkcDEgPSAkRm9sZGVyLlRyaW1FbmQoJ1wnKSArICdcJyArIFtzdHJpbmddJGYucGF0aAogICAgICAgICRpdGVtID0gJG51bGwKICAgICAgICB0cnkgeyAkaXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkcDEgLUZvcmNlIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkaXRlbSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRpdGVtIC1vciAkaXRlbS5QU0lzQ29udGFpbmVyIC1vciBbbG9uZ10kaXRlbS5MZW5ndGggLW5lIFtsb25nXSRmLnNpemUpIHsgJGJhZCArPSBbc3RyaW5nXSRmLnBhdGggfQogICAgfQogICAgcmV0dXJuICwoJGJhZCkKfQojIFRoZSBvbmx5IHR3byBwbGFjZXMgdGhpcyBmZWF0dXJlIGRlbGV0ZXM6IGEgZmlsZSBzdHJpY3RseSBpbnNpZGUgdGhlIG9wZXJhdGlvbidzIG93biBmb2xkZXIgKG5ldmVyIHRocm91Z2ggYSBsaW5rKSwgYW5kIGEgZm9sZGVyIHRoYXQgaXMKIyBlbXB0eS4gUm9sbCBiYWNrIG9mIGFuIGV4cG9ydCB0byBhIHNoYXJlIGFuZCBvZiBhbiBpbXBvcnQgd2l0aCBjb3B5LCBhbmQgbm90aGluZyBlbHNlLCBjYWxsIHRoZW0uCmZ1bmN0aW9uIFJlbW92ZS1UeE93bmVkRmlsZShbc3RyaW5nXSRQYXRoLCBbc3RyaW5nXSRGb2xkZXIpIHsKICAgICRmdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJFBhdGgpCiAgICBpZiAoLW5vdCAkZnVsbC5TdGFydHNXaXRoKCRGb2xkZXIuVHJpbUVuZCgnXCcpICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ0EgZmlsZSBpcyBub3QgaW5zaWRlIHRoZSBvcGVyYXRpb24nJ3Mgb3duIGZvbGRlciwgc28gaXQgd2FzIG5vdCBkZWxldGVkLicgfQogICAgaWYgKFRlc3QtTGlua0l0ZW0gJGZ1bGwpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdBIGZpbGUgb2YgdGhlIG9wZXJhdGlvbicncyBvd24gZm9sZGVyIGlzIGEgbGluaywgc28gaXQgd2FzIG5vdCBkZWxldGVkLicgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6RGVsZXRlKCRmdWxsKQp9CmZ1bmN0aW9uIFJlbW92ZS1UeEVtcHR5Rm9sZGVyKFtzdHJpbmddJEZvbGRlcikgewogICAgaWYgKChUZXN0LUxpbmtJdGVtICRGb2xkZXIpIC1vciAtbm90IChUZXN0LVNoYXJlRm9sZGVyICRGb2xkZXIpKSB7IHJldHVybiB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkRm9sZGVyLCAkZmFsc2UpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQpmdW5jdGlvbiBTdG9wLUltcG9ydEhhc2hNaXNtYXRjaChbc3RyaW5nXSRUZXh0KSB7IFN0b3AtV2l0aCAnaW1wb3J0X2hhc2hfbWlzbWF0Y2gnICRUZXh0IH0KZnVuY3Rpb24gU3RvcC1WaGRJbnZhbGlkKFtzdHJpbmddJFRleHQpIHsgU3RvcC1XaXRoICd2aGRfaW52YWxpZCcgJFRleHQgfQojIEdldC1TaGFyZU5hbWVSZWZ1c2FsIGFuZCBHZXQtU2hhcmVNaXNzaW5nUmVmdXNhbDogcmVmdXNhbCB0ZXh0cyB0aGF0IG5hbWUgYSB2YWx1ZSBmcm9tIHRoZSByZXF1ZXN0IG9yIHRoZSBzaGFyZS4gVGhleSBhcmUKIyBidWlsdCBoZXJlLCBub3QgaW4gYSBjYXRhbG9ndWUgc2NyaXB0LCB3aGVyZSB0aGUgQVNUIGNoZWNrJ3Mgc3RyaW5nLWJ1aWxkIHJ1bGUgYWxsb3dzIG5vICIrIiBvbiBhIHBhcmFtZXRlcidzIHZhbHVlLgpmdW5jdGlvbiBHZXQtU2hhcmVOYW1lUmVmdXNhbChbc3RyaW5nXSRXaHkpIHsKICAgIHJldHVybiAnVGhlIHZpcnR1YWwgbWFjaGluZScncyBuYW1lIGNhbm5vdCBiZSB1c2VkIGFzIGEgZm9sZGVyIG5hbWUgb24gYSBzaGFyZS4gJyArICRXaHkKfQoKZnVuY3Rpb24gR2V0LVNoYXJlTWlzc2luZ1JlZnVzYWwoW3N0cmluZ10kRmlsZSkgewogICAgcmV0dXJuICdBIGZpbGUgb2YgdGhlIGV4cG9ydCBpcyBtaXNzaW5nIG9yIG5vdCB0aGUgc2l6ZSB0aGUgbGlzdCBzYXlzOiAnICsgJEZpbGUgKyAnLicKfQoKIyA9PT09IGVuZCBvZiB0aGUgc2hhcmUgYmxvY2sgPT09PQojID09PT0gaW1hZ2UgZG93bmxvYWRzIChXUC1JKTogdGhlIGJsb2NrIGJldHdlZW4gdGhlIHR3byAiPT09PSIgbGluZXMgaXMgdGhlIHNhbWUgaW4gc3JjL2xpYi50eHQgYW5kIGluIHNyYy9zdGVwcy5wc20xLCBhbmQgYSB0ZXN0IGNvbXBhcmVzIHRoZW0gPT09PQojIFRoZSBydWxlcyBvZiBhbiBhZGRyZXNzIGEgZG93bmxvYWQgbWF5IGNvbWUgZnJvbSwgdGhlIG5hbWVzIG9mIHRoZSBwYXJ0aWFsIGZpbGVzLCBhbmQgdGhlIHJlY29yZHMgb2YgdGhlIGltYWdlcyBFYXN5Uk1NIGZldGNoZWQuIFRoZSBzdGVwcyBmaWxlIHJ1bnMgaW4KIyB0aGUgcnVubmVyLCB3aGVyZSB0aGVyZSBpcyBubyAkcCwgc28gbm90aGluZyBoZXJlIHJlYWRzIGEgcGFyYW1ldGVyOiBldmVyeSB2YWx1ZSBjb21lcyBpbiBhcyBhbiBhcmd1bWVudC4gQ2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzIG9ubHkuCmZ1bmN0aW9uIEdldC1Jc29MaW1pdHMgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBtYXhCeXRlcyA9IFtsb25nXTE3MTc5ODY5MTg0OyBtYXhSZWRpcmVjdHMgPSAzOyBtYXhVcmwgPSAyMDQ4IH0KfQojIFRoZSB0d28gcmVmdXNhbHMgb25seSB0aGUgc3RlcHMgb2YgYSBkb3dubG9hZCBwcmludDogYSBmaWxlIHRoYXQgaXMgbm90IHRoZSBvbmUgYXNrZWQgZm9yLCBhbmQgYSBqb2IgdGhhdCBjYW5ub3QgYmUgZm91bmQgb3IgaGFzIG5vdCBmaW5pc2hlZC4gRWFjaCBpcyBvbmUKIyBjb2RlIHdpdGggb25lIHRleHQgaW4gdGhlIGNvbnNvbGUncyB0YWJsZSAoYSBmdW5jdGlvbiwgc28gYSBjb2RlIGlzIHdyaXR0ZW4gZG93biBvbmNlLCB3aGVyZSB0aGUgY2hlY2tzIG9mIHRoZSBzY3JpcHRzIGNhbiByZWFkIGl0KS4KZnVuY3Rpb24gU3RvcC1Jc29IYXNoTWlzbWF0Y2goW3N0cmluZ10kVGV4dCkgeyBTdG9wLVdpdGggJ2lzb19oYXNoX21pc21hdGNoJyAkVGV4dCB9CmZ1bmN0aW9uIFN0b3AtSXNvSm9iVW5rbm93bihbc3RyaW5nXSRUZXh0KSB7IFN0b3AtV2l0aCAnam9iX3Vua25vd24nICRUZXh0IH0KIyBXaHkgYW4gSVB2NCBhZGRyZXNzIChpdHMgZm91ciBieXRlcykgaXMgbm90IGEgcGxhY2UgYSBkb3dubG9hZCBtYXkgY29tZSBmcm9tLCBvciAnJyBmb3IgYSBwdWJsaWMgb25lLgpmdW5jdGlvbiBHZXQtSXNvVjRSZWFzb24oW2J5dGVbXV0kQnl0ZXMpIHsKICAgICRhID0gW2ludF0kQnl0ZXNbMF0KICAgICRiID0gW2ludF0kQnl0ZXNbMV0KICAgICRjID0gW2ludF0kQnl0ZXNbMl0KICAgIGlmICgkYSAtZXEgMCAtb3IgJGEgLWVxIDEwIC1vciAkYSAtZXEgMTI3IC1vciAkYSAtZ2UgMjI0KSB7IHJldHVybiAnYSBwcml2YXRlLCBsb29wYmFjaywgbXVsdGljYXN0IG9yIHJlc2VydmVkIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTAwIC1hbmQgJGIgLWdlIDY0IC1hbmQgJGIgLWxlIDEyNykgeyByZXR1cm4gJ2EgY2Fycmllci1ncmFkZSBOQVQgYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAxNjkgLWFuZCAkYiAtZXEgMjU0KSB7IHJldHVybiAnYSBsaW5rLWxvY2FsIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTcyIC1hbmQgJGIgLWdlIDE2IC1hbmQgJGIgLWxlIDMxKSB7IHJldHVybiAnYSBwcml2YXRlIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTkyIC1hbmQgJGIgLWVxIDE2OCkgeyByZXR1cm4gJ2EgcHJpdmF0ZSBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE5MiAtYW5kICRiIC1lcSAwIC1hbmQgKCRjIC1lcSAwIC1vciAkYyAtZXEgMikpIHsgcmV0dXJuICdhIHJlc2VydmVkIGFkZHJlc3MnIH0KICAgIGlmICgkYSAtZXEgMTkyIC1hbmQgJGIgLWVxIDg4IC1hbmQgJGMgLWVxIDk5KSB7IHJldHVybiAnYSByZXNlcnZlZCBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE5OCAtYW5kICgkYiAtZXEgMTggLW9yICRiIC1lcSAxOSkpIHsgcmV0dXJuICdhIGJlbmNobWFya2luZyBhZGRyZXNzJyB9CiAgICBpZiAoJGEgLWVxIDE5OCAtYW5kICRiIC1lcSA1MSAtYW5kICRjIC1lcSAxMDApIHsgcmV0dXJuICdhIGRvY3VtZW50YXRpb24gYWRkcmVzcycgfQogICAgaWYgKCRhIC1lcSAyMDMgLWFuZCAkYiAtZXEgMCAtYW5kICRjIC1lcSAxMTMpIHsgcmV0dXJuICdhIGRvY3VtZW50YXRpb24gYWRkcmVzcycgfQogICAgcmV0dXJuICcnCn0KIyBXaHkgYW4gYWRkcmVzcyBpcyBub3QgYSBwbGFjZSBhIGRvd25sb2FkIG1heSBjb21lIGZyb20gKHRoZSBTU1JGIGd1YXJkKSwgb3IgJycuIE9ubHkgYSBnbG9iYWwgdW5pY2FzdCBhZGRyZXNzIHBhc3NlczogYSBuYW1lIHRoYXQgcmVzb2x2ZXMgdG8gdGhlCiMgY29tcHV0ZXIgaXRzZWxmLCB0byBhIHByaXZhdGUgbmV0d29yaywgdG8gYSBsaW5rLWxvY2FsLCBjYXJyaWVyLWdyYWRlIE5BVCwgZG9jdW1lbnRhdGlvbiwgbXVsdGljYXN0IG9yIHJlc2VydmVkIHJhbmdlLCBvciB0byBhIHR1bm5lbGxpbmcgb3IKIyB0cmFuc2xhdGlvbiByYW5nZSBpcyByZWZ1c2VkLCBzbyBhIGRvd25sb2FkIGNhbiBuZXZlciBiZSBtYWRlIHRvIHJlYWQgc29tZXRoaW5nIGluc2lkZSB0aGUgbmV0d29yay4KZnVuY3Rpb24gR2V0LUlzb0FkZHJlc3NSZWFzb24oW1N5c3RlbS5OZXQuSVBBZGRyZXNzXSRJcCkgewogICAgJGJ5dGVzID0gJElwLkdldEFkZHJlc3NCeXRlcygpCiAgICBpZiAoJElwLkFkZHJlc3NGYW1pbHkgLWVxIFtTeXN0ZW0uTmV0LlNvY2tldHMuQWRkcmVzc0ZhbWlseV06OkludGVyTmV0d29yaykgeyByZXR1cm4gKEdldC1Jc29WNFJlYXNvbiAkYnl0ZXMpIH0KICAgIGlmICgkSXAuQWRkcmVzc0ZhbWlseSAtbmUgW1N5c3RlbS5OZXQuU29ja2V0cy5BZGRyZXNzRmFtaWx5XTo6SW50ZXJOZXR3b3JrVjYpIHsgcmV0dXJuICdhbiBhZGRyZXNzIG9mIGEga2luZCB0aGF0IGlzIG5vdCBhbGxvd2VkJyB9CiAgICAkbWFwcGVkID0gJHRydWUKICAgIGZvciAoJGkgPSAwOyAkaSAtbHQgMTA7ICRpKyspIHsgaWYgKCRieXRlc1skaV0gLW5lIDApIHsgJG1hcHBlZCA9ICRmYWxzZSB9IH0KICAgIGlmICgkbWFwcGVkIC1hbmQgJGJ5dGVzWzEwXSAtZXEgMjU1IC1hbmQgJGJ5dGVzWzExXSAtZXEgMjU1KSB7IHJldHVybiAoR2V0LUlzb1Y0UmVhc29uIChbYnl0ZVtdXUAoJGJ5dGVzWzEyXSwgJGJ5dGVzWzEzXSwgJGJ5dGVzWzE0XSwgJGJ5dGVzWzE1XSkpKSB9CiAgICBpZiAoKCRieXRlc1swXSAtYmFuZCAyMjQpIC1uZSAzMikgeyByZXR1cm4gJ2FuIGFkZHJlc3MgdGhhdCBpcyBub3QgYSBnbG9iYWwgaW50ZXJuZXQgYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgMzIgLWFuZCAkYnl0ZXNbMV0gLWVxIDEgLWFuZCAkYnl0ZXNbMl0gLWVxIDAgLWFuZCAkYnl0ZXNbM10gLWVxIDApIHsgcmV0dXJuICdhIHR1bm5lbGxpbmcgYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgMzIgLWFuZCAkYnl0ZXNbMV0gLWVxIDEgLWFuZCAkYnl0ZXNbMl0gLWVxIDEzIC1hbmQgJGJ5dGVzWzNdIC1lcSAxODQpIHsgcmV0dXJuICdhIGRvY3VtZW50YXRpb24gYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgMzIgLWFuZCAkYnl0ZXNbMV0gLWVxIDIpIHsgcmV0dXJuICdhIHR1bm5lbGxpbmcgYWRkcmVzcycgfQogICAgaWYgKCRieXRlc1swXSAtZXEgNjMgLWFuZCAkYnl0ZXNbMV0gLWVxIDI1NSAtYW5kICgkYnl0ZXNbMl0gLWJhbmQgMjQwKSAtZXEgMCkgeyByZXR1cm4gJ2EgZG9jdW1lbnRhdGlvbiBhZGRyZXNzJyB9CiAgICByZXR1cm4gJycKfQojIFdoeSBhIHRleHQgaXMgbm90IGFuIGFkZHJlc3MgYSBkb3dubG9hZCBtYXkgdXNlLCBmcm9tIHRoZSB0ZXh0IGFsb25lOiBodHRwcyBvbmx5LCBubyB1c2VyIG5hbWUgb3IgcGFzc3dvcmQsIHBvcnQgNDQzIG9ubHksIGEgbmFtZSBpbiBETlMgYW5kIG5vdCBhCiMgbnVtYmVyLCBubyBuYW1lIHRoYXQgaXMgb25seSB2YWxpZCBpbnNpZGUgYSBuZXR3b3JrLiAnJyB3aGVuIGl0IHBhc3NlcyAodGhlIG5hbWUgaXMgcmVzb2x2ZWQgYXBhcnQsIGJ5IEdldC1Jc29Ib3N0UmVhc29uKS4KZnVuY3Rpb24gR2V0LUlzb1VybFJlYXNvbihbc3RyaW5nXSRVcmwpIHsKICAgICRsaW0gPSBHZXQtSXNvTGltaXRzCiAgICBpZiAoJFVybC5MZW5ndGggLWd0ICRsaW0ubWF4VXJsKSB7IHJldHVybiAnVGhlIGFkZHJlc3MgaXMgdG9vIGxvbmcuJyB9CiAgICAkdSA9ICRudWxsCiAgICBpZiAoLW5vdCBbVXJpXTo6VHJ5Q3JlYXRlKCRVcmwsIFtVcmlLaW5kXTo6QWJzb2x1dGUsIFtyZWZdJHUpKSB7IHJldHVybiAnVGhpcyBpcyBub3QgYW4gYWRkcmVzcy4nIH0KICAgIGlmICgkdS5TY2hlbWUgLW5lICdodHRwcycpIHsgcmV0dXJuICdPbmx5IGh0dHBzIGFkZHJlc3NlcyBhcmUgYWxsb3dlZC4nIH0KICAgIGlmICgkdS5Vc2VySW5mbyAtbmUgJycpIHsgcmV0dXJuICdUaGUgYWRkcmVzcyBtdXN0IG5vdCBjYXJyeSBhIHVzZXIgbmFtZSBvciBhIHBhc3N3b3JkLicgfQogICAgaWYgKCR1LlBvcnQgLW5lIDQ0MykgeyByZXR1cm4gJ09ubHkgdGhlIHN0YW5kYXJkIGh0dHBzIHBvcnQgKDQ0MykgaXMgYWxsb3dlZC4nIH0KICAgIGlmICgkdS5Ib3N0TmFtZVR5cGUgLW5lIFtTeXN0ZW0uVXJpSG9zdE5hbWVUeXBlXTo6RG5zKSB7IHJldHVybiAnR2l2ZSB0aGUgYWRkcmVzcyB3aXRoIGEgbmFtZSwgbm90IGEgbnVtYmVyLicgfQogICAgJG5hbWUgPSAkdS5JZG5Ib3N0LlRvTG93ZXJJbnZhcmlhbnQoKS5UcmltRW5kKCcuJykKICAgIGlmICgkbmFtZSAtbm90bWF0Y2ggJ15bYS16MC05XShbYS16MC05LV0qW2EtejAtOV0pPyhcLlthLXowLTldKFthLXowLTktXSpbYS16MC05XSk/KSskJykgeyByZXR1cm4gJ1RoZSBhZGRyZXNzIG11c3QgbmFtZSBhIGhvc3Qgb24gdGhlIGludGVybmV0LicgfQogICAgaWYgKCRuYW1lIC1tYXRjaCAnXC4oWzAtOV0rfDB4WzAtOWEtZl0qKSQnKSB7IHJldHVybiAnR2l2ZSB0aGUgYWRkcmVzcyB3aXRoIGEgbmFtZSwgbm90IGEgbnVtYmVyLicgfQogICAgZm9yZWFjaCAoJHN1ZmZpeCBpbiBAKCcubG9jYWxob3N0JywgJy5sb2NhbCcsICcubG9jYWxkb21haW4nLCAnLmludGVybmFsJywgJy5pbnRyYW5ldCcsICcubGFuJywgJy5ob21lJywgJy5jb3JwJywgJy5wcml2YXRlJywgJy5ob21lLmFycGEnLCAnLnRlc3QnLCAnLmludmFsaWQnLCAnLmV4YW1wbGUnKSkgewogICAgICAgIGlmICgkbmFtZS5FbmRzV2l0aCgkc3VmZml4LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7IHJldHVybiAnVGhlIGFkZHJlc3MgbmFtZXMgYSBob3N0IGluc2lkZSBhIG5ldHdvcmssIG5vdCBvbiB0aGUgaW50ZXJuZXQuJyB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIFdoeSBhIGhvc3QgbmFtZSBpcyBub3Qgb25lIGEgZG93bmxvYWQgbWF5IGNvbWUgZnJvbTogaXQgbXVzdCByZXNvbHZlLCBhbmQgZXZlcnkgYWRkcmVzcyBpdCByZXNvbHZlcyB0byBtdXN0IHBhc3MgR2V0LUlzb0FkZHJlc3NSZWFzb24uICcnIHdoZW4gaXQgZG9lcy4KZnVuY3Rpb24gR2V0LUlzb0hvc3RSZWFzb24oW3N0cmluZ10kSG9zdE5hbWUpIHsKICAgICRmb3VuZCA9IEAoKQogICAgdHJ5IHsgJGZvdW5kID0gQChbU3lzdGVtLk5ldC5EbnNdOjpHZXRIb3N0QWRkcmVzc2VzKCRIb3N0TmFtZSkpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBuYW1lIG9mIHRoZSBob3N0IGRvZXMgbm90IHJlc29sdmUuJyB9CiAgICBpZiAoJGZvdW5kLkNvdW50IC1lcSAwKSB7IHJldHVybiAnVGhlIG5hbWUgb2YgdGhlIGhvc3QgZG9lcyBub3QgcmVzb2x2ZS4nIH0KICAgIGZvcmVhY2ggKCRpcCBpbiAkZm91bmQpIHsKICAgICAgICAkd2h5ID0gR2V0LUlzb0FkZHJlc3NSZWFzb24gJGlwCiAgICAgICAgaWYgKCR3aHkgLW5lICcnKSB7IHJldHVybiAoJ1RoZSBuYW1lIG9mIHRoZSBob3N0IHJlc29sdmVzIHRvICcgKyAkd2h5ICsgJy4nKSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIEJvdGg6IHRoZSB0ZXh0LCB0aGVuIHRoZSBuYW1lLgpmdW5jdGlvbiBHZXQtSXNvVGFyZ2V0UmVhc29uKFtzdHJpbmddJFVybCkgewogICAgJHdoeSA9IEdldC1Jc29VcmxSZWFzb24gJFVybAogICAgaWYgKCR3aHkgLW5lICcnKSB7IHJldHVybiAkd2h5IH0KICAgIHJldHVybiAoR2V0LUlzb0hvc3RSZWFzb24gKFtVcmldJFVybCkuSWRuSG9zdCkKfQojIFdoeSBhIGZpbGUgbmFtZSBtYXkgbm90IGJlIHRoZSBuYW1lIG9mIGEgZG93bmxvYWRlZCBpbWFnZSwgb3IgJycuCmZ1bmN0aW9uIEdldC1Jc29OYW1lUmVhc29uKFtzdHJpbmddJE5hbWUpIHsKICAgIGlmICgkTmFtZSAtbm90bWF0Y2ggJ15bQS1aYS16MC05XVtBLVphLXowLTkgLl8oKSstXXswLDk1fVwuaXNvJCcpIHsgcmV0dXJuICdVc2UgYSBwbGFpbiBmaWxlIG5hbWUgZW5kaW5nIGluIC5pc28uJyB9CiAgICBpZiAoJE5hbWUuRW5kc1dpdGgoJy5wYXJ0LmlzbycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnQSBuYW1lIGVuZGluZyBpbiAucGFydC5pc28gaXMgdGhlIG5hbWUgb2YgYSBkb3dubG9hZCB0aGF0IGlzIG5vdCBmaW5pc2hlZC4nIH0KICAgIGlmICgkTmFtZS5Db250YWlucygnLi4nKSAtb3IgJE5hbWUuVHJpbUVuZCgpLkxlbmd0aCAtbmUgJE5hbWUuTGVuZ3RoKSB7IHJldHVybiAnVGhlIG5hbWUgbXVzdCBub3QgY29udGFpbiAuLiBvciBlbmQgd2l0aCBhIHNwYWNlLicgfQogICAgcmV0dXJuICcnCn0KIyBXaGVyZSBhIGRvd25sb2FkIGlzIHdyaXR0ZW4gdW50aWwgaXQgaXMgY2hlY2tlZDogYSBzdGFnaW5nIGZvbGRlciBvZiBpdHMgb3duIGJlc2lkZSB0aGUgZmluYWwgZmlsZSAoZXZlcnkgb3RoZXIgYWN0aW9uIHJlZnVzZXMgc3VjaCBhIGZvbGRlciksIGFuZCBpbiBpdAojIHRoZSBuYW1lIHdpdGggLnBhcnQgYmVmb3JlIC5pc28uIFRoZSBmaW5hbCBuYW1lIGlzIG9ubHkgZXZlciBtYWRlIGJ5IGEgcmVuYW1lIG9mIHRoaXMgZmlsZS4KZnVuY3Rpb24gR2V0LUlzb1N0YWdlKFtzdHJpbmddJEZpbmFsUGF0aCwgW3N0cmluZ10kT3BJZCkgewogICAgcmV0dXJuIChKb2luLVBhdGggKFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJEZpbmFsUGF0aCkpICgnLmVhc3lybW0tcGFydGlhbC0nICsgJE9wSWQuU3Vic3RyaW5nKDAsIDgpKSkKfQpmdW5jdGlvbiBHZXQtSXNvUGFydFBhdGgoW3N0cmluZ10kRmluYWxQYXRoLCBbc3RyaW5nXSRPcElkKSB7CiAgICByZXR1cm4gKEpvaW4tUGF0aCAoR2V0LUlzb1N0YWdlICRGaW5hbFBhdGggJE9wSWQpIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJEZpbmFsUGF0aCkgKyAnLnBhcnQuaXNvJykpCn0KIyBUaGUgcmVjb3JkIG9mIGEgY2hlY2tlZCBpbWFnZToga2VwdCBpbiB0aGUgam91cm5hbCBrZXkgdW5kZXIgSXNvXDxmaXJzdCAyNCBoZXggb2YgdGhlIFNIQS0yNTYgb2YgdGhlIGxvd2VyLWNhc2UgcGF0aD4sIGFuZCB1c2VkIG9ubHkgd2hpbGUgdGhlIGZpbGUgc3RpbGwgaGFzIHRoZQojIHNpemUgYW5kIHRpbWUgaXQgaGFkIHdoZW4gaXQgd2FzIGNoZWNrZWQuCmZ1bmN0aW9uIEdldC1Jc29SZWNvcmRLZXkoW3N0cmluZ10kUGF0aCkgewogICAgJHNoYSA9IFtTeXN0ZW0uU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpCiAgICAkaGV4ID0gJycKICAgIHRyeSB7ICRoZXggPSBbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJHNoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRQYXRoLlRvTG93ZXJJbnZhcmlhbnQoKSkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSB9IGZpbmFsbHkgeyAkc2hhLkRpc3Bvc2UoKSB9CiAgICByZXR1cm4gKCdJc29cJyArICRoZXguU3Vic3RyaW5nKDAsIDI0KSkKfQpmdW5jdGlvbiBSZWFkLUlzb1JlY29yZChbc3RyaW5nXSRQYXRoKSB7CiAgICBpZiAoLW5vdCAoVGVzdC1PcFN1YktleSAoR2V0LUlzb1JlY29yZEtleSAkUGF0aCkpKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFJlYWQtT3BKc29uIChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSAncmVjb3JkJykKfQpmdW5jdGlvbiBXcml0ZS1Jc29SZWNvcmQoW3N0cmluZ10kUGF0aCwgJFJlY29yZCkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgTmV3LU9wU3ViS2V5IChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKQogICAgICAgIFNldC1PcFZhbHVlIChHZXQtSXNvUmVjb3JkS2V5ICRQYXRoKSAncmVjb3JkJyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRSZWNvcmQgLUNvbXByZXNzIC1EZXB0aCA0KQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CmZ1bmN0aW9uIFJlbW92ZS1Jc29SZWNvcmQoW3N0cmluZ10kUGF0aCkgewogICAgJG14ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7IFJlbW92ZS1PcFN1YktleSAoR2V0LUlzb1JlY29yZEtleSAkUGF0aCkgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkbXggfQp9CiMgPT09PSBlbmQgb2YgdGhlIGltYWdlIGJsb2NrID09PT0KCiMgLS0tLSBoZWxwZXJzIG9mIHRoZSBzdGVwcyAtLS0tCmZ1bmN0aW9uIEdldC1UeE91dHB1dFZhbHVlKCRFLCBbc3RyaW5nXSRLaW5kKSB7CiAgICAkdmFsdWUgPSAnJwogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICRLaW5kIC1hbmQgW3N0cmluZ10kby5zdGF0ZSAtbmUgJ2dvbmUnKSB7ICR2YWx1ZSA9IFtzdHJpbmddJG8udmFsdWUgfQogICAgfQogICAgcmV0dXJuICR2YWx1ZQp9CmZ1bmN0aW9uIFNldC1UeE91dHB1dHNHb25lKCRFLCBbc3RyaW5nXSRLaW5kKSB7CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScgfQogICAgfQp9CmZ1bmN0aW9uIEdldC1UeFBhcmFtKCRFLCBbc3RyaW5nXSROYW1lKSB7CiAgICByZXR1cm4gW3N0cmluZ10oR2V0LVByb3AgJEUucGFyYW1zICROYW1lKQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIHdyaXRlOiB2bV9leHBvcnQgYW5kIGNoZWNrcG9pbnRfZXhwb3J0LiBTdGVwcyBqb2IgKHdyaXRlcyBpbnRvIGEgc3RhZ2luZyBmb2xkZXIpLCBwcm9tb3RlIChtb3ZlcyB0aGUgZmluaXNoZWQgZXhwb3J0IHRvIGl0cyBuYW1lKS4KIyBIeXBlci1WJ3MgRXhwb3J0U3lzdGVtRGVmaW5pdGlvbiBqb2Igd3JpdGVzIHRoZSBleHBvcnQ7IHRoaXMgZmlsZSBzdGFydHMgaXQgYW5kIHRoZSBydW5uZXIgd2F0Y2hlcyBpdC4gTm90aGluZyBjYW5jZWxzIGl0LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4U3RhZ2UoJEUpIHsKICAgIHJldHVybiAoSm9pbi1QYXRoIChHZXQtVHhQYXJhbSAkRSAncGF0aCcpICgnLmVhc3lybW0tcGFydGlhbC0nICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSkKfQpmdW5jdGlvbiBHZXQtVHhDaGVja3BvaW50U2V0dGluZyhbc3RyaW5nXSRJZCkgewogICAgJHdhbnQgPSAoJ01pY3Jvc29mdDonICsgJElkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJ3Jvb3RcdmlydHVhbGl6YXRpb25cdjInIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRzLkluc3RhbmNlSUQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJHdhbnQpIHsgcmV0dXJuICRzIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXdyaXRlLWpvYigkRSwgJFN0ZXAsICRYKSB7CiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICd2bV9leHBvcnRfc2hhcmUnKSB7IHJldHVybiAoSW52b2tlLVR4U2hhcmVFeHBvcnQgJEUgJFN0ZXApIH0KICAgICRmb2xkZXIgPSBHZXQtVHhQYXJhbSAkRSAncGF0aCcKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZvbGRlcikgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGV4cG9ydCBmb2xkZXIgaXMgbm90IHRoZXJlIGFueSBtb3JlLicgfQogICAgJHN0YWdlID0gR2V0LVR4U3RhZ2UgJEUKICAgICMgQSBzdGVwIHN0YXJ0ZWQgYWdhaW4gd3JpdGVzIGludG8gYSBmb2xkZXIgb2YgaXRzIG93bjogd2hhdCBhbiBlYXJsaWVyIHRyeSBsZWZ0IGlzIGEgbGVmdG92ZXIsIG5ldmVyIHJldXNlZC4KICAgICRpbnRvID0gSm9pbi1QYXRoICRzdGFnZSAoJ2EnICsgW3N0cmluZ10kU3RlcC5hdHRlbXB0KQogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3N0YWdpbmdGb2xkZXInICRzdGFnZSAwICR0cnVlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGludG8pCiAgICByZXR1cm4gKFN0YXJ0LVR4RXhwb3J0ICRFICRpbnRvKQp9CiMgU3RhcnRzIEh5cGVyLVYncyBleHBvcnQgam9iIG9mIHRoZSB2aXJ0dWFsIG1hY2hpbmUgKG9yIG9mIG9uZSBvZiBpdHMgY2hlY2twb2ludHMpIGludG8gYSBmb2xkZXIuCmZ1bmN0aW9uIFN0YXJ0LVR4RXhwb3J0KCRFLCBbc3RyaW5nXSRJbnRvKSB7CiAgICAkdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKQogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkdm1JZCAnTXN2bV9Db21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJHN5cykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRwcm9wcyA9IEB7IENvcHlTbmFwc2hvdENvbmZpZ3VyYXRpb24gPSBbYnl0ZV0xOyBDb3B5Vm1SdW50aW1lSW5mb3JtYXRpb24gPSAkdHJ1ZTsgQ29weVZtU3RvcmFnZSA9ICR0cnVlOyBDcmVhdGVWbUV4cG9ydFN1YmRpcmVjdG9yeSA9ICR0cnVlOyBDYXB0dXJlTGl2ZVN0YXRlID0gW2J5dGVdMCB9CiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICdjaGVja3BvaW50X2V4cG9ydCcpIHsKICAgICAgICAkY2sgPSBHZXQtVHhDaGVja3BvaW50U2V0dGluZyAoR2V0LVR4UGFyYW0gJEUgJ2NoZWNrcG9pbnRJZCcpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkY2spIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgICAgICRwcm9wcy5Db3B5U25hcHNob3RDb25maWd1cmF0aW9uID0gW2J5dGVdMgogICAgICAgICRwcm9wcy5TbmFwc2hvdFZpcnR1YWxTeXN0ZW0gPSAoJ01zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhLkluc3RhbmNlSUQ9IicgKyBbc3RyaW5nXSRjay5JbnN0YW5jZUlEICsgJyInKQogICAgfSBlbHNlIHsKICAgICAgICAjIEEgcnVubmluZyBvciBwYXVzZWQgVk0gaXMgZXhwb3J0ZWQgd2l0aCBpdHMgc3RhdGUgY2FwdHVyZWQgd2hpbGUgaXQga2VlcHMgcnVubmluZyAoQ2FwdHVyZUxpdmVTdGF0ZSAxOyAwIGZhaWxzIGZvciBhIHJ1bm5pbmcgVk0pLgogICAgICAgICR2bSA9IEh5cGVyLVZcR2V0LVZNIC1JZCAoW2d1aWRdJHZtSWQpIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1uZSAkdm0pIHsKICAgICAgICAgICAgJHN0YXRlID0gQ29udmVydFRvLUVudW1UZXh0ICR2bS5TdGF0ZQogICAgICAgICAgICBpZiAoJHN0YXRlIC1lcSAncnVubmluZycgLW9yICRzdGF0ZSAtZXEgJ3BhdXNlZCcpIHsgJHByb3BzLkNhcHR1cmVMaXZlU3RhdGUgPSBbYnl0ZV0xIH0KICAgICAgICB9CiAgICB9CiAgICAkc2QgPSBOZXctQ2ltSW5zdGFuY2UgLUNsaWVudE9ubHkgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1FeHBvcnRTZXR0aW5nRGF0YSAtUHJvcGVydHkgJHByb3BzCiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0IChHZXQtVHhTZXJ2aWNlKSAtTWV0aG9kTmFtZSBFeHBvcnRTeXN0ZW1EZWZpbml0aW9uIC1Bcmd1bWVudHMgQHsgQ29tcHV0ZXJTeXN0ZW0gPSAkc3lzOyBFeHBvcnREaXJlY3RvcnkgPSAkSW50bzsgRXhwb3J0U2V0dGluZ0RhdGEgPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkc2QpIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbaW50XSRyLlJldHVyblZhbHVlIC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAoW2ludF0kci5SZXR1cm5WYWx1ZSkgfQogICAgcmV0dXJuIEB7IGpvYklkID0gKEdldC1UeEpvYklkICRyKTsgam9iS2luZCA9ICd2bW1zJyB9Cn0KIyBUaGUgZm9sZGVyIEh5cGVyLVYgbWFkZSBpbnNpZGUgdGhlIHN0YWdpbmcgdHJ5IHRoYXQgaG9sZHMgdGhlIGZpbmlzaGVkIGV4cG9ydC4KZnVuY3Rpb24gR2V0LVR4RXhwb3J0ZWQoJEUpIHsKICAgICRqb2IgPSBAKCRFLnN0ZXBzKVswXQogICAgJGludG8gPSBKb2luLVBhdGggKEdldC1UeFN0YWdlICRFKSAoJ2EnICsgW3N0cmluZ10kam9iLmF0dGVtcHQpCiAgICAkc3VicyA9IEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGludG8gLURpcmVjdG9yeSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkc3Vicy5Db3VudCAtZXEgMSkgeyByZXR1cm4gJHN1YnNbMF0gfQogICAgcmV0dXJuICRudWxsCn0KZnVuY3Rpb24gVGVzdC1TdGVwLXdyaXRlLXByb21vdGUoJEUsICRTdGVwLCAkWCkgewogICAgJGZpbmFsID0gR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZvbGRlcicKICAgIGlmICgkZmluYWwgLW5lICcnIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsIC1QYXRoVHlwZSBDb250YWluZXIpIC1hbmQgJG51bGwgLWVxIChHZXQtVHhFeHBvcnRlZCAkRSkpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtd3JpdGUtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbWFkZSA9IEdldC1UeEV4cG9ydGVkICRFCiAgICBpZiAoJG51bGwgLWVxICRtYWRlKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgZmluaXNoZWQgZXhwb3J0IGlzIG5vdCBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9CiAgICAkZmluYWwgPSBKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdwYXRoJykgKFtzdHJpbmddJG1hZGUuTmFtZSkKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZm9sZGVyIG9mIHRoYXQgbmFtZSBhcHBlYXJlZCBpbiB0aGUgZXhwb3J0IGZvbGRlciwgc28gbm90aGluZyB3YXMgbW92ZWQuIFRoZSBmaW5pc2hlZCBleHBvcnQgc3RheXMgaW4gdGhlIHN0YWdpbmcgZm9sZGVyLicgfQogICAgIyBKb3VybmFsZWQgYmVmb3JlIGl0IGlzIHdyaXR0ZW4gKGl0IGlzIHRoZSBmaW5hbCBuYW1lIG9mIHRoZSBleHBvcnQpLgogICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZvbGRlcicgJGZpbmFsIDEgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6TW92ZShbc3RyaW5nXSRtYWRlLkZ1bGxOYW1lLCAkZmluYWwpCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7IGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICdzdGFnaW5nRm9sZGVyJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgJGpvYiA9IEAoJEUuc3RlcHMpWzBdCiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICd2bV9leHBvcnRfc2hhcmUnKSB7CiAgICAgICAgUmVtb3ZlLVR4RW1wdHlGb2xkZXIgKEpvaW4tUGF0aCAkc3RhZ2UgKCdhJyArIFtzdHJpbmddJGpvYi5hdHRlbXB0KSkKICAgICAgICBSZW1vdmUtVHhFbXB0eUZvbGRlciAkc3RhZ2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoSm9pbi1QYXRoICRzdGFnZSAoJ2EnICsgW3N0cmluZ10kam9iLmF0dGVtcHQpKQogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgJHN0YWdlCiAgICB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQojIFJvbGwgYmFjazogdGhlIHN0YWdpbmcgZm9sZGVyIGFuZCB3aGF0IGEgdHJ5IHdyb3RlIGludG8gaXQsIHRocm91Z2ggUmVtb3ZlLUZpbGVTYWZlbHkgb25seS4gVGhlIGV4cG9ydCB0aGF0IHdhcyBtb3ZlZCB0byBpdHMgbmFtZSBzdGF5cy4KZnVuY3Rpb24gVW5kby1kZWxldGVfc3RhZ2VkKCRFLCAkU3RlcCwgJElkcykgewogICAgJHN0YWdlID0gR2V0LVR4U3RhZ2UgJEUKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRzdGFnZSAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkc3RhZ2UgJHRydWUpIC1uZSAnJykgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkc3RhZ2UgLVJlY3Vyc2UgLUZpbGUgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRyID0gUmVtb3ZlLUZpbGVTYWZlbHkgKFtzdHJpbmddJGYuRnVsbE5hbWUpICRJZHMKICAgICAgICBpZiAoLW5vdCAkci5vayAtYW5kIFtzdHJpbmddJHIucmVhc29uIC1uZSAnbWlzc2luZycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdBIGZpbGUgb2YgdGhlIHN0YWdpbmcgZm9sZGVyIHdhcyBrZXB0OiAnICsgW3N0cmluZ10kci5yZWFzb24gKyAnLicpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRkIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJHN0YWdlIC1SZWN1cnNlIC1EaXJlY3RvcnkgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgU29ydC1PYmplY3QgeyAkXy5GdWxsTmFtZS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsKICAgICAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChbc3RyaW5nXSRkLkZ1bGxOYW1lKQogICAgfQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkc3RhZ2UKfQpmdW5jdGlvbiBHZXQtU2FmZS13cml0ZSgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgJG5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkU3RlcCkgeyAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZSB9CiAgICBpZiAoW3N0cmluZ10kRS5hY3Rpb24gLWVxICd2bV9leHBvcnRfc2hhcmUnKSB7CiAgICAgICAgaWYgKCRuYW1lIC1lcSAncHJvbW90ZScpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnNoYXJlLnByb21vdGUnOyB0ZXh0ID0gJ1RoZSBleHBvcnQgaXMgY29tcGxldGUsIHdpdGggaXRzIGxpc3Qgb2YgZmlsZXMsIGluIHRoZSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUsIGFuZCBpcyBnaXZlbiBpdHMgZmluYWwgbmFtZSBuZXh0LiBSZXN1bWUgZmluaXNoZXMgdGhhdDsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIHN0YWdpbmcgZm9sZGVyLicgfSB9CiAgICAgICAgaWYgKCRuYW1lIC1lcSAnbWFuaWZlc3QnKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICd3cml0ZS5zaGFyZS5tYW5pZmVzdCc7IHRleHQgPSAnVGhlIGV4cG9ydCBpcyBvbiB0aGUgc2hhcmUsIGluIGl0cyBzdGFnaW5nIGZvbGRlciwgYW5kIGl0cyBmaWxlcyBhcmUgYmVpbmcgbGlzdGVkIGFuZCBjaGVja3N1bW1lZC4gUmVzdW1lIGRvZXMgdGhhdCBhZ2FpbjsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIHN0YWdpbmcgZm9sZGVyLicgfSB9CiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnNoYXJlLnN0YWdlZCc7IHRleHQgPSAnVGhlIGV4cG9ydCBtYXkgYmUgcGFydGx5IHdyaXR0ZW4gaW4gYSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUuIFJlc3VtZSB3cml0ZXMgaXQgYWdhaW47IFJvbGwgYmFjayBkZWxldGVzIHRoYXQgc3RhZ2luZyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSBvbiB0aGUgc2hhcmUuJyB9CiAgICB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgewogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICd3cml0ZS5wcm9tb3RlJzsgdGV4dCA9ICdUaGUgZXhwb3J0IGlzIGNvbXBsZXRlLCBpbiB0aGUgc3RhZ2luZyBmb2xkZXIsIGFuZCBpcyBtb3ZlZCB0byBpdHMgZmluYWwgbmFtZSBuZXh0LiBSZXN1bWUgZmluaXNoZXMgdGhlIG1vdmU7IFJvbGwgYmFjayBkZWxldGVzIHRoZSBzdGFnZWQgZXhwb3J0LicgfQogICAgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ3dyaXRlLnN0YWdlZCc7IHRleHQgPSAnVGhlIGV4cG9ydCBtYXkgYmUgcGFydGx5IHdyaXR0ZW4gaW4gdGhlIHN0YWdpbmcgZm9sZGVyLiBSZXN1bWUgd3JpdGVzIGl0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgcGFydGlhbCBleHBvcnQuJyB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIHZtX2V4cG9ydF9zaGFyZSAoVzMtNSksIGtpbmQgd3JpdGU6IGpvYiAoYXMgYWJvdmUsIGludG8gYSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUpLCBtYW5pZmVzdCAoYSB3b3JrIHRhc2s6IHRoZSBzaXplIGFuZCBTSEEtMjU2IG9mIGV2ZXJ5CiMgZmlsZSwgd3JpdHRlbiBhcyBlYXN5cm1tLWV4cG9ydC5qc29uIGluc2lkZSB0aGUgZXhwb3J0KSwgcHJvbW90ZSAoYXMgYWJvdmUpLiBUaGUgb25seSB0aGluZyBFYXN5Uk1NIGV2ZXIgZGVsZXRlcyBvbiBhIHNoYXJlIGlzIGluc2lkZSB0aGUKIyBzdGFnaW5nIGZvbGRlciBvZiB0aGUgc2FtZSBvcGVyYXRpb24gKFVuZG8tZGVsZXRlX3NoYXJlX3N0YWdlZCkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBUZXN0LVR4U2hhcmVSZXF1aXJlZCgkRSkgeyByZXR1cm4gKChHZXQtUHJvcCAkRS5wYXJhbXMgJ3JlcXVpcmVFbmNyeXB0aW9uJykgLWVxICR0cnVlKSB9CmZ1bmN0aW9uIEludm9rZS1UeFNoYXJlRXhwb3J0KCRFLCAkU3RlcCkgewogICAgJGZvbGRlciA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgJHdoeSA9IEdldC1TaGFyZVBhdGhSZWFzb24gJGZvbGRlciAkZmFsc2UKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJHdoeSB9CiAgICBPcGVuLVNoYXJlRm9sZGVyICRmb2xkZXIKICAgIEFzc2VydC1TaGFyZUVuY3J5cHRpb24gJGZvbGRlciAoVGVzdC1UeFNoYXJlUmVxdWlyZWQgJEUpCiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgaWYgKChUZXN0LVNoYXJlTGlua1VuZGVyICRmb2xkZXIpIC1vciAoVGVzdC1MaW5rSXRlbSAkc3RhZ2UpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnVGhlIHBhdGggb24gdGhlIHNoYXJlIGdvZXMgdGhyb3VnaCBhIGxpbmssIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgJGludG8gPSAkc3RhZ2UgKyAnXGEnICsgW3N0cmluZ10kU3RlcC5hdHRlbXB0CiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnc3RhZ2luZ0ZvbGRlcicgJHN0YWdlIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgdHJ5IHsgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkaW50bykgfSBjYXRjaCB7CiAgICAgICAgU3RvcC1XaXRoICdzaGFyZV91bnJlYWNoYWJsZScgJ05vdGhpbmcgY291bGQgYmUgd3JpdHRlbiBvbiB0aGUgc2hhcmUuIFRoaXMgY29tcHV0ZXInJ3Mgb3duIGFjY291bnQgKHRoZSBjb21wdXRlciBuYW1lIGZvbGxvd2VkIGJ5ICQpIG5lZWRzIHRoZSByaWdodCB0byB3cml0ZSBvbiB0aGUgc2hhcmUgYW5kIG9uIHRoZSBmb2xkZXIuJwogICAgfQogICAgcmV0dXJuIChTdGFydC1UeEV4cG9ydCAkRSAkaW50bykKfQojIFRoZSBTSEEtMjU2IG9mIGEgZmlsZSwgcmVhZCBpbiBsYXJnZSBibG9ja3M6IEdldC1GaWxlSGFzaCByZWFkcyA0IEtCIGF0IGEgdGltZSwgYW5kIGluIGEgcnVubmVyIHRhc2sgdG9vayBvdmVyIDE2IG1pbnV0ZXMgZm9yIGEgNCBHQiBkaXNrCiMgb24gdGhlIGxhYiBob3N0OyB0aGlzIHRvb2sgdW5kZXIgMiAoMjAyNi0xMi0yNikuCmZ1bmN0aW9uIEdldC1UeFNoYTI1Nihbc3RyaW5nXSRQYXRoKSB7CiAgICAkc3RyZWFtID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRmlsZVN0cmVhbSgkUGF0aCwgW1N5c3RlbS5JTy5GaWxlTW9kZV06Ok9wZW4sIFtTeXN0ZW0uSU8uRmlsZUFjY2Vzc106OlJlYWQsIFtTeXN0ZW0uSU8uRmlsZVNoYXJlXTo6UmVhZCwgNDE5NDMwNCwgW1N5c3RlbS5JTy5GaWxlT3B0aW9uc106OlNlcXVlbnRpYWxTY2FuKQogICAgdHJ5IHsKICAgICAgICAkc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgICAgICB0cnkgewogICAgICAgICAgICAkYmxvY2sgPSBOZXctT2JqZWN0IGJ5dGVbXSA0MTk0MzA0CiAgICAgICAgICAgIHdoaWxlICgoJG4gPSAkc3RyZWFtLlJlYWQoJGJsb2NrLCAwLCAkYmxvY2suTGVuZ3RoKSkgLWd0IDApIHsgJG51bGwgPSAkc2hhLlRyYW5zZm9ybUJsb2NrKCRibG9jaywgMCwgJG4sICRudWxsLCAwKSB9CiAgICAgICAgICAgICRudWxsID0gJHNoYS5UcmFuc2Zvcm1GaW5hbEJsb2NrKCRibG9jaywgMCwgMCkKICAgICAgICAgICAgcmV0dXJuIChbU3lzdGVtLkJpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRzaGEuSGFzaCkgLXJlcGxhY2UgJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgfSBmaW5hbGx5IHsgJHNoYS5EaXNwb3NlKCkgfQogICAgfSBmaW5hbGx5IHsgJHN0cmVhbS5EaXNwb3NlKCkgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLXdyaXRlLW1hbmlmZXN0KCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIEB7IHdvcmsgPSBAeyBuYW1lID0gJ21hbmlmZXN0JyB9IH0gfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2s6IGV2ZXJ5IGZpbGUgb2YgdGhlIGZpbmlzaGVkIGV4cG9ydCBpcyByZWFkIGJhY2sgZnJvbSB0aGUgc2hhcmUsIGFuZCBpdHMgc2l6ZSBhbmQgU0hBLTI1NiB3cml0dGVuIGJlc2lkZSBpdC4gQW4gaW1wb3J0CiMgd2l0aCBjb3B5IGNvbXBhcmVzIGl0cyBjb3B5IHdpdGggdGhlc2UuCmZ1bmN0aW9uIFdvcmstd3JpdGUtbWFuaWZlc3QoJEUsICRTdGVwLCAkWCkgewogICAgJG1hZGUgPSBHZXQtVHhFeHBvcnRlZCAkRQogICAgaWYgKCRudWxsIC1lcSAkbWFkZSkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIGZpbmlzaGVkIGV4cG9ydCBpcyBub3QgaW4gdGhlIHN0YWdpbmcgZm9sZGVyLicgfQogICAgJHJvb3QgPSBbc3RyaW5nXSRtYWRlLkZ1bGxOYW1lCiAgICAkdHJlZSA9IEdldC1TaGFyZVRyZWUgJHJvb3QKICAgIGlmICgkdHJlZS5saW5rcy5Db3VudCAtZ3QgMCkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ1RoZSBleHBvcnQgZm9sZGVyIG9uIHRoZSBzaGFyZSBob2xkcyBhIGxpbmssIHNvIGl0IGlzIG5vdCB1c2VkLicgfQogICAgJHJvd3MgPSBAKCkKICAgICRieXRlcyA9IFtsb25nXTAKICAgIGZvcmVhY2ggKCRmIGluIEAoJHRyZWUuZmlsZXMgfCBTb3J0LU9iamVjdCkpIHsKICAgICAgICAkcmVsID0gKFtzdHJpbmddJGYpLlN1YnN0cmluZygkcm9vdC5UcmltRW5kKCdcJykuTGVuZ3RoICsgMSkKICAgICAgICBpZiAoJHJlbCAtZXEgJ2Vhc3lybW0tZXhwb3J0Lmpzb24nKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoKEdldC1TaGFyZVJlbGF0aXZlUmVhc29uICRyZWwpIC1uZSAnJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBleHBvcnQgaG9sZHMgYSBmaWxlIHRoYXQgaXMgbm90IGV4cGVjdGVkOiAnICsgJHJlbCArICcuJykgfQogICAgICAgICRzaXplID0gW2xvbmddKEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZiAtRm9yY2UpLkxlbmd0aAogICAgICAgICRoYXNoID0gR2V0LVR4U2hhMjU2IChbc3RyaW5nXSRmKQogICAgICAgICRieXRlcyArPSAkc2l6ZQogICAgICAgICRyb3dzICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gJHJlbDsgc2l6ZSA9ICRzaXplOyBzaGEyNTYgPSAkaGFzaCB9CiAgICB9CiAgICAkbWFuaWZlc3QgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgdmVyc2lvbiA9IDE7IG9wSWQgPSBbc3RyaW5nXSRFLm9wSWQ7IHZtSWQgPSAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKTsgdm1OYW1lID0gKEdldC1UeFBhcmFtICRFICd2bU5hbWUnKTsgZ2VuZXJhdGlvbiA9IFtpbnRdKEdldC1Qcm9wICRFLnBhcmFtcyAnZ2VuZXJhdGlvbicpOyBjcmVhdGVkQXQgPSAoR2V0LU5vd1RleHQpOyBmaWxlcyA9IEAoJHJvd3MpIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06OldyaXRlQWxsVGV4dCgkcm9vdC5UcmltRW5kKCdcJykgKyAnXGVhc3lybW0tZXhwb3J0Lmpzb24nLCAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRtYW5pZmVzdCAtRGVwdGggNSkpCiAgICByZXR1cm4gQHsgZmlsZXMgPSAkcm93cy5Db3VudDsgYnl0ZXMgPSAkYnl0ZXMgfQp9CiMgUm9sbCBiYWNrIG9mIGFuIGV4cG9ydCB0byBhIHNoYXJlLiBUaGUgc3RhZ2luZyBmb2xkZXIgaXMgdGhlIG9uZSB0aGlzIG9wZXJhdGlvbidzIElEIG5hbWVzLCB1bmRlciB0aGUgZm9sZGVyIG9mIHRoZSByZXF1ZXN0LCBhbmQgbm90aGluZyBvdXRzaWRlCiMgaXQgaXMgbG9va2VkIGF0LiBBIGxpbmsgYW55d2hlcmUgaW4gaXQsIG9yIG9uIHRoZSB3YXkgdG8gaXQsIHJlZnVzZXMgdGhlIHdob2xlIHJvbGwgYmFjayBiZWZvcmUgYW55dGhpbmcgaXMgZGVsZXRlZDsgc28gZG9lcyBhIGZpbGUgb2YgYSBraW5kCiMgYW4gZXhwb3J0IGRvZXMgbm90IGhvbGQsIG9yIG9uZSBuYW1lZCBieSB0aGUgSUQgb2YgYW5vdGhlciB2aXJ0dWFsIG1hY2hpbmUgdGhlIHNlcnZlciBsaXN0cy4KZnVuY3Rpb24gVW5kby1kZWxldGVfc2hhcmVfc3RhZ2VkKCRFLCAkU3RlcCwgJElkcykgewogICAgJGZvbGRlciA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgJHdoeSA9IEdldC1TaGFyZVBhdGhSZWFzb24gJGZvbGRlciAkZmFsc2UKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJHdoeSB9CiAgICAkc3RhZ2UgPSBHZXQtVHhTdGFnZSAkRQogICAgaWYgKCRzdGFnZSAtbm90bWF0Y2ggJ1xcXC5lYXN5cm1tLXBhcnRpYWwtWzAtOWEtZl17OH0kJykgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ1RoZSBzdGFnaW5nIGZvbGRlciBvZiB0aGlzIG9wZXJhdGlvbiBpcyBub3QgdGhlIG9uZSBleHBlY3RlZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgIGlmICgtbm90IChUZXN0LVNoYXJlRm9sZGVyICRmb2xkZXIpKSB7IFN0b3AtV2l0aCAnc2hhcmVfdW5yZWFjaGFibGUnICdUaGUgc2hhcmUgY2Fubm90IGJlIHJlYWQsIHNvIG5vdGhpbmcgaXMga25vd24gYWJvdXQgdGhlIHN0YWdpbmcgZm9sZGVyLiBOb3RoaW5nIHdhcyBkZWxldGVkOyBSb2xsIGJhY2sgYWdhaW4gd2hlbiB0aGUgc2hhcmUgYW5zd2Vycy4nIH0KICAgIGlmICgtbm90IChUZXN0LVNoYXJlRm9sZGVyICRzdGFnZSkpIHsgcmV0dXJuIH0KICAgIGlmICgoVGVzdC1TaGFyZUxpbmtVbmRlciAkZm9sZGVyKSAtb3IgKFRlc3QtTGlua0l0ZW0gJHN0YWdlKSkgeyBTdG9wLVdpdGggJ3NoYXJlX3BhdGhfcmVmdXNlZCcgJ1RoZSBzdGFnaW5nIGZvbGRlciBvbiB0aGUgc2hhcmUsIG9yIGEgZm9sZGVyIG9uIHRoZSB3YXkgdG8gaXQsIGlzIGEgbGluaywgc28gbm90aGluZyB3YXMgZGVsZXRlZC4gUmVtb3ZlIHRoZSBsaW5rIG9uIHRoZSBjb21wdXRlciB0aGF0IHNlcnZlcyB0aGUgc2hhcmUsIHRoZW4gUm9sbCBiYWNrIGFnYWluLicgfQogICAgJHRyZWUgPSBHZXQtU2hhcmVUcmVlICRzdGFnZQogICAgaWYgKCR0cmVlLmxpbmtzLkNvdW50IC1ndCAwKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAnVGhlIHN0YWdpbmcgZm9sZGVyIG9uIHRoZSBzaGFyZSBob2xkcyBhIGxpbmssIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuIFJlbW92ZSB0aGUgbGluayBvbiB0aGUgY29tcHV0ZXIgdGhhdCBzZXJ2ZXMgdGhlIHNoYXJlLCB0aGVuIFJvbGwgYmFjayBhZ2Fpbi4nIH0KICAgICRvd24gPSBDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1UeFBhcmFtICRFICd2bUlkJykKICAgICRsaXN0ZWQgPSAkbnVsbAogICAgaWYgKCRudWxsIC1uZSAkSWRzKSB7ICRsaXN0ZWQgPSBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCAkSWRzIH0KICAgICRpbnNpZGUgPSAkc3RhZ2UgKyAnXCcKICAgIGZvcmVhY2ggKCRmIGluIEAoJHRyZWUuZmlsZXMpKSB7CiAgICAgICAgJGZ1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aChbc3RyaW5nXSRmKQogICAgICAgIGlmICgtbm90ICRmdWxsLlN0YXJ0c1dpdGgoJGluc2lkZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICdBIGZpbGUgaXMgbm90IGluc2lkZSB0aGUgc3RhZ2luZyBmb2xkZXIsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgJGxlYWYgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZnVsbCkKICAgICAgICBpZiAoJGxlYWYgLW5lICdlYXN5cm1tLWV4cG9ydC5qc29uJyAtYW5kIC1ub3QgKFRlc3QtRXhwb3J0RmlsZUtpbmQgJGxlYWYpKSB7IFN0b3AtV2l0aCAnc2hhcmVfcGF0aF9yZWZ1c2VkJyAoJ1RoZSBzdGFnaW5nIGZvbGRlciBob2xkcyBhIGZpbGUgdGhhdCBhbiBleHBvcnQgZG9lcyBub3QgKCcgKyAkbGVhZiArICcpLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicpIH0KICAgICAgICAkZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoQCgnLnZtY3gnLCAnLnZtcnMnLCAnLnZtZ3MnLCAnLnZzdicsICcuYmluJykgLWNvbnRhaW5zIFtTeXN0ZW0uSU8uUGF0aF06OkdldEV4dGVuc2lvbigkbGVhZikuVG9Mb3dlckludmFyaWFudCgpIC1hbmQgW2d1aWRdOjpUcnlQYXJzZShbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZVdpdGhvdXRFeHRlbnNpb24oJGxlYWYpLCBbcmVmXSRnKSAtYW5kICRnLlRvU3RyaW5nKCkgLW5lICRvd24pIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkbGlzdGVkIC1vciAkbGlzdGVkIC1jb250YWlucyAkZy5Ub1N0cmluZygpLlN1YnN0cmluZygwLCA4KSkgeyBTdG9wLVdpdGggJ3ZoZF9pbl91c2UnICgnQSBmaWxlIGluIHRoZSBzdGFnaW5nIGZvbGRlciBpcyBuYW1lZCBieSBhbm90aGVyIHZpcnR1YWwgbWFjaGluZScncyBJRCAoJyArICRsZWFmICsgJyksIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJykgfQogICAgICAgIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmIGluIEAoJHRyZWUuZmlsZXMpKSB7IFJlbW92ZS1UeE93bmVkRmlsZSAoW3N0cmluZ10kZikgJHN0YWdlIH0KICAgIGZvcmVhY2ggKCRkIGluIEAoJHRyZWUuZm9sZGVycyB8IFNvcnQtT2JqZWN0IHsgKFtzdHJpbmddJF8pLkxlbmd0aCB9IC1EZXNjZW5kaW5nKSkgeyBSZW1vdmUtVHhFbXB0eUZvbGRlciAoW3N0cmluZ10kZCkgfQogICAgUmVtb3ZlLVR4RW1wdHlGb2xkZXIgJHN0YWdlCn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGtpbmQgaW1wb3J0X2NvcHkgKHZtX2ltcG9ydCBtb2RlIGNvcHksIFczLTUpOiBjb3B5IChvbmUgQklUUyBqb2IsIHRoaXMgY29tcHV0ZXIncyBvd24gYWNjb3VudCByZWFkaW5nIHRoZSBzaGFyZSksIGNvbXBsZXRlLCB2ZXJpZnkgKGEgd29yawojIHRhc2s6IHNpemUsIFNIQS0yNTYgYW5kIFRlc3QtVkhEIG9mIGV2ZXJ5IGZpbGUpLCBwcm9tb3RlICh0aGUgc3RhZ2luZyBmb2xkZXIgaXMgZ2l2ZW4gdGhlIG1hY2hpbmUncyBuYW1lKSwgdGhlbiB0aGUgaW1wb3J0IG9mIGtpbmQgaW1wb3J0IG9uCiMgdGhlIGxvY2FsIGNvcHkuIFRoZSBzdGFnaW5nIGZvbGRlciBpcyA8ZGVzdGluYXRpb24+XC5lYXN5cm1tLXBhcnRpYWwtPG9wSWQ4Pi4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIEdldC1UeENvcHlTdGFnZSgkRSkgewogICAgcmV0dXJuIChKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdkZXN0aW5hdGlvbicpICgnLmVhc3lybW0tcGFydGlhbC0nICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSkKfQpmdW5jdGlvbiBHZXQtVHhDb3B5RmlsZXMoJEUpIHsgcmV0dXJuIEAoR2V0LVByb3AgJEUucGFyYW1zICdmaWxlcycpIH0KIyBUYWtlcyB0aGUgQklUUyBqb2JzIHdyaXR0ZW4gZG93biBmb3IgdGhpcyBvcGVyYXRpb24gYXdheSwgYnkgdGhlaXIgSURzLgpmdW5jdGlvbiBSZW1vdmUtVHhDb3B5Sm9icygkRSkgewogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdiaXRzSm9iJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkam9iID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRvLnZhbHVlKQogICAgICAgIGlmICgkbnVsbCAtbmUgJGpvYikgeyBSZW1vdmUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgICAgIFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnCiAgICB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktY29weSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc291cmNlID0gR2V0LVR4UGFyYW0gJEUgJ3BhdGgnCiAgICAkZGVzdCA9IEdldC1UeFBhcmFtICRFICdkZXN0aW5hdGlvbicKICAgICR3aHkgPSBHZXQtU2hhcmVQYXRoUmVhc29uICRzb3VyY2UgJGZhbHNlCiAgICBpZiAoJHdoeSAtbmUgJycpIHsgU3RvcC1XaXRoICdzaGFyZV9wYXRoX3JlZnVzZWQnICR3aHkgfQogICAgT3Blbi1TaGFyZUZvbGRlciAkc291cmNlCiAgICBBc3NlcnQtU2hhcmVFbmNyeXB0aW9uICRzb3VyY2UgKFRlc3QtVHhTaGFyZVJlcXVpcmVkICRFKQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZGVzdCkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZGVzdCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBkZXN0aW5hdGlvbiBmb2xkZXIgaXMgbm90IHRoZXJlIGFueSBtb3JlLicgfQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggKEdldC1UeFBhcmFtICRFICdmaW5hbCcpKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQSBmb2xkZXIgb2YgdGhlIG1hY2hpbmUnJ3MgbmFtZSBhcHBlYXJlZCBpbiB0aGUgZGVzdGluYXRpb24sIHNvIG5vdGhpbmcgd2FzIGNvcGllZC4nIH0KICAgICRmaWxlcyA9IEdldC1UeENvcHlGaWxlcyAkRQogICAgJGJhZCA9IEdldC1TaGFyZU1pc3NpbmcgJHNvdXJjZSAkZmlsZXMKICAgIGlmICgkYmFkLkNvdW50IC1ndCAwKSB7IFN0b3AtV2l0aCAnaW1wb3J0X3NpemVfbWlzbWF0Y2gnIChHZXQtU2hhcmVNaXNzaW5nUmVmdXNhbCAoW3N0cmluZ10kYmFkWzBdKSkgfQogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdiaXRzSm9iJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb2xkID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRvLnZhbHVlKQogICAgICAgIGlmICgkbnVsbCAtbmUgJG9sZCAtYW5kIFtzdHJpbmddJG9sZC5Kb2JTdGF0ZSAtbmUgJ0Vycm9yJyAtYW5kIFtzdHJpbmddJG9sZC5Kb2JTdGF0ZSAtbmUgJ0NhbmNlbGxlZCcpIHsgU3RvcC1XaXRoICdqb2JfdW5rbm93bicgJ0EgY29weSBqb2Igb2YgdGhpcyBvcGVyYXRpb24gaXMgc3RpbGwgdGhlcmUgYW5kIGlzIG5vdCBmaW5pc2hlZC4gSXQgaXMgd2F0Y2hlZCwgbm90IHJlcGxhY2VkLicgfQogICAgfQogICAgUmVtb3ZlLVR4Q29weUpvYnMgJEUKICAgICRzdGFnZSA9IEdldC1UeENvcHlTdGFnZSAkRQogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRzdGFnZSkgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJ1RoZSBzdGFnaW5nIGZvbGRlciBpcyBhIGxpbmssIHNvIG5vdGhpbmcgd2FzIGNvcGllZC4nIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdzdGFnaW5nRm9sZGVyJyAkc3RhZ2UgMCAkdHJ1ZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAkc291cmNlcyA9IEAoKQogICAgJHRhcmdldHMgPSBAKCkKICAgIGZvcmVhY2ggKCRmIGluICRmaWxlcykgewogICAgICAgICR0YXJnZXQgPSBKb2luLVBhdGggJHN0YWdlIChbc3RyaW5nXSRmLnBhdGgpCiAgICAgICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeShbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCR0YXJnZXQpKQogICAgICAgICMgV2hhdCBhbiBlYXJsaWVyIHRyeSBsZWZ0IGluIGl0cyBvd24gc3RhZ2luZyBmb2xkZXIgaXMgcmVwbGFjZWQuCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHRhcmdldCAtUGF0aFR5cGUgTGVhZikgeyBSZW1vdmUtVHhPd25lZEZpbGUgJHRhcmdldCAkc3RhZ2UgfQogICAgICAgICRzb3VyY2VzICs9ICgkc291cmNlLlRyaW1FbmQoJ1wnKSArICdcJyArIFtzdHJpbmddJGYucGF0aCkKICAgICAgICAkdGFyZ2V0cyArPSAkdGFyZ2V0CiAgICB9CiAgICAkam9iID0gJG51bGwKICAgICRraW5kID0gJycKICAgIHRyeSB7CiAgICAgICAgJGpvYiA9IFN0YXJ0LUJpdHNUcmFuc2ZlciAtU291cmNlICRzb3VyY2VzIC1EZXN0aW5hdGlvbiAkdGFyZ2V0cyAtQXN5bmNocm9ub3VzIC1UcmFuc2ZlclR5cGUgRG93bmxvYWQgLVByaW9yaXR5IEZvcmVncm91bmQgLVJldHJ5SW50ZXJ2YWwgNjAgLURpc3BsYXlOYW1lICgnRWFzeVJNTSBpbXBvcnQgJyArIChbc3RyaW5nXSRFLm9wSWQpLlN1YnN0cmluZygwLCA4KSkgLUVycm9yQWN0aW9uIFN0b3AKICAgIH0gY2F0Y2ggeyAka2luZCA9ICRfLkV4Y2VwdGlvbi5HZXRUeXBlKCkuTmFtZSB9CiAgICBpZiAoJG51bGwgLWVxICRqb2IpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgY29weSBqb2IgY291bGQgbm90IGJlIHN0YXJ0ZWQgKCcgKyAka2luZCArICcpLicpIH0KICAgICRpZCA9IChbZ3VpZF0kam9iLkpvYklkKS5Ub1N0cmluZygpCiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnYml0c0pvYicgJGlkIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgcmV0dXJuIEB7IGpvYklkID0gJGlkOyBqb2JLaW5kID0gJ2JpdHMnIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1jb21wbGV0ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkc3RhZ2UgPSBHZXQtVHhDb3B5U3RhZ2UgJEUKICAgICRpZCA9IFtzdHJpbmddKEdldC1Qcm9wIChAKCRFLnN0ZXBzKVswXSkgJ2pvYklkJykKICAgIGlmICgkaWQgLWVxICcnKSB7IFN0b3AtV2l0aCAnam9iX3Vua25vd24nICdUaGUgSUQgb2YgdGhlIGNvcHkgam9iIHdhcyBub3Qgd3JpdHRlbiBkb3duLCBzbyB0aGUgam9iIGNhbm5vdCBiZSBmb3VuZC4gTm90aGluZyBpcyBhc3N1bWVkOiBSb2xsIGJhY2ssIG9yIHN0YXJ0IHRoZSBpbXBvcnQgYWdhaW4uJyB9CiAgICAkam9iID0gR2V0LUJpdHNKb2JCeUlkICRpZAogICAgaWYgKCRudWxsIC1uZSAkam9iKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGpvYi5Kb2JTdGF0ZSAtbmUgJ1RyYW5zZmVycmVkJykgeyBTdG9wLVdpdGggJ2pvYl91bmtub3duJyAnVGhlIGNvcHkgam9iIGhhcyBub3QgZmluaXNoZWQuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJyB9CiAgICAgICAgdHJ5IHsgQ29tcGxldGUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgY29weSBqb2IgY291bGQgbm90IGJlIGZpbmlzaGVkLicgfQogICAgfQogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtVHhDb3B5RmlsZXMgJEUpKSB7CiAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggKEpvaW4tUGF0aCAkc3RhZ2UgKFtzdHJpbmddJGYucGF0aCkpIC1QYXRoVHlwZSBMZWFmKSkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIGNvcHkgam9iIGZpbmlzaGVkLCBidXQgYSBmaWxlIGlzIG5vdCBpbiB0aGUgc3RhZ2luZyBmb2xkZXIuJyB9CiAgICB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS12ZXJpZnkoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gQHsgd29yayA9IEB7IG5hbWUgPSAndmVyaWZ5JyB9IH0gfQojIFJ1bnMgaW4gYSB3b3JrIHRhc2s6IGV2ZXJ5IGNvcGllZCBmaWxlIGhhcyB0aGUgc2l6ZSBhbmQgU0hBLTI1NiB0aGUgZXhwb3J0IGxpc3RlZCwgYW5kIGV2ZXJ5IGRpc2sgaXMgYSBzb3VuZCB2aXJ0dWFsIGhhcmQgZGlzay4KZnVuY3Rpb24gV29yay1pbXBvcnRfY29weS12ZXJpZnkoJEUsICRTdGVwLCAkWCkgewogICAgJHN0YWdlID0gR2V0LVR4Q29weVN0YWdlICRFCiAgICAkY291bnQgPSAwCiAgICBmb3JlYWNoICgkZiBpbiBAKEdldC1UeENvcHlGaWxlcyAkRSkpIHsKICAgICAgICAkcmVsID0gW3N0cmluZ10kZi5wYXRoCiAgICAgICAgJGxvY2FsID0gSm9pbi1QYXRoICRzdGFnZSAkcmVsCiAgICAgICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGxvY2FsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGl0ZW0gLW9yIFtsb25nXSRpdGVtLkxlbmd0aCAtbmUgW2xvbmddJGYuc2l6ZSkgeyBTdG9wLVdpdGggJ2ltcG9ydF9zaXplX21pc21hdGNoJyAoJ0EgY29waWVkIGZpbGUgaXMgbm90IHRoZSBzaXplIHRoZSBleHBvcnQgbGlzdGVkOiAnICsgJHJlbCArICcuIE5vdGhpbmcgd2FzIHJlZ2lzdGVyZWQuJykgfQogICAgICAgIGlmICgoR2V0LVR4U2hhMjU2ICRsb2NhbCkgLW5lIFtzdHJpbmddJGYuc2hhMjU2KSB7IFN0b3AtSW1wb3J0SGFzaE1pc21hdGNoICgnQSBjb3BpZWQgZmlsZSBpcyBub3QgdGhlIGZpbGUgdGhhdCB3YXMgZXhwb3J0ZWQgKGl0cyBjaGVja3N1bSBkaWZmZXJzKTogJyArICRyZWwgKyAnLiBOb3RoaW5nIHdhcyByZWdpc3RlcmVkLicpIH0KICAgICAgICAkY291bnQrKwogICAgfQogICAgIyBBZnRlciBldmVyeSBmaWxlIGlzIGluIHBsYWNlOiBhIGRpZmZlcmVuY2luZyBkaXNrIGlzIHRlc3RlZCB3aXRoIGl0cyBwYXJlbnRzLgogICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtVHhDb3B5RmlsZXMgJEUpKSB7CiAgICAgICAgJHJlbCA9IFtzdHJpbmddJGYucGF0aAogICAgICAgIGlmIChAKCcudmhkJywgJy52aGR4JywgJy5hdmhkJywgJy5hdmhkeCcpIC1ub3Rjb250YWlucyBbU3lzdGVtLklPLlBhdGhdOjpHZXRFeHRlbnNpb24oJHJlbCkuVG9Mb3dlckludmFyaWFudCgpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkc291bmQgPSAkZmFsc2UKICAgICAgICB0cnkgeyAkc291bmQgPSBbYm9vbF0oSHlwZXItVlxUZXN0LVZIRCAtUGF0aCAoSm9pbi1QYXRoICRzdGFnZSAkcmVsKSAtRXJyb3JBY3Rpb24gU3RvcCkgfSBjYXRjaCB7ICRzb3VuZCA9ICRmYWxzZSB9CiAgICAgICAgaWYgKC1ub3QgJHNvdW5kKSB7IFN0b3AtVmhkSW52YWxpZCAoJ0EgY29waWVkIGRpc2sgaXMgbm90IGEgc291bmQgdmlydHVhbCBoYXJkIGRpc2s6ICcgKyAkcmVsICsgJy4gTm90aGluZyB3YXMgcmVnaXN0ZXJlZC4nKSB9CiAgICB9CiAgICByZXR1cm4gQHsgZmlsZXMgPSAkY291bnQgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pbXBvcnRfY29weS1wcm9tb3RlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRmaW5hbCA9IEdldC1UeFBhcmFtICRFICdmaW5hbCcKICAgIGlmICgoR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZvbGRlcicpIC1lcSAkZmluYWwgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwgLVBhdGhUeXBlIENvbnRhaW5lcikgLWFuZCAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoIChHZXQtVHhDb3B5U3RhZ2UgJEUpKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1wcm9tb3RlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRzdGFnZSA9IEdldC1UeENvcHlTdGFnZSAkRQogICAgJGZpbmFsID0gR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsJwogICAgaWYgKCRudWxsIC1lcSAoR2V0LVByb3AgKEAoJEUuc3RlcHMpWzJdKSAnd29ya1Jlc3VsdCcpKSB7IFN0b3AtSW1wb3J0SGFzaE1pc21hdGNoICdUaGUgY29weSB3YXMgbm90IGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicgfQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQSBmb2xkZXIgb2YgdGhlIG1hY2hpbmUnJ3MgbmFtZSBhcHBlYXJlZCBpbiB0aGUgZGVzdGluYXRpb24sIHNvIG5vdGhpbmcgd2FzIG1vdmVkLiBUaGUgY2hlY2tlZCBjb3B5IHN0YXlzIGluIGl0cyBzdGFnaW5nIGZvbGRlci4nIH0KICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZpbmFsKSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmb2xkZXInICRmaW5hbCAzICRmYWxzZSAkbnVsbAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICBbU3lzdGVtLklPLkRpcmVjdG9yeV06Ok1vdmUoJHN0YWdlLCAkZmluYWwpCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7IGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICdzdGFnaW5nRm9sZGVyJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1kZWZpbmUoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gKEludm9rZS1TdGVwLWltcG9ydC1kZWZpbmUgJEUgJFN0ZXAgJFgpIH0KZnVuY3Rpb24gVGVzdC1TdGVwLWltcG9ydF9jb3B5LWRlZmluZSgkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAoVGVzdC1TdGVwLWltcG9ydC1kZWZpbmUgJEUgJFN0ZXAgJFgpIH0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0X2NvcHktY2hlY2tfZGlza3MoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gKEludm9rZS1TdGVwLWltcG9ydC1jaGVja19kaXNrcyAkRSAkU3RlcCAkWCkgfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pbXBvcnRfY29weS1hZGFwdGVycygkRSwgJFN0ZXAsICRYKSB7IHJldHVybiAoSW52b2tlLVN0ZXAtaW1wb3J0LWFkYXB0ZXJzICRFICRTdGVwICRYKSB9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydF9jb3B5LXJlYWxpemUoJEUsICRTdGVwLCAkWCkgeyByZXR1cm4gKEludm9rZS1TdGVwLWltcG9ydC1yZWFsaXplICRFICRTdGVwICRYKSB9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pbXBvcnRfY29weS1yZWFsaXplKCRFLCAkU3RlcCwgJFgpIHsgcmV0dXJuIChUZXN0LVN0ZXAtaW1wb3J0LXJlYWxpemUgJEUgJFN0ZXAgJFgpIH0KIyBSb2xsIGJhY2sgb2YgdGhlIGNvcHk6IHRoZSBCSVRTIGpvYiwgdGhlbiB0aGUgZmlsZXMgb2YgdGhlIGV4cG9ydCB0aGF0IHRoaXMgb3BlcmF0aW9uIHB1dCBpbnRvIGl0cyBvd24gZm9sZGVyICh0aGUgc3RhZ2luZyBmb2xkZXIsIG9yIHRoZQojIGZvbGRlciBpdCBnYXZlIHRoZSBtYWNoaW5lJ3MgbmFtZSksIGFuZCB0aGUgZm9sZGVycyB0aGV5IGxlYXZlIGVtcHR5LiBUaGV5IGFyZSBjb3BpZXMgb2YgYW4gZXhwb3J0IG5hbWVkIGJ5IHRoZSBleHBvcnRpbmcgbWFjaGluZSdzIG93biBJRCwKIyB3aGljaCB0aGUgc2VydmVyIGxpc3RzLCBzbyB0aGUgbGlzdCBvZiByZWdpc3RlcmVkIElEcyBpcyBubyBndWlkZSBoZXJlOiBhIGZpbGUgaXMga2VwdCwgYW5kIG5vdGhpbmcgYXQgYWxsIGlzIGRlbGV0ZWQsIHdoZW4gYSB2aXJ0dWFsIG1hY2hpbmUsCiMgcGxhbm5lZCBtYWNoaW5lIG9yIGNoZWNrcG9pbnQgb2YgdGhpcyBjb21wdXRlciwgb3IgYSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlciwgdXNlcyBhbnkgb2YgdGhlbS4KZnVuY3Rpb24gVW5kby1kZWxldGVfY29weSgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIFJlbW92ZS1UeENvcHlKb2JzICRFCiAgICAkc3RhZ2UgPSBHZXQtVHhDb3B5U3RhZ2UgJEUKICAgICRmaW5hbCA9IEdldC1UeFBhcmFtICRFICdmaW5hbCcKICAgICRmb2xkZXJzID0gQCgpCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkc3RhZ2UgLVBhdGhUeXBlIENvbnRhaW5lcikgeyAkZm9sZGVycyArPSAkc3RhZ2UgfQogICAgZWxzZWlmICgoR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZvbGRlcicpIC1lcSAkZmluYWwgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZmluYWwgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgJGZvbGRlcnMgKz0gJGZpbmFsIH0KICAgIGZvcmVhY2ggKCRmb2xkZXIgaW4gJGZvbGRlcnMpIHsKICAgICAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmb2xkZXIgJHRydWUpIC1uZSAnJyAtb3IgKFRlc3QtUmVwYXJzZVVuZGVyICRmb2xkZXIpKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhlIGZvbGRlciBvZiB0aGUgY29weSBjYW5ub3QgYmUgdXNlZCwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAkZnUgPSBHZXQtVm1GaWxlVXNlIEAoJGZvbGRlcikKICAgICAgICAkaW5zaWRlID0gJGZvbGRlci5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpICsgJ1wnCiAgICAgICAgZm9yZWFjaCAoJGtleSBpbiBAKCRmdS5Sb290cy5LZXlzKSkgewogICAgICAgICAgICBpZiAoJGtleSAtZXEgJGZvbGRlci5Ub0xvd2VySW52YXJpYW50KCkgLW9yICRrZXkuU3RhcnRzV2l0aCgkaW5zaWRlKSkgeyBTdG9wLVdpdGggJ3ZoZF9pbl91c2UnICdBIHZpcnR1YWwgbWFjaGluZSBvZiB0aGlzIGNvbXB1dGVyIHVzZXMgdGhlIGNvcGllZCBmb2xkZXIsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgfQogICAgICAgICRtaW5lID0gQCgpCiAgICAgICAgZm9yZWFjaCAoJGYgaW4gQChHZXQtVHhDb3B5RmlsZXMgJEUpKSB7CiAgICAgICAgICAgICRwYXRoID0gSm9pbi1QYXRoICRmb2xkZXIgKFtzdHJpbmddJGYucGF0aCkKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhdGggLVBhdGhUeXBlIExlYWYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRwYXRoKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhlIGNvcHkgZ29lcyB0aHJvdWdoIGEgbGluaywgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAgICAgZm9yZWFjaCAoJHUgaW4gQChHZXQtRGlza1VzZXJzICRmdS5EaXNrICRwYXRoKSkgewogICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJHUuaWQgLW5lICcnIC1vciAtbm90IChbc3RyaW5nXSR1Lm5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKS5TdGFydHNXaXRoKCRpbnNpZGUpKSB7IFN0b3AtV2l0aCAndmhkX2luX3VzZScgJ0EgdmlydHVhbCBtYWNoaW5lIG9yIGEgZGlzayBvZiB0aGlzIGNvbXB1dGVyIHVzZXMgYSBjb3BpZWQgZmlsZSwgc28gbm90aGluZyB3YXMgZGVsZXRlZC4nIH0KICAgICAgICAgICAgfQogICAgICAgICAgICAkbWluZSArPSAkcGF0aAogICAgICAgIH0KICAgICAgICBmb3JlYWNoICgkcGF0aCBpbiAkbWluZSkgeyBSZW1vdmUtVHhPd25lZEZpbGUgJHBhdGggJGZvbGRlciB9CiAgICAgICAgZm9yZWFjaCAoJGQgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1SZWN1cnNlIC1EaXJlY3RvcnkgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgU29ydC1PYmplY3QgeyAkXy5GdWxsTmFtZS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsKICAgICAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoW3N0cmluZ10kZC5GdWxsTmFtZSkKICAgICAgICB9CiAgICAgICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm9sZGVyCiAgICB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtaW1wb3J0X2NvcHkoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgICRuYW1lID0gJycKICAgIGlmICgkbnVsbCAtbmUgJFN0ZXApIHsgJG5hbWUgPSBbc3RyaW5nXSRTdGVwLm5hbWUgfQogICAgJHRleHQgPSAnVGhlIGV4cG9ydCBpcyBiZWluZyBjb3BpZWQgZnJvbSB0aGUgc2hhcmUgaW50byBhIHN0YWdpbmcgZm9sZGVyLiBOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIFJlc3VtZSB3YXRjaGVzIHRoZSBzYW1lIGNvcHkgam9iLCBvciBzdGFydHMgaXQgYWdhaW47IFJvbGwgYmFjayByZW1vdmVzIHRoZSBqb2IgYW5kIHdoYXQgd2FzIGNvcGllZC4nCiAgICBpZiAoJG5hbWUgLWVxICdjb21wbGV0ZScgLW9yICRuYW1lIC1lcSAndmVyaWZ5JykgeyAkdGV4dCA9ICdUaGUgY29weSBpcyBpbiBpdHMgc3RhZ2luZyBmb2xkZXIgYW5kIGlzIGJlaW5nIGNoZWNrZWQuIE5vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gUmVzdW1lIGNoZWNrcyBpdCBhZ2FpbjsgUm9sbCBiYWNrIGRlbGV0ZXMgdGhlIGNvcHkuJyB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgeyAkdGV4dCA9ICdUaGUgY29weSB3YXMgY2hlY2tlZCBhbmQgaXMgZ2l2ZW4gdGhlIG1hY2hpbmUnJ3MgbmFtZSBuZXh0LiBOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIFJlc3VtZSBnb2VzIG9uOyBSb2xsIGJhY2sgZGVsZXRlcyB0aGUgY29weS4nIH0KICAgIGlmIChAKCdkZWZpbmUnLCAnY2hlY2tfZGlza3MnLCAnYWRhcHRlcnMnLCAncmVhbGl6ZScpIC1jb250YWlucyAkbmFtZSkgeyAkdGV4dCA9ICdUaGUgY29weSBpcyBpbiBpdHMgZm9sZGVyIGFuZCBpcyBiZWluZyBpbXBvcnRlZC4gUmVzdW1lIGdvZXMgb247IFJvbGwgYmFjayByZW1vdmVzIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBhbmQgdGhlIGNvcHkuIElmIHRoZSBtYWNoaW5lIGlzIGFscmVhZHkgcmVnaXN0ZXJlZCwgbm90aGluZyBvZiBpdCBpcyBkZWxldGVkLicgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ2ltcG9ydF9jb3B5LicgKyAkbmFtZTsgdGV4dCA9ICR0ZXh0IH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBzdG9yYWdlX21vdmU6IHZtX21vdmVfc3RvcmFnZSBhbmQgdmhkX21vdmUuIFN0ZXAgbW92ZTogSHlwZXItVidzIHN0b3JhZ2UgbWlncmF0aW9uIHRvIHRoaXMgaG9zdCwgc3RhcnRlZCBhbmQgdGhlbiB3YXRjaGVkLgojIFRoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGNoYW5nZWQgdW50aWwgSHlwZXItViBzYXlzIHRoZSBtb3ZlIGlzIGRvbmUuIEJvdGggZW5kcyBhcmUgcmVjb3JkZWQgYmVmb3JlIGFueXRoaW5nIGlzIHdyaXR0ZW46IGZvbGRlcnMgZm9yCiMgYSBtb3ZlIG9mIHRoZSBtYWNoaW5lJ3MgZmlsZXMsIHRoZSB0d28gZGlzayBmaWxlcyAobmV2ZXIgdGhlaXIgZm9sZGVycywgd2hpY2ggbWF5IGhvbGQgb3RoZXIgZGlza3MpIGZvciBhIG1vdmUgb2Ygb25lIGRpc2suCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtVHhNaWdyYXRpb25TZXR0aW5ncyhbaW50XSRUeXBlKSB7CiAgICBmb3JlYWNoICgkaSBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICdyb290XHZpcnR1YWxpemF0aW9uXHYyJyAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbU1pZ3JhdGlvblNldHRpbmdEYXRhKSkgewogICAgICAgIGlmIChbaW50XSRpLk1pZ3JhdGlvblR5cGUgLWVxICRUeXBlKSB7IHJldHVybiAkaSB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoZXJlIHRoZSBvbmUgZGlzayBvZiB2aGRfbW92ZSBpcyB0byBiZS4KZnVuY3Rpb24gR2V0LVR4RGlza1RhcmdldCgkRSkgewogICAgcmV0dXJuIChKb2luLVBhdGggKEdldC1UeFBhcmFtICRFICdwYXRoJykgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKChHZXQtVHhQYXJhbSAkRSAnZGlza1BhdGgnKSkpKQp9CiMgV2hldGhlciB0aGUgVk0gYWxyZWFkeSBpcyB3aGVyZSB0aGUgbW92ZSB3YXMgdG8gcHV0IGl0OiB0aGUgY29uZmlndXJhdGlvbiByb290IGFuZCwgdW5sZXNzIG9ubHkgdGhlIGNvbmZpZ3VyYXRpb24gbW92ZXMsIGV2ZXJ5IGRpc2sKIyB1bmRlciB0aGUgZGVzdGluYXRpb247IGZvciBvbmUgZGlzaywgdGhhdCBkaXNrIGF0dGFjaGVkIGZyb20gdGhlIGRlc3RpbmF0aW9uLgpmdW5jdGlvbiBUZXN0LVR4TW92ZWQoW3N0cmluZ10kVm1JZCwgW3N0cmluZ10kRGVzdCwgW3N0cmluZ10kU2NvcGUgPSAnYWxsJywgW3N0cmluZ10kRGlzayA9ICcnKSB7CiAgICAkc3lzID0gR2V0LVR4U3lzdGVtICRWbUlkICdNc3ZtX0NvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkc3lzKSB7IHJldHVybiAkZmFsc2UgfQogICAgJHNldHRpbmdzID0gR2V0LVR4U2V0dGluZ3MgJHN5cwogICAgaWYgKCRudWxsIC1lcSAkc2V0dGluZ3MpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoJERpc2sgLW5lICcnKSB7IHJldHVybiAoQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MgfCBXaGVyZS1PYmplY3QgeyAkXy5wYXRoLkVxdWFscygkRGlzaywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgfSkuQ291bnQgLWVxIDEpIH0KICAgIGlmICgtbm90IChbc3RyaW5nXSRzZXR0aW5ncy5Db25maWd1cmF0aW9uRGF0YVJvb3QpLlRyaW1FbmQoJ1wnKS5FcXVhbHMoJERlc3QuVHJpbUVuZCgnXCcpLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgkU2NvcGUgLWVxICdjb25maWcnKSB7IHJldHVybiAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZCBpbiBAKEdldC1UeERpc2tzICRzZXR0aW5ncykpIHsKICAgICAgICBpZiAoJGQua2luZCAtZXEgJ2Rpc2snIC1hbmQgLW5vdCAoVGVzdC1UeEluc2lkZSAkZC5wYXRoICREZXN0KSkgeyByZXR1cm4gJGZhbHNlIH0KICAgIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgU3RhcnRzIEh5cGVyLVYncyBzdG9yYWdlIG1pZ3JhdGlvbiB3aXRoIHRoZSBzZXR0aW5ncyBhcyB0aGV5IGFyZSB0byBiZSAoJERpc2tzOiB0aGUgZGlzayBzZXR0aW5ncyB0aGF0IGNoYW5nZSwgbm9uZSB3aGVuIG5vIGRpc2sgbW92ZXMpLgpmdW5jdGlvbiBTdGFydC1UeFN0b3JhZ2VNb3ZlKCRTeXN0ZW0sICRTZXR0aW5ncywgW3N0cmluZ1tdXSREaXNrcykgewogICAgJG1zID0gR2V0LVR4TWlncmF0aW9uU2V0dGluZ3MgMzI3NjkKICAgIGlmICgkbnVsbCAtZXEgJG1zKSB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgdmVyc2lvbiBvZiBIeXBlci1WIGNhbm5vdCBtb3ZlIGEgdmlydHVhbCBtYWNoaW5lJydzIHN0b3JhZ2UgdGhpcyB3YXkuJyB9CiAgICAkbWlnID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1NaWdyYXRpb25TZXJ2aWNlKVswXQogICAgJGNhbGwgPSBAeyBDb21wdXRlclN5c3RlbSA9ICRTeXN0ZW07IE1pZ3JhdGlvblNldHRpbmdEYXRhID0gKENvbnZlcnRUby1UeENpbVRleHQgJG1zKTsgTmV3U3lzdGVtU2V0dGluZ0RhdGEgPSAoQ29udmVydFRvLVR4Q2ltVGV4dCAkU2V0dGluZ3MpIH0KICAgIGlmICgkRGlza3MuQ291bnQgLWd0IDApIHsgJGNhbGwuTmV3UmVzb3VyY2VTZXR0aW5nRGF0YSA9ICREaXNrcyB9CiAgICAkciA9IEludm9rZS1DaW1NZXRob2QgLUlucHV0T2JqZWN0ICRtaWcgLU1ldGhvZE5hbWUgTWlncmF0ZVZpcnR1YWxTeXN0ZW1Ub0hvc3QgLUFyZ3VtZW50cyAkY2FsbCAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtpbnRdJHIuUmV0dXJuVmFsdWUgLW5lIDQwOTYpIHsgU3RvcC1Gb3JDaW1Db2RlIChbaW50XSRyLlJldHVyblZhbHVlKSB9CiAgICByZXR1cm4gQHsgam9iSWQgPSAoR2V0LVR4Sm9iSWQgJHIpOyBqb2JLaW5kID0gJ3ZtbXMnIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1zdG9yYWdlX21vdmUtbW92ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZGVzdCA9IEdldC1UeFBhcmFtICRFICdwYXRoJwogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZGVzdCkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICAkdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVR4UGFyYW0gJEUgJ3ZtSWQnKQogICAgJHN5cyA9IEdldC1UeFN5c3RlbSAkdm1JZCAnTXN2bV9Db21wdXRlclN5c3RlbScKICAgIGlmICgkbnVsbCAtZXEgJHN5cykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRzZXR0aW5ncyA9IEdldC1UeFNldHRpbmdzICRzeXMKICAgICRkaXNrID0gR2V0LVR4UGFyYW0gJEUgJ2Rpc2tQYXRoJwogICAgaWYgKCRkaXNrIC1uZSAnJykgewogICAgICAgICRmb3VuZCA9IEAoR2V0LVR4RGlza3MgJHNldHRpbmdzIHwgV2hlcmUtT2JqZWN0IHsgJF8ua2luZCAtZXEgJ2Rpc2snIC1hbmQgJF8ucGF0aC5FcXVhbHMoJGRpc2ssIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIH0pCiAgICAgICAgaWYgKCRmb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ2Rpc2tfY2hhbmdlZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgbm8gbG9uZ2VyIHVzZXMgdGhhdCBkaXNrLicgfQogICAgICAgICR0YXJnZXQgPSBHZXQtVHhEaXNrVGFyZ2V0ICRFCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHRhcmdldCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ1RoYXQgZm9sZGVyIGFscmVhZHkgaGFzIGEgZmlsZSBvZiB0aGUgZGlzaycncyBuYW1lLicgfQogICAgICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmaWxlJyAkZGlzayAwICR0cnVlICRudWxsCiAgICAgICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ2ZpbGUnICR0YXJnZXQgMCAkdHJ1ZSAkbnVsbAogICAgICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGRlc3QpCiAgICAgICAgJGZvdW5kWzBdLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgkdGFyZ2V0KQogICAgICAgIHJldHVybiAoU3RhcnQtVHhTdG9yYWdlTW92ZSAkc3lzICRzZXR0aW5ncyBAKChDb252ZXJ0VG8tVHhDaW1UZXh0ICRmb3VuZFswXS5zZXR0aW5nKSkpCiAgICB9CiAgICAkY29uZmlnT25seSA9ICgoR2V0LVR4UGFyYW0gJEUgJ3Njb3BlJykgLWVxICdjb25maWcnKQogICAgJHNvdXJjZSA9IFtzdHJpbmddJHNldHRpbmdzLkNvbmZpZ3VyYXRpb25EYXRhUm9vdAogICAgIyBCb3RoIGZvbGRlcnMgYXJlIGxlZnRvdmVyIGNhbmRpZGF0ZXMgKHRoZSBzb3VyY2Uga2VlcHMgd2hhdCB0aGUgbW92ZSBkaWQgbm90IHRha2U7IHRoZSB0YXJnZXQgaG9sZHMgYSBoYWxmIG1vdmUpLiBUaGUgaG9zdCdzIHR3bwogICAgIyBkZWZhdWx0IGZvbGRlcnMgYXJlIG5ldmVyIG9mZmVyZWQsIGFuZCBuZWl0aGVyIGlzIGEgc291cmNlIHRoYXQga2VlcHMgZGlza3Mgb2YgdGhlIG1hY2hpbmUuCiAgICAkZGVmYXVsdHMgPSBAKCkKICAgICRoID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICBmb3JlYWNoICgkZiBpbiBAKFtzdHJpbmddJGguVmlydHVhbE1hY2hpbmVQYXRoLCBbc3RyaW5nXSRoLlZpcnR1YWxIYXJkRGlza1BhdGgpKSB7IGlmICgkZiAtbmUgJycpIHsgJGRlZmF1bHRzICs9ICRmLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkgfSB9CiAgICAka2VlcHNEaXNrcyA9ICRjb25maWdPbmx5IC1hbmQgQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MgfCBXaGVyZS1PYmplY3QgeyBUZXN0LVR4SW5zaWRlICRfLnBhdGggJHNvdXJjZSB9KS5Db3VudCAtZ3QgMAogICAgaWYgKCRzb3VyY2UgLW5lICcnIC1hbmQgLW5vdCAka2VlcHNEaXNrcyAtYW5kICRkZWZhdWx0cyAtbm90Y29udGFpbnMgJHNvdXJjZS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpKSB7ICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmb2xkZXInICRzb3VyY2UgMCAkdHJ1ZSAkbnVsbCB9CiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnZm9sZGVyJyAkZGVzdCAwICR0cnVlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRyZXMgPSBAKCkKICAgIGlmICgkY29uZmlnT25seSkgewogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGRlc3QpCiAgICB9IGVsc2UgewogICAgICAgICRkaXNrcyA9IEpvaW4tUGF0aCAkZGVzdCAnVmlydHVhbCBIYXJkIERpc2tzJwogICAgICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGRpc2tzKQogICAgICAgICR1c2VkID0gQHt9CiAgICAgICAgZm9yZWFjaCAoJGEgaW4gQChHZXQtVHhEaXNrcyAkc2V0dGluZ3MpKSB7CiAgICAgICAgICAgIGlmICgkYS5raW5kIC1uZSAnZGlzaycpIHsgY29udGludWUgfQogICAgICAgICAgICAkbGVhZiA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRhLnBhdGgpCiAgICAgICAgICAgICR0cnkgPSAxCiAgICAgICAgICAgIHdoaWxlICgkdXNlZC5Db250YWluc0tleSgkbGVhZi5Ub0xvd2VySW52YXJpYW50KCkpKSB7CiAgICAgICAgICAgICAgICAkdHJ5KysKICAgICAgICAgICAgICAgICRsZWFmID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRhLnBhdGgpICsgJ18nICsgW3N0cmluZ10kdHJ5ICsgW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRhLnBhdGgpCiAgICAgICAgICAgIH0KICAgICAgICAgICAgJHVzZWRbJGxlYWYuVG9Mb3dlckludmFyaWFudCgpXSA9ICR0cnVlCiAgICAgICAgICAgICRhLnNldHRpbmcuSG9zdFJlc291cmNlID0gQCgoSm9pbi1QYXRoICRkaXNrcyAkbGVhZikpCiAgICAgICAgICAgICRyZXMgKz0gKENvbnZlcnRUby1UeENpbVRleHQgJGEuc2V0dGluZykKICAgICAgICB9CiAgICB9CiAgICAkc2V0dGluZ3MuQ29uZmlndXJhdGlvbkRhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5TbmFwc2hvdERhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5Td2FwRmlsZURhdGFSb290ID0gJGRlc3QKICAgICRzZXR0aW5ncy5HdWVzdFN0YXRlRGF0YVJvb3QgPSAkZGVzdAogICAgcmV0dXJuIChTdGFydC1UeFN0b3JhZ2VNb3ZlICRzeXMgJHNldHRpbmdzICRyZXMpCn0KZnVuY3Rpb24gVGVzdC1TdGVwLXN0b3JhZ2VfbW92ZS1tb3ZlKCRFLCAkU3RlcCwgJFgpIHsKICAgICRkaXNrID0gJycKICAgIGlmICgoR2V0LVR4UGFyYW0gJEUgJ2Rpc2tQYXRoJykgLW5lICcnKSB7ICRkaXNrID0gR2V0LVR4RGlza1RhcmdldCAkRSB9CiAgICBpZiAoVGVzdC1UeE1vdmVkIChDb252ZXJ0VG8tR3VpZFRleHQgKEdldC1UeFBhcmFtICRFICd2bUlkJykpIChHZXQtVHhQYXJhbSAkRSAncGF0aCcpIChHZXQtVHhQYXJhbSAkRSAnc2NvcGUnKSAkZGlzaykgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQojIHZoZF9tb3ZlIG9ubHk6IHRoZSBkaXNrIGF0IGl0cyBuZXcgcGxhY2UgaXMgdGhlIG1hY2hpbmUncywgbm90IGEgbGVmdG92ZXIuIChVbnRpbCB0aGUgbW92ZSBzdWNjZWVkZWQgaXQgaXMgb25lLCBzbyB0aGlzIGlzIGEgc3RlcCBvZiBpdHMgb3duLikKZnVuY3Rpb24gSW52b2tlLVN0ZXAtc3RvcmFnZV9tb3ZlLWtlZXAoJEUsICRTdGVwLCAkWCkgewogICAgJHRhcmdldCA9IEdldC1UeERpc2tUYXJnZXQgJEUKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ2ZpbGUnIC1hbmQgW3N0cmluZ10kby52YWx1ZSAtZXEgJHRhcmdldCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBUZXN0LVN0ZXAtc3RvcmFnZV9tb3ZlLWtlZXAoJEUsICRTdGVwLCAkWCkgewogICAgJHRhcmdldCA9IEdldC1UeERpc2tUYXJnZXQgJEUKICAgIGlmIChAKCRFLm91dHB1dHMgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXSRfLnZhbHVlIC1lcSAkdGFyZ2V0IC1hbmQgW3N0cmluZ10kXy5zdGF0ZSAtZXEgJ3Byb21vdGVkJyB9KS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBHZXQtU2FmZS1zdG9yYWdlX21vdmUoJEUsICRTdGVwID0gJG51bGwsICRYID0gJG51bGwpIHsKICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdzdG9yYWdlX21vdmUubW92ZSc7IHRleHQgPSAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgY2hhbmdlZCB1bnRpbCBIeXBlci1WIHJlcG9ydHMgdGhlIG1vdmUgZG9uZTogaXRzIGZpbGVzIGFyZSBpbiB0aGUgb2xkIGZvbGRlciBvciBpbiB0aGUgbmV3IG9uZS4gUmVzdW1lIGxvb2tzIGF0IHdoaWNoLCBhbmQgZmluaXNoZXMgdGhlIG1vdmUgaWYgaXQgaXMgbm90IHlldCBkb25lLicgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBraW5kIGltcG9ydDogdm1faW1wb3J0LiBTdGVwcyBkZWZpbmUgKGEgcGxhbm5lZCBWTSBmcm9tIHRoZSBjb25maWd1cmF0aW9uKSwgY2hlY2tfZGlza3MsIGFkYXB0ZXJzLCByZWFsaXplLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LVR4UGxhbm5lZE9mKCRFKSB7CiAgICAkaWQgPSBHZXQtVHhPdXRwdXRWYWx1ZSAkRSAncGxhbm5lZFZtJwogICAgaWYgKCRpZCAtZXEgJycpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGVyZSBpcyBubyBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBmb3IgdGhpcyBpbXBvcnQuJyB9CiAgICAkcGxhbm5lZCA9IEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJwogICAgaWYgKCRudWxsIC1lcSAkcGxhbm5lZCkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgdGhlcmUgYW55IG1vcmUuJyB9CiAgICByZXR1cm4gJHBsYW5uZWQKfQpmdW5jdGlvbiBUZXN0LVN0ZXAtaW1wb3J0LWRlZmluZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkaWQgPSBHZXQtVHhPdXRwdXRWYWx1ZSAkRSAncGxhbm5lZFZtJwogICAgaWYgKCRpZCAtbmUgJycgLWFuZCAkbnVsbCAtbmUgKEdldC1UeFN5c3RlbSAkaWQgJ01zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtJykpIHsgcmV0dXJuICdkb25lJyB9CiAgICByZXR1cm4gJ25vdGRvbmUnCn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LWRlZmluZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkdm1jeCA9IEdldC1UeFBhcmFtICRFICd2bWN4JwogICAgJHJvb3QgPSBHZXQtVHhQYXJhbSAkRSAncm9vdCcKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJHZtY3gpIC1uZSAnJyAtb3IgKEdldC1QYXRoUmVhc29uICRyb290KSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGF0IGZvbGRlciBjYW5ub3QgYmUgdXNlZC4nIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICR2bWN4IC1QYXRoVHlwZSBMZWFmKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjb25maWd1cmF0aW9uIGZpbGUgaXMgbm90IHRoZXJlIGFueSBtb3JlLicgfQogICAgJG5ld0lkID0gKChHZXQtVHhQYXJhbSAkRSAnbW9kZScpIC1lcSAnbmV3SWQnKQogICAgIyBBIGtlcHQgSUQgaXMgdGhlIGNvbmZpZ3VyYXRpb24gZmlsZSdzIG5hbWUsIHNvIHRoZSBwbGFubmVkIFZNIGlzIGpvdXJuYWxlZCBiZWZvcmUgaXQgZXhpc3RzLiBBIG5ldyBJRCBpcyBrbm93biBvbmx5IG9uY2UgaXQgZG9lcy4KICAgICRleHBlY3QgPSAnJwogICAgaWYgKC1ub3QgJG5ld0lkKSB7CiAgICAgICAgJGcgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCR2bWN4KSwgW3JlZl0kZykpIHsgJGV4cGVjdCA9ICRnLlRvU3RyaW5nKCkgfQogICAgfQogICAgaWYgKCRleHBlY3QgLW5lICcnKSB7CiAgICAgICAgJG51bGwgPSBBZGQtT3BPdXRwdXQgJEUgJ3BsYW5uZWRWbScgJGV4cGVjdCAwICR0cnVlICRudWxsCiAgICAgICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICB9CiAgICAkcGxhbm5lZCA9IEltcG9ydC1UeFBsYW5uZWQgJHZtY3ggKEpvaW4tUGF0aCAkcm9vdCAnU25hcHNob3RzJykgJG5ld0lkCiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddJHBsYW5uZWQuTmFtZSkKICAgIGlmICgkaWQgLW5lICRleHBlY3QpIHsKICAgICAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAncGxhbm5lZFZtJyAkaWQgMCAkdHJ1ZSAkbnVsbAogICAgICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgfQogICAgaWYgKC1ub3QgKFtzdHJpbmddJHBsYW5uZWQuRWxlbWVudE5hbWUpLkVxdWFscygoR2V0LVR4UGFyYW0gJEUgJ3ZtTmFtZScpLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgaWYgKFJlbW92ZS1UeFBsYW5uZWQgJGlkKSB7IFNldC1UeE91dHB1dHNHb25lICRFICdwbGFubmVkVm0nIH0KICAgICAgICBTdG9wLVR4Q2hhbmdlZAogICAgfQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gSW52b2tlLVN0ZXAtaW1wb3J0LWNoZWNrX2Rpc2tzKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwbGFubmVkID0gR2V0LVR4UGxhbm5lZE9mICRFCiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddJHBsYW5uZWQuTmFtZSkKICAgICRyb290ID0gR2V0LVR4UGFyYW0gJEUgJ3Jvb3QnCiAgICAkc2V0dGluZ3MgPSBHZXQtVHhTZXR0aW5ncyAkcGxhbm5lZAogICAgJGZ1ID0gR2V0LVZtRmlsZVVzZSBAKCRyb290KQogICAgJGJhZCA9IEdldC1UeEJhZERpc2sgKFJlc29sdmUtVHhEaXNrcyAkc2V0dGluZ3MgJHJvb3QgJGZ1ICRpZCAkZmFsc2UpCiAgICBpZiAoJG51bGwgLW5lICRiYWQpIHsKICAgICAgICAjIEEgY29uZmlndXJhdGlvbiB0aGF0IG5hbWVzIGEgZGlzayBvdXRzaWRlIHRoZSBmb2xkZXIgaXMgbmV2ZXIgdXNlZDogdGhlIHBsYW5uZWQgVk0gaXMgZGVzdHJveWVkLCBub3RoaW5nIGlzIHJlZ2lzdGVyZWQuCiAgICAgICAgaWYgKFJlbW92ZS1UeFBsYW5uZWQgJGlkKSB7IFNldC1UeE91dHB1dHNHb25lICRFICdwbGFubmVkVm0nIH0KICAgICAgICBTdG9wLVR4RGlza091dHNpZGUgJGJhZAogICAgfQogICAgJG51bGwgPSBSZXNvbHZlLVR4RGlza3MgJHNldHRpbmdzICRyb290ICRmdSAkaWQgJHRydWUKICAgIHJldHVybiBAeyBkb25lID0gJHRydWUgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydC1hZGFwdGVycygkRSwgJFN0ZXAsICRYKSB7CiAgICAkcGxhbm5lZCA9IEdldC1UeFBsYW5uZWRPZiAkRQogICAgJHNldHRpbmdzID0gR2V0LVR4U2V0dGluZ3MgJHBsYW5uZWQKICAgICRudWxsID0gU2V0LVR4QWRhcHRlcnMgJHNldHRpbmdzIChHZXQtVHhQYXJhbSAkRSAnc3dpdGNoSWQnKSAkdHJ1ZQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KZnVuY3Rpb24gVGVzdC1TdGVwLWltcG9ydC1yZWFsaXplKCRFLCAkU3RlcCwgJFgpIHsKICAgICRpZCA9IEdldC1UeE91dHB1dFZhbHVlICRFICdwbGFubmVkVm0nCiAgICBpZiAoJGlkIC1uZSAnJyAtYW5kICRudWxsIC1uZSAoR2V0LVR4U3lzdGVtICRpZCAnTXN2bV9Db21wdXRlclN5c3RlbScpIC1hbmQgJG51bGwgLWVxIChHZXQtVHhTeXN0ZW0gJGlkICdNc3ZtX1BsYW5uZWRDb21wdXRlclN5c3RlbScpKSB7IHJldHVybiAnZG9uZScgfQogICAgcmV0dXJuICdub3Rkb25lJwp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWltcG9ydC1yZWFsaXplKCRFLCAkU3RlcCwgJFgpIHsKICAgICRwbGFubmVkID0gR2V0LVR4UGxhbm5lZE9mICRFCiAgICAkaWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgKFtzdHJpbmddJHBsYW5uZWQuTmFtZSkKICAgICRpdGVtcyA9IEAoVGVzdC1UeFBsYW5uZWQgJHBsYW5uZWQpCiAgICBpZiAoJGl0ZW1zLkNvdW50IC1ndCAwKSB7IFN0b3AtVHhJbmNvbXBhdGlibGUgKFtzdHJpbmddJGl0ZW1zWzBdLm1lc3NhZ2UpIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICd2bScgJGlkIDMgJGZhbHNlICRudWxsCiAgICAkbnVsbCA9IFNhdmUtT3BFbnRyeSAkRSAkZmFsc2UKICAgICRyID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgKEdldC1UeFNlcnZpY2UpIC1NZXRob2ROYW1lIFJlYWxpemVQbGFubmVkU3lzdGVtIC1Bcmd1bWVudHMgQHsgUGxhbm5lZFN5c3RlbSA9ICRwbGFubmVkIH0gLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbaW50XSRyLlJldHVyblZhbHVlIC1lcSAwKSB7IHJldHVybiBAeyBkb25lID0gJHRydWUgfSB9CiAgICBpZiAoW2ludF0kci5SZXR1cm5WYWx1ZSAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgKFtpbnRdJHIuUmV0dXJuVmFsdWUpIH0KICAgIHJldHVybiBAeyBqb2JJZCA9IChHZXQtVHhKb2JJZCAkcik7IGpvYktpbmQgPSAndm1tcycgfQp9CiMgUm9sbCBiYWNrOiB0aGUgcGxhbm5lZCBWTSBpcyBkZXN0cm95ZWQgKG9ubHkgYSBwbGFubmVkIFZNLCBieSBpdHMgSUQpLiBBIHZpcnR1YWwgbWFjaGluZSB0aGF0IHdhcyByZWFsaXplZCBpcyBuZXZlciB0b3VjaGVkLgpmdW5jdGlvbiBVbmRvLWRlc3Ryb3lfcGxhbm5lZCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAncGxhbm5lZFZtJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoUmVtb3ZlLVR4UGxhbm5lZCAoW3N0cmluZ10kby52YWx1ZSkpIHsgU2V0LVByb3AgJG8gJ3N0YXRlJyAnZ29uZScgfSBlbHNlIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgY291bGQgbm90IHJlbW92ZSB0aGUgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUuJyB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LVNhZmUtaW1wb3J0KCRFLCAkU3RlcCA9ICRudWxsLCAkWCA9ICRudWxsKSB7CiAgICAkbmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRTdGVwKSB7ICRuYW1lID0gW3N0cmluZ10kU3RlcC5uYW1lIH0KICAgICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkICh1bnJlZ2lzdGVyZWQpIHZpcnR1YWwgbWFjaGluZSBtYXkgZXhpc3Q6IFJlc3VtZSBtYWtlcyBpdCBhZ2FpbiwgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJwogICAgaWYgKCRuYW1lIC1lcSAnY2hlY2tfZGlza3MnKSB7ICR0ZXh0ID0gJ05vdGhpbmcgaXMgcmVnaXN0ZXJlZC4gQSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBleGlzdHMsIGFuZCBpdHMgZGlza3MgYXJlIGJlaW5nIGNoZWNrZWQuIFJlc3VtZSBnb2VzIG9uOyBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgIGlmICgkbmFtZSAtZXEgJ2FkYXB0ZXJzJykgeyAkdGV4dCA9ICdOb3RoaW5nIGlzIHJlZ2lzdGVyZWQuIEEgcGxhbm5lZCB2aXJ0dWFsIG1hY2hpbmUgZXhpc3RzIHdpdGggaXRzIGRpc2tzIGNoZWNrZWQsIGFuZCBpdHMgbmV0d29yayBhZGFwdGVycyBhcmUgYmVpbmcgc2V0LiBSZXN1bWUgZ29lcyBvbjsgUm9sbCBiYWNrIHJlbW92ZXMgaXQuJyB9CiAgICBpZiAoJG5hbWUgLWVxICdyZWFsaXplJykgeyAkdGV4dCA9ICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIGJlaW5nIHJlZ2lzdGVyZWQuIFJlc3VtZSBjaGVja3Mgd2hldGhlciBpdCBpcyBhbmQgZmluaXNoZXM7IFJvbGwgYmFjayByZW1vdmVzIHRoZSBwbGFubmVkIHZpcnR1YWwgbWFjaGluZSBpZiBpdCBpcyBub3QgcmVnaXN0ZXJlZCB5ZXQuJyB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaW1wb3J0LicgKyAkbmFtZTsgdGV4dCA9ICR0ZXh0IH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMga2luZCBpc29fZmV0Y2g6IGlzb19mZXRjaCAoV1AtSSkuIFN0ZXBzOiBkb3dubG9hZCAoYSBCSVRTIGpvYiB3cml0ZXMgdGhlIGltYWdlIGludG8gYSBwYXJ0aWFsIGZpbGUgaW4gYSBzdGFnaW5nIGZvbGRlciBvZiBpdHMgb3duKSwgY29tcGxldGUKIyAodGhlIGpvYiBpcyBmaW5pc2hlZCwgYnkgaXRzIElEKSwgaGFzaCAodGhlIFNIQS0yNTYgb2YgdGhlIHBhcnRpYWwgZmlsZSwgaW4gYSB3b3JrIHRhc2spLCBwcm9tb3RlICh0aGUgY2hlY2tlZCBmaWxlIGlzIHJlbmFtZWQgdG8gaXRzIG5hbWUpLgojIFRoZSBJRCBvZiB0aGUgQklUUyBqb2IgaXMgd3JpdHRlbiBkb3duLCBmbHVzaGVkLCBiZWZvcmUgdGhlIHN0ZXAgaXMgY2FsbGVkIHJ1bm5pbmcsIGFuZCBpdCBpcyB0aGUgb25seSB3YXkgdGhlIGpvYiBpcyBmb3VuZCBhZ2FpbjogbmV2ZXIgYnkKIyBuYW1lIG9yIGJ5IHBvc2l0aW9uLiBBIGpvYiB0aGF0IGNhbm5vdCBiZSBmb3VuZCBpcyBub3QgImZhaWxlZCIgYW5kIG5vdCAiZG9uZSI6IHRoZSBzdGVwIGlzIGludGVycnVwdGVkIGFuZCBhIHBlcnNvbiBkZWNpZGVzLiBUaGUgaW1hZ2UgaGFzCiMgaXRzIG5hbWUgb25seSBhZnRlciBpdHMgU0hBLTI1NiBtYXRjaGVkIHRoZSBvbmUgdGhlIHJlcXVlc3QgY2FycmllZDsgdGhlIHN0YXRlIG9mIGEgam9iIGFsb25lIG5ldmVyIG1ha2VzIGl0IHJlYWR5LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LUlzb0ZpbmFsKCRFKSB7IHJldHVybiAoR2V0LVR4UGFyYW0gJEUgJ3BhdGgnKSB9CmZ1bmN0aW9uIEdldC1Jc29QYXJ0T2YoJEUpIHsgcmV0dXJuIChHZXQtSXNvUGFydFBhdGggKEdldC1Jc29GaW5hbCAkRSkgKFtzdHJpbmddJEUub3BJZCkpIH0KZnVuY3Rpb24gQWRkLUlzb091dHB1dE9uY2UoJEUsIFtzdHJpbmddJEtpbmQsIFtzdHJpbmddJFZhbHVlLCBbaW50XSRTdGVwKSB7CiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJEtpbmQgLWFuZCBbc3RyaW5nXSRvLnZhbHVlIC1lcSAkVmFsdWUgLWFuZCBbc3RyaW5nXSRvLnN0YXRlIC1uZSAnZ29uZScpIHsgcmV0dXJuIH0KICAgIH0KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICRLaW5kICRWYWx1ZSAkU3RlcCAkdHJ1ZSAkbnVsbAp9CiMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZTsgdGhhdCBpcyAtMSBoZXJlLCBhbmQgbmV2ZXIgYW4gb3ZlcmZsb3cgb2YgYSBbbG9uZ10uCmZ1bmN0aW9uIENvbnZlcnRUby1Jc29CeXRlcygkVmFsdWUpIHsKICAgICR1ID0gW3VpbnQ2NF0wCiAgICB0cnkgeyAkdSA9IFt1aW50NjRdJFZhbHVlIH0gY2F0Y2ggeyByZXR1cm4gW2xvbmddLTEgfQogICAgaWYgKCR1IC1ndCBbdWludDY0XVtsb25nXTo6TWF4VmFsdWUpIHsgcmV0dXJuIFtsb25nXS0xIH0KICAgIHJldHVybiBbbG9uZ10kdQp9CiMgVGFrZXMgYXdheSB3aGF0IGFuIGltYWdlIGRvd25sb2FkIG1hZGUsIGJ5IHRoZSBJRCB3cml0dGVuIGRvd24gZm9yIGl0OiB0aGUgam9iIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFuZCBpdHMgZm9sZGVyICh0aGUgcm9sbGJhY2sgb2YgdGhlIGRvd25sb2FkIHN0ZXAsIHdpdGgKIyB0aGUgSURzIHRoZSBqb3VybmFsIGtlcHQpLiBBIGZhaWx1cmUgb2YgaXQgaXMgbm90IGhpZGRlbiBieSBhIHJlZnVzYWwgdGhhdCBmb2xsb3dzOiB0aGUgcmVmdXNhbCBpcyB0aGUgYW5zd2VyLCBSb2xsIGJhY2sgZmluaXNoZXMgdGhlIHJlc3QuCmZ1bmN0aW9uIFJlbW92ZS1Jc29QYXJ0aWFsKCRFKSB7CiAgICAkaWRzID0gJG51bGwKICAgICRyYXcgPSBHZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kRS5vcElkKSAnaWRzJwogICAgaWYgKCRudWxsIC1uZSAkcmF3IC1hbmQgW3N0cmluZ10kcmF3IC1uZSAnJykgeyAkaWRzID0gQChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW3N0cmluZ10kcmF3KSkgfQogICAgdHJ5IHsgVW5kby1kZWxldGVfaXNvX3BhcnQgJEUgJG51bGwgJGlkcyB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyBUaGUgc2l6ZSBjYXAgb2YgdGhlIGRvd25sb2FkIHN0ZXAsIHJlYWQgYnkgdGhlIHJ1bm5lciB3aGlsZSB0aGUgam9iIGdvZXMgKG9wdC1pbjogb25seSBhIHN0ZXAgd2l0aCBhIEdldC1DYXAtPGtpbmQ+LTxzdGVwPiBmdW5jdGlvbiBoYXMgb25lKS4gQWJvdmUgaXQgdGhlCiMgam9iIGlzIGNhbmNlbGxlZCBhbmQgdGhlIHBhcnRpYWwgZmlsZSByZW1vdmVkIGF0IG9uY2UsIG5vdCBhdCB0aGUgZW5kOyBhIGpvYiB0aGF0IHNlbmRzIGJ5dGVzIGFuZCBuZXZlciBzYXlzIGhvdyBtYW55IHRoZXJlIHdpbGwgYmUgaXMgc3RvcHBlZCB0aGUgc2FtZSB3YXkuCmZ1bmN0aW9uIEdldC1DYXAtaXNvX2ZldGNoLWRvd25sb2FkKCRFLCAkU3RlcCwgJFgpIHsKICAgICRsaW0gPSBHZXQtSXNvTGltaXRzCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgbWF4ID0gW2xvbmddJGxpbS5tYXhCeXRlcwogICAgICAgIGNvZGUgPSAnaXNvX3Rvb19sYXJnZScKICAgICAgICB0ZXh0ID0gJ1RoZSBkb3dubG9hZCBpcyBsYXJnZXIgdGhhbiB0aGUgc2l6ZSBhbGxvd2VkLCBzbyBpdCB3YXMgc3RvcHBlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgICAgIHVua25vd25Db2RlID0gJ2lzb19zaXplX3Vua25vd24nCiAgICAgICAgdW5rbm93blRleHQgPSAnVGhlIHNlcnZlciBkaWQgbm90IHNheSBob3cgbGFyZ2UgdGhlIGZpbGUgaXMsIHNvIHRoZSBkb3dubG9hZCB3YXMgc3RvcHBlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQp9CiMgVGVsbHMgYSBCSVRTIGpvYiAoYnkgaXRzIElEKSB0byByZWZ1c2UgZXZlcnkgcmVkaXJlY3Q6IElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zOjpTZXRTZWN1cml0eUZsYWdzIHdpdGggQkdfSFRUUF9SRURJUkVDVF9QT0xJQ1lfRElTQUxMT1cgKDB4MjAwIG9mCiMgdGhlIHJlZGlyZWN0IG1hc2sgMHg3MDApLCB0aGVuIHJlYWRzIHRoZSBmbGFncyBiYWNrLiAkdHJ1ZSBvbmx5IHdoZW4gdGhlIHJlYWQtYmFjayBzYXlzIGl0IGlzIHNldC4gQklUUyBoYXMgbm8gY21kbGV0IGZvciB0aGlzOyB0aGUgaW50ZXJmYWNlIGlzIG5vdAojIElEaXNwYXRjaCwgc28gaXQgaXMgZGVjbGFyZWQgYmVsb3cgKHRoZSBvcmRlciBvZiB0aGUgbWV0aG9kcyBpcyB0aGUgb3JkZXIgb2YgdGhlIGludGVyZmFjZSdzIHRhYmxlLCBhbmQgdGhlIG9uZXMgYmVmb3JlIFNldFNlY3VyaXR5RmxhZ3MgYXJlIHBsYWNlaG9sZGVycykuCiMgQSBmYWlsdXJlIG9mIGFueSBjYWxsIGlzIGFuIGV4Y2VwdGlvbiwgd2hpY2ggdGhlIGRvd25sb2FkIHN0ZXAgdHJlYXRzIGFzICJub3Qgc2V0Ii4gTk9UIHByb3ZlbiBvbiBhIHJlYWwgaG9zdCB5ZXQgKHRoZSBzdGFuZC1pbnMgcmVwbGFjZSB0aGlzIGZ1bmN0aW9uKS4KZnVuY3Rpb24gU2V0LUlzb0JpdHNOb1JlZGlyZWN0KFtzdHJpbmddJEpvYklkKSB7CiAgICBpZiAoLW5vdCAoJ0Vhc3lSbW0uQml0c0h0dHAnIC1hcyBbdHlwZV0pKSB7CiAgICAgICAgQWRkLVR5cGUgLVR5cGVEZWZpbml0aW9uIEAnCnVzaW5nIFN5c3RlbTsKdXNpbmcgU3lzdGVtLlJ1bnRpbWUuSW50ZXJvcFNlcnZpY2VzOwpuYW1lc3BhY2UgRWFzeVJtbSB7CiAgICBbQ29tSW1wb3J0LCBHdWlkKCI1Q0UzNEMwRC0wREM5LTRDMUYtODk3Qy1EQUExQjc4Q0VFN0MiKSwgSW50ZXJmYWNlVHlwZShDb21JbnRlcmZhY2VUeXBlLkludGVyZmFjZUlzSVVua25vd24pXQogICAgaW50ZXJmYWNlIElCYWNrZ3JvdW5kQ29weU1hbmFnZXIgewogICAgICAgIHZvaWQgQ3JlYXRlSm9iKFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5MUFdTdHIpXSBzdHJpbmcgZGlzcGxheU5hbWUsIGludCB0eXBlLCBvdXQgR3VpZCBqb2JJZCwgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLklVbmtub3duKV0gb3V0IG9iamVjdCBqb2IpOwogICAgICAgIHZvaWQgR2V0Sm9iKHJlZiBHdWlkIGpvYklkLCBbTWFyc2hhbEFzKFVubWFuYWdlZFR5cGUuSVVua25vd24pXSBvdXQgb2JqZWN0IGpvYik7CiAgICAgICAgdm9pZCBFbnVtSm9icyhpbnQgZmxhZ3MsIFtNYXJzaGFsQXMoVW5tYW5hZ2VkVHlwZS5JVW5rbm93bildIG91dCBvYmplY3Qgam9icyk7CiAgICAgICAgdm9pZCBHZXRFcnJvckRlc2NyaXB0aW9uKGludCBocmVzdWx0LCBpbnQgbGFuZ3VhZ2VJZCwgW01hcnNoYWxBcyhVbm1hbmFnZWRUeXBlLkxQV1N0cildIG91dCBzdHJpbmcgdGV4dCk7CiAgICB9CiAgICBbQ29tSW1wb3J0LCBHdWlkKCJGMUJEMTA3OS05RjAxLTRCREMtODAzNi1GMDlCNzAwOTUwNjYiKSwgSW50ZXJmYWNlVHlwZShDb21JbnRlcmZhY2VUeXBlLkludGVyZmFjZUlzSVVua25vd24pXQogICAgaW50ZXJmYWNlIElCYWNrZ3JvdW5kQ29weUpvYkh0dHBPcHRpb25zIHsKICAgICAgICB2b2lkIFNldENsaWVudENlcnRpZmljYXRlQnlJRCgpOwogICAgICAgIHZvaWQgU2V0Q2xpZW50Q2VydGlmaWNhdGVCeU5hbWUoKTsKICAgICAgICB2b2lkIFJlbW92ZUNsaWVudENlcnRpZmljYXRlKCk7CiAgICAgICAgdm9pZCBHZXRDbGllbnRDZXJ0aWZpY2F0ZSgpOwogICAgICAgIHZvaWQgU2V0Q3VzdG9tSGVhZGVycygpOwogICAgICAgIHZvaWQgR2V0Q3VzdG9tSGVhZGVycygpOwogICAgICAgIHZvaWQgU2V0U2VjdXJpdHlGbGFncyh1aW50IGZsYWdzKTsKICAgICAgICB2b2lkIEdldFNlY3VyaXR5RmxhZ3Mob3V0IHVpbnQgZmxhZ3MpOwogICAgfQogICAgcHVibGljIHN0YXRpYyBjbGFzcyBCaXRzSHR0cCB7CiAgICAgICAgcHVibGljIHN0YXRpYyB1aW50IERpc2FsbG93UmVkaXJlY3RzKHN0cmluZyBqb2JJZCkgewogICAgICAgICAgICBUeXBlIHQgPSBUeXBlLkdldFR5cGVGcm9tQ0xTSUQobmV3IEd1aWQoIjQ5OTFEMzRCLTgwQTEtNDI5MS04M0I2LTMzMjgzNjZCOTA5NyIpKTsKICAgICAgICAgICAgSUJhY2tncm91bmRDb3B5TWFuYWdlciBtZ3IgPSAoSUJhY2tncm91bmRDb3B5TWFuYWdlcilBY3RpdmF0b3IuQ3JlYXRlSW5zdGFuY2UodCk7CiAgICAgICAgICAgIEd1aWQgaWQgPSBuZXcgR3VpZChqb2JJZCk7CiAgICAgICAgICAgIG9iamVjdCBqb2I7CiAgICAgICAgICAgIG1nci5HZXRKb2IocmVmIGlkLCBvdXQgam9iKTsKICAgICAgICAgICAgSUJhY2tncm91bmRDb3B5Sm9iSHR0cE9wdGlvbnMgaHR0cCA9IChJQmFja2dyb3VuZENvcHlKb2JIdHRwT3B0aW9ucylqb2I7CiAgICAgICAgICAgIHVpbnQgZmxhZ3M7CiAgICAgICAgICAgIGh0dHAuR2V0U2VjdXJpdHlGbGFncyhvdXQgZmxhZ3MpOwogICAgICAgICAgICBmbGFncyA9IChmbGFncyAmIH4weDA3MDB1KSB8IDB4MDIwMHU7CiAgICAgICAgICAgIGh0dHAuU2V0U2VjdXJpdHlGbGFncyhmbGFncyk7CiAgICAgICAgICAgIHVpbnQgbm93OwogICAgICAgICAgICBodHRwLkdldFNlY3VyaXR5RmxhZ3Mob3V0IG5vdyk7CiAgICAgICAgICAgIHJldHVybiBub3c7CiAgICAgICAgfQogICAgfQp9CidACiAgICB9CiAgICAkZmxhZ3MgPSBbdWludDMyXVtFYXN5Um1tLkJpdHNIdHRwXTo6RGlzYWxsb3dSZWRpcmVjdHMoJEpvYklkKQogICAgcmV0dXJuICgoJGZsYWdzIC1iYW5kIDB4MDcwMCkgLWVxIDB4MDIwMCkKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtZG93bmxvYWQoJEUsICRTdGVwLCAkWCkgewogICAgJGZpbmFsID0gR2V0LUlzb0ZpbmFsICRFCiAgICAkd2h5ID0gR2V0LUlzb1RhcmdldFJlYXNvbiAoR2V0LVR4UGFyYW0gJEUgJ2ZpbmFsVXJsJykKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3VybF9yZWZ1c2VkJyAkd2h5IH0KICAgICR3aHkgPSBHZXQtSXNvTmFtZVJlYXNvbiAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWUoJGZpbmFsKSkKICAgIGlmICgkd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAkd2h5IH0KICAgICRmb2xkZXIgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmaW5hbCkKICAgIGlmICgoR2V0LVBhdGhSZWFzb24gJGZvbGRlcikgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnVGhhdCBmb2xkZXIgY2Fubm90IGJlIHVzZWQuJyB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIGZvbGRlciBmb3IgdGhlIGltYWdlIGlzIG5vdCB0aGVyZSBhbnkgbW9yZS4nIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZmlsZSBvZiB0aGF0IG5hbWUgaXMgdGhlcmUgYWxyZWFkeSwgc28gbm90aGluZyB3YXMgZG93bmxvYWRlZC4nIH0KICAgICRzdGFnZSA9IEdldC1Jc29TdGFnZSAkZmluYWwgKFtzdHJpbmddJEUub3BJZCkKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQpIHsgU3RvcC1XaXRoICdzdGFnaW5nX3BhdGgnICdBIHBhcnRpYWwgZmlsZSBvZiB0aGlzIGRvd25sb2FkIGlzIHN0aWxsIHRoZXJlLiBSb2xsIGJhY2sgcmVtb3ZlcyBpdC4nIH0KICAgICMgQSBqb2Igb2YgYW4gZWFybGllciB0cnkgdGhhdCBlbmRlZCBpbiBhbiBlcnJvciBpcyByZW1vdmVkLCBieSB0aGUgSUQgd3JpdHRlbiBkb3duIGZvciBpdCwgYmVmb3JlIGFub3RoZXIgaXMgbWFkZS4gT25lIHRoYXQgc3RpbGwgZ29lcyBpcyBuZXZlcgogICAgIyByZXBsYWNlZDogYSByZXN1bWUgd2F0Y2hlcyBpdCAoUmVzZXQtU3RlcEZvclJlc3VtZSksIGFuZCByZWFjaGluZyB0aGlzIHBvaW50IHdpdGggaXQgdGhlcmUgaXMgYSByZWZ1c2FsLgogICAgZm9yZWFjaCAoJG8gaW4gQCgkRS5vdXRwdXRzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRvLmtpbmQgLW5lICdiaXRzSm9iJyAtb3IgW3N0cmluZ10kby5zdGF0ZSAtZXEgJ2dvbmUnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkb2xkID0gR2V0LUJpdHNKb2JCeUlkIChbc3RyaW5nXSRvLnZhbHVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJG9sZCkgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJzsgY29udGludWUgfQogICAgICAgIGlmIChbc3RyaW5nXSRvbGQuSm9iU3RhdGUgLWVxICdFcnJvcicgLW9yIFtzdHJpbmddJG9sZC5Kb2JTdGF0ZSAtZXEgJ0NhbmNlbGxlZCcpIHsKICAgICAgICAgICAgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkb2xkIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgICAgIFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnCiAgICAgICAgICAgIGNvbnRpbnVlCiAgICAgICAgfQogICAgICAgIFN0b3AtSXNvSm9iVW5rbm93biAnQSBkb3dubG9hZCBqb2Igb2YgdGhpcyBvcGVyYXRpb24gaXMgc3RpbGwgdGhlcmUgYW5kIGlzIG5vdCBmaW5pc2hlZC4gSXQgaXMgd2F0Y2hlZCwgbm90IHJlcGxhY2VkLicKICAgIH0KICAgICMgV3JpdHRlbiBkb3duLCBhbmQgc2F2ZWQsIGJlZm9yZSBhbnl0aGluZyBpcyBtYWRlLgogICAgQWRkLUlzb091dHB1dE9uY2UgJEUgJ3N0YWdpbmdGb2xkZXInICRzdGFnZSAwCiAgICBBZGQtSXNvT3V0cHV0T25jZSAkRSAnc3RhZ2VkRmlsZScgJHBhcnQgMAogICAgJG51bGwgPSBTYXZlLU9wRW50cnkgJEUgJGZhbHNlCiAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRzdGFnZSkKICAgICMgQW4gZXJyb3Igb2YgdGhlIGNtZGxldCBpcyBuZXZlciBjb3BpZWQ6IGl0cyB0ZXh0IG1heSBob2xkIHRoZSBhZGRyZXNzICh3aGljaCBpcyBzaG93biBub3doZXJlKSwgc28gb25seSB0aGUga2luZCBvZiB0aGUgZXJyb3IgaXMgc2FpZC4KICAgICRqb2IgPSAkbnVsbAogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsKICAgICAgICAkam9iID0gU3RhcnQtQml0c1RyYW5zZmVyIC1Tb3VyY2UgKEdldC1UeFBhcmFtICRFICdmaW5hbFVybCcpIC1EZXN0aW5hdGlvbiAkcGFydCAtQXN5bmNocm9ub3VzIC1UcmFuc2ZlclR5cGUgRG93bmxvYWQgLVByaW9yaXR5IEZvcmVncm91bmQgLVJldHJ5SW50ZXJ2YWwgNjAgLVJldHJ5VGltZW91dCAzNjAwIC1Qcm94eVVzYWdlIFN5c3RlbURlZmF1bHQgLURpc3BsYXlOYW1lICgnRWFzeVJNTSBpbWFnZSAnICsgKFtzdHJpbmddJEUub3BJZCkuU3Vic3RyaW5nKDAsIDgpKSAtRXJyb3JBY3Rpb24gU3RvcAogICAgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgkbnVsbCAtZXEgJGpvYikgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHN0YXJ0ZWQgKCcgKyAka2luZCArICcpLicpIH0KICAgICRpZCA9IChbZ3VpZF0kam9iLkpvYklkKS5Ub1N0cmluZygpCiAgICAkbnVsbCA9IEFkZC1PcE91dHB1dCAkRSAnYml0c0pvYicgJGlkIDAgJHRydWUgJG51bGwKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgIyBCSVRTIG1ha2VzIGl0cyBvd24gcmVxdWVzdCBhbmQgZm9sbG93cyBpdHMgb3duIHJlZGlyZWN0cywgb3V0c2lkZSB0aGUgY2hlY2tzIG9mIHRoaXMgc2NyaXB0LiBUaGUgYWRkcmVzcyBpdCB3YXMgZ2l2ZW4gd2FzIHJlYWQgYW5kIHBhc3NlZCB0aG9zZSBjaGVja3M7CiAgICAjIG5vdyB0aGUgam9iIGlzIHRvbGQgdG8gcmVmdXNlIGV2ZXJ5IHJlZGlyZWN0LCBzbyBpdCBjYW5ub3QgYmUgc2VudCBhbnl3aGVyZSBlbHNlLiBUaGUgam9iIGlzIGhlbGQgKHN1c3BlbmRlZCkgd2hpbGUgdGhhdCBpcyBzZXQgYW5kIHJlYWQgYmFjaywgYW5kIGdvZXMKICAgICMgb24gb25seSB3aGVuIGl0IGlzLiBBIGpvYiB0aGF0IGNhbm5vdCBiZSBzZXQgaXMgcmVtb3ZlZCBhbmQgbm90aGluZyBpcyBkb3dubG9hZGVkOiB0aGUgZG93bmxvYWQgbmV2ZXIgcnVucyB3aXRoIHJlZGlyZWN0cyBhbGxvd2VkLgogICAgJHNldCA9ICRmYWxzZQogICAgJHdoeSA9ICd0aGUgZmxhZyB3YXMgbm90IHNldCcKICAgIHRyeSB7CiAgICAgICAgJGhlbGQgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkaGVsZCkgeyB0aHJvdyAnVGhlIGRvd25sb2FkIGpvYiB3YXMgbm90IGZvdW5kLicgfQogICAgICAgICRudWxsID0gU3VzcGVuZC1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGhlbGQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICAkc2V0ID0gKFNldC1Jc29CaXRzTm9SZWRpcmVjdCAkaWQpIC1lcSAkdHJ1ZQogICAgICAgIGlmICgkc2V0KSB7CiAgICAgICAgICAgICRhZ2FpbiA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkYWdhaW4pIHsgdGhyb3cgJ1RoZSBkb3dubG9hZCBqb2Igd2FzIG5vdCBmb3VuZC4nIH0KICAgICAgICAgICAgJG51bGwgPSBSZXN1bWUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRhZ2FpbiAtQXN5bmNocm9ub3VzIC1FcnJvckFjdGlvbiBTdG9wCiAgICAgICAgfQogICAgfSBjYXRjaCB7ICRzZXQgPSAkZmFsc2U7ICR3aHkgPSAkXy5FeGNlcHRpb24uR2V0VHlwZSgpLk5hbWUgfQogICAgaWYgKC1ub3QgJHNldCkgewogICAgICAgICRnb25lID0gJGZhbHNlCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGJhZCA9IEdldC1CaXRzSm9iQnlJZCAkaWQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkYmFkKSB7IFJlbW92ZS1CaXRzVHJhbnNmZXIgLUJpdHNKb2IgJGJhZCAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsgaWYgKFtzdHJpbmddJG8ua2luZCAtZXEgJ2JpdHNKb2InIC1hbmQgW3N0cmluZ10kby52YWx1ZSAtZXEgJGlkKSB7IFNldC1Qcm9wICRvICdzdGF0ZScgJ2dvbmUnIH0gfQogICAgICAgICAgICAkZ29uZSA9ICR0cnVlCiAgICAgICAgfSBjYXRjaCB7ICRnb25lID0gJGZhbHNlIH0KICAgICAgICBpZiAoJGdvbmUpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGNvdWxkIG5vdCBiZSB0b2xkIHRvIHJlZnVzZSByZWRpcmVjdHMsIHNvIGl0IHdhcyByZW1vdmVkIGFuZCBub3RoaW5nIHdhcyBkb3dubG9hZGVkICgnICsgJHdoeSArICcpLicpIH0KICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBkb3dubG9hZCBqb2IgY291bGQgbm90IGJlIHRvbGQgdG8gcmVmdXNlIHJlZGlyZWN0cyBhbmQgY291bGQgbm90IGJlIHJlbW92ZWQgKCcgKyAkd2h5ICsgJykuIEl0IGlzIGhlbGQ7IFJvbGwgYmFjayByZW1vdmVzIGl0LicpCiAgICB9CiAgICAjIFRoZSBydW5uZXIgd3JpdGVzIHRoaXMgSUQgaW50byB0aGUgc3RlcCwgZmx1c2hlZCwgYmVmb3JlIGl0IGNhbGxzIHRoZSBzdGVwIHJ1bm5pbmcuCiAgICByZXR1cm4gQHsgam9iSWQgPSAkaWQ7IGpvYktpbmQgPSAnYml0cycgfQp9CmZ1bmN0aW9uIEludm9rZS1TdGVwLWlzb19mZXRjaC1jb21wbGV0ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkbGltID0gR2V0LUlzb0xpbWl0cwogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICAkaWQgPSBbc3RyaW5nXShHZXQtUHJvcCAoQCgkRS5zdGVwcylbMF0pICdqb2JJZCcpCiAgICBpZiAoJGlkIC1lcSAnJykgeyBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBJRCBvZiB0aGUgZG93bmxvYWQgam9iIHdhcyBub3Qgd3JpdHRlbiBkb3duLCBzbyB0aGUgam9iIGNhbm5vdCBiZSBmb3VuZC4gTm90aGluZyBpcyBhc3N1bWVkOiBSb2xsIGJhY2ssIG9yIHN0YXJ0IHRoZSBkb3dubG9hZCBhZ2Fpbi4nIH0KICAgICRqb2IgPSBHZXQtQml0c0pvYkJ5SWQgJGlkCiAgICBpZiAoJG51bGwgLWVxICRqb2IpIHsKICAgICAgICAjIFRoZSBqb2IgbWF5IGhhdmUgYmVlbiBmaW5pc2hlZCBieSBhbiBlYXJsaWVyIHRyeSBvZiB0aGlzIHN0ZXAgYmVmb3JlIHRoZSByZWNvcmQgb2YgaXQgd2FzIHNhdmVkOiB0aGUgZmlsZSBpcyB0aGVuIHRoZXJlLCBhbmQgdGhlIG5leHQgc3RlcCBzdGlsbCBjaGVja3MgaXQuCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpIHsgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9IH0KICAgICAgICBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBkb3dubG9hZCBqb2IgY2Fubm90IGJlIGZvdW5kLCBhbmQgdGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUuIE5vdGhpbmcgaXMgYXNzdW1lZDogUm9sbCBiYWNrLCBvciBzdGFydCB0aGUgZG93bmxvYWQgYWdhaW4uJwogICAgfQogICAgaWYgKFtzdHJpbmddJGpvYi5Kb2JTdGF0ZSAtbmUgJ1RyYW5zZmVycmVkJykgeyBTdG9wLUlzb0pvYlVua25vd24gJ1RoZSBkb3dubG9hZCBqb2IgaGFzIG5vdCBmaW5pc2hlZC4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICMgQklUUyBzYXlzIGEgc2l6ZSBpdCBkb2VzIG5vdCBrbm93IGFzIFVJbnQ2NC5NYXhWYWx1ZSwgd2hpY2ggZG9lcyBub3QgZml0IGEgW2xvbmddOiBpdCBpcyAtMSBoZXJlIChuZXZlciBhbiBleGNlcHRpb24pLCBhbmQgYSBzaXplIHRoYXQgd2FzIG5ldmVyIHNhaWQgaXMKICAgICMgbm90IGEgc2l6ZSB0aGF0IGNhbiBiZSBjaGVja2VkIGFnYWluc3QgdGhlIGNhcCwgc28gdGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSBhcmUgcmVtb3ZlZC4KICAgICR0b3RhbCA9IENvbnZlcnRUby1Jc29CeXRlcyAkam9iLkJ5dGVzVG90YWwKICAgICRnb3QgPSBDb252ZXJ0VG8tSXNvQnl0ZXMgJGpvYi5CeXRlc1RyYW5zZmVycmVkCiAgICBpZiAoJHRvdGFsIC1sdCAwIC1vciAkZ290IC1sdCAwKSB7CiAgICAgICAgUmVtb3ZlLUlzb1BhcnRpYWwgJEUKICAgICAgICBTdG9wLVdpdGggJ2lzb19zaXplX3Vua25vd24nICdUaGUgc2l6ZSBvZiB0aGUgZG93bmxvYWQgd2FzIG5ldmVyIHNhaWQsIHNvIGl0IGNhbm5vdCBiZSBjaGVja2VkIGFnYWluc3QgdGhlIHNpemUgYWxsb3dlZC4gVGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZSB3ZXJlIHJlbW92ZWQuJwogICAgfQogICAgaWYgKCR0b3RhbCAtZ3QgJGxpbS5tYXhCeXRlcyAtb3IgJGdvdCAtZ3QgJGxpbS5tYXhCeXRlcykgewogICAgICAgIFJlbW92ZS1Jc29QYXJ0aWFsICRFCiAgICAgICAgU3RvcC1XaXRoICdpc29fdG9vX2xhcmdlJyAnVGhlIGRvd25sb2FkIGlzIGxhcmdlciB0aGFuIHRoZSBzaXplIGFsbG93ZWQsIHNvIGl0IHdhcyBub3QgZmluaXNoZWQuIFRoZSBqb2IgYW5kIHRoZSBwYXJ0aWFsIGZpbGUgd2VyZSByZW1vdmVkLicKICAgIH0KICAgICMgVGhlIHRleHQgb2YgYW4gZXJyb3Igb2YgdGhpcyBjbWRsZXQgaXMgbm90IGNvcGllZCBlaXRoZXIgKHRoZSBqb2Iga25vd3MgdGhlIGFkZHJlc3MpLgogICAgJGtpbmQgPSAnJwogICAgdHJ5IHsgQ29tcGxldGUtQml0c1RyYW5zZmVyIC1CaXRzSm9iICRqb2IgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRraW5kID0gJF8uRXhjZXB0aW9uLkdldFR5cGUoKS5OYW1lIH0KICAgIGlmICgka2luZCAtbmUgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgZG93bmxvYWQgam9iIGNvdWxkIG5vdCBiZSBmaW5pc2hlZCAoJyArICRraW5kICsgJykuJykgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdUaGUgZG93bmxvYWQgam9iIGZpbmlzaGVkLCBidXQgdGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUuJyB9CiAgICByZXR1cm4gQHsgZG9uZSA9ICR0cnVlIH0KfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtaGFzaCgkRSwgJFN0ZXAsICRYKSB7CiAgICByZXR1cm4gQHsgd29yayA9IEB7IG5hbWUgPSAnaGFzaCcgfSB9Cn0KIyBSdW5zIGluIGEgd29yayB0YXNrOiB0aGUgU0hBLTI1NiBvZiB0aGUgd2hvbGUgcGFydGlhbCBmaWxlLCBjb21wYXJlZCB3aXRoIHRoZSBvbmUgdGhlIHJlcXVlc3QgY2FycmllZC4gQSBmaWxlIHRoYXQgaXMgbm90IHRoZSBvbmUgYXNrZWQgZm9yIGlzIG9mIG5vIHVzZQojIHRvIGFueW9uZSBhbmQgaXMgZGVsZXRlZCBhdCBvbmNlLCB0aHJvdWdoIHRoZSBtb2R1bGUncyBvbmUgZGVsZXRpbmcgaGVscGVyOyB0aGUgc3RlcCB0aGVuIGVuZHMgdGhlIG9wZXJhdGlvbiAob25GYWlsIGVuZCkuCmZ1bmN0aW9uIFdvcmstaXNvX2ZldGNoLWhhc2goJEUsICRTdGVwLCAkWCkgewogICAgJGxpbSA9IEdldC1Jc29MaW1pdHMKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJHBhcnQgLVBhdGhUeXBlIExlYWYpKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIHBhcnRpYWwgZmlsZSBpcyBub3QgdGhlcmUgdG8gYmUgY2hlY2tlZC4nIH0KICAgICRpdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRwYXJ0IC1Gb3JjZQogICAgaWYgKFtsb25nXSRpdGVtLkxlbmd0aCAtbGUgMCkgeyBTdG9wLUlzb0hhc2hNaXNtYXRjaCAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBlbXB0eS4nIH0KICAgIGlmIChbbG9uZ10kaXRlbS5MZW5ndGggLWd0ICRsaW0ubWF4Qnl0ZXMpIHsgU3RvcC1XaXRoICdpc29fdG9vX2xhcmdlJyAnVGhlIGRvd25sb2FkZWQgZmlsZSBpcyBsYXJnZXIgdGhhbiB0aGUgc2l6ZSBhbGxvd2VkLicgfQogICAgJHdhbnQgPSAoR2V0LVR4UGFyYW0gJEUgJ3NoYTI1NicpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGdvdCA9IChHZXQtRmlsZUhhc2ggLUxpdGVyYWxQYXRoICRwYXJ0IC1BbGdvcml0aG0gU0hBMjU2IC1FcnJvckFjdGlvbiBTdG9wKS5IYXNoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRnb3QgLW5lICR3YW50KSB7CiAgICAgICAgJGdvbmUgPSBSZW1vdmUtRmlsZVNhZmVseSAkcGFydCAkbnVsbAogICAgICAgICRudWxsID0gUmVtb3ZlLUZvbGRlcklmRW1wdHkgKEdldC1Jc29TdGFnZSAoR2V0LUlzb0ZpbmFsICRFKSAoW3N0cmluZ10kRS5vcElkKSkKICAgICAgICBpZiAoJGdvbmUub2spIHsgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZGVkIGZpbGUgaXMgbm90IHRoZSBvbmUgdGhhdCB3YXMgYXNrZWQgZm9yOiBpdHMgU0hBLTI1NiBpcyBkaWZmZXJlbnQuIFRoZSBmaWxlIHdhcyBkZWxldGVkLicgfQogICAgICAgIFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgZG93bmxvYWRlZCBmaWxlIGlzIG5vdCB0aGUgb25lIHRoYXQgd2FzIGFza2VkIGZvcjogaXRzIFNIQS0yNTYgaXMgZGlmZmVyZW50LiBUaGUgZmlsZSBpcyBrZXB0IGluIGl0cyBwYXJ0aWFsIGZvbGRlcjsgaXQgaXMgbmV2ZXIgdXNlZC4nCiAgICB9CiAgICByZXR1cm4gQHsgc2hhMjU2ID0gJGdvdDsgc2l6ZUJ5dGVzID0gW2xvbmddJGl0ZW0uTGVuZ3RoOyBsYXN0V3JpdGVUaWNrcyA9IFtsb25nXSRpdGVtLkxhc3RXcml0ZVRpbWVVdGMuVGlja3MgfQp9CmZ1bmN0aW9uIFRlc3QtU3RlcC1pc29fZmV0Y2gtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgIGlmICgoR2V0LVR4T3V0cHV0VmFsdWUgJEUgJ2ZpbGUnKSAtZXEgJGZpbmFsIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZpbmFsIC1QYXRoVHlwZSBMZWFmKSAtYW5kIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggKEdldC1Jc29QYXJ0T2YgJEUpKSkgeyByZXR1cm4gJ2RvbmUnIH0KICAgIHJldHVybiAnbm90ZG9uZScKfQpmdW5jdGlvbiBJbnZva2UtU3RlcC1pc29fZmV0Y2gtcHJvbW90ZSgkRSwgJFN0ZXAsICRYKSB7CiAgICAkZmluYWwgPSBHZXQtSXNvRmluYWwgJEUKICAgICRwYXJ0ID0gR2V0LUlzb1BhcnRPZiAkRQogICAgJHdhbnQgPSAoR2V0LVR4UGFyYW0gJEUgJ3NoYTI1NicpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgIyBOZXZlciByZWFkeSBmcm9tIHRoZSBqb2IncyBzdGF0ZTogb25seSBhIGhhc2ggdGhhdCB3YXMgY29tcHV0ZWQsIGFuZCB0aGF0IG1hdGNoZWQsIGFuZCBhIGZpbGUgdGhhdCBpcyB0aGUgb25lIGl0IHdhcyBjb21wdXRlZCBvbi4KICAgICRjaGVja2VkID0gR2V0LVByb3AgKEAoJEUuc3RlcHMpWzJdKSAnd29ya1Jlc3VsdCcKICAgIGlmICgkbnVsbCAtZXEgJGNoZWNrZWQgLW9yIFtzdHJpbmddKEdldC1Qcm9wICRjaGVja2VkICdzaGEyNTYnKSAtbmUgJHdhbnQpIHsgU3RvcC1Jc29IYXNoTWlzbWF0Y2ggJ1RoZSBkb3dubG9hZCB3YXMgbm90IGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicgfQogICAgJGl0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJHBhcnQgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRpdGVtKSB7IFN0b3AtSXNvSm9iVW5rbm93biAnVGhlIGNoZWNrZWQgcGFydGlhbCBmaWxlIGlzIG5vdCB0aGVyZS4nIH0KICAgIGlmIChbbG9uZ10kaXRlbS5MZW5ndGggLW5lIFtsb25nXShHZXQtUHJvcCAkY2hlY2tlZCAnc2l6ZUJ5dGVzJykgLW9yIFtsb25nXSRpdGVtLkxhc3RXcml0ZVRpbWVVdGMuVGlja3MgLW5lIFtsb25nXShHZXQtUHJvcCAkY2hlY2tlZCAnbGFzdFdyaXRlVGlja3MnKSkgewogICAgICAgIFN0b3AtSXNvSGFzaE1pc21hdGNoICdUaGUgcGFydGlhbCBmaWxlIGNoYW5nZWQgYWZ0ZXIgaXQgd2FzIGNoZWNrZWQsIHNvIGl0IGlzIG5vdCB1c2VkLicKICAgIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmaW5hbCkgeyBTdG9wLVdpdGggJ2V4aXN0cycgJ0EgZmlsZSBvZiB0aGF0IG5hbWUgYXBwZWFyZWQsIHNvIG5vdGhpbmcgd2FzIG1vdmVkLiBUaGUgY2hlY2tlZCBkb3dubG9hZCBzdGF5cyBpbiBpdHMgcGFydGlhbCBmb2xkZXIuJyB9CiAgICAjIEpvdXJuYWxlZCBiZWZvcmUgaXQgaXMgbWFkZSAoaXQgaXMgdGhlIGZpbmFsIG5hbWUpLCBhbmQgdGhlIHJlY29yZCBvZiB0aGUgY2hlY2sgaXMga2VwdCBmb3IgdGhlIGxpc3QuIEEgcmVjb3JkIHRoYXQgY2Fubm90IGJlIHdyaXR0ZW4gY29zdHMgb25seSB0aGUgc2hvd24gaGFzaC4KICAgICRudWxsID0gQWRkLU9wT3V0cHV0ICRFICdmaWxlJyAkZmluYWwgMyAkZmFsc2UgKFtsb25nXSRpdGVtLkxlbmd0aCkKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRFICRmYWxzZQogICAgdHJ5IHsKICAgICAgICBXcml0ZS1Jc29SZWNvcmQgJGZpbmFsIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgcGF0aCA9ICRmaW5hbDsgc2hhMjU2ID0gJHdhbnQ7IHNpemVCeXRlcyA9IFtsb25nXSRpdGVtLkxlbmd0aDsgbGFzdFdyaXRlVXRjID0gJGl0ZW0uTGFzdFdyaXRlVGltZVV0Yy5Ub1N0cmluZygnbycpOyBmZXRjaGVkQXQgPSAoR2V0LU5vd1RleHQpOyBob3N0ID0gKFtVcmldKEdldC1UeFBhcmFtICRFICdmaW5hbFVybCcpKS5JZG5Ib3N0IH0pCiAgICB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBbU3lzdGVtLklPLkZpbGVdOjpNb3ZlKCRwYXJ0LCAkZmluYWwpCiAgICBmb3JlYWNoICgkbyBpbiBAKCRFLm91dHB1dHMpKSB7IGlmIChbc3RyaW5nXSRvLmtpbmQgLWVxICdzdGFnZWRGaWxlJykgeyBTZXQtUHJvcCAkbyAnc3RhdGUnICdwcm9tb3RlZCcgfSB9CiAgICAkbnVsbCA9IFJlbW92ZS1Gb2xkZXJJZkVtcHR5IChHZXQtSXNvU3RhZ2UgJGZpbmFsIChbc3RyaW5nXSRFLm9wSWQpKQogICAgcmV0dXJuIEB7IGRvbmUgPSAkdHJ1ZSB9Cn0KIyBSb2xsIGJhY2s6IHRoZSBCSVRTIGpvYiwgYnkgdGhlIElEIHdyaXR0ZW4gZG93biBmb3IgaXQsIGFuZCB0aGUgcGFydGlhbCBmaWxlIGFuZCBpdHMgZm9sZGVyLiBOb3RoaW5nIGVsc2UgaXMgdG91Y2hlZDsgYSBmaW5pc2hlZCBpbWFnZSBpcyBuZXZlciBoZXJlLgpmdW5jdGlvbiBVbmRvLWRlbGV0ZV9pc29fcGFydCgkRSwgJFN0ZXAsICRJZHMpIHsKICAgIGZvcmVhY2ggKCRvIGluIEAoJEUub3V0cHV0cykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kby5raW5kIC1uZSAnYml0c0pvYicgLW9yIFtzdHJpbmddJG8uc3RhdGUgLWVxICdnb25lJykgeyBjb250aW51ZSB9CiAgICAgICAgJGpvYiA9IEdldC1CaXRzSm9iQnlJZCAoW3N0cmluZ10kby52YWx1ZSkKICAgICAgICBpZiAoJG51bGwgLW5lICRqb2IpIHsgUmVtb3ZlLUJpdHNUcmFuc2ZlciAtQml0c0pvYiAkam9iIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICBTZXQtUHJvcCAkbyAnc3RhdGUnICdnb25lJwogICAgfQogICAgJHBhcnQgPSBHZXQtSXNvUGFydE9mICRFCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkcGFydCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRyID0gUmVtb3ZlLUZpbGVTYWZlbHkgJHBhcnQgJElkcwogICAgICAgIGlmICgtbm90ICRyLm9rIC1hbmQgW3N0cmluZ10kci5yZWFzb24gLW5lICdtaXNzaW5nJykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBwYXJ0aWFsIGZpbGUgd2FzIGtlcHQ6ICcgKyBbc3RyaW5nXSRyLnJlYXNvbiArICcuJykgfQogICAgfQogICAgJG51bGwgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAoR2V0LUlzb1N0YWdlIChHZXQtSXNvRmluYWwgJEUpIChbc3RyaW5nXSRFLm9wSWQpKQp9CmZ1bmN0aW9uIEdldC1TYWZlLWlzb19mZXRjaCgkRSwgJFN0ZXAgPSAkbnVsbCwgJFggPSAkbnVsbCkgewogICAgJG5hbWUgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkU3RlcCkgeyAkbmFtZSA9IFtzdHJpbmddJFN0ZXAubmFtZSB9CiAgICBpZiAoJG5hbWUgLWVxICdwcm9tb3RlJykgewogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2gucHJvbW90ZSc7IHRleHQgPSAnVGhlIGltYWdlIGlzIGNvbXBsZXRlIGFuZCBpdHMgU0hBLTI1NiBtYXRjaGVkLiBJdCBpcyBpbiBpdHMgcGFydGlhbCBmb2xkZXIgYW5kIGlzIHJlbmFtZWQgdG8gaXRzIG5hbWUgbmV4dC4gUmVzdW1lIGZpbmlzaGVzIHRoYXQ7IFJvbGwgYmFjayBkZWxldGVzIGl0LicgfQogICAgfQogICAgaWYgKCRuYW1lIC1lcSAnaGFzaCcpIHsKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnaXNvX2ZldGNoLmhhc2gnOyB0ZXh0ID0gJ1RoZSBpbWFnZSBpcyBkb3dubG9hZGVkIGFuZCBpcyBiZWluZyBjaGVja2VkLiBJdCBkb2VzIG5vdCBoYXZlIGl0cyBuYW1lIHlldCBhbmQgbm90aGluZyBjYW4gdXNlIGl0LiBSZXN1bWUgY2hlY2tzIGl0IGFnYWluOyBSb2xsIGJhY2sgZGVsZXRlcyBpdC4nIH0KICAgIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdpc29fZmV0Y2guZG93bmxvYWQnOyB0ZXh0ID0gJ1RoZSBpbWFnZSBpcyBiZWluZyBkb3dubG9hZGVkIGludG8gYSBwYXJ0aWFsIGZpbGUgaW4gYSBmb2xkZXIgb2YgaXRzIG93biwgYW5kIGhhcyBubyBuYW1lIHlldC4gUmVzdW1lIHdhdGNoZXMgdGhlIHNhbWUgZG93bmxvYWQgam9iIGJ5IGl0cyBJRCwgb3IgZG93bmxvYWRzIGFnYWluIGlmIGl0IGZhaWxlZDsgUm9sbCBiYWNrIHJlbW92ZXMgdGhlIGpvYiBhbmQgdGhlIHBhcnRpYWwgZmlsZS4nIH0KfQo='))
$HvStepsSha = 'aa7bb8c17f3999ddd95e56fb884509363e94560cc56502b7dc5280dd444a99c0'

# @runner
try {
    Import-HyperV
    if (-not (Test-Param 'path') -or -not (Test-Param 'vmName')) { Stop-With 'invalid_params' 'The request does not name the folder and the virtual machine.' }
    $path = Get-Text $p 'path'
    $mode = Get-Text $p 'mode'
    if ($mode -eq '') { $mode = 'register' }
    if ($mode -eq 'copy') {
        # Import with copy: the export is on a share, and is copied into a folder of this computer first.
        $source = $path.TrimEnd('\')
        $why = Get-SharePathReason $source $false
        if ($why -ne '') { Stop-With 'share_path_refused' $why }
        $dest = Get-Text $p 'destination'
        if ($dest -eq '') { Stop-With 'invalid_params' 'The request does not name the folder to copy into.' }
        if (Test-TxStaging $dest) { Stop-With 'staging_path' 'This folder holds a file that is still being written. Wait for it to finish, or pick another.' }
        Assert-HostPath $dest
        if (-not (Test-Path -LiteralPath $dest -PathType Container)) { Stop-With 'not_found' 'That folder does not exist. Create it first, or pick another.' }
        Open-ShareFolder $source
        $require = ((Get-Prop $p '_requireEncryption') -eq $true)
        Assert-ShareEncryption $source $require
        if (Test-ShareLinkUnder $source) { Stop-With 'share_path_refused' 'The path on the share goes through a link, which is not allowed.' }
        $m = Read-ShareManifest $source
        if (-not $m.vmName.Equals((Get-Text $p 'vmName'), [StringComparison]::Ordinal)) { Stop-TxChanged }
        $bad = Get-ShareMissing $source $m.files
        if ($bad.Count -gt 0) { Stop-With 'import_size_mismatch' (Get-ShareMissingRefusal ([string]$bad[0])) }
        $idMode = Get-Text $p 'idMode'
        if ($idMode -eq '') { $idMode = 'register' }
        if ($idMode -eq 'register' -and @(Hyper-V\Get-VM -Id ([guid]$m.vmId) -ErrorAction SilentlyContinue).Count -gt 0) {
            Stop-With 'exists' 'A virtual machine with this ID is already registered on this computer. Import it with a new ID instead.'
        }
        $final = Join-Path $dest $m.vmName
        Assert-HostPath $final
        if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'That folder already holds something with this virtual machine''s name. Pick another folder.' }
        Assert-SpaceReserve $dest $m.totalBytes (Get-Prop $p '_reserved')
        $switchId = Get-Text $p 'switchId'
        if ($switchId -ne '') { $switch = Get-TargetSwitch $switchId }
        $config = @($m.files | Where-Object { $_.path -match '^Virtual Machines\\[^\\]+\.vmcx$' })[0]
        $steps = @(
            [pscustomobject]@{ name = 'copy'; title = 'Copy the export from the share'; writing = $true; onFail = 'interrupt'; rollback = 'delete_copy' }
            [pscustomobject]@{ name = 'complete'; title = 'Finish the copy'; atomic = $true; onFail = 'interrupt' }
            [pscustomobject]@{ name = 'verify'; title = 'Check the size, checksum and disks of the copy'; onFail = 'interrupt' }
            [pscustomobject]@{ name = 'promote'; title = 'Give the copy its folder'; atomic = $true; onFail = 'interrupt' }
            [pscustomobject]@{ name = 'define'; title = 'Make a planned virtual machine from the configuration'; atomic = $true; onFail = 'interrupt'; rollback = 'destroy_planned' }
            [pscustomobject]@{ name = 'check_disks'; title = 'Use the disks that are in the folder'; onFail = 'interrupt' }
            [pscustomobject]@{ name = 'adapters'; title = 'Connect the network adapters'; atomic = $true; onFail = 'interrupt' }
            [pscustomobject]@{ name = 'realize'; title = 'Register the virtual machine'; atomic = $true; onFail = 'interrupt' }
        )
        $params = [pscustomobject]@{ path = $source; destination = $dest; final = $final; root = $final; vmcx = (Join-Path $final ([string]$config.path)); mode = $idMode; switchId = $switchId; vmName = $m.vmName; vmId = $m.vmId; files = @($m.files); totalBytes = $m.totalBytes; requireEncryption = $require }
        Write-Result $true (Start-HvOperation 'import_copy' 'vm_import' (Get-Text $p 'opId') (Get-Prop $p '_hold') $null @('vm', 'disk', 'switch') $params $steps 'Nothing has been copied yet.' $HvRunText $HvRunSha $HvStepsPrefix $HvStepsText $HvStepsSha) $null $null
    } else {
        if (Test-TxStaging $path) { Stop-With 'staging_path' 'This folder holds a file that is still being written. Wait for it to finish, or pick another.' }
        Assert-HostPath $path
        $found = Resolve-TxImport $path
        Assert-HostPath $found.root
        # Keeping the ID is refused up front when a virtual machine of that ID is registered: Hyper-V would refuse it after the planned VM was made.
        if ($mode -eq 'register') {
            $g = [guid]::Empty
            if ([guid]::TryParse([System.IO.Path]::GetFileNameWithoutExtension($found.vmcx), [ref]$g) -and @(Hyper-V\Get-VM -Id $g -ErrorAction SilentlyContinue).Count -gt 0) {
                Stop-With 'exists' 'A virtual machine with this ID is already registered on this computer. Import it with a new ID instead.'
            }
        }
        $switchId = Get-Text $p 'switchId'
        if ($switchId -ne '') { $switch = Get-TargetSwitch $switchId }
        $steps = @(
            [pscustomobject]@{ name = 'define'; title = 'Make a planned virtual machine from the configuration'; atomic = $true; onFail = 'end'; rollback = 'destroy_planned' }
            [pscustomobject]@{ name = 'check_disks'; title = 'Use the disks that are in the folder'; onFail = 'end' }
            [pscustomobject]@{ name = 'adapters'; title = 'Connect the network adapters'; atomic = $true }
            [pscustomobject]@{ name = 'realize'; title = 'Register the virtual machine'; atomic = $true }
        )
        $params = [pscustomobject]@{ path = $path; vmcx = [string]$found.vmcx; root = [string]$found.root; mode = $mode; switchId = $switchId; vmName = (Get-Text $p 'vmName') }
        Write-Result $true (Start-HvOperation 'import' 'vm_import' (Get-Text $p 'opId') (Get-Prop $p '_hold') $null @('vm', 'disk', 'switch') $params $steps 'Nothing is registered yet.' $HvRunText $HvRunSha $HvStepsPrefix $HvStepsText $HvStepsSha) $null $null
    }
} catch {
    Stop-ForHyperVError $_
}
