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

# The guardian package's helpers (ADR-0115 section 8, W3-6a): the key protector and guardian reads, and the public part of a guardian.
# Nothing here exports, reads or moves a private key: a guardian's private keys are only looked for (by thumbprint, in the machine store).
#
# ==== guardians (W3-6a, W3-6b): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
# A guardian is known by its two certificate thumbprints (upper-case hex); its name is a label that anyone can repeat.
function Test-GdClient { return ($null -ne (Get-Module -ListAvailable -Name HgsClient)) }
# The certificates of the HGS client's own machine store, where the local guardians' keys are (S6). An empty list when there is none.
function Get-GdStoreCerts {
    $fn_path = 'Cert:\LocalMachine\Shielded VM Local Certificates'
    if (-not (Test-Path -LiteralPath $fn_path)) { return @() }
    return @(Get-ChildItem -LiteralPath $fn_path -ErrorAction SilentlyContinue)
}
# The guardians on this host. They are kept in the store above: a host where no TPM was ever turned on and no guardian made may not have
# the store yet, and has no guardian then (the HGS client is not asked).
function Get-GdGuardianList {
    if (-not (Test-Path -LiteralPath 'Cert:\LocalMachine\Shielded VM Local Certificates')) { return @() }
    return @(HgsClient\Get-HgsGuardian -ErrorAction Stop)
}
function ConvertTo-GdThumb($fn_Cert) {
    if ($null -eq $fn_Cert) { return '' }
    return ([string]$fn_Cert.Thumbprint).ToUpperInvariant()
}
# Whether this host holds the private key of the certificate with this thumbprint. A guardian object's own certificates never say (their
# HasPrivateKey is false even for the local guardian), so the store is read.
function Test-GdKeyHere($fn_Certs, [string]$fn_Thumb) {
    if ($fn_Thumb -eq '') { return $false }
    foreach ($fn_c in @($fn_Certs)) {
        if ((ConvertTo-GdThumb $fn_c) -ceq $fn_Thumb -and $fn_c.HasPrivateKey -eq $true) { return $true }
    }
    return $false
}
# One guardian (of the HGS client, or the owner or a guardian of a key protector) as the reads show it: public data only.
function ConvertTo-GdGuardian($fn_G, $fn_Certs) {
    $fn_sign = Get-Prop $fn_G 'SigningCertificate'
    $fn_enc = Get-Prop $fn_G 'EncryptionCertificate'
    $fn_st = ConvertTo-GdThumb $fn_sign
    $fn_et = ConvertTo-GdThumb $fn_enc
    $fn_until = $null
    if ($null -ne $fn_sign) { $fn_until = Get-UtcText $fn_sign.NotAfter }
    return [ordered]@{
        name = [string](Get-Prop $fn_G 'Name')
        signingThumbprint = $fn_st
        encryptionThumbprint = $fn_et
        signingKeyHere = (Test-GdKeyHere $fn_Certs $fn_st)
        encryptionKeyHere = (Test-GdKeyHere $fn_Certs $fn_et)
        notAfter = $fn_until
    }
}
function Get-GdBytesSha([byte[]]$fn_Bytes) {
    $fn_sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($fn_sha.ComputeHash($fn_Bytes))).Replace('-', '').ToLowerInvariant() } finally { $fn_sha.Dispose() }
}
# The VM's key protector as Hyper-V gives it: an empty array for a VM that has none.
function Get-GdProtectorBytes($fn_Vm) {
    $fn_b = Hyper-V\Get-VMKeyProtector -VM $fn_Vm -ErrorAction Stop
    if ($null -eq $fn_b) { return ,([byte[]]@()) }
    return ,([byte[]]$fn_b)
}
# What a key protector says: {readable, length, sha256, owner, guardians}. One the HGS client cannot read is readable false, never an error.
function Read-GdProtector([byte[]]$fn_Bytes, $fn_Certs) {
    $fn_r = [ordered]@{ readable = $false; length = $fn_Bytes.Length; sha256 = ''; owner = $null; guardians = @() }
    if ($fn_Bytes.Length -eq 0) { return $fn_r }
    $fn_r.sha256 = Get-GdBytesSha $fn_Bytes
    $fn_kp = $null
    try { $fn_kp = HgsClient\ConvertTo-HgsKeyProtector -Bytes $fn_Bytes -ErrorAction Stop } catch { return $fn_r }
    $fn_owner = Get-Prop $fn_kp 'Owner'
    if ($null -eq $fn_owner) { return $fn_r }
    $fn_r.owner = ConvertTo-GdGuardian $fn_owner $fn_Certs
    $fn_list = @()
    foreach ($fn_g in @(Get-Prop $fn_kp 'Guardians')) { if ($null -ne $fn_g) { $fn_list += ,(ConvertTo-GdGuardian $fn_g $fn_Certs) } }
    $fn_r.guardians = $fn_list
    $fn_r.readable = $true
    return $fn_r
}
# This host opens the protector when it holds the private encryption key of its owner or of one of its guardians.
function Test-GdOpensHere($fn_Kp) {
    if (-not $fn_Kp.readable) { return $false }
    if ($fn_Kp.owner.encryptionKeyHere) { return $true }
    foreach ($fn_g in @($fn_Kp.guardians)) { if ($fn_g.encryptionKeyHere) { return $true } }
    return $false
}
# Grant-HgsKeyProtectorAccess signs the new protector as its owner: this host must hold both of the owner's private keys.
function Test-GdOwnerHere($fn_Kp) {
    return ($fn_Kp.readable -and $fn_Kp.owner.signingKeyHere -and $fn_Kp.owner.encryptionKeyHere)
}
# The owner or a guardian of the protector has these two thumbprints.
function Test-GdNames($fn_Kp, [string]$fn_Sign, [string]$fn_Enc) {
    if (-not $fn_Kp.readable) { return $false }
    foreach ($fn_g in @(@($fn_Kp.owner) + @($fn_Kp.guardians))) {
        if ($fn_g.signingThumbprint -ceq $fn_Sign -and $fn_g.encryptionThumbprint -ceq $fn_Enc) { return $true }
    }
    return $false
}
# The guardians of this host's HGS client that have these two thumbprints.
function Find-GdGuardian([string]$fn_Sign, [string]$fn_Enc) {
    $fn_out = @()
    foreach ($fn_g in @(Get-GdGuardianList)) {
        if ((ConvertTo-GdThumb (Get-Prop $fn_g 'SigningCertificate')) -ceq $fn_Sign -and (ConvertTo-GdThumb (Get-Prop $fn_g 'EncryptionCertificate')) -ceq $fn_Enc) { $fn_out += $fn_g }
    }
    return $fn_out
}
# One-time keys (W3-6b, ADR-0115 section 8.5): the RSA-3072 key pair a guardian copy's receive makes in this computer's machine key store,
# not exportable and named by the receive's operation ID. The copy's envelope is opened with it; it is deleted after use, by the receive's
# forget_key step, by its Roll back, or when the receive ends otherwise (op_pair_end, op_close: ops/src/lib.txt). Only its public half
# (modulus and exponent) ever leaves this computer.
function Get-GdKsp { return [System.Security.Cryptography.CngProvider]::MicrosoftSoftwareKeyStorageProvider }
function Get-GdKeyName([string]$fn_OpId) { return ('EasyRMM-guardian-receive-' + $fn_OpId) }
function Test-GdKeyName([string]$fn_Name) { return ($fn_Name -cmatch '^EasyRMM-guardian-receive-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') }
# The key by its name, or $null when it is not there (or the name is not a one-time key's).
function Open-GdKey([string]$fn_Name) {
    if (-not (Test-GdKeyName $fn_Name)) { return $null }
    $fn_opts = [System.Security.Cryptography.CngKeyOpenOptions]::MachineKey
    if (-not [System.Security.Cryptography.CngKey]::Exists($fn_Name, (Get-GdKsp), $fn_opts)) { return $null }
    return [System.Security.Cryptography.CngKey]::Open($fn_Name, (Get-GdKsp), $fn_opts)
}
# Makes the key: RSA, 3072 bits, for decryption only, in the machine store, with no export policy (its private half cannot be exported).
function New-GdKey([string]$fn_Name) {
    if (-not (Test-GdKeyName $fn_Name)) { Stop-With 'invalid_params' 'The one-time key''s name is not one EasyRMM makes.' }
    $fn_cp = New-Object System.Security.Cryptography.CngKeyCreationParameters
    $fn_cp.Provider = Get-GdKsp
    $fn_cp.KeyCreationOptions = [System.Security.Cryptography.CngKeyCreationOptions]::MachineKey
    $fn_cp.ExportPolicy = [System.Security.Cryptography.CngExportPolicies]::None
    $fn_cp.KeyUsage = [System.Security.Cryptography.CngKeyUsages]::Decryption
    $fn_cp.Parameters.Add((New-Object System.Security.Cryptography.CngProperty('Length', [BitConverter]::GetBytes([int]3072), [System.Security.Cryptography.CngPropertyOptions]::None)))
    return [System.Security.Cryptography.CngKey]::Create([System.Security.Cryptography.CngAlgorithm]::Rsa, $fn_Name, $fn_cp)
}
# Deletes the key when it is there. True when it was.
function Remove-GdKey([string]$fn_Name) {
    $fn_k = Open-GdKey $fn_Name
    if ($null -eq $fn_k) { return $false }
    $fn_k.Delete()
    return $true
}
# The public half: modulus and exponent (base64) and the key's ID, the SHA-256 of the modulus (hex), which the envelope names.
function Get-GdKeyPublic($fn_Key) {
    $fn_rsa = New-Object System.Security.Cryptography.RSACng($fn_Key)
    try { $fn_pp = $fn_rsa.ExportParameters($false) } finally { $fn_rsa.Dispose() }
    return [ordered]@{ modulus = [Convert]::ToBase64String($fn_pp.Modulus); exponent = [Convert]::ToBase64String($fn_pp.Exponent); keyId = (Get-GdBytesSha $fn_pp.Modulus) }
}
# ==== end of the shared block ====

