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

# Trust between Hyper-V hosts (ADR-0115 sections 2.3 and 2.4). A grant adds another host's computer account to this computer's
# Hyper-V Administrators group for some hours, and a SYSTEM task takes it out again when the time is up. A grant is one record
# under HKLM:\SOFTWARE\EasyRMM\HyperV\Trust\<grantId>; an ended one is kept under TrustEnded for 30 days, so that the server
# sees it end. Every write is under Global\EasyRMM-Trust. Only a member EasyRMM added itself is ever removed.
# Call these with positional arguments only.

function Get-TrustGroupSid { return 'S-1-5-32-578' }

# This computer in its domain. A domain controller has no local groups: a member added there would be added for the whole domain.
function Get-TrustDomain {
    $fn_cs = Get-CimInstance -ClassName Win32_ComputerSystem
    return [pscustomobject][ordered]@{
        member = ($fn_cs.PartOfDomain -eq $true)
        controller = ([int](Get-Prop $fn_cs 'DomainRole') -ge 4)
        domain = $(if ($fn_cs.PartOfDomain -eq $true) { [string]$fn_cs.Domain } else { '' })
        computer = [string]$fn_cs.Name
    }
}

# The computer account of a name in this computer's own domain, asked of Active Directory: $null when there is none. It throws
# when the directory cannot be asked. The name is checked before it goes into the search.
function Find-TrustComputer([string]$fn_Name) {
    if ($fn_Name -notmatch '^[A-Za-z0-9_-]{1,15}$') { return $null }
    $fn_search = New-Object System.DirectoryServices.DirectorySearcher
    try {
        $fn_search.Filter = '(&(objectCategory=computer)(sAMAccountName=' + $fn_Name + '$))'
        $null = $fn_search.PropertiesToLoad.Add('objectsid')
        $fn_hit = $fn_search.FindOne()
        if ($null -eq $fn_hit) { return $null }
        $fn_sid = [System.Security.Principal.SecurityIdentifier]::new([byte[]]$fn_hit.Properties['objectsid'][0], 0)
        return [pscustomobject]@{ sid = $fn_sid.Value }
    } finally { $fn_search.Dispose() }
}

