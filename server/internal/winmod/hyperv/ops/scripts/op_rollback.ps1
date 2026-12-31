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
# Why the folder of a finished export may not be deleted ('' when it may). Only what the export wrote goes: every file in the folder must be
# one it wrote, unchanged. A share is never deleted from: who else uses a file on it cannot be told.
function Get-ExportRefusal($fn_Export, $fn_Fu, [string[]]$fn_ClusterRoots, $fn_Ids) {
    $fn_path = [string]$fn_Export.path
    if ($fn_path.StartsWith('\\')) { return 'export_on_share' }
    $fn_why = Get-FolderRefusal $fn_path $fn_Fu $fn_Ids
    if ($fn_why -eq '' -and (Test-LeftoverUsed $fn_Fu $fn_ClusterRoots $fn_path)) { $fn_why = 'in_use' }
    if ($fn_why -ne '') { return $fn_why }
    $fn_wrote = @{}
    foreach ($fn_f in @($fn_Export.files | Where-Object { $null -ne $_ })) { $fn_wrote[([string]$fn_f.path).ToLowerInvariant()] = $fn_f }
    if ($fn_wrote.Count -eq 0) { return 'export_unrecorded' }
    $fn_files = New-Object System.Collections.ArrayList
    Get-TreeFiles $fn_path $fn_files 0
    foreach ($fn_f in $fn_files) {
        $fn_was = $fn_wrote[([string]$fn_f).Substring($fn_path.TrimEnd('\').Length + 1).ToLowerInvariant()]
        $fn_i = [System.IO.FileInfo]$fn_f
        if ($null -eq $fn_was -or [long]$fn_was.size -ne $fn_i.Length -or [long]$fn_was.written -ne $fn_i.LastWriteTimeUtc.Ticks) { return 'export_changed' }
    }
    return ''
}
# The finished exports this host remembers, from its records and from the tombstones of old ones: {opId, export}.
function Get-Exports {
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e) { continue }
        $fn_x = Get-ExportOf $fn_e
        if ($null -ne $fn_x) { [pscustomobject]@{ opId = $fn_id; export = $fn_x } }
    }
    foreach ($fn_id in @(Get-OpSubKeyNames 'Tombstones')) {
        $fn_t = $null
        try { $fn_t = Read-OpJson ('Tombstones\' + $fn_id) 'tombstone' } catch { $fn_t = $null }
        if ($null -ne $fn_t -and $null -ne (Get-Prop $fn_t 'export')) { [pscustomobject]@{ opId = $fn_id; export = $fn_t.export } }
    }
}
# Deletes a finished export: the files it wrote, one by one, and the folders that are then empty. '' when it went, else why it stays.
function Remove-Export($fn_Export, $fn_Ids) {
    $fn_path = [string]$fn_Export.path
    if (-not $fn_path.StartsWith('\\') -and -not (Test-Path -LiteralPath $fn_path -PathType Container)) { return '' }
    $fn_why = Get-ExportRefusal $fn_Export (Get-VmFileUse @()) @(Get-ClusterVmRoots) $fn_Ids
    if ($fn_why -ne '') { return $fn_why }
    foreach ($fn_f in @($fn_Export.files)) {
        $fn_file = Join-Path $fn_path ([string]$fn_f.path)
        if (-not (Test-Path -LiteralPath $fn_file -PathType Leaf)) { continue }
        $fn_r = Remove-FileSafely $fn_file $fn_Ids
        if (-not $fn_r.ok) { return [string]$fn_r.reason }
    }
    Remove-EmptyFoldersUnder $fn_path 0
    if (-not (Remove-FolderIfEmpty $fn_path)) { return 'failed' }
    return ''
}
# Each path is listed once: what several operations left is one row that names them all (also), and deleting it settles them all.
function Add-LeftoverRow($fn_Rows, $fn_ByPath, $fn_Row) {
    $fn_key = ([string]$fn_Row.path).TrimEnd('\').ToLowerInvariant()
    if (-not $fn_ByPath.ContainsKey($fn_key)) {
        if ($fn_Rows.Count -ge 200) { return $false }
        $fn_ByPath[$fn_key] = $fn_Row
        [void]$fn_Rows.Add($fn_Row)
        return $true
    }
    $fn_first = $fn_ByPath[$fn_key]
    if (@($fn_first.also).Count -lt 49) { $fn_first.also = @(@($fn_first.also) + [ordered]@{ opId = $fn_Row.opId; outputIndex = $fn_Row.outputIndex }) }
    if (-not $fn_first.deletable -and $fn_Row.deletable) { foreach ($fn_n in @('kind', 'reason', 'deletable', 'refusal')) { $fn_first[$fn_n] = $fn_Row[$fn_n] } }
    return $true
}
# Whether a server name of a UNC path is this computer: its names, or one of its addresses.
function Test-ThisComputer([string]$fn_Server) {
    $fn_net = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
    if (@('localhost', [System.Environment]::MachineName, $fn_net.HostName, ($fn_net.HostName + '.' + $fn_net.DomainName)) -contains $fn_Server) { return $true }
    $fn_ip = $null
    if (-not [System.Net.IPAddress]::TryParse($fn_Server, [ref]$fn_ip)) { return $false }
    if ([System.Net.IPAddress]::IsLoopback($fn_ip)) { return $true }
    foreach ($fn_nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        foreach ($fn_a in $fn_nic.GetIPProperties().UnicastAddresses) { if ($fn_a.Address.Equals($fn_ip)) { return $true } }
    }
    return $false
}
# What can be told of the share a path is on without hanging on it: 'here' (a local path, or a share of this computer that exists: the
# path may be tested), 'remote' (another computer answers on the SMB port: nothing on it is touched) or 'gone' (this computer has no such
# share, or the other one does not answer). Test-Path on a share that was removed from a server that still answers waits a minute or more,
# so it is never how this is asked. Asked once per share ($fn_Shares keeps the answers).
function Get-ShareState([string]$fn_Path, $fn_Shares) {
    if (-not $fn_Path.StartsWith('\\')) { return 'here' }
    $fn_parts = @($fn_Path.Substring(2).Split('\'))
    $fn_server = [string]$fn_parts[0]
    $fn_share = ''
    if ($fn_parts.Count -gt 1) { $fn_share = [string]$fn_parts[1] }
    $fn_key = ($fn_server + '\' + $fn_share).ToLowerInvariant()
    if (-not $fn_Shares.ContainsKey($fn_key)) {
        $fn_Shares[$fn_key] = 'gone'
        if (Test-ThisComputer $fn_server) {
            if (@(Get-SmbShare -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -eq $fn_share }).Count -gt 0) { $fn_Shares[$fn_key] = 'here' }
        } else {
            $fn_tcp = New-Object System.Net.Sockets.TcpClient
            try {
                $fn_wait = $fn_tcp.BeginConnect($fn_server, 445, $null, $null)
                if ($fn_wait.AsyncWaitHandle.WaitOne(3000)) { $fn_tcp.EndConnect($fn_wait); $fn_Shares[$fn_key] = 'remote' }
            } catch { $fn_Shares[$fn_key] = 'gone' } finally { $fn_tcp.Close() }
        }
    }
    return $fn_Shares[$fn_key]
}
# $fn_Waiting names the operations whose leftovers the server would not delete yet ('*': all of them).
function Get-LeftoverList($fn_Ids, [string[]]$fn_Waiting) {
    $fn_fu = Get-VmFileUse @()
    $fn_clusterRoots = @(Get-ClusterVmRoots)
    $fn_planned = @{}
    foreach ($fn_s in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue)) { $fn_planned[(ConvertTo-GuidText $fn_s.Name)] = $true }
    $fn_items = New-Object System.Collections.ArrayList
    $fn_byPath = @{}
    $fn_cut = $false
    $fn_shares = @{}
    foreach ($fn_id in @(Get-OpSubKeyNames 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-OpEntry $fn_id } catch { $fn_e = $null }
        if ($null -eq $fn_e -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') { continue }
        # An operation that finished leaves only what it emptied (a move between hosts leaves the folders the VM was in, W3-3).
        $fn_what = 'an operation that did not finish'
        if ([string]$fn_e.state -eq 'succeeded') { $fn_what = 'an operation that finished and left it empty or behind' }
        foreach ($fn_o in @($fn_e.outputs)) {
            if ($fn_o.leftoverCandidate -ne $true -or [string]$fn_o.state -eq 'gone' -or [string]$fn_o.state -eq 'promoted') { continue }
            $fn_row = [ordered]@{ opId = $fn_id; outputIndex = [int]$fn_o.index; kind = [string]$fn_o.kind; path = [string]$fn_o.value; sizeBytes = [long]0; reason = ''; deletable = $true; refusal = $null; also = @() }
            $fn_k = [string]$fn_o.kind
            $fn_on = 'here'
            if (@('file', 'stagedFile', 'folder', 'stagingFolder') -contains $fn_k) { $fn_on = Get-ShareState ([string]$fn_o.value) $fn_shares }
            if ($fn_on -eq 'gone') { continue }
            if ($fn_on -eq 'remote') {
                $fn_row.deletable = $false
                $fn_row.refusal = 'path_refused'
                $fn_row.reason = 'Left by ' + $fn_what + '. It is on a share of another computer, which is not checked from here.'
            } elseif ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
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
            if (-not (Add-LeftoverRow $fn_items $fn_byPath $fn_row)) { $fn_cut = $true; break }
        }
    }
    # What an import with a new ID left under the exported machine's ID. These are no outputs of the record, so they are numbered from 5000.
    foreach ($fn_c in @(Get-ImportedCopies)) {
        foreach ($fn_s in @(Get-ImportStrays $fn_c.copy)) {
            $fn_row = [ordered]@{ opId = $fn_c.opId; outputIndex = 5000 + [int]$fn_s.index; kind = 'file'; path = [string]$fn_s.path; sizeBytes = [long]$fn_s.size; reason = 'A file of an export that was imported with a new ID. It carries the exported machine''s ID, and the imported machine does not use it.'; deletable = $true; refusal = $null; also = @() }
            if (-not (Add-LeftoverRow $fn_items $fn_byPath $fn_row)) { $fn_cut = $true; break }
        }
    }
    # The folders of finished exports, to delete when they are no longer needed. What is on a share that is gone is left out.
    foreach ($fn_x in @(Get-Exports)) {
        $fn_path = [string]$fn_x.export.path
        $fn_on = Get-ShareState $fn_path $fn_shares
        if ($fn_on -eq 'gone') { continue }
        if ($fn_on -eq 'here' -and -not (Test-Path -LiteralPath $fn_path -PathType Container -ErrorAction SilentlyContinue)) { continue }
        $fn_name = [string]$fn_x.export.vmName
        if ($fn_name -eq '') { $fn_name = 'a virtual machine' }
        $fn_made = ''
        $fn_at = ConvertTo-UtcTime $fn_x.export.at
        if ($null -ne $fn_at) { $fn_made = ' made on ' + $fn_at.ToString('yyyy-MM-dd') }
        $fn_why = Get-ExportRefusal $fn_x.export $fn_fu $fn_clusterRoots $fn_Ids
        $fn_size = [long]0
        if (-not $fn_path.StartsWith('\\') -and $fn_why -ne 'csv_delete_refused') { $fn_size = Get-FolderBytes $fn_path }
        $fn_row = [ordered]@{ opId = $fn_x.opId; outputIndex = [int]$fn_x.export.index; kind = 'export'; path = $fn_path; sizeBytes = $fn_size; reason = 'The export of ' + $fn_name + $fn_made + '. Delete it when you no longer need it.'; deletable = ($fn_why -eq ''); refusal = $(if ($fn_why -eq '') { $null } else { $fn_why }); also = @() }
        if (-not (Add-LeftoverRow $fn_items $fn_byPath $fn_row)) { $fn_cut = $true; break }
    }
    foreach ($fn_row in $fn_items) {
        if (-not $fn_row.deletable) { continue }
        foreach ($fn_ref in @(@($fn_row) + @($fn_row.also))) {
            if (@($fn_Waiting) -contains '*' -or @($fn_Waiting) -contains $fn_ref.opId) { $fn_row.deletable = $false; $fn_row.refusal = 'peer_inventory_stale' }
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
            $fn_export = $null
            if ($null -ne $fn_o) { $fn_x = Get-ExportOf $fn_e; if ($null -ne $fn_x -and $fn_x.index -eq $fn_idx) { $fn_export = $fn_x } }
            if ($null -eq $fn_e -and (Test-OpSubKey ('Tombstones\' + $fn_opId))) {
                # A finished export whose record went: its tombstone keeps it.
                $fn_t = Read-OpJson ('Tombstones\' + $fn_opId) 'tombstone'
                $fn_x = Get-Prop $fn_t 'export'
                if ($null -ne $fn_x -and [int]$fn_x.index -eq $fn_idx) {
                    $fn_why = Remove-Export $fn_x $fn_Ids
                    if ($fn_why -eq '') {
                        Set-Prop $fn_t 'export' $null
                        Set-OpValue ('Tombstones\' + $fn_opId) 'tombstone' (ConvertTo-Json -InputObject $fn_t -Compress -Depth 6)
                        $fn_deleted += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_x.path }
                    } else {
                        $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = [string]$fn_x.path; reason = $fn_why }
                    }
                    continue
                }
            }
            if ($null -eq $fn_o -or ($fn_o.leftoverCandidate -ne $true -and $null -eq $fn_export) -or [string]$fn_e.state -eq 'starting' -or [string]$fn_e.state -eq 'running') {
                $fn_kept += [ordered]@{ opId = $fn_opId; outputIndex = $fn_idx; path = ''; reason = 'not_found' }
                continue
            }
            $fn_k = [string]$fn_o.kind
            $fn_why = ''
            if ($null -ne $fn_export) {
                $fn_why = Remove-Export $fn_export $fn_Ids
            } elseif ($fn_k -eq 'file' -or $fn_k -eq 'stagedFile') {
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
$HvRunSha = '90d974648e268610b1bf738bfa31170ccf9c3f6bf00499d5afb125c82a477555'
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