# The public part of a guardian, as Export-HgsGuardian writes it (UTF-8 XML in the schema http://schemas.microsoft.com/kps/2014/07):
# {ok, signing, encryption, notAfter}. ok is false for anything else: a text that is not that XML, that holds any element but the two
# certificates, their signatures and the XML signature, or whose certificates carry a private key. A certificate is read from its DER bytes,
# which cannot hold one.
function Read-GdMetadata([byte[]]$fn_Bytes) {
    $fn_bad = [ordered]@{ ok = $false; signing = ''; encryption = ''; notAfter = $null }
    if ($fn_Bytes.Length -lt 64 -or $fn_Bytes.Length -gt 12288) { return $fn_bad }
    $fn_settings = New-Object System.Xml.XmlReaderSettings
    $fn_settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $fn_settings.XmlResolver = $null
    $fn_doc = New-Object System.Xml.XmlDocument
    $fn_doc.XmlResolver = $null
    $fn_ms = New-Object System.IO.MemoryStream (, $fn_Bytes)
    try {
        $fn_reader = [System.Xml.XmlReader]::Create($fn_ms, $fn_settings)
        try { $fn_doc.Load($fn_reader) } finally { $fn_reader.Close() }
    } catch { return $fn_bad } finally { $fn_ms.Dispose() }
    $fn_kps = 'http://schemas.microsoft.com/kps/2014/07'
    $fn_root = $fn_doc.DocumentElement
    if ($null -eq $fn_root -or $fn_root.LocalName -cne 'Metadata' -or $fn_root.NamespaceURI -cne $fn_kps) { return $fn_bad }
    $fn_info = $null
    foreach ($fn_n in @($fn_root.ChildNodes)) {
        if ($fn_n.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
        if ($fn_n.LocalName -ceq 'GuardianInformation' -and $fn_n.NamespaceURI -ceq $fn_kps -and $null -eq $fn_info) { $fn_info = $fn_n; continue }
        if ($fn_n.LocalName -ceq 'Signature' -and $fn_n.NamespaceURI -ceq 'http://www.w3.org/2000/09/xmldsig#') { continue }
        return $fn_bad
    }
    if ($null -eq $fn_info) { return $fn_bad }
    $fn_known = @('Version', 'EncryptionCertificate', 'SigningCertificate', 'EncryptionCertificateSignature', 'SigningCertificateSelfSignature')
    $fn_certs = @{}
    foreach ($fn_n in @($fn_info.ChildNodes)) {
        if ($fn_n.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
        if ($fn_known -cnotcontains $fn_n.LocalName -or $fn_n.NamespaceURI -cne $fn_kps) { return $fn_bad }
        if ($fn_n.LocalName -ceq 'EncryptionCertificate' -or $fn_n.LocalName -ceq 'SigningCertificate') {
            if ($fn_certs.ContainsKey($fn_n.LocalName)) { return $fn_bad }
            $fn_c = $null
            try { $fn_c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (, [Convert]::FromBase64String($fn_n.InnerText.Trim())) } catch { return $fn_bad }
            if ($fn_c.HasPrivateKey) { return $fn_bad }
            $fn_certs[$fn_n.LocalName] = $fn_c
        }
    }
    if (-not $fn_certs.ContainsKey('SigningCertificate') -or -not $fn_certs.ContainsKey('EncryptionCertificate')) { return $fn_bad }
    return [ordered]@{
        ok = $true
        signing = (ConvertTo-GdThumb $fn_certs['SigningCertificate'])
        encryption = (ConvertTo-GdThumb $fn_certs['EncryptionCertificate'])
        notAfter = (Get-UtcText $fn_certs['SigningCertificate'].NotAfter)
    }
}
# The HGS client's configuration: guarded or not, its mode, attestation and key protection server. $null when it cannot be read.
function Get-GdHgsConfig {
    try { $fn_c = HgsClient\Get-HgsClientConfiguration -ErrorAction Stop } catch { return $null }
    if ($null -eq $fn_c) { return $null }
    return [ordered]@{
        mode = (ConvertTo-EnumText (Get-Prop $fn_c 'Mode'))
        guarded = ((Get-Prop $fn_c 'IsHostGuarded') -eq $true)
        attestation = (ConvertTo-EnumText (Get-Prop $fn_c 'AttestationStatus'))
        keyProtectionServerUrl = [string](Get-Prop $fn_c 'KeyProtectionServerUrl')
        attestationServerUrl = [string](Get-Prop $fn_c 'AttestationServerUrl')
    }
}
# Whether a private key can be exported (its key storage provider's export policy, read and never used): $null when there is no key or the
# provider does not say.
function Test-GdExportable($fn_Certs, [string]$fn_Thumb) {
    foreach ($fn_c in @($fn_Certs)) {
        if ((ConvertTo-GdThumb $fn_c) -cne $fn_Thumb -or $fn_c.HasPrivateKey -ne $true) { continue }
        try {
            $fn_rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($fn_c)
            if ($null -eq $fn_rsa) { return $null }
            try {
                if ($fn_rsa -isnot [System.Security.Cryptography.RSACng]) { return $null }
                return (([int]$fn_rsa.Key.ExportPolicy -band [int][System.Security.Cryptography.CngExportPolicies]::AllowExport) -ne 0)
            } finally { $fn_rsa.Dispose() }
        } catch { return $null }
    }
    return $null
}
# The local guardian Hyper-V makes for a local key protector: the guardian named UntrustedGuardian whose two private keys are here.
function Get-GdLocalGuardian($fn_Certs) {
    foreach ($fn_g in @(Get-GdGuardianList)) {
        if (-not ([string](Get-Prop $fn_g 'Name')).Equals('UntrustedGuardian', [StringComparison]::Ordinal)) { continue }
        $fn_v = ConvertTo-GdGuardian $fn_g $fn_Certs
        if ($fn_v.signingKeyHere -and $fn_v.encryptionKeyHere) { return $fn_g }
    }
    return $null
}
# A VM's TPM as vm_tpm_status shows it. The key protector is read only when the VM's TPM, its encrypted state or shielding uses one.
function Get-GdVmStatus($fn_Vm) {
    $fn_sec = $null
    try { $fn_sec = Hyper-V\Get-VMSecurity -VM $fn_Vm -ErrorAction Stop } catch { $fn_sec = $null }
    $fn_tpm = ($null -ne $fn_sec -and (Get-Prop $fn_sec 'TpmEnabled') -eq $true)
    $fn_encrypt = ($null -ne $fn_sec -and (Get-Prop $fn_sec 'EncryptStateAndVmMigrationTraffic') -eq $true)
    $fn_shielded = ($null -ne $fn_sec -and (Get-Prop $fn_sec 'Shielded') -eq $true)
    $fn_needs = ($fn_tpm -or $fn_encrypt -or $fn_shielded)
    $fn_client = Test-GdClient
    $fn_kp = [ordered]@{ readable = $false; length = 0; sha256 = ''; owner = $null; guardians = @() }
    if ($fn_needs -and $fn_client) {
        $fn_certs = Get-GdStoreCerts
        $fn_kp = Read-GdProtector (Get-GdProtectorBytes $fn_Vm) $fn_certs
    }
    $fn_opens = $null
    $fn_ownerHere = $null
    if ($fn_kp.readable) { $fn_opens = (Test-GdOpensHere $fn_kp); $fn_ownerHere = (Test-GdOwnerHere $fn_kp) }
    return [ordered]@{
        vmId = (ConvertTo-GuidText $fn_Vm.Id)
        vmName = [string]$fn_Vm.Name
        generation = [int]$fn_Vm.Generation
        state = (ConvertTo-EnumText $fn_Vm.State)
        tpm = $fn_tpm
        encryptState = $fn_encrypt
        shielded = $fn_shielded
        needsProtector = $fn_needs
        clientAvailable = $fn_client
        protector = $fn_kp
        hostCanOpen = $fn_opens
        ownerHere = $fn_ownerHere
    }
}

# ---- the guardian copy (W3-6b, ADR-0115 section 8.5) ----
# A guardian is copied as its two certificates with their private keys, in a PKCS#12 (PFX) blob that exists only in this process's memory,
# under a random password, inside an envelope that only the receiving host's one-time key opens:
#
#   'ERGC', version 1                         5 bytes
#   key ID: SHA-256 of the one-time key's modulus     32
#   the signing and the encryption certificate's thumbprints (SHA-1)   20 + 20
#   length W (2 bytes, big-endian), then the two keys wrapped: RSA-OAEP-SHA-256 of the AES-256 key and the HMAC-SHA-256 key (32 + 32)
#   IV                                        16
#   length C (4 bytes, big-endian), then AES-256-CBC (PKCS#7) of: password length (2 bytes), password (UTF-8), PFX
#   HMAC-SHA-256, with the MAC key, of every byte before it   32
#
# Encrypt, then MAC: the receiver checks the MAC before it decrypts anything, and the MAC covers the header, so the thumbprints and the key ID
# cannot be changed either. Windows PowerShell 5.1 has these classes (no AES-GCM there), and nothing here is a hand-written cipher. No key,
# password or PFX is ever passed to a cmdlet, written to a file or printed: they stay in .NET calls and are cleared after use.
function Get-GdRandom([int]$fn_Count) {
    $fn_b = New-Object byte[] $fn_Count
    $fn_r = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try { $fn_r.GetBytes($fn_b) } finally { $fn_r.Dispose() }
    return ,$fn_b
}
function Get-GdShaBytes([byte[]]$fn_Bytes) {
    $fn_sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ,($fn_sha.ComputeHash($fn_Bytes)) } finally { $fn_sha.Dispose() }
}
function Get-GdMac([byte[]]$fn_Key, [byte[]]$fn_Data, [int]$fn_Count) {
    $fn_h = New-Object System.Security.Cryptography.HMACSHA256 (, $fn_Key)
    try { return ,($fn_h.ComputeHash($fn_Data, 0, $fn_Count)) } finally { $fn_h.Dispose() }
}
function ConvertFrom-GdHex([string]$fn_Hex) {
    $fn_b = New-Object byte[] ([int]($fn_Hex.Length / 2))
    for ($fn_i = 0; $fn_i -lt $fn_b.Length; $fn_i++) { $fn_b[$fn_i] = [Convert]::ToByte($fn_Hex.Substring(2 * $fn_i, 2), 16) }
    return ,$fn_b
}
function ConvertTo-GdHexUpper([byte[]]$fn_Bytes) { return ([BitConverter]::ToString($fn_Bytes)).Replace('-', '') }
function Get-GdSlice([byte[]]$fn_Bytes, [int]$fn_Offset, [int]$fn_Count) {
    $fn_x = New-Object byte[] $fn_Count
    [Array]::Copy($fn_Bytes, $fn_Offset, $fn_x, 0, $fn_Count)
    return ,$fn_x
}
# Compares in constant time (the MAC).
function Test-GdSameBytes([byte[]]$fn_A, [byte[]]$fn_B) {
    if ($fn_A.Length -ne $fn_B.Length) { return $false }
    $fn_d = 0
    for ($fn_i = 0; $fn_i -lt $fn_A.Length; $fn_i++) { $fn_d = $fn_d -bor ($fn_A[$fn_i] -bxor $fn_B[$fn_i]) }
    return ($fn_d -eq 0)
}
function New-GdAes([byte[]]$fn_Key, [byte[]]$fn_Iv) {
    $fn_aes = New-Object System.Security.Cryptography.AesCryptoServiceProvider
    $fn_aes.KeySize = 256
    $fn_aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $fn_aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $fn_aes.Key = $fn_Key
    $fn_aes.IV = $fn_Iv
    return $fn_aes
}
# The receiving key the server injects ({modulus, exponent, keyId}, from the receive's journal): RSA 3072 with a usual exponent, and its key
# ID is the SHA-256 of its modulus. $null when it is not that.
function Read-GdReceiveKey($fn_K) {
    if ($null -eq $fn_K) { return $null }
    $fn_m = $null; $fn_x = $null
    try { $fn_m = [Convert]::FromBase64String([string](Get-Prop $fn_K 'modulus')); $fn_x = [Convert]::FromBase64String([string](Get-Prop $fn_K 'exponent')) } catch { return $null }
    if ($fn_m.Length -ne 384 -or $fn_x.Length -lt 1 -or $fn_x.Length -gt 4 -or ($fn_m[0] -band 128) -eq 0) { return $null }
    if ((Get-GdBytesSha $fn_m) -cne ([string](Get-Prop $fn_K 'keyId')).ToLowerInvariant()) { return $null }
    $fn_rp = New-Object System.Security.Cryptography.RSAParameters
    $fn_rp.Modulus = $fn_m
    $fn_rp.Exponent = $fn_x
    return $fn_rp
}
# The certificate with this thumbprint in the HGS client's store, with its private key; $null when it is not there or has no key here.
function Get-GdKeyCert($fn_Certs, [string]$fn_Thumb) {
    foreach ($fn_c in @($fn_Certs)) { if ((ConvertTo-GdThumb $fn_c) -ceq $fn_Thumb -and $fn_c.HasPrivateKey -eq $true) { return $fn_c } }
    return $null
}
# The envelope of a guardian's two certificates and their keys, for the receiving key $fn_Rp: {text (base64), length, sha256}.
function New-GdEnvelope($fn_Rp, $fn_SignCert, $fn_EncCert) {
    $fn_coll = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
    $null = $fn_coll.Add($fn_SignCert)
    $null = $fn_coll.Add($fn_EncCert)
    $fn_pw = [Convert]::ToBase64String((Get-GdRandom 32))
    $fn_pfx = $fn_coll.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12, $fn_pw)
    $fn_pwb = [System.Text.Encoding]::UTF8.GetBytes($fn_pw)
    $fn_plain = New-Object byte[] (2 + $fn_pwb.Length + $fn_pfx.Length)
    $fn_plain[0] = [byte](($fn_pwb.Length -shr 8) -band 255)
    $fn_plain[1] = [byte]($fn_pwb.Length -band 255)
    [Array]::Copy($fn_pwb, 0, $fn_plain, 2, $fn_pwb.Length)
    [Array]::Copy($fn_pfx, 0, $fn_plain, 2 + $fn_pwb.Length, $fn_pfx.Length)
    [Array]::Clear($fn_pfx, 0, $fn_pfx.Length)
    [Array]::Clear($fn_pwb, 0, $fn_pwb.Length)
    $fn_keys = Get-GdRandom 64
    $fn_encKey = Get-GdSlice $fn_keys 0 32
    $fn_macKey = Get-GdSlice $fn_keys 32 32
    $fn_iv = Get-GdRandom 16
    $fn_aes = New-GdAes $fn_encKey $fn_iv
    try { $fn_t = $fn_aes.CreateEncryptor(); try { $fn_ct = $fn_t.TransformFinalBlock($fn_plain, 0, $fn_plain.Length) } finally { $fn_t.Dispose() } } finally { $fn_aes.Dispose() }
    [Array]::Clear($fn_plain, 0, $fn_plain.Length)
    $fn_rsa = New-Object System.Security.Cryptography.RSACng
    try { $fn_rsa.ImportParameters($fn_Rp); $fn_wrapped = $fn_rsa.Encrypt($fn_keys, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256) } finally { $fn_rsa.Dispose() }
    [Array]::Clear($fn_keys, 0, $fn_keys.Length)
    $fn_ms = New-Object System.IO.MemoryStream
    $fn_parts = @(
        [System.Text.Encoding]::ASCII.GetBytes('ERGC'), [byte[]]@(1), (Get-GdShaBytes $fn_Rp.Modulus),
        (ConvertFrom-GdHex (ConvertTo-GdThumb $fn_SignCert)), (ConvertFrom-GdHex (ConvertTo-GdThumb $fn_EncCert)),
        [byte[]]@([byte](($fn_wrapped.Length -shr 8) -band 255), [byte]($fn_wrapped.Length -band 255)), $fn_wrapped, $fn_iv,
        [byte[]]@([byte](($fn_ct.Length -shr 24) -band 255), [byte](($fn_ct.Length -shr 16) -band 255), [byte](($fn_ct.Length -shr 8) -band 255), [byte]($fn_ct.Length -band 255)), $fn_ct
    )
    foreach ($fn_part in $fn_parts) { $fn_ms.Write([byte[]]$fn_part, 0, ([byte[]]$fn_part).Length) }
    $fn_body = $fn_ms.ToArray()
    $fn_mac = Get-GdMac $fn_macKey $fn_body $fn_body.Length
    [Array]::Clear($fn_encKey, 0, 32)
    [Array]::Clear($fn_macKey, 0, 32)
    $fn_ms.Write($fn_mac, 0, $fn_mac.Length)
    $fn_all = $fn_ms.ToArray()
    $fn_ms.Dispose()
    return [ordered]@{ text = [Convert]::ToBase64String($fn_all); length = $fn_all.Length; sha256 = (Get-GdBytesSha $fn_all) }
}
# Opens an envelope with the one-time key: {ok, why, signing, encryption, password, pfx}. Every check that fails says why (ok false) and
# nothing was decrypted then: the magic and version, the key ID (an envelope made for another key), the lengths, the unwrap of the keys, the
# MAC over every byte before it. The caller clears pfx after use.
function Get-GdEnvelopeNo([string]$fn_Why) { return [ordered]@{ ok = $false; why = $fn_Why } }
function Open-GdEnvelope([byte[]]$fn_All, $fn_Key) {
    if ($fn_All.Length -lt 200 -or [System.Text.Encoding]::ASCII.GetString($fn_All, 0, 4) -cne 'ERGC' -or $fn_All[4] -ne 1) { return (Get-GdEnvelopeNo 'not_envelope') }
    $fn_rsa = New-Object System.Security.Cryptography.RSACng($fn_Key)
    try {
        $fn_mod = $fn_rsa.ExportParameters($false).Modulus
        if (-not (Test-GdSameBytes (Get-GdSlice $fn_All 5 32) (Get-GdShaBytes $fn_mod))) { return (Get-GdEnvelopeNo 'other_key') }
        $fn_wl = ([int]$fn_All[77] -shl 8) -bor [int]$fn_All[78]
        if ($fn_wl -ne 384 -or 79 + $fn_wl + 16 + 4 + 32 -gt $fn_All.Length) { return (Get-GdEnvelopeNo 'not_envelope') }
        $fn_wrapped = Get-GdSlice $fn_All 79 $fn_wl
        $fn_o = 79 + $fn_wl
        $fn_iv = Get-GdSlice $fn_All $fn_o 16
        $fn_o += 16
        $fn_cl = ([long]$fn_All[$fn_o] -shl 24) -bor ([long]$fn_All[$fn_o + 1] -shl 16) -bor ([long]$fn_All[$fn_o + 2] -shl 8) -bor [long]$fn_All[$fn_o + 3]
        $fn_o += 4
        if ($fn_cl -lt 16 -or ($fn_cl % 16) -ne 0 -or $fn_o + $fn_cl + 32 -ne $fn_All.Length) { return (Get-GdEnvelopeNo 'not_envelope') }
        $fn_keys = $null
        try { $fn_keys = $fn_rsa.Decrypt($fn_wrapped, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256) } catch { return (Get-GdEnvelopeNo 'other_key') }
    } finally { $fn_rsa.Dispose() }
    if ($fn_keys.Length -ne 64) { [Array]::Clear($fn_keys, 0, $fn_keys.Length); return (Get-GdEnvelopeNo 'other_key') }
    $fn_encKey = Get-GdSlice $fn_keys 0 32
    $fn_macKey = Get-GdSlice $fn_keys 32 32
    [Array]::Clear($fn_keys, 0, 64)
    $fn_end = [int]($fn_o + $fn_cl)
    $fn_good = Test-GdSameBytes (Get-GdMac $fn_macKey $fn_All $fn_end) (Get-GdSlice $fn_All $fn_end 32)
    [Array]::Clear($fn_macKey, 0, 32)
    if (-not $fn_good) { [Array]::Clear($fn_encKey, 0, 32); return (Get-GdEnvelopeNo 'mac') }
    $fn_ct = Get-GdSlice $fn_All $fn_o ([int]$fn_cl)
    $fn_aes = New-GdAes $fn_encKey $fn_iv
    try { $fn_t = $fn_aes.CreateDecryptor(); try { $fn_plain = $fn_t.TransformFinalBlock($fn_ct, 0, $fn_ct.Length) } finally { $fn_t.Dispose() } } finally { $fn_aes.Dispose(); [Array]::Clear($fn_encKey, 0, 32) }
    $fn_pl = ([int]$fn_plain[0] -shl 8) -bor [int]$fn_plain[1]
    if ($fn_pl -lt 1 -or 2 + $fn_pl -ge $fn_plain.Length) { [Array]::Clear($fn_plain, 0, $fn_plain.Length); return (Get-GdEnvelopeNo 'not_envelope') }
    $fn_pw = [System.Text.Encoding]::UTF8.GetString($fn_plain, 2, $fn_pl)
    $fn_pfx = Get-GdSlice $fn_plain (2 + $fn_pl) ($fn_plain.Length - 2 - $fn_pl)
    [Array]::Clear($fn_plain, 0, $fn_plain.Length)
    return [ordered]@{ ok = $true; why = ''; signing = (ConvertTo-GdHexUpper (Get-GdSlice $fn_All 37 20)); encryption = (ConvertTo-GdHexUpper (Get-GdSlice $fn_All 57 20)); password = $fn_pw; pfx = $fn_pfx }
}
# The thumbprints an envelope names in its header ({signing, encryption}), read before it is opened; $null for a text that is no envelope.
function Read-GdEnvelopeHeader([byte[]]$fn_All) {
    if ($fn_All.Length -lt 200 -or [System.Text.Encoding]::ASCII.GetString($fn_All, 0, 4) -cne 'ERGC' -or $fn_All[4] -ne 1) { return $null }
    return [ordered]@{ signing = (ConvertTo-GdHexUpper (Get-GdSlice $fn_All 37 20)); encryption = (ConvertTo-GdHexUpper (Get-GdSlice $fn_All 57 20)) }
}
# Deletes a certificate's private key from the machine key store (CNG, or a legacy CSP).
function Remove-GdPrivateKey($fn_Rk) {
    if ($fn_Rk -is [System.Security.Cryptography.RSACng]) { $fn_Rk.Key.Delete(); return }
    if ($fn_Rk -is [System.Security.Cryptography.RSACryptoServiceProvider]) { $fn_Rk.PersistKeyInCsp = $false; $fn_Rk.Clear(); return }
    if ($null -ne $fn_Rk) { $fn_Rk.Dispose() }
}
# Deletes the private keys a PFX import persisted, of the certificates that were not already in the store with their keys.
function Remove-GdImportedKeys($fn_Coll, [string[]]$fn_Keep) {
    foreach ($fn_c in @($fn_Coll)) {
        if (@($fn_Keep) -contains (ConvertTo-GdThumb $fn_c)) { continue }
        try {
            $fn_rk = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($fn_c)
            Remove-GdPrivateKey $fn_rk
        } catch { $null = $_ }
    }
}
# Imports the PFX into the HGS client's machine store: the keys are persisted in the machine key store, not exportable (no Exportable flag:
# this host cannot pass the guardian on), and each certificate must be one of the two the receive waits for, with its key, a CNG key the
# software provider keeps with no export policy. Anything else is undone and refused. Returns how many certificates were added.
# $fn_Opened is what Open-GdEnvelope returned: the PFX and the one-time password the send made for it, both only ever inside the envelope.
function Import-GdPfx($fn_Opened, [string]$fn_Sign, [string]$fn_Enc) {
    $fn_flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::MachineKeySet -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet
    $fn_before = Get-GdStoreCerts
    $fn_had = @()
    foreach ($fn_t in @($fn_Sign, $fn_Enc)) { if ($null -ne (Get-GdKeyCert $fn_before $fn_t)) { $fn_had += $fn_t } }
    $fn_coll = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
    try { $fn_coll.Import([byte[]]$fn_Opened.pfx, [string]$fn_Opened.password, $fn_flags) } catch { Stop-With 'envelope_invalid' 'The envelope opened, but what it holds is not a guardian''s certificates. Nothing was added. Start the copy again.' }
    $fn_ok = ($fn_coll.Count -eq 2)
    foreach ($fn_c in @($fn_coll)) {
        $fn_t = ConvertTo-GdThumb $fn_c
        if (($fn_t -cne $fn_Sign -and $fn_t -cne $fn_Enc) -or $fn_c.HasPrivateKey -ne $true) { $fn_ok = $false; continue }
        $fn_rk = $null
        try { $fn_rk = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($fn_c) } catch { $fn_rk = $null }
        if ($fn_rk -isnot [System.Security.Cryptography.RSACng] -or -not $fn_rk.Key.IsMachineKey -or [int]$fn_rk.Key.ExportPolicy -ne 0) { $fn_ok = $false }
    }
    if (-not $fn_ok) {
        Remove-GdImportedKeys $fn_coll $fn_had
        Stop-With 'guardian_mismatch' 'The envelope does not hold exactly the two certificates of the guardian the copy was started for, each with a key this host cannot export. Nothing was added.'
    }
    $fn_store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Shielded VM Local Certificates', [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
    $fn_store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    $fn_added = 0
    try {
        foreach ($fn_c in @($fn_coll)) {
            if (@($fn_had) -contains (ConvertTo-GdThumb $fn_c)) { continue }
            $fn_store.Add($fn_c)
            $fn_added++
        }
    } finally { $fn_store.Close() }
    return $fn_added
}
# Every VM on this host whose key protector names the guardian with these thumbprints, by name ($null when a VM is planned or a protector
# cannot be read: then nobody can tell, and the caller refuses). Hyper-V does not stop a guardian from being removed while VMs need it (S6).
function Get-GdUsers([string]$fn_Sign, [string]$fn_Enc) {
    if (@(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue).Count -gt 0) { return $null }
    $fn_certs = Get-GdStoreCerts
    $fn_users = @()
    foreach ($fn_vm in @(Hyper-V\Get-VM -ErrorAction Stop)) {
        # A virtual machine that never had a key protector answers with four bytes (00000004), which name no guardian. One whose vTPM is
        # off but that still has a protector is read like any other: turning its vTPM on again needs the guardian.
        $fn_bytes = Get-GdProtectorBytes $fn_vm
        if ($fn_bytes.Length -le 4) { continue }
        $fn_kp = Read-GdProtector $fn_bytes $fn_certs
        if (-not $fn_kp.readable) { return $null }
        if (Test-GdNames $fn_kp $fn_Sign $fn_Enc) { $fn_users += [string]$fn_vm.Name }
    }
    return ,$fn_users
}
# The open operations of this host that use the guardian with these thumbprints: a grant that added it, or a copy that receives it.
function Test-GdOpUses([string]$fn_Sign, [string]$fn_Enc) {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_o = $null
        try { $fn_o = Read-OpEntry $fn_id } catch { $fn_o = $null }
        if ($null -eq $fn_o) { continue }
        $fn_state = [string]$fn_o.state
        if ($fn_state -ne 'starting' -and $fn_state -ne 'running' -and $fn_state -ne 'interrupted') { continue }
        $fn_s = ''; $fn_e = ''
        if ([string]$fn_o.kind -eq 'tpm_grant') { $fn_s = [string](Get-Prop $fn_o.params 'guardianSigning'); $fn_e = [string](Get-Prop $fn_o.params 'guardianEncryption') }
        if ([string]$fn_o.kind -eq 'guardian_receive') { $fn_s = [string](Get-Prop $fn_o.params 'signingThumbprint'); $fn_e = [string](Get-Prop $fn_o.params 'encryptionThumbprint') }
        if ($fn_s -ceq $fn_Sign -and $fn_e -ceq $fn_Enc) { return $true }
    }
    return $false
}
# Removes one certificate of the store, with its private key, unless another guardian of this host still names it.
function Remove-GdStoreCert([string]$fn_Thumb) {
    foreach ($fn_g in @(Get-GdGuardianList)) {
        if ((ConvertTo-GdThumb (Get-Prop $fn_g 'SigningCertificate')) -ceq $fn_Thumb -or (ConvertTo-GdThumb (Get-Prop $fn_g 'EncryptionCertificate')) -ceq $fn_Thumb) { return $false }
    }
    $fn_store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Shielded VM Local Certificates', [System.Security.Cryptography.X509Certificates.StoreLocation]::LocalMachine)
    $fn_store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    $fn_gone = $false
    try {
        foreach ($fn_c in @($fn_store.Certificates)) {
            if ((ConvertTo-GdThumb $fn_c) -cne $fn_Thumb) { continue }
            if ($fn_c.HasPrivateKey) {
                $fn_rk = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($fn_c)
                Remove-GdPrivateKey $fn_rk
            }
            $fn_store.Remove($fn_c)
            $fn_gone = $true
        }
    } finally { $fn_store.Close() }
    return $fn_gone
}
# An open copy of this guardian to this host (a guardian_receive entry that has not ended).
function Test-GdReceiveOpen([string]$fn_Sign, [string]$fn_Enc) {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_o = $null
        try { $fn_o = Read-OpEntry $fn_id } catch { $fn_o = $null }
        if ($null -eq $fn_o -or [string]$fn_o.kind -ne 'guardian_receive') { continue }
        $fn_state = [string]$fn_o.state
        if ($fn_state -ne 'starting' -and $fn_state -ne 'running' -and $fn_state -ne 'interrupted') { continue }
        if ([string](Get-Prop $fn_o.params 'signingThumbprint') -ceq $fn_Sign -and [string](Get-Prop $fn_o.params 'encryptionThumbprint') -ceq $fn_Enc) { return $true }
    }
    return $false
}
function Get-GdEnvelopeText([string]$fn_Why) {
    switch ($fn_Why) {
        'other_key' { return 'The envelope was made for another one-time key (another copy, or another host), so this host cannot open it. Nothing was added. Start the copy again.' }
        'mac' { return 'The envelope was changed after the other host made it (its MAC does not match), so it was not opened. Nothing was added. Start the copy again.' }
    }
    return 'This is not an envelope EasyRMM makes. Nothing was added. Start the copy again.'
}
# guardian_import: opens the envelope and puts the guardian here, under the journal mutex the whole time, so that a release of the receive
# (op_pair_end) and the import never pass at once. The receive must run at its await step, and its one-time key must be here.
function Import-GdCopy([string]$fn_OpId, [int]$fn_Epoch, [string]$fn_Text) {
    $fn_id = ConvertTo-GuidText $fn_OpId
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_id
        if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this copy on this computer.' }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The copy changed since this was asked. Read it again.' }
        $fn_todo = @($fn_e.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
        if ([string]$fn_e.kind -ne 'guardian_receive' -or [string]$fn_e.state -ne 'running' -or [string]$fn_e.direction -eq 'rollback' -or $fn_todo.Count -eq 0 -or [string]$fn_todo[0].name -ne 'await') {
            Stop-With 'copy_not_waiting' 'This host is not waiting for a guardian under this operation, so nothing was imported.'
        }
        $fn_sign = [string]$fn_e.params.signingThumbprint
        $fn_enc = [string]$fn_e.params.encryptionThumbprint
        $fn_all = $null
        try { $fn_all = [Convert]::FromBase64String($fn_Text) } catch { $fn_all = $null }
        if ($null -eq $fn_all -or $fn_all.Length -gt 49152) { Stop-With 'envelope_invalid' (Get-GdEnvelopeText 'not_envelope') }
        $fn_h = Read-GdEnvelopeHeader $fn_all
        if ($null -eq $fn_h) { Stop-With 'envelope_invalid' (Get-GdEnvelopeText 'not_envelope') }
        if ($fn_h.signing -cne $fn_sign -or $fn_h.encryption -cne $fn_enc) { Stop-With 'guardian_mismatch' 'The envelope holds another guardian than the one this copy was started for. Nothing was added.' }
        $fn_key = Open-GdKey ([string]$fn_e.params.keyName)
        if ($null -eq $fn_key) { Stop-With 'key_missing' 'This host''s one-time key for the copy is gone, so the envelope cannot be opened. Cancel the copy and start it again.' }
        $fn_added = 0
        try {
            $fn_r = Open-GdEnvelope $fn_all $fn_key
            if (-not $fn_r.ok) { Stop-With 'envelope_invalid' (Get-GdEnvelopeText $fn_r.why) }
            try {
                $fn_certs = Get-GdStoreCerts
                if (-not ((Test-GdKeyHere $fn_certs $fn_sign) -and (Test-GdKeyHere $fn_certs $fn_enc))) { $fn_added = Import-GdPfx $fn_r $fn_sign $fn_enc }
            } finally { [Array]::Clear($fn_r.pfx, 0, $fn_r.pfx.Length); $fn_r.password = $null }
        } finally { $fn_key.Dispose() }
        if (@(Find-GdGuardian $fn_sign $fn_enc).Count -lt 1) {
            try {
                $null = HgsClient\New-HgsGuardian -Name ([string]$fn_e.params.guardianName) -SigningCertificateThumbprint $fn_sign -EncryptionCertificateThumbprint $fn_enc -AllowUntrustedRoot -ErrorAction Stop
            } catch {
                # The certificates this import added go again, with their keys, so that nothing is left that no guardian names.
                if ($fn_added -gt 0) { foreach ($fn_t in @($fn_sign, $fn_enc)) { $null = Remove-GdStoreCert $fn_t } }
                Stop-With 'command_failed' 'The Host Guardian client did not take the guardian, so the certificates were removed again. Nothing was added. Start the copy again.'
            }
        }
        $fn_certs = Get-GdStoreCerts
        if (@(Find-GdGuardian $fn_sign $fn_enc).Count -lt 1 -or -not (Test-GdKeyHere $fn_certs $fn_sign) -or -not (Test-GdKeyHere $fn_certs $fn_enc)) {
            Stop-With 'command_failed' 'The guardian is not here with both of its keys after the import. Read the host''s guardians before you go on.'
        }
        $fn_exportable = ((Test-GdExportable $fn_certs $fn_sign) -eq $true -or (Test-GdExportable $fn_certs $fn_enc) -eq $true)
        $fn_deleted = Remove-GdKey ([string]$fn_e.params.keyName)
        $fn_awaitIndex = [int]$fn_todo[0].index
        $fn_hasOutput = $false
        foreach ($fn_o in @($fn_e.outputs)) {
            if ([string]$fn_o.kind -eq 'key') { Set-Prop $fn_o 'state' 'gone' }
            if ([string]$fn_o.kind -eq 'guardian') { $fn_hasOutput = $true; Set-Prop $fn_o 'state' 'exists' }
        }
        if (-not $fn_hasOutput) { $fn_i = Add-OpOutput $fn_e 'guardian' ([string]$fn_e.params.guardianName) $fn_awaitIndex $false $null; Set-Prop @($fn_e.outputs)[$fn_i] 'state' 'exists' }
        Set-Prop $fn_e 'lastProgressAt' (Get-NowText)
        $null = Write-OpEntry $fn_e
        return [ordered]@{
            opId = $fn_id
            epoch = [int]$fn_e.epoch
            state = [string]$fn_e.state
            guardianName = [string]$fn_e.params.guardianName
            signingThumbprint = $fn_sign
            encryptionThumbprint = $fn_enc
            certificatesAdded = $fn_added
            exportable = $fn_exportable
            keyDeleted = $fn_deleted
        }
    } finally { Unlock-OpJournal $fn_mx }
}
# guardian_remove: only a guardian EasyRMM added (its name starts "EasyRMM "), and only while nothing here needs it.
function Remove-GdAdded([string]$fn_Sign, [string]$fn_Enc) {
    $fn_found = @(Find-GdGuardian $fn_Sign $fn_Enc)
    if ($fn_found.Count -lt 1) { Stop-With 'not_found' 'This host has no guardian with those certificates. Nothing was removed.' }
    foreach ($fn_g in $fn_found) {
        if (-not ([string](Get-Prop $fn_g 'Name')).StartsWith('EasyRMM ', [StringComparison]::Ordinal)) {
            Stop-With 'guardian_not_imported' 'EasyRMM removes only the guardians it added to a host; this one was made otherwise. Nothing was removed.'
        }
    }
    if (Test-GdOpUses $fn_Sign $fn_Enc) { Stop-With 'guardian_in_use' 'An operation that is still open in Tasks uses this guardian. Finish or close it first. Nothing was removed.' }
    $fn_users = Get-GdUsers $fn_Sign $fn_Enc
    if ($null -eq $fn_users) {
        Stop-With 'guardian_in_use' 'A virtual machine is being brought into this host, or the key protector of one cannot be read, so EasyRMM cannot tell whether a virtual machine needs this guardian. Nothing was removed.'
    }
    if (@($fn_users).Count -gt 0) {
        $fn_names = (@($fn_users) | Select-Object -First 5) -join ', '
        Stop-With 'guardian_in_use' ('The key protector of ' + $fn_names + ' names this guardian: without it, that virtual machine would not start here. Nothing was removed.')
    }
    $fn_hadKeys = ((Test-GdKeyHere (Get-GdStoreCerts) $fn_Sign) -or (Test-GdKeyHere (Get-GdStoreCerts) $fn_Enc))
    $fn_name = [string](Get-Prop $fn_found[0] 'Name')
    foreach ($fn_g in $fn_found) { $null = HgsClient\Remove-HgsGuardian -Name ([string](Get-Prop $fn_g 'Name')) -WarningAction SilentlyContinue -ErrorAction Stop }
    $fn_removed = 0
    foreach ($fn_t in @($fn_Sign, $fn_Enc)) { if (Remove-GdStoreCert $fn_t) { $fn_removed++ } }
    if (@(Find-GdGuardian $fn_Sign $fn_Enc).Count -gt 0) { Stop-With 'command_failed' 'The Host Guardian client still lists the guardian. Read the host''s guardians before you go on.' }
    return [ordered]@{ name = $fn_name; signingThumbprint = $fn_Sign; encryptionThumbprint = $fn_Enc; keysDeleted = $fn_hadKeys; certificatesRemoved = $fn_removed }
}

