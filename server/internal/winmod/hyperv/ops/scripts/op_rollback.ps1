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
# Makes a requested folder level by level. Every level is written down (madeFolder) before it is made, so that a Roll back and a later
# clean-up can take it away again while it is empty. A share's folder is checked by its caller, which opened the share.
function New-RequestedFolder($fn_E, [string]$fn_Path, [int]$fn_Step) {
    $fn_local = -not $fn_Path.StartsWith('\\')
    if ($fn_local) { $fn_why = Get-NewFolderReason $fn_Path; if ($fn_why -ne '') { Stop-With 'path_refused' $fn_why } }
    $fn_levels = @(Get-MissingLevels $fn_Path)
    if ($fn_levels.Count -eq 0) { return }
    foreach ($fn_level in $fn_levels) {
        if (@($fn_E.outputs | Where-Object { [string]$_.kind -eq 'madeFolder' -and [string]$_.value -eq $fn_level -and [string]$_.state -ne 'gone' }).Count -eq 0) { $null = Add-OpOutput $fn_E 'madeFolder' $fn_level $fn_Step $false $null }
    }
    $null = Save-OpEntry $fn_E $false
    foreach ($fn_level in $fn_levels) {
        $null = [System.IO.Directory]::CreateDirectory($fn_level)
        if ($fn_local -and (Test-ReparseUnder $fn_level)) { Stop-With 'path_refused' 'The path goes through a link (a reparse point), which is not allowed.' }
    }
}
# The folders an operation made go when it did not succeed, each only while it holds nothing, deepest first.
function Remove-MadeFolders($fn_E) {
    $fn_made = @(@($fn_E.outputs) | Where-Object { $null -ne $_ -and [string]$_.kind -eq 'madeFolder' -and [string]$_.state -ne 'gone' })
    foreach ($fn_o in @($fn_made | Sort-Object -Property { ([string]$_.value).Length } -Descending)) {
        $fn_dir = [string]$fn_o.value
        if ($fn_dir.StartsWith('\\')) {
            # A share's folder: a link is left alone, and a delete that is not recursive takes only an empty folder.
            try { if (([int][System.IO.File]::GetAttributes($fn_dir) -band [int][System.IO.FileAttributes]::ReparsePoint) -eq 0) { [System.IO.Directory]::Delete($fn_dir, $false) } } catch { $null = $_ }
        } else {
            $null = Remove-FolderIfEmpty $fn_dir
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
# Remove-OpEntryKeys, and the folder a move's receive made while it is still empty). An entry that has ended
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
        # The folder a move's receive made goes while it is still empty; anything that arrived in it stays a leftover.
        if ([string]$fn_e.kind -eq 'migrate_receive') {
            foreach ($fn_o in @($fn_e.outputs)) {
                if ([string]$fn_o.kind -eq 'folder' -and [string]$fn_o.state -ne 'gone' -and (Remove-FolderIfEmpty ([string]$fn_o.value))) { Set-Prop $fn_o 'state' 'gone' }
            }
        }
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
                $fn_row.reason = Get-LeftoverReason 'file' $fn_what ([string]$fn_o.value) $fn_used $true
                if ($fn_used -and $fn_v.ok) { $fn_v = New-FileVerdict $false 'in_use' }
                if (-not $fn_v.ok) { $fn_row.deletable = $false; $fn_row.refusal = [string]$fn_v.reason }
            } elseif ($fn_k -eq 'folder' -or $fn_k -eq 'stagingFolder') {
                if (-not (Test-Path -LiteralPath ([string]$fn_o.value) -PathType Container)) { continue }
                $fn_used = Test-LeftoverUsed $fn_fu $fn_clusterRoots ([string]$fn_o.value)
                if ($fn_used -and [string]$fn_e.state -eq 'succeeded') { continue }
                $fn_why = Get-FolderRefusal ([string]$fn_o.value) $fn_fu $fn_Ids
                $fn_row.sizeBytes = Get-FolderBytes ([string]$fn_o.value)
                $fn_row.reason = Get-LeftoverReason 'folder' $fn_what ([string]$fn_o.value) $fn_used ($fn_row.sizeBytes -gt 0)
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
$HvRunSha = 'e553407c949411da2ec026e6e069dd4bff4e32aca788ae10286aebea514126c0'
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
