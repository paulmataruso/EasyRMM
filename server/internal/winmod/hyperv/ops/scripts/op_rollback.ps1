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

# The operations actions (ADR-0099 section 1b; docs/notes/hyperv-safety-contract.md section 7). They read and change the journal and the
# holds under the journal mutex, and the runner does the rest. Nothing here cancels a job unless a person asked for that job.

function Test-OpenEntries {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -ne $fn_e -and ([string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running')) { return $true }
    }
    return $false
}
function Get-RunnerReasonText([string]$fn_Reason) {
    switch ($fn_Reason) {
        'all_signed' { return 'Machine policy requires every script to be signed (AllSigned), so the Hyper-V runner cannot be started here.' }
        'folder_acl' { return 'The runner folder has an owner or access list other than SYSTEM and Administrators, so it is not used.' }
        'files_changed' { return 'The runner files are missing or do not match their pinned checksums.' }
        'task_disabled' { return 'The runner task is disabled.' }
        'no_ack' { return 'The runner did not answer within 15 seconds.' }
    }
    return 'The runner is not set up on this computer.'
}

# hold_release: the host's hold of one operation goes, under the journal mutex. The entry is not touched. False when there was none.
function Remove-HoldIfThere([string]$fn_OpId) {
    $fn_mx = Lock-OpJournal
    try {
        if (-not (Test-OpSubKey ('Hold\' + $fn_OpId))) { return $false }
        Remove-HostHold $fn_OpId
        return $true
    } finally { Unlock-OpJournal $fn_mx }
}

# Whether an entry in this state is open (starting, running or interrupted).
function Get-EntryOpenState([string]$fn_State) { return ($fn_State -eq 'starting' -or $fn_State -eq 'running' -or $fn_State -eq 'interrupted') }
# A VM as this host sees it now, by its ID: {present, enabledState, at} (Get-VmCimNow: Hyper-V's WMI, never Get-VM).
function Get-VmNowView([string]$fn_VmId) {
    $fn_now = Get-VmCimNow $fn_VmId
    $fn_state = $null
    if ($null -ne $fn_now) { $fn_state = $fn_now.enabledState }
    return [ordered]@{ present = ($null -ne $fn_now); enabledState = $fn_state; at = (Get-NowText) }
}
# ---- op_status ----
function ConvertTo-EntryView($fn_E, [bool]$fn_Full) {
    $fn_o = [ordered]@{}
    foreach ($fn_prop in $fn_E.PSObject.Properties) {
        if (-not $fn_Full -and ($fn_prop.Name -eq 'steps' -or $fn_prop.Name -eq 'outputs')) { continue }
        $fn_o[$fn_prop.Name] = $fn_prop.Value
    }
    if ($fn_Full) {
        $fn_o['detail'] = 'full'
        # Each step that names a job shows that job as it is now, read by its ID (the runner decides about it; this only reports).
        foreach ($fn_s in @($fn_E.steps)) {
            if ([string](Get-Prop $fn_s 'jobId') -ne '' -and @('bits', 'cluster') -notcontains [string](Get-Prop $fn_s 'jobKind')) { Set-Prop $fn_s 'job' (Read-JobInfo ([string]$fn_s.jobId)) }
        }
        # The step that runs now shows the operation's VM as this host sees it now: registered here or not, and its EnabledState. A move's
        # console offers Cancel only while the source still shows the VM in the state it started in (ADR-0115 W3-3; the spike, S2).
        $fn_vmId = ConvertTo-PlainGuid (Get-Prop $fn_E 'vmId')
        $fn_now = @($fn_E.steps | Where-Object { [string]$_.state -eq 'running' })
        if ($fn_vmId -ne '' -and $fn_now.Count -gt 0 -and (Get-EntryOpenState ([string]$fn_E.state))) { Set-Prop $fn_now[0] 'vmNow' (Get-VmNowView $fn_vmId) }
    } else {
        $fn_o['detail'] = 'summary'
        $fn_o['stepCount'] = @($fn_E.steps).Count
    }
    return $fn_o
}
function Get-StatusText($fn_R) { return (ConvertTo-Json -InputObject $fn_R -Compress -Depth 14) }
function Get-OpStatus([string[]]$fn_Ids) {
    $fn_open = $false
    $fn_entries = @()
    $fn_now = [datetime]::UtcNow
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_state = [string]$fn_e.state
        $fn_isOpen = ($fn_state -eq 'starting' -or $fn_state -eq 'running' -or $fn_state -eq 'interrupted')
        if ($fn_state -eq 'starting' -or $fn_state -eq 'running') { $fn_open = $true }
        $fn_asked = (@($fn_Ids) -contains $fn_id)
        if (-not $fn_isOpen -and -not $fn_asked) {
            $fn_ended = ConvertTo-UtcTime $fn_e.endedAt
            if ($null -ne $fn_ended -and ($fn_now - $fn_ended).TotalDays -gt 30) { continue }
        }
        $fn_entries += [pscustomobject]@{ view = (ConvertTo-EntryView $fn_e ($fn_isOpen -or $fn_asked)); open = $fn_isOpen; asked = $fn_asked; at = [string]$fn_e.endedAt }
    }
    $fn_tombs = @()
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone'; if ($null -ne $fn_t) { $fn_tombs += $fn_t } } catch { $null = $_ }
    }
    $fn_holds = @()
    foreach ($fn_h in @(Get-HostHolds)) {
        $fn_v = Get-Prop $fn_h 'hold'
        $fn_holds += [ordered]@{
            opId = $fn_h.opId
            startedAt = Get-Prop $fn_v 'startedAt'
            lastProgressAt = Get-Prop $fn_v 'lastProgressAt'
            stalledLimitSeconds = Get-Prop $fn_v 'stalledLimitSeconds'
            ceilingSeconds = Get-Prop $fn_v 'ceilingSeconds'
            kind = Get-Prop $fn_v 'kind'
            vm = Get-Prop $fn_v 'vm'
            live = $fn_h.live
            hasEntry = $fn_h.hasEntry
        }
    }
    $fn_runner = Get-OpRunnerState $fn_open
    # What was asked for by name and is not here at all: no entry and no tombstone under that ID (one that cannot be read is here). It is
    # never cut, so the server can tell this from an entry that was left out of the answer below.
    $fn_there = @(Get-OpSubKeyNames 'Ops') + @(Get-OpSubKeyNames 'Tombstones')
    $fn_missing = @($fn_Ids | Where-Object { $fn_there -notcontains $_ })
    $fn_cut = [ordered]@{ entries = 0; tombstones = 0 }
    # 56 KiB of the 64 KiB result: tombstones go first (oldest first), then ended summaries, then the jobs of ended entries. Never an open entry, an
    # entry asked for by name (the server reads its record from it, and would ask again for good) or a hold.
    $fn_tombs = @($fn_tombs | Sort-Object { [string]$_.endedAt } -Descending)
    $fn_ended = @($fn_entries | Where-Object { -not $_.open -and -not $_.asked } | Sort-Object { $_.at } -Descending)
    $fn_keepOpen = @($fn_entries | Where-Object { $_.open -or $_.asked })
    while ($true) {
        $fn_r = [ordered]@{
            schemaVersion = 1; generatedAt = (Get-NowText); hostName = [Environment]::MachineName
            bootTime = (ConvertTo-TimeText (Get-HostBootTime)); runner = $fn_runner
            entries = @(@($fn_keepOpen | ForEach-Object { $_.view }) + @($fn_ended | ForEach-Object { $_.view }))
            tombstones = @($fn_tombs); holds = @($fn_holds); truncated = $fn_cut; missing = $fn_missing
        }
        if ((Get-StatusText $fn_r).Length -le 57344) { return $fn_r }
        if ($fn_tombs.Count -gt 0) { $fn_n = [math]::Max(1, [int]($fn_tombs.Count / 4)); $fn_tombs = @($fn_tombs | Select-Object -First ($fn_tombs.Count - $fn_n)); $fn_cut.tombstones += $fn_n; continue }
        if ($fn_ended.Count -gt 0) { $fn_n = [math]::Max(1, [int]($fn_ended.Count / 4)); $fn_ended = @($fn_ended | Select-Object -First ($fn_ended.Count - $fn_n)); $fn_cut.entries += $fn_n; continue }
        return $fn_r
    }
}

# ---- requests that carry an epoch: found and checked under the mutex ----
function Get-RequestEntry([string]$fn_OpId, [int]$fn_Epoch) {
    $fn_e = Read-OpEntry $fn_OpId
    if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
    if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
    return $fn_e
}
# A step that was interrupted goes back to the start, unless its job still runs: then it is watched again, and the runner sees it end.
# A writing step first has its staged output deleted: a file it did not see finish is never used.
function Reset-StepForResume($fn_E, $fn_Step) {
    if ([string](Get-Prop $fn_Step 'jobId') -ne '' -and [string]$fn_Step.jobKind -ne 'bits') {
        $fn_info = Read-JobInfo ([string]$fn_Step.jobId)
        if ($fn_info.found -and (Test-JobActive ([int]$fn_info.jobState))) { Set-Prop $fn_Step 'state' 'running'; Set-Prop $fn_Step 'error' $null; return }
    }
    if ([string](Get-Prop $fn_Step 'jobId') -ne '' -and [string]$fn_Step.jobKind -eq 'bits') {
        $fn_j = Get-BitsJobById ([string]$fn_Step.jobId)
        if ($null -ne $fn_j -and [string]$fn_j.JobState -ne 'Error' -and [string]$fn_j.JobState -ne 'Cancelled') { Set-Prop $fn_Step 'state' 'running'; Set-Prop $fn_Step 'error' $null; return }
    }
    if ($fn_Step.writing -eq $true) {
        foreach ($fn_i in @($fn_Step.outputs)) {
            $fn_o = @($fn_E.outputs)[[int]$fn_i]
            if ([string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            if ([string]$fn_o.kind -eq 'stagedFile' -and (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf)) { $null = Remove-FileSafely ([string]$fn_o.value) $null }
            if ([string]$fn_o.kind -eq 'stagedFile') { Set-Prop $fn_o 'state' 'planned' }
        }
    }
    Set-Prop $fn_Step 'state' 'pending'
    Set-Prop $fn_Step 'attempt' ([int]$fn_Step.attempt + 1)
    Set-Prop $fn_Step 'jobId' $null
    Set-Prop $fn_Step 'jobKind' $null
    Set-Prop $fn_Step 'job' $null
    Set-Prop $fn_Step 'work' $null
    Set-Prop $fn_Step 'error' $null
}
# Resume or Roll back: the entry goes back to running with the next epoch and no acknowledgement, the runner is started, and the
# script waits for it. When no runner answers, the entry is put back as it was (interrupted) and nothing runs.
function Resume-OpEntry([string]$fn_OpId, [int]$fn_Epoch, [string]$fn_Direction, $fn_Ids, [string]$fn_RunText, [string]$fn_RunSha) {
    $fn_why = Install-OpRunner $fn_RunText $fn_RunSha '' '' ''
    if ($fn_why -ne '') { Stop-With 'runner_unavailable' (Get-RunnerReasonText $fn_why) }
    $fn_mx = Lock-OpJournal
    $fn_step = ''
    try {
        $fn_e = Get-RequestEntry $fn_OpId $fn_Epoch
        if ([string]$fn_e.state -ne 'interrupted') { Stop-With 'not_interrupted' 'This operation is not interrupted.' }
        $fn_touched = @($fn_e.steps | Where-Object { [string]$_.state -ne 'pending' -and [string]$_.state -ne 'skipped' })
        if ($fn_Direction -eq 'rollback') {
            if (@($fn_touched | Where-Object { [string](Get-Prop $_ 'rollback') -ne '' -and [string]$_.state -ne 'rolled_back' }).Count -eq 0) { Stop-With 'no_rollback' 'There is nothing to undo in this operation.' }
            Set-OpValue ('Ops\' + $fn_OpId) 'ids' (ConvertTo-Json -InputObject @($fn_Ids) -Compress)
        } else {
            $fn_todo = @($fn_e.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
            if ($fn_todo.Count -gt 0) { Reset-StepForResume $fn_e $fn_todo[0]; $fn_step = [string]$fn_todo[0].name }
        }
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        Set-Prop $fn_e 'state' 'running'
        Set-Prop $fn_e 'direction' $fn_Direction
        Set-Prop $fn_e 'ackAt' $null
        Set-Prop $fn_e 'error' $null
        Set-Prop $fn_e 'lastProgressAt' (Get-NowText)
        $null = Write-OpEntry $fn_e
        if (Test-OpSubKey ('Hold\' + $fn_OpId)) { Set-HostHoldFields $fn_OpId @{ lastProgressAt = [string]$fn_e.lastProgressAt } }
    } finally { Unlock-OpJournal $fn_mx }
    if ((Start-OpRunner) -and (Wait-OpAck $fn_OpId 15)) { return [ordered]@{ opId = $fn_OpId; epoch = ($fn_Epoch + 1); state = 'running'; step = $fn_step } }
    if (Test-OpRunnerRunning) { return [ordered]@{ opId = $fn_OpId; epoch = ($fn_Epoch + 1); state = 'running'; step = $fn_step } }
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -ne $fn_e -and $null -eq $fn_e.ackAt) { Set-Prop $fn_e 'state' 'interrupted'; $null = Write-OpEntry $fn_e }
    } finally { Unlock-OpJournal $fn_mx }
    Stop-With 'runner_unavailable' (Get-RunnerReasonText 'no_ack')
}
function Close-OpEntry([string]$fn_OpId, [int]$fn_Epoch, [bool]$fn_Housekeeping) {
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) {
            if (-not $fn_Housekeeping) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
            $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
            Remove-HostHold $fn_OpId
            return [ordered]@{ opId = $fn_OpId; epoch = $fn_Epoch; state = 'absent'; entry = 'absent'; holdDeleted = $fn_had }
        }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
        $fn_state = [string]$fn_e.state
        # An entry that has already ended (failed, canceled, rolled back, succeeded, abandoned) is not running and holds nothing: there
        # is nothing to close. The answer says so, with its real state, so that the server settles its record from the journal
        # instead of being told the entry is "still running". Only a hold left behind by an earlier ending is removed.
        if (@('succeeded', 'failed', 'canceled', 'rolled_back', 'abandoned') -contains $fn_state) {
            if (Remove-OpEntryKeys $fn_e) { $null = Write-OpEntry $fn_e }
            $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
            Remove-HostHold $fn_OpId
            return [ordered]@{ opId = $fn_OpId; epoch = [int]$fn_e.epoch; state = $fn_state; entry = 'ended'; holdDeleted = $fn_had }
        }
        $fn_closable = ($fn_state -eq 'interrupted')
        if (-not $fn_closable -and ($fn_state -eq 'starting' -or $fn_state -eq 'running')) {
            $fn_last = ConvertTo-UtcTime $fn_e.lastProgressAt
            $fn_closable = ($null -eq $fn_last -or ([datetime]::UtcNow - $fn_last).TotalMinutes -ge 30)
        }
        if (-not $fn_closable) { Stop-With 'not_closable' 'This operation is still running and making progress.' }
        Set-Prop $fn_e 'state' 'abandoned'
        Set-Prop $fn_e 'endedAt' (Get-NowText)
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        Set-Prop $fn_e 'closedBy' ([pscustomobject][ordered]@{ at = (Get-NowText); housekeeping = $fn_Housekeeping })
        $null = Remove-OpEntryKeys $fn_e
        $null = Write-OpEntry $fn_e
        $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
        Remove-HostHold $fn_OpId
        return [ordered]@{ opId = $fn_OpId; epoch = [int]$fn_e.epoch; state = 'abandoned'; entry = 'closed'; holdDeleted = $fn_had }
    } finally { Unlock-OpJournal $fn_mx }
}

# ---- an entry's one-time keys (ADR-0115 section 8.5, W3-6b) ----
# A guardian copy's receive makes a key pair in the machine key store, named "EasyRMM-<kind>-<opId>" and listed as an output of kind key, to
# open the envelope it waits for. Nothing can use it once its entry has ended, so it goes when the entry is released (op_pair_end) or closed
# (op_close), as when its own steps delete it. Only a key with exactly that name is deleted. The caller holds the journal mutex and writes the
# entry. True when a key was deleted.
function Remove-OpEntryKeys($fn_E) {
    $fn_gone = $false
    $fn_want = 'EasyRMM-' + ([string]$fn_E.kind).Replace('_', '-') + '-' + [string]$fn_E.opId
    foreach ($fn_o in @($fn_E.outputs)) {
        if ([string]$fn_o.kind -ne 'key' -or [string]$fn_o.value -cne $fn_want) { continue }
        $fn_opts = [System.Security.Cryptography.CngKeyOpenOptions]::MachineKey
        $fn_ksp = [System.Security.Cryptography.CngProvider]::MicrosoftSoftwareKeyStorageProvider
        if ([System.Security.Cryptography.CngKey]::Exists($fn_want, $fn_ksp, $fn_opts)) {
            $fn_k = [System.Security.Cryptography.CngKey]::Open($fn_want, $fn_ksp, $fn_opts)
            $fn_k.Delete()
            $fn_gone = $true
        }
        Set-Prop $fn_o 'state' 'gone'
    }
    return $fn_gone
}

# ---- op_pair_end (ADR-0115 section 1.2): the receive half of a move between two hosts is released ----
# The server sends it when the move cannot arrive (the send ended without moving the VM, and a read of the source taken after that shows
# the VM still there), or a person sends it while no send started. Under the mutex: the entry must be waiting at its await step, and the VM
# must not be here, registered or planned (vm_arrived). The await step fails with pair_ended and the entry ends failed, which deletes this
# host's hold. No file is deleted: what arrived stays a leftover candidate of the entry (only the entry's one-time keys go,
# Remove-OpEntryKeys, and the folders a move's receive made while they are still empty). An entry that has ended
# already is answered with its real state, as op_close does, so the server settles its record from the journal.
function Stop-OpPairAwait([string]$fn_OpId, [int]$fn_Epoch) {
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
        $fn_state = [string]$fn_e.state
        if (@('succeeded', 'failed', 'canceled', 'rolled_back', 'abandoned') -contains $fn_state) {
            if (Remove-OpEntryKeys $fn_e) { $null = Write-OpEntry $fn_e }
            $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
            Remove-HostHold $fn_OpId
            return [ordered]@{ opId = $fn_OpId; epoch = [int]$fn_e.epoch; state = $fn_state; entry = 'ended'; holdDeleted = $fn_had }
        }
        $fn_todo = @($fn_e.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
        $fn_waiting = ($fn_state -eq 'running' -or $fn_state -eq 'interrupted') -and $fn_todo.Count -gt 0 -and (Get-Prop $fn_todo[0] 'await') -eq $true -and [string]$fn_e.direction -ne 'rollback'
        if (-not $fn_waiting) { Stop-With 'not_waiting' 'This operation is not waiting for the other host, so there is nothing to release.' }
        if ((Test-VmHereOrPlanned ([string](Get-Prop $fn_e 'vmId')))) { Stop-With 'vm_arrived' 'The virtual machine is on this host now, so the move cannot be released here.' }
        $fn_text = 'The move to this host did not happen, and this host was released.'
        if ([string]$fn_e.kind -eq 'guardian_receive') { $fn_text = 'The copy of the guardian to this host was canceled, and this host was released. Its one-time key was deleted; nothing else was changed.' }
        $fn_why = [pscustomobject][ordered]@{ code = 'pair_ended'; message = $fn_text }
        $fn_step = $fn_todo[0]
        Set-Prop $fn_step 'state' 'failed'
        Set-Prop $fn_step 'endedAt' (Get-NowText)
        Set-Prop $fn_step 'error' $fn_why
        Set-Prop $fn_e 'state' 'failed'
        Set-Prop $fn_e 'error' $fn_why
        Set-Prop $fn_e 'endedAt' (Get-NowText)
        Set-Prop $fn_e 'lastProgressAt' (Get-NowText)
        Set-Prop $fn_e 'epoch' ([int]$fn_e.epoch + 1)
        $null = Remove-OpEntryKeys $fn_e
        # The folders a move's receive made go while they are empty; anything that arrived stays a leftover.
        Remove-MadeFolders $fn_e
        $null = Write-OpEntry $fn_e
        $fn_had = Test-OpSubKey ('Hold\' + $fn_OpId)
        Remove-HostHold $fn_OpId
        return [ordered]@{ opId = $fn_OpId; epoch = [int]$fn_e.epoch; state = 'failed'; entry = 'released'; holdDeleted = $fn_had }
    } finally { Unlock-OpJournal $fn_mx }
}

# ---- job_cancel ----
# Which jobs may be canceled. Only a job read by its ID and a class and type this table names: a merge, a Replica job, a job of a
# clustered VM and any type not named here are refused. The disk-job codes are what the real host's job types show (walking skeleton S15, S16).
function Get-JobCancelClass($fn_J) {
    $fn_class = [string]$fn_J.CimClass.CimClassName
    $fn_type = [int]$fn_J.JobType
    if ($fn_class -eq 'Msvm_StorageJob') {
        if (@(Get-CancelableStorageTypes) -contains $fn_type) { return 'allowed' }
        if (@(Get-MergeStorageTypes) -contains $fn_type) { return 'merge_job' }
        return 'not_allowed'
    }
    if ($fn_class -eq 'Msvm_MigrationJob') { return 'allowed' }
    if (@(Get-ReplicaJobTypes) -contains $fn_type) { return 'replica_job' }
    return 'not_allowed'
}
# Msvm_StorageJob.JobType values seen on a real Hyper-V host (hosted runner, proof 11): 1 is CreateVirtualHardDisk and 6 is
# ConvertVirtualHardDisk. Both write only a file that the operation staged, so canceling one is safe.
function Get-CancelableStorageTypes { return @(1, 6) }
# JobType 5 is MergeVirtualHardDisk (seen in proof 12b). A merge is never canceled: stopping it half-way can damage the disks.
function Get-MergeStorageTypes { return @(5) }
function Get-ReplicaJobTypes { return @() }
function Test-JobClustered($fn_J) {
    foreach ($fn_a in @(Get-CimAssociatedInstance -InputObject $fn_J -Association Msvm_AffectedJobElement -ErrorAction SilentlyContinue)) {
        $fn_g = [guid]::Empty
        if ([string]$fn_a.CimClass.CimClassName -eq 'Msvm_ComputerSystem' -and [guid]::TryParse([string]$fn_a.Name, [ref]$fn_g)) {
            $fn_vm = @(Hyper-V\Get-VM -Id $fn_g -ErrorAction SilentlyContinue)
            if ($fn_vm.Count -eq 1 -and $fn_vm[0].IsClustered -eq $true) { return $true }
        }
    }
    return $false
}
function Invoke-JobCancel([string]$fn_JobId, [string]$fn_OpId, [int]$fn_Epoch) {
    if ($fn_OpId -ne '') {
        $fn_e = Read-OpEntry $fn_OpId
        if ($null -eq $fn_e) { Stop-With 'not_found' 'There is no record of this operation on this computer.' }
        if ([int]$fn_e.epoch -ne $fn_Epoch) { Stop-With 'stale_request' 'The operation changed since this was asked. Read it again.' }
    }
    if ($fn_OpId -ne '' -and [string]$fn_e.kind -eq 'import_copy' -and @($fn_e.steps | Where-Object { [string]$_.jobKind -eq 'bits' -and [string]$_.jobId -eq $fn_JobId }).Count -gt 0) {
        # The copy of an import with copy is a BITS job: it is removed by its ID. The operation then stops, and Roll back deletes what was copied.
        $fn_bits = Get-BitsJobById $fn_JobId
        if ($null -eq $fn_bits) { Stop-With 'not_found' 'The job was not found.' }
        if ([string]$fn_bits.JobState -eq 'Transferred') { Stop-With 'job_finished' 'The job had ended before the cancel.' }
        Remove-BitsTransfer -BitsJob $fn_bits -ErrorAction Stop
        return [ordered]@{ jobId = $fn_JobId; outcome = 'canceled'; jobState = 8; errorCode = 0 }
    }
    if ($fn_OpId -ne '' -and @($fn_e.steps | Where-Object { [string]$_.jobKind -eq 'cluster' -and [string]$_.jobId -eq $fn_JobId }).Count -gt 0) { return (Invoke-ClusterMoveCancel $fn_JobId $fn_OpId $fn_Epoch) }
    $fn_j = Get-JobById $fn_JobId
    if ($null -eq $fn_j) { Stop-With 'not_found' 'The job was not found.' }
    if (-not (Test-JobActive ([int]$fn_j.JobState))) { Stop-With 'job_finished' 'The job had ended before the cancel.' }
    # A clustered machine's storage move that EasyRMM itself started is canceled here; any other job of a clustered machine is the cluster's.
    if ((Test-JobClustered $fn_j) -and -not ($fn_OpId -ne '' -and [string]$fn_e.action -eq 'cluster_vm_move_storage')) { Stop-With 'clustered_vm' 'This job belongs to a clustered virtual machine. Cancel it in Failover Cluster Manager.' }
    $fn_class = Get-JobCancelClass $fn_j
    if ($fn_class -ne 'allowed') {
        if ($fn_class -eq 'merge_job') { Stop-With 'merge_job' 'A merge is never canceled: stopping it half-way can damage the disks.' }
        if ($fn_class -eq 'replica_job') { Stop-With 'replica_job' 'A Replica job is not canceled here.' }
        Stop-With 'not_allowed' 'This kind of job is not canceled from here.'
    }
    if ($fn_j.Cancellable -ne $true) { Stop-With 'not_cancellable' 'Hyper-V says this job cannot be canceled now.' }
    $fn_r = Invoke-CimMethod -InputObject $fn_j -MethodName RequestStateChange -Arguments @{ RequestedState = [uint16]4 } -ErrorAction Stop
    $fn_rv = [int]$fn_r.ReturnValue
    if ($fn_rv -ne 0 -and $fn_rv -ne 4096) { Stop-With 'cancel_refused' ('Hyper-V refused the cancel with code ' + [string]$fn_rv + '.') }
    $fn_until = [datetime]::UtcNow.AddSeconds(30)
    $fn_info = $null
    while ($true) {
        $fn_info = Read-JobInfo $fn_JobId
        if (-not $fn_info.found -or -not (Test-JobActive ([int]$fn_info.jobState)) -or [datetime]::UtcNow -ge $fn_until) { break }
        Start-Sleep -Milliseconds 500
    }
    $fn_outcome = 'pending'
    if ($fn_info.found -and [int]$fn_info.jobState -eq 8) { $fn_outcome = 'canceled' }
    elseif ($fn_info.found -and [int]$fn_info.jobState -eq 7) { $fn_outcome = 'finished_first' }
    return [ordered]@{ jobId = $fn_JobId; outcome = $fn_outcome; jobState = [int]$fn_info.jobState; errorCode = [int]$fn_info.errorCode }
}

# The cancel of a live move of a clustered virtual machine: the cluster's own (Move-ClusterVirtualMachineRole -Cancel). A quick migration is
# never canceled half-way. That it was asked for is written down first, so that the runner can tell a cancel from a failure; whether it
# worked is read from the role, never from this answer.
function Invoke-ClusterMoveCancel([string]$fn_JobId, [string]$fn_OpId, [int]$fn_Epoch) {
    $fn_mx = Lock-OpJournal
    try {
        $fn_e = Get-RequestEntry $fn_OpId $fn_Epoch
        $fn_step = @($fn_e.steps | Where-Object { [string]$_.jobKind -eq 'cluster' -and [string]$_.jobId -eq $fn_JobId })[0]
        if ([string]$fn_step.state -ne 'running') { Stop-With 'job_finished' 'The job had ended before the cancel.' }
        if ([string](Get-Prop $fn_step 'moveType') -ne 'live') { Stop-With 'not_cancellable' 'A quick migration is not canceled half-way.' }
        $fn_want = ConvertTo-PlainGuid $fn_JobId
        $fn_group = @(Get-ClusterGroup -ErrorAction Stop | Where-Object { (ConvertTo-PlainGuid ([string]$_.Id)) -eq $fn_want })
        if ($fn_group.Count -ne 1) { Stop-With 'not_found' 'The cluster does not list the role.' }
        if (-not ([string]$fn_group[0].OwnerNode.Name).Equals([string][System.Environment]::MachineName, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'job_finished' 'The other node owns the role already: the move cannot be canceled.' }
        Set-Prop $fn_step 'cancelAsked' $true
        $null = Write-OpEntry $fn_e
    } finally { Unlock-OpJournal $fn_mx }
    try { $null = Move-ClusterVirtualMachineRole -InputObject $fn_group[0] -Cancel -ErrorAction Stop } catch { Stop-With 'cancel_refused' 'The cluster refused the cancel.' }
    return [ordered]@{ jobId = $fn_JobId; outcome = 'pending'; jobState = 4; errorCode = 0 }
}

# ---- leftovers ----
# Why a folder may not be deleted ('' when it may): a link, a user, a share, an open file, a kind of file that is not ours.
function Get-FolderRefusal([string]$fn_Path, $fn_Fu, $fn_Ids) {
    if (Test-ReparseUnder $fn_Path) { return 'csv_delete_refused' }
    if ((Get-PathReason $fn_Path $true) -ne '') { return 'path_refused' }
    $fn_use = Get-UseReason $fn_Fu $fn_Path
    if ($fn_use -ne '') { return $fn_use }
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_v = Get-FileVerdict $fn_f $fn_Ids
        if (-not $fn_v.ok) { return [string]$fn_v.reason }
    }
    return (Get-SmbBlock $fn_Path)
}
# Where every clustered virtual machine of this node's cluster keeps its configuration, whichever node owns it and whether or not it runs
# (the cluster's own record: Get-VM lists only this node's machines). Nothing on a computer that is no cluster node, or cannot ask.
function Get-ClusterVmRoots {
    $fn_svc = Get-Service -Name ClusSvc -ErrorAction SilentlyContinue
    if ($null -eq $fn_svc -or [string]$fn_svc.Status -ne 'Running') { return }
    try {
        foreach ($fn_r in @(Get-ClusterResource -ErrorAction Stop | Where-Object { [string]$_.ResourceType -eq 'Virtual Machine Configuration' })) {
            $fn_root = [string](Get-ClusterParameter -InputObject $fn_r -Name VmStoreRootPath -ErrorAction Stop).Value
            if ($fn_root -ne '') { $fn_root }
        }
    } catch { return }
}
# Whether a virtual machine of this computer uses the path or anything under it, or a clustered one of the cluster is kept there.
function Test-LeftoverUsed($fn_Fu, [string[]]$fn_ClusterRoots, [string]$fn_Path) {
    if ((Get-UseReason $fn_Fu $fn_Path) -ne '') { return $true }
    foreach ($fn_root in @($fn_ClusterRoots)) { if (Test-PathInside $fn_root $fn_Path) { return $true } }
    return $false
}
# What a file or folder leftover says about itself. "No virtual machine uses it" is said only of what was checked: on a cluster shared
# volume another node's machine may use a file, and only the cluster's record of where each machine is kept is read.
function Get-LeftoverReason([string]$fn_Noun, [string]$fn_What, [string]$fn_Path, [bool]$fn_Used, [bool]$fn_HasFiles) {
    $fn_start = 'A ' + $fn_Noun + ' of ' + $fn_What + '. '
    if ($fn_Used) { return $fn_start + 'A virtual machine uses it.' }
    if ($fn_HasFiles -and (Test-ReparseUnder $fn_Path)) { return $fn_start + 'It is on a cluster shared volume, where EasyRMM cannot tell whether a virtual machine of another node uses a file in it.' }
    return $fn_start + 'No virtual machine uses it.'
}
# $fn_Waiting names the operations whose leftovers the server would not delete yet ('*': all of them).
function Get-LeftoverList($fn_Ids, [string[]]$fn_Waiting) {
    $fn_fu = Get-VmFileUse @()
    $fn_clusterRoots = @(Get-ClusterVmRoots)
    $fn_planned = @{}
    foreach ($fn_s in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) { $fn_planned[(ConvertTo-GuidText $fn_s.Name)] = $true }
    $fn_items = @()
    $fn_cut = $false
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') { continue }
        # An operation that finished leaves only what it emptied (a move between hosts leaves the folders the VM was in, W3-3).
        $fn_what = 'an operation that did not finish'
        if ([string]$fn_e.state -eq 'succeeded') { $fn_what = 'an operation that finished and left it empty or behind' }
        foreach ($fn_o in @($fn_e.outputs)) {
            if ($fn_o.leftoverCandidate -ne $true -or [string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            $fn_row = [ordered]@{ opId = $fn_id; outputIndex = [int]$fn_o.index; kind = [string]$fn_o.kind; path = [string]$fn_o.value; sizeBytes = [long]0; reason = ''; deletable = $true; refusal = $null }
            $fn_k = [string]$fn_o.kind
            if ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf)) { continue }
                $fn_used = Test-LeftoverUsed $fn_fu $fn_clusterRoots ([string]$fn_o.value)
                # What a finished operation "left" and a machine uses is no leftover (a storage move's new folder, or one moved back to).
                if ($fn_used -and [string]$fn_e.state -eq 'succeeded') { continue }
                $fn_v = Get-FileVerdict ([string]$fn_o.value) $fn_Ids
                $fn_row.sizeBytes = ([System.IO.FileInfo]([string]$fn_o.value)).Length
                $fn_row.reason = Get-LeftoverReason 'file' $fn_what ([string]$fn_o.value) ($fn_used -or @('in_use', 'vhd_is_parent') -contains $fn_v.reason) $true
                if ($fn_used -and $fn_v.ok) { $fn_v = New-FileVerdict $false 'in_use' }
                if (-not $fn_v.ok) { $fn_row.deletable = $false; $fn_row.refusal = [string]$fn_v.reason }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container)) { continue }
                $fn_used = Test-LeftoverUsed $fn_fu $fn_clusterRoots ([string]$fn_o.value)
                if ($fn_used -and [string]$fn_e.state -eq 'succeeded') { continue }
                $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                $fn_row.sizeBytes = Get-FolderBytes ([string]$fn_o.value)
                $fn_row.reason = Get-LeftoverReason 'folder' $fn_what ([string]$fn_o.value) ($fn_used -or @('in_use', 'vhd_is_parent') -contains $fn_why) ($fn_row.sizeBytes -gt 0)
                if ($fn_used -and $fn_why -eq '') { $fn_why = 'in_use' }
                if ($fn_why -ne '') { $fn_row.deletable = $false; $fn_row.refusal = $fn_why }
            } elseif ($fn_k -eq 'plannedVm') {
                if (-not $fn_planned.ContainsKey(([string]$fn_o.value).ToLowerInvariant())) { continue }
                $fn_row.reason = 'A planned virtual machine that an import check or an import left behind.'
            } elseif ($fn_k -eq 'bitsJob') {
                if ($null -eq (Get-BitsJobById ([string]$fn_o.value))) { continue }
                $fn_row.reason = 'A download job that is still registered.'
            } else { continue }
            if ($fn_row.deletable -and (@($fn_Waiting) -contains '*' -or @($fn_Waiting) -contains $fn_id)) { $fn_row.deletable = $false; $fn_row.refusal = 'peer_inventory_stale' }
            if ($fn_items.Count -ge 200) { $fn_cut = $true; break }
            $fn_items += $fn_row
        }
    }
    # What an import with a new ID left under the exported machine's ID. These are no outputs of the record, so they are numbered from 5000.
    foreach ($fn_c in @(Get-ImportedCopies)) {
        foreach ($fn_s in @(Get-ImportStrays $fn_c.copy)) {
            if ($fn_items.Count -ge 200) { $fn_cut = $true; break }
            $fn_row = [ordered]@{ opId = $fn_c.opId; outputIndex = 5000 + [int]$fn_s.index; kind = 'file'; path = [string]$fn_s.path; sizeBytes = [long]$fn_s.size; reason = 'A file of an export that was imported with a new ID. It carries the exported machine''s ID, and the imported machine does not use it.'; deletable = $true; refusal = $null }
            if (@($fn_Waiting) -contains '*' -or @($fn_Waiting) -contains $fn_c.opId) { $fn_row.deletable = $false; $fn_row.refusal = 'peer_inventory_stale' }
            $fn_items += $fn_row
        }
    }
    return [ordered]@{ leftovers = @($fn_items); truncated = $fn_cut }
}
# The empty folders under a folder, the deepest first (an export's staging folder nests them); never into a link, at most eight levels.
function Remove-EmptyFoldersUnder([string]$fn_Dir, [int]$fn_Depth) {
    if ($fn_Depth -gt 8 -or (Test-ReparseUnder $fn_Dir)) { return }
    foreach ($fn_d in [System.IO.Directory]::GetDirectories($fn_Dir)) {
        Remove-EmptyFoldersUnder $fn_d ($fn_Depth + 1)
        [void](Remove-FolderIfEmpty $fn_d)
    }
}
function Remove-FolderTree([string]$fn_Path, $fn_Ids) {
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_Path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_r = Remove-FileSafely $fn_f $fn_Ids
        if (-not $fn_r.ok) { return [string]$fn_r.reason }
    }
    Remove-EmptyFoldersUnder $fn_Path 0
    if (-not (Remove-FolderIfEmpty $fn_Path)) { return 'failed' }
    return ''
}
function Remove-Leftovers($fn_Items, $fn_Ids) {
    $fn_deleted = @()
    $fn_kept = @()
    # The machines whose files went, for the folders that are empty afterwards.
    $fn_machines = @{}
    foreach ($fn_it in @($fn_Items)) {
        $fn_opId = ([string]$fn_it.opId).ToLowerInvariant()
        $fn_idx = [int]$fn_it.outputIndex
        if ($fn_idx -ge 5000) {
            $fn_path = ''
            foreach ($fn_c in @(Get-ImportedCopies | Where-Object { $_.opId -eq $fn_opId })) {
                $fn_path = [string]@(@(Remove-ImportStrays $fn_c.copy ($fn_idx - 5000)) + '')[0]
                if ($fn_path -ne '') {
                    if (-not $fn_machines.ContainsKey($fn_c.copy.vmId)) { $fn_machines[$fn_c.copy.vmId] = @{ name = [string]$fn_c.copy.name; files = (New-Object System.Collections.ArrayList) } }
                    [void]$fn_machines[$fn_c.copy.vmId].files.Add($fn_path)
                }
            }
            if ($fn_path -ne '') { $fn_deleted += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = $fn_path } }
            else { $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = ''; reason = 'not_found' } }
            continue
        }
        $fn_mx = Lock-OpJournal
        try {
            $fn_e = Read-OpEntry $fn_opId
            $fn_o = $null
            if ($null -ne $fn_e -and $fn_idx -ge 0 -and $fn_idx -lt @($fn_e.outputs).Count) { $fn_o = @($fn_e.outputs)[$fn_idx] }
            if ($null -eq $fn_o -or $fn_o.leftoverCandidate -ne $true -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = ''; reason = 'not_found' }
                continue
            }
            $fn_k = [string]$fn_o.kind
            $fn_why = ''
            if ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
                if (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Leaf) { $fn_r = Remove-FileSafely ([string]$fn_o.value) $fn_Ids; if (-not $fn_r.ok) { $fn_why = [string]$fn_r.reason } }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container) {
                    $fn_fu = Get-VmFileUse @()
                    $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                    if ($fn_why -eq '') { $fn_why = Remove-FolderTree ([string]$fn_o.value) $fn_Ids }
                }
            } elseif ($fn_k -eq 'plannedVm') {
                $fn_svc = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemManagementService)[0]
                $fn_sys = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem | Where-Object { (ConvertTo-GuidText $_.Name) -eq ([string]$fn_o.value).ToLowerInvariant() })
                if ($fn_sys.Count -eq 1) { $fn_res = Invoke-CimMethod -InputObject $fn_svc -MethodName DestroySystem -Arguments @{ AffectedSystem = $fn_sys[0] } -ErrorAction Stop; if ([int]$fn_res.ReturnValue -ne 0 -and [int]$fn_res.ReturnValue -ne 4096) { $fn_why = 'failed' } }
            } elseif ($fn_k -eq 'bitsJob') {
                $fn_j = Get-BitsJobById ([string]$fn_o.value)
                if ($null -ne $fn_j) { Remove-BitsTransfer -BitsJob $fn_j -ErrorAction Stop }
            }
            if ($fn_why -eq '' -and ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') -and [string]$fn_e.vmId -ne '') {
                $fn_vmId = [string]$fn_e.vmId
                if (-not $fn_machines.ContainsKey($fn_vmId)) { $fn_machines[$fn_vmId] = @{ name = [string]$fn_e.vmName; files = (New-Object System.Collections.ArrayList) } }
                [void]$fn_machines[$fn_vmId].files.Add([string]$fn_o.value)
            }
            if ($fn_why -eq '') {
                Set-Prop $fn_o 'state' 'gone'
                # A folder that operation had made, and that this emptied, goes too.
                if (@('failed', 'canceled', 'rolled_back', 'abandoned') -contains [string]$fn_e.state) { try { Remove-MadeFolders $fn_e } catch { $null = $_ } }
                $null = Write-OpEntry $fn_e
                $fn_deleted += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_o.value }
            } else {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_o.value; reason = $fn_why }
            }
        } finally { Unlock-OpJournal $fn_mx }
    }
    # A folder that cannot be looked at stays: the files are deleted, and the answer says so.
    foreach ($fn_vmId in @($fn_machines.Keys)) {
        try {
            $fn_vmHost = Hyper-V\Get-VMHost
            Remove-VmEmptyFolders $fn_machines[$fn_vmId].name $fn_vmId $fn_machines[$fn_vmId].files @() @([string]$fn_vmHost.VirtualMachinePath, [string]$fn_vmHost.VirtualHardDiskPath)
        } catch { $null = $_ }
    }
    return [ordered]@{ deleted = @($fn_deleted); kept = @($fn_kept) }
}