function Expand-HvText([string]$fn_packed) {
    $fn_gz = New-Object System.IO.Compression.GZipStream((New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($fn_packed))), [System.IO.Compression.CompressionMode]::Decompress)
    $fn_out = New-Object System.IO.MemoryStream
    try { $fn_gz.CopyTo($fn_out) } finally { $fn_gz.Dispose() }
    return [System.Text.Encoding]::UTF8.GetString($fn_out.ToArray())
}
$HvRunText = Expand-HvText 'H4sIAAAAAAAC/9y9a1vbVrow/L2/Qm/auWRPbA0kaZqaYfYQIA2dEHIFku69CZtH2DKo2JLHkg1MSn/7c5/WUUsG0s7Mft5ee2ewtLSO97rPh8Os7h/W83xY75ejLOp/zOZVXhbRm7TOqvqrb3bn83K+Nazh2bt5Ns7mWTHMos0oPqzLWfzVNzP4+5tiMZl89c1SPt2M1r/6Otr8t/wHA1+UVT1fFFFna+d9f219bb0Xjcph9aeihBX9aZyldV+aJNNRdxBdXaR1lEbTcrSYZFGRZaMqqssIu6jKaVZf5MV5BMtKo2E5nS3qbB7V+Em1mC/zZQaNL7IoPc+Kuod/wgyqbA57EaXFCD6awzam8zqJtqKfy8W8SCdRXtA38+w8h3ncRJ2yyKIfDw/eRst0ssiiGXwM3c1vetHVPK/rrKC+xpNFdZGNokUxwt6jaTqEuWX9qxwObgoTu+72ohTGn81hqcMamo7LCbYdl3MacZxPYL5pdPhfh0e7+1E1hO5g0aOoTqtLXHHVo5FoffgsiXZhkOgim+Cc6vSSPn9/cHAUFek0G0Svb+DFx6iDvdPf/Y8wAeipyOYwm+2LtDjPos5lls365bw/z2Bj6qgc427Su578b1Jf190I5rm9FXXSItraibYPafPKedZNoiPcsLKsadzK3b/L7AYGff23N/uDT4cHr45+2nq/+2k3rW7e7+9/+vN7+OovsqxM7cgf3s3L83k6fYU78gevcfLV19AfjihAQfuRF8PJYkRj5xVtJW70MsdHeBn6P+X1RdTJazi7Ec+wGs7zWR1d4QuEhPGiSiewmO10MsEGFcxnUdDlqrjVrKxy/JlOYAbp/HwxBUCoAPwmN4MIYCypLqAfswfLdJ6nZ3iqsKd6Yr1olsLiMoRVbiuTH0Udgf0/zWA6+XUyu+km/77b+pVafvQD4CE4k1nnm3FxWvYi/B+cejf6/FUE/+XjqEN4JurDZaFGUR8P1XuYvDs8OPsZoD/B3gDY8qw6Vp2dQG+wfTVcQ2mt3kS3NIp6Rwjt1pve2/LqKLuuZULS9HgEiLLOoe/B4EM9hDbJUYkItTjvxDfwX39/vz8aHb1+PZhOB1WVjMfj/4570fHhTVVn0+SHSXmWTvJ/pDhMsr2YQK/ZXjEuob+9go63qOVxF6b0NeARHC4az8spgYDCKh1AAICCSkQNOClAbIA43pVX2fwQLvAk+i5KJ/MsHd0A5gCMAUinG6VV9OFom77ijURUAZgSkV5ilr9dFnhxj8o+rPEIhqdjWgYOJ/s77ewyguseHVe0ESfyBN7FsX0E9Mmt6YKbARCbXfVObAm7+6HIkdSkE5pIVzrAt1V9g1dhs2V3d6BT/OaQmsEGb41+XlS11WPUP8Np3/PrqoLrqb9tg4p36bzKOs5WfNnx96w1IigETgfnhzDqHg/+qGFXGqfIW9pyhHXLSVmnUf9zYd25fa8Bb70E7EzzNusq8bjx/XY+3SuA1CJ70t+epFX1Fu/1T3nx9MnpAWACGLU455nY6+iYs+L+kjcpj/RhhmN1mxBH1/Awq5EWzhjLAKlORyPkFAD/A/cAFKwkNBThjePLShSeSMmoBCiFWxZdpMsMv7jJaqahSJKnKeH7CGlldD4vr6qudRUPPURpAxaumKHkIzISK3BnK5p8q9CkwY+0j5um2+g2yiZAuj5HW6NRfz+bnsE8+3sF8Ebcp0LPb4ENke5vqBPdm/OKOzXd91+V8yFiZMZ24zybjIhl0HsKd5RYiIu0uqiR/EUdRT9ovyvTNq7UEeUZ01F7M/GrV9h/2246W8irQvQkAL1dTiYZk+9kbyenv9L5zYn6yvkSWhd1mhdVR3fukyNzAnLXGjQJHzjX0Cycp6f7DiOIw2xYAnfyJp/mgiRgzXlR04J3snEKt89GG8jNr7UA0ZIJMH0+GBzNb8KYDvgM+rvoCsGmbvvndbTmrb9oYhiZEtLir6M+/OdwfgMkYsj+Ectc8iUvi17kMdTAcMMl6yDXZchbl/oTRu+qnCPUKB4tWlQALWOipch1Jk1c9H5RvEnPsomzXmQffZDBZ0z7mFm2KWAsPHPsUUHzDXPQzjfMMMfNzcKvQmgTpvoyrTKPcdnPh/OyKsd1QjgyeS+b+rfsBo4TMCZ9BL86rU1fA1qEtm/KYTrZZ2mk197xxzy7gtbq5/NnjEg1Z4/nCJeLmBNmmUHuGQ6zqoom8AVeeRFcEIy2RtO8wI5SkBD4ZvdAYIMDg7ObR8O0QASL8hNIZ5pJIrGKeaQLkASsc90rgPFG6pSpPVMTbZywRhPHJ/TscHFW2ZdmlsLkUUT2ZZE4emwOSrU+w6PZ9A+LXuNcDSbBxrhHm/qzBE8JRsdDUgMD/gf+Hu6/g4Acyg6d2BiqOZI94hwJ7Nvsqi+4XVAfIJIF7O1NskUnhLhtXk70WavXLV3C57VqspOxmFTOD0ejCeD+aSfeGbzb2utsbWzvbfxta2Nj4/C/utavl1vduBvs2duebSAGddbYoFWg/y6bT/MK9RjbF9nwkuA1Hf2EYAT9HM0zIbDzyp3BLUBcDaLy5y+el9ffV82/AB9lKI7TJyjTRX/taPhTNPtSBoIhm+NU3Q1+mWxPysowz9Y81RsmNUB94doAM/LZmr3+1MI1CIkKfglntN0ZdWPgwVlZTugnba99gx50J+5/3WwUC1MgSsYSidWP/vNxFOsusHWTJK++hnphD9zKo6zSy5Ze79xNe/MQArzj0NugF/PNOJ3IjgYQhEOYsaElZF06EKJaIc6xF4EY47esgS5M6yriWEZcheAsrUw8LKdToBqn4zSfZKM46sRIdvB0Oz5BjwwhBwgwSjvm2IH9mGdJrC4OQePd9w5X17h5HkBYd8+Fh/fZtFxm//bdlJNurBumvZNNMrVeRJEdfccZeh6wWOs0uD9kZqt/5wX4a8c9bP2YjxMmbE+0G1jrnSsluedeKLNFPPknXHtL4nfWrVfNkzYzWb1slOSEGa+CWm0Qmkd5dRmdZUjm4NUNa95J1DwvSXjzxODfunvuE9SbPHw/V92bfyUOcsk48lfu+TA9OiIVYTuHjp/8LS9GwPawXqfr9fsKT6uFObhsQ1/pSC3ux6osfiuc1y5jYLQHHqDzl23KrYZ+sl6tn1TitojSr+bltI+rcRUfztrqrhFwrkDaYEmVFBdzWjYpaEUaxbOdZGNSHqG1hNVBiyJHnRbMYr6YZN1BVJBS6OoCrQ9wRUSegW9B+LWvh0szWiWZh/BchmtpoPvVrFc7FWjwQLaQTxYtuPad1UKfiPEO44EHP9rH7zurIGlIZHpEhFujxeZtqrLhQ0QgGrch/7i8ez5i7j0+7K/3v+2vv4h7kfz99En/22fP4q4voeF3AEWrZ/IO1jrMZ+lEP9obAYjk4xygRkZu9Iqg9eAF8qP3+GlHpmYUvas+fJ+fX9SoPn8Fl0ve3Pml8+voZoZah63JpLzqNlYDp5VsjUZmfh21xm5ApFLXurn4owvUJKIZhAGJQaQXWcRDabYEjnpq/K7Cj75I+OWjqS41QhGSEFd8TwYRK9fVBeyzrqn/Izfr+a+3xfjqP94Ka7poUjiP36btWjlHT6HV8VvbKIUR6y7gwhu1Ez3AnNOzqkbVH6IKVO+w+mdOf4vdlnZLEGhea22xNK0SwJw4fGVQ0Eb0oZiUw0u1F4Cm6wq/PS+tzXpjtViJZqfXctcMknLov95qa7Hq2/OyDiAr5xUOkPyU5vVBkXWersF/XQ2Ixw1g2zqDpcOO8Tx2r4fZDFdz4naKPI6loOwXQmfPzcrM6pKdvJoZ+RD/+115oLLgg9TOGPD32aK6SaIj2Iz0PM2LJO42FeU8O5sxcY+VoHf/Wi3I7Oz+NfBHkwxIFV9Ns5+fhUOALTq1BOR9ew/ovuL+EbEnexFpNBVIsu4TrjH7TKjbrKEPl5dWl+TLMRfvjPQSuiITERxHUZ6Voxs0hQBMJmEtAvxfgUa6B8PlqjuIp9J/T7OOvxxEf3/wNJBpjT295yFax9gAZYWYHPj3mBZxLyHBJhe3DMXuKRcUz+2GLILoe4Mvp+K2tPb991HFpqVo/Sz51udy8LIcXqRPvn1O5t5Vckx1kVoWcU1gt+c3sxp9YGYXN8nh6y3oCogqay5kwY7c1zl+mdfC/WZzNPgo068MkmzzjXydgoSgzxImk+wWwxLPE10kjl69QOHx5Q0g246ebrcLxzObpEPgJfvIC8Vodn2DvgvaMBwSrXFYfUit4vUrOpQQ9OvF/VjmRf8dav06x7vFMp+XBXrewIyhH/4e33Zi228ImbROHGJ5carBqWwNJ+xDomnizuBdZ2vjYG97b+OVUXWb36jsjhCLxOUl7gxpp4vzmHw24nQIdBP9pcorxB4lioYIUYUylUAjl2lmDxEQHbitZWBR0sU8m6X5HMDzDBBMXWWTcTdZsa+HNULMKtQydsUK/szVzGq60iG8RSfRf4PEO53QD+6HXiD/F4kxNZvbRlS9OdY1hh2S4WHvA30aTwLawU31EULpAT7qHD+Eyz7pJiSRulZj6pq0zZrhN8bQxlslAlgLo3PmRX2NPg2j8qpCjwPxPlzUZT8v4Dxz8vqbpOeAR/a6RHQy9kWE1hYYRNkoV/4L4iuIILCBgirREoEL7anARke9qo61S6sMOcyGw1L6c77fUfw/ZNxBUIY/8E2ROcRfrki3ZfnqEdyGFn1z+3V/CESyIn8O5wptD2eTXEHlO35ogOdesCtdtQGwokG4jD0Atoj+pYY7cBeHsKk3/LHdm+X59DAZVffpyKlKfFptnAueFX8vi1AXZu/ADKRpi35CIDQ2QpN9mmQ30acDuPYOpVFYm+cpli7SgJHWQvztANFtqpNWHjWDiRz0mywd+2xyUV4JBBoiHnWsfcM1i+0R5Fzt0sWWpZD8iHQWiauitSJBAmXtNkxfOLpShPGuuMp9/rc5GzqV5nTMdj9sYizDMfUEBhjQoPBM7OBs8cYWV6XUZaQW7qTCNsfs91r1fD9fpl/ALA9J3ANmOpvOyFurGMHoYTdg5tXZ6ZcQbMFfdZNorxYiCf1PCAcD3iwuWzVv94BdBBQbMEc5UqFV0JgczfPpbjHqxJ8sznvMly+OPbZ73LiUOKJwNvCO+Bo9Eadvi0luswbmiKwYlBlvNQgsqV3ZpatvRRNEh7A1RT25QZyUF61adBoAlbUd7aeEj5KtGrbwDPjNKuqfaT8kD2hNI7pMM3RQegc3vmays9Zm53SVgOre4FKS3b8voGFHTgo1V3SUyPwCn1qBdDIYHMxHyKbunRflPNtOq6yhzcMu/0pnvH2RT0a/ceu6wHsvkLo0nKqsNan/WrAzK3X1OrXS1vn2a0fIOSvJe7HHLjsqyIBvZI9tNnVZumpuvrc6ZEJd3C7eNHLTaij0FrMVBFj5xDl+LPfbXej3QXsL8Eh7e/f+LWa2ynuFtsD3J9DGJFdJ6ShdCAgPMaSkQpWKAkT2VrgvONKF0lfp3eFeZdiRFeDTJAke1HiKz2BHnscAqzNREgZYYDNJSicxANw6zq9RTCbiooyGaPwSUnBFfyNIJdFLthvmRpbmGI0ceddseFlZoMvUhikKxllYTmaafsC30AwE4z7Q514kKgl6d4bCK9MUbD5n7Qq8AjGUX25EKgyEHNmya5wFxld9T5FEIH2N8rEEU2H4xTsKxsA7YPnr47Il1Ag1jibUw71pMNV5hd6N6MR4yToFCfqoK+MUSVOF05t1NyIg+h/TuRA3agxzoAASE1FCP0RdxxOoS2tUszdR5/USrfUXKU1MPBpbRMZt7tAhiUzeXKKI4NVk6mAMj3bSvjUaweIcbj8nA4dh9cyokT2YEq8E0OjoftW7PQKKD5tW5edFIxQnI000t+hTPIkbjsPTM2E4iWPNjD+/e7/7au8/b3/9/HHr/e1mHH+Gvb2N441fx/jj1d6bXfqVbgbl2I6NHe0Xv467G7E11GMY69dy89fUFm4fItVu5OPOr6X4TWlRVmRZ74VIsXH3M4H/97eNqUBnHZ7LKhFSyZCOEKmkyLgXkxgpciRs1tb2m9tVg/56tnncYLBZHYXb9evFZqui6/ieyjNHE/brma3civs0ZUu/1emG9uXXC7UehgSzngSNzLRJZ6i+NsMet+naZPY4kW7cDOHQc1NQGDNLz3fLmjsBp7yUS2a9pHnql/YbBt+evor2OzqtXlj+N81+jc0VPx5epPOTp88bASJHgPi2VMScg2AE6XRdB+hO3H9bAv9P2AH+LPYKvDnQ4RJZgms4a4p6LSf58CZ6eTNLgUb0pa/okVL3qQdAfx/FjUkdzHBaISu048B/qFTC2DqipXgBEytZFNIPspE/mzNSJzIgpvNedJGfX4DAGs3J+NoD0slBZBOMA2B3+VwFz1A0LL7tgiA2QcIIgKcix4i2ZtewS5MbbYfB9TMVy0u8HtGzQUQLUctCajFiT/5e9B2whjpuVplDzjKQpoDHmU/TSbT97kMvgt/sEISbiz+mIFgBkp3JID2JrwWMey6kHiU1mIaEqZ6VCySf8yyj1aAZBfpBOl1yUA5+T6wBzp2EWNiec9zAnOU69jmv1dNOAfs0MLtLe0FmGOJwKcw3G4mf30/waGuZ5hOipdQ0jVA9mY24JU6nKpEu0wYPU9d9g89S3YkgELlkT+Cw56zEcbK1Z+Q41PDFUYFUzj2yQdz5QBozfLd620ikCH2g9Z0UWHyY1RiPVQHCwvmMWN4jUw41ZPc6aspQX9mM+LqEntjeNlbT47WTxCyhP1ROP7LQhsIDX2bXLo/g2wGY9dUcfzeKRQ1rOLZPy/Vk7dMMf1f4O4E+Y0sRXXN0PCpJnAsv11pwTqan01drcGZvNFiKYIf61NQ86n+osvneyFE9vynPy4K0U4fZfJkPM6CxvLlofQVuZhK9ZpRhKQb5wEKDqcOE/436+3DL89kkU9F4VcSCB3xloVWMpKMoJNhoiqqcpSiq/Hc2L4GUk28HCTl744PiZQr82Bzjt/o7gPLQnLw3/gFO6tx5Z9CPo3z34d5ZDUtS7mUNmBQdaNZowgJU9cyXxI3WT2Q/fbPvRvkCFhbs9M2pugDQVyfgHlVfpuVPUgRfEdY4mO/fPFNrQmxS3Ype7h0dRj+XZ2KHivZ2AOej46LitynQh8UTithgvYJIRYDDFfXTiRjgMkXT9AZplgRQpwWbwaSHbkJYDRjA6mieFtXYRBIhVYn6P5ZneygykmyAYIqXC6mANspYAty3yTpPyUTjw4JVh2cYx1aVkyXQDIpcwpZEdFhsgObZaIOML2OAqRE+prPpRdqmkyFX4ElaOHmY5ktg3+nU90Y2sr9KyaDhEBNoEbC26k8ucvyC9SnOzpj1u+wJ3M/ol+gnFM6VNvizNeJpQrsYGlNr/Wiat13nIsM8fF3M6vBk+AAoQdOu8B4gYcIa7PKSCeYorVP+C8V0/gt4hio9d0glamaPy/kIj+bkr5+jUnn9l5cbkcl/olKhbGAgfipN8M8NPjGVMyXkVFNe+saCeaI+socmdcKmnvJGJNNVLhbyyyhvvo7eig4O7XtnmWFZBsgPuhFyV6nmoEqEVFG+aDiVFCeYLYUg9CrNa5KUgUVKHMWV0hltzWY75TTNEctvL+aowuPfKKLswN5oS3ryennIExOpjgPaBHPLbiQwqrTyELZYL4A5hsuFMt7Bok7o4N/kBQgTu1uH/4W+LD/tvd0/2Om/3z388Oao/3GdvZBMqGzTu5chAEWA2RyZ1v5ONgM08KLrsP3a26mzEpxsUFQKMgYK9Zn9FX1CIuBaI1ToHWKXjp8wQ4kXFu2a3ZEcoyFRKTtPIB8HBwBvRoHw46Ld7XppG3U9i64TN+xPBRMWNPIarO4/5L3txvovA7H9qzMa/HcsOTgA9RaLKYg1pOxBVr4A+nA6RB9q0tt1HonT1Taccz5MJ48Qfz8SXeHpUD0FikMOFMCqX2TphKJeSUKoKQQ5nWcirFQ0YiUqS6EALESp4OXhdDQB+oLEFoW8q4t8eEESUnG+QFwwS4eXIM4A9p7giAFXI6BY3WDaj10Y+6EH4B9w53ienWfXbIkhwV5l9JAdBzIYd/7jz5vHaf8fa/3vT7qd/9g83ur/90kXvQVO426QTAXj3H9Y5KPfPl8bIlvGRkZlf2sbjyJNB2dng+FwMBoNsmwwHrOLTsxx5AVI02mF2kPAWIQlA9PeT4fh9B2VT7OXAY8p/WDQ6kLlENQqeZMV5zWrmtafaKNAxQ68a9Z/8ap9km+0cq6TJHB0/983dGzfrA/k0pBNAtAoBeaTXxwHBCEUk4Y/raMpyLvR0973a2vocYLaGJJiJRKfkCUq7ycsvRcgUlAflZiUFiNStM9UrgfqOAzRW9j2i0GkmVIlTC6WTXLx3DmDWp8BSAxPv19bU3RO+UrWCYb38gVZ60VPX3z/HTnEJkkSSAFQK+Z5e28/wuRl5Qh9S7kBEpVBtIaICL0qe9Gzte+fKyaAguTPONEW8cSMfFSCArKYoKVvNmPPMEAIZ6i1Z0x0xludeGQQuPrtfLoN4xrrLf5Su10BH62CIuzn+N/TJ989f7E6gkqlT0CXtZIWwZnLcAna7sGN9Waprr93u2Yb0OkoK3Kv5/GiykZun4OmCzIyQSlKrRzKNkVpAfhVb9Tv1txR4avTajHjycOoR9itGlrxk9oHS1q6c2kM8fTee8YrSy3xRGxA7Z0/cztfTk/R95pmnqnsLGzJXZAtTAtYatT2rr9tdI1UMJO+l/m8XgB7Kknv1Jbn6FNN7fjoU/bKwONpDOABU15Ui/E4H+bAiZ6yclHGwhRpXo6erCgX5xdKB8kmocAQ3zePl2Q3a9uH5WLCPPM4t2yNuiv+d6XLvDlBvNZwhMQtIvvqKgThISIKxbOA4AlrqFkEsa8yziFTztVw02vov0ciNwseQ9jec1w3OpoiF9KNSNPI5ldSXs7njHLhO4MxoGU2z4cwNk6QUYuSS+j6AJ4mzmaUV0A6GIUw3k5Z3lUOqSnHh2ZDTHWoQkMDyIYjSkgYJZwC87epaHYtSBWeJ9qd3EHo3AxlElSPAT+o1ZrElqe1cbFpaoaw223ZLMxrpXA5fxZqoX9YXJDnyy7hNB+KdAHofJ7/I5PgJr2AWFNuHIhamzQWO4zRuv9SdOfNnQysZf0Kr0Jg1tJK61ZXNNULZBqrWvrLsy+ehZlQqtX6lMZkdd8glIEwPMx2r/Oqrvy+M34axVs6HxVpgwj/sDggxhJumdg8g0jtjtQEUBkTyOKNbQOtoUcd3eRMWthekYuJJdHWdEyZEFz74SRjrKZ3wNBzJ2HTPXAWnoLoBvnhIFIWNIokMT/h9u2LqMzMzBGhSPRxmCDmBxrF6j8Fs5JlkzGYiE7sx1GWk+pUImgHAtvATeYSQkTaFFQPRgeHEbsDsOs8KzeerK0/78H44lTuuGZgz6JX/CiUSRIgwf8WMHdS21esXPeSvmHmWSvv0BRpusTC2eG4i3yCqg060s5DM9x1k5f4/Vti0hwo5377kzpaf/b0+6cecJfV6aKwORK1yVOzKk6Rq/Sd1mahuIOS5dy5WuwajQvY52yq/TdwLYy6nQKOtNuIDePWvDgR66n27yd4UnNrHgyQJeYO6OhJ4HJxWBJbgEvyy3KoPHLl0Hhey+m0+iK/ReyQYswV3wsP0NqAwImX+pm38xe4mOUpYi5REnirvAec5RrA8Ht9CgJiavvt/W5qbvnOMXrlnWTtM/MJ+ZzU8JrpTwXjKd0DczdKY5ECZpyMgDsYsdl0bwenSF6Y8v6HD9gduRpxB+dZXWFA1d6I9fbK1owmasG200VVswr/LB1eYmJlmkNeWWkTh+T/BqOwon6Y/T0oBB6h8bhGZYGvELdu4jnewnNoA5h1F/2AXdBWrzTS5R4sVHve/S3kyZLuzps+Dzj/j1Nv9qsTKJw7cqvZgog/Nm5TdO6o+Rdg+YRDftzHw5GOVrslOHiHFyX6e9Q33LEnPsMf3hySsafCXNEr1Pjb47KFinxpmLYxPnJ0KVPi8rq2b68Y2Nu9KdswFcgt7BXWthCtfZdmCWXIMNYfCWENR7Aup2EQOCRB+g4g/i2HzgP8a49etAN3Xgt97sGtoTxuM3T6/mduT5HOqgsMff9XbNBQL+lBm0N663SUzkjUJ50kdJGdi6JEUZFyTNj24/4AYLZG469gUaBsZaFNsWTsIbBFJB6J3iUrKFcrN0pC57HFE6CFf5y6qCpsq1xxMJa+vnvnIb3NanSRlQlEiMp4EqutlTgKeVhSTMRxf/3koZbLh55vwRPVZ/Ubb8CeOeR/w65bo2vW6n/tzofuw0N2H+7YT0oFqcpATKpSuaDL9QHeXRJDi8INNU4DXROBEkhHw8miIh8AvGnVBWYphr9h5/JKi+mkgAGeNxExyUIMlEHAKMtQNi2vos6jt+XVI+bGJIhQbitMB5Ofkq83+WRgMQnFokU6t7yYM9AVLoneGvUMmn/n5RTmwaceVxHHaRj0u0dcYEoOECim3Sicgep8NgWwnp+99NA/MR3XVOrCQ3jpDIACixlUSEfXv0X7FaY1Jo5xWs4zFNvgyPOJVcIDiSvby0xvuEjWYvGBiTeK8GOA0K/ERT67IpyY1uT27+G1j1PYVIvMMGjbdyofOfRFWafkEiRBAtMQ+SjB3AwtLBgW90mopKRT/7R8YguF+xXwISIxsEQofjdoaY/6r8i9JHrktECF12asc4MN5BqL5xu6ShOAxI+al9a6s7DKcX6+4DsEkKPjuEZ33k3W8jhSlLpaCQNTmymGQfl9NvY4QfnMa0dbv+mgQN2BM0PTLWX9NmnTjOyV7BXjeYolNYaYtj6xTuzEJBa9a9REfQMbZsXWjfYpjmYz0pZTetBxO+1F1qF1jtf632/1X6X98cnnF7d9++ezh/xcf3Krsuw6/ikyqeRwQSrEVXbBFoBXPfwwLxez6hiQOmerbzg2fJweCtrzrpSbmMJnxcRJ36YyDSkX6IrCqNrxdFW4ozW1rQoQO06OcyihDsObngIfvNnVtkbj1kCuhUa1AO5e2YAC5g7dLBHRnwJai+hVmk9KxMMykrx1lTDefkZ6wvZEFJFZPQ/VakPF7vpJApQiOLRnnCzCY0IkjfYW65P9XZTHJLcNJYW+DVvKNUEhUxrCl7h/H2tSaEUH43Hg+O+cH4uk5XgcN2eKCo7Ts+wU38J8ERDrwKThNetFN7Q2R58EzVxUXnwoJuXVolCr+RrYif1Dcok8Q9PM/BxOoxdl16gvorJXc3RsIckGfw+IU2Bim2IedWUhQGGNVVvGRFSlN+jh3vNCvLGuFtdsUJNNGtf+5aK68Ta1Lff1R8pxwPM5MNNhRVu3UYjB0alXRtld2fYXOpq3QO/jVQ0OLp1ckQ0PNAeFBEHnbVkHVmpdV3wbvqrG8KqOHm8mMDwTigKUkmV14Aon0SsKXRfsgd68Bhy2kL9kHg2DinC2lJTyIp2M+xTlq0x9zF7OL9EcxEwt1VcTrouUGcjkYsBh83z3CtTP6chRs/aQ5w2cMFYLqbp21KvyFRzwPAE0V8e+sgkUk05V2s2E88FhMKZiHzvP19TbrvCihA02ZGK8bNgijtmQ5ADW+nCANizHQRgplonTOmEpx+GjPHlMPiHPtUeIeroJzywugXd8M1SJams0ko/sbo3IBoRSFXbhmjiMJDqKSjnWJm7cogokJjagTLYvXxtOhI41UhS2D7eJteeNRZGpSq/bqyCCc7y1tHIAL/3DCaZT7e/D3cjVQX+7tub6mht3GYm4JVBD6w4iyJ/Ls4EUHqGhWFjRjjQkdpAvDQUOocs6dUJ3S2WKkBJ27O+Zo477Mzvh/IzO0LcbVk4mnSdZ1yPxBI4fyzPLh5n/dNyUl8pwZN4nnNiwmZxovmz4U9t+xrRA8bDd4MmSCVznSrP7QbsG7EObvRCa3LoyUWziY3DbPMuoeMfGsN42uyh8pe5Hm5DllsjBYWLDbussyiuWThjcrF1JM67Tb0oofYqu9xxsQUoT9/bvE4SxM62OT/L9y/eKZXmZoejHzZtOZdw1gDS917EYqrkbvGXFQQVvpx2GqOGKJyP2VwyHqkw0/rKcLFA3XpRFpvQXFYmIEl3P8YUvkqcoQM+VTZwC9im32Bw4ahKUtTc5ZcyZZilWQaSsKzVxDxRT6IZTXJAuhrPA9emzIWZHRv0kOqtjQaoj8l6hSjDW+KxYyItLS33SY2uZBGHwBa2vShWqCKPLgnCZis5ychrJG0PSNNrIxBfCu6e4cyA2+0mv33EVEh2Zp6KdkPvS8ObTBPxI+wrCCT3VPhEc9w1LIW1tFP8P+sym/X+cDD59cvw2j/RWLypBcao25WiOUa9AkWuyiFfR9uBTw0GCprAH678+GG8VNx0KxQXm/a+d+BhdPU/wn/+D//wR//kP/OcR/vNn/Ocv+M8vmDMPMfiaM33VK7uuPpEmwblTcjLjHKrT9FgeKY516F+SFsdMT2YCKDx35zHKdaVcdyL0opk4CdOL4KGgl5CVfsZxBl3vts2Fz9PNF++d5ijnAfC+NJjbV3jVHeA5ILcswQEUmKtSHGi/INTrgRyBV8tZepWdMwZCtZanA8I12R6wJkBPfxNY+1OlF7ZAEA5Gs4D08oB8hzjzD+ZkItvtblEj/6qwvitWZOfIzNrDhyq5YbO+3LVfUWVy4mzUlqCdDmDArjZN2w5TUv8X4cXxIKRqd9oPpZYcsakUsYKvZoh1KCJbucalEftcq5hmCmqDi8VeHmXRlk40CSeXcTCRkX2yc4f3TgCl3cynU0DAc6yZ1Y8fkAbJAtNcZ/ZSK5Uwbr7RLM6cZTgXHX+kHANhwg6cWReNQ65Wp/HEkOay2EI98pDkHMTkVjItlFQRWjtu0hDq22jbPokTzCfl8wgQeM8vlDfH63Q+inbgOmE2UcMbFQc0ASuPrgOppYJTmGdXEh6FMlSB9B03TiE26X9CyYRKlUoo9KXmtdQEWewNBbJRE1+IoJwVGSu4V5+QbBRd6gdkZH1I6/988fzuE4utBHrOGZypM5A1hVJ8cTu6SMHzOfuC8zlbeT5tNwwTLKBpAxCF8txCJ+aSU4DilvhXiwRgT3ngejy3VSZbjUbbUOn/dESm/wX/9x0+7LqItdAaR5Xd7+GzvbXsnJPLMHVZIxaEdvnBRMLq2QUreihfOa3vzKBHX947g157Fj3cyzNYyaWXWuyfnFjP8EacEe5iTq70wo1jCkdbJuiquLUWls5NAhsH9GqYMoPu+qoki1cXN0rY1Dy65kYdDgVbmjpxlgoOl3QqkkSsOxWNwitMO8LGOmXDZCquWG8yfpYqiR7ry+bnHIKxvob1TIdinCXVL8lcdEOfrEU/5C8HWh6ZpRQoyC6xH/cpvxhKLnj6/FlCk6MUR1R8SdmnlWKYlIY4OWVFrvJ/8Fhjswp3IhS9RWcK51dl6ZTVI8CLFcieSCQYKclEwLBlRyX2ASuDJnLSdEyuUF1MlllApb6BlT47xIl0VqfOvCcrTTKHz0o7aoBZNYSTKqdsCkZtQF3WlGrjGBHpiXDQR/jwEPZrgzfLe629XBEeaP6iaNVOAqzxweo9RpteccyJbM9Iudn4ez+wvQwqyjZ3qr8BKenzoz/j3Zn3KSrVlvD+8mjAeepwKh00qqAwpTnEZ90NznOHhQUw7RGfZE65akQvw6NYqpVZFOvRkaqeZUOETLrnZ3O0FphgjgqbS2pWCtzbOjzis2eZWzKrsh6Mk0siXwsfnd2YBHXEWit0UusiS+wO3kW/UEmXkGoXbirANNddG9lRwtn4R+Eb+NV6OU1YU5S398SW21XLwWCvegtTOZiTDGLEyoDF2+pHAyOBlK3zXQY0ZXwibdC9Mha0Nd6xOXKhQXzNc4Olh5YbrBeu6oUeCINTkC5jrXVIuzq079xE90kWHtKv6ItIxxY+JZpbqTLEW3jGJQakDhNspdZ/PGV9wX563TkelQsAyZOO9JcwsvgToHJcuHr7ZO2HlxaXz3d/swliRq1jz9lkEiKKYqMaHJLwT9/quG/wfpuGk/JXdEyfSrcua+0yVuM5hcbbUEhKNbE+1u9G9kua2gYTRfs5jx8ysf5ex6zyW9n9uRtt9t7ZckeqqZLSr+vnBBIStWQr81wL/hI9aJNTyS+NipSNMC1vmHvROE1kHT8Sk52ugjRWFeE+Us0Hy2GKY17YrwidlwYRMbMXKHjqBGvGH6yKFoSbkT3IQeCmxjsfd3p+O8y0hktYFGldp+QmqpOaIq7Fviul61hUuBSlTkXMnQAzDz3TvNk1C0sPLITWdD5f5hhimKOSFlrfDqLltGctCz28Rkt4a7zYVBUMbIbaD5wAkQHWVi3qCqMHTRZYGqgapgXlSsDcrfyd4jzVqmBXyUesJ2+IRi2KkdmRUZ5OShCuKmDrKrsqFOqjUbj/IGEBH6qsmfzbffI3Wrf9hBJ17oUe2p7996I3wcxnpjg1EY4VhELfAlgHiQFVInmDK1XpFovFKiWBbnUsb05YA2iNHWjyeDPEfSE4yCxxhzaiXP2U7dlgfsB6RoaRRk2Yjxcj5APbj6NZOPc+W6MWA9237olFzKSpWbVlF0MuNawqlleODfb1jlUXgk0BjWRMVgpqbwDvKJwpberWPimmZ7dNMN9GlPHPBnTXcO2QaA9IlPDOp4OywRonZ8yJ63j+zAoIWXV1YDTJ6pg/fmwL+9b1Vluop6fnY63MhU23tCpPPWZ0FrsaAj4wC3r90VZJ/hKH7Ev+Zhvt3cbW4jSpd/Y2dNRSZCV41vzuvohJtUaW8M4yKpK1+Y46QLdO6ufKuNO2Z4NXHb+ibLCrtCxN79dvTpPd6zorKFuDVmd9SjrLi9Ev8P/Xv6T4F/5z3f0mVn6wjlpprJRKkg6/aXbA+3mIuePQFw74tCdrJlkIvjuawxmlVj6sDXc77Hsu/Tx+/BA4GydoF3Mgt2mPpz7uvlYrYK5RK8HBLnpGK7uIYiLlMZU2D0/9tgnbuHBFrV3XRIYOx1S/oGq5QJleKRD7fLsRwb6pP53zEBcCdX6AiWz7GBrO6KsmXCyn7Ovm+t10fZXjKgfzpXYwb/Q+Mo500AptEaQoIce5wL4v/H0fJbLd6DEq8wiG1rXpit0JAJsZGF/BX/vowAh+2fBVaHNNLJc4EC+ndwRz+RDbtsTqt2yx4X3Da60aS109ld99s5sTaNn1MU/DO6gmhwAP1VngJXtTsqmu61i8tMEYLtEx3/Umm6aYmbE2VZnbd9HwakMN8lf3mfVFImY8OlbYveYadBMJ29Zs+G9dQGhuNqpqH8NZwrjbMprTaMWoqlt24q9sWLJKLCwUDWnqdRZVJipREf9SKZqAjh4g887nIFV1qACTKiUDQq4tC6LASzIeiawRzZDESF+PLAA+r35v7v8BgpGs3IhB+kFYHuoqF8UZuvyDmDsvr6oBiJmU7woTcaGY08nRCIhi95Dqu4hkWnDS3HEt9bSA4YMPo0d/zkd/+eXP+OVfHinVPgellVfq92yeLfNygXI+Dm3Ss5ErKZoIcCYsBA8XNSv1RatNKd7QyqGKeZF/WnpNGhZTY/kzGpzQXYyiWEhnduurXssrnaQN/vZECNjTRv3pKw7WEd3/djmZsFq7SvZ2cvornd+chDgs+FYfW0f1b6smnTpeV8fS5KRZTzwOhG+rjJqRmqZ87nMg8AphZnW29z1bP6wD1kPRkY+9ygnrkmYFe/AVqgRTMH6ltsN1TkSt/KYAKr10/T/RyVWiuUC6euJJvPS1o3SoDJYhDx7d6pfoVTlH7ZBhsc3GsM1BwAJLKcUIxnG3+TxHB6bbrlOqjMZkrYKwdjgiZ4zdQkyDmd5hG9SVFX2iwKnj5EK1QbR7uS8h4wf2yVKucxBbzjO9fe6Jbo3J9c64hsMNs36qyxM8EPfwIvd8KMWO2K7cczIMKLkCqmRCOvAGZ2Scs7Lo6XfGJ4heHj99fsIpk36JA+7iVam123x0plfLleu7bvA55jp83mq28GeuF2lzHC1yv24blOmbIqsctxx1p9MKi7K5hBfykxbA9BshlHZ71pZ1TRk3f4X5RkOM97kZSlMOMK6ME6KPYWgyoNA3fbu3mNOcT6wJSI9rTrgl5Zn2nfn4W3vyuqGzbBo2STpmeY/NSP1ovXuiaKOKR5CurOT6UgHiznzNNINmDs6u7XQYul+Npaofx2swc3aJkD1+NSkl3Zw1xz9GT6M/YZIfXo93SgXHghodn3aIsbbDXrENtv4UiXBv6k+O/W+j9RM3bRgP7lAY7CPJR+T18gslwm68pezPTbJmm5MUhlUz2IjUQmXYjcjGRPy3mDEOiswJiWdjLqViVBW4yEwwoEBsZtS5cs3fF5nOyZhFL/cODtEonoPErfpqxLYT0wLf6nB1PzXE1mSie9zf2gae5W0ZkYywzx7n4s++9w6rMCNocQ5atCKgPziwocvp6XnWYEEx+GmUXdvmx2kVyJpgka1R1aYcEPH1f2+keEBPUR23xQVXiTOIqT7G8kjTJsCn7MkqVYIQcEivOP3ZRoQZmtr1I/wFpTnwsek0HbZufhrSHQTgqBtiNdNkrzJB5AeVXf6m4RKQJh/3meEbKh2kq9K7bF8cf+u0njqtJeW0NIZfWwzPjSlPmdLHLfNwxCDct6YEpA1D+JoFHNciZG+7ev9Y6hk0MQ9AwEeNbuAWbUR7o0rH58DPfT49fZC34VzhH6dAnHW0HvHGeEW/LH+Dhkk7SajqEho2twWwrnF6l4+dL5hVGJ0k8toCzwAR5s/2QwdgjTTVNM20V+O0R0SZwzZxUPqZmN/80E1b58qh1ZvRHcHRuv15VqgszlY8GzT7Qb/QbU31DW8GH/mFbjicLZgwul2+40pkmIVTscbS+oOU1bBbb7/78EHXZcD/ODPwlkrwbjtLQPN956330U5GBeSCn/A77wNyCKayuIEv5KX+ZHQDB5MP+aXy9oDWO/bzRhEuw2UvZhh+aWJPecjOMdVUw6JN0t8HatcVjzhurju5yGBSZ1larzz816qVJU5rB/3XXB1h1ffv/dbmFHUShs07UjMYENcxyvhNI3BZhWXr9hiObbW0Q7dNm7ysDu07zjfaHK+FsOz41M1/y3/oxprmkwWwM1U6zuqbYDBJLxqVw+pPFP39J05i2efmfeVYmExHXXZWlCIzPZ30iCI/evLujBhADCD86mudGLtirRL5zUrZpBEVHbb8L9wi8PwYy8GRN6sqbKMaS6wJM2nMHWKhK6wnhaoqGPr1397sDz4dHrw6+mnr/a6qCs9BHh8lLSU53ZDX7FwKDloJl/pX6GmiBp4uasCw0TayjdAIOERFhKQ88Kysck5bgMWIdbwmZrNsVJq1S/RWXpVZk8dd6v/qarP/NhDCVJ7wn7vP6iRoYwYEB3CCcHwX2WRGlRav8mJajv4kb/5UzYd/muRnSX1dd1WyZYzdp4SmWN8AuNyeaBrrcpTeSGGWigb3K3K+l3m8RLdYtw6nlFt8STpUi1nYK3IMdAKm1voevrWey6f6JSdm+BgDmY0PZhXGaxyV0zPgYIuMfr0GOIydUQ5mWQH9+9q/w8WZU8cRgc7W/tFnMjwqJfTI8nFkfeWn2DmYQYPAgHb/1FD659aNIZyOyQF7Rb/4fnV3dm8cu7eyQ2ly/z4ZDrghyUqrlm/BhfXF6i3gAcgiEjjKO4rBymD0dfgwlZ3NhJ8/ZDz3CdXaRYfGe48cqc/cY0pHMIUf/VjnO1dMH8rApMJZuWLl7mgIibpThFUQtyuszHieEQUiGisDDrmgY3tqahkkNFbaiD4UGNaFSxI0PsEa6PD1ue3g98ZtY5ZFL2RZeknOmfkDEF+yj2KHeqU+5xfRrYNNNfUMOPA/BXIrEZNAL1Fqtakvl3jjkvaq/AP2Jgl6hji2hzjVlUWcxcq1zmpXLiVJkdrbUVpjFkJWCr9lleiqsIuQ7CH1ara0Xqm80u9QUfVOgmSDDSQfOE3L8LSWRkIeSmlSnOYrTHdlLSaKA53A0T558WJtzfB6wyyfYCTylw7ifg/9P1975gwQcnYjQWjq5nS5bRZAVEfpHOLBbE9SU+ArdWQ2MsfSI/Dqk8rUj1/wfCz8E2wUxQip8d3qWvzUqGudlHAWlg/O3aIEKydMWOQNBsOQNfmsxPgkvCGofHGvA12FgWIs0H7KhxJVOerZ8loBY0/0gbUCMHQ75otE3OsVuihjtnJ0IZ7A2AmZdK0oFLsoaDpSzTC354Cr0MA6cGTOOUR6zykwGqgxZ/6Y6uBWfq4lXD6utaM2txe5NfDgEjpZ9ZrWlczVfWAlvlyIAHaY6PsYUkqv+M69qys8GNUsmoox7KIlB5eOlSDRvSNLte0e2ahFWGW9xiTwHY0X/sg2xZLJYVLruA+9ZA8naGMajRb8IoBqRAffSFUoizc0koiDX/hgEH0u6aKz4IVA1sOcGpgX4cY3vqu7VoWMjl0PpTdTNTV1pvnIaKwdBkyxw76+mNZgG0o0fOVLnZZIvzCe0vKdxZX4uCA3WMl1j7aH9PSbrqvjBaNJezrOnTO9qU1yQZN2MuDt7gTozKyUQxuRmpt0vBGpbZApbOij1KoICxeCGGIvvxsKqTWmumY+TgUOoZR8F+ZgNdQ4PkgXCU6weVtbsuV9HXF6TZRtM4RACnvERbNUj0YYi8nzpW2XNVYzIipbtVA9fmmzKncDkU3cWsLpFJQ4vrjO1l1azls0hwSOizfv0I7xY2bPnvxl15q5UpjfWuVl9YmpyeqOvnK5Sbf6b5OjXO96HKFsCsFakBQ7/L3ePRsEZfNoyJjJ8mEKGEI4VkvFoux4mutXvkYqqpp+YF2hilMVXlGR7wVqUdIqeoQJLimkVhD/o0QTX+k5NZlAMLCIChP3VH3VSX4GzIDRunBRVireIDWAMFIWmlTDcqaDvqoLLEDiQ6IqbYxJk++sjHzYXhm5p3PWousciTGSfx92E2sdLXNSh88mC6nLxhG9mA4ol1ByfEI/lMkVu+lFY/jkInvoPWOAUxCB57ur7pKzcP1Ew/VuFKvpxpFJRrCb6EU8BvgLfofrQa7C4SzxgUn8hlfgpTTrhntZzJB0AQcT8ycimFjuM2zFvot53W06Gqw/cT0ksEam5Xnw5PmT9Wd+JaBGxUZOHDgEsqAVfqa8JTKEZcnZA3SWBJcfV5fOvqa7SWlfP71M35Fp96umZqfOZkoIVIdFViTGozvZ2EaiZYFKZDSIYW79+Xwxq+NGXIgnA0EXUcwfxpwUEqbJ6ajcLvGpZQ+bl5MJcdm+a8WqcdRHUmw81sNYvd3z+9uHyrI5+QJY9r42a1poYHYvMsxPXk/u+oTaWN8og1w8g53EklP6DeICTkfXCXUkr+V0PNNJCovOh22f8tuWL6mOfNuH+DL8nYYIAx6GM7eAwjpV/V6ndXR4THj6NxGwnedEQWDlW3X4lVJMOG9gc4PPVZYPu4yfzvEVmFHjGVUJ8R+iJDidYa/rZgZUyNNvWS5qwGA2O8/ywzYm1RWCcqGKLZM7sSYx5B1DGSAVJupZcrJn+vhMWXpRTKZvbweRPEDsxSnWr6R3GN3gNq4XpsopUho7STCNM6BEDlr/19Uy+IXIyZzfhCfOOVAQc1WcWJVKLZVjTMNakE6UrkZPwX1PgLgnoNXTYHS7YatpRBznJBzAAQiT9jkgt/U8ldBtN1ICbeKjWKUSbHKqq9VuHKDiq+L2Gso5Rw0sjrDvMMtUT9zd5+lU/qY9c7+nR4cXqfsU9eP4zOyO91U6zkTZbBwYEPm5OtSAKiJofbGz5imIUPk8GFIU3AgjSKoUUw4E64gozYIC3JyLFun8wQ2+RadMWiVaEV/L8YyNdsYE5DX3XVDvJiL6DpnwskxJfjZ37mi+mpE5lqDT1PJq7WJk4MY6YN3JndKGK7qTauivnitv7qDBtrglgr2uEbuhKxChOz5nIj3SxyZ211t2WBWtiwVHm/ei4YybCXY/ah+UdfcwyT794+pGlqiPe+e8a9P1ErofioOMQQDO++WU++2YshR7I8uXSxQdUTYhc6hucdv1unkr8fVWR1xcb3VXHIbvdob6VenOS9cnYVKO2xCRRcrHrZyWCFd1/Qap9gZjBOa816yOouCx83pExYd5I2MAvqt0PnJboFPDoXSy8lpyid+OvjpYg5sGjTGvknGIVQjRi9jLZiXVfPFASMlC9iUhnxKRbRrEnRfNmFqNKD/ds1jOCXNLG0bjTgtBNEGDCkPgZYC5Wc0SsWvRaGW/QWvOxQrd8Speq43f0tukgQuRigtbTT7JOBaVFSa4CQ4XZroMQmi8MoDgmV0a5MVgqoLzGDviN+Ovr76MlnDo+P1IyS1n4p7cGKOlMYYKgb9t0eYh84gbjynkLtLqgouCwAudL5w0NJTBRVLVwUs5wp7hk7FGCV1LLC0rDweGUY253BpGsakvSOeBhqLKuBCJnoOYXHqlmV/ooHOYLs3mUt0SNBt1E98CjxeMdR9W6I4lGzd1jAbsdhMCw+6x/ubEBFxYQkFLSth2LaJL85pempdOAmIQM8QQLFuN1gwMUB+nlI23vsKaa5gmnc3onSdrvei7573o2RrzVPiachVVKWWQSumUY5WxmHbPLUajD9iaiNTfqUr02Rcmm7vhw+6kjFx6VCSBwyZUMnpo16WiNvAp5UQiQEoaHs2Fpl6yVKn30txFt/hQzKWEfJaNZE9ipJzUbJXpvpkD1TEokO1TZ9xsanbJQqReiVo54Il9e6+FqgRs5pXAWOhdeMFeUY+mUqzjbYTqtNtUlD1j7cudBmJvR5rd6NAj68p4dsFbh8MPzK85kmUo0cXhZICGnn43il365KkVmyHQqitVo5XpDSXrbHpxEM4Um+8lZ8vCWxR1+GLMJpRigkOA8QLUZZRdU4ItzP7FiHE8xv3M+bZ6+aoOZgc0vMZjqx098GrZYYswO9tbbRumkSOZ7+m4YcexXhRgCgUKpe16AYrlHTyXrUejvzeaCaNY3y+uEfj3Bm+lYY02LH0Y72K8QfWPsLyaXoh8oH9vcL7UTRMXfRvUMsvS0CHQX61Q9rJ7F1nAWZ58FYDcZu+V3zvtSzNQlbSOISOCpc5h/6kUz570NPpuIcLH/Jy9Js10qW1d2hTZdbiihzYptYitBkINUO/MtXugGqGdVdptYEw1ikQZ+mK8NgIGVOpd25vOWB1dy51SvwPsNrhct533+vZBnFdAmW8Z/VQavFTnGJxkKR4jJ1vooAOycqnhXA57Y0rfA33yeZNhifKG10Le2Rc6DdUxKG5I8yKWRE41rKagMiAKSisoVZ+eV6zSmCOrgCOriT76UIzKN+V55FQdfQTo8oIwFS2kEYEHx8jLYdcDKydDrNLyixhKjroqBwn9COTth6fBaeCLd4xHoka/3UjSOshGUW5s2nC6YVxdjKbf0wkJJYcvejuz8lMK1ag+rGLCfCqSu1eX2JkvMDNFw6WKzlQSejXzePl6wh0etPqS/F7mt1NQxdS1yby8AVJ+M6wR8mZjKpsYz5rQYFb+/ZHzpr3kgTcfr85p8IpYS//KPWolcugslHjcPTjMbJZhtCuWdJS8mw5A8DUSBbcqvuymU28526N5loVPVpFt4p78XBrMUqGd8tlvzs5mqUMlXfwHnRhEtmm1lwSduJWFfocUNuX8hms8qJ95VnW8Pv2dYK2gvUS0L8uYx8syH53c80htDEbaY/EbZGOtJV1qK0Wlym2zbxZKoJeohkyrYLFGkcTEX0ql9mkgtL9BF4W87fi6f5tQmurS3Qc5Z2EAQ0OUbKqcjP9VZvxmDJnFommOq1V2Lz+rTIiwvbAsWSotplFpIoRRGYXpjJJh0FNq3XVaahmBt+Pxpl607KH6yPaPuu9WWUEejR2rV+xY3fA0CtgKyGlNA5PvuVbfaztrbztdIa3GXG57o7jb3NvWD3Jrv+P7bbX9udygeIU/Gn/dTLxoFnaKKma6lNCG0l+jnZCurWZFMpufoEixq4zDwFBZcF4OGN+iYkoVGuHk87B4dNROifcgTcaV9Eo2PPwAo5Ikas0MwpZFMktKtSZDwXsr6TfTd0UwqEYEpqU3RAQNWTjuEFMOqFTMF2gvl7Km7kLZNHrl0hDO0IRFfVUJYMpzzDUJKtgQSt/QLN96oJDNKm7BtTRq9n2fpIXVHAUXT1AZXgMk3KtjNv/n8A8BDoGLwnT9kjw4WSnK8+A6WC08hdorxmq2tYV8VERPFCxeBweOLdXM7AtJYTRyT95nRmaz6hwaYYBVcPOMSwDzXSrZ770X0ZUQ6OpRq3MC0KOrkkRveEie9e6FADI1gKGj6I/OsOxKd3ZDXe7t8MiuSMB1YtBHD7p5pN5JxK+upqWTmlef/ry385dHIpugM/1l1u3R0BHVQrpqzsyUr7RCANwrWjWZt9rDJRuB9TUacRITxieMY+i+i5MXhS72bMwSwCsYQcBqKuWSyCMIEnEOkUaVqFnslg5UyUicLaqsZZpqnUYmu0hpydMmc/lxaokOPufRDDVjTwQ9aR8N0CTugxvObvZGwUIvdrI3yub1JpdMjq7tU7l5hSrvaVjEXQRYrMjNo4h0tVNM8eLA5kBHZKhiPuyFwMiUmD1GqHBIiVsNLa0kO7FKqlayvuavHWftLRXI0pq5kODHDBeBXMWAagIJ1oKoRPPYhE/0UZ5iWrVw192QUpxxuQMead1tYnQn/dY9UVuRRRajG1KHG65ewQ7WxdZdNGbLh/LY6GEesDX3aKrG7d6VJRXnYWw6PKu24zzMEO7V4/6HIv/7XWlpSYvgdN+ohEcziD1cGzd9VZp5iRZUHK8TUrcQ7QuchzW2Nw2aqXTbtTlL94zbc6Jpqedzu/d9U5ByeNiv7oDny2TWKBPbUCrid66LKc3sWN6dKK8B76mXGohGI5phHCHbJRU7M2w7RmhZ4hfcAM4p21i6hXe/kHVpvd8PwRZoywpV3tSleB+4at3zbWDFDXbNhYHfwMJZCdY1vDSy/RCSaYMzhzMO8ccwTVXe8saJrfTUKNBubUUHlvhGllTEVSArakyFcmA2B8ZScfA7WTVkX+RG3ixL/WTJIHoanoeat2SXnoYh6UtwWKepQ20UFJXJafRleBozdntvdhf6Szs7zJGjyhceErVKxMUh/xHUKjEPSrKfyLghCbmDb7tGk0U6LPbTVSwmGYHKJbOWw3KWZ6YOcV0mflYExS06ISIh5RRZMUhEwWdxBbcuPc/oEarWp/n5PK2zU6x8Z/+GDchybsKKiVOY003cbami6+kjLENdAyk2IgH0V2UUo9Bj4XyLo2T+njwiLlJTFCp1xH4nRLPAeA6qqD3J0qK/mEXESnL9TJh13fRluGTkhmPxBsdKouVrY+PnMhHPGruoM9aKbyhrVtlcyaLgWquk4w1eslUd2AJ09A30Js37YCFJPvW+drhwLWK407/7TF0pvGE5o3Gs2FoqW8UGUtQzXSOcaSuVihvjx9HVvKxZaP48o/zwFSVjFdP+7YZWxygf+DnnkJyyxR/6f7K25l2jXeqasuKDiNNxM1OXjo+1KoHyEHGJclUDjmeWQfVqdedmCh5LxnOVnPXJ2tpqZX57tRPlCezVm8ViJMxbGIx594n7me5NdmG1pKAZCs0B2qpvUqzl8n5De2V4b9OqJtsyumN+qIfJUT68rKxCIzaqpiz3RY6BdgpOUCrvMeZEpM2IfBB9ztl/jGFnKXJ1ik1x8zAegdSgiMGVjZVumWgQOFFBXrGCJgRGB2MXGeOxAsJdTk8FsHuR+XFKSAwfmQT8qp3nJxXGlYBh2WVZ6ly7l5s9MIhDqhbDYZaNspFdBdrWb38xMrdNlowNyFuERtXIyJtaqaaGGAu3si0R5j28LZW7inHmSsRrZRWq0h7Y7o7x440obfoOiC/sRuSWQbLJFr2J71StB/EiWTIa4YHabNGk8PU9XepXuNOLl3zTl8LPi9KkGV81PObdNqnrO6/85mWTrRGUl1AAckMhX/ZRfOV7eVvhrvTIWIbUNnIvzcBUvgHM9oUtWLt2umZyLGOGKLrM0N9ZFFyewpDyI2GIDR4K831UMRqeC2+nyB5XGcUCE1Vp0qgg41lYJSeEH0XeJXHzqQZNdbsOYclHdu3tVWYnbWA0NeKA6/NG2cZH3iiObYy+YbkshJXIFdLBSm1zik13evsbCB/972qsvo0e5xmZJN6It1klO2gIAeWQMTsoXWw6aHzl2viL0KQFe9v9Nhig2koYYAxT0OLvC3RaSLHWJ7CmFGVPPFWHXcrFXi6mNYqmz5ZAnYx1QWoz98RGlhOjTMRfM8i+m4PyIPrp4qadjSabluTU4RmBzK18KeCdb0YH7MWT5WrwrYXGtYsY1oSxY7mfvdAKGnaPgMFVMbjjrf5/p/1/nAyQzTbULN6ybImc4/JMZAUuWuqtiVIS7Aw+8YFXJu0QsiHsblXQRLDUB+AzzAgUe36rNG/yLz8YbxU3HSoLQgU44mMk6yf4z//Bf/6I//wH/vMI//kz/vMX/OcXJKdYEWLNWbHqtRMPoNUTaWIv90h5Il1gcR8zS6sSN3p9Y9nykZ64K5Zn54p39MpcPwX+bjbJa3tB5NQjJjl6eTAjdvdkMGBJmwRt9FDIsyqYqBvHUyX9fj1e639/4p1fdYH3pfMiedrlyAV3FSrJKK5ar8gbIAEGVKSwJDaOUu6byPFE8ncSw6PcTURHYBibTEVxUyXKrpBh7RO8w1+mbGy78RX7abO+wuZYDmsyL7yJiR2zz0029azcEiBPxORqbD/o6pixmqBjvodGPwGJL68qPHH3BXlPplMu1HfH66hz/eJ5t7URZuOIuwFVQsHcp55ET3/Co3q///PFc3y0XU6nZbFlco9I/yLcqrU+bkTJ4SkRztDnVHRDt+VMK/G4qxCEn1nWbjoAyz/u7L4GbQ20fISuefzsgcZxF4YEOVrwg4uSje5F7vHBLKyj8gAfVxz2QMNZB28Xq1xc4sOmaOwgIumni17ROWx5C/4yNaGUCCgkkKzttqMskkPsoeZy02SGzs8vtFcg+n/Qt/qqc600GGKMpdM8irbPlPUNjdZZVensKp1cOqXO/PtOWhnuztLQSXmWOwvoYvddo97Bnw7ltPTZq9wLaZYtpV8dsL6jDy/fCh70Ke8gZlvZ4i29ECUO4XQJVxNWWfsJVCWxxTp1n4PcQttmZvDYfue0l7O4p/WBegvrrFTnXFyPsiVVw3k+E25NQkpUEsNqgP4IMtc2lgrjwNQ6o7cm1QLdSgRaO5akqrK5xVatBsALxat7bJhb5FnhLGxuCQZtZ6maCrUR/38WlZzLoUfp2qEQI5RkbD8OGpu/6EpcG13Cs3JBcTboDqA9d4eZF1izr3Wz79k/1IuwEY8H7t8LqemGcq4xKtBWFpmYfxm8YJOmqG/s+qIG8RTJnkB0yvoIk4SRZuG3sfQ45+yq2FUKQvhuzUSLbzpBR0ptYw9vBlG7odS1tjKIFWz7En4gcglaIhiUuYOzG/4jETWu7KCJs6Ij75jRu9Y1yVWsi8k+9r7EmEhMLsN5wEhrD9PQenu8MJSkE75PMStZeo5cmY5/VE7+iNlZsVZZBI80bMYzimNUFbUpZ1nB2U34Sy+JyHu1A1al7t1gTfYQnNGel0MqVKDtjMxwezYD517SJ4p9uftOb3zxhbYYSCGmd91rZ5r00odHR10dvLACndaoat8cBONEC6tPwlG7+gqbPruBkKUWv3fO06OfmB6bBng+TCuaqcED8YeraePvyhf5KnEq92qS/xBNOS+1yD7KJcMuK2DcCAm5To57qxdSkTARpFS8udKqZCN0f8Uap4wee3KRFQFkpKQCi5EVEBMOOQw7+nQx3RqgCZg4xdoUiABcrYD1sev98HQAB7fqzfXs2gz0ny2V+akyIAoTd9tqt296VVgqbZft4cQM1kXxnXwD1krHAejrBg4dKNDEdMro85hOdMRaKg6RjtQMQLGYV5R4mQgJQZfnSJ44g7IDP0VCc1FA127FbNtWDWs/Aw6qsjw6znSkt/eNaU1qCrpR7+hCGVzVghB2aElqkJ7spiTAUTusjbI6dkCwDGr6jROVZHFp+MdJN60RMjDwilB0/HqlX9q1gUdzPZQtGyRsC+B72lrTbTEWX8tN8TW61x4PQyfiKUavVdi7vj0BFzOjFCUleapV7OS1m5J2b29HhSsKHlHqX61RtwIiD19v9Z98+1xkQyrrwgnBC07xGJEkD8w6J8ibZK9Tqg6DqRieRX97GRFfgjG3EpiJukRJN4I1cTAN1mWEKuZo/Tnw+wXCGdsO4fsfXpLeEdFhIUWhz8gTeoMFAfqY9f9PMPPDk+f99Sf9J899XerR9eFFCstYyfPDqyydBi3TchMOqUXH4lXc9/vlCG8YFkBpvNsaYjkvukHpqPH2EPGEfvls/ftnT9eeNVoZbeEhclMFZiE7BJau25YvnbLoqE4OEZnkwNttz29mNSolZhc3CRwwbIwm3lY+Gbc/R+HlbtLZTZ0dn6hZO1+IRC46qU1rnxNcakf32IvWeqZ/QeRdu/asQgq8ruRonhYVwMn0JX4Q6AiOgL7p4feua2ZrX69Q9RPqcK0byoam/fxe5rUkiqAqzEfloTHr4wB4KWAtGDGAVTDjPuKKeGU1YTugWnWzk1ezsso6oXQ31s7azRRLYwxrnvOVhSPEsGOb2+AexrF3mWwbWdBQz901HJ7CxnjXh0brpr7QpN7Mrtr0iWJGZTmNW0qpCzfgh8CIvuynIF4lyxqTcUGxjnHSYFl4ZFza0FYpLnHKTY4soXk9iD6TvbdDKh/okTNKcgAXhWvBVO7wt0iiA2QXhnYMeC86J/sYs2I4YcDFlBGBnzgxG9qNaJoW+ZjMahyeltctIIEGzSZINI+amUAbOloi+hqHzWnV4OjiKSBblSMXdmiv1S3jPgZe7dfd5lG3m0hCt5iunCdn5iqBndY7U2cmE13LtFr8IOzBwu4QgUmesnSEW6KsfB0/zP8XnTug++nT8f98+nTy+FPSWU6H178sp/MK/jmHf6rlL2d50f1GM+hBvypPTLWXdg+XE8ubAQsJhNILB7aDfUswb50cltpq41JittWS55ShmyHOCo7GzBEZFuWtGp5OHFtFD5sh0ypcWpevQCC+bb8VeVb9Pxv2LDxp1nBBytq9o1oKA6/ygchWxAjjd3e6WDbLU8hwxvXh/9cR1OZha0T0PVxqV+5inaie7uOa+hPrBVWQmnLF1gGC7GwiDqZIO8ncxLULfD9D9H68pXhjUq1UbP/w8pNwhyT5oBM4DwgT6ZDvJA4h4gyQ0txWpdOfQtFZp6rD7tJCR4CiUJ7l5GWkyLIVA6nyT3M+BeOMiMZWcYuAqVj93qi2qgq8Y8KgUEvinpVnk2LYFpUTJUtMGrdUoVFu8aYgVgIGNb1h8X+bL5dPBx2yjW0SfLHC9m6RvPul5+APwvYzE2/f9cl4c2JITFqZaXLsziix1l8/m17sJGwqz5odlNWUpsYLQV0fyWj+AUDazxlclzOLKK1i792Yr+zGCk5ZJBQ62cyXqHPcqW8UasZhdSxWduPbu/E1B4p3m6oHNdyxfHySlFconCvkko+Cp7EiUHA5DVWij/q7mH50S3Jq4ZwaXE0nVNL8NMF4H7VUJF6rAwmr0OiK74lwJjLJxoQ0ckRwOe601FevcD4nK9P4eR5CtSEt2/l0rwCqiV7QfaIvMxQIEVo+iWCW/4M49U/LJ1F/e5JWFXnZ7lfL6amwcyx0HjLWQL+C8FKacBNmr3CCsdP13gh1C+McNVmhe+UBR0uQq7MLMxxN7AowYPLukE89EYVu7rrdO5eKUxTbQIu9JR8dna2v2KOvFCe8islVh04I4Nj6tkIHrYhUu8f99ZPAPoSgIBj66RdHc7FaKNBIuWT311fGUBL646CFRtQC9vD4sfNMZa12AxEkVjTkreait0mWjv2TwB6P9V9KOIjWT5wv0d3g+Byu0clgQKrZZiSden00v3mHKuZORw9pFCefkuP/SU7++A3rT3rR8Twb0zzOuyvCMdWdbsQknidaVdPtOnlGm/GLOJMADHRXsLviPR8IHw4dQFtwYZh4Ut+GeL6B2a1MakVDmJxE+KFl/aTeJHbX2D0DyworBZ3YlE5brAyDGav2vgrdWeoGhzdhLOOEH6p5K02uvSb8wNnOipq0paPVl7Hl1FaxxoHEnnLIaj5O+s3KpN9cwSezlaRixtVn0aRweAezHRO/2IskNJIyPDBNQkUPZ1idW4kscTqVKfipuWedSIOsk2i358w7CYvLN7BB8/nNKqUV21FNpRHybabiB2ll6Q9JDXXFzmNVqU00qO9Oxxny7uViwkovKa8WNGEGOVbLUYDUXIgqbS4WbSRtInZlCLKz1ZobDvkl0ijiZOwkRa44WEYTRT6M9tsTNW1yYiezobhipLBhFvPYxbzcYJXZrAFy2I1lIsorO1n1PKouFjU5nFCFEpRD6JdfsjPqwFkBkl9f++6ZVJ5l0wx6i1Own1uaT/ARDfOObbKtFV7PWPbwC6W5Co+l1pj9lBe7NBcEKpjaa523He7qm/JcApRi3vB4IyLBFie+ERGTrCoVqKFvo/5+ek19VtG6x1fBWRX15GZbzrXp1JAt25Rjdng724bFYVQ0vkWJXltwDLy1Stzk4BWQFosFKqkifZVMpIPoamn319e0Bc1UG3QOM2kUiO0066RKddlsebwGXA+8YdPQCKjfhyLHaJB0go87XSk+uy+DYkLw9bW2grBqDwwA/lyegaDPN//j/v4h1ZQaIs/LHhGU6Id9Orb39uFqFkPoLPsRWnWIIbae9JhFPuSobPNgn8Kw4fzwKxU1jkDvg6mV6bs8o8IappzcdjnSaaKrq7xWiMR+jv89sUwYRXZlu14+tV7pkh/W+2fWe7SPeq+/tT9fVDOK37IbPLcbwEXG/k/xyO1G31mN8DpTBia7wQurAdwngKbUa/G91eIyn0zctwCB5nV2PczIYum0WLcnCtQjH2ZxCGHFi4LAX8wucl1Upl8rXBWBhl0ex+gpoW6ACljC0DegnwiwL8l3jqhKSm52a2uDtW8Ha2uI4xgMsTNMQt4VtzpMvLVAF7pLWAqHvefKD0MV0BroiGntO13oKyxZUdEX1Q650n5FQFHxGhjTSqWrlbEe2lPfAHC+x40wlG64qMvxWMXkgTyYdTGDzWvoper017ttpZIdkvjz7yCj+nd0NfbsNot7UxRj8x5aRTh/TtRDVzJRtdUYlf9MWOtgjBHQ1HjbLefQVG7L90oW9LsztMJlFekWqjQ5ljKc7r72L7e15Prmh97qex/81Nz64GvnzgdoE01VQitCa2ce263GrrcFMbuBtVUyjxh24th7qkhx3JI7zIG/raoqhzmiHgOJfuWFn6O+aobwRch+iwoJZCMAkt1JNiXO4N5AeLesGjJopgnMl+6A/sNUoRIixXyTMCHCPfrSrtunJKtzpNugcsSyo9nCbEvbQMB2mshONUpcUWpCOKLLlboN6/rO69CVWXHrVN177b7gdoFfHy7OpugKPWorVt5SAY10vC0avJ8TBVV7O+5H6rEfsN36RY2yt9+2bUOx8TZX43IRGkrwwRppcsAthc/0kbYUlbIGeccPt4XmByuRaYQSKpklTDkwiEYR6hUi1CWmmmvcVY+dxkBZKqzm09g/bI0OnBgcYofA31kf/uvooMiIhqvknfrYsFAnSrYV+lEorpJqUGNWOWI6lSeFlfeE/DAbaSrgyF7e7I2cO/sjlm31Y3Lp4Wo3gP9FVNjREftg7+Spp3V9UXJZXOOK3A3iX2PXbGUBifwP8WBJKoDT3dsZRJ9Jh9LD50Tme6YclwZE+dMCJ/Zg3KpvE698PK6qGJftx8rT37RhINKNvgrjuJ9tL6MVDhFKCaxqZ6o1YXG4DbtS3IZzydRPa31EZTdkkX6qBt+r6T7pL/TUUD9o1//V5Qeb7NlXX4SO7o0+Amu+Jw4Jb4sVAEAlxzT7zibl85LZ/Oyqpysu9yJh1+CRYs2UFsWSt101CGwP3sSlJVsyN2uApKMfkrbpieH25OEki55LuQ5dOgXrn6E/i1yUWZoDL7e1876/tr7+LQg0PIX15El3IJ7BkeQli7CKNXncKj90SmBWRVMlONN+MAxwtJC4B29FP3zAisiFBAMBoswxqAOjKuZ9xLTY65Rc5FA6O5sDAqvEp9A223sY1lDtdxgyjqSb7YqOei/IpDWv39KYopsGBhtklmzZ7sSf0bZwGzAu+L6JtmLNZr3I6wiNQoqOsIo4t432ke2sxz6CmNGdspZw/jty6cM4kQ06T8q5nPrBndxMggW4Sk3XBznU9O/Rq04g2KqRMP2+ZVTeaXvCPYqttKnCQkb235YIwM6ae69+ZIbNntoVWH5e9EaUOiWv/T0C1XERD4tVFxT2cd9KX25yZ8O1/ml/D3NEXFGhNiK1GEdYIsMKBBX5P/Iv6RwoBUU6OaSHXayWjrrVkdBaNmSZrNKOoykAZfcWnVRVTXF1G5TjHcYzFyVGT13AbFX5GHK3Y5P9gGMFZvNySGW7EPonOVd5Yr9YDiOAeYmHAQiro4rDH8k+wrKiZJSEqXDopEJz8IEEuWNShVE0WuD+qiTopO55JDiwOH8k/CA62Z6XJcjQqq6kRCX0op+e9p92N6KAyKeVmSkQkEaxFGD0gAqtLJPiCTMaLepUtGFn1BWOp0PjdfrbXBK8la5kNlc6fJhFsZ2PfT+imB0+PQcQZ71DbXUG3n99xaLFsUlUEP96Jw22UUSPnBYo+23G+/lwXlbluB7ITR3wWwwIwULzo/jRQxn5O7b2bscPa8uVhD435hm3F6fQGK4WfYqaaV40emnRQi4DHv7D6njtBH1fPXxk/P1db8ilpU7gwR5bzOTyLgYYWHFrlnY/Gw7+UxxqcLK7VsOAt7Llmpwi+8WR+8S5CVc2iOIR+YMS1iRkJXUXckLpuWNmLW3EKnU2axg/6iCGzQAxj1KgtLyQgbb/Mt8AE7kq55ekvkaOrNvTVSp8jB5wmlRcJKLYjSiG/nje5LJ4lVfZwGQQiW6yuiccNWFdYp5LLh5DdATmwpELezXr2CmQrFnx5b1e+2v4p9Ms6tDO10hhb+3Kx+g3gEkdNhK+sFlAvczbVuOyfJUo6OnaFV0qYu2fPvnu+Ytwt1aGGM8ThFk5VweJ45BzZkv5Mn++6jE9a/CrNoXGI/6433OAba5qumKENQCmBU58tmc4MXJjJaBRrYmb7Q4s0YNZ4oIzrcEs5tkkAy4GOgY8KnS52zx9PPODuZQy/GcTTpvpc5FNpwFA+cjhdC3PMNcXblj9XsRGNuEhVPhLKAXOOECJWxbriUcUQK3wHcBL6omWZNCjsPfIIUasA6eoX6qIrtwPJBkf64jOxD8Gs46J8n9Di5fKW7si5xYvF5ExC3/kkM4f7wU57sb86BFQ3qP2nJF2pdtRCDYebgf58fe2g/xmC4etzLh7C1MDWSErsMlSZelyxekB2Gl0gXDBqdMw+3d14iCAvkobFFKuakZmYpzI1rgWb3q644l5qGR3rvgO01E6oK3a9oVSGsvxZEE2XknVouV8KkfPSnNx4jCaFaVttgrLU+oXhvyixryE8GwCiLkPG4CVU7vor6WQ7zlJRq7FhBK7lJNMWAAqWkX2bd1iLXkWKUu5WZPIh+zehV+apDPGLI4ap5Qo9pBEUkz9UlrfUAYZZGuIk8prpSd6lRejPiXNUfdxIzLCHNODKxS8JchBlPkkqqEsq4vXcZYo0lfRHF0lEg1jA0EnXPmJzteJAieHJvvuo80jlyoO1NxKU0aKzfsRGNfyRaMo2Z/6uVNmUzPTf6OVn3J6d/od85CzfP8hOiZgmKWoKKBn7+CC0lZ1jUvAGd4fO4RJPeTKz5Zr0H5eGIfr391o0XTVeZjzQKrEEs2J/xzFzm2IV9gh03qFQTvlYBjHLk7lonxnqIbJHb5UdnP3vOlFZu31Ct/lTpNaKbuCkngQfFYsQM74Tnumc/Q8zbAbITZyMk2UfMkZE3KSCFOfA7h4dStFiyOJTtCnkXXUa99/b3TUZ8l3piR3Q43aE82pW4syF5e57Bq41KrHno2YaYWSyJFygGKxsMjlzzKZHuX1nZ6Vk3zIxYolCdcQ0DchRMzJgOFjy3KymOqgs8724NM2NxFns08fqcFbRo6FieFSJe5qLxVdw0N7ZV6K36oS9RIq3iOpqQoTUDJ6MLvqeR09VaK2+iDQ/29Pg3tH2l0a28cHsl7X854eytduqATykxKWSvxzONPjq3KOl3gVYlqBZHAQ3C9yqfAvudZPYKvEZNz5wrQ8hZvn+G7m3EkM+AFEMKMfXwSTtFlP/kZlG+0nB1fFAw0JjXxnKsStJQloW2idFph56hJJ54dyQMc61uuVH/8WBR3/LS9/zhQnaf3VBmxEHDbHT2gDSIq3SrSYauvkhV8rM1xIskaZuzWgtEfo1uDYvZ3KRNl+3KfAdeTLzBeD6LNUs9zDSqhYZew2of9BNEVug/A3RjR22A0S7moOGHLn444eBXk8dCleFGldw0XMpLIpCWDNGuASItlxk0mqkuEOeuPITK75SQGY6Ket/6RZbrb7TITDDZvhUCscgpZwqUaeGQqeMEzko5OG7TuYaxnhgrMoW1qzNyVnUsYXKgiRyuTYz6foGZ+iygRfUT8En/ZlVHvlCk9LZgaKLiU0ceXK3ysy8j4+c7Jf94uZbI8S/HduZaV30lycwI62ZhD4X6TVoelAH3srYB6mmzi+Yx7Y8/d3gL5vNrmPvgL3qamxEENJtZON8yITT4cHgWEQkMJ2CQuAnGdX6Qyhxn72pjy3fzr9YVt8iNk4EWvS7/tCW1ZreBOkH9vntiKUdvTgLcfBmlveZqhCsAPCgyLp+6xaTGoPOoXr3ZpM5OK1RyLfdWaNtV1YVRpHCYYAwRTKBfBd7ftqcx4X83vt54rarItECI5NFS3S1QjjWxCNj/PiFKhyTN4ty4vRaV6dMsW0bDg9iyZjQ6qpQaTWJHUgRiPkHWKpNZEtGJWN/OowU6kV0sa42XR3+FDeqj1lwavWlAUm+tZkKxiuylUw1JkKjPVCbW0r6vUng8dGPPLvPKP2O7loGV9zlUHQ9zWtCyuRqgIeP+mO3WZ4kU+ctFc+5LVBva1gld1d5WQrStgtSUQipeiBXxhS/CZ8bqWoRd3c4f5L4l+p/I7FxEp6sVlWoGAOcNyvZhkgpYmUoqSP4TuTNc2S+dGZBGNVrVqHGA2rag2gvpGDUT1HqbTCnNU6J+98UVTqIzQbXGUgr7oX6XB6xkkAf9f7Q5h4ORTUcsihT8wdRG/SYpoWhzz/uyXMgEJxyUBsolKXw4QN5SQOPgt5sLnuV20hsrAblJ7ynlkmmN87lHO1akK3JoqgL2Z+WoIqaeozVmVUccafWerUllG1+4jZQ5NFZehjgUqlUDHlcGb3xF2sRzpVhfzuTBgydrYek4kiKrnH7tPHs2Z6hy/fx/EsgCPHs/sj7VOM16uz+O6UGOEPmlYgvuOAfk6N5IyKdjYBoucDIpsXfVPLyfJHvciuoxnc/fya07gBCgPhObE6Ju9XVvRRFhBopD8gD4yiRPsPqlvSGgOmKISATDhUJuvn8gzmRvnqMix3JUH2HJ+43nuOsYZkvJr2yDHiGTwgBR/Mo7uB2aZSrHzqjFtS5QvVSnmTwTR0EvCr9EZH91+RGoAS6omJRHJUSlU37paii7NZLYaoYTmB1whZpLBln/vUUlQwpid8foaeb6LaRBMUIyLKICB/d2pnP2viWGh1wtPYOa7xTHKFkUeq7Br7y1Um2TXOPugkbHxBgA8lcARgcAIxHETJL1ttLFl9Z2naH7Iim+fDBKvTqovW5EkywxHgkKHEcc41zcT/eOXd1MltVqM3q5ku+LbW/z7tj08+v7jt67+f3ePv9Se3JkcOZu4BHpw7d5XIL7rdjTvmYtefk+4ff8McjvQouuU/QG9GiWml/89hTyb56FSygHIBAMo7ARfES2xbRT4UCsBRF46qHg2zCqBjFy2LDZ8jLfhPZdOpdf1dfv54M3px10ZRS9qsEJ/VU0I1wAAVQO6QQ69TRwNpwcdsPsqHdef4rCwnrHG9dJl9lgPuGXpSKtPAwSWFjVSlStUsGWJQkYmRORmxf4IWJpjTUmpv+klmK5Gu4S9UyAA+JH8grMduBCAlPjI2UIbsecYpOlUBeNFKqVy4H/fFMj4nfSZMSzurORn32BaFXIsqrGAxldQJhjRFr2QU9ilIPfksdfSx3GVRsjefdjvBsUn3y5O5kRXAR3qBnIxhwAu1ECxW1PbNQm/yZcba03uq312PJ5crbWdEccYjt76Bg77mAemO7L9VI80yNVdZ4zSWVTdBD6TS/P9mWZJ7bCSye3VHIru90R3Y0jCCJBu2cYL4ssHu3Mf9Sd0f5C3oBmHSHJBPBPOo2rZUJDSR66dIG/I3uY3RQgxQx3K0twuUZOwdMRCOgYUwk4iSw3hSKu4OXwoh7jJXhLKddl+n6B/OQSJBehw4QHenQhdST5BykFUDihtLtKl2OIuVCGHavcjDiMpdLx5Wy1PeV10tpms58YVSYL0LpsC6ayCnII2d1E2S1oWMtrvXdVYgs2Vbbduv6tkNeZSgOTZOMI0d6hwTTGUnf5zLH9WS/vcsL5wCFDKbpn1MOqabRH1fjLijixGPkaonqX6UV6WfyV36v89uSUoPTtCst8uApeB2U3GKc8CU5YBwcz5hmxPwiNdU4AxxL+s61O1YVMgCDCkChymDumbaagUzIF/jlXk971nujo2XuqsFBR05ujg1RLBuHLa/N6zJB12vfi6fos9frk6457LELpppj5cLeyDARHE7fuIovwBstwXSPRBKHENea74Dzg4pgtNmm5jQXHaDGrAppGE6ZhffRp0f4FJc5sa4UeNaKqk3LbwCxTFZiZBZEGP7reKoNPMQYoxySuZGiZlRuPOmI2FfFD5FcqBOw4YegCConeua313FFGu2CGeVNJQBHmviA3XTH7j1cEXd2G2U9lEbr0/PxWD5qCFvPHw0S9CbnilFnCj7wjcU2z3ohsIHXS9GsNGamAXoUSs1iCVQhNPykdIyODGnyISqQtwEIlKcfcD+0Qh8FTtE9ZiU42PuKIk+l5c9Ye5vN2zRHqZgYICdUD/Tcnqq/OZtMyWfyeH3ELrOATibPmvgglHzWjpEa5mUl54n9bI9WqLpyvMukDfzPpAke6FB6Y5UfoZZaWi6WocYp/nE4iLuBz5bbjUwqoSnE47rWiADKcJtCmD35Mjtknn8jHRfyhKFjsZKORMAA7vaVufLg4lVa8V0829XZdlS1bsRoNHCOdpDhNg/ft/KADaGuRPQpMM78ps3+hXDLvI6YV801e89vNF0iVNVRKk1BvseBdxeSbZ5qeF2v/ho9h0gX1HCcyQArcJ0g2g3rW7e7ysxn4kkE8U/2CXL//BJGn4iAvmxAfJRB8nvfFGQx74ALFmUF6RQ7w4sv3MhfJZTleJB6yqbjKl8rlsfda8WTSU0nKC7PF+h5h05uKLhQrYkfcWbs4tiXlZsiT2WL5kxgaW6DADs5RQZjiw/v6hVTW9czpPeGmqZaSexBCVyAYp2xBUb13RAnnAB0icvMZU4AnaEbRRXm2cZHYmzxB2u91ecbg2HVq7WHWB1Lvw0OfSQoPSFRgHwmQW9T2AFDR/BptWkBYqFTeXofHhBF/B4WQJ7q4ZSyrpx0N10tLpz9TP3hnB2hwv7qbXZC3+MUcsmJBTLqekaTDb8axtrx+k4ZvtD5Z8LX9iX2Ntq/2KpnLNa6036SFR503fNlRmXDHq0ZjitxVSnhl5rOTf9ndafwkePN6PWVNJjU+vTd8iAT/VWMtiaTEI3PeVBoX20qQ4niJKUhJhUjIuC8oCBgERRNgO5BKoYx02UUSmdnA3ZgQs/YxaG8Kp7s/ULfbvdNC4GGcn9ExkBcRIWSwy6y3/rZzLFw3lPPQmtMIhGJdZFLMPv1EwQAgM9bA0n5LMU7EJetnx6BDMm47ax8QnKNjINrzf8PU+QXcFWrIAbBJdBdafdjcBH4Q2wP6SC6+pTH3lLbj7rCW6C++TwIkVQ5n5a0Trtjuogku8iBbx44nElMJzyxAxNi6yN2C6nU4ARh6IxjbhYwq/+n6uL9MVfklm13tM1vPMCyJWf2IxXLN0F+LnGIj3lNIluCrcETkx6tvmYTsxzVAWRoFNf0EN1K04+7uo9MqPBji6hZ3goDLGSH1gfxNfm8L8Oj3ZBeroA0ojRMHMkkRWyu1SaFCj3lBKrF5nOAWgKl3YBI0wwBQkmTJmgRuqGnUiyaziVyY3Ojo1Lc9ABTwQQAl6FO2BItgYeaqPOVk2q54VTBR2+OD/H1TXDM+z2zbYI+YeoAAOkNsIJHfHbqG99x9hUz1yODVu7AGsfpB7FDvXVgTsmgwtbwh00N13U2bVvAQH8Se/fc3ot6+7Ta4VK5a198b+O9qlMsnUL6LgGTrkkkm1yMuvYV0Uxfhi0WHlRTAhFCWwL59Z3sleZCGUKYCd5whrfuCGhhniARcdPq/y8QH0/T+g0HU4E0etUrMADwVen6RwLURhWU+z5pntr6/aYZundc8ANz7CBo/jWeFcaF88XK/AigOfwMSM7Ez2EEVU3JtGKqYim3xBO2L3Ohguc+zt+DNAJBFXVKuSHXUvH59VGs4bxNKLyhkzkW5PJIW234yZnTiH2rQJcXkIjZNk5E2zHu2aM1npjRGaUFLuBrnRL05nePntyDijErZmyVNrOIMFsqDMlUzCVaNeajM8NCrlxd9cBy5mVhri8dDbagLhtV/fJa4MI8CbfQQfkaKwPGhPzD8fQZHtwD/BxmD5hAUOU5JxaZjTVpEmPZ39lrdyjCQwnLrvUtR8qPNvxj6JrAyMuzHjpN12rNC4Ju1W9XxQOziSaiTlFiA2Rh9k1qpXJfj1UqF38QV0Ej818vE70RaMmu/qDvHIIU9TXrGNwf5qVxB6ki/g6+olSHi5myPfTQUl8vPI5UPtQAtuF6nuY1zkVSmbOv4MZezLcjeHlVt3diGpN7djsisp5Hc/Onk6c+J0SjPFeU1ese6VMfujPLebajPxaq1JEDnL3nqszosPJdSIBNspaW41rg53e8rxXD6hKqUk6ySu20TZWiZh4Qd9cDwKFY/mgY39s8umIsXPll0+4vVQEVz6hjVKmjXKlOPMVxS8zv/glVyblowkb6LVGMlD54jwzm7GqgMcd3xdsEG3YUSytocfmdO0i5959abrLPmTHXVdTuW8TFHf7+zm6/Qn0P/l2zUqDSi6RVBmG0updAGMliSLsVBd8ITjsOuqoRBXR8+QZJvqZT63rJJlTCbYp6RUnJtUXD64kOtCYCzelmkU/ybViDgi4bCUPm3sq5gudjpW4OEr8qstFKMMb9dK3BhnJErBLxF/iUIQZY+AGNnk+imlXqcise2glqhEmsGN7l6lM5wGciIbTAMsmF/bfxcShH8pmg6lsobuRT0HbaaHDqOEg2pExUP7MvQY6ZJfn5lA1bUE06E8jDwA0z/mdz8rrDJiUy2bGuilW+3pTDi+xii8DfQs/9k9EXnHsYZ4gAmlpr7VSXNQYeK2Dmak/jBPs+m1RxHqNJa6dJdxGVPp8glT7QzFx9kTtVUMbB9vroROs74vaTSn4pe5SX+Wf0aoOG5vQpfwuWVcpFqIZ7BHmjh9ybW00iG+jyg4wBbk7z8oq52yBgIbOF4hLKnSA0swnRbYJWRBAe73USQajeEg1j2KMqz1Vf1shfDNgdWdUc95KAAgPTxGJIDtGR/rXTozmWvScWU6FR5Ra5sw3o6gZq6q/mHCNnKt5vBHmy0tYU0Q6Dn2ZlMZDfvg3T55Yzc0N53lxvpevJUuN8p1BJwbW/7pYjlwd/cRI1KVKtMEOuJ8L0mrUeY2y8xXsM6HjtC6n+RC1K6/SfIJ5YycTTNJ6y/wlwQMsHaYzIgWM8uUEgkJRsz01gbNFddNVuYhY6YJHzmXvOJ5HXN2HmEJcNOhW9iQAIJqsTmLEvqGSLrGKHnE6REHWj6z5zdJKBehJ4S00nCBywdHp0Mmqkp/NMdOi8WGHg56RKx3ygAr149ZIb/Sl0LPCMIY9JJ5M6BpCP/sJqqzdbXTzSMUG8CxVliRSd7FsWWk1OCXELaorVOKIhuuQ94CUD3ZNQb7Dc7o9MOznksjUz1wPoJLEwNmSYgmAJs7K4UXP6/PWSfhkLU+VAKPjoS6JtCPAeglUGve1szohxZZkfPEJLNNC/PUGNYBVT26EbilpC97hHHti58Dr2zN3wKOl6TgLUul/HemW8u0tcd9q2Q4hpk9MSMFdHveq9pyWWUzBSFPXilystTt9szRQqCxQk0J+nCqqL1+3LOsjpnDYaC9zA+/pqUXZUyozQFYvh4zRZig4igz4mFlYo2josIDDwo+OGsBjmBjkIhtq9OTY1XbT8nvB6f7f8q62qY0jW3/nV0x5VTWatZAhjp0Ewt5gmySsl9hlnGxtEa7vgAZQLDQqzQD2uvjvt89b9+mXkQROcrfq5kOMpJmenn45fV6e85whHwwJrhO8IWLBQd0mVjT91/x8fS7S6ayzRa0k2u/GsiqvzTEA/LjmQMXl5EeDONWIvaZi5sZFKEWDgQc+zPIiyujgW4cJ9FdSV6tnnXRtlSxC4V/D2SDLwWcTTpTP4P3oPYILaNAPlnxNV+NJ1+qmEmJtpdjuRdqmCYmhqhhfoO5Budx5A/6qrvbFt5CDwYJT9qKt28KzOKlrc4JPxu/BgXEzwKOqnjGZMp3ZtCDmFVSr2Mo+oS4vXnFIaAFXh1mADRZ0gQ9Mq8zecrjE2nyz8QjyL9CNiFKVLdRfzJkmNV8A+jZkIVih8XYjKS1TF9SFkxWWkO8MCgJlontznUiXh2Ma9mLrFORa5KXFEEppKQcWOAbXFMC1oZoqgbSEdtxlTFct9enkLltPBKMaQrwx5MFVGbsuhG9EQkgSyFPgp5AoDKd7FOV14MNIkDaFKpO6GQotRAvMq/PqA7AOglvPO9x1O1CfdFe0+0H2QPTinbxv89eefnlb5A/iFLrL4eHVKbgtU1m0/MJ42Q/z+mrWHG0eJwrOy0B4VGMJX23o324WObfT4Ns0yAwfHlYBT1eKcxMWBTr6MYwRpOPuBMP7fbl7QFhEHyMCVwx/fvv913tTo3VTjhsCxOA/l1ptVJQVGTh4S5t+pqxcR9A7Pau9RenCTPwTC/i/gzPGWMT5GwEbeGEk3Y7qBfi0A+ksK0c6mDDdoTHLiScteOIVH5cbaaUVI5dzFz2MBQjqZhBFsUz8cksixKLR1Pp+Cfw4iL/aq3HDUdRA2rW3soCJb4VN+s5Yvvhz5+28IhOvlIqA6bdC+Y3jbxubOy+I3xgfMyOzGvSY/wdHKf3+x7HKBboGzpcIfJn7aaXnXqS/zLvKdqWDN7wdOghhPVfF3J3LUviePnlX7NnTRy0V9zB1fNiV4HQaKwPU1LqSYjYFhPaY/UFOfyHJVeqprw5AEXBdEcxlvNIHq9eIYlNm52jxsOU+BkieOSMxoZ7rbG2Ayxs5A7CIjdwBOusVV2UwS2Q2k0w/0C1eHWYXY0peKukvSBOBpHqUy0xkYswMr8ma6+S4oj7g2r4xy6HZsihQeJmD8kNmeRAI7oLekHqivk4m1f8AD7LC/1pFjkyb3cn11yknJE7FSRJgiIcH7ZxnV2NYbjFA0PxrTKGoVlf93LyBJEmH7OXwdgg0f06vyw1xvSr76+HVfF6flwxwPr0olmSINieO/bTK3GhEnJ4OW2pu2Z1BcTh5RJpS11zmRAgTATjY9Dk7nN5XH9evQQnJgCYUs48/Iar81CjI+0CXOm3A04azd7vFOcptnY3KtnQA4adf8v0wyAP8f0bN4kptM6MXIH+kXSIZPwU9heAxxWwmGxB5afqFylH2GgrP7X0g0W3mra2Emp1LfUMLr15uu/ogGdY8m2AACXKhCF7ta9v4Pi+vZ33rEXDOjquW6COlh66Coh0QYZLEZuiDXppIyRPSIu67rlumHk5F/+XuZY7s4n035BD2KUjVjnHLwwpHwOWjShwR+MRt1r3p1aUjlrs+BbX4tVlC5fxjXMUrBdOQgXSDMm3w6EzSFeYh/3l/kU+muEPNKX7ykhpTy4c3kU1LI247vXIJqWhk3l/P9GusQr9HRYHSZHpmVcu0W949v2/mgdK5Sbukc+bTUG0ECwnxiSphrWG+/Xf9HPeE3SnSFcg8waRi+wv4V+Ty6Cr8Ni8ikhPkPQDqjDTR0YfLicv7N68J69b20Hwo0vxS3okDbdhUfU4XqIyEW0I3hZc+fOiXZ/ZCevpqLAdtnnTsnULmi3Sd7alf59wrwZ3+yZ8fsBUUC+L+T4dvd396vjd8/ebV6703b/+V5JJL8clBS8Ofdg/2WN5QnQ3WMMOaqXjxPjocYAPf3usJwAFpn3B91yfcJhnyqLMaXYffeAlhT55Yvomr9siuoc3jY/wwPQ7FFKs33E9z4BUhWZ5T4xmU0XvXYbX625GO7ZvxdFTfGJ1rYlbgB+K0w6zmLdH0UIVr1ekOSpxRCCmIJo5MpAjJXl1hgO1UznrKROIWU4flq+ZH8wwcOiNhtMJmDaaXKFewQa21caNaeZvGPnq+34oHL086f3UoFV0+6Qa8GI2++0juOA5sJLhR82/k/6Rhze9cXnNBb41tPro6bcGB4lOY8RzmiU7FCYI5TnQIsJPRdLocu0ep/CXGFgFmhsE3DNo1VFplXs0mcCReXE/GJ3lDVbPOrppywnVeIRtIpn3cYiSUwrHTrPpwWs1cgh1WqKzrGah0VFhlQHFSKvE2Yugz7AZIRN/m+pgU48MIHEYzZ3NQ5zTAXUfS+z3IL+6Rotk7xcLbPS7wDqN0q4N3HBPoJ66DhNSbrJ/v7R7+683Bwfrh21evt8BtZhcP9vhhlvvf2ibsQAdRhXTqzCAb1afNI7MnqubRBdxxvd6UZ1X7cV3ixsNL4ELZZ+JIRndDGsYA9G/JLGADrREcI5rAA2ZiHzPrD9e1gVpXqnxNW80GOiRMFHL7LwYc2S5HXiWc/RfDbNcjUmsJ9A6RXewjJv5DTT/Cra/9BTGeEyrDg8xDzgI1Mrk+47ocUPYHqemyPsGnmken40cteOF4aNgXPms2CwJT/DXbNQp83fLKgxUyn1/h4vPQo/y2NuCMQDKs2COtaLwkF5u2Tnlg+ZhXowrctcgqOtLxbmNPn1TtDQAnGgrIGs33Pdcc4v5UIx1L5264h9uK39clwDShSfMcKuktIEzpIU3iaOB2xgPALTzYstkDVCnRPtk9hiER9iLEO2hTChhPeMDKG3xv6Jnpl5RVz76irWsromcb0rwabcbKgTYKKaAUU3eVkwgSZ4e3psNF9ZjZKurZOxAClyQg4BMjN0zHaVURrAETjRD7a/f4CGi8x1TzBV0a2Xk1HTYXmdGMGxFqqi6MWbJmBxGT0Ji8JTA2kKLEiwVgg7JoKSUKJdYYwA+czWE2x+GPu+vmMJdClZxCJbk5CBFqpE6VezqyK7i8j+y8tonxxoSo31dYsOp7vl5eXaeKSNl1AiX1v+W//sY4cpuAdWn0dxwbEMJnyOLQQDAd7AbTBFL7vpQ67LBKfsr6jmlsasEsVog9HT7lrah6uv5y/SdzdO9lPSy0xWFFgVlAuw7Y+Kl5P54NcClaHIf5hzAUIESQLcKePY0T37Tw0EnvHho+FnCUVGdyQK5YcEIOLNcB0mXb6pRSKR7NCwKmkJxDicmgIMTIYH076oAtKJbsgCN3CyqrwcayDgyBs0J5NSzEXmZvaOXbpUHyAUSPC0lXhUJFYWeW/Pe2s9CZaZvlu2VvMU81TzMdsMg4K2AIHtCPipwNaGsV1BkMgJhvZWD8keHVBx+JMhSez1Da0p6e5qJn+28PqbIerwupkMT5hiiiGvs0yNEFOucZwfKwJxwCOTfipMHexD2ZqlK4W9knTIIemK3alpNbGIQbGv7G1utu6uysnG9n50ZhAGUGzgh6Au4fYtizECtg3Flpij6VE6y/C7bzLa1fFDlwnAK3BmgATARLZ9m0ugGJghbllusDCVlMloCCl9OrlvjVqBM/G81y/VuRp39TU9MDDiZ621LWq5W7xOpq+kQVUpYxwtGz/mm6bpdAcoNAbjbwaLUYUA/1BysqShj/ixYc+TAjpCA2boYBxbL+0j1EDSopeiCxb7cyoiKKkdTIJ2P6QTywphczKKeX7U3PJ+ZQJrG7q9cJ0RmZf0mkjhj+B78PMvLKE8ic9L3hF1tezeKLEpgdzqTkuygRoH6DftcUTl+gRY4ME1wvGVTChoWu0sQBFUj+Ng/lVjbvCYQO4tJdThhYABdmlH4BLwZLDjWDPjj6UU4WWhckwJ/eUq5BrE+PG2KYCawUCY1xDcO4nVy12BESoUAoBI+4Ak4/c8KD1fwO+AL73sLiwrxwSfOomZ8+MkJm2H5oC+S8JA2QxUkNEQ6rdCulAtXlM67eBrNmpFQq+1iScaxl9UQlyYOZgweDe+Xw8DYilCw0Lyc+cY47RwZl4/b2BrQv4M8P5pi1fubTS4njSj4Wsbb3qA4qf4kReGn87iTu5iFdxMTs5O7DNcNDVM2RsmpIb9WPe65ciOQTFLjFRtczJiVVgkT/ibon2zxmkj5v+9Nkw/BxTgbKp5t5CdMPGkNIOJtdmk/IEk2kqbBV+rAQn5mFxc5SMopBhhq50ELtN/ca2L91c5NgFQ7Kaclg190r8xyUI8PXh9TWseeLPCmRmA8bMVoYdWnonuxHevBq8ygkwVvytOf4ju6ZdmyxkZSXCPqgSX2tApVel2E2fVB/+ndakAXlzrOcZmMaz13PnzAvxw0r2hbYB9lwMO9NoDODQVEz449toSGNqQRzAEi0g6qtzkMH7WOHzeKeuwKtLeU9CYS0guwMuGC4J0/wkswcOKPCOB3d/9A0kCEUp/owPKB33ZbGzFfoorQNygZJ4JKwOaPMes6K/lG5/u9j+N/G+jfvjj9tDB5/c1uYr//7wfFfC10cWkOQuniav/tELhrTswiKtC0T5f36Bf/KUURLudu7bM61E84bNRkG3upwyo5GeLSAMmCWAEwFUyRfjiaV8guB12AKJ/HI/Dupy1EOmVNQsgeZNwkaXBoV6X01haQwI/0R5t+Ij2vkIP3WqENP1NDrtwz9G7qrD9+bse//17j49USP+cPh+vGnzcE3t1uPHv16+BCsjb68zcV4NDLd8GahOdc1Lb8koiF+Kv7qIbXwdx+H0TllORue79ja8SfMPOB2LWA+QVjtQQ0uJKrAuGeXPmHS3PQNmyilCmBl1iveEht5Sta3JWZ6elnOzaLs5jCIpCpQpYnKEhi49UQVi2VlyHtnGNAb7hmFgDyGLaaQLHD++uRqQyiQqoDfvihGtBXIvX/U4mRTioR1kLDjb2A9EY31M1ySM8glbuTNUJJFHUeEYles54hNZmyT5m+4BD5OWgDfo9izM8+1JxPrw8i+lCox8+nFvORVEaFLIH9Ud+dueL9uIoXWsh4k1m9XT3lE6G3lgMOxEO67Hyb1CdSYeUFIM7jiOTgJBCwUk9ChEkmzKkkwXPHSyiRLdO344jGdnStlSO6Dw+aYSy+rcsoFhkQsArka+PtaAATH/EwIOwcYG020Pd698bGUDeIBCMpBedeIc8VjQPp5BhnC9LTXlRk0CAopmYKrHVVLng8lGPFzh+rIa4m4vUJWLzw06PYImSNdb3TXyfvjvZr3O7ioZgKOY2qwzY0NlfaZvs8NibuPgEzNcEaj4cmFQ4vU3MtyviDPqDjv0SVRHn8/qWF3QmuPMj1GfqmGQ5ljMIpZQTd/dUCn+Cd/dL3egHGMHmDoz4JaDnzy2PGAlofw5XYmG9/7Cb+8LcJz6EV1VhrjXnUeDDZfFY3PPTvV3Au9mtG1CQeKF7aBZodTC25HhwR1k1JDPAcBeQaEeh4N/wdxa5h+CE96MBQnngABGiyj96Y2w47mitnhNdYtL1thbsiLIAeewnCruCw4z0HCuuokkZMATHtOFGf9d5jequlx78HjfCC+hGat+8UbDxp1n1JfWxp0v96jjILlByWMZn6kc1eRXuGC5bqP3uYKlnzDS15uCFade4LbDHZo8Ee4D2fpsLyuFKcGM22f8dHbtGPzyJZJljHEgv4WEPRbSp73aa0MsueTGgLHJN+ZjwlY5K2IvxlP4ZB3pB+N6YA+yqFDrPxgl3EmOUdEXDZ2TldMMDdrK8xZ0rur9tK4g6GGe11tOCB2sTlDeCTj13vqS+9ayhXSF+I3i8gxPMklHH8LxRZDel/vv9gW//puAC17O76s/GyFF+PyfFqbCT5thq+Jg4b4OJ9fzaEmAH/XLwhCAA1A3R1FFs/IDgpk21ywPX8grZeNmJ04K8Fm00Oi/K/BtsPpQE30kMnv4KrvxxUEyaJ5A/gieAXkQbutr+gHv93aEmqL8vGjZHzHfgMrG4/q+qqdUfCvZIIaCGtYAWe2CLSO+uvNllcNx5hsqPuQO9VVMAe3xMxIwBqyFEHZNTefY2ipFEo1Wyhyjr5DsRpdDDZkI+f7hfOjomRzFNqgSkuniIQEy0BitUIJZUD1xy13Oetk3Dzf5J/br3BYjM2BB26jFabrS1KXUGGi4TNbOUIkKkCiq9YJBbpvzbVGed0zo5+8mmC4t2HB1ZrxYO6ZnnsrzBns1aQF+etYsXTZCrkEp1K/0IB0FRbrvfefYo8XGhz/x2svXapHAx6Wk8aeveeSp9SrXy5z2TkkRGpJesx6fbweZkFVB0DUeS7LTvF75OeoWN52Vyb7ro/JJhiRpPqMA3wYFhD3vqhGUu4Zcj/5N6/MynudkXLtwZZ+5WpBdhC6UrquVf9swgsPz4kxPP9en+ReQ6E/8Bld9OwjJPdeF0VSKkcDiq3hKPL8J8ZQ6UW7U6rEyuw/CJPoN+DLqkaYnonujgEjEOAviGBVo3egdRVbFH9gMoKBLeCFcbpzv6yxPfb34CF0kDptz7yC7ANfWeaXc0mW3s/Y4d2W+Tx+qm+QlG+BBcCjdKgsEnlZnA1ni8Bu5lPSGhjKpOpsgbnQYuEDHUlDEW3xnF2RqIqdAgPVmOGOMUs0aAeuBq6lMY+6BjIg1TVmhjmwa395z/5o1QbcuqjaYCWwUF8xY+zpK+FlTttRV8qXUU7oMkUhRZ7T/RIrn99ihNjkZA+k03biqwA1agvF7MveAj3Col9Oq/EEM6fxrK0xnANsKo525/HwMRUBQ0oUiqbDIQqCx0ISzDMkWQsPXQW4auua6UPEucZUW+hdORvPG4b0TKqSYuWV0schFgTAtmlKGuy7x7hRDhiznmMow348sBjDOy3OvYgpoIvSCTTtPZda2fe8POanIjLwafsGQCIM/65ibm5buMy49Vzn1rQMjDpew4GjsXsbJ0D7jdVDyLuTwud3uHDSHqwud00EBHeCubHyPVerLV98B8YvVnOd4MLxPPW8dLTlkEph7jqG0t30T6TfuXte4775kDr1lk7ygonVLwdXhm4MstW3JUXOW/oWnYPCAGNDIARuLmpgwdQyQ8sVIzVHmjyJKblLwjWwXIOAFHyPdKbvkaYGSmq9L1I8arEth7s8LrB9EaSVR3dkOfJ/dSWtwJF10WEWYgNgCqIcrkZIDyNgCDPNF0N+Nf5u+z42o79aFx5rKx1P4lJ3LN9uzgi3mHDBwCEyN6o6Ie2mTEXvRN0gMxrIBcAEri+5iuNAsAF03oUedZpHKPe5C+gtbbHNvQx8549I+aTmnUETm8wfMqbMKZmfs9xm7mE4GOughfO9dwaEzDp701gmFuce+bk9BQdH5vfN+lJ0xFM54ZiWMs2TamMS7PrePWn6/d7MeVOGb+ufp2a85005gc+QZucaNb+alWyZZiEi+aTQa4ZB8FuMIGJkgAaCM5xo4PZ/43gD2f7Y1tU8ZGQ6wD/Icn9ozBJZHYhc2rG1FJ6Zj/Aigfk9HrmAp0gLzFrMgEsx943xKqL04fM3Jh0y7aqjN3SbJuar6tYvqq7k5Z54PJasFqP4n/Drq1z/3ryCb5lUwEkxaZQcCDiMED2X7zUN7eONItDfpU2RhKFOhyOTAwYPAOg0pUw9hiUV7ZcO5KYIn5gSOe8uR+6bzPb1SQ7lxTLiXitnZNS734HJJ3gd8zswNy2u8HnJuH+n6AmGjlERRkiiwepVJqcgi5IdvmAPjhzFKHrHrlrzgrpEBmTQ3xukrVQJGAtnxcYEUBD8jBzcTxggq6p+cy13ptnIHPzKJpL3xSPIaGT7Q411L42WVEDb5g22kPgAAsOWbZvGNqTNplISnO/diIxYTIx9QD3vP/HorVPU0EA3KrzSbn9R8XXPJ+YEz5TkTn59SYm2z82rHl6fxku01whAQJLVKVy+Cg6xY9E0QYnthuU+gMrQTfDC8rso0xqvAoYvuASzcPkNwxhBsFj9oo4BWbfHWS0q0ZMFxbadWoJRQv80ANQI6BRoAsVRNiX2WRHGsGLS8VpL7Fx+PaJRGB+no9611pzFCdvl7HS+OM2QJAzhdBRhCG6PQ9TUUaMdA9iNFEl0C1N8fTtjv5cw24gJsJ2Jq4qj6vigBHJANMMes487G2GhB1x5lznQ760r7wKJ9HteM3hcWMkwaWbAhZBq78GqEKmIIUz0Smqw7Kq+AiMoYf9/lnF2/9mz4LHO+SN03g51NAEeYPMSfo7KcfLqRm5eWpfmMXkyvCA98XcuZqHhjeLuZbyF3GW/TlgeYagUp9EThr4HmKxJL7ZBe19tEe0yA7wx1WkjN7N2n0mGz1whAkbV6Xikok2+30zZl8O11V8jeebGUUAaSVkxSYjwLkD4+yKurIKu1BhcUzmmQOSF4vLzE3BLdgAlMAYYr9pJYgh6Z8hsoBPN0PIVaMd6GtohsDPEl+cuX2z1eynjYycYB+q4Qqy6vJBxItlim6CniEfWFwUpHM4l3ufnuqhOCkEB71VwWVkK/axy19mUw8O+cHKoB2Rfa65m4Ktjbcz095rpqzidzcslJ6MZk/uMrPAcjRAjcDlsYfEQo0khrlFy3gpyx1DOijBkupQRTPVlnwvGjQaOv1qulrSwsZcxx33RHoG5LWM6haS3MBdvy2XGITMnZ97qUl0S57WvpJmu3WQqEVsaA+VyRmfJZghQ65rhSN+q0KJKImRwqfsImQVeUmjIoeBgUXgKim1oe7m02Y79y0rkntHOzl3C5Mo70CePUAs8ubZNg7GCiqmVEfkJm8b8o+W8TQ4r9t8fVo9tzz4hsJMofQR+tKQNkbPY7JC2LWF1bUnK6NhiBQbZmdG7LyjR3CLVZfGdorfOMdFKlhMDGvhCWZ5UT3gYk8NAB1/yDKG6n+RCiYe7n9s0z1Wmk8LQ+mFsPuUJ9pV7qSvW06/0Emhn2xEew+O3JctYvoC/jYzmaRCjKNGrpOpnj4K04d65ZdJRmc8aAAljBEgmrbItetRSjSih+CxhVf3MaZQ/F6qeynEVBsWGdhx8U2dP+yeTA7R4qu81vb15xLOaPp9jVOS8S+CfTTsBkb4QJEL2RJZT1nvnXdmpF0ATiOelvy5V2k7HuogwmEp8K3N/zgLd4x3H0AQ6knHv5oWlYZK0d+dGc9dCemzABra6nrNrCbid3JQM3GHerfUH3ou5qsPoegbmpa8Wf1r7PGHH9mqncaa25AKL+m4CIHr3nkjWdBkFDGvYa5ZMMLeI6d8RIXHYJl+VmH49K/Tk+PAlQ03obu554LqjtOcOlO53hAvywB0t92EPAWUluDjvBzknZTC9wzpl2q6wjuyJiH94R6L8ebu24mnGWTihvPuMI2D1gyxYHLACClvbEfgHqIKwD+nWawNLj3gyCbYoLq8uQeVPLSvPemd36NHhiHRuN+dGtFwIzZbPl6DoQfqUHj2Qekjoby4UIRNy/CO9DRKQOCsGuLk8figwm+KMIRlGcOxGoBecx32aQucXiOqt44vYaDWoiZmnJnILka9Anp3wF3AGQtjDhH8jXm0SW8UaIzvZg//p/Xh9YM62HZIh2/D51WwnfxCjq803D+gCaG/nQaTs4hPgDbfztVTlVer4iqVWXcGtGZc4V0UP7rK3WGAuciVyLQjs34Kdtx3vUxvlX1xTFVvW7iUGrtlJTuafkw7081TQ3t3NSw769Gw8v9xix/9ixtwOAJItTst0TnYfbgUZNuYAsSwn8loDV1JLqOymjH0jyjWX3ycuh7BsLSt7r2bQ+OI9t2Zjvx1osQWR3AiRlVJbUcigz71iXM4RPfx4zXfSoiRkVZfe28sYIl92VDbBXppScPs5jq4nKqph2tJsrKUJL0nd7tKJuz3L3M0FmvJnY0wXAvnM9UnDsMfZkoAgTcwCqU4e4qRhhajrSennOCPpxsGZfb/3YfgIImLMZS47g8FIp3B/eJy5lhMKVZgDvry0OLTlECMzfncHGeHxSOwvgjl14b2/EE8VwifNkTz+N0bObYUyYAsE18zP+9P26ZfDg/IDkiQgJtqsSXvdGbDPZUdwwh9vMVR6fTMjPydl9mpGjA7uimr27CNmjuBDrHi4AtF/NYYeHG/o3ad/oHviktbUJ9MXpT1doRNT7uReb8nLFZ03e9/2rlDQ9r4vT6GIr6Z5wfA6qNtzqgKcQY2xcyh9fSPMoiw7c6Iq5IKKbtgrYPOC62h2cCU3RNAj+g9QfRF9lkb+416Fkfx7fdIXchvq4o44/z51RLOs3i5pE3486zfeoDpXIm5hQULdbwsIO/SWIR5Lx0j/m7A47mQbOuq6wX6U57TF5OOLipAiVLAiR69+mVTCPVSlG2kAOyBug8+95/sHOEv8oz76kC4NWM/KaXNmnl5h7cWvBo78w3zc3JCcjgn9/vUwluVfqr0f8P7+NhQey2BkUWOAyXrrnu9HEb9Syd7qejwS/Cs3N9KXPpeO+5d/rYXVOaLBEjvZzPkQ/1AdVKlNAHRbdiNc0yWTcV1jt/CvIxL5TIlsdUH5Ebnx6AfTYfc9doO+px6pN5ud+kTslPaDV2FMnc2s85oI1IkDhW7y0t8PxtP+5oZZB34+POAG/podjeorIzaOsZlH7iM+x8tFusvmociG2js0d3oDQU/9PcQpOw5usYmvtOnydDYwL+yOGy3GnPQ93sOkGClsHgeJunLm7EYjDIVfcQuo49bHbBmiQRhxNKpEAeRCJFKycrb+LWhjf1v/Fi74mwtmqvKtQO90WX4YZI6LbyAU4oR/4A/wqrdDCRlKkgHzY3AMLkPMF7hmCFxVzoYxkQ2se9O3hNFIgWTpeyJnfVlAKoDkxcHVDuYbGPtVnbhJkjZzPyYw4Mmp4u7wQ26GF3wQk6qTZk2+Mpf7VRPVIQg6DEVmIQgLY7sFzpE+zMQYeASKQZYDvYj5DhN9AGV3VnFsFAn2pqahU/jUXpRTPsVnmI/r+N37KEYwa+e0vuQywGsEykf1CZpliqdyPKJUIOki3IVUKYIIpHgveDuYJwU+Tsr5OUF5bSco+suoXphAXuew12uqPsPZgYkFZRbLL9V8ND5t+yTzzLp6Xs46SDXol7gckZklkGrhDD63M+i0CtKPArGLOFdoxC2EUALLJfr5NGO3KzTOwrij6Ym7QPZG4tDwT1MhQekg+bdDZAXV/gvyYsUUpKj99SlGGqoQs5YBnBof6nHkRlP6htvdH3l51vPyxtbDJH3Yla2PHEv5eNSkHd/lTTBS+E1I3f+dsAx8P68v1zGxw6vh0te3F0UXidSuY8pF1MLJHFnwADNUzhxVLnqwRYeyfL+DkJ/YDvi8IipZYSmh1AmcAXBBjs3Iw3lQBLAIsKipHjrvadOJnPj+Qbbb5pnHaErGD3AAQA8n1RnNpYVGEZ0pc4Va5lkg50pA7V6Z0fQkP21UBbHjfewoNn3emnBfws+SZBHw2ISXws8624GfRDtCFj6qN0ueqc7G3GgKy56rTk8bRgm8EDD9n2F6wJI2vxYuHReakU2eSaP0HN/hZibGZp125vr15iee64ICdLJS0jvsJNxgJ16lliRgAcmPvZ08P/HDhUHGYtIllWzFHeH9hISBLMxFAyDe067YK8VdYR0kNzwjkc5rZCw/vGpmnBrPhT6ITJ8J+aX6RyOXFUQ/BpeMkDd626VLEYzRtogSlYIKMPljUIJRkTWd6mOfjHCaj4GV9SMjTgqim4cjRU5kEDzn85JqslkaYE2VPmAycAwYsw2J+W0OBmnJoRUfjpVBBP/Hw36YQDOiMXh1+t4TE2IK0Yocjz6IBaJc6WtJ6zI+BdcCCxMWph1EG26yP72VwbRW5fK0EdojDbzG4dhMGvM8JEMC+DYYYJOrHTaGvhMDh/2lkb2kog7iFuZmFvQomfiFt+lU3I53omLjnGwfkEXd4S2j0IX3to6fMeEScBMWArdYSqzsztlO+nGo4gxmu3hcNKj+1lyMBPJWHACPcJKd0jdb320+Tk9Nu0YPb1KSeJXaUgunnfbtTrb5xcZalxvFW8nulm8sxB9BrqlMFU27JJlitGQKP6uPklqw5c5kRdRb2MXPVgaKp4+glK4tm3B3f+M27hI5HdKuMpecN7sXaMAaYYXRUHwGRENBRl4S4KCcerFRSvzkUXyUPd1AelRJXLJUc4xXAS8yWHCabU4UuXErLHMBNZNKRjKrowugvUgkLgJvh+IywFjfJISIC1yEAX5PDNyE/ENKltjwRaDR3IT0j0qrsYABt4tvhljafvt3xcZGHeH1EsqZpd1KgbzCsaQQy2ogr35qIE2rrAYX3RdwDCYviuWQMFKmJW+sI5obveuKCWW9j0ZsnmOx+ZUlzI0CCibkzOONIgFGpueQsqlEe+vzTLRDxW/zRngmOhMiY/AC7oUgOdKGoxMpm0KntkouZCeeLXGIJWBURtxSVOS7TzoMsCuJkTkVI5E0AZB+5G4No+iKqWVeTyhAQ5XpGMJCUC2s7ZL13+tKMMN0vlscjfFQVGNwmXbp9wtgzayJRJhL9uxKuzqEJFfSWN2uqMOQwUbtJYBY+MMQFYS7LCXT6jspNMZLCR7ERvhJZeuffcSziAx7UUcwX8Do4rTAolQPnw+OkhGhk7+lAi/LomZSbRPGzK+Z6JTsGOlPPtbACZwGafeu2TjfSfj4ZLLQWRoB+uVO580JvQ/acINPfMd2Gu6NyhCaJma1gHS7rnggi9CUFbtFPQB7msaS38b5JfETgiG0VYS6FqYLfag59imNV4SdLsXCSV9WO1CCqMtXOjcYO+mCNJZT+nc/093zv16cZOVSE+0uRHZ2/jq9u0IeZfdaKo4UBNrgFgI5ujIUO+6hXGkQymkIVI+Cruhx8JwcwSASo/LtCkDrUCkmP8aCLEoVAOJzYwtywphXrLFF2JblQ/UX5vwlZfnan5km1fEcpwzeYVBzYfMCMmmU1xemF6pmHdJAX9RXk3hxeakIKsNRpTvjt5aPViFab8PSWLkrh7YV107rhwXZigGxGKtqlKYh8/MNhnNaKkeGuNfTevYxVV2N1AWojgV98Eqk4WPhD4sL6dtbEaSHlEdNVCGKnnsp/E3yQkXMmu0NzMKAo33rPzbqKHZ63abQdvT1XXNJ4uWiFF7TZPx4CvF5wS6GTEMPOOgkbnUGMXRcS/Envpb13B2LK+I6VZNRwvKRaUtakuYWlIhBi8qugUalp/rV6d0g2Mo3+6kFP6nyfLzsh14aLCLFQI6hGm+TUrH8X9b3ygBucYk40KSNLQgl2y6gvJPZCmNamsRtLCXnVDf++Xj9cVlkYvmrIoVYr9erD8hbjTeG3SvEy0iBVg3kbnylO5oxfAPx3QkmPj7OynYZMxDOQNnmnUGJUrJBk6ae+TlhzT3dSHdHlixPqnZ6aQxLiF9ZhFf55pslcBV6Zidg5S4Ab6W5LQK3uLeEP7Yz2Xz0ZEiDjLEnIeBlFaKO1XMcIMwD+wVcVVtED97WV4j1CELAgIO8wcx6ovB0FQ8gQ4+xOYqTixjcRlh5UEqEsUsFKJUPidTST3hAZUEiN6tULOmBb3CMHofvuHTJqqQkfOdqvCQLrlEcxz5/CT8gLKUSM1t4TWynAeDS2lHYrBTqC6N4zedE8Tw/w3jUKEPNj6tFoL9kfG6tg1IrUZTiLgb1HbgS2MiGyh8SWksQJqwWg3SlMAjlDuPz2YmfK3KFfFYa6EKB1nRlg3lrc3G6410EDwQ5sSJHfU014Zm6JSEQGD6u5IGnu3eVTAqyyvYsG1qaLxV/7aJJTRK8SgJOJy3w/TOg75/4l6YvTpNSJwopJWtLrTKWYDimqHWaSur2QLMlOg+rcs7F08wV0/rGLDAusnmPqfkThmmtk/M5Hjc8ElQBqkh570j+2SvClbmKCAQFtHnH9WqUHerK0wesfcCEN24a5vDWNelSHutlmdeqQ6PxnAsu09KRg4cMaXWsm1cNz7i2HtV/IrEYPG6FU9nx4XedydDQ0Qadv40xfYE+zs+Iivx8Tu34pAiZ3GniVqfbfZ9UZDB15YjqJ93h5IxIH3cdcgMxYFT+00hh2Ku0d+9A74gC/qK+aipwGCAsxujDJ+ZxU6juTtTPE/izJKOHUM6W7h5qT6S5XF+bnkMX7lNFKbZSEtSLd+F87eB9/Uzu186swZj61RdB1SJ+7gQnKnUfl3vKEjTt8Wm/iC6S7pc4HBl+hGsi2+8FmNuQWvB4I0XAg4UmHRH3W7tKiFx7PCqSBO8OHZq4A5wW/GWuA44JhCc93rZBYwoORir89KKatRfZ07gPbMeongtKNepyKiKw0nJzb5ZYde2iVddGdOXLRkktybZjSdqVkia2UksClZ0FC0u5GFpXlaXo3gJ3W2dPnyhMweK1df/JAQL3/1th0MEGHRyGlT4MPZmgBsmWLsEO3a9cyaFVOhrKY8HSNGx90ddod01rXUMIrjTfYDCdeOMpwwC6ZSYavdKB7+DVzRTcB8UwSmQ3x+mk4gx+eKCce0fHx72X5hw61JVJe0ZfYatWJ/3fueIxtvMZNY6zdawlnOX/fXFtRmu9f7Sx/k25fnb86evb4tfhrNns5Slians74BJzuheWtTvshbyg6KjvvOljFv3hTdRQ9g2GsPtcUzrq/mVH/42up+YEFrOrqHVAfBhHm8d376AqVyXqilGCzXJtpLw4OV/R+DgHp5noG7QWrfsKVikhJZABhID6rLWo9IeB9dw2MYPAYTU5e240qGmcqSJwUp+4mYk7drFjS9dTEngHdpgxtaVU8QXjB0h+Og7GGgAHWGiHzDTOSIAUBNyNfXFqA68i9uCL4eNC8qanRi8mvzZl/jrCxfRRBv3Ji5DMN9X9/zD2fTx6+Ni5v/7V9bLhK7fujQNg1kIajchYMjaQILm8enQhL0y+uKS6MZpS8Lxea1uP3uCPLBG/uiTouDB+9JqnzBFXzPzjoiLilrnHN0+I54DaxozQOxko+9MxJPSM/x31ghywhGu6VyFVH4CN5wQQ2igcg5wT2yLSfmEP6k62GVBTiNqd54Smw1zERQo2dd1q1MVdNIpX7CDcikp/UDIayGw0WqEqqFmbLifhwqiHlxBMhqvHrFTg7X1L14nODyKcI1moPFGjIhbl9LqvSwgzH1aV5QnsYbtxMfQ/RXotLnSBymKx4DJ4Dw/fhTqxQu5UqlzepBXwsbnryFx5nDrWYxG5qPYEL7h3XgiFClAQoUTsv7qBk5Ey2GokKSjnk3F1BxfFCmU03CtaoJUbiYTfceWSLLBWHj78f1aUhGtcKkc+vOAfEjCB11wSIkmk8uO0aBy+t+WfQbYW9TIU8msku8MiQ94RlCgw4iGnBLxruj6prBzpUR2vq2kV+K0OxtNfbH1dLjoSU1qyTIpEFz3Vhw+kY/f2+Wxec7kTtLCfRp4c3znnzyh4ANG367tF7u9xW2Bo/w7G9h+m/9FAPNxRFhozesU2mkYxfD3ouOMf1fS8vShCv8ltKochNI2pNwFTd8eSC1ylYQEXGAoHxZBVrFHZ8NXDHa192eJgQWN4adpZuGCJwa2hwdVJ79yJYE0Wm0n02RqYMV0cXeipfuBghMU8OgCOuSz/YVKflJNfWRFnwcBPyD3smMv98sBjptkhyBSjHfU3XFbr0eFHszIuh28vAMwP8IDdE7NojY5ET94T5qpj1ZQi2nbYdgaUwXNejJtZ3VT9Ioh/+MordS+WmWkJTzwDoEFzwrtKLbdMAjcXNRJQmMvA8pYEd6w/g6d6EN0/MSrzlLLeJdYIwtgcbuV0mHDFpXXZPWZD8+OxEVnmu6EdzKGtGLNSap9SfENFz4z2m8os3KbC6eovbdGbH+X0sMwiYMVj4j/RW0IYtv/jdXZtrDzg+DKbD5FwRosa1bqmMKrGWI5T0lyGIS3oj9ckUmWhUz49jNov3Dq7M4jWM1vHkX4FzrzVqiHasb60RWaIXNqzmRRJY5AZFXXj1Ux1ohBO0vS1GGXTV3eHQIOdD2aiN0Jr/wtTq77I11gCAA=='
$HvRunSha = '90d974648e268610b1bf738bfa31170ccf9c3f6bf00499d5afb125c82a477555'
$HvStepsPrefix = 'guardian'
$HvStepsText = Expand-HvText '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'
$HvStepsSha = '26ff15752f330c629fa356432296f84a826712f0d045ac2f7c46dc82568ca274'