# Whether the account a peer reported is really that computer's account in this domain ("SID verified in AD"). Refuses, else returns.
function Assert-TrustPeer($fn_Peer) {
    $fn_domain = Get-TrustDomain
    if (-not $fn_domain.member) { Stop-With 'trust_not_domain' 'This computer is not a member of an Active Directory domain. Trust between Hyper-V hosts needs one.' }
    if ($fn_domain.controller) { Stop-With 'trust_domain_controller' 'This computer is a domain controller, where the group is shared by the whole domain. EasyRMM does not grant trust on it.' }
    $fn_name = Get-Text $fn_Peer 'name'
    if (-not (Get-Text $fn_Peer 'domain').Equals($fn_domain.domain, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'not_same_domain' 'The two hosts are not in the same Active Directory domain.' }
    if ($fn_name.Equals($fn_domain.computer, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'invalid_params' 'A computer cannot be trusted by itself.' }
    $fn_found = $null
    try { $fn_found = Find-TrustComputer $fn_name } catch { Stop-With 'trust_ad_unreadable' 'Active Directory could not be asked for the other computer''s account. Check that this computer reaches a domain controller.' }
    if ($null -eq $fn_found -or -not ([string]$fn_found.sid).Equals((Get-Text $fn_Peer 'sid'), [StringComparison]::OrdinalIgnoreCase)) {
        Stop-With 'trust_sid_mismatch' 'Active Directory''s account for the other computer is not the one that computer reported. Nothing was changed.'
    }
}

# The members of Hyper-V Administrators, as {sid, name}. Read through ADSI, which also lists a member whose account is gone.
function Get-TrustMembers {
    $fn_sid = New-Object System.Security.Principal.SecurityIdentifier (Get-TrustGroupSid)
    $fn_group = ($fn_sid.Translate([System.Security.Principal.NTAccount]).Value -split '\\')[-1]
    $fn_adsi = [ADSI]('WinNT://./' + $fn_group + ',group')
    foreach ($fn_m in @($fn_adsi.psbase.Invoke('Members'))) {
        $fn_bytes = [byte[]]$fn_m.GetType().InvokeMember('objectSid', 'GetProperty', $null, $fn_m, $null)
        $fn_one = New-Object System.Security.Principal.SecurityIdentifier ($fn_bytes, 0)
        $fn_name = ''
        try { $fn_name = $fn_one.Translate([System.Security.Principal.NTAccount]).Value } catch { $fn_name = '' }
        [pscustomobject][ordered]@{ sid = $fn_one.Value; name = $fn_name }
    }
}
function Test-TrustMember([string]$fn_Sid) {
    return (@(Get-TrustMembers | Where-Object { $_.sid -eq $fn_Sid }).Count -gt 0)
}

function Lock-Trust { return (Lock-HostRun 'Trust') }
function Unlock-Trust($fn_Mx) { Unlock-HostRun $fn_Mx }
function Initialize-TrustRegistry {
    Initialize-OpRegistry
    New-OpSubKey 'Trust'
    New-OpSubKey 'TrustEnded'
}
function Read-Trust([string]$fn_Id) { return (Read-OpJson ('Trust\' + $fn_Id) 'grant') }
function Write-Trust($fn_G) {
    New-OpSubKey ('Trust\' + [string]$fn_G.grantId)
    Set-OpValue ('Trust\' + [string]$fn_G.grantId) 'grant' (ConvertTo-Json -InputObject $fn_G -Compress -Depth 5)
}
function Get-TrustGrants {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Trust')) {
        $fn_g = Read-Trust $fn_id
        if ($null -ne $fn_g) { $fn_g }
    }
}
# Grants that are over, newest first; those older than 30 days are removed when $fn_Prune is set (only a change does that).
function Get-TrustEnded([bool]$fn_Prune) {
    $fn_rows = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'TrustEnded')) {
        $fn_g = Read-OpJson ('TrustEnded\' + $fn_id) 'grant'
        $fn_at = ConvertTo-UtcTime (Get-Prop $fn_g 'endedAt')
        if ($null -eq $fn_at -or ([datetime]::UtcNow - $fn_at).TotalDays -gt 30) {
            if ($fn_Prune) { Remove-OpSubKey ('TrustEnded\' + $fn_id) }
            continue
        }
        $fn_rows += $fn_g
    }
    return @($fn_rows | Sort-Object -Property endedAt -Descending | Select-Object -First 20)
}

function Get-TrustTaskName([string]$fn_Id) { return ('EasyRMM Hyper-V trust ' + $fn_Id.Substring(0, 8)) }
function Get-TrustFileName([string]$fn_Sha) { return ('trust-expiry-' + $fn_Sha.Substring(0, 8) + '.ps1') }

# The expiry task: at the deadline, then every 15 minutes (while a hold defers it), and at every start of the computer. The
# runner is pinned by its SHA-256 in the task's command, as every EasyRMM task's is. Registering again replaces it at once.
function Register-TrustTask([string]$fn_Id, [datetime]$fn_At, [string]$fn_RunText, [string]$fn_RunSha) {
    $fn_state = Get-HostRunFolderState 'Trust'
    if ($fn_state -eq 'missing') { New-HostRunFolder 'Trust'; $fn_state = Get-HostRunFolderState 'Trust' }
    if ($fn_state -ne 'ok') { throw 'the folder of the expiry script has an access list EasyRMM did not set' }
    if ((Get-Sha256Text $fn_RunText) -ne $fn_RunSha) { throw 'the expiry script is not the one the server pinned' }
    $fn_file = Get-TrustFileName $fn_RunSha
    Write-HostRunFile 'Trust' $fn_file $fn_RunText $fn_RunSha
    $fn_cmd = Get-HostRunCommand (Get-HostRunFolder 'Trust') $fn_file $fn_RunSha ('~TrustGrantId=''' + $fn_Id + ''';') 'TrustRunSha'
    $fn_exe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $fn_action = New-ScheduledTaskAction -Execute $fn_exe -Argument (Get-TaskArguments $fn_cmd)
    $fn_principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $fn_settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    $fn_atStart = New-ScheduledTaskTrigger -AtStartup
    $fn_due = New-ScheduledTaskTrigger -Once -At $fn_At.ToLocalTime() -RepetitionInterval (New-TimeSpan -Minutes 15) -RepetitionDuration (New-TimeSpan -Days 3650)
    $null = Register-ScheduledTask -TaskName (Get-TrustTaskName $fn_Id) -Action $fn_action -Principal $fn_principal -Settings $fn_settings -Trigger @($fn_atStart, $fn_due) -Force
}
# Removes the grant's task, and the expiry files and folder when no grant is left.
function Remove-TrustTask([string]$fn_Id) {
    if (@(Get-OpSubKeyNames 'Trust').Count -eq 0) {
        $fn_folder = Get-HostRunFolder 'Trust'
        foreach ($fn_f in @(Get-ChildItem -LiteralPath $fn_folder -File -Filter 'trust-expiry-*.ps1' -ErrorAction SilentlyContinue)) { $null = Remove-HostRunFile 'Trust' $fn_f.FullName }
        $null = Remove-HostRunFile 'Trust' $fn_folder
    }
    try { Unregister-ScheduledTask -TaskName (Get-TrustTaskName $fn_Id) -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
}
# The dry run: the task is started once and must record that it ran, read the grant and read the group. The caller does not
# hold the trust lock, or the task could not take it.
function Test-TrustTaskRuns([string]$fn_Id) {
    try { Start-ScheduledTask -TaskName (Get-TrustTaskName $fn_Id) -ErrorAction Stop } catch { return $false }
    $fn_until = [datetime]::UtcNow.AddSeconds(45)
    while ([datetime]::UtcNow -lt $fn_until) {
        $fn_g = $null
        try { $fn_g = Read-Trust $fn_Id } catch { $fn_g = $null }
        if ($null -ne (Get-Prop $fn_g 'probedAt')) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# Takes the grant's member out (only one EasyRMM added), keeps the grant as ended and removes its task. $fn_How is expired or
# revoked. The caller holds the trust lock. Returns '' or why the member could not be removed (the grant then stays).
function Remove-TrustGrant($fn_G, [string]$fn_How) {
    $fn_removed = $false
    if ((Get-Prop $fn_G 'added') -eq $true) {
        $fn_sid = [string]$fn_G.peerSid
        $fn_why = ''
        if (Test-TrustMember $fn_sid) {
            try { Remove-LocalGroupMember -SID (Get-TrustGroupSid) -Member $fn_sid -ErrorAction Stop; $fn_removed = $true } catch { $fn_why = [string]$_.Exception.Message }
            if (Test-TrustMember $fn_sid) {
                if ($fn_why -eq '') { $fn_why = 'the account is still a member' }
                Set-Prop $fn_G 'lastError' $fn_why
                Write-Trust $fn_G
                return $fn_why
            }
        }
    }
    $fn_id = [string]$fn_G.grantId
    Set-Prop $fn_G 'endedAt' (Get-NowText)
    Set-Prop $fn_G 'how' $fn_How
    Set-Prop $fn_G 'removedMember' $fn_removed
    Set-Prop $fn_G 'lastError' $null
    New-OpSubKey ('TrustEnded\' + $fn_id)
    Set-OpValue ('TrustEnded\' + $fn_id) 'grant' (ConvertTo-Json -InputObject $fn_G -Compress -Depth 5)
    Remove-OpSubKey ('Trust\' + $fn_id)
    Remove-TrustTask $fn_id
    return ''
}

# The expiry task's whole work. A live Hyper-V hold defers it, so that a trust never ends in the middle of a move; the hold is
# read and the member removed under the journal's mutex, so that no operation starts between the two.
function Invoke-TrustExpiry([string]$fn_Id) {
    $fn_mx = Lock-Trust
    try {
        $fn_g = Read-Trust $fn_Id
        if ($null -eq $fn_g) { Remove-TrustTask $fn_Id; return }
        if ($null -eq (Get-Prop $fn_g 'probedAt')) {
            $null = @(Get-TrustMembers)
            Set-Prop $fn_g 'probedAt' (Get-NowText)
            Write-Trust $fn_g
        }
        $fn_end = ConvertTo-UtcTime $fn_g.expiresAt
        if ($null -ne $fn_end -and [datetime]::UtcNow -lt $fn_end) { return }
        $fn_journal = Lock-OpJournal
        try {
            if (Test-HostHold) {
                Set-Prop $fn_g 'deferredAt' (Get-NowText)
                Write-Trust $fn_g
                return
            }
            $null = Remove-TrustGrant $fn_g 'expired'
        } finally { Unlock-OpJournal $fn_journal }
    } finally { Unlock-Trust $fn_mx }
}

# Adds the peer for $fn_Hours hours, or extends the live grant of the same account. The record is written first, the expiry is armed
# and proven by a dry run, and only then is the member added: a member is never added that nothing would take out again.
function Add-TrustGrant([string]$fn_PeerSid, [string]$fn_PeerName, [string]$fn_PeerDeviceId, [string]$fn_GrantId, [int]$fn_Hours, [string]$fn_RunText, [string]$fn_RunSha) {
    $fn_policy = ''
    try { $fn_policy = (Get-ExecutionPolicy -Scope MachinePolicy).ToString() } catch { $fn_policy = '' }
    if ($fn_policy -eq 'AllSigned') { Stop-With 'trust_unavailable' 'A policy on this computer allows signed scripts only, so the trust could not be ended by itself. Nothing was changed.' }
    $fn_mx = Lock-Trust
    try {
        Initialize-TrustRegistry
        $null = Get-TrustEnded $true
        $fn_old = @(Get-TrustGrants | Where-Object { [string]$_.peerSid -eq $fn_PeerSid }) | Select-Object -First 1
        $fn_end = [datetime]::UtcNow.AddHours($fn_Hours)
        $fn_before = $null
        if ($null -ne $fn_old) {
            $fn_before = ConvertTo-Json -InputObject $fn_old -Compress -Depth 5
            $fn_g = $fn_old
            $fn_was = ConvertTo-UtcTime $fn_g.expiresAt
            if ($null -ne $fn_was -and $fn_was -gt $fn_end) { $fn_end = $fn_was }
            Set-Prop $fn_g 'expiresAt' (ConvertTo-TimeText $fn_end)
            Set-Prop $fn_g 'probedAt' $null
            Set-Prop $fn_g 'deferredAt' $null
        } else {
            if ($null -ne (Read-Trust $fn_GrantId)) { Stop-With 'invalid_params' 'This grant was already requested for another computer.' }
            $fn_g = [pscustomobject][ordered]@{
                grantId = $fn_GrantId
                peerDeviceId = $fn_PeerDeviceId
                peerName = $fn_PeerName
                peerSid = $fn_PeerSid
                createdAt = (Get-NowText)
                expiresAt = (ConvertTo-TimeText $fn_end)
                added = (-not (Test-TrustMember $fn_PeerSid))
                probedAt = $null
                deferredAt = $null
                lastError = $null
            }
        }
        Write-Trust $fn_g
    } finally { Unlock-Trust $fn_mx }
    $fn_id = [string]$fn_g.grantId
    $fn_why = ''
    try { Register-TrustTask $fn_id $fn_end $fn_RunText $fn_RunSha } catch { $fn_why = [string]$_.Exception.Message }
    if ($fn_why -eq '' -and -not (Test-TrustTaskRuns $fn_id)) { $fn_why = 'its test run did not answer' }
    if ($fn_why -eq '') {
        try {
            if (-not (Test-TrustMember $fn_PeerSid)) { Add-LocalGroupMember -SID (Get-TrustGroupSid) -Member $fn_PeerSid -ErrorAction Stop }
        } catch { $fn_why = 'the account could not be added: ' + $_.Exception.Message }
    }
    if ($fn_why -ne '') {
        $fn_mx = Lock-Trust
        try {
            # An extension that failed leaves the grant as it was; a new grant leaves nothing.
            if ($null -ne $fn_before) {
                $fn_was = ConvertFrom-Json -InputObject $fn_before
                Write-Trust $fn_was
                try { Register-TrustTask $fn_id (ConvertTo-UtcTime $fn_was.expiresAt) $fn_RunText $fn_RunSha } catch { $null = $_ }
            } else {
                Remove-OpSubKey ('Trust\' + $fn_id)
                Remove-TrustTask $fn_id
            }
        } finally { Unlock-Trust $fn_mx }
        Stop-With 'trust_unavailable' ('The trust could not be set up so that it ends by itself (' + $fn_why + '), so nothing was changed.')
    }
    return [ordered]@{
        done = $true
        grantId = $fn_id
        peerName = $fn_PeerName
        peerSid = $fn_PeerSid
        expiresAt = (ConvertTo-TimeText $fn_end)
        added = ((Get-Prop $fn_g 'added') -eq $true)
        extended = ($null -ne $fn_before)
    }
}

# Ends a grant now. The grant must be the named computer's: the server checked that no move between the two is open.
function Invoke-TrustRevoke([string]$fn_GrantId, [string]$fn_PeerDeviceId) {
    $fn_mx = Lock-Trust
    try {
        $fn_g = Read-Trust $fn_GrantId
        if ($null -eq $fn_g -or [string]$fn_g.peerDeviceId -ne $fn_PeerDeviceId) { Stop-With 'trust_gone' 'That trust is not there any more. It may have ended.' }
        $fn_why = Remove-TrustGrant $fn_g 'revoked'
        if ($fn_why -ne '') { Stop-With 'command_failed' ('The account could not be removed from Hyper-V Administrators: ' + $fn_why) }
        return [ordered]@{ done = $true; grantId = $fn_GrantId; peerName = [string]$fn_g.peerName; peerSid = [string]$fn_g.peerSid; removed = ((Get-Prop $fn_g 'removedMember') -eq $true) }
    } finally { Unlock-Trust $fn_mx }
}

# ---- migration settings (section 2.4) ----
function Get-MigrationRuleNames { return @('FPS-SMB-In-TCP', 'VIRT-MIGL-In-TCP-NoScope') }
function Get-MigrationRule([string]$fn_Name) {
    return (@(Get-NetFirewallRule -Name $fn_Name -ErrorAction SilentlyContinue) | Select-Object -First 1)
}
# Whether a rule is enabled, or $null when the computer does not have it.
function Get-MigrationRuleState([string]$fn_Name) {
    $fn_r = Get-MigrationRule $fn_Name
    if ($null -eq $fn_r) { return $null }
    return ([string]$fn_r.Enabled -eq 'True')
}
function Get-SmbEncryption {
    try { return ([bool](Get-SmbServerConfiguration -ErrorAction Stop).EncryptData) } catch { return $null }
}

# Everything migration_configure may change, as it is now.
function Get-MigrationState {
    $fn_h = Hyper-V\Get-VMHost
    $fn_nets = @()
    try { $fn_nets = @(Hyper-V\Get-VMMigrationNetwork -ErrorAction Stop | ForEach-Object { [string]$_.Subnet }) } catch { $fn_nets = @() }
    $fn_rules = [ordered]@{}
    foreach ($fn_n in @(Get-MigrationRuleNames)) { $fn_rules[$fn_n] = Get-MigrationRuleState $fn_n }
    return [pscustomobject][ordered]@{
        enabled = ($fn_h.VirtualMachineMigrationEnabled -eq $true)
        authentication = [string]$fn_h.VirtualMachineMigrationAuthenticationType
        performance = [string]$fn_h.VirtualMachineMigrationPerformanceOption
        maxMigrations = [int]$fn_h.MaximumVirtualMachineMigrations
        anyNetwork = ($fn_h.UseAnyNetworkForMigration -eq $true)
        networks = @($fn_nets)
        rules = [pscustomobject]$fn_rules
        smbEncryption = (Get-SmbEncryption)
    }
}

# Makes the host's migration settings the given state. Only what differs is changed.
function Set-MigrationState($fn_S) {
    $fn_now = Get-MigrationState
    foreach ($fn_n in @(Get-MigrationRuleNames)) {
        $fn_want = Get-Prop $fn_S.rules $fn_n
        if ($null -eq $fn_want -or $fn_want -eq (Get-Prop $fn_now.rules $fn_n)) { continue }
        if ($fn_want -eq $true) { Enable-NetFirewallRule -Name $fn_n -ErrorAction Stop } else { Disable-NetFirewallRule -Name $fn_n -ErrorAction Stop }
    }
    if ($fn_S.enabled -eq $true -and -not $fn_now.enabled) { Hyper-V\Enable-VMMigration -ErrorAction Stop }
    if ([string]$fn_S.authentication -ne $fn_now.authentication) { Hyper-V\Set-VMHost -VirtualMachineMigrationAuthenticationType ([string]$fn_S.authentication) -ErrorAction Stop }
    if ([string]$fn_S.performance -ne $fn_now.performance) { Hyper-V\Set-VMHost -VirtualMachineMigrationPerformanceOption ([string]$fn_S.performance) -ErrorAction Stop }
    if ([int]$fn_S.maxMigrations -ne $fn_now.maxMigrations) { Hyper-V\Set-VMHost -MaximumVirtualMachineMigrations ([int]$fn_S.maxMigrations) -ErrorAction Stop }
    $fn_have = (@($fn_now.networks) | Sort-Object) -join ','
    $fn_need = (@($fn_S.networks) | Sort-Object) -join ','
    if ($fn_have -ne $fn_need) {
        foreach ($fn_net in @($fn_now.networks)) { if (@($fn_S.networks) -notcontains $fn_net) { Hyper-V\Remove-VMMigrationNetwork -Subnet $fn_net -ErrorAction Stop } }
        foreach ($fn_net in @($fn_S.networks)) { if (@($fn_now.networks) -notcontains $fn_net) { Hyper-V\Add-VMMigrationNetwork -Subnet $fn_net -ErrorAction Stop } }
    }
    if ([bool]$fn_S.anyNetwork -ne $fn_now.anyNetwork) { Hyper-V\Set-VMHost -UseAnyNetworkForMigration ([bool]$fn_S.anyNetwork) -ErrorAction Stop }
    if ($null -ne $fn_S.smbEncryption -and $fn_S.smbEncryption -ne $fn_now.smbEncryption) { Set-SmbServerConfiguration -EncryptData ([bool]$fn_S.smbEncryption) -Force -Confirm:$false -ErrorAction Stop }
    if ($fn_S.enabled -ne $true -and $fn_now.enabled) { Hyper-V\Disable-VMMigration -ErrorAction Stop }
}

function ConvertTo-MigrationAudit($fn_S) {
    return (ConvertTo-AuditText ([ordered]@{
                enabled = [bool]$fn_S.enabled
                authentication = [string]$fn_S.authentication
                performance = [string]$fn_S.performance
                maxMigrations = [int]$fn_S.maxMigrations
                anyNetwork = [bool]$fn_S.anyNetwork
                networks = @($fn_S.networks)
                rules = $fn_S.rules
                smbEncryption = $fn_S.smbEncryption
            }))
}

# Moves the host from what it is to $fn_Target, and puts everything back when a part of it fails.
function Invoke-MigrationChange($fn_Before, $fn_Target) {
    try {
        Set-MigrationState $fn_Target
    } catch {
        $fn_failure = [string]$_.Exception.Message
        try { Set-MigrationState $fn_Before } catch { Stop-With 'command_failed' ('Windows refused a change (' + $fn_failure + '), and the earlier settings could not all be put back. Check the host''s migration settings and firewall.') }
        Stop-With 'command_failed' ('Windows refused a change, and the earlier settings were put back: ' + $fn_failure)
    }
}

$TaskRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojIEEgQklUUyBqb2IgYnkgaXRzIElELCBhY3Jvc3MgZXZlcnkgdXNlciBhbmQgc2Vzc2lvbiAodGhlIHJ1bm5lciBpcyBTWVNURU0sIGFuZCBhIHJlc3VtZSBtYXkgY29tZSBmcm9tIGFub3RoZXIgc2Vzc2lvbikuIEdldC1CaXRzVHJhbnNmZXIgY2Fubm90IHRha2UgLUpvYklkCiMgd2l0aCAtQWxsVXNlcnMgb24gV2luZG93cyBQb3dlclNoZWxsIDUuMSAodGhlIHBhcmFtZXRlciBzZXQgY2Fubm90IGJlIHJlc29sdmVkKSwgc28gdGhlIGxpc3QgaXMgZmlsdGVyZWQ7IG5vdCBmb3VuZCBpcyAkbnVsbCwgbmV2ZXIgYW4gZXJyb3IuCmZ1bmN0aW9uIEdldC1CaXRzSm9iQnlJZCgkZm5fSWQpIHsKICAgICRmbl93YW50ID0gKFtzdHJpbmddJGZuX0lkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9oaXQgPSBAKEdldC1CaXRzVHJhbnNmZXIgLUFsbFVzZXJzIC1FcnJvckFjdGlvbiBTdG9wIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSm9iSWQpLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5faGl0LkNvdW50IC1lcSAwKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX2hpdFswXQp9CmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkZm5fb2ssICRmbl9kYXRhLCAkZm5fY29kZSwgJGZuX21lc3NhZ2UpIHsKICAgICRmbl9yID0gW29yZGVyZWRdQHsgb2sgPSAkZm5fb2s7IHZlcnNpb24gPSAkdmVyc2lvbjsgZGF0YSA9ICRmbl9kYXRhOyBlcnJvciA9ICRudWxsIH0KICAgIGlmICgtbm90ICRmbl9vaykgeyAkZm5fci5lcnJvciA9IFtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fY29kZTsgbWVzc2FnZSA9ICRmbl9tZXNzYWdlIH0gfQogICAgW0NvbnNvbGVdOjpPdXQuV3JpdGVMaW5lKCdFQVNZUk1NLVdJTk1PRC1SRVNVTFQtVjEgJyArIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3IgLUNvbXByZXNzIC1EZXB0aCA4KSkKfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGZuX2NvZGUsICRmbl9tZXNzYWdlKSB7CiAgICBXcml0ZS1SZXN1bHQgJGZhbHNlICRudWxsICRmbl9jb2RlICRmbl9tZXNzYWdlCiAgICBleGl0IDAKfQpmdW5jdGlvbiBUZXN0LVBhcmFtKCRmbl9uYW1lKSB7CiAgICByZXR1cm4gKCRudWxsIC1uZSAkcC5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9uYW1lXSkKfQpmdW5jdGlvbiBHZXQtVGV4dCgkZm5fbywgJGZuX25hbWUpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX28gJGZuX25hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl92Cn0KZnVuY3Rpb24gR2V0LVV0Y1RleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl92KS5Ub1VuaXZlcnNhbFRpbWUoKS5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzc1onKQp9CiMgQW4gZW51bSdzIG5hbWUgYXMgc25ha2VfY2FzZSB0ZXh0ICgiUnVubmluZ0NyaXRpY2FsIiBpcyAicnVubmluZ19jcml0aWNhbCIpLiBTdGF0ZXMsIGhlYWx0aCBhbmQgc3RhdHVzZXMgYXJlIHJlYWQgYXMgZW51bXMgYW5kCiMgbmV2ZXIgYXMgdGhlIHdvcmRzIGEgY21kbGV0IHByaW50cywgd2hpY2ggYSBsYW5ndWFnZSBwYWNrIHRyYW5zbGF0ZXMgKEFEUi0wMDk5IHNlY3Rpb24gNS4xKS4KZnVuY3Rpb24gQ29udmVydFRvLUVudW1UZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtyZWdleF06OlJlcGxhY2UoJGZuX3YuVG9TdHJpbmcoKSwgJyg/PD1bYS16MC05XSkoPz1bQS1aXSknLCAnXycpKS5Ub0xvd2VySW52YXJpYW50KCkKfQpmdW5jdGlvbiBDb252ZXJ0VG8tR3VpZFRleHQoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fdikuVG9Mb3dlckludmFyaWFudCgpCn0KIyBBIE1BQyBhcyBhYTpiYjpjYzpkZDplZTpmZiwgb3IgJycgZm9yIGFuIHVuYXNzaWduZWQgb25lLgpmdW5jdGlvbiBDb252ZXJ0VG8tTWFjVGV4dCgkZm5fdikgewogICAgJGZuX3MgPSAoW3N0cmluZ10kZm5fdikuUmVwbGFjZSgnLScsICcnKS5SZXBsYWNlKCc6JywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKCRmbl9zLkxlbmd0aCAtbmUgMTIgLW9yICRmbl9zIC1lcSAnMDAwMDAwMDAwMDAwJykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICgkZm5fcyAtcmVwbGFjZSAnKC4uKSg/ISQpJywgJyQxOicpCn0KIyBDb21wYWN0IEpTT04gb2YgYSB2YWx1ZSBhcyB0ZXh0LCBhdCBtb3N0IDMsOTAwIGNoYXJhY3RlcnMsIGZvciBhIHJlc3VsdCdzIG9sZCBhbmQgbmV3IHZhbHVlcyAodGhlIGF1ZGl0IGNvcGllcyBvbmx5IHRleHQpLgpmdW5jdGlvbiBDb252ZXJ0VG8tQXVkaXRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fdCA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fdiAtQ29tcHJlc3MgLURlcHRoIDYKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDM5MDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzg5NykgKyAnLi4uJyB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyBBIENJTSBtZXRob2QncyByZXR1cm4gY29kZTogMCBpcyBkb25lLCA0MDk2IHN0YXJ0ZWQgYSBqb2IuIFRoZSBvdGhlcnMgYXJlIEh5cGVyLVYncyBvd24sIG1hcHBlZCBieSBudW1iZXIsIG5ldmVyIGJ5IHRleHQuCmZ1bmN0aW9uIFN0b3AtRm9yQ2ltQ29kZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMzI3NjggeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZXBvcnRlZCB0aGF0IHRoZSBvcGVyYXRpb24gZmFpbGVkLicgfQogICAgICAgIDMyNzY5IHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgICAgICAzMjc3MCB7IFN0b3AtV2l0aCAnbm90X3N1cHBvcnRlZCcgJ1RoaXMgSHlwZXItViB2ZXJzaW9uIGRvZXMgbm90IHN1cHBvcnQgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3MyB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICdIeXBlci1WIHJlZnVzZWQgYSBwYXJhbWV0ZXIgb2YgdGhlIG9wZXJhdGlvbi4nIH0KICAgICAgICAzMjc3NCB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ1RoZSBvYmplY3QgaXMgaW4gdXNlIGJ5IGFub3RoZXIgSHlwZXItViBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzUgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQogICAgICAgIDMyNzc4IHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfbWVtb3J5JyAnVGhlIGhvc3QgZG9lcyBub3QgaGF2ZSBlbm91Z2ggbWVtb3J5IGZvciB0aGlzLicgfQogICAgICAgIDMyNzc5IHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdIeXBlci1WIGNvdWxkIG5vdCBmaW5kIHRoZSBmaWxlLicgfQogICAgfQogICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdIeXBlci1WIHJldHVybmVkIGNvZGUgJyArIFtzdHJpbmddJGZuX0NvZGUgKyAnLicpCn0KIyBBIGNhdWdodCBlcnJvciwgbWFwcGVkIGJ5IHRoZSBleGNlcHRpb24ncyB0eXBlLCBpdHMgZXJyb3IgY2F0ZWdvcnkgKGFuIGVudW0pIGFuZCwgd2hlcmUgaXQgY2FycmllcyBvbmUsIEh5cGVyLVYncyBudW1lcmljCiMgY29kZS4gVGhlIG1lc3NhZ2UgaXMgY29waWVkIGFzIGRpc3BsYXkgdGV4dCBvbmx5IGFuZCBpcyBuZXZlciByZWFkIHRvIGRlY2lkZSBhbnl0aGluZy4KZnVuY3Rpb24gU3RvcC1Gb3JIeXBlclZFcnJvcigkZm5fZXJyKSB7CiAgICAkZm5fZXggPSAkZm5fZXJyLkV4Y2VwdGlvbgogICAgJGZuX3QgPSAkZm5fZXguR2V0VHlwZSgpLk5hbWUKICAgICRmbl9jYXQgPSAnJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyLkNhdGVnb3J5SW5mbykgeyAkZm5fY2F0ID0gJGZuX2Vyci5DYXRlZ29yeUluZm8uQ2F0ZWdvcnkuVG9TdHJpbmcoKSB9CiAgICBpZiAoJGZuX3QgLWVxICdVbmF1dGhvcml6ZWRBY2Nlc3NFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnUGVybWlzc2lvbkRlbmllZCcpIHsgU3RvcC1XaXRoICdhY2Nlc3NfZGVuaWVkJyAnSHlwZXItViByZWZ1c2VkIHRoZSBvcGVyYXRpb246IHRoaXMgY29tcHV0ZXIgaXMgbm90IGFsbG93ZWQgdG8gbWFrZSBpdC4nIH0KICAgIGlmICgkZm5fdCAtZXEgJ0ZpbGVOb3RGb3VuZEV4Y2VwdGlvbicgLW9yICRmbl90IC1lcSAnRGlyZWN0b3J5Tm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fY2F0IC1lcSAnT2JqZWN0Tm90Rm91bmQnKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgaWYgKCRmbl9jYXQgLWVxICdSZXNvdXJjZUV4aXN0cycpIHsgU3RvcC1XaXRoICdleGlzdHMnICdBbiBvYmplY3Qgd2l0aCB0aGF0IG5hbWUgYWxyZWFkeSBleGlzdHMuJyB9CiAgICAkZm5fY29kZSA9IEdldC1Qcm9wICRmbl9leCAnRXJyb3JDb2RlJwogICAgaWYgKCRudWxsIC1uZSAkZm5fY29kZSkgewogICAgICAgICRmbl9uID0gMAogICAgICAgIGlmIChbaW50XTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fY29kZSwgW3JlZl0kZm5fbikgLWFuZCAkZm5fbiAtZ2UgMzI3NjggLWFuZCAkZm5fbiAtbGUgMzI3NzkpIHsgU3RvcC1Gb3JDaW1Db2RlICRmbl9uIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjdGlvbiBmYWlsZWQ6ICcgKyAkZm5fdCArICc6ICcgKyAkZm5fZXguTWVzc2FnZSkKfQoKIyBUaGUgZmlyc3QgbGluZSBvZiBldmVyeSBIeXBlci1WIHNjcmlwdCBleGNlcHQgc3RhdHVzIGFuZCB0b29sc19pbnN0YWxsOiByZWZ1c2VzLCBpbiB0aGlzIG9yZGVyLCBhbiBPUyBvbGRlciB0aGFuIFNlcnZlciAyMDE2LAojIG1pc3NpbmcgUG93ZXJTaGVsbCB0b29scyBhbmQgYSBWaXJ0dWFsIE1hY2hpbmUgTWFuYWdlbWVudCBzZXJ2aWNlIHRoYXQgZG9lcyBub3QgcnVuLgpmdW5jdGlvbiBJbXBvcnQtSHlwZXJWIHsKICAgICRmbl9idWlsZCA9IFtpbnRdKEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbSkuQnVpbGROdW1iZXIKICAgIGlmICgkZm5fYnVpbGQgLWx0IDE0MzkzKSB7IFN0b3AtV2l0aCAnb3NfdW5zdXBwb3J0ZWQnICdIeXBlci1WIG1hbmFnZW1lbnQgbmVlZHMgV2luZG93cyBTZXJ2ZXIgMjAxNiBvciBsYXRlci4nIH0KICAgIGlmICgtbm90IChHZXQtTW9kdWxlIC1MaXN0QXZhaWxhYmxlIC1OYW1lIEh5cGVyLVYpKSB7CiAgICAgICAgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ1RoZSBIeXBlci1WIFBvd2VyU2hlbGwgdG9vbHMgYXJlIG5vdCBpbnN0YWxsZWQgb24gdGhpcyBjb21wdXRlci4nCiAgICB9CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgdm1tcyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fc3ZjIC1vciBbaW50XSRmbl9zdmMuU3RhdHVzIC1uZSA0KSB7IFN0b3AtV2l0aCAnaHlwZXJ2X25vdF9ydW5uaW5nJyAnVGhlIEh5cGVyLVYgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSBpcyBub3QgcnVubmluZy4nIH0KICAgIEltcG9ydC1Nb2R1bGUgLU5hbWUgSHlwZXItViAtRXJyb3JBY3Rpb24gU3RvcAp9CgojIE9iamVjdHMgYXJlIGZvdW5kIGJ5IHRoZWlyIElELCBuZXZlciBieSBhIG5hbWUgYSBjbWRsZXQgY291bGQgcmVhZCBhcyBhIHdpbGRjYXJkOiB0aGUgSUQgaXMgcGFyc2VkIGFzIGEgR1VJRCwgdGhlIGNtZGxldCBnZXRzCiMgLUlkLCBhbmQgZXhhY3RseSBvbmUgb2JqZWN0IG11c3QgY29tZSBiYWNrLiBBIG5hbWUgaXMgb25seSBldmVyIGNvbXBhcmVkIHdpdGggLWNlcS4KZnVuY3Rpb24gQ29udmVydFRvLVRhcmdldEd1aWQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgkZm5fSWQsIFtyZWZdJGZuX2cpKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIG9iamVjdCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9nCn0KZnVuY3Rpb24gR2V0LVRhcmdldFZtKFtzdHJpbmddJGZuX0lkLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTSAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgbWFjaGluZSB3YXMgbm90IGZvdW5kLicgfQogICAgJGZuX3ZtID0gJGZuX2ZvdW5kWzBdCiAgICBpZiAoJGZuX05hbWUgLW5lICcnIC1hbmQgLW5vdCAoW3N0cmluZ10kZm5fdm0uTmFtZSkuRXF1YWxzKCRmbl9OYW1lLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpKSB7CiAgICAgICAgU3RvcC1XaXRoICd2bV9yZW5hbWVkJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBoYXMgYmVlbiByZW5hbWVkLiBSZWFkIHRoZSBsaXN0IGFnYWluLicKICAgIH0KICAgIHJldHVybiAkZm5fdm0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0U3dpdGNoKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVN3aXRjaCAtSWQgJGZuX2cgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpCiAgICBpZiAoJGZuX2ZvdW5kLkNvdW50IC1uZSAxKSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnVGhlIHZpcnR1YWwgc3dpdGNoIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldENoZWNrcG9pbnQoW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9nID0gQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBjaGVja3BvaW50IHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KIyBBbiBhZGFwdGVyIG9yIGFuIGludGVncmF0aW9uIHNlcnZpY2Ugb2Ygb25lIFZNOiBtYXRjaGVkIHdpdGggLWVxIG9uIGl0cyBJRCwgb3Igb24gdGhlIEdVSUQgYXQgdGhlIGVuZCBvZiBpdHMgSUQuCmZ1bmN0aW9uIEdldC1UYXJnZXRBZGFwdGVyKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBuZXR3b3JrIGFkYXB0ZXIgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZm91bmRbMF0KfQpmdW5jdGlvbiBHZXQtVGFyZ2V0SW50ZWdyYXRpb24oJGZuX1ZtLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLVRhcmdldEd1aWQgJGZuX0lkKS5Ub1N0cmluZygpCiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5JZCkuU3BsaXQoJ1wnKVstMV0uVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KCiMgV2hhdCB0aGUgc2VydmVyIGFsc28gY2hlY2tzIG9uIGl0cyBsYXN0IHJlYWQgb2YgdGhlIGhvc3Q6IGEgY2hhbmdlIHRvIGEgY2x1c3RlcmVkIG9yIHNoaWVsZGVkIFZNIGlzIHJlZnVzZWQgaGVyZSB0b28uCiMgVGhlIGNoZWNrcG9pbnQgdGhlIG1hY2hpbmUgaXMgYXQgbm93ICgiTm93IjogdGhlIHBhcmVudCBvZiBpdHMgcmVhbGl6ZWQgc2V0dGluZ3MpLCBhcyBhIEdVSUQgdGV4dCwgb3IgJycgZm9yIG5vbmUuIE5ldmVyIHJlYWQgaXQgZnJvbQojIEdldC1WTSdzIFBhcmVudENoZWNrcG9pbnRJZDogdGhhdCBjYW4gc3RheSBhdCB0aGUgb2xkIHZhbHVlIGZvciBhIGxvbmcgdGltZSBhZnRlciBhIGNoZWNrcG9pbnQgd2FzIGFwcGxpZWQgKHNlZW4gMTUgc2Vjb25kcyBhbmQgbW9yZSwKIyB1bnRpbCBzb21ldGhpbmcgbGlzdHMgdGhlIGNoZWNrcG9pbnRzKSwgd2hlcmUgdGhlIHNldHRpbmdzIG9iamVjdCBzaG93cyB0aGUgbmV3IG9uZSBhdCBvbmNlLgpmdW5jdGlvbiBHZXQtVm1Ob3dDaGVja3BvaW50KCRmbl9WbSkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX2ZvdW5kID0gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5Db25maWd1cmF0aW9uSUQgLWVxICRmbl9pZCB9KQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSAtb3IgJG51bGwgLWVxICRmbl9mb3VuZFswXS5QYXJlbnQpIHsgcmV0dXJuICcnIH0KICAgICRmbl9wYXJlbnRSZWYgPSAkZm5fZm91bmRbMF0uUGFyZW50CiAgICAkZm5fcGFyZW50VGV4dCA9IFtzdHJpbmddJGZuX3BhcmVudFJlZgogICAgaWYgKCRmbl9wYXJlbnRSZWYgLWlzIFtNaWNyb3NvZnQuTWFuYWdlbWVudC5JbmZyYXN0cnVjdHVyZS5DaW1JbnN0YW5jZV0pIHsgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYuSW5zdGFuY2VJRCB9CiAgICAkZm5faWRNYXRjaCA9IFtyZWdleF06Ok1hdGNoKCRmbl9wYXJlbnRUZXh0LCAnTWljcm9zb2Z0OihbMC05QS1GYS1mXXs4fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXs0fS1bMC05QS1GYS1mXXsxMn0pJykKICAgIGlmICgtbm90ICRmbl9pZE1hdGNoLlN1Y2Nlc3MpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9pZE1hdGNoLkdyb3Vwc1sxXS5WYWx1ZSkKfQpmdW5jdGlvbiBUZXN0LVZtU2hpZWxkZWQoJGZuX1ZtKSB7CiAgICB0cnkgeyByZXR1cm4gKChIeXBlci1WXEdldC1WTVNlY3VyaXR5IC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFN0b3ApLlNoaWVsZGVkIC1lcSAkdHJ1ZSkgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbUNoYW5nZWFibGUoJGZuX1ZtKSB7CiAgICBpZiAoJGZuX1ZtLklzQ2x1c3RlcmVkIC1lcSAkdHJ1ZSkgeyBTdG9wLVdpdGggJ2NsdXN0ZXJlZF92bScgJ1RoaXMgdmlydHVhbCBtYWNoaW5lIGlzIGNsdXN0ZXJlZC4gTWFuYWdlIGl0IGluIEZhaWxvdmVyIENsdXN0ZXIgTWFuYWdlci4nIH0KICAgIGlmIChUZXN0LVZtU2hpZWxkZWQgJGZuX1ZtKSB7IFN0b3AtV2l0aCAnc2hpZWxkZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBzaGllbGRlZDsgRWFzeVJNTSBkb2VzIG5vdCBjaGFuZ2UgaXQuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nW11dJGZuX0FsbG93ZWQpIHsKICAgIGlmICgkZm5fQWxsb3dlZCAtbm90Y29udGFpbnMgKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uU3RhdGUpKSB7IFN0b3AtV2l0aCAndm1fc3RhdGUnICdUaGUgdmlydHVhbCBtYWNoaW5lIGlzIG5vdCBpbiBhIHN0YXRlIHRoYXQgYWxsb3dzIHRoaXMuJyB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVZtT2ZmKCRmbl9WbSkgewogICAgaWYgKChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSAtbmUgJ29mZicpIHsgU3RvcC1XaXRoICd2bV9tdXN0X2JlX29mZicgJ1R1cm4gdGhlIHZpcnR1YWwgbWFjaGluZSBvZmYgZmlyc3Q7IEh5cGVyLVYgZG9lcyBub3QgYWxsb3cgdGhpcyBjaGFuZ2Ugd2hpbGUgaXQgcnVucy4nIH0KfQojIFZNTVMgbWF5IGJlIG1lcmdpbmcsIGV4cG9ydGluZyBvciBzbmFwc2hvdHRpbmc6IGl0cyBzZWNvbmRhcnkgb3BlcmF0aW9uYWwgc3RhdHVzIChhbiBlbnVtKSBzYXlzIHNvLCBFYXN5Uk1NJ3Mgb3duIHJ1biB0YWJsZSBkb2VzIG5vdC4KZnVuY3Rpb24gVGVzdC1WbUJ1c3koJGZuX1ZtKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9WbS5TZWNvbmRhcnlPcGVyYXRpb25hbFN0YXR1cykpIHsKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9zIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ05vbmUnIC1hbmQgJGZuX3MuVG9TdHJpbmcoKSAtbmUgJ09rJykgeyByZXR1cm4gJHRydWUgfQogICAgfQogICAgcmV0dXJuICRmYWxzZQp9CmZ1bmN0aW9uIEFzc2VydC1WbU5vdEJ1c3koJGZuX1ZtKSB7CiAgICBpZiAoVGVzdC1WbUJ1c3kgJGZuX1ZtKSB7IFN0b3AtV2l0aCAndm1fYnVzeScgJ0h5cGVyLVYgaXMgc3RpbGwgd29ya2luZyBvbiB0aGlzIHZpcnR1YWwgbWFjaGluZS4gRm9sbG93IGl0IGluIFRhc2tzLicgfQp9CiMgQSBWTSB0aGF0IGNyZWF0aW9uIGxlZnQgaGFsZi1tYWRlIGNhcnJpZXMgdGhlIG1hcmtlciBpbiBpdHMgbm90ZXMgdW50aWwgdGhlIGxhc3Qgc3RlcC4KZnVuY3Rpb24gVGVzdC1WbUluY29tcGxldGUoJGZuX1ZtKSB7CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX1ZtLk5vdGVzKS5TdGFydHNXaXRoKCdFYXN5Uk1NOmNyZWF0aW5nOicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbCkKfQojIFdhaXRzIGF0IG1vc3QgdGhpcyBtYW55IHNlY29uZHMgKDYwIGF0IG1vc3QpIGZvciBhIHN0YXRlOyByZXR1cm5zIHRoZSBWTSBhcyBpdCBpcyB0aGVuLgpmdW5jdGlvbiBXYWl0LVZtU3RhdGUoJGZuX1ZtLCBbc3RyaW5nXSRmbl9XYW50LCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICBpZiAoJGZuX1NlY29uZHMgLWd0IDYwKSB7ICRmbl9TZWNvbmRzID0gNjAgfQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fY3VyID0gJGZuX1ZtCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fY3VyID0gSHlwZXItVlxHZXQtVk0gLUlkICRmbl9WbS5JZCAtRXJyb3JBY3Rpb24gU3RvcAogICAgICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9jdXIuU3RhdGUpIC1lcSAkZm5fV2FudCAtb3IgW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmbl9jdXIgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9Cn0KCiMgQSBDSU0gbWV0aG9kIHRoYXQgc3RhcnRzIGEgVk1NUyBqb2I6IHRoZSByZXR1cm4gdmFsdWUgMCBpcyBkb25lIGFuZCA0MDk2IGlzIGEgam9iIHRoYXQgVGFza3MgZm9sbG93cy4gVGhlIHJlc3VsdCBpcwojIHtkb25lLCBqb2JJZH07IGFueSBvdGhlciB2YWx1ZSBpcyBhIHJlZnVzYWwuCmZ1bmN0aW9uIEdldC1Kb2JSZXN1bHQoJGZuX1Jlc3VsdCkgewogICAgJGZuX3J2ID0gW2ludF0kZm5fUmVzdWx0LlJldHVyblZhbHVlCiAgICBpZiAoJGZuX3J2IC1lcSAwKSB7IHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGpvYklkID0gJycgfSB9CiAgICBpZiAoJGZuX3J2IC1uZSA0MDk2KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fcnYgfQogICAgJGZuX2lkID0gJycKICAgICRmbl9qb2IgPSBHZXQtUHJvcCAkZm5fUmVzdWx0ICdKb2InCiAgICBpZiAoJG51bGwgLW5lICRmbl9qb2IpIHsgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0IChHZXQtUHJvcCAkZm5fam9iICdJbnN0YW5jZUlEJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkZmFsc2U7IGpvYklkID0gJGZuX2lkIH0KfQpmdW5jdGlvbiBTdGFydC1WbW1zSm9iKCRmbl9UYXJnZXQsIFtzdHJpbmddJGZuX01ldGhvZCwgJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3IgPSBJbnZva2UtQ2ltTWV0aG9kIC1JbnB1dE9iamVjdCAkZm5fVGFyZ2V0IC1NZXRob2ROYW1lICRmbl9NZXRob2QgLUFyZ3VtZW50cyAkZm5fQXJndW1lbnRzIC1FcnJvckFjdGlvbiBTdG9wCiAgICByZXR1cm4gKEdldC1Kb2JSZXN1bHQgJGZuX3IpCn0KCiMgUGF0aHM6IGEgZml4ZWQgdm9sdW1lLCBub25lIG9mIHRoZSBzeXN0ZW0gZm9sZGVycywgbm8gOC4zIHNob3J0IG5hbWUgYW5kIG5vIHJlcGFyc2UgcG9pbnQsIHNvIHRoZSBwYXRoIG1lYW5zIHdoYXQgaXQgc2F5cy4KIyBQb3dlclNoZWxsIDUuMSBoYXMgbm8gZmluYWwtcGF0aCBjYWxsIHdpdGhvdXQgQWRkLVR5cGUsIHNvIGEgc2hvcnQgbmFtZSBvciBhIGxpbmsgaXMgcmVmdXNlZCwgbm90IHJlc29sdmVkLiBUaGUgdHdvIGRlZmF1bHQKIyBmb2xkZXJzIG9mIEh5cGVyLVYgdW5kZXIgUHJvZ3JhbURhdGEgYXJlIGFsbG93ZWQuCmZ1bmN0aW9uIEdldC1QYXRoUmVhc29uKFtzdHJpbmddJGZuX1BhdGgsIFtib29sXSRmbl9BbGxvd1N0YWdpbmcgPSAkZmFsc2UpIHsKICAgIGlmICgkZm5fUGF0aC5MZW5ndGggLWx0IDMgLW9yICRmbl9QYXRoIC1ub3RtYXRjaCAnXltBLVphLXpdOlxcJykgeyByZXR1cm4gJ1RoZSBwYXRoIG11c3Qgc3RhcnQgd2l0aCBhIGRyaXZlIGxldHRlciwgYXMgQzpcLicgfQogICAgaWYgKCRmbl9QYXRoLkluZGV4T2ZBbnkoW2NoYXJbXV1AKCdbJywgJ10nLCAnYCcsICcqJywgJz8nLCAnIicsICc8JywgJz4nLCAnfCcpKSAtZ2UgMCAtb3IgJGZuX1BhdGguSW5kZXhPZignOicsIDIpIC1nZSAwKSB7IHJldHVybiAnVGhlIHBhdGggaGFzIGEgY2hhcmFjdGVyIHRoYXQgaXMgbm90IGFsbG93ZWQuJyB9CiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAnVGhlIHBhdGggaXMgbm90IHZhbGlkLicgfQogICAgJGZuX2RpID0gJG51bGwKICAgIHRyeSB7ICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDEpKSB9IGNhdGNoIHsgcmV0dXJuICdUaGUgZHJpdmUgaXMgbm90IHRoZXJlLicgfQogICAgaWYgKCRmbl9kaS5Ecml2ZVR5cGUuVG9TdHJpbmcoKSAtbmUgJ0ZpeGVkJykgeyByZXR1cm4gJ09ubHkgYSBmaXhlZCBkaXNrIG9mIHRoaXMgY29tcHV0ZXIgY2FuIGJlIHVzZWQuJyB9CiAgICAkZm5fc2VnbWVudHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3NlZ21lbnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9zZWdtZW50cykgewogICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnflswLTldJykgeyByZXR1cm4gJ0Egc2hvcnQgKDguMykgbmFtZSBpcyBub3QgYWxsb3dlZCBpbiB0aGUgcGF0aC4nIH0KICAgICAgICAjIEEgZm9sZGVyIHRoYXQgaG9sZHMgYSB3cml0ZSBpbiBwcm9ncmVzcyBpcyBuZXZlciBhIHBsYWNlIHRvIHJlYWQgZnJvbSBvciBidWlsZCBvbiAoQURSLTAwOTkgc2VjdGlvbiAxYi41KS4KICAgICAgICBpZiAoLW5vdCAkZm5fQWxsb3dTdGFnaW5nIC1hbmQgJGZuX3NlZy5TdGFydHNXaXRoKCcuZWFzeXJtbS1wYXJ0aWFsLScsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgaG9sZHMgYSBmaWxlIHRoYXQgaXMgc3RpbGwgYmVpbmcgd3JpdHRlbiwgYW5kIGlzIG5vdCB1c2VkLicgfQogICAgfQogICAgJGZuX2RhdGEgPSBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdDb21tb25BcHBsaWNhdGlvbkRhdGEnKQogICAgJGZuX293biA9IEAoKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcSHlwZXItVicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnRcV2luZG93c1xWaXJ0dWFsIEhhcmQgRGlza3MnKSkKICAgICRmbl9pbk93biA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX28gaW4gJGZuX293bikgeyBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9vLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fbyArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpIHsgJGZuX2luT3duID0gJHRydWUgfSB9CiAgICBpZiAoLW5vdCAkZm5faW5Pd24pIHsKICAgICAgICAkZm5fYmxvY2tlZCA9IEAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnV2luZG93cycpLCBbRW52aXJvbm1lbnRdOjpHZXRGb2xkZXJQYXRoKCdQcm9ncmFtRmlsZXMnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzWDg2JyksIChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdCcpKQogICAgICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgICAgIGlmICgkZm5fYiAtYW5kICgkZm5fZnVsbC5FcXVhbHMoJGZuX2IsICdPcmRpbmFsSWdub3JlQ2FzZScpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iICsgJ1wnLCAnT3JkaW5hbElnbm9yZUNhc2UnKSkpIHsgcmV0dXJuICdUaGlzIGZvbGRlciBiZWxvbmdzIHRvIFdpbmRvd3Mgb3IgdG8gYSBwcm9ncmFtIGFuZCBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICdeKEVhc3lSTU18RWFzeVBhdGNoKScpIHsgcmV0dXJuICdBbiBFYXN5Uk1NIGZvbGRlciBpcyBub3QgdXNlZCBmb3IgdmlydHVhbCBtYWNoaW5lcy4nIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fd2FsayA9ICRmbl9mdWxsLlN1YnN0cmluZygwLCAyKSArICdcJwogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICAkZm5fd2FsayA9IEpvaW4tUGF0aCAkZm5fd2FsayAkZm5fc2VnCiAgICAgICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3dhbGsgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSkgeyBicmVhayB9CiAgICAgICAgaWYgKChbaW50XSRmbl9pdGVtLkF0dHJpYnV0ZXMgLWJhbmQgW2ludF1bU3lzdGVtLklPLkZpbGVBdHRyaWJ1dGVzXTo6UmVwYXJzZVBvaW50KSAtbmUgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGdvZXMgdGhyb3VnaCBhIGxpbmsgKGEgcmVwYXJzZSBwb2ludCksIHdoaWNoIGlzIG5vdCBhbGxvd2VkLicgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gQXNzZXJ0LUhvc3RQYXRoKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93aHkgPSBHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aAogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0KfQoKIyBGcmVlIHNwYWNlIGFmdGVyIGEgd3JpdGUgbXVzdCBzdGF5IGF0IG9yIGFib3ZlIHRoZSBsYXJnZXIgb2YgMTAgcGVyY2VudCBvZiB0aGUgdm9sdW1lIGFuZCAyMCBHaUI6IEh5cGVyLVYgcGF1c2VzIGV2ZXJ5IFZNIG9uIGEKIyBmdWxsIHZvbHVtZS4gJGZuX0J5dGVzIGlzIHdoYXQgdGhlIGNoYW5nZSB3aWxsIHdyaXRlLgojIFRoZSBzaXplIGFuZCBmcmVlIHNwYWNlIG9mIHRoZSB2b2x1bWUgb2YgYSBwYXRoIChhIHNlYW06IHRoZSBoYXJuZXNzIHJlcGxhY2VzIGl0IHdpdGggYSBmaXhlZCB2b2x1bWUgc28gdGhlIHJlc2VydmUgaXMgYWx3YXlzIGNoZWNrZWQpLgpmdW5jdGlvbiBHZXQtVm9sdW1lU3BhY2UoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvICgkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkpCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHRvdGFsID0gW2xvbmddJGZuX2RpLlRvdGFsU2l6ZTsgZnJlZSA9IFtsb25nXSRmbl9kaS5BdmFpbGFibGVGcmVlU3BhY2UgfQp9CiMgV2hhdCB0aGUgb3RoZXIgb3BlbiBvcGVyYXRpb25zIGhhdmUgcmVzZXJ2ZWQgb24gdGhlIHZvbHVtZSBvZiBhIHBhdGg6IHRoZSBzZXJ2ZXIgc2VuZHMgX3Jlc2VydmVkIGFzIHsiPGxvd2VyLWNhc2UgZHJpdmUgbGV0dGVyPiI6IGJ5dGVzfQojIChjb250cmFjdCBzZWN0aW9uIDQpOyB0aGUgYm9keSBwYXNzZXMgaXQgaW4gYXMgJGZuX1Jlc2VydmVkIChHZXQtUHJvcCAkcCAnX3Jlc2VydmVkJyksIGJlY2F1c2UgYSBsaWJyYXJ5IG5ldmVyIHJlYWRzICRwIGl0c2VsZiAodGhlIEFTVCBjaGVjawojIGZvbGxvd3MgYSB2YWx1ZSBtYWRlIGZyb20gJHAgYnkgdmFyaWFibGUgbmFtZSB0aHJvdWdoIHRoZSB3aG9sZSBzY3JpcHQpLiBBICRudWxsLCBhIG1pc3Npbmcga2V5IG9yIGEgdmFsdWUgdGhhdCBpcyBubyBudW1iZXIgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LVJlc2VydmVkQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1Jlc2VydmVkKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX1BhdGgpIC1vciAkbnVsbCAtZXEgJGZuX1Jlc2VydmVkKSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl92ID0gR2V0LVByb3AgJGZuX1Jlc2VydmVkICRmbl9QYXRoLlN1YnN0cmluZygwLCAxKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YpIHsgcmV0dXJuIFtsb25nXTAgfQogICAgJGZuX24gPSBbbG9uZ10wCiAgICBpZiAoLW5vdCBbbG9uZ106OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KSwgW3JlZl0kZm5fbikgLW9yICRmbl9uIC1sdCAwKSB7IHJldHVybiBbbG9uZ10wIH0KICAgIHJldHVybiAkZm5fbgp9CmZ1bmN0aW9uIEdldC1TcGFjZVJlc2VydmUoW3N0cmluZ10kZm5fUGF0aCwgW2xvbmddJGZuX0J5dGVzLCAkZm5fUmVzZXJ2ZWQpIHsKICAgICRmbl92b2wgPSBHZXQtVm9sdW1lU3BhY2UgJGZuX1BhdGgKICAgICRmbl9yZXNlcnZlID0gW2xvbmddW21hdGhdOjpNYXgoW2RvdWJsZV0oJGZuX3ZvbC50b3RhbCAvIDEwKSwgW2RvdWJsZV0oMjBHQikpCiAgICAkZm5fb3RoZXIgPSBHZXQtUmVzZXJ2ZWRCeXRlcyAkZm5fUGF0aCAkZm5fUmVzZXJ2ZWQKICAgICRmbl9hZnRlciA9IFtsb25nXSRmbl92b2wuZnJlZSAtICRmbl9vdGhlciAtICRmbl9CeXRlcwogICAgcmV0dXJuIFtvcmRlcmVkXUB7IG9rID0gKCRmbl9hZnRlciAtZ2UgJGZuX3Jlc2VydmUpOyBmcmVlQnl0ZXMgPSBbbG9uZ10kZm5fdm9sLmZyZWU7IHJlc2VydmVCeXRlcyA9ICRmbl9yZXNlcnZlOyByZXNlcnZlZEJ5dGVzID0gJGZuX290aGVyOyBhZnRlckJ5dGVzID0gJGZuX2FmdGVyIH0KfQpmdW5jdGlvbiBBc3NlcnQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fcyA9IEdldC1TcGFjZVJlc2VydmUgJGZuX1BhdGggJGZuX0J5dGVzICRmbl9SZXNlcnZlZAogICAgaWYgKC1ub3QgJGZuX3Mub2spIHsgU3RvcC1XaXRoICdpbnN1ZmZpY2llbnRfc3BhY2UnICdUaGVyZSBpcyBub3QgZW5vdWdoIGZyZWUgc3BhY2Ugb24gdGhhdCBkaXNrOyBIeXBlci1WIHBhdXNlcyBldmVyeSB2aXJ0dWFsIG1hY2hpbmUgb24gYSBmdWxsIGRpc2suJyB9Cn0KCiMgRXZlcnkgZmlsZSBhbnkgVk0gb3IgY2hlY2twb2ludCB1c2VzLCBmb3VuZCBvbmNlOiBlYWNoIGhhcmQgZGlzayBhbmQgdGhlIHBhcmVudHMgdXAgaXRzIGNoYWluLCBlYWNoIERWRCwgYW5kIHRoZSBwYXJlbnRzCiMgdGhhdCB1bmF0dGFjaGVkIGRpZmZlcmVuY2luZyBkaXNrcyBpbiB0aGUgdXN1YWwgZm9sZGVycyBuYW1lLiBFYWNoIGZpbGUgbGlzdHMgd2hvIHVzZXMgaXQgKHtraW5kLCBpZCwgbmFtZX06IHZtLCBjaGVja3BvaW50LAojIGR2ZCwgcGFyZW50IG9mIGFuIG93bmVyLCBjaGlsZCBkaXNrKS4gQSBkaXNrIG91dHNpZGUgdGhlIGZvbGRlcnMgaXQgc2NhbnMsIHdob3NlIGNoaWxkIGlzIG5vdCBhdHRhY2hlZCBhbnl3aGVyZSwgaXMgbm90CiMgZm91bmQsIGFuZCB0aGUgZGlhbG9ncyBzYXkgc28uCmZ1bmN0aW9uIEFkZC1EaXNrVXNlKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX093bmVySWQsIFtzdHJpbmddJGZuX093bmVyTmFtZSkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fVXNlLkZpbGVzWyRmbl9rZXldID0gQCgpIH0KICAgICRmbl9Vc2UuRmlsZXNbJGZuX2tleV0gKz0gW3BzY3VzdG9tb2JqZWN0XUB7IGtpbmQgPSAkZm5fS2luZDsgaWQgPSAkZm5fT3duZXJJZDsgbmFtZSA9ICRmbl9Pd25lck5hbWUgfQp9CmZ1bmN0aW9uIEdldC1WaGRJbmZvKCRmbl9Vc2UsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fVXNlLlZoZC5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gJGZuX1VzZS5WaGRbJGZuX2tleV0gfQogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBIeXBlci1WXEdldC1WSEQgLVBhdGggJGZuX1BhdGggLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX1VzZS5WaGRbJGZuX2tleV0gPSAkZm5faW5mbwogICAgcmV0dXJuICRmbl9pbmZvCn0KZnVuY3Rpb24gQWRkLURpc2tDaGFpbigkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgICRmbl9jdXIgPSAkZm5fUGF0aAogICAgJGZuX2tpbmQgPSAkZm5fS2luZAogICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCA2NCAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX2N1cik7ICRmbl9pKyspIHsKICAgICAgICBBZGQtRGlza1VzZSAkZm5fVXNlICRmbl9jdXIgJGZuX2tpbmQgJGZuX093bmVySWQgJGZuX093bmVyTmFtZQogICAgICAgICRmbl9raW5kID0gJ3BhcmVudCcKICAgICAgICAkZm5faW5mbyA9IEdldC1WaGRJbmZvICRmbl9Vc2UgJGZuX2N1cgogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2luZm8pIHsgYnJlYWsgfQogICAgICAgICRmbl9jdXIgPSBbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgKICAgIH0KfQpmdW5jdGlvbiBBZGQtRGlza0ZvbGRlcigkZm5fVXNlLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICAkZm5fZmlsZXMgPSBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLUZpbGUgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAkXy5FeHRlbnNpb24gLW1hdGNoICdeXC4odmhkfHZoZHh8YXZoZHxhdmhkeCkkJyB9KQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7CiAgICAgICAgaWYgKCRmbl9Vc2UuU2Nhbm5lZCAtZ2UgMjAwMCkgeyAkZm5fVXNlLlRydW5jYXRlZCA9ICR0cnVlOyByZXR1cm4gfQogICAgICAgICRmbl9Vc2UuU2Nhbm5lZCsrCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9mLkZ1bGxOYW1lCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faW5mbyAtYW5kIC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoKSkgewogICAgICAgICAgICBBZGQtRGlza0NoYWluICRmbl9Vc2UgKFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkgJ2NoaWxkJyAnJyAkZm5fZi5GdWxsTmFtZQogICAgICAgIH0KICAgIH0KfQpmdW5jdGlvbiBHZXQtRGlza1VzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl91c2UgPSBAeyBGaWxlcyA9IEB7fTsgVmhkID0gQHt9OyBUcnVuY2F0ZWQgPSAkZmFsc2U7IFNjYW5uZWQgPSAwIH0KICAgICRmbl9zY2FuID0gQHt9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uSGFyZERyaXZlcykpIHsgQWRkLURpc2tDaGFpbiAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICd2bScgJGZuX2lkIChbc3RyaW5nXSRmbl92bS5OYW1lKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fdm0uRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9zLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnY2hlY2twb2ludCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5EVkREcml2ZXMpKSB7IEFkZC1EaXNrVXNlICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2R2ZCcgJGZuX2lkIChbc3RyaW5nXSRmbl9zLk5hbWUpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl92bS5QYXRoLCBbc3RyaW5nXSRmbl92bS5TbmFwc2hvdEZpbGVMb2NhdGlvbikpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyRmbl9mLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSAkZm5fZiB9IH0KICAgIH0KICAgICRmbl9oID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKFtzdHJpbmddJGZuX2guVmlydHVhbEhhcmREaXNrUGF0aCwgW3N0cmluZ10kZm5faC5WaXJ0dWFsTWFjaGluZVBhdGgpKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9Gb2xkZXJzKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bKFtzdHJpbmddJGZuX2YpLlRvTG93ZXJJbnZhcmlhbnQoKV0gPSBbc3RyaW5nXSRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX3NjYW4uVmFsdWVzKSB7IEFkZC1EaXNrRm9sZGVyICRmbl91c2UgJGZuX2YgfQogICAgcmV0dXJuICRmbl91c2UKfQojIFdobyB1c2VzIGEgZmlsZSwgYXMgYW4gYXJyYXkgKGVtcHR5IHdoZW4gbm8gVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiByZWFjaGVzIGl0KS4KZnVuY3Rpb24gR2V0LURpc2tVc2VycygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fVXNlLkZpbGVzLkNvbnRhaW5zS2V5KCRmbl9rZXkpKSB7IHJldHVybiBAKCkgfQogICAgcmV0dXJuIEAoJGZuX1VzZS5GaWxlc1skZm5fa2V5XSkKfQoKIyBBIHBhZ2Ugb2Ygcm93czogc29ydGVkIGJ5IG5hbWUgKGlnbm9yaW5nIGNhc2UpIGFuZCB0aGVuIElELCBhZnRlciB0aGUgY3Vyc29yICI8aWQ+fDxuYW1lPiIgb2YgdGhlIGxhc3Qgcm93IG9mIHRoZSBwcmV2aW91cwojIHBhZ2UsIGF0IG1vc3QgJGZuX1NpemUgcm93cywgYW5kIGN1dCBzbyB0aGF0IHRoZSBKU09OIHN0YXlzIHVuZGVyICRmbl9NYXhCeXRlcy4gUmV0dXJucyB7aXRlbXMsIG5leHQsIHRvdGFsfS4KZnVuY3Rpb24gR2V0LVJvd1RleHQoJGZuX1JvdywgW3N0cmluZ10kZm5fS2V5KSB7CiAgICBpZiAoJGZuX1JvdyAtaXMgW1N5c3RlbS5Db2xsZWN0aW9ucy5JRGljdGlvbmFyeV0pIHsKICAgICAgICBpZiAoJGZuX1Jvdy5Db250YWlucygkZm5fS2V5KSkgeyByZXR1cm4gW3N0cmluZ10kZm5fUm93WyRmbl9LZXldIH0KICAgICAgICByZXR1cm4gJycKICAgIH0KICAgIHJldHVybiBHZXQtVGV4dCAkZm5fUm93ICRmbl9LZXkKfQpmdW5jdGlvbiBHZXQtUm93S2V5KFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0lkKSB7IHJldHVybiAoJGZuX05hbWUuVG9Mb3dlckludmFyaWFudCgpICsgW3N0cmluZ11bY2hhcl0xICsgJGZuX0lkKSB9CmZ1bmN0aW9uIEdldC1Tb3J0ZWRSb3dzKCRmbl9Sb3dzKSB7CiAgICAkZm5fcm93cyA9IEAoJGZuX1Jvd3MpCiAgICBpZiAoJGZuX3Jvd3MuQ291bnQgLWx0IDIpIHsgcmV0dXJuICRmbl9yb3dzIH0KICAgICRmbl9rZXlzID0gW3N0cmluZ1tdXUAoJGZuX3Jvd3MgfCBGb3JFYWNoLU9iamVjdCB7IEdldC1Sb3dLZXkgKEdldC1Sb3dUZXh0ICRfICduYW1lJykgKEdldC1Sb3dUZXh0ICRfICdpZCcpIH0pCiAgICAkZm5faXRlbXMgPSBbb2JqZWN0W11dJGZuX3Jvd3MKICAgIFtBcnJheV06OlNvcnQoJGZuX2tleXMsICRmbl9pdGVtcywgW1N0cmluZ0NvbXBhcmVyXTo6T3JkaW5hbCkKICAgIHJldHVybiAkZm5faXRlbXMKfQpmdW5jdGlvbiBMaW1pdC1QYWdlKCRmbl9Sb3dzLCBbc3RyaW5nXSRmbl9BZnRlciwgW2ludF0kZm5fU2l6ZSwgW2ludF0kZm5fTWF4Qnl0ZXMpIHsKICAgICRmbl9yb3dzID0gQChHZXQtU29ydGVkUm93cyAkZm5fUm93cykKICAgICRmbl90b3RhbCA9ICRmbl9yb3dzLkNvdW50CiAgICAkZm5fc3RhcnQgPSAwCiAgICBpZiAoJGZuX0FmdGVyLkxlbmd0aCAtZ2UgMzcgLWFuZCAkZm5fQWZ0ZXJbMzZdIC1lcSAnfCcpIHsKICAgICAgICAkZm5fY3Vyc29yID0gR2V0LVJvd0tleSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDM3KSAkZm5fQWZ0ZXIuU3Vic3RyaW5nKDAsIDM2KS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAkZm5fc3RhcnQgPSAkZm5fdG90YWwKICAgICAgICBmb3IgKCRmbl9pID0gMDsgJGZuX2kgLWx0ICRmbl90b3RhbDsgJGZuX2krKykgewogICAgICAgICAgICBpZiAoW3N0cmluZ106OkNvbXBhcmVPcmRpbmFsKChHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkZm5fcm93c1skZm5faV0gJ25hbWUnKSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICdpZCcpKSwgJGZuX2N1cnNvcikgLWd0IDApIHsgJGZuX3N0YXJ0ID0gJGZuX2k7IGJyZWFrIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fdGFrZSA9IFttYXRoXTo6TWluKCRmbl9TaXplLCAkZm5fdG90YWwgLSAkZm5fc3RhcnQpCiAgICBpZiAoJGZuX3Rha2UgLWx0IDApIHsgJGZuX3Rha2UgPSAwIH0KICAgICRmbl9wYWdlID0gQCgpCiAgICBpZiAoJGZuX3Rha2UgLWd0IDApIHsgJGZuX3BhZ2UgPSBAKCRmbl9yb3dzWyRmbl9zdGFydC4uKCRmbl9zdGFydCArICRmbl90YWtlIC0gMSldKSB9CiAgICB3aGlsZSAoJGZuX3BhZ2UuQ291bnQgLWd0IDEgLWFuZCAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9wYWdlIC1Db21wcmVzcyAtRGVwdGggNikuTGVuZ3RoIC1ndCAkZm5fTWF4Qnl0ZXMpIHsKICAgICAgICAkZm5fcGFnZSA9IEAoJGZuX3BhZ2VbMC4uKFtpbnRdW21hdGhdOjpGbG9vcigkZm5fcGFnZS5Db3VudCAqIDMgLyA0KSAtIDEpXSkKICAgIH0KICAgICRmbl9uZXh0ID0gJG51bGwKICAgIGlmICgkZm5fc3RhcnQgKyAkZm5fcGFnZS5Db3VudCAtbHQgJGZuX3RvdGFsKSB7CiAgICAgICAgJGZuX2xhc3QgPSAkZm5fcGFnZVskZm5fcGFnZS5Db3VudCAtIDFdCiAgICAgICAgJGZuX25leHQgPSAoW3N0cmluZ10kZm5fbGFzdC5pZCkgKyAnfCcgKyAoW3N0cmluZ10kZm5fbGFzdC5uYW1lKQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IGl0ZW1zID0gJGZuX3BhZ2U7IG5leHQgPSAkZm5fbmV4dDsgdG90YWwgPSAkZm5fdG90YWwgfQp9CgojIE9uZSByZWFkIG9mIHRoZSB3aG9sZSBob3N0IGZvciB0aGUgbGlzdHM6IG9uZSBHZXQtVk0sIG9uZSBxdWVyeSBmb3IgdGhlIEJJT1Mgc2VyaWFscyBvZiB0aGUgcmVhbGl6ZWQgc2V0dGluZ3MgYW5kIG9uZQojIEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwgZm9yIHRoZSBNQUNzLiBObyBwZXItVk0gY2FsbCBhbmQgbm8gSVAgYWRkcmVzc2VzICh0aG9zZSBhcmUgaW4gdm1fZ2V0KS4KZnVuY3Rpb24gR2V0LVZtSW5kZXggewogICAgJGZuX3ZtcyA9IEAoSHlwZXItVlxHZXQtVk0pCiAgICAkZm5faWRzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YSAtRmlsdGVyICJWaXJ0dWFsU3lzdGVtVHlwZT0nTWljcm9zb2Z0Okh5cGVyLVY6U3lzdGVtOlJlYWxpemVkJyIpKSB7CiAgICAgICAgJGZuX2lkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLlZpcnR1YWxTeXN0ZW1JZGVudGlmaWVyKV0gPSBbcHNjdXN0b21vYmplY3RdQHsgc2VyaWFsID0gW3N0cmluZ10kZm5fcy5CSU9TU2VyaWFsTnVtYmVyOyBndWlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLkJJT1NHVUlEIH0KICAgIH0KICAgICRmbl9tYWNzID0gQHt9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEh5cGVyLVZcR2V0LVZNTmV0d29ya0FkYXB0ZXIgLUFsbCkpIHsKICAgICAgICBpZiAoJGZuX2EuSXNNYW5hZ2VtZW50T3MgLWVxICR0cnVlIC1vciAkbnVsbCAtZXEgJGZuX2EuVk1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2sgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX2EuVk1JZAogICAgICAgICRmbl9tID0gQ29udmVydFRvLU1hY1RleHQgJGZuX2EuTWFjQWRkcmVzcwogICAgICAgIGlmICgkZm5fbSAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90ICRmbl9tYWNzLkNvbnRhaW5zS2V5KCRmbl9rKSkgeyAkZm5fbWFjc1skZm5fa10gPSBAKCkgfQogICAgICAgICRmbl9tYWNzWyRmbl9rXSArPSAkZm5fbQogICAgfQogICAgcmV0dXJuIEB7IFZtcyA9ICRmbl92bXM7IElkcyA9ICRmbl9pZHM7IE1hY3MgPSAkZm5fbWFjcyB9Cn0KZnVuY3Rpb24gQ29udmVydFRvLVZtUm93KCRmbl9WbSwgJGZuX0luZGV4KSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX1ZtLklkCiAgICAkZm5fc2VyaWFsID0gJycKICAgIGlmICgkZm5fSW5kZXguSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsgJGZuX3NlcmlhbCA9ICRmbl9JbmRleC5JZHNbJGZuX2lkXS5zZXJpYWwgfQogICAgJGZuX20gPSBAKCkKICAgIGlmICgkZm5fSW5kZXguTWFjcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9tID0gQCgkZm5fSW5kZXguTWFjc1skZm5faWRdKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBpZCA9ICRmbl9pZAogICAgICAgIG5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lCiAgICAgICAgc3RhdGUgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlCiAgICAgICAgZ2VuZXJhdGlvbiA9IFtpbnRdJGZuX1ZtLkdlbmVyYXRpb24KICAgICAgICB2ZXJzaW9uID0gW3N0cmluZ10kZm5fVm0uVmVyc2lvbgogICAgICAgIGNwdUNvdW50ID0gW2ludF0kZm5fVm0uUHJvY2Vzc29yQ291bnQKICAgICAgICBjcHVVc2FnZSA9IFtpbnRdJGZuX1ZtLkNQVVVzYWdlCiAgICAgICAgbWVtb3J5QXNzaWduZWQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5QXNzaWduZWQKICAgICAgICBtZW1vcnlEZW1hbmQgPSBbbG9uZ10kZm5fVm0uTWVtb3J5RGVtYW5kCiAgICAgICAgbWVtb3J5U3RhcnR1cCA9IFtsb25nXSRmbl9WbS5NZW1vcnlTdGFydHVwCiAgICAgICAgZHluYW1pY01lbW9yeSA9ICgkZm5fVm0uRHluYW1pY01lbW9yeUVuYWJsZWQgLWVxICR0cnVlKQogICAgICAgIHVwdGltZVNlY29uZHMgPSBbbG9uZ10oW3RpbWVzcGFuXSRmbl9WbS5VcHRpbWUpLlRvdGFsU2Vjb25kcwogICAgICAgIGhlYXJ0YmVhdCA9IENvbnZlcnRUby1FbnVtVGV4dCAkZm5fVm0uSGVhcnRiZWF0CiAgICAgICAgcmVwbGljYXRpb25IZWFsdGggPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlJlcGxpY2F0aW9uSGVhbHRoCiAgICAgICAgY2x1c3RlcmVkID0gKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpCiAgICAgICAgaW5jb21wbGV0ZSA9IChUZXN0LVZtSW5jb21wbGV0ZSAkZm5fVm0pCiAgICAgICAgYnVzeSA9IChUZXN0LVZtQnVzeSAkZm5fVm0pCiAgICAgICAgYmlvc1NlcmlhbCA9ICRmbl9zZXJpYWwKICAgICAgICBtYWNzID0gJGZuX20KICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgRmFpbHVyZSBzYWZldHkgKEFEUi0wMDk5IHNlY3Rpb24gMWIsIGRvY3Mvbm90ZXMvaHlwZXJ2LXNhZmV0eS1jb250cmFjdC5tZCk6IHRoZSBqb3VybmFsLCB0aGUgaG9zdCBob2xkLCB0aGUgam9iIHJlYWRlcnMsCiMgdGhlIGZpbGVzIHRoYXQgbXVzdCBub3QgYmUgZGVsZXRlZCwgYW5kIHRoZSBydW5uZXIncyBmaWxlcyBhbmQgdGFzay4gVGhlIGpvdXJuYWwgYW5kIHRoZSBob2xkcyBhcmUgaW4gdGhlIHJlZ2lzdHJ5IHVuZGVyCiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVxIeXBlclYsIGFuZCBldmVyeSB3cml0ZXIgdGFrZXMgdGhlIG1hY2hpbmUtd2lkZSBqb3VybmFsIG11dGV4LiBDYWxsIHRoZXNlIGZ1bmN0aW9ucyB3aXRoIHBvc2l0aW9uYWwKIyBhcmd1bWVudHMgb25seTogZ2VuLnNoIHJlbmFtZXMgdGhlIHZhcmlhYmxlcyBvZiB0aGlzIGZpbGUsIHBhcmFtZXRlciBuYW1lcyBpbmNsdWRlZC4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgojIC0tLS0gdGhlIHJlZ2lzdHJ5IGFuZCB0aGUgbXV0ZXg6IGhvc3RydW4ncyBoZWxwZXJzICh3aW5tb2QvaG9zdHJ1bi9zcmMvbGliLnR4dCkgd2l0aCB0aGlzIG1vZHVsZSdzIHJvb3QsIHVuZGVyIHRvZGF5J3MgbmFtZXMgLS0tLQpmdW5jdGlvbiBHZXQtT3BSZWdpc3RyeUJhc2UgeyByZXR1cm4gKEdldC1Ib3N0UnVuQmFzZSkgfQpmdW5jdGlvbiBJbml0aWFsaXplLU9wUmVnaXN0cnkgeyBJbml0aWFsaXplLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyBAKCdPcHMnLCAnVG9tYnN0b25lcycsICdIb2xkJykgfQpmdW5jdGlvbiBPcGVuLU9wS2V5KFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7IHJldHVybiAoT3Blbi1Ib3N0UnVuS2V5ICdIeXBlclYnICRmbl9TdWIgJGZuX1dyaXRlKSB9CmZ1bmN0aW9uIFRlc3QtT3BTdWJLZXkoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoVGVzdC1Ib3N0UnVuU3ViS2V5ICdIeXBlclYnICRmbl9TdWIpIH0KZnVuY3Rpb24gTmV3LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBOZXctSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gUmVtb3ZlLU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyBSZW1vdmUtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViIH0KZnVuY3Rpb24gR2V0LU9wU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fU3ViKSB7IHJldHVybiAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIEdldC1PcFZhbHVlKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQpmdW5jdGlvbiBTZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQpIHsgU2V0LUhvc3RSdW5WYWx1ZSAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lICRmbl9UZXh0IH0KZnVuY3Rpb24gUmVhZC1PcEpzb24oW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnSHlwZXJWJyAkZm5fU3ViICRmbl9OYW1lKSB9CiMgRXZlcnkgam91cm5hbCwgdG9tYnN0b25lIGFuZCBob2xkIHdyaXRlciBob2xkcyB0aGlzIG11dGV4IHdoaWxlIGl0IHJlYWRzIGFuZCB3cml0ZXMuIFJldHVybnMgdGhlIG11dGV4OyBVbmxvY2stT3BKb3VybmFsIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stT3BKb3VybmFsIHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ0h5cGVyVicpIH0KZnVuY3Rpb24gVW5sb2NrLU9wSm91cm5hbCgkZm5fTXgpIHsgVW5sb2NrLUhvc3RSdW4gJGZuX014IH0KCiMgLS0tLSB0aGUgaG9zdCBob2xkIChjb250cmFjdCBzZWN0aW9uIDMpOiB3cml0dGVuIGJlZm9yZSB0aGUgam91cm5hbCBlbnRyeSwgcmVhZCBieSB0aGUgaG9zdCdzIG93biBjbG9jayAtLS0tCmZ1bmN0aW9uIE5ldy1Ib3N0SG9sZE9iamVjdChbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WbSwgJGZuX0xpbWl0cykgewogICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgc3RhcnRlZEF0ID0gJGZuX25vdwogICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX25vdwogICAgICAgIHN0YWxsZWRMaW1pdFNlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ3N0YWxsZWRMaW1pdFNlY29uZHMnKSAyODgwMCkKICAgICAgICBjZWlsaW5nU2Vjb25kcyA9IChDb252ZXJ0VG8tU2Vjb25kc0xpbWl0IChHZXQtRmllbGQgJGZuX0xpbWl0cyAnY2VpbGluZ1NlY29uZHMnKSA2MDQ4MDApCiAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgdm0gPSAkZm5fVm0KICAgIH0KfQpmdW5jdGlvbiBXcml0ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkLCAkZm5fSG9sZCkgewogICAgTmV3LU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpCiAgICBTZXQtT3BWYWx1ZSAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fSG9sZCAtQ29tcHJlc3MpCn0KZnVuY3Rpb24gUmVtb3ZlLUhvc3RIb2xkKFtzdHJpbmddJGZuX09wSWQpIHsgUmVtb3ZlLU9wU3ViS2V5ICgnSG9sZFwnICsgJGZuX09wSWQpIH0KIyBMaXZlIHdoZW4gYm90aCBhcmUgdHJ1ZSBieSB0aGUgaG9zdCdzIGNsb2NrOiB1bmRlciB0aGUgY2VpbGluZyBzaW5jZSBpdCBzdGFydGVkLCBhbmQgbm90IHN0YWxsZWQuIEEgY2xvY2sgdGhhdCB3ZW50IGJhY2sgaXMgbGl2ZS4KIyBBIHZhbHVlIHRoYXQgY2Fubm90IGJlIHJlYWQgaXMgbGl2ZSB0b286IG5vdCBob2xkaW5nIGlzIHRoZSBvbmUgbWlzdGFrZSB0aGF0IG1hdHRlcnMuCmZ1bmN0aW9uIFRlc3QtSG9sZExpdmUoJGZuX0hvbGQsIFtkYXRldGltZV0kZm5fTm93KSB7CiAgICB0cnkgewogICAgICAgICRmbl9zdGFydGVkID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQuc3RhcnRlZEF0CiAgICAgICAgJGZuX2xhc3QgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fSG9sZC5sYXN0UHJvZ3Jlc3NBdAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQgLW9yICRudWxsIC1lcSAkZm5fbGFzdCkgeyByZXR1cm4gJHRydWUgfQogICAgICAgICRmbl9hZ2UgPSAoJGZuX05vdyAtICRmbl9zdGFydGVkKS5Ub3RhbFNlY29uZHMKICAgICAgICAkZm5faWRsZSA9ICgkZm5fTm93IC0gJGZuX2xhc3QpLlRvdGFsU2Vjb25kcwogICAgICAgIHJldHVybiAoJGZuX2FnZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5jZWlsaW5nU2Vjb25kcyAtYW5kICRmbl9pZGxlIC1sdCBbZG91YmxlXSRmbl9Ib2xkLnN0YWxsZWRMaW1pdFNlY29uZHMpCiAgICB9IGNhdGNoIHsgcmV0dXJuICR0cnVlIH0KfQojIEV2ZXJ5IGhvbGQgb24gdGhpcyBjb21wdXRlcjoge29wSWQsIGhvbGQsIGxpdmUsIGhhc0VudHJ5fS4KZnVuY3Rpb24gR2V0LUhvc3RIb2xkcyB7CiAgICAkZm5fcm93cyA9IEAoKQogICAgJGZuX25vdyA9IFtkYXRldGltZV06OlV0Y05vdwogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ0hvbGQnKSkgewogICAgICAgICRmbl9ob2xkID0gJG51bGwKICAgICAgICAkZm5fbGl2ZSA9ICR0cnVlCiAgICAgICAgdHJ5IHsgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9pZCkgJ2hvbGQnIH0gY2F0Y2ggeyAkZm5faG9sZCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9ob2xkKSB7ICRmbl9saXZlID0gVGVzdC1Ib2xkTGl2ZSAkZm5faG9sZCAkZm5fbm93IH0KICAgICAgICAkZm5fcm93cyArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb3BJZCA9ICRmbl9pZDsgaG9sZCA9ICRmbl9ob2xkOyBsaXZlID0gJGZuX2xpdmU7IGhhc0VudHJ5ID0gKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9pZCkpIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9yb3dzKQp9CmZ1bmN0aW9uIFRlc3QtSG9zdEhvbGQgewogICAgZm9yZWFjaCAoJGZuX2ggaW4gQChHZXQtSG9zdEhvbGRzKSkgeyBpZiAoJGZuX2gubGl2ZSkgeyByZXR1cm4gJHRydWUgfSB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBhIGhvbGQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFNldC1Ib3N0SG9sZEZpZWxkcyhbc3RyaW5nXSRmbl9PcElkLCAkZm5fRmllbGRzKSB7CiAgICAkZm5faG9sZCA9IFJlYWQtT3BKc29uICgnSG9sZFwnICsgJGZuX09wSWQpICdob2xkJwogICAgaWYgKCRudWxsIC1lcSAkZm5faG9sZCkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7IFNldC1Qcm9wICRmbl9ob2xkIChbc3RyaW5nXSRmbl9rKSAkZm5fRmllbGRzWyRmbl9rXSB9CiAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAp9CgojIC0tLS0gdGhlIGpvdXJuYWwgZW50cnkgKGNvbnRyYWN0IHNlY3Rpb24gMSkgLS0tLQpmdW5jdGlvbiBSZWFkLU9wRW50cnkoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKFJlYWQtT3BKc29uICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyB0aGUgZW50cnk6IHJldmlzaW9uIHBsdXMgb25lLCB0aGUgYm9vdCB0aW1lIGFuZCB0aGUgdGltZSBvZiB0aGUgd3JpdGUsIGZsdXNoZWQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFdyaXRlLU9wRW50cnkoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdJGZuX0UucmV2aXNpb24gKyAxKQogICAgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkKICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl90ZXh0ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTIKICAgIGlmICgkZm5fdGV4dC5MZW5ndGggLWd0IDI2MjE0NCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHJlY29yZCBvZiB0aGlzIG9wZXJhdGlvbiBpcyB0b28gbGFyZ2UuJyB9CiAgICBTZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkKSAnZW50cnknICRmbl90ZXh0CiAgICByZXR1cm4gJGZuX0UKfQpmdW5jdGlvbiBOZXctT3BTdGVwT2JqZWN0KFtpbnRdJGZuX0luZGV4LCAkZm5fRGVmKSB7CiAgICAkZm5fb25GYWlsID0gJ2ludGVycnVwdCcKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnb25GYWlsJykgLWVxICdlbmQnKSB7ICRmbl9vbkZhaWwgPSAnZW5kJyB9CiAgICAkZm5fcm9sbGJhY2sgPSAkbnVsbAogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIC1uZSAnJykgeyAkZm5fcm9sbGJhY2sgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgaW5kZXggPSAkZm5fSW5kZXgKICAgICAgICBuYW1lID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ25hbWUnKQogICAgICAgIHRpdGxlID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3RpdGxlJykKICAgICAgICBzdGF0ZSA9ICdwZW5kaW5nJwogICAgICAgIHdyaXRpbmcgPSAoKEdldC1GaWVsZCAkZm5fRGVmICd3cml0aW5nJykgLWVxICR0cnVlKQogICAgICAgIGF0b21pYyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F0b21pYycpIC1lcSAkdHJ1ZSkKICAgICAgICBhd2FpdCA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F3YWl0JykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgIGlmICgoVGVzdC1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpKSAtb3IgKFRlc3QtT3BTdWJLZXkgKCdUb21ic3RvbmVzXCcgKyAkZm5fT3BJZCkpKSB7CiAgICAgICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY3JlYXRlZCA9ICRmYWxzZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICAgICAgfQogICAgICAgICRmbl9ob2xkID0gTmV3LUhvc3RIb2xkT2JqZWN0ICRmbl9LaW5kICRmbl9WbU5hbWUgJGZuX0xpbWl0cwogICAgICAgIFdyaXRlLUhvc3RIb2xkICRmbl9PcElkICRmbl9ob2xkCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICAkZm5faSA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZCBpbiBAKCRmbl9TdGVwcykpIHsgJGZuX2xpc3QgKz0gKE5ldy1PcFN0ZXBPYmplY3QgJGZuX2kgJGZuX2QpOyAkZm5faSsrIH0KICAgICAgICAkZm5fbm93ID0gR2V0LU5vd1RleHQKICAgICAgICAkZm5fZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICAgICAgcnVubmVySm91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIG9wSWQgPSAkZm5fT3BJZAogICAgICAgICAgICBraW5kID0gJGZuX0tpbmQKICAgICAgICAgICAgYWN0aW9uID0gJGZuX0FjdGlvbgogICAgICAgICAgICB2bUlkID0gJChpZiAoJGZuX1ZtSWQgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbUlkIH0pCiAgICAgICAgICAgIHZtTmFtZSA9ICQoaWYgKCRmbl9WbU5hbWUgLWVxICcnKSB7ICRudWxsIH0gZWxzZSB7ICRmbl9WbU5hbWUgfSkKICAgICAgICAgICAgaG9zdE5hbWUgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZQogICAgICAgICAgICBwYXJ0cyA9IEAoJGZuX1BhcnRzKQogICAgICAgICAgICBwYXJhbXMgPSAkZm5fUGFyYW1zCiAgICAgICAgICAgIHN0YXRlID0gJ3N0YXJ0aW5nJwogICAgICAgICAgICBkaXJlY3Rpb24gPSAnZm9yd2FyZCcKICAgICAgICAgICAgc2FmZVN0YXRlID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAoJGZuX0tpbmQgKyAnLnN0YXJ0Jyk7IHRleHQgPSAkZm5fU2FmZVRleHQgfQogICAgICAgICAgICBlcG9jaCA9IDEKICAgICAgICAgICAgcmV2aXNpb24gPSAwCiAgICAgICAgICAgIGJvb3RUaW1lID0gJG51bGwKICAgICAgICAgICAgc3RlcHNTaGEgPSAkZm5fU3RlcHNTaGEKICAgICAgICAgICAgaHZydW5TaGEgPSAkZm5fUnVuU2hhCiAgICAgICAgICAgIGNyZWF0ZWRBdCA9ICRmbl9ub3cKICAgICAgICAgICAgYWNrQXQgPSAkbnVsbAogICAgICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgICAgICB1cGRhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGxhc3RQcm9ncmVzc0F0ID0gJGZuX2hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICAgICAgZW5kZWRBdCA9ICRudWxsCiAgICAgICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgICAgIHN0ZXBzID0gQCgkZm5fbGlzdCkKICAgICAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgICAgICAgICBjbG9zZWRCeSA9ICRudWxsCiAgICAgICAgICAgIGVycm9yID0gJG51bGwKICAgICAgICAgICAgcnVubmVyID0gJG51bGwKICAgICAgICB9CiAgICAgICAgTmV3LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICAkbnVsbCA9IFdyaXRlLU9wRW50cnkgJGZuX2UKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkdHJ1ZTsgZW50cnkgPSAoUmVhZC1PcEVudHJ5ICRmbl9PcElkKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9Cn0KIyBDaGFuZ2VzIGZpZWxkcyBvZiBvbmUgc3RlcCAoYSBoYXNodGFibGUgb2YgbmFtZSBhbmQgdmFsdWUpLiBBIGNoYW5nZSBvZiBwZXJjZW50LCBwcm9ncmVzcyBvciBzdGF0ZSBpcyBwcm9ncmVzczogdGhlIGVudHJ5J3MgbGFzdAojIHByb2dyZXNzIHRpbWUgbW92ZXMsIGFuZCB0aGUgY2FsbGVyIHRoZW4gbW92ZXMgdGhlIGhvbGQncyAoU2F2ZS1PcEVudHJ5IGRvZXMgYm90aCkuCmZ1bmN0aW9uIFNldC1PcFN0ZXAoJGZuX0UsIFtpbnRdJGZuX0luZGV4LCAkZm5fRmllbGRzKSB7CiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9JbmRleF0KICAgICRmbl9wcm9ncmVzcyA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQCgkZm5fRmllbGRzLktleXMpKSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl9rCiAgICAgICAgIyBBIGpvYidzIG93biBwZXJjZW50YWdlIGNhbiBmYWxsIGJldHdlZW4gdHdvIHJlYWRzICgyMCwgNzYsIDQwIHdhcyBzZWVuIG9uIGEgc2F2ZSk7IGEgc3RlcCdzIG5ldmVyIGRvZXMgd2hpbGUgaXQgcnVucy4gQSBjaGFuZ2UKICAgICAgICAjIHRoYXQgYWxzbyBzZXRzIHRoZSBzdGVwJ3Mgc3RhdGUgKGEgc3RhcnQsIGEgcmVzdGFydCBvZiB0aGUgc3RlcCkgbWF5IHNldCBhbnkgdmFsdWUuCiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLWFuZCBAKCRmbl9GaWVsZHMuS2V5cykgLW5vdGNvbnRhaW5zICdzdGF0ZScpIHsKICAgICAgICAgICAgJGZuX29sZCA9IEdldC1Qcm9wICRmbl9zICdwZXJjZW50JwogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQgLWFuZCBbaW50XSRmbl9GaWVsZHNbJGZuX2tdIC1sdCBbaW50XSRmbl9vbGQpIHsgY29udGludWUgfQogICAgICAgIH0KICAgICAgICBpZiAoJGZuX25hbWUgLWVxICdwZXJjZW50JyAtb3IgJGZuX25hbWUgLWVxICdwcm9ncmVzcycgLW9yICRmbl9uYW1lIC1lcSAnc3RhdGUnKSB7CiAgICAgICAgICAgIGlmICgoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0IChHZXQtUHJvcCAkZm5fcyAkZm5fbmFtZSkgLUNvbXByZXNzIC1EZXB0aCA0KSAtbmUgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRmllbGRzWyRmbl9rXSAtQ29tcHJlc3MgLURlcHRoIDQpKSB7ICRmbl9wcm9ncmVzcyA9ICR0cnVlIH0KICAgICAgICB9CiAgICAgICAgU2V0LVByb3AgJGZuX3MgJGZuX25hbWUgJGZuX0ZpZWxkc1skZm5fa10KICAgIH0KICAgIGlmICgkZm5fcHJvZ3Jlc3MpIHsgU2V0LVByb3AgJGZuX0UgJ2xhc3RQcm9ncmVzc0F0JyAoR2V0LU5vd1RleHQpIH0KICAgIHJldHVybiAkZm5fcHJvZ3Jlc3MKfQojIEFuIG91dHB1dCBpcyB3cml0dGVuIGJlZm9yZSB0aGUgc3RlcCB0aGF0IG1ha2VzIGl0IHJ1bnMgKHN0YXRlIHBsYW5uZWQpIGFuZCBzZXQgdG8gZXhpc3RzIG9uY2UgdGhlIGVmZmVjdCBpcyBzZWVuLgpmdW5jdGlvbiBBZGQtT3BPdXRwdXQoJGZuX0UsIFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX1ZhbHVlLCBbaW50XSRmbl9TdGVwLCBbYm9vbF0kZm5fQ2FuZGlkYXRlLCAkZm5fU2l6ZSkgewogICAgJGZuX2luZGV4ID0gQCgkZm5fRS5vdXRwdXRzKS5Db3VudAogICAgJGZuX28gPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW5kZXggPSAkZm5faW5kZXg7IGtpbmQgPSAkZm5fS2luZDsgdmFsdWUgPSAkZm5fVmFsdWU7IHN0ZXAgPSAkZm5fU3RlcDsgc3RhdGUgPSAncGxhbm5lZCc7IGxlZnRvdmVyQ2FuZGlkYXRlID0gJGZuX0NhbmRpZGF0ZTsgc2l6ZSA9ICRmbl9TaXplIH0KICAgIFNldC1Qcm9wICRmbl9FICdvdXRwdXRzJyBAKEAoJGZuX0Uub3V0cHV0cykgKyAkZm5fbykKICAgICRmbl9zID0gQCgkZm5fRS5zdGVwcylbJGZuX1N0ZXBdCiAgICBTZXQtUHJvcCAkZm5fcyAnb3V0cHV0cycgQChAKCRmbl9zLm91dHB1dHMpICsgJGZuX2luZGV4KQogICAgcmV0dXJuICRmbl9pbmRleAp9CiMgV3JpdGVzIHRoZSBlbnRyeSB1bmRlciB0aGUgbXV0ZXggYW5kLCB3aGVuIHByb2dyZXNzIHdhcyBtYWRlLCBtb3ZlcyB0aGUgaG9sZCdzIHByb2dyZXNzIHRpbWUgdG8gdGhlIGVudHJ5J3MuIFJldHVybnMgdGhlIGVudHJ5LgpmdW5jdGlvbiBTYXZlLU9wRW50cnkoJGZuX0UsIFtib29sXSRmbl9Qcm9ncmVzcykgewogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9FCiAgICAgICAgaWYgKCRmbl9Qcm9ncmVzcyAtYW5kIChUZXN0LU9wU3ViS2V5ICgnSG9sZFwnICsgW3N0cmluZ10kZm5fRS5vcElkKSkpIHsgU2V0LUhvc3RIb2xkRmllbGRzIChbc3RyaW5nXSRmbl9FLm9wSWQpIEB7IGxhc3RQcm9ncmVzc0F0ID0gW3N0cmluZ10kZm5fRS5sYXN0UHJvZ3Jlc3NBdCB9IH0KICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fRQp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIG9wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICAgICBraW5kID0gW3N0cmluZ10kZm5fRS5raW5kCiAgICAgICAgYWN0aW9uID0gW3N0cmluZ10kZm5fRS5hY3Rpb24KICAgICAgICB2bUlkID0gJGZuX0Uudm1JZAogICAgICAgIHN0YXRlID0gW3N0cmluZ10kZm5fRS5zdGF0ZQogICAgICAgIGVuZGVkQXQgPSAkZm5fRS5lbmRlZEF0CiAgICAgICAgZXBvY2ggPSBbaW50XSRmbl9FLmVwb2NoCiAgICAgICAgdG9tYnN0b25lZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CgojIC0tLS0gaXMgYSByZXN0YXJ0IG9yIHNodXRkb3duIGNvdW50aW5nIGRvd24gb24gdGhpcyBjb21wdXRlciAoZXZlbnQgMTA3NCBzaW5jZSB0aGUgbGFzdCBib290KSAtLS0tCmZ1bmN0aW9uIFRlc3QtUmVzdGFydFBlbmRpbmcgewogICAgdHJ5IHsKICAgICAgICAkZm5fYm9vdCA9IEdldC1Ib3N0Qm9vdFRpbWUKICAgICAgICAkZm5fZXYgPSBAKEdldC1XaW5FdmVudCAtRmlsdGVySGFzaHRhYmxlIEB7IExvZ05hbWUgPSAnU3lzdGVtJzsgSWQgPSAxMDc0OyBTdGFydFRpbWUgPSAkZm5fYm9vdCB9IC1NYXhFdmVudHMgMSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgICAgICBpZiAoJGZuX2V2LkNvdW50IC1lcSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgICMgV2luZG93cyBrZWVwcyBubyBhYm9ydCBldmVudCB0aGF0IGlzIGtub3duIGJ5IG51bWJlciBoZXJlLCBzbyBhIHJlcXVlc3Qgb2YgdGhlIGxhc3QgMTAgbWludXRlcyBjb3VudHMgYXMgY291bnRpbmcgZG93bi4KICAgICAgICByZXR1cm4gKChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fZXZbMF0uVGltZUNyZWF0ZWQuVG9Vbml2ZXJzYWxUaW1lKCkpLlRvdGFsTWludXRlcyAtbHQgMTApCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KCiMgLS0tLSBqb2JzOiBldmVyeSBWTU1TIGpvYiBjbGFzcyBpcyByZWFkIHRocm91Z2ggQ0lNX0NvbmNyZXRlSm9iIChNc3ZtX0NvbmNyZXRlSm9iLCBNc3ZtX1N0b3JhZ2VKb2IsIE1zdm1fTWlncmF0aW9uSm9iIGFuZCB0aGUgcmVzdCkgLS0tLQpmdW5jdGlvbiBDb252ZXJ0VG8tSm9iU3RhdGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDIgeyByZXR1cm4gJ25ldycgfQogICAgICAgIDMgeyByZXR1cm4gJ3N0YXJ0aW5nJyB9CiAgICAgICAgNCB7IHJldHVybiAncnVubmluZycgfQogICAgICAgIDUgeyByZXR1cm4gJ3N1c3BlbmRlZCcgfQogICAgICAgIDYgeyByZXR1cm4gJ3NodXR0aW5nX2Rvd24nIH0KICAgICAgICA3IHsgcmV0dXJuICdjb21wbGV0ZWQnIH0KICAgICAgICA4IHsgcmV0dXJuICd0ZXJtaW5hdGVkJyB9CiAgICAgICAgOSB7IHJldHVybiAna2lsbGVkJyB9CiAgICAgICAgMTAgeyByZXR1cm4gJ2V4Y2VwdGlvbicgfQogICAgICAgIDExIHsgcmV0dXJuICdzZXJ2aWNlJyB9CiAgICB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KIyBXaW5kb3dzIHJlbW92ZXMgYSBmaW5pc2hlZCBqb2IgYWJvdXQgZml2ZSBtaW51dGVzIGFmdGVyIGl0IGVuZHMgKFRpbWVCZWZvcmVSZW1vdmFsIGlzIDAwOjA1OjAwIG9uIGV2ZXJ5IGpvYiBzZWVuKSwgc28gdGhlIGhvdXIKIyBrZXB0IGhlcmUgaXMgb25seSBhIGNlaWxpbmc6IG5vdGhpbmcgb2xkZXIgdGhhbiB0aGF0IGlzIGV2ZXIgdGhlcmUuIEEgZmluaXNoZWQgb3BlcmF0aW9uJ3Mgam9icyBhcmUgaW4gaXRzIGpvdXJuYWwgcmVjb3JkLgpmdW5jdGlvbiBHZXQtSm9iUm93cyB7CiAgICAkZm5fY3V0b2ZmID0gKEdldC1EYXRlKS5BZGRIb3VycygtMSkKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3N0YXRlID0gQ29udmVydFRvLUpvYlN0YXRlIChbaW50XSRmbl9qLkpvYlN0YXRlKQogICAgICAgICRmbl9jaGFuZ2VkID0gJGZuX2ouVGltZU9mTGFzdFN0YXRlQ2hhbmdlCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCkgeyAkZm5fY2hhbmdlZCA9ICRmbl9qLlN0YXJ0VGltZSB9CiAgICAgICAgJGZuX2VuZGVkID0gKCRmbl9zdGF0ZSAtbmUgJ25ldycgLWFuZCAkZm5fc3RhdGUgLW5lICdzdGFydGluZycgLWFuZCAkZm5fc3RhdGUgLW5lICdydW5uaW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N1c3BlbmRlZCcgLWFuZCAkZm5fc3RhdGUgLW5lICdzaHV0dGluZ19kb3duJykKICAgICAgICBpZiAoJGZuX2VuZGVkIC1hbmQgKCRudWxsIC1lcSAkZm5fY2hhbmdlZCAtb3IgKFtkYXRldGltZV0kZm5fY2hhbmdlZCkgLWx0ICRmbl9jdXRvZmYpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fdm1JZCA9ICcnCiAgICAgICAgJGZuX3ZtTmFtZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX2EgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5faiAtQXNzb2NpYXRpb24gTXN2bV9BZmZlY3RlZEpvYkVsZW1lbnQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJyAtYW5kIFtndWlkXTo6VHJ5UGFyc2UoW3N0cmluZ10kZm5fYS5OYW1lLCBbcmVmXSRmbl9nKSkgewogICAgICAgICAgICAgICAgJGZuX3ZtSWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgICAgICAgICAkZm5fdm1OYW1lID0gW3N0cmluZ10kZm5fYS5FbGVtZW50TmFtZQogICAgICAgICAgICAgICAgYnJlYWsKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fc3RhcnRlZCA9ICRmbl9qLlN0YXJ0VGltZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3N0YXJ0ZWQpIHsgJGZuX3N0YXJ0ZWQgPSAkZm5fai5UaW1lU3VibWl0dGVkIH0KICAgICAgICAkZm5fcm93cyArPSBbb3JkZXJlZF1AewogICAgICAgICAgICBpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fai5JbnN0YW5jZUlECiAgICAgICAgICAgIGluc3RhbmNlSWQgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgdHlwZSA9IFtzdHJpbmddJGZuX2ouRWxlbWVudE5hbWUKICAgICAgICAgICAgdHlwZUNvZGUgPSBbaW50XSRmbl9qLkpvYlR5cGUKICAgICAgICAgICAgdm1JZCA9ICRmbl92bUlkCiAgICAgICAgICAgIHZtTmFtZSA9ICRmbl92bU5hbWUKICAgICAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgICAgIHN0YXRlID0gJGZuX3N0YXRlCiAgICAgICAgICAgIHN0YXJ0ZWQgPSBHZXQtVXRjVGV4dCAkZm5fc3RhcnRlZAogICAgICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgICAgICBtZXNzYWdlID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgfQogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MpCn0KIyBPbmUgam9iIGJ5IGl0cyBJbnN0YW5jZUlEIChhbnkgY2FzZSksIHRocm91Z2ggdGhlIGJhc2UgY2xhc3M7ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4KZnVuY3Rpb24gR2V0LUpvYkJ5SWQoW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgIGlmICgkZm5fSm9iSWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBDSU1fQ29uY3JldGVKb2IgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQpLkVxdWFscygkZm5fSm9iSWQsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAkZm5faiB9CiAgICB9CiAgICByZXR1cm4gJG51bGwKfQojIFdoYXQgdGhlIGpvdXJuYWwga2VlcHMgb2YgYSBqb2IgcmVhZCBieSBJRDoge2ZvdW5kLCBqb2JTdGF0ZSwgcGVyY2VudCwgZXJyb3JDb2RlLCBlcnJvckRlc2NyaXB0aW9uLCByZWFkQXR9LgpmdW5jdGlvbiBSZWFkLUpvYkluZm8oW3N0cmluZ10kZm5fSm9iSWQpIHsKICAgICRmbl9qID0gR2V0LUpvYkJ5SWQgJGZuX0pvYklkCiAgICBpZiAoJG51bGwgLWVxICRmbl9qKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgZm91bmQgPSAkZmFsc2U7IGpvYlN0YXRlID0gMDsgcGVyY2VudCA9IDA7IGVycm9yQ29kZSA9IDA7IGVycm9yRGVzY3JpcHRpb24gPSAnJzsgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KSB9IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBmb3VuZCA9ICR0cnVlCiAgICAgICAgam9iU3RhdGUgPSBbaW50XSRmbl9qLkpvYlN0YXRlCiAgICAgICAgcGVyY2VudCA9IFtpbnRdJGZuX2ouUGVyY2VudENvbXBsZXRlCiAgICAgICAgZXJyb3JDb2RlID0gW2ludF0kZm5fai5FcnJvckNvZGUKICAgICAgICBlcnJvckRlc2NyaXB0aW9uID0gW3N0cmluZ10kZm5fai5FcnJvckRlc2NyaXB0aW9uCiAgICAgICAgcmVhZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgfQp9CiMgQSBqb2IgdGhhdCBpcyBzdGlsbCBnb2luZzogbmV3LCBzdGFydGluZywgcnVubmluZywgc3VzcGVuZGVkIG9yIHNodXR0aW5nIGRvd24uCmZ1bmN0aW9uIFRlc3QtSm9iQWN0aXZlKFtpbnRdJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1nZSAyIC1hbmQgJGZuX1N0YXRlIC1sZSA2KSB9CgojIC0tLS0gdGhlIHR3byBob3N0cyBvZiBhIHBhaXIgKEFEUi0wMTE1IHNlY3Rpb24gMS4yKTogd2hhdCBhIHJlY2VpdmUgd2FpdHMgZm9yLCBhbmQgYSBzZW5kJ3MgbWlncmF0aW9uIGpvYiBmb3VuZCBhZ2FpbiAtLS0tCiMgQSBHVUlEIGluIGl0cyBjYW5vbmljYWwgbG93ZXItY2FzZSBmb3JtIHdpdGhvdXQgYnJhY2VzLCBvciAnJyB3aGVuIGl0IGlzIG5vbmUuCmZ1bmN0aW9uIENvbnZlcnRUby1QbGFpbkd1aWQoJGZuX3YpIHsKICAgICRmbl9nID0gW2d1aWRdOjpFbXB0eQogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKChbc3RyaW5nXSRmbl92KS5UcmltKCd7JywgJ30nKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAkZm5fZy5Ub1N0cmluZygpCn0KIyBUcnVlIHdoZW4gdGhlIHBhdGggaXMgdGhlIGZvbGRlciBvciBhbnl0aGluZyB1bmRlciBpdCAoYm90aCBtYWRlIGZ1bGwgZmlyc3Q7IGEgcGF0aCB0aGF0IGNhbm5vdCBiZSBtYWRlIGZ1bGwgaXMgbm90IGluc2lkZSkuCmZ1bmN0aW9uIFRlc3QtUGF0aEluc2lkZShbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkgLW9yIFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9Gb2xkZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICAgICAkZm5fYmFzZSA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9Gb2xkZXIpLlRyaW1FbmQoJ1wnKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgcmV0dXJuICgkZm5fZnVsbC5FcXVhbHMoJGZuX2Jhc2UsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9iYXNlICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkKfQojIFRoZSBhd2FpdCBzdGVwIG9mIGEgcmVjZWl2ZTogJ2RvbmUnIHdoZW4gYSBWTSB3aXRoIHRoaXMgSUQgaXMgcmVnaXN0ZXJlZCBvbiB0aGlzIGhvc3QgYW5kIHNldHRsZWQgKEh5cGVyLVYgaXMgbm90IHdvcmtpbmcgb24gaXQsIGFuZCBpdHMKIyBjb25maWd1cmF0aW9uIGlzIGluIHRoZSBmb2xkZXIgdGhlIHJlY2VpdmUgbWFkZSk7ICdub3Rkb25lJyBvdGhlcndpc2U6IG5vdCB0aGVyZSB5ZXQsIHN0aWxsIGFycml2aW5nLCBvciBzb21ld2hlcmUgZWxzZS4gSXQgb25seSByZWFkcy4KZnVuY3Rpb24gVGVzdC1WbVJlZ2lzdGVyZWRIZXJlKFtzdHJpbmddJGZuX1ZtSWQsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgJGZuX2lkID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRmbl9pZCAtZXEgJycpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkZm5fZm91bmQgPSBAKEh5cGVyLVZcR2V0LVZNIC1JZCAoW2d1aWRdJGZuX2lkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkZm5fdm0gPSAkZm5fZm91bmRbMF0KICAgIGlmIChUZXN0LVZtQnVzeSAkZm5fdm0pIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICAkZm5fcm9vdCA9IEdldC1UZXh0ICRmbl92bSAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJwogICAgaWYgKCRmbl9yb290IC1lcSAnJykgeyAkZm5fcm9vdCA9IEdldC1UZXh0ICRmbl92bSAnUGF0aCcgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aEluc2lkZSAkZm5fcm9vdCAkZm5fRm9sZGVyKSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIHJldHVybiAnZG9uZScKfQojIFRydWUgd2hlbiB0aGlzIGhvc3QgaGFzIHRoZSBWTSwgcmVnaXN0ZXJlZCBvciBwbGFubmVkIChhIFZNIEh5cGVyLVYgaXMgc3RpbGwgYnJpbmdpbmcgaW4gaXMgcGxhbm5lZCBmaXJzdCk6IGEgcmVjZWl2ZSBpcyB0aGVuIG5ldmVyCiMgcmVsZWFzZWQgKHZtX2Fycml2ZWQpLgpmdW5jdGlvbiBUZXN0LVZtSGVyZU9yUGxhbm5lZChbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmIChAKEh5cGVyLVZcR2V0LVZNIC1JZCAoW2d1aWRdJGZuX2lkKSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICR0cnVlIH0KICAgIGZvcmVhY2ggKCRmbl9wY3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKChDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fcGNzICdOYW1lJykpIC1lcSAkZm5faWQpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFRoZSBWTSBhIG1pZ3JhdGlvbiBqb2IgbW92ZXM6IGl0cyBWaXJ0dWFsU3lzdGVtTmFtZSwgZWxzZSB0aGUgY29tcHV0ZXIgc3lzdGVtIHRoZSBqb2IgbmFtZXMgYXMgYWZmZWN0ZWQ7ICcnIHdoZW4gbmVpdGhlciBzYXlzLgpmdW5jdGlvbiBHZXQtTWlncmF0aW9uSm9iVm0oJGZuX0opIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9KICdWaXJ0dWFsU3lzdGVtTmFtZScpCiAgICBpZiAoJGZuX2lkIC1uZSAnJykgeyByZXR1cm4gJGZuX2lkIH0KICAgIGZvcmVhY2ggKCRmbl9hIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX0ogLUFzc29jaWF0aW9uIE1zdm1fQWZmZWN0ZWRKb2JFbGVtZW50IC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nKSB7IHJldHVybiAoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX2EgJ05hbWUnKSkgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgSW5zdGFuY2VJRCBvZiB0aGUgbmV3ZXN0IG1pZ3JhdGlvbiBqb2IgKE1zdm1fTWlncmF0aW9uSm9iKSBvZiB0aGlzIFZNIHN1Ym1pdHRlZCBhdCBvciBhZnRlciAkZm5fQWZ0ZXIsIG9yICRudWxsLiAkZm5fQWZ0ZXIgaXMgdGhlIHN0ZXAncwojIHN0YXJ0aW5nQXQsIHdoaWNoIHRoZSBqb3VybmFsIGZsdXNoZWQgYmVmb3JlIGFueXRoaW5nIHdhcyBzdGFydGVkLCBzbyBhIGpvYiBmb3VuZCBoZXJlIGlzIHRoZSBzdGVwJ3Mgb3duICh0aGUgY29udHJhY3QncyBsb3N0LUlEIHJ1bGUpLgojIEh5cGVyLVYgZ2l2ZXMgVGltZVN1Ym1pdHRlZCBpbiB3aG9sZSBzZWNvbmRzIChhIGpvYiBzdWJtaXR0ZWQgMC40IHMgYWZ0ZXIgc3RhcnRpbmdBdCBzaG93cyB0aGUgc2Vjb25kIGJlZm9yZSBpdCksIHNvIHRoZSB0d28gYXJlCiMgY29tcGFyZWQgdG8gdGhlIHNlY29uZC4gQSBzdGVwIHVzZXMgaXQgaW4gaXRzIEZpbmQtU3RlcCBmdW5jdGlvbjsgdGhlIHJ1bm5lciB0aGVuIHdhdGNoZXMgdGhlIGpvYiBieSB0aGF0IElEIGFuZCBuZXZlciBzdGFydHMgYSBzZWNvbmQgb25lLgpmdW5jdGlvbiBGaW5kLU1pZ3JhdGlvbkpvYihbc3RyaW5nXSRmbl9WbUlkLCAkZm5fQWZ0ZXIpIHsKICAgICRmbl9zaW5jZSA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9BZnRlcgogICAgJGZuX3dhbnQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJG51bGwgLWVxICRmbl9zaW5jZSAtb3IgJGZuX3dhbnQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2luY2UgPSAkZm5fc2luY2UuQWRkVGlja3MoLSgkZm5fc2luY2UuVGlja3MgJSBbVGltZVNwYW5dOjpUaWNrc1BlclNlY29uZCkpCiAgICAkZm5fYmVzdCA9ICRudWxsCiAgICAkZm5fYmVzdEF0ID0gW2RhdGV0aW1lXTo6TWluVmFsdWUKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fTWlncmF0aW9uSm9iIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9hdCA9IEdldC1Qcm9wICRmbl9qICdUaW1lU3VibWl0dGVkJwogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2F0KSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fYXQgPSAoW2RhdGV0aW1lXSRmbl9hdCkuVG9Vbml2ZXJzYWxUaW1lKCkKICAgICAgICBpZiAoJGZuX2F0IC1sdCAkZm5fc2luY2UgLW9yICRmbl9hdCAtbGUgJGZuX2Jlc3RBdCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKChHZXQtTWlncmF0aW9uSm9iVm0gJGZuX2opIC1uZSAkZm5fd2FudCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2Jlc3QgPSBbc3RyaW5nXSRmbl9qLkluc3RhbmNlSUQKICAgICAgICAkZm5fYmVzdEF0ID0gJGZuX2F0CiAgICB9CiAgICByZXR1cm4gJGZuX2Jlc3QKfQoKIyAtLS0tIHdobyB1c2VzIHdoaWNoIGZpbGUsIGFuZCB0aGUgb25seSBmdW5jdGlvbnMgdGhhdCBkZWxldGUgb25lIChBRFItMDA5OSBzZWN0aW9uIDFiLjcpIC0tLS0KIyBUcnVlIHdoZW4gdGhlIHBhdGgsIG9yIGFueSBmb2xkZXIgYWJvdmUgaXQgdGhhdCBleGlzdHMsIGlzIGEgbGluazogYSBtb3VudCBwb2ludCwgYSBqdW5jdGlvbiwgYSBzeW1ib2xpYyBsaW5rLiBFdmVyeSBjbHVzdGVyIHNoYXJlZAojIHZvbHVtZSBpcyBvbmUgKEM6XENsdXN0ZXJTdG9yYWdlXFZvbHVtZU4pLCBzbyBub3RoaW5nIGlzIGRlbGV0ZWQgdGhlcmUuCmZ1bmN0aW9uIFRlc3QtUmVwYXJzZVVuZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgJGZuX3dhbGsgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMikgKyAnXCcKICAgICRmbl9wYXJ0cyA9IEAoKQogICAgaWYgKCRmbl9mdWxsLkxlbmd0aCAtZ3QgMykgeyAkZm5fcGFydHMgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpIH0KICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3BhcnRzKSB7CiAgICAgICAgJGZuX3dhbGsgPSBKb2luLVBhdGggJGZuX3dhbGsgJGZuX3NlZwogICAgICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl93YWxrIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2l0ZW0pIHsgYnJlYWsgfQogICAgICAgIGlmICgoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBBZGQtVXNlZFBhdGgoJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSkgeyByZXR1cm4gfQogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9GdS5Sb290cy5Db250YWluc0tleSgkZm5fa2V5KSkgeyAkZm5fRnUuUm9vdHNbJGZuX2tleV0gPSBbcHNjdXN0b21vYmplY3RdQHsgcGF0aCA9ICRmbl9QYXRoOyBraW5kID0gJGZuX0tpbmQ7IG93bmVyID0gJGZuX093bmVyIH0gfQp9CiMgRXZlcnkgZm9sZGVyIGFuZCBmaWxlIHRoYXQgYSByZWdpc3RlcmVkIG9yIHBsYW5uZWQgVk0sIG9yIG9uZSBvZiBpdHMgY2hlY2twb2ludHMsIHVzZXMsIGFuZCB0aGUgSURzIG9mIHRob3NlIFZNcyBhbmQKIyBjaGVja3BvaW50czoge1Jvb3RzLCBJZHMsIERpc2t9LiBEaXNrIGlzIEdldC1EaXNrVXNlIChldmVyeSBjaGFpbiwgRFZEIGFuZCB0aGUgcGFyZW50cyB1bmF0dGFjaGVkIGRpc2tzIG5hbWUpLgpmdW5jdGlvbiBHZXQtVm1GaWxlVXNlKFtzdHJpbmdbXV0kZm5fRm9sZGVycykgewogICAgJGZuX2Z1ID0gQHsgUm9vdHMgPSBAe307IElkcyA9IEB7fTsgRGlzayA9ICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl92bSBpbiBAKEh5cGVyLVZcR2V0LVZNKSkgewogICAgICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fdm0uSWQKICAgICAgICAkZm5fZnUuSWRzWyRmbl9pZF0gPSAkdHJ1ZQogICAgICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoJ1BhdGgnLCAnQ29uZmlndXJhdGlvbkxvY2F0aW9uJywgJ1NuYXBzaG90RmlsZUxvY2F0aW9uJywgJ1NtYXJ0UGFnaW5nRmlsZVBhdGgnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fdm0gJGZuX24pICd2bScgJGZuX2lkIH0KICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2Z1Lklkc1soQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKV0gPSAkdHJ1ZQogICAgICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3MgJGZuX24pICdjaGVja3BvaW50JyAkZm5faWQgfQogICAgICAgIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9wY3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9QbGFubmVkQ29tcHV0ZXJTeXN0ZW0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgJGZuX3BsYW5JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcGNzLk5hbWUKICAgICAgICAkZm5fZnUuSWRzWyRmbl9wbGFuSWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fc2V0IGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3BjcyAtQXNzb2NpYXRpb24gTXN2bV9TZXR0aW5nc0RlZmluZVN0YXRlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdDb25maWd1cmF0aW9uRGF0YVJvb3QnLCAnU25hcHNob3REYXRhUm9vdCcsICdTd2FwRmlsZURhdGFSb290JywgJ0xvZ0RhdGFSb290JywgJ0NvbmZpZ3VyYXRpb25GaWxlJywgJ1JlY292ZXJ5RmlsZScpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zZXQgJGZuX24pICdwbGFubmVkJyAkZm5fcGxhbklkIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fc2V0IC1Bc3NvY2lhdGlvbiBNc3ZtX1ZpcnR1YWxTeXN0ZW1TZXR0aW5nRGF0YUNvbXBvbmVudCAtUmVzdWx0Q2xhc3NOYW1lIE1zdm1fU3RvcmFnZUFsbG9jYXRpb25TZXR0aW5nRGF0YSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9ociBpbiBAKCRmbl9kLkhvc3RSZXNvdXJjZSkpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoW3N0cmluZ10kZm5faHIpICdwbGFubmVkJyAkZm5fcGxhbklkIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9mdS5EaXNrID0gR2V0LURpc2tVc2UgJGZuX0ZvbGRlcnMKICAgIHJldHVybiAkZm5fZnUKfQojICdpbl91c2UnIG9yICd2aGRfaXNfcGFyZW50JyB3aGVuIGEgVk0sIGNoZWNrcG9pbnQgb3IgZGlzayBjaGFpbiB1c2VzIHRoZSBwYXRoIG9yIGFueXRoaW5nIHVuZGVyIGl0OyAnJyB3aGVuIG5vbmUgZG9lcy4KZnVuY3Rpb24gR2V0LVVzZVJlYXNvbigkZm5fRnUsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5Sb290cy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3VzZScgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzLktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9rZXkgLWVxICRmbl9jIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX2MgKyAnXCcpKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl91IGluIEAoJGZuX0Z1LkRpc2suRmlsZXNbJGZuX2tleV0pKSB7CiAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fdS5raW5kIC1lcSAncGFyZW50JyAtb3IgW3N0cmluZ10kZm5fdS5raW5kIC1lcSAnY2hpbGQnKSB7IHJldHVybiAndmhkX2lzX3BhcmVudCcgfQogICAgICAgICAgICB9CiAgICAgICAgICAgIHJldHVybiAnaW5fdXNlJwogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgQW5vdGhlciBob3N0J3MgVk0gY291bGQgdXNlIGEgZm9sZGVyIG92ZXIgU01CLCBvciBoYXZlIG9uZSBvZiBpdHMgZmlsZXMgb3BlbjogYSBub24tc3BlY2lhbCBzaGFyZSBvdmVyIG9yIHVuZGVyIHRoZSBwYXRoLCBvciBhbgojIG9wZW4gZmlsZSB1bmRlciBpdCwgcmVmdXNlcy4gQSBzZXJ2ZXIgdGhhdCBjYW5ub3QgYmUgYXNrZWQgd2hpbGUgaXQgcnVucyByZWZ1c2VzIGFzIHdlbGwuCmZ1bmN0aW9uIEdldC1TbWJCbG9jayhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBMYW5tYW5TZXJ2ZXIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyByZXR1cm4gJycgfQogICAgdHJ5IHsKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1TbWJTaGFyZSAtRXJyb3JBY3Rpb24gU3RvcCkpIHsKICAgICAgICAgICAgaWYgKCRmbl9zLlNwZWNpYWwgLWVxICR0cnVlKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3NwID0gKFtzdHJpbmddJGZuX3MuUGF0aCkuVHJpbUVuZCgnXCcpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICBpZiAoJGZuX3NwIC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgIGlmICgkZm5fYyAtZXEgJGZuX3NwIC1vciAkZm5fYy5TdGFydHNXaXRoKCRmbl9zcCArICdcJykgLW9yICRmbl9zcC5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3NoYXJlZF9mb2xkZXInIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChHZXQtU21iT3BlbkZpbGUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgICRmbl9mcCA9IChbc3RyaW5nXSRmbl9mLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9mcCAtZXEgJGZuX2MgLW9yICRmbl9mcC5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgeyByZXR1cm4gJ2luX3VzZV9yZW1vdGUnIH0KICAgICAgICB9CiAgICB9IGNhdGNoIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICByZXR1cm4gJycKfQojIFRoZSBzZXJ2ZXIncyBfcmVnaXN0ZXJlZFZtSWRzIGFzIGEgc2V0IG9mIDgtY2hhcmFjdGVyIGxvd2VyLWNhc2UgaGV4IHByZWZpeGVzIG9mIFZNIElEcy4gVGhlIHNlcnZlciBzZW5kcyBvbmUgdGV4dCBvZiBwcmVmaXhlcyB3aXRoIG5vCiMgc2VwYXJhdG9yICh0aGUgYm91bmQgb24gYSBqb2IncyBwYXJhbWV0ZXJzIGhvbGRzIGFib3V0IDEsNjAwIG9mIHRoZW0sIG5vdCA0MDAgZnVsbCBJRHMpOyBhbiBhcnJheSBvZiBwcmVmaXhlcyBvciBvZiBmdWxsIElEcyBpcyByZWFkCiMgdGhlIHNhbWUgd2F5LiBBIGZpbGUgd2hvc2UgbmFtZSBzdGFydHMgd2l0aCBhIGxpc3RlZCBwcmVmaXggaXMga2VwdCwgc28gYSBjb2xsaXNpb24gb25seSBrZWVwcyBhIGZpbGUgdGhhdCBjb3VsZCBoYXZlIGJlZW4gZGVsZXRlZC4KIyAkbnVsbCBzdGF5cyAkbnVsbCAodGhlIHNlcnZlciBzZW50IG5vbmUpOyBhbnl0aGluZyB0aGF0IGlzIG5vdCBoZXggaXMgcmVmdXNlZCwgbmV2ZXIgcmVhZCBhcyBhbiBlbXB0eSBsaXN0LgpmdW5jdGlvbiBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCgkZm5fSWRzKSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl9JZHMpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zZXQgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5HZW5lcmljLkxpc3Rbc3RyaW5nXQogICAgZm9yZWFjaCAoJGZuX2UgaW4gQCgkZm5fSWRzKSkgewogICAgICAgICRmbl90ID0gKFtzdHJpbmddJGZuX2UpLlRyaW0oKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3QgLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW1hdGNoICdeWzAtOWEtZl17OH0tWzAtOWEtZl17NH0tWzAtOWEtZl17NH0tWzAtOWEtZl17NH0tWzAtOWEtZl17MTJ9JCcpIHsgJGZuX3NldC5BZGQoJGZuX3QuU3Vic3RyaW5nKDAsIDgpKTsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fdCAtbm90bWF0Y2ggJ15bMC05YS1mXSskJyAtb3IgKCRmbl90Lkxlbmd0aCAlIDgpIC1uZSAwKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgbGlzdCBvZiB2aXJ0dWFsIG1hY2hpbmVzIHRoZSBzZXJ2ZXIgc2VudCBpcyBub3QgdmFsaWQsIHNvIG5vdGhpbmcgd2FzIGRlbGV0ZWQuJyB9CiAgICAgICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAkZm5fdC5MZW5ndGg7ICRmbl9pICs9IDgpIHsgJGZuX3NldC5BZGQoJGZuX3QuU3Vic3RyaW5nKCRmbl9pLCA4KSkgfQogICAgfQogICAgcmV0dXJuICwoJGZuX3NldC5Ub0FycmF5KCkpCn0KZnVuY3Rpb24gTmV3LUZpbGVWZXJkaWN0KFtib29sXSRmbl9PaywgW3N0cmluZ10kZm5fUmVhc29uKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgb2sgPSAkZm5fT2s7IHJlYXNvbiA9ICRmbl9SZWFzb24gfSB9CiMgV2hldGhlciBhIGZpbGUgbGllcyB1bmRlciBhIGNvbmZpZ3VyYXRpb24sIHNuYXBzaG90LCBzbWFydCBwYWdpbmcgb3IgY2hlY2twb2ludCBsb2NhdGlvbiB0aGF0IEh5cGVyLVYgcmVwb3J0cyBmb3IgdGhlIFZNICRmbl9JZCAodGhlIFZNJ3Mgb3duIHJvb3RzLAojIGFuZCBpdHMgY2hlY2twb2ludHMnLCB3aGljaCBhcmUgcmVjb3JkZWQgdW5kZXIgdGhlIFZNJ3MgSUQpLiBGb3IgdGhlIElEIG9mIGEgY2hlY2twb2ludCBvciBhIHBsYW5uZWQgVk0sIHdoaWNoIG5vIHJvb3QgbmFtZXMgYXMgaXRzIG93bmVyLAojIGFueSByZXBvcnRlZCBsb2NhdGlvbiBjb3VudHM6IHRoYXQgb25seSBrZWVwcyBtb3JlLgpmdW5jdGlvbiBUZXN0LUxpdmVWbUZpbGUoJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9vd25lZCA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX3IgaW4gQCgkZm5fRnUuUm9vdHMuVmFsdWVzKSkgeyBpZiAoW3N0cmluZ10kZm5fci5vd25lciAtZXEgJGZuX0lkKSB7ICRmbl9vd25lZCA9ICR0cnVlIH0gfQogICAgZm9yZWFjaCAoJGZuX2tleSBpbiBAKCRmbl9GdS5Sb290cy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fb3duZWQgLWFuZCBbc3RyaW5nXSRmbl9GdS5Sb290c1skZm5fa2V5XS5vd25lciAtbmUgJGZuX0lkKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9rZXkgLW9yICRmbl9jLlN0YXJ0c1dpdGgoJGZuX2tleSArICdcJykpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQojIFdoZXRoZXIgb25lIGZpbGUgbWF5IGJlIGRlbGV0ZWQsIGFuZCB3aHkgbm90LiAkZm5fUmVnaXN0ZXJlZElkcyBpcyB0aGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyAoJG51bGwgd2hlbiBpdCBkaWQgbm90IHNlbmQgb25lOgojIHRoZSBmaWxlcyBuYW1lZCBieSBhIEdVSUQgYXJlIHRoZW4gcmVmdXNlZCkuIFRoZSB1c2UgaXMgcmVhZCBhZ2FpbiBoZXJlLCBhdCB0aGUgbW9tZW50IG9mIGFza2luZy4KZnVuY3Rpb24gR2V0LUZpbGVWZXJkaWN0KFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZWdpc3RlcmVkSWRzKSB7CiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX1BhdGgpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdjc3ZfZGVsZXRlX3JlZnVzZWQnKSB9CiAgICBpZiAoKEdldC1QYXRoUmVhc29uICRmbl9QYXRoICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdwYXRoX3JlZnVzZWQnKSB9CiAgICAkZm5fZXh0ID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RXh0ZW5zaW9uKCRmbl9QYXRoKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9ieUd1aWQgPSBAKCcudm1jeCcsICcudm1ycycsICcudm1ncycsICcudnN2JywgJy5iaW4nKSAtY29udGFpbnMgJGZuX2V4dAogICAgaWYgKC1ub3QgJGZuX2J5R3VpZCAtYW5kIEAoJy52aGQnLCAnLnZoZHgnLCAnLmF2aGQnLCAnLmF2aGR4JywgJy5pc28nKSAtbm90Y29udGFpbnMgJGZuX2V4dCkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ3Vua25vd25fZmlsZXMnKSB9CiAgICAjIHRoZSBmaWxlJ3Mgb3duIGZvbGRlciBpcyByZWFkIHRvbzogYSBjaGlsZCBkaXNrIG5leHQgdG8gaXRzIHBhcmVudCBpcyB0aGUgdXN1YWwgY2FzZSwgYW5kIGl0IG1heSBiZSBhdHRhY2hlZCBub3doZXJlCiAgICAkZm5fZnUgPSBHZXQtVm1GaWxlVXNlIEAoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fUGF0aCkpCiAgICAkZm5fdXNlID0gR2V0LVVzZVJlYXNvbiAkZm5fZnUgJGZuX1BhdGgKICAgIGlmICgkZm5fdXNlIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3VzZSkgfQogICAgaWYgKCRmbl9ieUd1aWQpIHsKICAgICAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9SZWdpc3RlcmVkSWRzIC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoW1N5c3RlbS5JTy5QYXRoXTo6R2V0RmlsZU5hbWVXaXRob3V0RXh0ZW5zaW9uKCRmbl9QYXRoKSwgW3JlZl0kZm5fZykpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgICAgICRmbl9pZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAkZm5fcHJlZml4ZXMgPSBDb252ZXJ0VG8tUmVnaXN0ZXJlZFNldCAkZm5fUmVnaXN0ZXJlZElkcwogICAgICAgIGlmICgkZm5fZnUuSWRzLkNvbnRhaW5zS2V5KCRmbl9pZCkpIHsKICAgICAgICAgICAgIyBBIFZNIG9yIGNoZWNrcG9pbnQgdGhpcyBob3N0IGtub3dzOiBvbmx5IGl0cyBvd24gbGl2ZSBmaWxlcyBhcmUga2VwdCwgdGhvc2UgdW5kZXIgYSBsb2NhdGlvbiBIeXBlci1WIHJlcG9ydHMgZm9yIGl0LiBBIGNvcHkgd2l0aAogICAgICAgICAgICAjIGl0cyBJRCBpbiBhIG5hbWUgZWxzZXdoZXJlIChhIHN0YWdlZCBleHBvcnQpIGlzIG5vdCB0aGUgVk0ncyBmaWxlLgogICAgICAgICAgICBpZiAoVGVzdC1MaXZlVm1GaWxlICRmbl9mdSAkZm5fUGF0aCAkZm5faWQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICAgICAgfSBlbHNlaWYgKCRmbl9wcmVmaXhlcyAtY29udGFpbnMgJGZuX2lkLlN1YnN0cmluZygwLCA4KSkgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJ2luX3VzZScpIH0KICAgIH0KICAgICRmbl9zbWIgPSBHZXQtU21iQmxvY2sgJGZuX1BhdGgKICAgIGlmICgkZm5fc21iIC1uZSAnJykgeyByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkZmFsc2UgJGZuX3NtYikgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBUaGUgb25lIGZ1bmN0aW9uIHRoYXQgZGVsZXRlcyBhIGZpbGUgb2YgYSBWTSwgYSBkaXNrIG9yIGEgbGVmdG92ZXI6IHRoZSBjaGVja3MgYWJvdmUsIHRoZW4gdGhlIGRlbGV0ZS4ge29rLCByZWFzb259OyBhIGZpbGUgdGhhdAojIGlzIG5vdCB0aGVyZSBpcyB7ZmFsc2UsIG1pc3Npbmd9LgpmdW5jdGlvbiBSZW1vdmUtRmlsZVNhZmVseShbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgJGZuX3YgPSBHZXQtRmlsZVZlcmRpY3QgJGZuX1BhdGggJGZuX1JlZ2lzdGVyZWRJZHMKICAgIGlmICgtbm90ICRmbl92Lm9rKSB7IHJldHVybiAkZm5fdiB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdtaXNzaW5nJykgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5GaWxlXTo6RGVsZXRlKCRmbl9QYXRoKSB9IGNhdGNoIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdmYWlsZWQnKSB9CiAgICByZXR1cm4gKE5ldy1GaWxlVmVyZGljdCAkdHJ1ZSAnJykKfQojIEFuIGVtcHR5IGZvbGRlciBnb2VzLCBhbmQgbm90aGluZyBlbHNlOiBub3QgYSBkcml2ZSByb290LCBub3QgdGhyb3VnaCBhIGxpbmssIG5vdCBvbmUgdGhlIHBhdGggcnVsZXMgcmVmdXNlLgpmdW5jdGlvbiBSZW1vdmUtRm9sZGVySWZFbXB0eShbc3RyaW5nXSRmbl9Gb2xkZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgJGZuX0ZvbGRlci5UcmltRW5kKCdcJykuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKChUZXN0LVJlcGFyc2VVbmRlciAkZm5fRm9sZGVyKSAtb3IgKEdldC1QYXRoUmVhc29uICRmbl9Gb2xkZXIgJHRydWUpIC1uZSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fRm9sZGVyLCAkZmFsc2UpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CgojIFRoZSBvdGhlciBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlOiBFYXN5Uk1NJ3Mgb3duIGZpbGVzIHVuZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cSHlwZXJWIGFuZCBub3RoaW5nIGVsc2UgKGhvc3RydW4ncwojIFJlbW92ZS1Ib3N0UnVuRmlsZSk6IHRoZSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtT3duRmlsZShbc3RyaW5nXSRmbl9QYXRoKSB7IHJldHVybiAoUmVtb3ZlLUhvc3RSdW5GaWxlICdIeXBlclYnICRmbl9QYXRoKSB9CiMgRXZlcnkgZmlsZSB1bmRlciBhIGZvbGRlciwgYXQgbW9zdCBlaWdodCBsZXZlbHMgYW5kIDIsMDAwIGZpbGVzIGRlZXAgKGEgbGVmdG92ZXIncyBvciBhbiBhcnJpdmluZyBWTSdzIGZvbGRlciwgbmV2ZXIgYSB3aG9sZSB2b2x1bWUpLgpmdW5jdGlvbiBHZXQtVHJlZUZpbGVzKFtzdHJpbmddJGZuX0RpciwgJGZuX0FjYywgW2ludF0kZm5fRGVwdGgpIHsKICAgIGlmICgkZm5fRGVwdGggLWd0IDggLW9yICRmbl9BY2MuQ291bnQgLWd0IDIwMDApIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RmlsZXMoJGZuX0RpcikpIHsgW3ZvaWRdJGZuX0FjYy5BZGQoJGZuX2YpIH0KICAgIGZvcmVhY2ggKCRmbl9kIGluIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6R2V0RGlyZWN0b3JpZXMoJGZuX0RpcikpIHsgR2V0LVRyZWVGaWxlcyAkZm5fZCAkZm5fQWNjICgkZm5fRGVwdGggKyAxKSB9Cn0KIyBUaGUgYnl0ZXMgb2YgdGhlIGZpbGVzIHVuZGVyIGEgZm9sZGVyIChHZXQtVHJlZUZpbGVzJyBib3VuZHMpLgpmdW5jdGlvbiBHZXQtRm9sZGVyQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2ZpbGVzID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuQXJyYXlMaXN0CiAgICBHZXQtVHJlZUZpbGVzICRmbl9QYXRoICRmbl9maWxlcyAwCiAgICAkZm5fc3VtID0gW2xvbmddMAogICAgZm9yZWFjaCAoJGZuX2YgaW4gJGZuX2ZpbGVzKSB7ICRmbl9zdW0gKz0gKFtTeXN0ZW0uSU8uRmlsZUluZm9dJGZuX2YpLkxlbmd0aCB9CiAgICByZXR1cm4gJGZuX3N1bQp9CiMgVGhlIHdob2xlIGpvdXJuYWwga2V5LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLU9wUmVnaXN0cnkgeyBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5ICdIeXBlclYnIH0KCiMgLS0tLSB0aGUgcnVubmVyJ3MgZm9sZGVyLCBmaWxlcyBhbmQgdGFzayAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1SdW5uZXJGb2xkZXIgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyICdIeXBlclYnKSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJBY2xUZXh0IHsgcmV0dXJuIChHZXQtSG9zdFJ1bkFjbFRleHQpIH0KZnVuY3Rpb24gR2V0LVJ1bm5lclRhc2tOYW1lIHsgcmV0dXJuICdFYXN5Uk1NIEh5cGVyLVYgcnVubmVyJyB9CmZ1bmN0aW9uIEdldC1SdW5uZXJGb2xkZXJTdGF0ZSB7IHJldHVybiAoR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZSAnSHlwZXJWJykgfQpmdW5jdGlvbiBOZXctUnVubmVyRm9sZGVyIHsgTmV3LUhvc3RSdW5Gb2xkZXIgJ0h5cGVyVicgfQpmdW5jdGlvbiBXcml0ZS1SdW5uZXJGaWxlKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1RleHQsIFtzdHJpbmddJGZuX1NoYSkgeyBXcml0ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fTmFtZSAkZm5fVGV4dCAkZm5fU2hhIH0KIyBUaGUgdGFzaydzIHdob2xlIGFjdGlvbiAoaG9zdHJ1bidzIEdldC1Ib3N0UnVuQ29tbWFuZCk6IHRoZSBydW5uZXIgZmlsZSBodnJ1bi08c2hhOD4ucHMxLCBjaGVja2VkIGlubGluZS4KZnVuY3Rpb24gR2V0LVJ1bm5lckNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCkgewogICAgcmV0dXJuIChHZXQtSG9zdFJ1bkNvbW1hbmQgJGZuX0ZvbGRlciAoJ2h2cnVuLScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1NoYSAkZm5fUHJlZml4ICdIdlJ1blNoYScpCn0KIyBSZWdpc3RlcnMgdGhlIHRhc2sgKFNZU1RFTSwgaGlnaGVzdCByaWdodHMsIG5vIHRpbWUgbGltaXQsIG9uZSBpbnN0YW5jZSBhdCBhIHRpbWUpIHVubGVzcyBpdCBhbHJlYWR5IHJ1bnMgZXhhY3RseSB0aGlzIGNvbW1hbmQuCmZ1bmN0aW9uIFJlZ2lzdGVyLU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCBbYm9vbF0kZm5fQXRTdGFydHVwKSB7CiAgICAkZm5fdHJpZ2dlcnMgPSBAKCkKICAgIGlmICgkZm5fQXRTdGFydHVwKSB7ICRmbl90cmlnZ2VycyA9IEAoTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1BdFN0YXJ0dXApIH0KICAgIFJlZ2lzdGVyLUhvc3RSdW5UYXNrICRmbl9OYW1lICRmbl9Db21tYW5kICRmbl90cmlnZ2VycyAkZmFsc2UKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJ1bm5lcidzIG11dGV4LgpmdW5jdGlvbiBUZXN0LU9wUnVubmVyUnVubmluZyB7IHJldHVybiAoVGVzdC1Ib3N0UnVuUnVubmluZyAnSHlwZXJWJykgfQojIE1ha2VzIHRoZSBydW5uZXIgcmVhZHk6IHRoZSBmb2xkZXIsIHRoZSBwaW5uZWQgcnVubmVyIGZpbGUgYW5kIHRoZSBzdGVwcyBmaWxlLCBhbmQgdGhlIHRhc2suIFJldHVybnMgJycgd2hlbiBpdCBpcywgZWxzZSB0aGUKIyByZWFzb24gdGhlIHJ1bm5lciBjYW5ub3QgYmUgdXNlZDogYWxsX3NpZ25lZCwgZm9sZGVyX2FjbCwgZmlsZXNfY2hhbmdlZCBvciBub3RfYXJtZWQuIEl0IG5ldmVyIHN0YXJ0cyB0aGUgcnVubmVyLgpmdW5jdGlvbiBJbnN0YWxsLU9wUnVubmVyKFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7IHJldHVybiAnYWxsX3NpZ25lZCcgfQogICAgaWYgKChHZXQtU2hhMjU2VGV4dCAkZm5fUnVuVGV4dCkgLW5lICRmbl9SdW5TaGEgLW9yICgkZm5fU3RlcHNUZXh0IC1uZSAnJyAtYW5kIChHZXQtU2hhMjU2VGV4dCAkZm5fU3RlcHNUZXh0KSAtbmUgJGZuX1N0ZXBzU2hhKSkgeyByZXR1cm4gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX3N0YXRlID0gR2V0LVJ1bm5lckZvbGRlclN0YXRlCiAgICAgICAgaWYgKCRmbl9zdGF0ZSAtZXEgJ21pc3NpbmcnKSB7IE5ldy1SdW5uZXJGb2xkZXI7ICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZSB9CiAgICAgICAgaWYgKCRmbl9zdGF0ZSAtbmUgJ29rJykgeyByZXR1cm4gJ2ZvbGRlcl9hY2wnIH0KICAgICAgICBXcml0ZS1SdW5uZXJGaWxlICgnaHZydW4tJyArICRmbl9SdW5TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhCiAgICAgICAgaWYgKCRmbl9TdGVwc1RleHQgLW5lICcnKSB7IFdyaXRlLVJ1bm5lckZpbGUgKCRmbl9TdGVwc1ByZWZpeCArICctc3RlcHMtJyArICRmbl9TdGVwc1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzbTEnKSAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYSB9CiAgICAgICAgUmVnaXN0ZXItT3BUYXNrIChHZXQtUnVubmVyVGFza05hbWUpIChHZXQtUnVubmVyQ29tbWFuZCAoR2V0LVJ1bm5lckZvbGRlcikgJGZuX1J1blNoYSAnJykgJHRydWUKICAgIH0gY2F0Y2ggeyByZXR1cm4gJ25vdF9hcm1lZCcgfQogICAgcmV0dXJuICcnCn0KIyBSdW5zIHRoZSBydW5uZXIgdGFzayBub3cuIFRoZSBydW5uZXIgZXhpdHMgYXQgb25jZSB3aGVuIGFub3RoZXIgcHJvY2VzcyBob2xkcyBpdHMgbXV0ZXguCmZ1bmN0aW9uIFN0YXJ0LU9wUnVubmVyIHsKICAgIHRyeSB7IFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtUnVubmVyVGFza05hbWUpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgV2FpdHMgdXAgdG8gJGZuX1NlY29uZHMgZm9yIHRoZSBydW5uZXIgdG8gYWNrbm93bGVkZ2UgYW4gZW50cnkgKGl0IHNldHMgYWNrQXQpOyB0cnVlIHdoZW4gaXQgZGlkLiBBIHJ1bm5lciB0aGF0IGlzIGZpbmlzaGluZyBhcyB0aGUgZW50cnkKIyBpcyBtYWRlIGRvZXMgbm90IHNlZSBpdCwgc28gd2hpbGUgbm9uZSBydW5zIHRoZSB0YXNrIGlzIHN0YXJ0ZWQgYWdhaW4uCmZ1bmN0aW9uIFdhaXQtT3BBY2soW3N0cmluZ10kZm5fT3BJZCwgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoJGZuX1NlY29uZHMpCiAgICAkZm5fbmV4dCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDIpCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAkbnVsbCAtbmUgJGZuX2UuYWNrQXQpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1nZSAkZm5fdW50aWwpIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX25leHQpIHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtT3BSdW5uZXJSdW5uaW5nKSkgeyAkbnVsbCA9IFN0YXJ0LU9wUnVubmVyIH0KICAgICAgICAgICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgICAgIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDI1MAogICAgfQp9CiMgVGhlIHN0YXJ0IGhhbmRzaGFrZSBhZnRlciB0aGUgam91cm5hbCBlbnRyeSBleGlzdHMgKGNvbnRyYWN0IDYuNCk6IGFybSB0aGUgcnVubmVyLCBzdGFydCBpdCwgd2FpdCAxNSBzZWNvbmRzIGZvciBpdHMKIyBhY2tub3dsZWRnZW1lbnQuIFdoZW4gaXQgbmV2ZXIgY29tZXMgYW5kIHRoZSBydW5uZXIgaXMgbm90IHJ1bm5pbmcsIHRoZSBzY3JpcHQgcmVtb3ZlcyBpdHMgb3duIG5ldmVyLWFja25vd2xlZGdlZCBlbnRyeSBhbmQgaG9sZAojIGFuZCBzYXlzIHNvLiBSZXR1cm5zICcnIHdoZW4gdGhlIG9wZXJhdGlvbiBpcyBzdGFydGVkLCBlbHNlIHRoZSByZWFzb24gKG5vdGhpbmcgd2FzIHN0YXJ0ZWQpLgpmdW5jdGlvbiBTdGFydC1PcFdpdGhSdW5uZXIoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX3doeSA9IEluc3RhbGwtT3BSdW5uZXIgJGZuX1J1blRleHQgJGZuX1J1blNoYSAkZm5fU3RlcHNQcmVmaXggJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEKICAgIGlmICgkZm5fd2h5IC1lcSAnJykgewogICAgICAgIGlmICgtbm90IChTdGFydC1PcFJ1bm5lcikpIHsgJGZuX3doeSA9ICdub3RfYXJtZWQnIH0gZWxzZWlmIChXYWl0LU9wQWNrICRmbl9PcElkIDE1KSB7IHJldHVybiAnJyB9IGVsc2UgeyAkZm5fd2h5ID0gJ25vX2FjaycgfQogICAgfQogICAgJGZuX214ID0gTG9jay1PcEpvdXJuYWwKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAnJyB9CiAgICAgICAgaWYgKFRlc3QtT3BSdW5uZXJSdW5uaW5nKSB7IHJldHVybiAnJyB9CiAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5fT3BJZCkKICAgICAgICBSZW1vdmUtSG9zdEhvbGQgJGZuX09wSWQKICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX214IH0KICAgIHJldHVybiAkZm5fd2h5Cn0KIyBUaGUgc3RhcnQgYm9keSBvZiBldmVyeSBvcGVyYXRpb24tc3RhcnRpbmcgYWN0aW9uIChjb250cmFjdCA2LjQgYW5kIDcuMSksIHNvIG5vIHBhY2thZ2UgY29waWVzIGl0LiBDYWxsIGl0IHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHM6CiMgICBXcml0ZS1SZXN1bHQgJHRydWUgKFN0YXJ0LUh2T3BlcmF0aW9uICdjcmVhdGUnICd2bV9jcmVhdGUnIChHZXQtVGV4dCAkcCAnb3BJZCcpIChHZXQtUHJvcCAkcCAnX2hvbGQnKSAkbnVsbCBAKCdkaXNrJywgJ3ZtJykgJGZuX3BhcmFtcyAkZm5fc3RlcHMgJ05vdGhpbmcgaGFzIGJlZW4gY3JlYXRlZCB5ZXQuJyAkZm5fSHZSdW5UZXh0ICRmbl9IdlJ1blNoYSAkZm5fSHZTdGVwc1ByZWZpeCAkZm5fSHZTdGVwc1RleHQgJGZuX0h2U3RlcHNTaGEpICRudWxsICRudWxsCiMgJGZuX1ZtIGlzIHRoZSBWTSBvYmplY3QgdGhlIG9wZXJhdGlvbiBuYW1lcywgb3IgJG51bGwuICRmbl9TdGVwcyBpcyBhIGxpc3Qgb2Yge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9LiBUaGUgYm9keSBoYXMKIyBkb25lIGl0cyBjaGVja3MgKHNwYWNlLCBuYW1lcywgYnVzeSkgYmVmb3JlIHRoaXMgY2FsbCBhbmQgcmVmdXNlcyB3aXRoIGEgY29kZSBvZiB0aGUgY29udHJhY3QncyA3LjEgbGlzdCwgc28gdGhlIHJlY29yZCBzZXR0bGVzICJub3QKIyBzdGFydGVkIi4gVGhlIGJvZHkgcGFzc2VzIHRoZSByZXF1ZXN0J3Mgb3BJZCBhbmQgX2hvbGQgKGEgbGlicmFyeSBuZXZlciByZWFkcyAkcCkuIFRoaXMgZnVuY3Rpb24gd3JpdGVzIHRoZSBob2xkIGFuZCB0aGVuIHRoZSBlbnRyeSwgYXJtcyBhbmQgc3RhcnRzIHRoZSBydW5uZXIgYW5kIHdhaXRzIGZvciBpdHMKIyBhY2tub3dsZWRnZW1lbnQuIFRoZSBzYW1lIG9wSWQgYSBzZWNvbmQgdGltZSBjaGFuZ2VzIG5vdGhpbmcgYW5kIGFuc3dlcnMgYWxyZWFkeVN0YXJ0ZWQuIEl0IHJldHVybnMgdGhlIHN0YXJ0IHJlc3VsdAojIHtvcElkLCBqb2JJZCwgc3RhdGUsIHJldmlzaW9uLCBlcG9jaCwgYWxyZWFkeVN0YXJ0ZWR9OyB0aGUgcnVubmVyIHN0YXJ0cyB0aGUgVk1NUyBqb2IsIHNvIGpvYklkIGlzIG51bGwgaGVyZS4KZnVuY3Rpb24gU3RhcnQtSHZPcGVyYXRpb24oW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9PcElkVGV4dCwgJGZuX0xpbWl0cywgJGZuX1ZtLCBbc3RyaW5nW11dJGZuX1BhcnRzLCAkZm5fUGFyYW1zLCAkZm5fU3RlcHMsIFtzdHJpbmddJGZuX1NhZmVUZXh0LCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fb3BJZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fT3BJZFRleHQKICAgIGlmICgkZm5fb3BJZCAtZXEgJycpIHsgU3RvcC1XaXRoICdpbnZhbGlkX3BhcmFtcycgJ1RoZSByZXF1ZXN0IGRvZXMgbm90IGNhcnJ5IHRoZSBvcGVyYXRpb24nJ3MgSUQuJyB9CiAgICAkZm5fdm1JZCA9ICcnCiAgICAkZm5fdm1OYW1lID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX1ZtKSB7ICRmbl92bUlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZDsgJGZuX3ZtTmFtZSA9IFtzdHJpbmddJGZuX1ZtLk5hbWUgfQogICAgJGZuX21hZGUgPSBOZXctT3BKb3VybmFsICRmbl9vcElkICRmbl9LaW5kICRmbl9BY3Rpb24gJGZuX3ZtSWQgJGZuX3ZtTmFtZSAkZm5fUGFydHMgJGZuX1BhcmFtcyAkZm5fU3RlcHMgJGZuX1N0ZXBzU2hhICRmbl9SdW5TaGEgJGZuX0xpbWl0cyAkZm5fU2FmZVRleHQKICAgICRmbl9hZ2FpbiA9ICgtbm90ICRmbl9tYWRlLmNyZWF0ZWQpCiAgICBpZiAoLW5vdCAkZm5fYWdhaW4pIHsKICAgICAgICAkZm5fd2h5ID0gU3RhcnQtT3BXaXRoUnVubmVyICRmbl9vcElkICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICAgICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncnVubmVyX3VuYXZhaWxhYmxlJyAoJ1RoZSBIeXBlci1WIHJ1bm5lciBjb3VsZCBub3QgYmUgc3RhcnRlZCBvbiB0aGlzIGNvbXB1dGVyICgnICsgJGZuX3doeSArICcpLCBzbyBub3RoaW5nIHdhcyBzdGFydGVkLicpIH0KICAgIH0KICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9vcElkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7ICRmbl9lID0gJGZuX21hZGUuZW50cnkgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgb3BJZCA9ICRmbl9vcElkCiAgICAgICAgam9iSWQgPSAkbnVsbAogICAgICAgIHN0YXRlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgICAgICByZXZpc2lvbiA9IFtpbnRdKEdldC1Qcm9wICRmbl9lICdyZXZpc2lvbicpCiAgICAgICAgZXBvY2ggPSBbaW50XShHZXQtUHJvcCAkZm5fZSAnZXBvY2gnKQogICAgICAgIGFscmVhZHlTdGFydGVkID0gJGZuX2FnYWluCiAgICB9Cn0KIyBXaGF0IHRoZSBydW5uZXIgbG9va3MgbGlrZSBub3csIGZvciBvcF9zdGF0dXMgYW5kIHJ1bm5lcl9yZXBhaXI6IHthcm1lZCwgZm9sZGVyT2ssIHRhc2tQcmVzZW50LCB0YXNrRW5hYmxlZCwgZmlsZXNPaywgcnVubmluZywgcGlkLAojIGh2cnVuU2hhLCBqb3VybmFsVmVyc2lvbiwgcmVhc29ufS4gJGZuX09wZW4gaXMgd2hldGhlciBhbiBlbnRyeSBpcyB3YWl0aW5nIGZvciB0aGUgcnVubmVyLgpmdW5jdGlvbiBHZXQtT3BSdW5uZXJTdGF0ZShbYm9vbF0kZm5fT3BlbikgewogICAgJGZuX2ZvbGRlciA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrIChHZXQtUnVubmVyVGFza05hbWUpCiAgICAkZm5fcHJlc2VudCA9ICgkbnVsbCAtbmUgJGZuX3Rhc2spCiAgICAkZm5fZW5hYmxlZCA9ICgkZm5fcHJlc2VudCAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlKQogICAgJGZuX3NoYSA9ICRudWxsCiAgICAkZm5fZmlsZXNPayA9ICRmYWxzZQogICAgaWYgKCRmbl9wcmVzZW50IC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSkgewogICAgICAgICRmbl9tID0gW3JlZ2V4XTo6TWF0Y2goW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cywgIkh2UnVuU2hhPScoWzAtOWEtZl17NjR9KSciKQogICAgICAgIGlmICgkZm5fbS5TdWNjZXNzKSB7CiAgICAgICAgICAgICRmbl9zaGEgPSAkZm5fbS5Hcm91cHNbMV0uVmFsdWUKICAgICAgICAgICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggKEdldC1SdW5uZXJGb2xkZXIpICgnaHZydW4tJyArICRmbl9zaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKQogICAgICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZmlsZSAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICAgICAgICAgJGZuX2ZpbGVzT2sgPSAoKEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fZmlsZSwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkpIC1lcSAkZm5fc2hhKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3J1bm5pbmcgPSBUZXN0LU9wUnVubmVyUnVubmluZwogICAgJGZuX2luZm8gPSAkbnVsbAogICAgdHJ5IHsgJGZuX2luZm8gPSBSZWFkLU9wSnNvbiAnJyAnUnVubmVyJyB9IGNhdGNoIHsgJGZuX2luZm8gPSAkbnVsbCB9CiAgICAkZm5fcHJvY0lkID0gJG51bGwKICAgIGlmICgkZm5fcnVubmluZyAtYW5kICRudWxsIC1uZSAkZm5faW5mbykgeyAkZm5fcHJvY0lkID0gR2V0LVByb3AgJGZuX2luZm8gJ3BpZCcgfQogICAgJGZuX3JlYXNvbiA9ICRudWxsCiAgICBpZiAoJGZuX2ZvbGRlciAtZXEgJ2FjbCcpIHsgJGZuX3JlYXNvbiA9ICdmb2xkZXJfYWNsJyB9CiAgICBlbHNlaWYgKCRmbl9mb2xkZXIgLWVxICdtaXNzaW5nJyAtb3IgLW5vdCAkZm5fcHJlc2VudCkgeyAkZm5fcmVhc29uID0gJ25vdF9hcm1lZCcgfQogICAgZWxzZWlmICgtbm90ICRmbl9lbmFibGVkKSB7ICRmbl9yZWFzb24gPSAndGFza19kaXNhYmxlZCcgfQogICAgZWxzZWlmICgtbm90ICRmbl9maWxlc09rKSB7ICRmbl9yZWFzb24gPSAnZmlsZXNfY2hhbmdlZCcgfQogICAgZWxzZWlmICgkZm5fT3BlbiAtYW5kIC1ub3QgJGZuX3J1bm5pbmcpIHsgJGZuX3JlYXNvbiA9ICdydW5uZXJfZGVhZCcgfQogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgJGZuX3JlYXNvbiA9ICdhbGxfc2lnbmVkJyB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsKICAgICAgICBhcm1lZCA9ICgkZm5fZm9sZGVyIC1uZSAnbWlzc2luZycgLWFuZCAkZm5fcHJlc2VudCkKICAgICAgICBmb2xkZXJPayA9ICgkZm5fZm9sZGVyIC1lcSAnb2snKQogICAgICAgIHRhc2tQcmVzZW50ID0gJGZuX3ByZXNlbnQKICAgICAgICB0YXNrRW5hYmxlZCA9ICRmbl9lbmFibGVkCiAgICAgICAgZmlsZXNPayA9ICRmbl9maWxlc09rCiAgICAgICAgcnVubmluZyA9ICRmbl9ydW5uaW5nCiAgICAgICAgcGlkID0gJGZuX3Byb2NJZAogICAgICAgIGh2cnVuU2hhID0gJGZuX3NoYQogICAgICAgIGpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgIHJlYXNvbiA9ICRmbl9yZWFzb24KICAgIH0KfQoKIyBXaGF0IGEgZ3Vlc3Qgd3JpdGVzIGlzIHVudHJ1c3RlZCAoQURSLTAxMDQpOiB0ZXh0IGZyb20gYSBndWVzdCBpcyBjdXQgYW5kIHN0cmlwcGVkLCBhbmQgdGhlIE9TIGhpbnQgaXMgYSBoaW50IG9ubHkuCiMgVGV4dCB0aGF0IGNhbWUgZnJvbSBhIGd1ZXN0IG9yIGZyb20gSHlwZXItVidzIG93biB3b3JkczogYXQgbW9zdCAkZm5fTWF4IGNoYXJhY3RlcnMsIG5vIGNvbnRyb2wgY2hhcmFjdGVycy4KZnVuY3Rpb24gQ29udmVydFRvLUd1ZXN0VGV4dCgkZm5fdiwgW2ludF0kZm5fTWF4KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICAkZm5fc2IgPSBOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlN0cmluZ0J1aWxkZXIKICAgIGZvcmVhY2ggKCRmbl9jaCBpbiAoW3N0cmluZ10kZm5fdikuVG9DaGFyQXJyYXkoKSkgewogICAgICAgIGlmIChbY2hhcl06OklzQ29udHJvbCgkZm5fY2gpIC1vciBbY2hhcl06OklzU3Vycm9nYXRlKCRmbl9jaCkpIHsgY29udGludWUgfQogICAgICAgIGlmICgkZm5fc2IuTGVuZ3RoIC1nZSAkZm5fTWF4KSB7IGJyZWFrIH0KICAgICAgICBbdm9pZF0kZm5fc2IuQXBwZW5kKCRmbl9jaCkKICAgIH0KICAgIHJldHVybiAkZm5fc2IuVG9TdHJpbmcoKS5UcmltKCkKfQoKIyBUaGUgZ3Vlc3QncyBrZXktdmFsdWUgaXRlbXMgYXMge0NvbnRhY3QsIEludHJpbnNpYywgR3Vlc3R9OiBuYW1lcyB0byBkYXRhLCBhdCBtb3N0IDY0IGl0ZW1zIGVhY2gsIGVhY2ggdmFsdWUgY3V0IGF0IDI1NgojIGNoYXJhY3RlcnMuIENvbnRhY3QgaXMgdHJ1ZSBvbmx5IHdoZW4gdGhlIEtleS1WYWx1ZSBQYWlyIEV4Y2hhbmdlIGludGVncmF0aW9uIHNlcnZpY2UgaXMgT0s7IG90aGVyd2lzZSBib3RoIGxpc3RzIGFyZSBlbXB0eS4KZnVuY3Rpb24gR2V0LUd1ZXN0S3ZwKCRmbl9WbSkgewogICAgJGZuX291dCA9IEB7IENvbnRhY3QgPSAkZmFsc2U7IEludHJpbnNpYyA9IEB7fTsgR3Vlc3QgPSBAe30gfQogICAgJGZuX3N2YyA9IEAoSHlwZXItVlxHZXQtVk1JbnRlZ3JhdGlvblNlcnZpY2UgLVZNICRmbl9WbSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLk5hbWUpIC1jZXEgJ0tleS1WYWx1ZSBQYWlyIEV4Y2hhbmdlJyB9KQogICAgaWYgKCRmbl9zdmMuQ291bnQgLW5lIDEgLW9yIChDb252ZXJ0VG8tRW51bVRleHQgJGZuX3N2Y1swXS5QcmltYXJ5T3BlcmF0aW9uYWxTdGF0dXMpIC1uZSAnb2snKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9ucyA9ICdyb290XHZpcnR1YWxpemF0aW9uXHYyJwogICAgJGZuX3dhbnQgPSAoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZCkKICAgICRmbl9jcyA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2UgJGZuX25zIC1DbGFzc05hbWUgTXN2bV9Db21wdXRlclN5c3RlbSB8IFdoZXJlLU9iamVjdCB7IChbc3RyaW5nXSRfLk5hbWUpLlRvTG93ZXJJbnZhcmlhbnQoKSAtY2VxICRmbl93YW50IH0pCiAgICBpZiAoJGZuX2NzLkNvdW50IC1uZSAxKSB7IHJldHVybiAkZm5fb3V0IH0KICAgICRmbl9rdnAgPSBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9jc1swXSAtUmVzdWx0Q2xhc3NOYW1lIE1zdm1fS3ZwRXhjaGFuZ2VDb21wb25lbnQpCiAgICBpZiAoJGZuX2t2cC5Db3VudCAtbHQgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fb3V0LkNvbnRhY3QgPSAkdHJ1ZQogICAgZm9yZWFjaCAoJGZuX3BhaXIgaW4gQChAKCdHdWVzdEludHJpbnNpY0V4Y2hhbmdlSXRlbXMnLCAnSW50cmluc2ljJyksIEAoJ0d1ZXN0RXhjaGFuZ2VJdGVtcycsICdHdWVzdCcpKSkgewogICAgICAgICRmbl9jb3VudCA9IDAKICAgICAgICBmb3JlYWNoICgkZm5feG1sIGluIEAoJGZuX2t2cFswXS4oJGZuX3BhaXJbMF0pKSkgewogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl94bWwgLW9yICRmbl9jb3VudCAtZ2UgNjQpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fY291bnQrKwogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX2QgPSBbeG1sXShbc3RyaW5nXSRmbl94bWwpCiAgICAgICAgICAgICAgICAkZm5fbiA9ICcnCiAgICAgICAgICAgICAgICAkZm5fdiA9ICcnCiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5fcHJvcCBpbiBAKCRmbl9kLklOU1RBTkNFLlBST1BFUlRZKSkgewogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnTmFtZScpIHsgJGZuX24gPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Byb3AuTkFNRSAtY2VxICdEYXRhJykgeyAkZm5fdiA9IFtzdHJpbmddJGZuX3Byb3AuSW5uZXJUZXh0IH0KICAgICAgICAgICAgICAgIH0KICAgICAgICAgICAgICAgIGlmICgkZm5fbiAtbmUgJycgLWFuZCAkZm5fbi5MZW5ndGggLWxlIDI1NSkgeyAkZm5fb3V0WyRmbl9wYWlyWzFdXVskZm5fbl0gPSAoQ29udmVydFRvLUd1ZXN0VGV4dCAkZm5fdiAyNTYpIH0KICAgICAgICAgICAgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fb3V0Cn0KCiMgd2luZG93cywgbGludXggb3IgdW5rbm93bjogYSBoaW50IGZyb20gdGhlIGd1ZXN0J3Mgb3duIE9TIG5hbWUsIG5vdGhpbmcgbW9yZS4gT3V0IG9mIGNvbnRhY3QsIGl0IGlzIHVua25vd24uCmZ1bmN0aW9uIEdldC1HdWVzdE9zSGludCgkZm5fS3ZwKSB7CiAgICBpZiAoLW5vdCAkZm5fS3ZwLkNvbnRhY3QpIHsgcmV0dXJuICd1bmtub3duJyB9CiAgICAkZm5fbmFtZSA9ICcnCiAgICBpZiAoJGZuX0t2cC5JbnRyaW5zaWMuQ29udGFpbnNLZXkoJ09TTmFtZScpKSB7ICRmbl9uYW1lID0gW3N0cmluZ10kZm5fS3ZwLkludHJpbnNpY1snT1NOYW1lJ10gfQogICAgaWYgKCRmbl9uYW1lLlN0YXJ0c1dpdGgoJ1dpbmRvd3MnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX0t2cC5JbnRyaW5zaWMuQ29udGFpbnNLZXkoJ1Byb2R1Y3RUeXBlJykpIHsgcmV0dXJuICd3aW5kb3dzJyB9CiAgICBpZiAoJGZuX25hbWUgLW5lICcnKSB7IHJldHVybiAnbGludXgnIH0KICAgIHJldHVybiAndW5rbm93bicKfQoKIyBUcnVzdCBiZXR3ZWVuIEh5cGVyLVYgaG9zdHMgKEFEUi0wMTE1IHNlY3Rpb25zIDIuMyBhbmQgMi40KS4gQSBncmFudCBhZGRzIGFub3RoZXIgaG9zdCdzIGNvbXB1dGVyIGFjY291bnQgdG8gdGhpcyBjb21wdXRlcidzCiMgSHlwZXItViBBZG1pbmlzdHJhdG9ycyBncm91cCBmb3Igc29tZSBob3VycywgYW5kIGEgU1lTVEVNIHRhc2sgdGFrZXMgaXQgb3V0IGFnYWluIHdoZW4gdGhlIHRpbWUgaXMgdXAuIEEgZ3JhbnQgaXMgb25lIHJlY29yZAojIHVuZGVyIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cSHlwZXJWXFRydXN0XDxncmFudElkPjsgYW4gZW5kZWQgb25lIGlzIGtlcHQgdW5kZXIgVHJ1c3RFbmRlZCBmb3IgMzAgZGF5cywgc28gdGhhdCB0aGUgc2VydmVyCiMgc2VlcyBpdCBlbmQuIEV2ZXJ5IHdyaXRlIGlzIHVuZGVyIEdsb2JhbFxFYXN5Uk1NLVRydXN0LiBPbmx5IGEgbWVtYmVyIEVhc3lSTU0gYWRkZWQgaXRzZWxmIGlzIGV2ZXIgcmVtb3ZlZC4KIyBDYWxsIHRoZXNlIHdpdGggcG9zaXRpb25hbCBhcmd1bWVudHMgb25seS4KCmZ1bmN0aW9uIEdldC1UcnVzdEdyb3VwU2lkIHsgcmV0dXJuICdTLTEtNS0zMi01NzgnIH0KCiMgVGhpcyBjb21wdXRlciBpbiBpdHMgZG9tYWluLiBBIGRvbWFpbiBjb250cm9sbGVyIGhhcyBubyBsb2NhbCBncm91cHM6IGEgbWVtYmVyIGFkZGVkIHRoZXJlIHdvdWxkIGJlIGFkZGVkIGZvciB0aGUgd2hvbGUgZG9tYWluLgpmdW5jdGlvbiBHZXQtVHJ1c3REb21haW4gewogICAgJGZuX2NzID0gR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfQ29tcHV0ZXJTeXN0ZW0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBtZW1iZXIgPSAoJGZuX2NzLlBhcnRPZkRvbWFpbiAtZXEgJHRydWUpCiAgICAgICAgY29udHJvbGxlciA9IChbaW50XShHZXQtUHJvcCAkZm5fY3MgJ0RvbWFpblJvbGUnKSAtZ2UgNCkKICAgICAgICBkb21haW4gPSAkKGlmICgkZm5fY3MuUGFydE9mRG9tYWluIC1lcSAkdHJ1ZSkgeyBbc3RyaW5nXSRmbl9jcy5Eb21haW4gfSBlbHNlIHsgJycgfSkKICAgICAgICBjb21wdXRlciA9IFtzdHJpbmddJGZuX2NzLk5hbWUKICAgIH0KfQoKIyBUaGUgY29tcHV0ZXIgYWNjb3VudCBvZiBhIG5hbWUgaW4gdGhpcyBjb21wdXRlcidzIG93biBkb21haW4sIGFza2VkIG9mIEFjdGl2ZSBEaXJlY3Rvcnk6ICRudWxsIHdoZW4gdGhlcmUgaXMgbm9uZS4gSXQgdGhyb3dzCiMgd2hlbiB0aGUgZGlyZWN0b3J5IGNhbm5vdCBiZSBhc2tlZC4gVGhlIG5hbWUgaXMgY2hlY2tlZCBiZWZvcmUgaXQgZ29lcyBpbnRvIHRoZSBzZWFyY2guCmZ1bmN0aW9uIEZpbmQtVHJ1c3RDb21wdXRlcihbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX05hbWUgLW5vdG1hdGNoICdeW0EtWmEtejAtOV8tXXsxLDE1fSQnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2VhcmNoID0gTmV3LU9iamVjdCBTeXN0ZW0uRGlyZWN0b3J5U2VydmljZXMuRGlyZWN0b3J5U2VhcmNoZXIKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYXJjaC5GaWx0ZXIgPSAnKCYob2JqZWN0Q2F0ZWdvcnk9Y29tcHV0ZXIpKHNBTUFjY291bnROYW1lPScgKyAkZm5fTmFtZSArICckKSknCiAgICAgICAgJG51bGwgPSAkZm5fc2VhcmNoLlByb3BlcnRpZXNUb0xvYWQuQWRkKCdvYmplY3RzaWQnKQogICAgICAgICRmbl9oaXQgPSAkZm5fc2VhcmNoLkZpbmRPbmUoKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2hpdCkgeyByZXR1cm4gJG51bGwgfQogICAgICAgICRmbl9zaWQgPSBbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdOjpuZXcoW2J5dGVbXV0kZm5faGl0LlByb3BlcnRpZXNbJ29iamVjdHNpZCddWzBdLCAwKQogICAgICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgc2lkID0gJGZuX3NpZC5WYWx1ZSB9CiAgICB9IGZpbmFsbHkgeyAkZm5fc2VhcmNoLkRpc3Bvc2UoKSB9Cn0KCiMgV2hldGhlciB0aGUgYWNjb3VudCBhIHBlZXIgcmVwb3J0ZWQgaXMgcmVhbGx5IHRoYXQgY29tcHV0ZXIncyBhY2NvdW50IGluIHRoaXMgZG9tYWluICgiU0lEIHZlcmlmaWVkIGluIEFEIikuIFJlZnVzZXMsIGVsc2UgcmV0dXJucy4KZnVuY3Rpb24gQXNzZXJ0LVRydXN0UGVlcigkZm5fUGVlcikgewogICAgJGZuX2RvbWFpbiA9IEdldC1UcnVzdERvbWFpbgogICAgaWYgKC1ub3QgJGZuX2RvbWFpbi5tZW1iZXIpIHsgU3RvcC1XaXRoICd0cnVzdF9ub3RfZG9tYWluJyAnVGhpcyBjb21wdXRlciBpcyBub3QgYSBtZW1iZXIgb2YgYW4gQWN0aXZlIERpcmVjdG9yeSBkb21haW4uIFRydXN0IGJldHdlZW4gSHlwZXItViBob3N0cyBuZWVkcyBvbmUuJyB9CiAgICBpZiAoJGZuX2RvbWFpbi5jb250cm9sbGVyKSB7IFN0b3AtV2l0aCAndHJ1c3RfZG9tYWluX2NvbnRyb2xsZXInICdUaGlzIGNvbXB1dGVyIGlzIGEgZG9tYWluIGNvbnRyb2xsZXIsIHdoZXJlIHRoZSBncm91cCBpcyBzaGFyZWQgYnkgdGhlIHdob2xlIGRvbWFpbi4gRWFzeVJNTSBkb2VzIG5vdCBncmFudCB0cnVzdCBvbiBpdC4nIH0KICAgICRmbl9uYW1lID0gR2V0LVRleHQgJGZuX1BlZXIgJ25hbWUnCiAgICBpZiAoLW5vdCAoR2V0LVRleHQgJGZuX1BlZXIgJ2RvbWFpbicpLkVxdWFscygkZm5fZG9tYWluLmRvbWFpbiwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgU3RvcC1XaXRoICdub3Rfc2FtZV9kb21haW4nICdUaGUgdHdvIGhvc3RzIGFyZSBub3QgaW4gdGhlIHNhbWUgQWN0aXZlIERpcmVjdG9yeSBkb21haW4uJyB9CiAgICBpZiAoJGZuX25hbWUuRXF1YWxzKCRmbl9kb21haW4uY29tcHV0ZXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdBIGNvbXB1dGVyIGNhbm5vdCBiZSB0cnVzdGVkIGJ5IGl0c2VsZi4nIH0KICAgICRmbl9mb3VuZCA9ICRudWxsCiAgICB0cnkgeyAkZm5fZm91bmQgPSBGaW5kLVRydXN0Q29tcHV0ZXIgJGZuX25hbWUgfSBjYXRjaCB7IFN0b3AtV2l0aCAndHJ1c3RfYWRfdW5yZWFkYWJsZScgJ0FjdGl2ZSBEaXJlY3RvcnkgY291bGQgbm90IGJlIGFza2VkIGZvciB0aGUgb3RoZXIgY29tcHV0ZXInJ3MgYWNjb3VudC4gQ2hlY2sgdGhhdCB0aGlzIGNvbXB1dGVyIHJlYWNoZXMgYSBkb21haW4gY29udHJvbGxlci4nIH0KICAgIGlmICgkbnVsbCAtZXEgJGZuX2ZvdW5kIC1vciAtbm90IChbc3RyaW5nXSRmbl9mb3VuZC5zaWQpLkVxdWFscygoR2V0LVRleHQgJGZuX1BlZXIgJ3NpZCcpLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgewogICAgICAgIFN0b3AtV2l0aCAndHJ1c3Rfc2lkX21pc21hdGNoJyAnQWN0aXZlIERpcmVjdG9yeScncyBhY2NvdW50IGZvciB0aGUgb3RoZXIgY29tcHV0ZXIgaXMgbm90IHRoZSBvbmUgdGhhdCBjb21wdXRlciByZXBvcnRlZC4gTm90aGluZyB3YXMgY2hhbmdlZC4nCiAgICB9Cn0KCiMgVGhlIG1lbWJlcnMgb2YgSHlwZXItViBBZG1pbmlzdHJhdG9ycywgYXMge3NpZCwgbmFtZX0uIFJlYWQgdGhyb3VnaCBBRFNJLCB3aGljaCBhbHNvIGxpc3RzIGEgbWVtYmVyIHdob3NlIGFjY291bnQgaXMgZ29uZS4KZnVuY3Rpb24gR2V0LVRydXN0TWVtYmVycyB7CiAgICAkZm5fc2lkID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllciAoR2V0LVRydXN0R3JvdXBTaWQpCiAgICAkZm5fZ3JvdXAgPSAoJGZuX3NpZC5UcmFuc2xhdGUoW1N5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuTlRBY2NvdW50XSkuVmFsdWUgLXNwbGl0ICdcXCcpWy0xXQogICAgJGZuX2Fkc2kgPSBbQURTSV0oJ1dpbk5UOi8vLi8nICsgJGZuX2dyb3VwICsgJyxncm91cCcpCiAgICBmb3JlYWNoICgkZm5fbSBpbiBAKCRmbl9hZHNpLnBzYmFzZS5JbnZva2UoJ01lbWJlcnMnKSkpIHsKICAgICAgICAkZm5fYnl0ZXMgPSBbYnl0ZVtdXSRmbl9tLkdldFR5cGUoKS5JbnZva2VNZW1iZXIoJ29iamVjdFNpZCcsICdHZXRQcm9wZXJ0eScsICRudWxsLCAkZm5fbSwgJG51bGwpCiAgICAgICAgJGZuX29uZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgKCRmbl9ieXRlcywgMCkKICAgICAgICAkZm5fbmFtZSA9ICcnCiAgICAgICAgdHJ5IHsgJGZuX25hbWUgPSAkZm5fb25lLlRyYW5zbGF0ZShbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5OVEFjY291bnRdKS5WYWx1ZSB9IGNhdGNoIHsgJGZuX25hbWUgPSAnJyB9CiAgICAgICAgW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHNpZCA9ICRmbl9vbmUuVmFsdWU7IG5hbWUgPSAkZm5fbmFtZSB9CiAgICB9Cn0KZnVuY3Rpb24gVGVzdC1UcnVzdE1lbWJlcihbc3RyaW5nXSRmbl9TaWQpIHsKICAgIHJldHVybiAoQChHZXQtVHJ1c3RNZW1iZXJzIHwgV2hlcmUtT2JqZWN0IHsgJF8uc2lkIC1lcSAkZm5fU2lkIH0pLkNvdW50IC1ndCAwKQp9CgpmdW5jdGlvbiBMb2NrLVRydXN0IHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ1RydXN0JykgfQpmdW5jdGlvbiBVbmxvY2stVHJ1c3QoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CmZ1bmN0aW9uIEluaXRpYWxpemUtVHJ1c3RSZWdpc3RyeSB7CiAgICBJbml0aWFsaXplLU9wUmVnaXN0cnkKICAgIE5ldy1PcFN1YktleSAnVHJ1c3QnCiAgICBOZXctT3BTdWJLZXkgJ1RydXN0RW5kZWQnCn0KZnVuY3Rpb24gUmVhZC1UcnVzdChbc3RyaW5nXSRmbl9JZCkgeyByZXR1cm4gKFJlYWQtT3BKc29uICgnVHJ1c3RcJyArICRmbl9JZCkgJ2dyYW50JykgfQpmdW5jdGlvbiBXcml0ZS1UcnVzdCgkZm5fRykgewogICAgTmV3LU9wU3ViS2V5ICgnVHJ1c3RcJyArIFtzdHJpbmddJGZuX0cuZ3JhbnRJZCkKICAgIFNldC1PcFZhbHVlICgnVHJ1c3RcJyArIFtzdHJpbmddJGZuX0cuZ3JhbnRJZCkgJ2dyYW50JyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9HIC1Db21wcmVzcyAtRGVwdGggNSkKfQpmdW5jdGlvbiBHZXQtVHJ1c3RHcmFudHMgewogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RydXN0JykpIHsKICAgICAgICAkZm5fZyA9IFJlYWQtVHJ1c3QgJGZuX2lkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZykgeyAkZm5fZyB9CiAgICB9Cn0KIyBHcmFudHMgdGhhdCBhcmUgb3ZlciwgbmV3ZXN0IGZpcnN0OyB0aG9zZSBvbGRlciB0aGFuIDMwIGRheXMgYXJlIHJlbW92ZWQgd2hlbiAkZm5fUHJ1bmUgaXMgc2V0IChvbmx5IGEgY2hhbmdlIGRvZXMgdGhhdCkuCmZ1bmN0aW9uIEdldC1UcnVzdEVuZGVkKFtib29sXSRmbl9QcnVuZSkgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUcnVzdEVuZGVkJykpIHsKICAgICAgICAkZm5fZyA9IFJlYWQtT3BKc29uICgnVHJ1c3RFbmRlZFwnICsgJGZuX2lkKSAnZ3JhbnQnCiAgICAgICAgJGZuX2F0ID0gQ29udmVydFRvLVV0Y1RpbWUgKEdldC1Qcm9wICRmbl9nICdlbmRlZEF0JykKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9hdCAtb3IgKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9hdCkuVG90YWxEYXlzIC1ndCAzMCkgewogICAgICAgICAgICBpZiAoJGZuX1BydW5lKSB7IFJlbW92ZS1PcFN1YktleSAoJ1RydXN0RW5kZWRcJyArICRmbl9pZCkgfQogICAgICAgICAgICBjb250aW51ZQogICAgICAgIH0KICAgICAgICAkZm5fcm93cyArPSAkZm5fZwogICAgfQogICAgcmV0dXJuIEAoJGZuX3Jvd3MgfCBTb3J0LU9iamVjdCAtUHJvcGVydHkgZW5kZWRBdCAtRGVzY2VuZGluZyB8IFNlbGVjdC1PYmplY3QgLUZpcnN0IDIwKQp9CgpmdW5jdGlvbiBHZXQtVHJ1c3RUYXNrTmFtZShbc3RyaW5nXSRmbl9JZCkgeyByZXR1cm4gKCdFYXN5Uk1NIEh5cGVyLVYgdHJ1c3QgJyArICRmbl9JZC5TdWJzdHJpbmcoMCwgOCkpIH0KZnVuY3Rpb24gR2V0LVRydXN0RmlsZU5hbWUoW3N0cmluZ10kZm5fU2hhKSB7IHJldHVybiAoJ3RydXN0LWV4cGlyeS0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpIH0KCiMgVGhlIGV4cGlyeSB0YXNrOiBhdCB0aGUgZGVhZGxpbmUsIHRoZW4gZXZlcnkgMTUgbWludXRlcyAod2hpbGUgYSBob2xkIGRlZmVycyBpdCksIGFuZCBhdCBldmVyeSBzdGFydCBvZiB0aGUgY29tcHV0ZXIuIFRoZQojIHJ1bm5lciBpcyBwaW5uZWQgYnkgaXRzIFNIQS0yNTYgaW4gdGhlIHRhc2sncyBjb21tYW5kLCBhcyBldmVyeSBFYXN5Uk1NIHRhc2sncyBpcy4gUmVnaXN0ZXJpbmcgYWdhaW4gcmVwbGFjZXMgaXQgYXQgb25jZS4KZnVuY3Rpb24gUmVnaXN0ZXItVHJ1c3RUYXNrKFtzdHJpbmddJGZuX0lkLCBbZGF0ZXRpbWVdJGZuX0F0LCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEpIHsKICAgICRmbl9zdGF0ZSA9IEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ1RydXN0JwogICAgaWYgKCRmbl9zdGF0ZSAtZXEgJ21pc3NpbmcnKSB7IE5ldy1Ib3N0UnVuRm9sZGVyICdUcnVzdCc7ICRmbl9zdGF0ZSA9IEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ1RydXN0JyB9CiAgICBpZiAoJGZuX3N0YXRlIC1uZSAnb2snKSB7IHRocm93ICd0aGUgZm9sZGVyIG9mIHRoZSBleHBpcnkgc2NyaXB0IGhhcyBhbiBhY2Nlc3MgbGlzdCBFYXN5Uk1NIGRpZCBub3Qgc2V0JyB9CiAgICBpZiAoKEdldC1TaGEyNTZUZXh0ICRmbl9SdW5UZXh0KSAtbmUgJGZuX1J1blNoYSkgeyB0aHJvdyAndGhlIGV4cGlyeSBzY3JpcHQgaXMgbm90IHRoZSBvbmUgdGhlIHNlcnZlciBwaW5uZWQnIH0KICAgICRmbl9maWxlID0gR2V0LVRydXN0RmlsZU5hbWUgJGZuX1J1blNoYQogICAgV3JpdGUtSG9zdFJ1bkZpbGUgJ1RydXN0JyAkZm5fZmlsZSAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhCiAgICAkZm5fY21kID0gR2V0LUhvc3RSdW5Db21tYW5kIChHZXQtSG9zdFJ1bkZvbGRlciAnVHJ1c3QnKSAkZm5fZmlsZSAkZm5fUnVuU2hhICgnflRydXN0R3JhbnRJZD0nJycgKyAkZm5fSWQgKyAnJyc7JykgJ1RydXN0UnVuU2hhJwogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAoR2V0LVRhc2tBcmd1bWVudHMgJGZuX2NtZCkKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKE5ldy1UaW1lU3BhbiAtTWludXRlcyAxMCkgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtU3RhcnRXaGVuQXZhaWxhYmxlCiAgICAkZm5fYXRTdGFydCA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwCiAgICAkZm5fZHVlID0gTmV3LVNjaGVkdWxlZFRhc2tUcmlnZ2VyIC1PbmNlIC1BdCAkZm5fQXQuVG9Mb2NhbFRpbWUoKSAtUmVwZXRpdGlvbkludGVydmFsIChOZXctVGltZVNwYW4gLU1pbnV0ZXMgMTUpIC1SZXBldGl0aW9uRHVyYXRpb24gKE5ldy1UaW1lU3BhbiAtRGF5cyAzNjUwKQogICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVRydXN0VGFza05hbWUgJGZuX0lkKSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLVRyaWdnZXIgQCgkZm5fYXRTdGFydCwgJGZuX2R1ZSkgLUZvcmNlCn0KIyBSZW1vdmVzIHRoZSBncmFudCdzIHRhc2ssIGFuZCB0aGUgZXhwaXJ5IGZpbGVzIGFuZCBmb2xkZXIgd2hlbiBubyBncmFudCBpcyBsZWZ0LgpmdW5jdGlvbiBSZW1vdmUtVHJ1c3RUYXNrKFtzdHJpbmddJGZuX0lkKSB7CiAgICBpZiAoQChHZXQtT3BTdWJLZXlOYW1lcyAnVHJ1c3QnKS5Db3VudCAtZXEgMCkgewogICAgICAgICRmbl9mb2xkZXIgPSBHZXQtSG9zdFJ1bkZvbGRlciAnVHJ1c3QnCiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fZm9sZGVyIC1GaWxlIC1GaWx0ZXIgJ3RydXN0LWV4cGlyeS0qLnBzMScgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRudWxsID0gUmVtb3ZlLUhvc3RSdW5GaWxlICdUcnVzdCcgJGZuX2YuRnVsbE5hbWUgfQogICAgICAgICRudWxsID0gUmVtb3ZlLUhvc3RSdW5GaWxlICdUcnVzdCcgJGZuX2ZvbGRlcgogICAgfQogICAgdHJ5IHsgVW5yZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVRydXN0VGFza05hbWUgJGZuX0lkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgVGhlIGRyeSBydW46IHRoZSB0YXNrIGlzIHN0YXJ0ZWQgb25jZSBhbmQgbXVzdCByZWNvcmQgdGhhdCBpdCByYW4sIHJlYWQgdGhlIGdyYW50IGFuZCByZWFkIHRoZSBncm91cC4gVGhlIGNhbGxlciBkb2VzIG5vdAojIGhvbGQgdGhlIHRydXN0IGxvY2ssIG9yIHRoZSB0YXNrIGNvdWxkIG5vdCB0YWtlIGl0LgpmdW5jdGlvbiBUZXN0LVRydXN0VGFza1J1bnMoW3N0cmluZ10kZm5fSWQpIHsKICAgIHRyeSB7IFN0YXJ0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtVHJ1c3RUYXNrTmFtZSAkZm5fSWQpIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDQ1KQogICAgd2hpbGUgKFtkYXRldGltZV06OlV0Y05vdyAtbHQgJGZuX3VudGlsKSB7CiAgICAgICAgJGZuX2cgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9nID0gUmVhZC1UcnVzdCAkZm5fSWQgfSBjYXRjaCB7ICRmbl9nID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRmbl9nICdwcm9iZWRBdCcpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyA1MDAKICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQoKIyBUYWtlcyB0aGUgZ3JhbnQncyBtZW1iZXIgb3V0IChvbmx5IG9uZSBFYXN5Uk1NIGFkZGVkKSwga2VlcHMgdGhlIGdyYW50IGFzIGVuZGVkIGFuZCByZW1vdmVzIGl0cyB0YXNrLiAkZm5fSG93IGlzIGV4cGlyZWQgb3IKIyByZXZva2VkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSB0cnVzdCBsb2NrLiBSZXR1cm5zICcnIG9yIHdoeSB0aGUgbWVtYmVyIGNvdWxkIG5vdCBiZSByZW1vdmVkICh0aGUgZ3JhbnQgdGhlbiBzdGF5cykuCmZ1bmN0aW9uIFJlbW92ZS1UcnVzdEdyYW50KCRmbl9HLCBbc3RyaW5nXSRmbl9Ib3cpIHsKICAgICRmbl9yZW1vdmVkID0gJGZhbHNlCiAgICBpZiAoKEdldC1Qcm9wICRmbl9HICdhZGRlZCcpIC1lcSAkdHJ1ZSkgewogICAgICAgICRmbl9zaWQgPSBbc3RyaW5nXSRmbl9HLnBlZXJTaWQKICAgICAgICAkZm5fd2h5ID0gJycKICAgICAgICBpZiAoVGVzdC1UcnVzdE1lbWJlciAkZm5fc2lkKSB7CiAgICAgICAgICAgIHRyeSB7IFJlbW92ZS1Mb2NhbEdyb3VwTWVtYmVyIC1TSUQgKEdldC1UcnVzdEdyb3VwU2lkKSAtTWVtYmVyICRmbl9zaWQgLUVycm9yQWN0aW9uIFN0b3A7ICRmbl9yZW1vdmVkID0gJHRydWUgfSBjYXRjaCB7ICRmbl93aHkgPSBbc3RyaW5nXSRfLkV4Y2VwdGlvbi5NZXNzYWdlIH0KICAgICAgICAgICAgaWYgKFRlc3QtVHJ1c3RNZW1iZXIgJGZuX3NpZCkgewogICAgICAgICAgICAgICAgaWYgKCRmbl93aHkgLWVxICcnKSB7ICRmbl93aHkgPSAndGhlIGFjY291bnQgaXMgc3RpbGwgYSBtZW1iZXInIH0KICAgICAgICAgICAgICAgIFNldC1Qcm9wICRmbl9HICdsYXN0RXJyb3InICRmbl93aHkKICAgICAgICAgICAgICAgIFdyaXRlLVRydXN0ICRmbl9HCiAgICAgICAgICAgICAgICByZXR1cm4gJGZuX3doeQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2lkID0gW3N0cmluZ10kZm5fRy5ncmFudElkCiAgICBTZXQtUHJvcCAkZm5fRyAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgU2V0LVByb3AgJGZuX0cgJ2hvdycgJGZuX0hvdwogICAgU2V0LVByb3AgJGZuX0cgJ3JlbW92ZWRNZW1iZXInICRmbl9yZW1vdmVkCiAgICBTZXQtUHJvcCAkZm5fRyAnbGFzdEVycm9yJyAkbnVsbAogICAgTmV3LU9wU3ViS2V5ICgnVHJ1c3RFbmRlZFwnICsgJGZuX2lkKQogICAgU2V0LU9wVmFsdWUgKCdUcnVzdEVuZGVkXCcgKyAkZm5faWQpICdncmFudCcgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRyAtQ29tcHJlc3MgLURlcHRoIDUpCiAgICBSZW1vdmUtT3BTdWJLZXkgKCdUcnVzdFwnICsgJGZuX2lkKQogICAgUmVtb3ZlLVRydXN0VGFzayAkZm5faWQKICAgIHJldHVybiAnJwp9CgojIFRoZSBleHBpcnkgdGFzaydzIHdob2xlIHdvcmsuIEEgbGl2ZSBIeXBlci1WIGhvbGQgZGVmZXJzIGl0LCBzbyB0aGF0IGEgdHJ1c3QgbmV2ZXIgZW5kcyBpbiB0aGUgbWlkZGxlIG9mIGEgbW92ZTsgdGhlIGhvbGQgaXMKIyByZWFkIGFuZCB0aGUgbWVtYmVyIHJlbW92ZWQgdW5kZXIgdGhlIGpvdXJuYWwncyBtdXRleCwgc28gdGhhdCBubyBvcGVyYXRpb24gc3RhcnRzIGJldHdlZW4gdGhlIHR3by4KZnVuY3Rpb24gSW52b2tlLVRydXN0RXhwaXJ5KFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fbXggPSBMb2NrLVRydXN0CiAgICB0cnkgewogICAgICAgICRmbl9nID0gUmVhZC1UcnVzdCAkZm5fSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9nKSB7IFJlbW92ZS1UcnVzdFRhc2sgJGZuX0lkOyByZXR1cm4gfQogICAgICAgIGlmICgkbnVsbCAtZXEgKEdldC1Qcm9wICRmbl9nICdwcm9iZWRBdCcpKSB7CiAgICAgICAgICAgICRudWxsID0gQChHZXQtVHJ1c3RNZW1iZXJzKQogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZyAncHJvYmVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICAgICAgV3JpdGUtVHJ1c3QgJGZuX2cKICAgICAgICB9CiAgICAgICAgJGZuX2VuZCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9nLmV4cGlyZXNBdAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2VuZCAtYW5kIFtkYXRldGltZV06OlV0Y05vdyAtbHQgJGZuX2VuZCkgeyByZXR1cm4gfQogICAgICAgICRmbl9qb3VybmFsID0gTG9jay1PcEpvdXJuYWwKICAgICAgICB0cnkgewogICAgICAgICAgICBpZiAoVGVzdC1Ib3N0SG9sZCkgewogICAgICAgICAgICAgICAgU2V0LVByb3AgJGZuX2cgJ2RlZmVycmVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICAgICAgICAgIFdyaXRlLVRydXN0ICRmbl9nCiAgICAgICAgICAgICAgICByZXR1cm4KICAgICAgICAgICAgfQogICAgICAgICAgICAkbnVsbCA9IFJlbW92ZS1UcnVzdEdyYW50ICRmbl9nICdleHBpcmVkJwogICAgICAgIH0gZmluYWxseSB7IFVubG9jay1PcEpvdXJuYWwgJGZuX2pvdXJuYWwgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLVRydXN0ICRmbl9teCB9Cn0KCiMgQWRkcyB0aGUgcGVlciBmb3IgJGZuX0hvdXJzIGhvdXJzLCBvciBleHRlbmRzIHRoZSBsaXZlIGdyYW50IG9mIHRoZSBzYW1lIGFjY291bnQuIFRoZSByZWNvcmQgaXMgd3JpdHRlbiBmaXJzdCwgdGhlIGV4cGlyeSBpcyBhcm1lZAojIGFuZCBwcm92ZW4gYnkgYSBkcnkgcnVuLCBhbmQgb25seSB0aGVuIGlzIHRoZSBtZW1iZXIgYWRkZWQ6IGEgbWVtYmVyIGlzIG5ldmVyIGFkZGVkIHRoYXQgbm90aGluZyB3b3VsZCB0YWtlIG91dCBhZ2Fpbi4KZnVuY3Rpb24gQWRkLVRydXN0R3JhbnQoW3N0cmluZ10kZm5fUGVlclNpZCwgW3N0cmluZ10kZm5fUGVlck5hbWUsIFtzdHJpbmddJGZuX1BlZXJEZXZpY2VJZCwgW3N0cmluZ10kZm5fR3JhbnRJZCwgW2ludF0kZm5fSG91cnMsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSkgewogICAgJGZuX3BvbGljeSA9ICcnCiAgICB0cnkgeyAkZm5fcG9saWN5ID0gKEdldC1FeGVjdXRpb25Qb2xpY3kgLVNjb3BlIE1hY2hpbmVQb2xpY3kpLlRvU3RyaW5nKCkgfSBjYXRjaCB7ICRmbl9wb2xpY3kgPSAnJyB9CiAgICBpZiAoJGZuX3BvbGljeSAtZXEgJ0FsbFNpZ25lZCcpIHsgU3RvcC1XaXRoICd0cnVzdF91bmF2YWlsYWJsZScgJ0EgcG9saWN5IG9uIHRoaXMgY29tcHV0ZXIgYWxsb3dzIHNpZ25lZCBzY3JpcHRzIG9ubHksIHNvIHRoZSB0cnVzdCBjb3VsZCBub3QgYmUgZW5kZWQgYnkgaXRzZWxmLiBOb3RoaW5nIHdhcyBjaGFuZ2VkLicgfQogICAgJGZuX214ID0gTG9jay1UcnVzdAogICAgdHJ5IHsKICAgICAgICBJbml0aWFsaXplLVRydXN0UmVnaXN0cnkKICAgICAgICAkbnVsbCA9IEdldC1UcnVzdEVuZGVkICR0cnVlCiAgICAgICAgJGZuX29sZCA9IEAoR2V0LVRydXN0R3JhbnRzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5wZWVyU2lkIC1lcSAkZm5fUGVlclNpZCB9KSB8IFNlbGVjdC1PYmplY3QgLUZpcnN0IDEKICAgICAgICAkZm5fZW5kID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZEhvdXJzKCRmbl9Ib3VycykKICAgICAgICAkZm5fYmVmb3JlID0gJG51bGwKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9vbGQpIHsKICAgICAgICAgICAgJGZuX2JlZm9yZSA9IENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fb2xkIC1Db21wcmVzcyAtRGVwdGggNQogICAgICAgICAgICAkZm5fZyA9ICRmbl9vbGQKICAgICAgICAgICAgJGZuX3dhcyA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9nLmV4cGlyZXNBdAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl93YXMgLWFuZCAkZm5fd2FzIC1ndCAkZm5fZW5kKSB7ICRmbl9lbmQgPSAkZm5fd2FzIH0KICAgICAgICAgICAgU2V0LVByb3AgJGZuX2cgJ2V4cGlyZXNBdCcgKENvbnZlcnRUby1UaW1lVGV4dCAkZm5fZW5kKQogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZyAncHJvYmVkQXQnICRudWxsCiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9nICdkZWZlcnJlZEF0JyAkbnVsbAogICAgICAgIH0gZWxzZSB7CiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgKFJlYWQtVHJ1c3QgJGZuX0dyYW50SWQpKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGlzIGdyYW50IHdhcyBhbHJlYWR5IHJlcXVlc3RlZCBmb3IgYW5vdGhlciBjb21wdXRlci4nIH0KICAgICAgICAgICAgJGZuX2cgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgICAgIGdyYW50SWQgPSAkZm5fR3JhbnRJZAogICAgICAgICAgICAgICAgcGVlckRldmljZUlkID0gJGZuX1BlZXJEZXZpY2VJZAogICAgICAgICAgICAgICAgcGVlck5hbWUgPSAkZm5fUGVlck5hbWUKICAgICAgICAgICAgICAgIHBlZXJTaWQgPSAkZm5fUGVlclNpZAogICAgICAgICAgICAgICAgY3JlYXRlZEF0ID0gKEdldC1Ob3dUZXh0KQogICAgICAgICAgICAgICAgZXhwaXJlc0F0ID0gKENvbnZlcnRUby1UaW1lVGV4dCAkZm5fZW5kKQogICAgICAgICAgICAgICAgYWRkZWQgPSAoLW5vdCAoVGVzdC1UcnVzdE1lbWJlciAkZm5fUGVlclNpZCkpCiAgICAgICAgICAgICAgICBwcm9iZWRBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBkZWZlcnJlZEF0ID0gJG51bGwKICAgICAgICAgICAgICAgIGxhc3RFcnJvciA9ICRudWxsCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgV3JpdGUtVHJ1c3QgJGZuX2cKICAgIH0gZmluYWxseSB7IFVubG9jay1UcnVzdCAkZm5fbXggfQogICAgJGZuX2lkID0gW3N0cmluZ10kZm5fZy5ncmFudElkCiAgICAkZm5fd2h5ID0gJycKICAgIHRyeSB7IFJlZ2lzdGVyLVRydXN0VGFzayAkZm5faWQgJGZuX2VuZCAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhIH0gY2F0Y2ggeyAkZm5fd2h5ID0gW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSB9CiAgICBpZiAoJGZuX3doeSAtZXEgJycgLWFuZCAtbm90IChUZXN0LVRydXN0VGFza1J1bnMgJGZuX2lkKSkgeyAkZm5fd2h5ID0gJ2l0cyB0ZXN0IHJ1biBkaWQgbm90IGFuc3dlcicgfQogICAgaWYgKCRmbl93aHkgLWVxICcnKSB7CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtVHJ1c3RNZW1iZXIgJGZuX1BlZXJTaWQpKSB7IEFkZC1Mb2NhbEdyb3VwTWVtYmVyIC1TSUQgKEdldC1UcnVzdEdyb3VwU2lkKSAtTWVtYmVyICRmbl9QZWVyU2lkIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICAgICB9IGNhdGNoIHsgJGZuX3doeSA9ICd0aGUgYWNjb3VudCBjb3VsZCBub3QgYmUgYWRkZWQ6ICcgKyAkXy5FeGNlcHRpb24uTWVzc2FnZSB9CiAgICB9CiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsKICAgICAgICAkZm5fbXggPSBMb2NrLVRydXN0CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgIyBBbiBleHRlbnNpb24gdGhhdCBmYWlsZWQgbGVhdmVzIHRoZSBncmFudCBhcyBpdCB3YXM7IGEgbmV3IGdyYW50IGxlYXZlcyBub3RoaW5nLgogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9iZWZvcmUpIHsKICAgICAgICAgICAgICAgICRmbl93YXMgPSBDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAkZm5fYmVmb3JlCiAgICAgICAgICAgICAgICBXcml0ZS1UcnVzdCAkZm5fd2FzCiAgICAgICAgICAgICAgICB0cnkgeyBSZWdpc3Rlci1UcnVzdFRhc2sgJGZuX2lkIChDb252ZXJ0VG8tVXRjVGltZSAkZm5fd2FzLmV4cGlyZXNBdCkgJGZuX1J1blRleHQgJGZuX1J1blNoYSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIH0gZWxzZSB7CiAgICAgICAgICAgICAgICBSZW1vdmUtT3BTdWJLZXkgKCdUcnVzdFwnICsgJGZuX2lkKQogICAgICAgICAgICAgICAgUmVtb3ZlLVRydXN0VGFzayAkZm5faWQKICAgICAgICAgICAgfQogICAgICAgIH0gZmluYWxseSB7IFVubG9jay1UcnVzdCAkZm5fbXggfQogICAgICAgIFN0b3AtV2l0aCAndHJ1c3RfdW5hdmFpbGFibGUnICgnVGhlIHRydXN0IGNvdWxkIG5vdCBiZSBzZXQgdXAgc28gdGhhdCBpdCBlbmRzIGJ5IGl0c2VsZiAoJyArICRmbl93aHkgKyAnKSwgc28gbm90aGluZyB3YXMgY2hhbmdlZC4nKQogICAgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgZG9uZSA9ICR0cnVlCiAgICAgICAgZ3JhbnRJZCA9ICRmbl9pZAogICAgICAgIHBlZXJOYW1lID0gJGZuX1BlZXJOYW1lCiAgICAgICAgcGVlclNpZCA9ICRmbl9QZWVyU2lkCiAgICAgICAgZXhwaXJlc0F0ID0gKENvbnZlcnRUby1UaW1lVGV4dCAkZm5fZW5kKQogICAgICAgIGFkZGVkID0gKChHZXQtUHJvcCAkZm5fZyAnYWRkZWQnKSAtZXEgJHRydWUpCiAgICAgICAgZXh0ZW5kZWQgPSAoJG51bGwgLW5lICRmbl9iZWZvcmUpCiAgICB9Cn0KCiMgRW5kcyBhIGdyYW50IG5vdy4gVGhlIGdyYW50IG11c3QgYmUgdGhlIG5hbWVkIGNvbXB1dGVyJ3M6IHRoZSBzZXJ2ZXIgY2hlY2tlZCB0aGF0IG5vIG1vdmUgYmV0d2VlbiB0aGUgdHdvIGlzIG9wZW4uCmZ1bmN0aW9uIEludm9rZS1UcnVzdFJldm9rZShbc3RyaW5nXSRmbl9HcmFudElkLCBbc3RyaW5nXSRmbl9QZWVyRGV2aWNlSWQpIHsKICAgICRmbl9teCA9IExvY2stVHJ1c3QKICAgIHRyeSB7CiAgICAgICAgJGZuX2cgPSBSZWFkLVRydXN0ICRmbl9HcmFudElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZyAtb3IgW3N0cmluZ10kZm5fZy5wZWVyRGV2aWNlSWQgLW5lICRmbl9QZWVyRGV2aWNlSWQpIHsgU3RvcC1XaXRoICd0cnVzdF9nb25lJyAnVGhhdCB0cnVzdCBpcyBub3QgdGhlcmUgYW55IG1vcmUuIEl0IG1heSBoYXZlIGVuZGVkLicgfQogICAgICAgICRmbl93aHkgPSBSZW1vdmUtVHJ1c3RHcmFudCAkZm5fZyAncmV2b2tlZCcKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgYWNjb3VudCBjb3VsZCBub3QgYmUgcmVtb3ZlZCBmcm9tIEh5cGVyLVYgQWRtaW5pc3RyYXRvcnM6ICcgKyAkZm5fd2h5KSB9CiAgICAgICAgcmV0dXJuIFtvcmRlcmVkXUB7IGRvbmUgPSAkdHJ1ZTsgZ3JhbnRJZCA9ICRmbl9HcmFudElkOyBwZWVyTmFtZSA9IFtzdHJpbmddJGZuX2cucGVlck5hbWU7IHBlZXJTaWQgPSBbc3RyaW5nXSRmbl9nLnBlZXJTaWQ7IHJlbW92ZWQgPSAoKEdldC1Qcm9wICRmbl9nICdyZW1vdmVkTWVtYmVyJykgLWVxICR0cnVlKSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stVHJ1c3QgJGZuX214IH0KfQoKIyAtLS0tIG1pZ3JhdGlvbiBzZXR0aW5ncyAoc2VjdGlvbiAyLjQpIC0tLS0KZnVuY3Rpb24gR2V0LU1pZ3JhdGlvblJ1bGVOYW1lcyB7IHJldHVybiBAKCdGUFMtU01CLUluLVRDUCcsICdWSVJULU1JR0wtSW4tVENQLU5vU2NvcGUnKSB9CmZ1bmN0aW9uIEdldC1NaWdyYXRpb25SdWxlKFtzdHJpbmddJGZuX05hbWUpIHsKICAgIHJldHVybiAoQChHZXQtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB8IFNlbGVjdC1PYmplY3QgLUZpcnN0IDEpCn0KIyBXaGV0aGVyIGEgcnVsZSBpcyBlbmFibGVkLCBvciAkbnVsbCB3aGVuIHRoZSBjb21wdXRlciBkb2VzIG5vdCBoYXZlIGl0LgpmdW5jdGlvbiBHZXQtTWlncmF0aW9uUnVsZVN0YXRlKFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9yID0gR2V0LU1pZ3JhdGlvblJ1bGUgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3IpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoW3N0cmluZ10kZm5fci5FbmFibGVkIC1lcSAnVHJ1ZScpCn0KZnVuY3Rpb24gR2V0LVNtYkVuY3J5cHRpb24gewogICAgdHJ5IHsgcmV0dXJuIChbYm9vbF0oR2V0LVNtYlNlcnZlckNvbmZpZ3VyYXRpb24gLUVycm9yQWN0aW9uIFN0b3ApLkVuY3J5cHREYXRhKSB9IGNhdGNoIHsgcmV0dXJuICRudWxsIH0KfQoKIyBFdmVyeXRoaW5nIG1pZ3JhdGlvbl9jb25maWd1cmUgbWF5IGNoYW5nZSwgYXMgaXQgaXMgbm93LgpmdW5jdGlvbiBHZXQtTWlncmF0aW9uU3RhdGUgewogICAgJGZuX2ggPSBIeXBlci1WXEdldC1WTUhvc3QKICAgICRmbl9uZXRzID0gQCgpCiAgICB0cnkgeyAkZm5fbmV0cyA9IEAoSHlwZXItVlxHZXQtVk1NaWdyYXRpb25OZXR3b3JrIC1FcnJvckFjdGlvbiBTdG9wIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfLlN1Ym5ldCB9KSB9IGNhdGNoIHsgJGZuX25ldHMgPSBAKCkgfQogICAgJGZuX3J1bGVzID0gW29yZGVyZWRdQHt9CiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1NaWdyYXRpb25SdWxlTmFtZXMpKSB7ICRmbl9ydWxlc1skZm5fbl0gPSBHZXQtTWlncmF0aW9uUnVsZVN0YXRlICRmbl9uIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBlbmFibGVkID0gKCRmbl9oLlZpcnR1YWxNYWNoaW5lTWlncmF0aW9uRW5hYmxlZCAtZXEgJHRydWUpCiAgICAgICAgYXV0aGVudGljYXRpb24gPSBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lTWlncmF0aW9uQXV0aGVudGljYXRpb25UeXBlCiAgICAgICAgcGVyZm9ybWFuY2UgPSBbc3RyaW5nXSRmbl9oLlZpcnR1YWxNYWNoaW5lTWlncmF0aW9uUGVyZm9ybWFuY2VPcHRpb24KICAgICAgICBtYXhNaWdyYXRpb25zID0gW2ludF0kZm5faC5NYXhpbXVtVmlydHVhbE1hY2hpbmVNaWdyYXRpb25zCiAgICAgICAgYW55TmV0d29yayA9ICgkZm5faC5Vc2VBbnlOZXR3b3JrRm9yTWlncmF0aW9uIC1lcSAkdHJ1ZSkKICAgICAgICBuZXR3b3JrcyA9IEAoJGZuX25ldHMpCiAgICAgICAgcnVsZXMgPSBbcHNjdXN0b21vYmplY3RdJGZuX3J1bGVzCiAgICAgICAgc21iRW5jcnlwdGlvbiA9IChHZXQtU21iRW5jcnlwdGlvbikKICAgIH0KfQoKIyBNYWtlcyB0aGUgaG9zdCdzIG1pZ3JhdGlvbiBzZXR0aW5ncyB0aGUgZ2l2ZW4gc3RhdGUuIE9ubHkgd2hhdCBkaWZmZXJzIGlzIGNoYW5nZWQuCmZ1bmN0aW9uIFNldC1NaWdyYXRpb25TdGF0ZSgkZm5fUykgewogICAgJGZuX25vdyA9IEdldC1NaWdyYXRpb25TdGF0ZQogICAgZm9yZWFjaCAoJGZuX24gaW4gQChHZXQtTWlncmF0aW9uUnVsZU5hbWVzKSkgewogICAgICAgICRmbl93YW50ID0gR2V0LVByb3AgJGZuX1MucnVsZXMgJGZuX24KICAgICAgICBpZiAoJG51bGwgLWVxICRmbl93YW50IC1vciAkZm5fd2FudCAtZXEgKEdldC1Qcm9wICRmbl9ub3cucnVsZXMgJGZuX24pKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3dhbnQgLWVxICR0cnVlKSB7IEVuYWJsZS1OZXRGaXJld2FsbFJ1bGUgLU5hbWUgJGZuX24gLUVycm9yQWN0aW9uIFN0b3AgfSBlbHNlIHsgRGlzYWJsZS1OZXRGaXJld2FsbFJ1bGUgLU5hbWUgJGZuX24gLUVycm9yQWN0aW9uIFN0b3AgfQogICAgfQogICAgaWYgKCRmbl9TLmVuYWJsZWQgLWVxICR0cnVlIC1hbmQgLW5vdCAkZm5fbm93LmVuYWJsZWQpIHsgSHlwZXItVlxFbmFibGUtVk1NaWdyYXRpb24gLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKFtzdHJpbmddJGZuX1MuYXV0aGVudGljYXRpb24gLW5lICRmbl9ub3cuYXV0aGVudGljYXRpb24pIHsgSHlwZXItVlxTZXQtVk1Ib3N0IC1WaXJ0dWFsTWFjaGluZU1pZ3JhdGlvbkF1dGhlbnRpY2F0aW9uVHlwZSAoW3N0cmluZ10kZm5fUy5hdXRoZW50aWNhdGlvbikgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKFtzdHJpbmddJGZuX1MucGVyZm9ybWFuY2UgLW5lICRmbl9ub3cucGVyZm9ybWFuY2UpIHsgSHlwZXItVlxTZXQtVk1Ib3N0IC1WaXJ0dWFsTWFjaGluZU1pZ3JhdGlvblBlcmZvcm1hbmNlT3B0aW9uIChbc3RyaW5nXSRmbl9TLnBlcmZvcm1hbmNlKSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICBpZiAoW2ludF0kZm5fUy5tYXhNaWdyYXRpb25zIC1uZSAkZm5fbm93Lm1heE1pZ3JhdGlvbnMpIHsgSHlwZXItVlxTZXQtVk1Ib3N0IC1NYXhpbXVtVmlydHVhbE1hY2hpbmVNaWdyYXRpb25zIChbaW50XSRmbl9TLm1heE1pZ3JhdGlvbnMpIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgICRmbl9oYXZlID0gKEAoJGZuX25vdy5uZXR3b3JrcykgfCBTb3J0LU9iamVjdCkgLWpvaW4gJywnCiAgICAkZm5fbmVlZCA9IChAKCRmbl9TLm5ldHdvcmtzKSB8IFNvcnQtT2JqZWN0KSAtam9pbiAnLCcKICAgIGlmICgkZm5faGF2ZSAtbmUgJGZuX25lZWQpIHsKICAgICAgICBmb3JlYWNoICgkZm5fbmV0IGluIEAoJGZuX25vdy5uZXR3b3JrcykpIHsgaWYgKEAoJGZuX1MubmV0d29ya3MpIC1ub3Rjb250YWlucyAkZm5fbmV0KSB7IEh5cGVyLVZcUmVtb3ZlLVZNTWlncmF0aW9uTmV0d29yayAtU3VibmV0ICRmbl9uZXQgLUVycm9yQWN0aW9uIFN0b3AgfSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX25ldCBpbiBAKCRmbl9TLm5ldHdvcmtzKSkgeyBpZiAoQCgkZm5fbm93Lm5ldHdvcmtzKSAtbm90Y29udGFpbnMgJGZuX25ldCkgeyBIeXBlci1WXEFkZC1WTU1pZ3JhdGlvbk5ldHdvcmsgLVN1Ym5ldCAkZm5fbmV0IC1FcnJvckFjdGlvbiBTdG9wIH0gfQogICAgfQogICAgaWYgKFtib29sXSRmbl9TLmFueU5ldHdvcmsgLW5lICRmbl9ub3cuYW55TmV0d29yaykgeyBIeXBlci1WXFNldC1WTUhvc3QgLVVzZUFueU5ldHdvcmtGb3JNaWdyYXRpb24gKFtib29sXSRmbl9TLmFueU5ldHdvcmspIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX1Muc21iRW5jcnlwdGlvbiAtYW5kICRmbl9TLnNtYkVuY3J5cHRpb24gLW5lICRmbl9ub3cuc21iRW5jcnlwdGlvbikgeyBTZXQtU21iU2VydmVyQ29uZmlndXJhdGlvbiAtRW5jcnlwdERhdGEgKFtib29sXSRmbl9TLnNtYkVuY3J5cHRpb24pIC1Gb3JjZSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKCRmbl9TLmVuYWJsZWQgLW5lICR0cnVlIC1hbmQgJGZuX25vdy5lbmFibGVkKSB7IEh5cGVyLVZcRGlzYWJsZS1WTU1pZ3JhdGlvbiAtRXJyb3JBY3Rpb24gU3RvcCB9Cn0KCmZ1bmN0aW9uIENvbnZlcnRUby1NaWdyYXRpb25BdWRpdCgkZm5fUykgewogICAgcmV0dXJuIChDb252ZXJ0VG8tQXVkaXRUZXh0IChbb3JkZXJlZF1AewogICAgICAgICAgICAgICAgZW5hYmxlZCA9IFtib29sXSRmbl9TLmVuYWJsZWQKICAgICAgICAgICAgICAgIGF1dGhlbnRpY2F0aW9uID0gW3N0cmluZ10kZm5fUy5hdXRoZW50aWNhdGlvbgogICAgICAgICAgICAgICAgcGVyZm9ybWFuY2UgPSBbc3RyaW5nXSRmbl9TLnBlcmZvcm1hbmNlCiAgICAgICAgICAgICAgICBtYXhNaWdyYXRpb25zID0gW2ludF0kZm5fUy5tYXhNaWdyYXRpb25zCiAgICAgICAgICAgICAgICBhbnlOZXR3b3JrID0gW2Jvb2xdJGZuX1MuYW55TmV0d29yawogICAgICAgICAgICAgICAgbmV0d29ya3MgPSBAKCRmbl9TLm5ldHdvcmtzKQogICAgICAgICAgICAgICAgcnVsZXMgPSAkZm5fUy5ydWxlcwogICAgICAgICAgICAgICAgc21iRW5jcnlwdGlvbiA9ICRmbl9TLnNtYkVuY3J5cHRpb24KICAgICAgICAgICAgfSkpCn0KCiMgTW92ZXMgdGhlIGhvc3QgZnJvbSB3aGF0IGl0IGlzIHRvICRmbl9UYXJnZXQsIGFuZCBwdXRzIGV2ZXJ5dGhpbmcgYmFjayB3aGVuIGEgcGFydCBvZiBpdCBmYWlscy4KZnVuY3Rpb24gSW52b2tlLU1pZ3JhdGlvbkNoYW5nZSgkZm5fQmVmb3JlLCAkZm5fVGFyZ2V0KSB7CiAgICB0cnkgewogICAgICAgIFNldC1NaWdyYXRpb25TdGF0ZSAkZm5fVGFyZ2V0CiAgICB9IGNhdGNoIHsKICAgICAgICAkZm5fZmFpbHVyZSA9IFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UKICAgICAgICB0cnkgeyBTZXQtTWlncmF0aW9uU3RhdGUgJGZuX0JlZm9yZSB9IGNhdGNoIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdXaW5kb3dzIHJlZnVzZWQgYSBjaGFuZ2UgKCcgKyAkZm5fZmFpbHVyZSArICcpLCBhbmQgdGhlIGVhcmxpZXIgc2V0dGluZ3MgY291bGQgbm90IGFsbCBiZSBwdXQgYmFjay4gQ2hlY2sgdGhlIGhvc3QnJ3MgbWlncmF0aW9uIHNldHRpbmdzIGFuZCBmaXJld2FsbC4nKSB9CiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdXaW5kb3dzIHJlZnVzZWQgYSBjaGFuZ2UsIGFuZCB0aGUgZWFybGllciBzZXR0aW5ncyB3ZXJlIHB1dCBiYWNrOiAnICsgJGZuX2ZhaWx1cmUpCiAgICB9Cn0KCiMgVGhlIHJ1bm5lciBoYXMgbm9ib2R5IHRvIGFuc3dlci4gVGhlc2UgdHdvIHJlcGxhY2UgaHZsaWInczogYSByZWZ1c2FsIGluc2lkZSBhIGZ1bmN0aW9uIGl0IGNhbGxzIGlzIGFuIGV4Y2VwdGlvbiB0aGF0IHRoZSBsb29wCiMgY2F0Y2hlcywgd2l0aCBpdHMgY29kZSBhbmQgdGV4dCBrZXB0OyBhbmQgYSByZXN1bHQgaXMgbmV2ZXIgcHJpbnRlZC4KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRvaywgJGRhdGEsICRjb2RlLCAkbWVzc2FnZSkgeyB9CmZ1bmN0aW9uIFN0b3AtV2l0aCgkY29kZSwgJG1lc3NhZ2UpIHsgdGhyb3cgKCdFQVNZUk1NLVNUT1A6JyArIFtzdHJpbmddJGNvZGUgKyAnOicgKyBbc3RyaW5nXSRtZXNzYWdlKSB9CgojIFRoZSB0YXNrJ3MgY29tbWFuZCBzZXRzICRUcnVzdEdyYW50SWQgYmVmb3JlIHRoaXMgZmlsZSBydW5zLgpJbnZva2UtVHJ1c3RFeHBpcnkgJFRydXN0R3JhbnRJZAo='))
$TaskRunSha = '44fdebcdb4d34083a61c299a654b5112eaee2f92e357e5671c48dc2aa37b5866'

# @task
try {
    Import-HyperV
    if (-not (Test-Param 'device') -or -not (Test-Param 'peerDeviceId') -or -not (Test-Param 'grantId') -or -not (Test-Param '_peer')) { Stop-With 'invalid_params' 'The request does not name the computer, the other host and the grant.' }
    $hours = 4
    if (Test-Param 'hours') { $hours = [int]$p.hours }
    if ($hours -lt 1 -or $hours -gt 24) { Stop-With 'invalid_params' 'A trust lasts 1 to 24 hours.' }
    $grantId = ConvertTo-GuidText ([guid](Get-Text $p 'grantId'))
    Assert-TrustPeer $p._peer
    $data = Add-TrustGrant (Get-Text $p._peer 'sid') (Get-Text $p._peer 'name') (ConvertTo-GuidText (Get-Text $p 'peerDeviceId')) $grantId $hours $TaskRunText $TaskRunSha
    Write-Result $true $data $null $null
} catch {
    Stop-ForHyperVError $_
}