function Expand-HvText([string]$fn_packed) {
    $fn_gz = New-Object System.IO.Compression.GZipStream((New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($fn_packed))), [System.IO.Compression.CompressionMode]::Decompress)
    $fn_out = New-Object System.IO.MemoryStream
    try { $fn_gz.CopyTo($fn_out) } finally { $fn_gz.Dispose() }
    return [System.Text.Encoding]::UTF8.GetString($fn_out.ToArray())
}
$HvRunText = Expand-HvText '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'
$HvRunSha = 'd7c291b124155248e0553017fa8785f36a812a0e26d58134d8683e7628dfe4b4'
$HvStepsPrefix = 'ops'
$HvStepsText = Expand-HvText 'H4sIAAAAAAAC/wMAAAAAAAAAAAA='
$HvStepsSha = ''

# @runner
try {
    Import-HyperV
    if (-not (Test-Param 'opId') -or -not (Test-Param 'epoch')) { Stop-With 'invalid_params' 'The request does not name the operation and its epoch.' }
    # An entry that has ended (a failed import, for one) has nothing to undo: say so, whatever list came.
    $cur = Read-OpEntry (Get-Text $p 'opId')
    if ($null -ne $cur -and @('succeeded', 'failed', 'canceled', 'rolled_back', 'abandoned') -contains [string]$cur.state) { Stop-With 'not_interrupted' 'This operation has ended, so there is nothing to undo.' }
    # The server sends the IDs of every VM it knows. Without them nothing is undone: not deleting is always safe.
    if (-not (Test-Param '_registeredVmIds')) { Stop-With 'command_failed' 'The server did not send the list of virtual machines, so nothing was undone.' }
    $r = Resume-OpEntry (Get-Text $p 'opId') ([int]$p.epoch) 'rollback' (ConvertTo-RegisteredSet $p._registeredVmIds) $HvRunText $HvRunSha
    Write-Result $true ([ordered]@{ opId = $r.opId; epoch = $r.epoch; state = 'running'; direction = 'rollback' }) $null $null
} catch {
    Stop-ForHyperVError $_
}
