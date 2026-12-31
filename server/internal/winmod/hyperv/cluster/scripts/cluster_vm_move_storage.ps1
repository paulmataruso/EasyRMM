Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
[System.AppDomain]::CurrentDomain.SetData('EasyRMM.HvStarted', $false)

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
    if (-not $fn_ok) {
        $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message }
        # Nothing has been started: no journal entry was about to be written, so the server need not wait for one.
        if ([System.AppDomain]::CurrentDomain.GetData('EasyRMM.HvStarted') -ne $true) { $fn_r.error.notStarted = $true }
    }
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
# Said before every write of the journal, so that a write that fails half-way counts as "may have started". A value of the application
# domain, as the lib's variables are renamed and a body's scope is not shared.
function Set-HvStarted { [System.AppDomain]::CurrentDomain.SetData('EasyRMM.HvStarted', $true) }
# Writes the entry: revision plus one, the boot time and the time of the write, flushed. The caller holds the journal mutex.
function Write-OpEntry($fn_E) {
    Set-HvStarted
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
        # An entry that is there already counts too: something was started under this ID.
        Set-HvStarted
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
# Every file under an export's folder as the export wrote it, {path, size, written}; nothing when there are more than 200.
function Get-ExportFileList([string]$fn_Root) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Root $fn_files 0
    if ($fn_files.Count -gt 200) { return }
    foreach ($fn_f in $fn_files) {
        $fn_i = [System.IO.FileInfo]$fn_f
        [pscustomobject][ordered]@{ path = ([string]$fn_f).Substring($fn_Root.TrimEnd('\').Length + 1); size = [long]$fn_i.Length; written = [long]$fn_i.LastWriteTimeUtc.Ticks }
    }
}
# The folder a finished export left, from its record: {index, path, vmName, at, files}; $null for anything else, or once it is gone.
function Get-ExportOf($fn_E) {
    if (@('vm_export', 'vm_export_share', 'checkpoint_export') -notcontains [string](Get-Prop $fn_E 'action') -or [string]$fn_E.state -ne 'succeeded') { return $null }
    foreach ($fn_o in @(Get-Prop $fn_E 'outputs')) {
        if ([string]$fn_o.kind -ne 'folder' -or [string]$fn_o.state -eq 'gone') { continue }
        return [pscustomobject][ordered]@{ index = [int]$fn_o.index; path = [string]$fn_o.value; vmName = [string]$fn_E.vmName; at = [string]$fn_E.endedAt; files = @(Get-Prop $fn_o 'files' | Where-Object { $null -ne $_ }) }
    }
    return $null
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
    # A finished export is still listed in Leftovers after its record went.
    $fn_export = Get-ExportOf $fn_E
    if ($null -ne $fn_export) { Set-Prop $fn_t 'export' $fn_export }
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
# Writes down the folders ($fn_Levels) a step is about to make, each once.
function Add-MadeFolderRecords($fn_E, [string[]]$fn_Levels, [int]$fn_Step) {
    foreach ($fn_level in @($fn_Levels)) {
        if (@($fn_E.outputs | Where-Object { [string]$_.kind -eq 'madeFolder' -and [string]$_.value -eq $fn_level -and [string]$_.state -ne 'gone' }).Count -eq 0) { $null = Add-OpOutput $fn_E 'madeFolder' $fn_level $fn_Step $false $null }
    }
}
# Makes a requested folder level by level. Every level is written down (madeFolder) before it is made, so that a Roll back and a later
# clean-up can take it away again while it is empty. A share's folder is checked by its caller, which opened the share.
function New-RequestedFolder($fn_E, [string]$fn_Path, [int]$fn_Step) {
    $fn_local = -not $fn_Path.StartsWith('\\')
    if ($fn_local) { $fn_why = Get-NewFolderReason $fn_Path; if ($fn_why -ne '') { Stop-With 'path_refused' $fn_why } }
    $fn_levels = @(Get-MissingLevels $fn_Path)
    if ($fn_levels.Count -eq 0) { return }
    Add-MadeFolderRecords $fn_E $fn_levels $fn_Step
    $null = Save-OpEntry $fn_E $false
    foreach ($fn_level in $fn_levels) {
        $null = [System.IO.Directory]::CreateDirectory($fn_level)
        if ($fn_local -and (Test-ReparseUnder $fn_level)) { Stop-With 'path_refused' 'The path goes through a link (a reparse point), which is not allowed.' }
    }
}
# The folders an operation made go when it did not succeed, each only while it holds nothing, deepest first. What went is recorded: its
# output, and a folder output of the same path, say gone.
function Remove-MadeFolders($fn_E) {
    $fn_made = @(@($fn_E.outputs) | Where-Object { $null -ne $_ -and [string]$_.kind -eq 'madeFolder' -and [string]$_.state -ne 'gone' })
    foreach ($fn_o in @($fn_made | Sort-Object -Property { ([string]$_.value).Length } -Descending)) {
        $fn_dir = [string]$fn_o.value
        $fn_went = $false
        if ($fn_dir.StartsWith('\\')) {
            # A share's folder: a link is left alone, and a delete that is not recursive takes only an empty folder.
            try { if (([int][System.IO.File]::GetAttributes($fn_dir) -band [int][System.IO.FileAttributes]::ReparsePoint) -eq 0) { [System.IO.Directory]::Delete($fn_dir, $false); $fn_went = $true } } catch { $null = $_ }
        } else {
            $fn_went = Remove-FolderIfEmpty $fn_dir
        }
        if ($fn_went) {
            foreach ($fn_x in @($fn_E.outputs)) { if (@('madeFolder', 'folder') -contains [string]$fn_x.kind -and [string]$fn_x.value -eq $fn_dir) { Set-Prop $fn_x 'state' 'gone' } }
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
# Whether a folder holds folders only, however deep (at most eight levels): no file and no link. Hyper-V's own storage move leaves such a
# tree behind (an empty "Virtual Machines" folder), so a move may go into it again. What cannot be read is not empty.
function Test-TxNoFiles([string]$fn_Dir, [int]$fn_Depth) {
    if ($fn_Depth -gt 8) { return $false }
    try { $fn_items = @(Get-ChildItem -LiteralPath $fn_Dir -Force -ErrorAction Stop) } catch { return $false }
    foreach ($fn_i in $fn_items) {
        if (-not $fn_i.PSIsContainer -or ([int]$fn_i.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        if (-not (Test-TxNoFiles ([string]$fn_i.FullName) ($fn_Depth + 1))) { return $false }
    }
    return $true
}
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

function Expand-HvText([string]$fn_packed) {
    $fn_gz = New-Object System.IO.Compression.GZipStream((New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($fn_packed))), [System.IO.Compression.CompressionMode]::Decompress)
    $fn_out = New-Object System.IO.MemoryStream
    try { $fn_gz.CopyTo($fn_out) } finally { $fn_gz.Dispose() }
    return [System.Text.Encoding]::UTF8.GetString($fn_out.ToArray())
}
$HvRunText = Expand-HvText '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'
$HvRunSha = '90d974648e268610b1bf738bfa31170ccf9c3f6bf00499d5afb125c82a477555'
$HvStepsPrefix = 'transfer'
$HvStepsText = Expand-HvText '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'
$HvStepsSha = 'fd755e257377c284194b717a3d25cabcfb23cafd90a66a05499385e7baaae595'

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
        if (-not (Test-TxNoFiles $dest 0)) { Stop-With 'exists' 'That folder holds files. Pick a new folder, or one with no files in it.' }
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