# @runner
# Lets another host open this virtual machine's TPM (ADR-0115 section 8.4): that host's guardian (its public part, which the server read on
# it and injects) is added to the key protector. No private key moves. The checks below refuse before anything is written.
try {
    Import-HyperV
    if (-not (Test-Param 'vmId') -or -not (Test-Param 'opId')) { Stop-With 'invalid_params' 'The request does not name the virtual machine and the operation.' }
    if (-not (Test-Param '_guardian') -or -not (Test-Param '_guardianThumbprints') -or -not (Test-Param '_guardianName')) {
        Stop-With 'invalid_params' 'The request does not carry the other host''s guardian. Send it through the server.'
    }
    if (-not ((Get-Text $p '_guardianName') -cmatch '^EasyRMM [A-Za-z0-9-]{1,40} [0-9a-f]{8}$')) { Stop-With 'invalid_params' 'The name for the other host''s guardian is not one the server makes.' }
    $vm = Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')
    Assert-VmChangeable $vm
    if ([int]$vm.Generation -ne 2) { Stop-With 'not_supported' 'A virtual TPM is for generation 2 virtual machines. This one is generation 1.' }
    if (-not (Test-GdClient)) { Stop-With 'guardian_unavailable' 'This host has no Host Guardian client, so it has no guardian to share.' }
    $status = Get-GdVmStatus $vm
    if (-not $status.tpm -and -not $status.encryptState) { Stop-With 'tpm_off' 'This virtual machine''s TPM is off, so there is nothing another host would need to open.' }
    Assert-VmOff $vm
    Assert-VmNotBusy $vm
    if (-not $status.protector.readable) { Stop-With 'protector_unreadable' 'The Host Guardian client could not read this virtual machine''s key protector. Nothing was changed.' }
    if (-not (Test-GdOwnerHere $status.protector)) {
        Stop-With 'tpm_owner_missing' 'This host does not hold the keys of the guardian that owns this virtual machine''s TPM, so it cannot let another host open it. Do it on the host that made the TPM.'
    }
    $want = Get-Prop $p '_guardianThumbprints'
    $sign = Get-Text $want 'signing'
    $enc = Get-Text $want 'encryption'
    $text = Get-Text $p '_guardian'
    $meta = [ordered]@{ ok = $false }
    if ($text.Length -le 16384) {
        try { $meta = Read-GdMetadata ([Convert]::FromBase64String($text)) } catch { $meta = [ordered]@{ ok = $false } }
    }
    if (-not $meta.ok -or $meta.signing -cne $sign -or $meta.encryption -cne $enc -or (Test-GdKeyHere (Get-GdStoreCerts) $enc)) {
        Stop-With 'guardian_mismatch' 'The other host''s guardian does not match what the server read on it, or it is not a guardian''s public part. Nothing was changed. Read the other host again.'
    }
    if (Test-GdNames $status.protector $sign $enc) { Stop-With 'already_granted' 'The other host can already open this virtual machine''s TPM. Nothing was changed.' }
    $start = ((Get-Prop $p 'startVm') -eq $true)
    $params = [pscustomobject][ordered]@{
        vmId = (ConvertTo-GuidText $vm.Id)
        vmName = [string]$vm.Name
        peerDeviceId = (Get-Text $p 'peerDeviceId')
        startVm = $start
        guardianName = (Get-Text $p '_guardianName')
        guardianSigning = $sign
        guardianEncryption = $enc
        guardianMetadata = $text
        ownerSigning = $status.protector.owner.signingThumbprint
        ownerEncryption = $status.protector.owner.encryptionThumbprint
    }
    $steps = @(
        @{ name = 'import_guardian'; title = 'Add the other host''s guardian (its public part)'; atomic = $true; onFail = 'end'; rollback = 'remove_guardian' }
        @{ name = 'grant'; title = 'Let the other host open the TPM'; atomic = $true; rollback = 'restore_protector' }
        @{ name = 'start'; title = 'Start the virtual machine'; atomic = $true }
    )
    $r = Start-HvOperation 'tpm_grant' 'vm_tpm_grant_host' (Get-Text $p 'opId') (Get-Prop $p '_hold') $vm @('vm') $params $steps 'Nothing has been changed yet.' $HvRunText $HvRunSha $HvStepsPrefix $HvStepsText $HvStepsSha
    Write-Result $true $r $null $null
} catch {
    Stop-ForHyperVError $_
}
