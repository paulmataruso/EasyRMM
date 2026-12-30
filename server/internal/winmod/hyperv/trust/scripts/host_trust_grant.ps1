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

$TaskRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKJHAgPSAkbnVsbAokdmVyc2lvbiA9IDEKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgaG9zdHJ1biAoQURSLTAxMDEsIGRvY3Mvbm90ZXMvZmVhdC1ob3N0cnVuLm1kKTogd2hhdCBhIG1vZHVsZSBuZWVkcyB0byBydW4gc29tZXRoaW5nIG9uIGEgY29tcHV0ZXIgdGhhdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZQojIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBBIGpvdXJuYWwgaW4gdGhlIHJlZ2lzdHJ5IChvbmUgSlNPTiB2YWx1ZSBwZXIgZW50cnksIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdW5kZXIgYSBtYWNoaW5lLXdpZGUgbXV0ZXgpLCBhCiMgcHJvdGVjdGVkIGZvbGRlciBmb3IgdGhlIGZpbGVzIGEgU1lTVEVNIHNjaGVkdWxlZCB0YXNrIHJ1bnMsIGFuZCB0aGF0IHRhc2suIEVhY2ggaGVscGVyIHRha2VzIGEgUk9PVCBuYW1lOiBIeXBlclYgKHRoZSBIeXBlci1WCiMgcnVubmVyKSwgQ2hhbmdlIChrZWVwLW9yLXJldmVydCBvZiBhIGNoYW5nZSwgY2hhbmdlLnR4dCkgb3IgQ0EgKGFuIEFEIENTIHJlc3RvcmUpLiBUaGUgcm9vdCBuYW1lcyB0aGUgcmVnaXN0cnkga2V5CiMgSEtMTTpcU09GVFdBUkVcRWFzeVJNTVw8Um9vdD4gYW5kIHRoZSBmb2xkZXIgJVByb2dyYW1GaWxlcyVcRWFzeVJNTVw8Um9vdD4uCiMKIyBUaGUgbW9kdWxlIHRoYXQgaW5jbHVkZXMgdGhpcyBmaWxlIHByb3ZpZGVzIFN0b3AtV2l0aCAoaXQgZW5kcyB0aGUgc2NyaXB0IHdpdGggYSByZWZ1c2FsKS4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CgpmdW5jdGlvbiBHZXQtUHJvcCgkZm5fbywgJGZuX25hbWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28gLWFuZCAkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pIHsgcmV0dXJuICRmbl9vLiRmbl9uYW1lIH0KICAgIHJldHVybiAkbnVsbAp9CgpmdW5jdGlvbiBHZXQtTm93VGV4dCB7CiAgICByZXR1cm4gW2RhdGV0aW1lXTo6VXRjTm93LlRvU3RyaW5nKCd5eXl5LU1NLWRkVEhIOm1tOnNzLmZmZlonLCBbU3lzdGVtLkdsb2JhbGl6YXRpb24uQ3VsdHVyZUluZm9dOjpJbnZhcmlhbnRDdWx0dXJlKQp9CiMgQSB0aW1lIGZyb20gdGhlIGpvdXJuYWwgKHRleHQsIG9yIGEgZGF0ZSB3aGVuIFBvd2VyU2hlbGwgNyBhbHJlYWR5IG1hZGUgb25lKSBhcyBVVEMsIG9yICRudWxsIGZvciBub3RoaW5nLgpmdW5jdGlvbiBDb252ZXJ0VG8tVXRjVGltZSgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdiAtb3IgW3N0cmluZ10kZm5fdiAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGlmICgkZm5fdiAtaXMgW2RhdGV0aW1lXSkgeyByZXR1cm4gJGZuX3YuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgJGZuX3N0eWxlcyA9IFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFkanVzdFRvVW5pdmVyc2FsIC1ib3IgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkRhdGVUaW1lU3R5bGVzXTo6QXNzdW1lVW5pdmVyc2FsCiAgICByZXR1cm4gW2RhdGV0aW1lXTo6UGFyc2UoW3N0cmluZ10kZm5fdiwgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSwgJGZuX3N0eWxlcykKfQpmdW5jdGlvbiBDb252ZXJ0VG8tVGltZVRleHQoJGZuX3YpIHsKICAgICRmbl90ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX3YKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5fdC5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQpmdW5jdGlvbiBHZXQtSG9zdEJvb3RUaW1lIHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIChbZGF0ZXRpbWVdJGZuX29zLkxhc3RCb290VXBUaW1lKS5Ub1VuaXZlcnNhbFRpbWUoKQp9CiMgU2V0cyBhIHByb3BlcnR5LCBhZGRpbmcgaXQgdG8gYW4gb2JqZWN0IHJlYWQgZnJvbSBKU09OIHRoYXQgZG9lcyBub3QgaGF2ZSBpdCB5ZXQgKHRoZSBzY2hlbWEgb25seSBldmVyIGdyb3dzKS4KZnVuY3Rpb24gU2V0LVByb3AoJGZuX28sIFtzdHJpbmddJGZuX05hbWUsICRmbl9WYWx1ZSkgewogICAgaWYgKCRudWxsIC1uZSAkZm5fby5QU09iamVjdC5Qcm9wZXJ0aWVzWyRmbl9OYW1lXSkgeyAkZm5fby4kZm5fTmFtZSA9ICRmbl9WYWx1ZSB9IGVsc2UgeyBBZGQtTWVtYmVyIC1JbnB1dE9iamVjdCAkZm5fbyAtTm90ZVByb3BlcnR5TmFtZSAkZm5fTmFtZSAtTm90ZVByb3BlcnR5VmFsdWUgJGZuX1ZhbHVlIC1Gb3JjZSB9Cn0KIyBBIGZpZWxkIG9mIGFuIG9iamVjdCBvciBvZiBhIGhhc2h0YWJsZSAoR2V0LVByb3AgcmVhZHMgYW4gb2JqZWN0J3MgcHJvcGVydGllcyBvbmx5KS4KZnVuY3Rpb24gR2V0LUZpZWxkKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICBpZiAoJGZuX28gLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9vLkNvbnRhaW5zKCRmbl9OYW1lKSkgeyByZXR1cm4gJGZuX29bJGZuX05hbWVdIH0KICAgICAgICByZXR1cm4gJG51bGwKICAgIH0KICAgIHJldHVybiAoR2V0LVByb3AgJGZuX28gJGZuX05hbWUpCn0KZnVuY3Rpb24gQ29udmVydFRvLVNlY29uZHNMaW1pdCgkZm5fdiwgW2ludF0kZm5fRGVmYXVsdCkgewogICAgJGZuX24gPSAwCiAgICBpZiAoJG51bGwgLW5lICRmbl92IC1hbmQgW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX3YsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWd0IDApIHsgcmV0dXJuICRmbl9uIH0KICAgIHJldHVybiAkZm5fRGVmYXVsdAp9CgojIC0tLS0gdGhlIHJlZ2lzdHJ5OiBvbmUga2V5IHBlciBvcGVyYXRpb24sIG9uZSBKU09OIHZhbHVlIGluIGl0IChhbGwgb3Igbm90aGluZykgLS0tLQojIFRoZSB3b3JkcyBhIHJlZnVzYWwgdXNlcyBmb3IgYSByb290LgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkxhYmVsKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgIGlmICgkZm5fUm9vdCAtZXEgJ0h5cGVyVicpIHsgcmV0dXJuICdIeXBlci1WJyB9CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdDaGFuZ2UnKSB7IHJldHVybiAnY2hhbmdlJyB9CiAgICByZXR1cm4gJGZuX1Jvb3QKfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkJhc2UgewogICAgcmV0dXJuIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlLZXldOjpPcGVuQmFzZUtleShbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5SGl2ZV06OkxvY2FsTWFjaGluZSwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZpZXddOjpSZWdpc3RyeTY0KQp9CiMgVGhlIHJvb3Qga2V5IGlzIG1hZGUgd2l0aCBhbiBhY2Nlc3MgbGlzdCBvZiBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHksIHNvIGEgdXNlciBjYW5ub3Qgd3JpdGUgYSBqb3VybmFsIGVudHJ5IG9yIGEgaG9sZC4KZnVuY3Rpb24gSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ1tdXSRmbl9TdWJzKSB7CiAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICR0cnVlKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgewogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGZuX3JzID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5SZWdpc3RyeVNlY3VyaXR5CiAgICAgICAgICAgICAgICAkZm5fcnMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UEFJKEE7Q0k7S0E7OztTWSkoQTtDSTtLQTs7O0JBKScpCiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoLCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5UGVybWlzc2lvbkNoZWNrXTo6UmVhZFdyaXRlU3ViVHJlZSwgJGZuX3JzKQogICAgICAgICAgICB9IGNhdGNoIHsKICAgICAgICAgICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5DcmVhdGVTdWJLZXkoJGZuX3BhdGgpCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fU3VicykpIHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fcyk7ICRmbl9rLkNsb3NlKCkgfQogICAgICAgICRmbl9rZXkuQ2xvc2UoKQogICAgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KZnVuY3Rpb24gT3Blbi1Ib3N0UnVuS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW2Jvb2xdJGZuX1dyaXRlKSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsKICAgICAgICAkZm5fcGF0aCA9ICdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdAogICAgICAgIGlmICgkZm5fU3ViIC1uZSAnJykgeyAkZm5fcGF0aCA9ICRmbl9wYXRoICsgJ1wnICsgJGZuX1N1YiB9CiAgICAgICAgcmV0dXJuICRmbl9iYXNlLk9wZW5TdWJLZXkoJGZuX3BhdGgsICRmbl9Xcml0ZSkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICRmbl9TdWIgJGZhbHNlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2suQ2xvc2UoKQogICAgcmV0dXJuICR0cnVlCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fa2V5ID0gT3Blbi1Ib3N0UnVuS2V5ICRmbl9Sb290ICcnICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBpcyBub3QgdGhlcmUuJykgfQogICAgdHJ5IHsgJGZuX2sgPSAkZm5fa2V5LkNyZWF0ZVN1YktleSgkZm5fU3ViKTsgJGZuX2suQ2xvc2UoKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IHJldHVybiB9CiAgICB0cnkgeyAkZm5fa2V5LkRlbGV0ZVN1YktleVRyZWUoJGZuX1N1YiwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fa2V5LkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gQCgpIH0KICAgIHRyeSB7IHJldHVybiBAKCRmbl9rLkdldFN1YktleU5hbWVzKCkpIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJG51bGwgfQogICAgdHJ5IHsgcmV0dXJuICRmbl9rLkdldFZhbHVlKCRmbl9OYW1lKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQojIEEgdmFsdWUgaXMgd3JpdHRlbiBhbmQgZmx1c2hlZCB0byBkaXNrIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCmZ1bmN0aW9uIFNldC1Ib3N0UnVuVmFsdWUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICR0cnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9rKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7CiAgICAgICAgJGZuX2suU2V0VmFsdWUoJGZuX05hbWUsICRmbl9UZXh0LCBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5VmFsdWVLaW5kXTo6U3RyaW5nKQogICAgICAgICRmbl9rLkZsdXNoKCkKICAgIH0gZmluYWxseSB7ICRmbl9rLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIFJlYWQtSG9zdFJ1bkpzb24oW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fdCA9IEdldC1Ib3N0UnVuVmFsdWUgJGZuX1Jvb3QgJGZuX1N1YiAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1lcSAkZm5fdCAtb3IgW3N0cmluZ10kZm5fdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtzdHJpbmddJGZuX3QpKQp9CiMgVGhlIHdob2xlIGtleSBvZiBhIHJvb3QsIHdoZW4gbm90aGluZyBpcyBsZWZ0IHRvIGtlZXAgKHRoZSB1bmluc3RhbGwgcnVsZSk6IG5ldmVyIHdoaWxlIGFueSBlbnRyeSBpcyBvcGVuLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgeyAkZm5fYmFzZS5EZWxldGVTdWJLZXlUcmVlKCdTT0ZUV0FSRVxFYXN5Uk1NXCcgKyAkZm5fUm9vdCwgJGZhbHNlKSB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQoKIyAtLS0tIHRoZSBtdXRleGVzIChTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIG9ubHkpIC0tLS0KZnVuY3Rpb24gTmV3LU5hbWVkTXV0ZXgoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2NyZWF0ZWQgPSAkZmFsc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhTZWN1cml0eQogICAgICAgIGZvcmVhY2ggKCRmbl9zaWQgaW4gQCgnUy0xLTUtMTgnLCAnUy0xLTUtMzItNTQ0JykpIHsKICAgICAgICAgICAgJGZuX3dobyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgJGZuX3NpZAogICAgICAgICAgICAkZm5fcnVsZSA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhBY2Nlc3NSdWxlICgkZm5fd2hvLCBbU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuTXV0ZXhSaWdodHNdOjpGdWxsQ29udHJvbCwgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkFjY2Vzc0NvbnRyb2xUeXBlXTo6QWxsb3cpCiAgICAgICAgICAgICRmbl9zZWMuQWRkQWNjZXNzUnVsZSgkZm5fcnVsZSkKICAgICAgICB9CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSwgW3JlZl0kZm5fY3JlYXRlZCwgJGZuX3NlYykpCiAgICB9IGNhdGNoIHsKICAgICAgICByZXR1cm4gKE5ldy1PYmplY3QgU3lzdGVtLlRocmVhZGluZy5NdXRleCgkZmFsc2UsICRmbl9OYW1lKSkKICAgIH0KfQojIFRoZSBqb3VybmFsJ3MgbXV0ZXg6IEdsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsLCBHbG9iYWxcRWFzeVJNTS1DaGFuZ2UsIEdsb2JhbFxFYXN5Uk1NLUNBLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bk11dGV4TmFtZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnR2xvYmFsXEVhc3lSTU0tSHlwZXJWLUpvdXJuYWwnIH0KICAgIHJldHVybiAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCkKfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLUhvc3RSdW4gbGV0cyBpdCBnby4KZnVuY3Rpb24gTG9jay1Ib3N0UnVuKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9teCA9IE5ldy1OYW1lZE11dGV4IChHZXQtSG9zdFJ1bk11dGV4TmFtZSAkZm5fUm9vdCkKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgzMDAwMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKC1ub3QgJGZuX2dvdCkgewogICAgICAgICRmbl9teC5EaXNwb3NlKCkKICAgICAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIG9uIHRoaXMgY29tcHV0ZXIgaXMgYnVzeS4gVHJ5IGFnYWluLicpCiAgICB9CiAgICByZXR1cm4gJGZuX214Cn0KZnVuY3Rpb24gVW5sb2NrLUhvc3RSdW4oJGZuX014KSB7CiAgICB0cnkgeyAkZm5fTXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgJGZuX014LkRpc3Bvc2UoKQp9CiMgVHJ1ZSB3aGVuIGEgcHJvY2VzcyBob2xkcyB0aGUgcm9vdCdzIHJ1bm5lciBtdXRleDogdGhlIG11dGV4IGlzIGFza2VkIGZvciwgYW5kIHRha2VuIG9ubHkgaWYgbm9ib2R5IGhhcyBpdC4KZnVuY3Rpb24gVGVzdC1Ib3N0UnVuUnVubmluZyhbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoJ0dsb2JhbFxFYXN5Uk1NLScgKyAkZm5fUm9vdCArICctUnVubmVyJykKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoJGZuX2dvdCkgeyB0cnkgeyAkZm5fbXguUmVsZWFzZU11dGV4KCkgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICAkZm5fbXguRGlzcG9zZSgpCiAgICByZXR1cm4gKC1ub3QgJGZuX2dvdCkKfQoKIyAtLS0tIHRoZSBmb2xkZXIgYW5kIGZpbGVzIG9mIGEgcm9vdCwgYW5kIHRoZSBzY2hlZHVsZWQgdGFzayB0aGF0IHJ1bnMgdGhlbSAoQURSLTAwOTkgc2VjdGlvbiAxYi41KSAtLS0tCmZ1bmN0aW9uIEdldC1TaGEyNTZUZXh0KFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9zaGEgPSBbU3lzdGVtLlNlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKQogICAgdHJ5IHsgcmV0dXJuIChbQml0Q29udmVydGVyXTo6VG9TdHJpbmcoJGZuX3NoYS5Db21wdXRlSGFzaChbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVVEY4LkdldEJ5dGVzKCRmbl9UZXh0KSkpLlJlcGxhY2UoJy0nLCAnJykuVG9Mb3dlckludmFyaWFudCgpKSB9IGZpbmFsbHkgeyAkZm5fc2hhLkRpc3Bvc2UoKSB9Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJykpICgnRWFzeVJNTVwnICsgJGZuX1Jvb3QpKSB9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuQWNsVGV4dCB7IHJldHVybiAnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknIH0KIyAnb2snLCAnbWlzc2luZycsIG9yICdhY2wnIChhbiBvd25lciBvdGhlciB0aGFuIFNZU1RFTSBvciBBZG1pbmlzdHJhdG9ycywgb3IgYW55IG90aGVyIGFjY2VzcyBsaXN0OiBuZXZlciByZXBhaXJlZCBieSBpdHNlbGYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlKFtzdHJpbmddJGZuX1Jvb3QpIHsKICAgICRmbl9mID0gR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9mIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgJGZuX2FjbCA9IEdldC1BY2wgLUxpdGVyYWxQYXRoICRmbl9mCiAgICAkZm5fb3duZXIgPSAkZm5fYWNsLkdldE93bmVyKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlCiAgICBpZiAoJGZuX293bmVyIC1uZSAnUy0xLTUtMTgnIC1hbmQgJGZuX293bmVyIC1uZSAnUy0xLTUtMzItNTQ0JykgeyByZXR1cm4gJ2FjbCcgfQogICAgIyBXaW5kb3dzIGFkZHMgdGhlIGF1dG8taW5oZXJpdGVkIGZsYWcgKEFJKSB3aGVuZXZlciBhbiBhZG1pbmlzdHJhdG9yIGVkaXRzIGEgcHJvdGVjdGVkIGxpc3Q7IHdobyBoYXMgYWNjZXNzIGRvZXMgbm90IGNoYW5nZQogICAgaWYgKCgkZm5fYWNsLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdBY2Nlc3MnKSAtcmVwbGFjZSAnXkQ6UEFJJywgJ0Q6UCcpIC1uZSAoR2V0LUhvc3RSdW5BY2xUZXh0KSkgeyByZXR1cm4gJ2FjbCcgfQogICAgcmV0dXJuICdvaycKfQpmdW5jdGlvbiBOZXctSG9zdFJ1bkZvbGRlcihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICAkZm5fcGFyZW50ID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl9mCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGFyZW50IC1QYXRoVHlwZSBDb250YWluZXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fcGFyZW50IH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKChHZXQtSG9zdFJ1bkFjbFRleHQpKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fZiwgJGZuX3NlYykKfQpmdW5jdGlvbiBXcml0ZS1Ib3N0UnVuRmlsZShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkgJGZuX05hbWUKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSB7CiAgICAgICAgJGZuX25vdyA9IEdldC1TaGEyNTZUZXh0IChbU3lzdGVtLklPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fcGF0aCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKSkKICAgICAgICBpZiAoJGZuX25vdyAtZXEgJGZuX1NoYSkgeyByZXR1cm4gfQogICAgfQogICAgW1N5c3RlbS5JTy5GaWxlXTo6V3JpdGVBbGxUZXh0KCRmbl9wYXRoLCAkZm5fVGV4dCwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQp9CiMgRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciB0aGUgcm9vdCdzIGZvbGRlciBhbmQgbm90aGluZyBlbHNlIChhIHJ1bm5lcidzIGZpbGVzLCBhbmQgdGhlIGZvbGRlciBpdHNlbGYgb25jZSBpdCBpcyBlbXB0eSwgYW5kCiMgJVByb2dyYW1GaWxlcyVcRWFzeVJNTSB3aGVuIHRoYXQgaXMgdGhlbiBlbXB0eSkuIEl0IG5ldmVyIGZvbGxvd3MgYSBsaW5rLgpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2RpciA9IChHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdCkuVHJpbUVuZCgnXCcpCiAgICAkZm5fZnVsbCA9ICcnCiAgICB0cnkgeyAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQogICAgJGZuX2l0ZW0gPSBHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtIC1vciAoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgIGlmICgkZm5fZnVsbC5FcXVhbHMoJGZuX2RpciwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICAgICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2Z1bGwgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZ3QgMCkgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX2Z1bGwsICRmYWxzZSkKICAgICAgICAgICAgIyB0aGUgZm9sZGVyIGFib3ZlIGl0LCBtYWRlIGZvciB0aGUgcnVubmVyLCBnb2VzIHRvbyB3aGVuIG5vdGhpbmcgZWxzZSAodGhlIGFnZW50J3MgZmlsZXMpIGlzIGluIGl0CiAgICAgICAgICAgICRmbl91cCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZnVsbAogICAgICAgICAgICB0cnkgeyBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fdXAgLUZvcmNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkRlbGV0ZSgkZm5fdXAsICRmYWxzZSkgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgICAgIHJldHVybiAkdHJ1ZQogICAgICAgIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZnVsbC5TdGFydHNXaXRoKCRmbl9kaXIgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpIC1vciAkZm5faXRlbS5QU0lzQ29udGFpbmVyKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fZnVsbCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgIHJldHVybiAkdHJ1ZQp9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb246IGEgZml4ZWQgdGV4dCwgd3JpdHRlbiBoZXJlIGFuZCBub3doZXJlIGVsc2UuIEJlZm9yZSBpdCBydW5zIHRoZSBmaWxlIGl0IGNoZWNrcyB0aGUgZm9sZGVyJ3Mgb3duZXIgYW5kCiMgYWNjZXNzIGxpc3QgYW5kIHRoZSBmaWxlJ3MgU0hBLTI1NiwgcmVhZGluZyB0aGUgYnl0ZXMgb25jZSBhbmQgcnVubmluZyB0aG9zZSBieXRlczsgaXQgZW5kcyB3aXRoIGV4aXQgY29kZSA5IG9uIGFueSBkaWZmZXJlbmNlLgojIFByZWZpeCBpcyBQb3dlclNoZWxsIHRleHQgdGhhdCBzZXRzIHZhcmlhYmxlcyBmb3IgdGhlIHJ1bm5lciBmaXJzdCAoYSB3b3JrIHRhc2sgbmFtZXMgaXRzIG9wZXJhdGlvbiBhbmQgc3RlcCk7IFNoYVZhciBpcyB0aGUgbmFtZQojIG9mIHRoZSB2YXJpYWJsZSB0aGUgY29tbWFuZCBzZXRzIHRvIHRoZSBydW5uZXIncyBTSEEtMjU2IChIdlJ1blNoYSBmb3IgSHlwZXItVikuCmZ1bmN0aW9uIEdldC1Ib3N0UnVuQ29tbWFuZChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX0ZpbGVOYW1lLCBbc3RyaW5nXSRmbl9TaGEsIFtzdHJpbmddJGZuX1ByZWZpeCwgW3N0cmluZ10kZm5fU2hhVmFyKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAkZm5fRm9sZGVyICRmbl9GaWxlTmFtZQogICAgIyBXcml0dGVuIHdpdGggfiBmb3IgdGhlIGRvbGxhciBzaWduOiBnZW4uc2ggcmVuYW1lcyBldmVyeSBkb2xsYXItbmFtZSBvZiB0aGlzIGZpbGUsIHN0cmluZ3MgaW5jbHVkZWQuCiAgICAkZm5fdCA9ICd7UFJFRklYfX57VkFSfT0nJ3tTSEF9Jyc7fmY9Jyd7RklMRX0nJzt+YT1HZXQtQWNsIC1MaXRlcmFsUGF0aCAoU3BsaXQtUGF0aCAtTGl0ZXJhbFBhdGggfmYpOycKICAgICRmbl90ICs9ICd+bz1+YS5HZXRPd25lcihbU2VjdXJpdHkuUHJpbmNpcGFsLlNlY3VyaXR5SWRlbnRpZmllcl0pLlZhbHVlO2lmKH5vIC1uZSAnJ1MtMS01LTE4JycgLWFuZCB+byAtbmUgJydTLTEtNS0zMi01NDQnJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnaWYoKH5hLkdldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCcnQWNjZXNzJycpIC1yZXBsYWNlICcnXkQ6UEFJJycsJydEOlAnJykgLW5lICcne0FDTH0nJyl7ZXhpdCA5fTsnCiAgICAkZm5fdCArPSAnfmI9W0lPLkZpbGVdOjpSZWFkQWxsQnl0ZXMofmYpO35oPVtCaXRDb252ZXJ0ZXJdOjpUb1N0cmluZyhbU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpLkNvbXB1dGVIYXNoKH5iKSkuUmVwbGFjZSgnJy0nJywnJycnKS5Ub0xvd2VyKCk7JwogICAgJGZuX3QgKz0gJ2lmKH5oIC1uZSAnJ3tTSEF9Jycpe2V4aXQgOX07LiAoW3NjcmlwdGJsb2NrXTo6Q3JlYXRlKFtUZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRTdHJpbmcofmIpKSknCiAgICByZXR1cm4gJGZuX3QuUmVwbGFjZSgne1BSRUZJWH0nLCAkZm5fUHJlZml4KS5SZXBsYWNlKCd7VkFSfScsICRmbl9TaGFWYXIpLlJlcGxhY2UoJ3tTSEF9JywgJGZuX1NoYSkuUmVwbGFjZSgne0ZJTEV9JywgJGZuX2ZpbGUpLlJlcGxhY2UoJ3tBQ0x9JywgKEdldC1Ib3N0UnVuQWNsVGV4dCkpLlJlcGxhY2UoJ34nLCBbc3RyaW5nXVtjaGFyXTM2KQp9CmZ1bmN0aW9uIEdldC1UYXNrQXJndW1lbnRzKFtzdHJpbmddJGZuX0NvbW1hbmQpIHsKICAgIHJldHVybiAoJy1Ob1Byb2ZpbGUgLU5vbkludGVyYWN0aXZlIC1FeGVjdXRpb25Qb2xpY3kgQnlwYXNzIC1Db21tYW5kICInICsgJGZuX0NvbW1hbmQgKyAnIicpCn0KZnVuY3Rpb24gR2V0LU9wVGFzayhbc3RyaW5nXSRmbl9OYW1lKSB7IHJldHVybiAoR2V0LVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSB9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgojIFByaW9yaXR5IDQ6IFRhc2sgU2NoZWR1bGVyJ3MgZGVmYXVsdCwgNywgZ2l2ZXMgdGhlIHByb2Nlc3MgYmVsb3ctbm9ybWFsIENQVSwgbG93IGRpc2sgYW5kIGxvdyBtZW1vcnkgcHJpb3JpdHksIGFuZCBhIGxhcmdlIGZpbGUgdGhlbgojIHRha2VzIGFib3V0IHRocmVlIHRpbWVzIGFzIGxvbmcgdG8gcmVhZCBhbmQgY2hlY2suCiMgJGZuX1RyaWdnZXJzIGlzIGEgbGlzdCBvZiB0cmlnZ2VycyAobm9uZTogdGhlIHRhc2sgcnVucyBvbmx5IHdoZW4gc3RhcnRlZCk7ICRmbl9XaGVuQXZhaWxhYmxlIHJ1bnMgYSBtaXNzZWQgc3RhcnQgYXMgc29vbiBhcyBpdCBjYW4uCmZ1bmN0aW9uIFJlZ2lzdGVyLUhvc3RSdW5UYXNrKFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX0NvbW1hbmQsICRmbl9UcmlnZ2VycywgW2Jvb2xdJGZuX1doZW5BdmFpbGFibGUpIHsKICAgICRmbl90YXNrQXJncyA9IEdldC1UYXNrQXJndW1lbnRzICRmbl9Db21tYW5kCiAgICAkZm5fdGFzayA9IEdldC1PcFRhc2sgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtbmUgJGZuX3Rhc2sgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEgLWFuZCBbc3RyaW5nXSRmbl90YXNrLkFjdGlvbnNbMF0uQXJndW1lbnRzIC1jZXEgJGZuX3Rhc2tBcmdzKSB7IHJldHVybiB9CiAgICAkZm5fZXhlID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdXaW5kb3dzUG93ZXJTaGVsbFx2MS4wXHBvd2Vyc2hlbGwuZXhlJwogICAgJGZuX2FjdGlvbiA9IE5ldy1TY2hlZHVsZWRUYXNrQWN0aW9uIC1FeGVjdXRlICRmbl9leGUgLUFyZ3VtZW50ICRmbl90YXNrQXJncwogICAgJGZuX3ByaW5jaXBhbCA9IE5ldy1TY2hlZHVsZWRUYXNrUHJpbmNpcGFsIC1Vc2VySWQgJ1MtMS01LTE4JyAtTG9nb25UeXBlIFNlcnZpY2VBY2NvdW50IC1SdW5MZXZlbCBIaWdoZXN0CiAgICAkZm5fc2V0dGluZ3MgPSBOZXctU2NoZWR1bGVkVGFza1NldHRpbmdzU2V0IC1NdWx0aXBsZUluc3RhbmNlcyBJZ25vcmVOZXcgLUV4ZWN1dGlvblRpbWVMaW1pdCAoW1RpbWVTcGFuXTo6WmVybykgLUFsbG93U3RhcnRJZk9uQmF0dGVyaWVzIC1Eb250U3RvcElmR29pbmdPbkJhdHRlcmllcyAtUHJpb3JpdHkgNAogICAgaWYgKCRmbl9XaGVuQXZhaWxhYmxlKSB7ICRmbl9zZXR0aW5ncy5TdGFydFdoZW5BdmFpbGFibGUgPSAkdHJ1ZSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9UcmlnZ2VycyAtYW5kIEAoJGZuX1RyaWdnZXJzKS5Db3VudCAtZ3QgMCkgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX1RyaWdnZXJzKSAtRm9yY2UKICAgIH0gZWxzZSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLUZvcmNlCiAgICB9Cn0KCiMgQSBCSVRTIGpvYiBieSBpdHMgSUQsIGFjcm9zcyBldmVyeSB1c2VyIGFuZCBzZXNzaW9uICh0aGUgcnVubmVyIGlzIFNZU1RFTSwgYW5kIGEgcmVzdW1lIG1heSBjb21lIGZyb20gYW5vdGhlciBzZXNzaW9uKS4gR2V0LUJpdHNUcmFuc2ZlciBjYW5ub3QgdGFrZSAtSm9iSWQKIyB3aXRoIC1BbGxVc2VycyBvbiBXaW5kb3dzIFBvd2VyU2hlbGwgNS4xICh0aGUgcGFyYW1ldGVyIHNldCBjYW5ub3QgYmUgcmVzb2x2ZWQpLCBzbyB0aGUgbGlzdCBpcyBmaWx0ZXJlZDsgbm90IGZvdW5kIGlzICRudWxsLCBuZXZlciBhbiBlcnJvci4KZnVuY3Rpb24gR2V0LUJpdHNKb2JCeUlkKCRmbl9JZCkgewogICAgJGZuX3dhbnQgPSAoW3N0cmluZ10kZm5fSWQpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgJGZuX2hpdCA9IEAoR2V0LUJpdHNUcmFuc2ZlciAtQWxsVXNlcnMgLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5Kb2JJZCkuVG9Mb3dlckludmFyaWFudCgpIC1lcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9oaXQuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAkZm5faGl0WzBdCn0KZnVuY3Rpb24gV3JpdGUtUmVzdWx0KCRmbl9vaywgJGZuX2RhdGEsICRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgJGZuX3IgPSBbb3JkZXJlZF1AeyBvayA9ICRmbl9vazsgdmVyc2lvbiA9ICR2ZXJzaW9uOyBkYXRhID0gJGZuX2RhdGE7IGVycm9yID0gJG51bGwgfQogICAgaWYgKC1ub3QgJGZuX29rKSB7CiAgICAgICAgJGZuX3IuZXJyb3IgPSBbb3JkZXJlZF1AeyBjb2RlID0gJGZuX2NvZGU7IG1lc3NhZ2UgPSAkZm5fbWVzc2FnZSB9CiAgICAgICAgIyBOb3RoaW5nIGhhcyBiZWVuIHN0YXJ0ZWQ6IG5vIGpvdXJuYWwgZW50cnkgd2FzIGFib3V0IHRvIGJlIHdyaXR0ZW4sIHNvIHRoZSBzZXJ2ZXIgbmVlZCBub3Qgd2FpdCBmb3Igb25lLgogICAgICAgIGlmIChbU3lzdGVtLkFwcERvbWFpbl06OkN1cnJlbnREb21haW4uR2V0RGF0YSgnRWFzeVJNTS5IdlN0YXJ0ZWQnKSAtbmUgJHRydWUpIHsgJGZuX3IuZXJyb3Iubm90U3RhcnRlZCA9ICR0cnVlIH0KICAgIH0KICAgIFtDb25zb2xlXTo6T3V0LldyaXRlTGluZSgnRUFTWVJNTS1XSU5NT0QtUkVTVUxULVYxICcgKyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9yIC1Db21wcmVzcyAtRGVwdGggOCkpCn0KZnVuY3Rpb24gU3RvcC1XaXRoKCRmbl9jb2RlLCAkZm5fbWVzc2FnZSkgewogICAgV3JpdGUtUmVzdWx0ICRmYWxzZSAkbnVsbCAkZm5fY29kZSAkZm5fbWVzc2FnZQogICAgZXhpdCAwCn0KZnVuY3Rpb24gVGVzdC1QYXJhbSgkZm5fbmFtZSkgewogICAgcmV0dXJuICgkbnVsbCAtbmUgJHAuUFNPYmplY3QuUHJvcGVydGllc1skZm5fbmFtZV0pCn0KZnVuY3Rpb24gR2V0LVRleHQoJGZuX28sICRmbl9uYW1lKSB7CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9vICRmbl9uYW1lCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gW3N0cmluZ10kZm5fdgp9CmZ1bmN0aW9uIEdldC1VdGNUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFtkYXRldGltZV0kZm5fdikuVG9Vbml2ZXJzYWxUaW1lKCkuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3NaJykKfQojIEFuIGVudW0ncyBuYW1lIGFzIHNuYWtlX2Nhc2UgdGV4dCAoIlJ1bm5pbmdDcml0aWNhbCIgaXMgInJ1bm5pbmdfY3JpdGljYWwiKS4gU3RhdGVzLCBoZWFsdGggYW5kIHN0YXR1c2VzIGFyZSByZWFkIGFzIGVudW1zIGFuZAojIG5ldmVyIGFzIHRoZSB3b3JkcyBhIGNtZGxldCBwcmludHMsIHdoaWNoIGEgbGFuZ3VhZ2UgcGFjayB0cmFuc2xhdGVzIChBRFItMDA5OSBzZWN0aW9uIDUuMSkuCmZ1bmN0aW9uIENvbnZlcnRUby1FbnVtVGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIChbcmVnZXhdOjpSZXBsYWNlKCRmbl92LlRvU3RyaW5nKCksICcoPzw9W2EtejAtOV0pKD89W0EtWl0pJywgJ18nKSkuVG9Mb3dlckludmFyaWFudCgpCn0KZnVuY3Rpb24gQ29udmVydFRvLUd1aWRUZXh0KCRmbl92KSB7CiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX3YpLlRvTG93ZXJJbnZhcmlhbnQoKQp9CiMgQSBNQUMgYXMgYWE6YmI6Y2M6ZGQ6ZWU6ZmYsIG9yICcnIGZvciBhbiB1bmFzc2lnbmVkIG9uZS4KZnVuY3Rpb24gQ29udmVydFRvLU1hY1RleHQoJGZuX3YpIHsKICAgICRmbl9zID0gKFtzdHJpbmddJGZuX3YpLlJlcGxhY2UoJy0nLCAnJykuUmVwbGFjZSgnOicsICcnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgkZm5fcy5MZW5ndGggLW5lIDEyIC1vciAkZm5fcyAtZXEgJzAwMDAwMDAwMDAwMCcpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiAoJGZuX3MgLXJlcGxhY2UgJyguLikoPyEkKScsICckMTonKQp9CiMgQ29tcGFjdCBKU09OIG9mIGEgdmFsdWUgYXMgdGV4dCwgYXQgbW9zdCAzLDkwMCBjaGFyYWN0ZXJzLCBmb3IgYSByZXN1bHQncyBvbGQgYW5kIG5ldyB2YWx1ZXMgKHRoZSBhdWRpdCBjb3BpZXMgb25seSB0ZXh0KS4KZnVuY3Rpb24gQ29udmVydFRvLUF1ZGl0VGV4dCgkZm5fdikgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3QgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX3YgLUNvbXByZXNzIC1EZXB0aCA2CiAgICBpZiAoJGZuX3QuTGVuZ3RoIC1ndCAzOTAwKSB7ICRmbl90ID0gJGZuX3QuU3Vic3RyaW5nKDAsIDM4OTcpICsgJy4uLicgfQogICAgcmV0dXJuICRmbl90Cn0KCiMgQSBDSU0gbWV0aG9kJ3MgcmV0dXJuIGNvZGU6IDAgaXMgZG9uZSwgNDA5NiBzdGFydGVkIGEgam9iLiBUaGUgb3RoZXJzIGFyZSBIeXBlci1WJ3Mgb3duLCBtYXBwZWQgYnkgbnVtYmVyLCBuZXZlciBieSB0ZXh0LgpmdW5jdGlvbiBTdG9wLUZvckNpbUNvZGUoW2ludF0kZm5fQ29kZSkgewogICAgc3dpdGNoICgkZm5fQ29kZSkgewogICAgICAgIDMyNzY4IHsgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgJ0h5cGVyLVYgcmVwb3J0ZWQgdGhhdCB0aGUgb3BlcmF0aW9uIGZhaWxlZC4nIH0KICAgICAgICAzMjc2OSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICAgICAgMzI3NzAgeyBTdG9wLVdpdGggJ25vdF9zdXBwb3J0ZWQnICdUaGlzIEh5cGVyLVYgdmVyc2lvbiBkb2VzIG5vdCBzdXBwb3J0IHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzMgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnSHlwZXItViByZWZ1c2VkIGEgcGFyYW1ldGVyIG9mIHRoZSBvcGVyYXRpb24uJyB9CiAgICAgICAgMzI3NzQgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdUaGUgb2JqZWN0IGlzIGluIHVzZSBieSBhbm90aGVyIEh5cGVyLVYgb3BlcmF0aW9uLicgfQogICAgICAgIDMyNzc1IHsgU3RvcC1XaXRoICd2bV9zdGF0ZScgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaXMgbm90IGluIGEgc3RhdGUgdGhhdCBhbGxvd3MgdGhpcy4nIH0KICAgICAgICAzMjc3OCB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X21lbW9yeScgJ1RoZSBob3N0IGRvZXMgbm90IGhhdmUgZW5vdWdoIG1lbW9yeSBmb3IgdGhpcy4nIH0KICAgICAgICAzMjc3OSB7IFN0b3AtV2l0aCAnbm90X2ZvdW5kJyAnSHlwZXItViBjb3VsZCBub3QgZmluZCB0aGUgZmlsZS4nIH0KICAgIH0KICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnSHlwZXItViByZXR1cm5lZCBjb2RlICcgKyBbc3RyaW5nXSRmbl9Db2RlICsgJy4nKQp9CiMgQSBjYXVnaHQgZXJyb3IsIG1hcHBlZCBieSB0aGUgZXhjZXB0aW9uJ3MgdHlwZSwgaXRzIGVycm9yIGNhdGVnb3J5IChhbiBlbnVtKSBhbmQsIHdoZXJlIGl0IGNhcnJpZXMgb25lLCBIeXBlci1WJ3MgbnVtZXJpYwojIGNvZGUuIFRoZSBtZXNzYWdlIGlzIGNvcGllZCBhcyBkaXNwbGF5IHRleHQgb25seSBhbmQgaXMgbmV2ZXIgcmVhZCB0byBkZWNpZGUgYW55dGhpbmcuCmZ1bmN0aW9uIFN0b3AtRm9ySHlwZXJWRXJyb3IoJGZuX2VycikgewogICAgJGZuX2V4ID0gJGZuX2Vyci5FeGNlcHRpb24KICAgICRmbl90ID0gJGZuX2V4LkdldFR5cGUoKS5OYW1lCiAgICAkZm5fY2F0ID0gJycKICAgIGlmICgkbnVsbCAtbmUgJGZuX2Vyci5DYXRlZ29yeUluZm8pIHsgJGZuX2NhdCA9ICRmbl9lcnIuQ2F0ZWdvcnlJbmZvLkNhdGVnb3J5LlRvU3RyaW5nKCkgfQogICAgaWYgKCRmbl90IC1lcSAnVW5hdXRob3JpemVkQWNjZXNzRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ1Blcm1pc3Npb25EZW5pZWQnKSB7IFN0b3AtV2l0aCAnYWNjZXNzX2RlbmllZCcgJ0h5cGVyLVYgcmVmdXNlZCB0aGUgb3BlcmF0aW9uOiB0aGlzIGNvbXB1dGVyIGlzIG5vdCBhbGxvd2VkIHRvIG1ha2UgaXQuJyB9CiAgICBpZiAoJGZuX3QgLWVxICdGaWxlTm90Rm91bmRFeGNlcHRpb24nIC1vciAkZm5fdCAtZXEgJ0RpcmVjdG9yeU5vdEZvdW5kRXhjZXB0aW9uJyAtb3IgJGZuX2NhdCAtZXEgJ09iamVjdE5vdEZvdW5kJykgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIGlmICgkZm5fY2F0IC1lcSAnUmVzb3VyY2VFeGlzdHMnKSB7IFN0b3AtV2l0aCAnZXhpc3RzJyAnQW4gb2JqZWN0IHdpdGggdGhhdCBuYW1lIGFscmVhZHkgZXhpc3RzLicgfQogICAgJGZuX2NvZGUgPSBHZXQtUHJvcCAkZm5fZXggJ0Vycm9yQ29kZScKICAgIGlmICgkbnVsbCAtbmUgJGZuX2NvZGUpIHsKICAgICAgICAkZm5fbiA9IDAKICAgICAgICBpZiAoW2ludF06OlRyeVBhcnNlKFtzdHJpbmddJGZuX2NvZGUsIFtyZWZdJGZuX24pIC1hbmQgJGZuX24gLWdlIDMyNzY4IC1hbmQgJGZuX24gLWxlIDMyNzc5KSB7IFN0b3AtRm9yQ2ltQ29kZSAkZm5fbiB9CiAgICB9CiAgICBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSBhY3Rpb24gZmFpbGVkOiAnICsgJGZuX3QgKyAnOiAnICsgJGZuX2V4Lk1lc3NhZ2UpCn0KCiMgVGhlIGZpcnN0IGxpbmUgb2YgZXZlcnkgSHlwZXItViBzY3JpcHQgZXhjZXB0IHN0YXR1cyBhbmQgdG9vbHNfaW5zdGFsbDogcmVmdXNlcywgaW4gdGhpcyBvcmRlciwgYW4gT1Mgb2xkZXIgdGhhbiBTZXJ2ZXIgMjAxNiwKIyBtaXNzaW5nIFBvd2VyU2hlbGwgdG9vbHMgYW5kIGEgVmlydHVhbCBNYWNoaW5lIE1hbmFnZW1lbnQgc2VydmljZSB0aGF0IGRvZXMgbm90IHJ1bi4KZnVuY3Rpb24gSW1wb3J0LUh5cGVyViB7CiAgICAkZm5fYnVpbGQgPSBbaW50XShHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0pLkJ1aWxkTnVtYmVyCiAgICBpZiAoJGZuX2J1aWxkIC1sdCAxNDM5MykgeyBTdG9wLVdpdGggJ29zX3Vuc3VwcG9ydGVkJyAnSHlwZXItViBtYW5hZ2VtZW50IG5lZWRzIFdpbmRvd3MgU2VydmVyIDIwMTYgb3IgbGF0ZXIuJyB9CiAgICBpZiAoLW5vdCAoR2V0LU1vZHVsZSAtTGlzdEF2YWlsYWJsZSAtTmFtZSBIeXBlci1WKSkgewogICAgICAgIFN0b3AtV2l0aCAnbW9kdWxlX21pc3NpbmcnICdUaGUgSHlwZXItViBQb3dlclNoZWxsIHRvb2xzIGFyZSBub3QgaW5zdGFsbGVkIG9uIHRoaXMgY29tcHV0ZXIuJwogICAgfQogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIHZtbXMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3N2YyAtb3IgW2ludF0kZm5fc3ZjLlN0YXR1cyAtbmUgNCkgeyBTdG9wLVdpdGggJ2h5cGVydl9ub3RfcnVubmluZycgJ1RoZSBIeXBlci1WIFZpcnR1YWwgTWFjaGluZSBNYW5hZ2VtZW50IHNlcnZpY2UgaXMgbm90IHJ1bm5pbmcuJyB9CiAgICBJbXBvcnQtTW9kdWxlIC1OYW1lIEh5cGVyLVYgLUVycm9yQWN0aW9uIFN0b3AKfQoKIyBPYmplY3RzIGFyZSBmb3VuZCBieSB0aGVpciBJRCwgbmV2ZXIgYnkgYSBuYW1lIGEgY21kbGV0IGNvdWxkIHJlYWQgYXMgYSB3aWxkY2FyZDogdGhlIElEIGlzIHBhcnNlZCBhcyBhIEdVSUQsIHRoZSBjbWRsZXQgZ2V0cwojIC1JZCwgYW5kIGV4YWN0bHkgb25lIG9iamVjdCBtdXN0IGNvbWUgYmFjay4gQSBuYW1lIGlzIG9ubHkgZXZlciBjb21wYXJlZCB3aXRoIC1jZXEuCmZ1bmN0aW9uIENvbnZlcnRUby1UYXJnZXRHdWlkKFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IFtndWlkXTo6RW1wdHkKICAgIGlmICgtbm90IFtndWlkXTo6VHJ5UGFyc2UoJGZuX0lkLCBbcmVmXSRmbl9nKSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSBvYmplY3Qgd2FzIG5vdCBmb3VuZC4nIH0KICAgIHJldHVybiAkZm5fZwp9CmZ1bmN0aW9uIEdldC1UYXJnZXRWbShbc3RyaW5nXSRmbl9JZCwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk0gLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgd2FzIG5vdCBmb3VuZC4nIH0KICAgICRmbl92bSA9ICRmbl9mb3VuZFswXQogICAgaWYgKCRmbl9OYW1lIC1uZSAnJyAtYW5kIC1ub3QgKFtzdHJpbmddJGZuX3ZtLk5hbWUpLkVxdWFscygkZm5fTmFtZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsKSkgewogICAgICAgIFN0b3AtV2l0aCAndm1fcmVuYW1lZCcgJ1RoZSB2aXJ0dWFsIG1hY2hpbmUgaGFzIGJlZW4gcmVuYW1lZC4gUmVhZCB0aGUgbGlzdCBhZ2Fpbi4nCiAgICB9CiAgICByZXR1cm4gJGZuX3ZtCn0KZnVuY3Rpb24gR2V0LVRhcmdldFN3aXRjaChbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX2cgPSBDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1Td2l0Y2ggLUlkICRmbl9nIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgaWYgKCRmbl9mb3VuZC5Db3VudCAtbmUgMSkgeyBTdG9wLVdpdGggJ25vdF9mb3VuZCcgJ1RoZSB2aXJ0dWFsIHN3aXRjaCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CmZ1bmN0aW9uIEdldC1UYXJnZXRDaGVja3BvaW50KFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fZyA9IENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZAogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1JZCAkZm5fZyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgY2hlY2twb2ludCB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CiMgQW4gYWRhcHRlciBvciBhbiBpbnRlZ3JhdGlvbiBzZXJ2aWNlIG9mIG9uZSBWTTogbWF0Y2hlZCB3aXRoIC1lcSBvbiBpdHMgSUQsIG9yIG9uIHRoZSBHVUlEIGF0IHRoZSBlbmQgb2YgaXRzIElELgpmdW5jdGlvbiBHZXQtVGFyZ2V0QWRhcHRlcigkZm5fVm0sIFtzdHJpbmddJGZuX0lkKSB7CiAgICAkZm5fd2FudCA9IChDb252ZXJ0VG8tVGFyZ2V0R3VpZCAkZm5fSWQpLlRvU3RyaW5nKCkKICAgICRmbl9mb3VuZCA9IEAoSHlwZXItVlxHZXQtVk1OZXR3b3JrQWRhcHRlciAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgbmV0d29yayBhZGFwdGVyIHdhcyBub3QgZm91bmQuJyB9CiAgICByZXR1cm4gJGZuX2ZvdW5kWzBdCn0KZnVuY3Rpb24gR2V0LVRhcmdldEludGVncmF0aW9uKCRmbl9WbSwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1UYXJnZXRHdWlkICRmbl9JZCkuVG9TdHJpbmcoKQogICAgJGZuX2ZvdW5kID0gQChIeXBlci1WXEdldC1WTUludGVncmF0aW9uU2VydmljZSAtVk0gJGZuX1ZtIHwgV2hlcmUtT2JqZWN0IHsgKFtzdHJpbmddJF8uSWQpLlNwbGl0KCdcJylbLTFdLlRvTG93ZXJJbnZhcmlhbnQoKSAtZXEgJGZuX3dhbnQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEpIHsgU3RvcC1XaXRoICdub3RfZm91bmQnICdUaGUgaW50ZWdyYXRpb24gc2VydmljZSB3YXMgbm90IGZvdW5kLicgfQogICAgcmV0dXJuICRmbl9mb3VuZFswXQp9CgojIFdoYXQgdGhlIHNlcnZlciBhbHNvIGNoZWNrcyBvbiBpdHMgbGFzdCByZWFkIG9mIHRoZSBob3N0OiBhIGNoYW5nZSB0byBhIGNsdXN0ZXJlZCBvciBzaGllbGRlZCBWTSBpcyByZWZ1c2VkIGhlcmUgdG9vLgojIFRoZSBjaGVja3BvaW50IHRoZSBtYWNoaW5lIGlzIGF0IG5vdyAoIk5vdyI6IHRoZSBwYXJlbnQgb2YgaXRzIHJlYWxpemVkIHNldHRpbmdzKSwgYXMgYSBHVUlEIHRleHQsIG9yICcnIGZvciBub25lLiBOZXZlciByZWFkIGl0IGZyb20KIyBHZXQtVk0ncyBQYXJlbnRDaGVja3BvaW50SWQ6IHRoYXQgY2FuIHN0YXkgYXQgdGhlIG9sZCB2YWx1ZSBmb3IgYSBsb25nIHRpbWUgYWZ0ZXIgYSBjaGVja3BvaW50IHdhcyBhcHBsaWVkIChzZWVuIDE1IHNlY29uZHMgYW5kIG1vcmUsCiMgdW50aWwgc29tZXRoaW5nIGxpc3RzIHRoZSBjaGVja3BvaW50cyksIHdoZXJlIHRoZSBzZXR0aW5ncyBvYmplY3Qgc2hvd3MgdGhlIG5ldyBvbmUgYXQgb25jZS4KZnVuY3Rpb24gR2V0LVZtTm93Q2hlY2twb2ludCgkZm5fVm0pIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQKICAgICRmbl9mb3VuZCA9IEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fVmlydHVhbFN5c3RlbVNldHRpbmdEYXRhIC1GaWx0ZXIgIlZpcnR1YWxTeXN0ZW1UeXBlPSdNaWNyb3NvZnQ6SHlwZXItVjpTeXN0ZW06UmVhbGl6ZWQnIiB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8uQ29uZmlndXJhdGlvbklEIC1lcSAkZm5faWQgfSkKICAgIGlmICgkZm5fZm91bmQuQ291bnQgLW5lIDEgLW9yICRudWxsIC1lcSAkZm5fZm91bmRbMF0uUGFyZW50KSB7IHJldHVybiAnJyB9CiAgICAkZm5fcGFyZW50UmVmID0gJGZuX2ZvdW5kWzBdLlBhcmVudAogICAgJGZuX3BhcmVudFRleHQgPSBbc3RyaW5nXSRmbl9wYXJlbnRSZWYKICAgIGlmICgkZm5fcGFyZW50UmVmIC1pcyBbTWljcm9zb2Z0Lk1hbmFnZW1lbnQuSW5mcmFzdHJ1Y3R1cmUuQ2ltSW5zdGFuY2VdKSB7ICRmbl9wYXJlbnRUZXh0ID0gW3N0cmluZ10kZm5fcGFyZW50UmVmLkluc3RhbmNlSUQgfQogICAgJGZuX2lkTWF0Y2ggPSBbcmVnZXhdOjpNYXRjaCgkZm5fcGFyZW50VGV4dCwgJ01pY3Jvc29mdDooWzAtOUEtRmEtZl17OH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17NH0tWzAtOUEtRmEtZl17MTJ9KScpCiAgICBpZiAoLW5vdCAkZm5faWRNYXRjaC5TdWNjZXNzKSB7IHJldHVybiAnJyB9CiAgICByZXR1cm4gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5faWRNYXRjaC5Hcm91cHNbMV0uVmFsdWUpCn0KZnVuY3Rpb24gVGVzdC1WbVNoaWVsZGVkKCRmbl9WbSkgewogICAgdHJ5IHsgcmV0dXJuICgoSHlwZXItVlxHZXQtVk1TZWN1cml0eSAtVk0gJGZuX1ZtIC1FcnJvckFjdGlvbiBTdG9wKS5TaGllbGRlZCAtZXEgJHRydWUpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQpmdW5jdGlvbiBBc3NlcnQtVm1DaGFuZ2VhYmxlKCRmbl9WbSkgewogICAgaWYgKCRmbl9WbS5Jc0NsdXN0ZXJlZCAtZXEgJHRydWUpIHsgU3RvcC1XaXRoICdjbHVzdGVyZWRfdm0nICdUaGlzIHZpcnR1YWwgbWFjaGluZSBpcyBjbHVzdGVyZWQuIE1hbmFnZSBpdCBpbiBGYWlsb3ZlciBDbHVzdGVyIE1hbmFnZXIuJyB9CiAgICBpZiAoVGVzdC1WbVNoaWVsZGVkICRmbl9WbSkgeyBTdG9wLVdpdGggJ3NoaWVsZGVkX3ZtJyAnVGhpcyB2aXJ0dWFsIG1hY2hpbmUgaXMgc2hpZWxkZWQ7IEVhc3lSTU0gZG9lcyBub3QgY2hhbmdlIGl0LicgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbVN0YXRlKCRmbl9WbSwgW3N0cmluZ1tdXSRmbl9BbGxvd2VkKSB7CiAgICBpZiAoJGZuX0FsbG93ZWQgLW5vdGNvbnRhaW5zIChDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLlN0YXRlKSkgeyBTdG9wLVdpdGggJ3ZtX3N0YXRlJyAnVGhlIHZpcnR1YWwgbWFjaGluZSBpcyBub3QgaW4gYSBzdGF0ZSB0aGF0IGFsbG93cyB0aGlzLicgfQp9CmZ1bmN0aW9uIEFzc2VydC1WbU9mZigkZm5fVm0pIHsKICAgIGlmICgoQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZSkgLW5lICdvZmYnKSB7IFN0b3AtV2l0aCAndm1fbXVzdF9iZV9vZmYnICdUdXJuIHRoZSB2aXJ0dWFsIG1hY2hpbmUgb2ZmIGZpcnN0OyBIeXBlci1WIGRvZXMgbm90IGFsbG93IHRoaXMgY2hhbmdlIHdoaWxlIGl0IHJ1bnMuJyB9Cn0KIyBWTU1TIG1heSBiZSBtZXJnaW5nLCBleHBvcnRpbmcgb3Igc25hcHNob3R0aW5nOiBpdHMgc2Vjb25kYXJ5IG9wZXJhdGlvbmFsIHN0YXR1cyAoYW4gZW51bSkgc2F5cyBzbywgRWFzeVJNTSdzIG93biBydW4gdGFibGUgZG9lcyBub3QuCmZ1bmN0aW9uIFRlc3QtVm1CdXN5KCRmbl9WbSkgewogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fVm0uU2Vjb25kYXJ5T3BlcmF0aW9uYWxTdGF0dXMpKSB7CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fcyAtYW5kICRmbl9zLlRvU3RyaW5nKCkgLW5lICdOb25lJyAtYW5kICRmbl9zLlRvU3RyaW5nKCkgLW5lICdPaycpIHsgcmV0dXJuICR0cnVlIH0KICAgIH0KICAgIHJldHVybiAkZmFsc2UKfQpmdW5jdGlvbiBBc3NlcnQtVm1Ob3RCdXN5KCRmbl9WbSkgewogICAgaWYgKFRlc3QtVm1CdXN5ICRmbl9WbSkgeyBTdG9wLVdpdGggJ3ZtX2J1c3knICdIeXBlci1WIGlzIHN0aWxsIHdvcmtpbmcgb24gdGhpcyB2aXJ0dWFsIG1hY2hpbmUuIEZvbGxvdyBpdCBpbiBUYXNrcy4nIH0KfQojIEEgVk0gdGhhdCBjcmVhdGlvbiBsZWZ0IGhhbGYtbWFkZSBjYXJyaWVzIHRoZSBtYXJrZXIgaW4gaXRzIG5vdGVzIHVudGlsIHRoZSBsYXN0IHN0ZXAuCmZ1bmN0aW9uIFRlc3QtVm1JbmNvbXBsZXRlKCRmbl9WbSkgewogICAgcmV0dXJuIChbc3RyaW5nXSRmbl9WbS5Ob3RlcykuU3RhcnRzV2l0aCgnRWFzeVJNTTpjcmVhdGluZzonLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWwpCn0KIyBXYWl0cyBhdCBtb3N0IHRoaXMgbWFueSBzZWNvbmRzICg2MCBhdCBtb3N0KSBmb3IgYSBzdGF0ZTsgcmV0dXJucyB0aGUgVk0gYXMgaXQgaXMgdGhlbi4KZnVuY3Rpb24gV2FpdC1WbVN0YXRlKCRmbl9WbSwgW3N0cmluZ10kZm5fV2FudCwgW2ludF0kZm5fU2Vjb25kcykgewogICAgaWYgKCRmbl9TZWNvbmRzIC1ndCA2MCkgeyAkZm5fU2Vjb25kcyA9IDYwIH0KICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX2N1ciA9ICRmbl9WbQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2N1ciA9IEh5cGVyLVZcR2V0LVZNIC1JZCAkZm5fVm0uSWQgLUVycm9yQWN0aW9uIFN0b3AKICAgICAgICBpZiAoKENvbnZlcnRUby1FbnVtVGV4dCAkZm5fY3VyLlN0YXRlKSAtZXEgJGZuX1dhbnQgLW9yIFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZm5fY3VyIH0KICAgICAgICBTdGFydC1TbGVlcCAtTWlsbGlzZWNvbmRzIDUwMAogICAgfQp9CgojIEEgQ0lNIG1ldGhvZCB0aGF0IHN0YXJ0cyBhIFZNTVMgam9iOiB0aGUgcmV0dXJuIHZhbHVlIDAgaXMgZG9uZSBhbmQgNDA5NiBpcyBhIGpvYiB0aGF0IFRhc2tzIGZvbGxvd3MuIFRoZSByZXN1bHQgaXMKIyB7ZG9uZSwgam9iSWR9OyBhbnkgb3RoZXIgdmFsdWUgaXMgYSByZWZ1c2FsLgpmdW5jdGlvbiBHZXQtSm9iUmVzdWx0KCRmbl9SZXN1bHQpIHsKICAgICRmbl9ydiA9IFtpbnRdJGZuX1Jlc3VsdC5SZXR1cm5WYWx1ZQogICAgaWYgKCRmbl9ydiAtZXEgMCkgeyByZXR1cm4gW29yZGVyZWRdQHsgZG9uZSA9ICR0cnVlOyBqb2JJZCA9ICcnIH0gfQogICAgaWYgKCRmbl9ydiAtbmUgNDA5NikgeyBTdG9wLUZvckNpbUNvZGUgJGZuX3J2IH0KICAgICRmbl9pZCA9ICcnCiAgICAkZm5fam9iID0gR2V0LVByb3AgJGZuX1Jlc3VsdCAnSm9iJwogICAgaWYgKCRudWxsIC1uZSAkZm5fam9iKSB7ICRmbl9pZCA9IENvbnZlcnRUby1HdWlkVGV4dCAoR2V0LVByb3AgJGZuX2pvYiAnSW5zdGFuY2VJRCcpIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJGZhbHNlOyBqb2JJZCA9ICRmbl9pZCB9Cn0KZnVuY3Rpb24gU3RhcnQtVm1tc0pvYigkZm5fVGFyZ2V0LCBbc3RyaW5nXSRmbl9NZXRob2QsICRmbl9Bcmd1bWVudHMpIHsKICAgICRmbl9yID0gSW52b2tlLUNpbU1ldGhvZCAtSW5wdXRPYmplY3QgJGZuX1RhcmdldCAtTWV0aG9kTmFtZSAkZm5fTWV0aG9kIC1Bcmd1bWVudHMgJGZuX0FyZ3VtZW50cyAtRXJyb3JBY3Rpb24gU3RvcAogICAgcmV0dXJuIChHZXQtSm9iUmVzdWx0ICRmbl9yKQp9CgojIFBhdGhzOiBhIGZpeGVkIHZvbHVtZSwgbm9uZSBvZiB0aGUgc3lzdGVtIGZvbGRlcnMsIG5vIDguMyBzaG9ydCBuYW1lIGFuZCBubyByZXBhcnNlIHBvaW50LCBzbyB0aGUgcGF0aCBtZWFucyB3aGF0IGl0IHNheXMuCiMgUG93ZXJTaGVsbCA1LjEgaGFzIG5vIGZpbmFsLXBhdGggY2FsbCB3aXRob3V0IEFkZC1UeXBlLCBzbyBhIHNob3J0IG5hbWUgb3IgYSBsaW5rIGlzIHJlZnVzZWQsIG5vdCByZXNvbHZlZC4gVGhlIHR3byBkZWZhdWx0CiMgZm9sZGVycyBvZiBIeXBlci1WIHVuZGVyIFByb2dyYW1EYXRhIGFyZSBhbGxvd2VkLgpmdW5jdGlvbiBHZXQtUGF0aFJlYXNvbihbc3RyaW5nXSRmbl9QYXRoLCBbYm9vbF0kZm5fQWxsb3dTdGFnaW5nID0gJGZhbHNlKSB7CiAgICBpZiAoJGZuX1BhdGguTGVuZ3RoIC1sdCAzIC1vciAkZm5fUGF0aCAtbm90bWF0Y2ggJ15bQS1aYS16XTpcXCcpIHsgcmV0dXJuICdUaGUgcGF0aCBtdXN0IHN0YXJ0IHdpdGggYSBkcml2ZSBsZXR0ZXIsIGFzIEM6XC4nIH0KICAgIGlmICgkZm5fUGF0aC5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnKSkgLWdlIDAgLW9yICRmbl9QYXRoLkluZGV4T2YoJzonLCAyKSAtZ2UgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJ1RoZSBwYXRoIGlzIG5vdCB2YWxpZC4nIH0KICAgICRmbl9kaSA9ICRudWxsCiAgICB0cnkgeyAkZm5fZGkgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8gKCRmbl9mdWxsLlN1YnN0cmluZygwLCAxKSkgfSBjYXRjaCB7IHJldHVybiAnVGhlIGRyaXZlIGlzIG5vdCB0aGVyZS4nIH0KICAgIGlmICgkZm5fZGkuRHJpdmVUeXBlLlRvU3RyaW5nKCkgLW5lICdGaXhlZCcpIHsgcmV0dXJuICdPbmx5IGEgZml4ZWQgZGlzayBvZiB0aGlzIGNvbXB1dGVyIGNhbiBiZSB1c2VkLicgfQogICAgJGZuX3NlZ21lbnRzID0gQCgpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1ndCAzKSB7ICRmbl9zZWdtZW50cyA9ICRmbl9mdWxsLlN1YnN0cmluZygzKS5TcGxpdChbY2hhcltdXUAoJ1wnKSwgW1N0cmluZ1NwbGl0T3B0aW9uc106OlJlbW92ZUVtcHR5RW50cmllcykgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fc2VnbWVudHMpIHsKICAgICAgICBpZiAoJGZuX3NlZyAtbWF0Y2ggJ35bMC05XScpIHsgcmV0dXJuICdBIHNob3J0ICg4LjMpIG5hbWUgaXMgbm90IGFsbG93ZWQgaW4gdGhlIHBhdGguJyB9CiAgICAgICAgIyBBIGZvbGRlciB0aGF0IGhvbGRzIGEgd3JpdGUgaW4gcHJvZ3Jlc3MgaXMgbmV2ZXIgYSBwbGFjZSB0byByZWFkIGZyb20gb3IgYnVpbGQgb24gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkuCiAgICAgICAgaWYgKC1ub3QgJGZuX0FsbG93U3RhZ2luZyAtYW5kICRmbl9zZWcuU3RhcnRzV2l0aCgnLmVhc3lybW0tcGFydGlhbC0nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ1RoaXMgZm9sZGVyIGhvbGRzIGEgZmlsZSB0aGF0IGlzIHN0aWxsIGJlaW5nIHdyaXR0ZW4sIGFuZCBpcyBub3QgdXNlZC4nIH0KICAgIH0KICAgICRmbl9kYXRhID0gW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnQ29tbW9uQXBwbGljYXRpb25EYXRhJykKICAgICRmbl9vd24gPSBAKChKb2luLVBhdGggJGZuX2RhdGEgJ01pY3Jvc29mdFxXaW5kb3dzXEh5cGVyLVYnKSwgKEpvaW4tUGF0aCAkZm5fZGF0YSAnTWljcm9zb2Z0XFdpbmRvd3NcVmlydHVhbCBIYXJkIERpc2tzJykpCiAgICAkZm5faW5Pd24gPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9vIGluICRmbl9vd24pIHsgaWYgKCRmbl9mdWxsLkVxdWFscygkZm5fbywgJ09yZGluYWxJZ25vcmVDYXNlJykgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX28gKyAnXCcsICdPcmRpbmFsSWdub3JlQ2FzZScpKSB7ICRmbl9pbk93biA9ICR0cnVlIH0gfQogICAgaWYgKC1ub3QgJGZuX2luT3duKSB7CiAgICAgICAgJGZuX2Jsb2NrZWQgPSBAKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1dpbmRvd3MnKSwgW0Vudmlyb25tZW50XTo6R2V0Rm9sZGVyUGF0aCgnUHJvZ3JhbUZpbGVzJyksIFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlc1g4NicpLCAoSm9pbi1QYXRoICRmbl9kYXRhICdNaWNyb3NvZnQnKSkKICAgICAgICBmb3JlYWNoICgkZm5fYiBpbiAkZm5fYmxvY2tlZCkgewogICAgICAgICAgICBpZiAoJGZuX2IgLWFuZCAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9iLCAnT3JkaW5hbElnbm9yZUNhc2UnKSAtb3IgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fYiArICdcJywgJ09yZGluYWxJZ25vcmVDYXNlJykpKSB7IHJldHVybiAnVGhpcyBmb2xkZXIgYmVsb25ncyB0byBXaW5kb3dzIG9yIHRvIGEgcHJvZ3JhbSBhbmQgaXMgbm90IHVzZWQgZm9yIHZpcnR1YWwgbWFjaGluZXMuJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgICAgIGlmICgkZm5fc2VnIC1tYXRjaCAnXihFYXN5Uk1NfEVhc3lQYXRjaCknKSB7IHJldHVybiAnQW4gRWFzeVJNTSBmb2xkZXIgaXMgbm90IHVzZWQgZm9yIHZpcnR1YWwgbWFjaGluZXMuJyB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3dhbGsgPSAkZm5fZnVsbC5TdWJzdHJpbmcoMCwgMikgKyAnXCcKICAgIGZvcmVhY2ggKCRmbl9zZWcgaW4gJGZuX3NlZ21lbnRzKSB7CiAgICAgICAgJGZuX3dhbGsgPSBKb2luLVBhdGggJGZuX3dhbGsgJGZuX3NlZwogICAgICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl93YWxrIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2l0ZW0pIHsgYnJlYWsgfQogICAgICAgIGlmICgoW2ludF0kZm5faXRlbS5BdHRyaWJ1dGVzIC1iYW5kIFtpbnRdW1N5c3RlbS5JTy5GaWxlQXR0cmlidXRlc106OlJlcGFyc2VQb2ludCkgLW5lIDApIHsgcmV0dXJuICdUaGUgcGF0aCBnb2VzIHRocm91Z2ggYSBsaW5rIChhIHJlcGFyc2UgcG9pbnQpLCB3aGljaCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIH0KICAgIHJldHVybiAnJwp9CmZ1bmN0aW9uIEFzc2VydC1Ib3N0UGF0aChbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fd2h5ID0gR2V0LVBhdGhSZWFzb24gJGZuX1BhdGgKICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJGZuX3doeSB9Cn0KCiMgRnJlZSBzcGFjZSBhZnRlciBhIHdyaXRlIG11c3Qgc3RheSBhdCBvciBhYm92ZSB0aGUgbGFyZ2VyIG9mIDEwIHBlcmNlbnQgb2YgdGhlIHZvbHVtZSBhbmQgMjAgR2lCOiBIeXBlci1WIHBhdXNlcyBldmVyeSBWTSBvbiBhCiMgZnVsbCB2b2x1bWUuICRmbl9CeXRlcyBpcyB3aGF0IHRoZSBjaGFuZ2Ugd2lsbCB3cml0ZS4KIyBUaGUgc2l6ZSBhbmQgZnJlZSBzcGFjZSBvZiB0aGUgdm9sdW1lIG9mIGEgcGF0aCAoYSBzZWFtOiB0aGUgaGFybmVzcyByZXBsYWNlcyBpdCB3aXRoIGEgZml4ZWQgdm9sdW1lIHNvIHRoZSByZXNlcnZlIGlzIGFsd2F5cyBjaGVja2VkKS4KZnVuY3Rpb24gR2V0LVZvbHVtZVNwYWNlKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbyAoJGZuX1BhdGguU3Vic3RyaW5nKDAsIDEpKQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyB0b3RhbCA9IFtsb25nXSRmbl9kaS5Ub3RhbFNpemU7IGZyZWUgPSBbbG9uZ10kZm5fZGkuQXZhaWxhYmxlRnJlZVNwYWNlIH0KfQojIFdoYXQgdGhlIG90aGVyIG9wZW4gb3BlcmF0aW9ucyBoYXZlIHJlc2VydmVkIG9uIHRoZSB2b2x1bWUgb2YgYSBwYXRoOiB0aGUgc2VydmVyIHNlbmRzIF9yZXNlcnZlZCBhcyB7Ijxsb3dlci1jYXNlIGRyaXZlIGxldHRlcj4iOiBieXRlc30KIyAoY29udHJhY3Qgc2VjdGlvbiA0KTsgdGhlIGJvZHkgcGFzc2VzIGl0IGluIGFzICRmbl9SZXNlcnZlZCAoR2V0LVByb3AgJHAgJ19yZXNlcnZlZCcpLCBiZWNhdXNlIGEgbGlicmFyeSBuZXZlciByZWFkcyAkcCBpdHNlbGYgKHRoZSBBU1QgY2hlY2sKIyBmb2xsb3dzIGEgdmFsdWUgbWFkZSBmcm9tICRwIGJ5IHZhcmlhYmxlIG5hbWUgdGhyb3VnaCB0aGUgd2hvbGUgc2NyaXB0KS4gQSAkbnVsbCwgYSBtaXNzaW5nIGtleSBvciBhIHZhbHVlIHRoYXQgaXMgbm8gbnVtYmVyIGlzIG5vbmUuCmZ1bmN0aW9uIEdldC1SZXNlcnZlZEJ5dGVzKFtzdHJpbmddJGZuX1BhdGgsICRmbl9SZXNlcnZlZCkgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSAtb3IgJG51bGwgLWVxICRmbl9SZXNlcnZlZCkgeyByZXR1cm4gW2xvbmddMCB9CiAgICAkZm5fdiA9IEdldC1Qcm9wICRmbl9SZXNlcnZlZCAkZm5fUGF0aC5TdWJzdHJpbmcoMCwgMSkuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJG51bGwgLWVxICRmbl92KSB7IHJldHVybiBbbG9uZ10wIH0KICAgICRmbl9uID0gW2xvbmddMAogICAgaWYgKC1ub3QgW2xvbmddOjpUcnlQYXJzZSgoW3N0cmluZ10kZm5fdiksIFtyZWZdJGZuX24pIC1vciAkZm5fbiAtbHQgMCkgeyByZXR1cm4gW2xvbmddMCB9CiAgICByZXR1cm4gJGZuX24KfQpmdW5jdGlvbiBHZXQtU3BhY2VSZXNlcnZlKFtzdHJpbmddJGZuX1BhdGgsIFtsb25nXSRmbl9CeXRlcywgJGZuX1Jlc2VydmVkKSB7CiAgICAkZm5fdm9sID0gR2V0LVZvbHVtZVNwYWNlICRmbl9QYXRoCiAgICAkZm5fcmVzZXJ2ZSA9IFtsb25nXVttYXRoXTo6TWF4KFtkb3VibGVdKCRmbl92b2wudG90YWwgLyAxMCksIFtkb3VibGVdKDIwR0IpKQogICAgJGZuX290aGVyID0gR2V0LVJlc2VydmVkQnl0ZXMgJGZuX1BhdGggJGZuX1Jlc2VydmVkCiAgICAkZm5fYWZ0ZXIgPSBbbG9uZ10kZm5fdm9sLmZyZWUgLSAkZm5fb3RoZXIgLSAkZm5fQnl0ZXMKICAgIHJldHVybiBbb3JkZXJlZF1AeyBvayA9ICgkZm5fYWZ0ZXIgLWdlICRmbl9yZXNlcnZlKTsgZnJlZUJ5dGVzID0gW2xvbmddJGZuX3ZvbC5mcmVlOyByZXNlcnZlQnl0ZXMgPSAkZm5fcmVzZXJ2ZTsgcmVzZXJ2ZWRCeXRlcyA9ICRmbl9vdGhlcjsgYWZ0ZXJCeXRlcyA9ICRmbl9hZnRlciB9Cn0KZnVuY3Rpb24gQXNzZXJ0LVNwYWNlUmVzZXJ2ZShbc3RyaW5nXSRmbl9QYXRoLCBbbG9uZ10kZm5fQnl0ZXMsICRmbl9SZXNlcnZlZCkgewogICAgJGZuX3MgPSBHZXQtU3BhY2VSZXNlcnZlICRmbl9QYXRoICRmbl9CeXRlcyAkZm5fUmVzZXJ2ZWQKICAgIGlmICgtbm90ICRmbl9zLm9rKSB7IFN0b3AtV2l0aCAnaW5zdWZmaWNpZW50X3NwYWNlJyAnVGhlcmUgaXMgbm90IGVub3VnaCBmcmVlIHNwYWNlIG9uIHRoYXQgZGlzazsgSHlwZXItViBwYXVzZXMgZXZlcnkgdmlydHVhbCBtYWNoaW5lIG9uIGEgZnVsbCBkaXNrLicgfQp9CgojIEV2ZXJ5IGZpbGUgYW55IFZNIG9yIGNoZWNrcG9pbnQgdXNlcywgZm91bmQgb25jZTogZWFjaCBoYXJkIGRpc2sgYW5kIHRoZSBwYXJlbnRzIHVwIGl0cyBjaGFpbiwgZWFjaCBEVkQsIGFuZCB0aGUgcGFyZW50cwojIHRoYXQgdW5hdHRhY2hlZCBkaWZmZXJlbmNpbmcgZGlza3MgaW4gdGhlIHVzdWFsIGZvbGRlcnMgbmFtZS4gRWFjaCBmaWxlIGxpc3RzIHdobyB1c2VzIGl0ICh7a2luZCwgaWQsIG5hbWV9OiB2bSwgY2hlY2twb2ludCwKIyBkdmQsIHBhcmVudCBvZiBhbiBvd25lciwgY2hpbGQgZGlzaykuIEEgZGlzayBvdXRzaWRlIHRoZSBmb2xkZXJzIGl0IHNjYW5zLCB3aG9zZSBjaGlsZCBpcyBub3QgYXR0YWNoZWQgYW55d2hlcmUsIGlzIG5vdAojIGZvdW5kLCBhbmQgdGhlIGRpYWxvZ3Mgc2F5IHNvLgpmdW5jdGlvbiBBZGQtRGlza1VzZSgkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9Pd25lcklkLCBbc3RyaW5nXSRmbl9Pd25lck5hbWUpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5Ub0xvd2VySW52YXJpYW50KCkKICAgIGlmICgtbm90ICRmbl9Vc2UuRmlsZXMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX1VzZS5GaWxlc1skZm5fa2V5XSA9IEAoKSB9CiAgICAkZm5fVXNlLkZpbGVzWyRmbl9rZXldICs9IFtwc2N1c3RvbW9iamVjdF1AeyBraW5kID0gJGZuX0tpbmQ7IGlkID0gJGZuX093bmVySWQ7IG5hbWUgPSAkZm5fT3duZXJOYW1lIH0KfQpmdW5jdGlvbiBHZXQtVmhkSW5mbygkZm5fVXNlLCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fa2V5ID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoJGZuX1VzZS5WaGQuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgcmV0dXJuICRmbl9Vc2UuVmhkWyRmbl9rZXldIH0KICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gSHlwZXItVlxHZXQtVkhEIC1QYXRoICRmbl9QYXRoIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkZm5faW5mbyA9ICRudWxsIH0KICAgICRmbl9Vc2UuVmhkWyRmbl9rZXldID0gJGZuX2luZm8KICAgIHJldHVybiAkZm5faW5mbwp9CmZ1bmN0aW9uIEFkZC1EaXNrQ2hhaW4oJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXJJZCwgW3N0cmluZ10kZm5fT3duZXJOYW1lKSB7CiAgICAkZm5fY3VyID0gJGZuX1BhdGgKICAgICRmbl9raW5kID0gJGZuX0tpbmQKICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgNjQgLWFuZCAtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9jdXIpOyAkZm5faSsrKSB7CiAgICAgICAgQWRkLURpc2tVc2UgJGZuX1VzZSAkZm5fY3VyICRmbl9raW5kICRmbl9Pd25lcklkICRmbl9Pd25lck5hbWUKICAgICAgICAkZm5fa2luZCA9ICdwYXJlbnQnCiAgICAgICAgJGZuX2luZm8gPSBHZXQtVmhkSW5mbyAkZm5fVXNlICRmbl9jdXIKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pbmZvKSB7IGJyZWFrIH0KICAgICAgICAkZm5fY3VyID0gW3N0cmluZ10kZm5faW5mby5QYXJlbnRQYXRoCiAgICB9Cn0KZnVuY3Rpb24gQWRkLURpc2tGb2xkZXIoJGZuX1VzZSwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gfQogICAgJGZuX2ZpbGVzID0gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1GaWxlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgJF8uRXh0ZW5zaW9uIC1tYXRjaCAnXlwuKHZoZHx2aGR4fGF2aGR8YXZoZHgpJCcgfSkKICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9maWxlcykgewogICAgICAgIGlmICgkZm5fVXNlLlNjYW5uZWQgLWdlIDIwMDApIHsgJGZuX1VzZS5UcnVuY2F0ZWQgPSAkdHJ1ZTsgcmV0dXJuIH0KICAgICAgICAkZm5fVXNlLlNjYW5uZWQrKwogICAgICAgICRmbl9pbmZvID0gR2V0LVZoZEluZm8gJGZuX1VzZSAkZm5fZi5GdWxsTmFtZQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2luZm8gLWFuZCAtbm90IFtzdHJpbmddOjpJc051bGxPckVtcHR5KFtzdHJpbmddJGZuX2luZm8uUGFyZW50UGF0aCkpIHsKICAgICAgICAgICAgQWRkLURpc2tDaGFpbiAkZm5fVXNlIChbc3RyaW5nXSRmbl9pbmZvLlBhcmVudFBhdGgpICdjaGlsZCcgJycgJGZuX2YuRnVsbE5hbWUKICAgICAgICB9CiAgICB9Cn0KZnVuY3Rpb24gR2V0LURpc2tVc2UoW3N0cmluZ1tdXSRmbl9Gb2xkZXJzKSB7CiAgICAkZm5fdXNlID0gQHsgRmlsZXMgPSBAe307IFZoZCA9IEB7fTsgVHJ1bmNhdGVkID0gJGZhbHNlOyBTY2FubmVkID0gMCB9CiAgICAkZm5fc2NhbiA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0pKSB7CiAgICAgICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl92bS5JZAogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3ZtLkhhcmREcml2ZXMpKSB7IEFkZC1EaXNrQ2hhaW4gJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAndm0nICRmbl9pZCAoW3N0cmluZ10kZm5fdm0uTmFtZSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3ZtLkRWRERyaXZlcykpIHsgQWRkLURpc2tVc2UgJGZuX3VzZSAoW3N0cmluZ10kZm5fZC5QYXRoKSAnZHZkJyAkZm5faWQgKFtzdHJpbmddJGZuX3ZtLk5hbWUpIH0KICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEh5cGVyLVZcR2V0LVZNU25hcHNob3QgLVZNICRmbl92bSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fcy5IYXJkRHJpdmVzKSkgeyBBZGQtRGlza0NoYWluICRmbl91c2UgKFtzdHJpbmddJGZuX2QuUGF0aCkgJ2NoZWNrcG9pbnQnICRmbl9pZCAoW3N0cmluZ10kZm5fcy5OYW1lKSB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoJGZuX3MuRFZERHJpdmVzKSkgeyBBZGQtRGlza1VzZSAkZm5fdXNlIChbc3RyaW5nXSRmbl9kLlBhdGgpICdkdmQnICRmbl9pZCAoW3N0cmluZ10kZm5fcy5OYW1lKSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoW3N0cmluZ10kZm5fdm0uUGF0aCwgW3N0cmluZ10kZm5fdm0uU25hcHNob3RGaWxlTG9jYXRpb24pKSB7IGlmICgkZm5fZikgeyAkZm5fc2NhblskZm5fZi5Ub0xvd2VySW52YXJpYW50KCldID0gJGZuX2YgfSB9CiAgICB9CiAgICAkZm5faCA9IEh5cGVyLVZcR2V0LVZNSG9zdAogICAgZm9yZWFjaCAoJGZuX2YgaW4gQChbc3RyaW5nXSRmbl9oLlZpcnR1YWxIYXJkRGlza1BhdGgsIFtzdHJpbmddJGZuX2guVmlydHVhbE1hY2hpbmVQYXRoKSkgeyBpZiAoJGZuX2YpIHsgJGZuX3NjYW5bJGZuX2YuVG9Mb3dlckludmFyaWFudCgpXSA9ICRmbl9mIH0gfQogICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgkZm5fRm9sZGVycykpIHsgaWYgKCRmbl9mKSB7ICRmbl9zY2FuWyhbc3RyaW5nXSRmbl9mKS5Ub0xvd2VySW52YXJpYW50KCldID0gW3N0cmluZ10kZm5fZiB9IH0KICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9zY2FuLlZhbHVlcykgeyBBZGQtRGlza0ZvbGRlciAkZm5fdXNlICRmbl9mIH0KICAgIHJldHVybiAkZm5fdXNlCn0KIyBXaG8gdXNlcyBhIGZpbGUsIGFzIGFuIGFycmF5IChlbXB0eSB3aGVuIG5vIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gcmVhY2hlcyBpdCkuCmZ1bmN0aW9uIEdldC1EaXNrVXNlcnMoJGZuX1VzZSwgW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2tleSA9ICRmbl9QYXRoLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgaWYgKC1ub3QgJGZuX1VzZS5GaWxlcy5Db250YWluc0tleSgkZm5fa2V5KSkgeyByZXR1cm4gQCgpIH0KICAgIHJldHVybiBAKCRmbl9Vc2UuRmlsZXNbJGZuX2tleV0pCn0KCiMgQSBwYWdlIG9mIHJvd3M6IHNvcnRlZCBieSBuYW1lIChpZ25vcmluZyBjYXNlKSBhbmQgdGhlbiBJRCwgYWZ0ZXIgdGhlIGN1cnNvciAiPGlkPnw8bmFtZT4iIG9mIHRoZSBsYXN0IHJvdyBvZiB0aGUgcHJldmlvdXMKIyBwYWdlLCBhdCBtb3N0ICRmbl9TaXplIHJvd3MsIGFuZCBjdXQgc28gdGhhdCB0aGUgSlNPTiBzdGF5cyB1bmRlciAkZm5fTWF4Qnl0ZXMuIFJldHVybnMge2l0ZW1zLCBuZXh0LCB0b3RhbH0uCmZ1bmN0aW9uIEdldC1Sb3dUZXh0KCRmbl9Sb3csIFtzdHJpbmddJGZuX0tleSkgewogICAgaWYgKCRmbl9Sb3cgLWlzIFtTeXN0ZW0uQ29sbGVjdGlvbnMuSURpY3Rpb25hcnldKSB7CiAgICAgICAgaWYgKCRmbl9Sb3cuQ29udGFpbnMoJGZuX0tleSkpIHsgcmV0dXJuIFtzdHJpbmddJGZuX1Jvd1skZm5fS2V5XSB9CiAgICAgICAgcmV0dXJuICcnCiAgICB9CiAgICByZXR1cm4gR2V0LVRleHQgJGZuX1JvdyAkZm5fS2V5Cn0KZnVuY3Rpb24gR2V0LVJvd0tleShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9JZCkgeyByZXR1cm4gKCRmbl9OYW1lLlRvTG93ZXJJbnZhcmlhbnQoKSArIFtzdHJpbmddW2NoYXJdMSArICRmbl9JZCkgfQpmdW5jdGlvbiBHZXQtU29ydGVkUm93cygkZm5fUm93cykgewogICAgJGZuX3Jvd3MgPSBAKCRmbl9Sb3dzKQogICAgaWYgKCRmbl9yb3dzLkNvdW50IC1sdCAyKSB7IHJldHVybiAkZm5fcm93cyB9CiAgICAkZm5fa2V5cyA9IFtzdHJpbmdbXV1AKCRmbl9yb3dzIHwgRm9yRWFjaC1PYmplY3QgeyBHZXQtUm93S2V5IChHZXQtUm93VGV4dCAkXyAnbmFtZScpIChHZXQtUm93VGV4dCAkXyAnaWQnKSB9KQogICAgJGZuX2l0ZW1zID0gW29iamVjdFtdXSRmbl9yb3dzCiAgICBbQXJyYXldOjpTb3J0KCRmbl9rZXlzLCAkZm5faXRlbXMsIFtTdHJpbmdDb21wYXJlcl06Ok9yZGluYWwpCiAgICByZXR1cm4gJGZuX2l0ZW1zCn0KZnVuY3Rpb24gTGltaXQtUGFnZSgkZm5fUm93cywgW3N0cmluZ10kZm5fQWZ0ZXIsIFtpbnRdJGZuX1NpemUsIFtpbnRdJGZuX01heEJ5dGVzKSB7CiAgICAkZm5fcm93cyA9IEAoR2V0LVNvcnRlZFJvd3MgJGZuX1Jvd3MpCiAgICAkZm5fdG90YWwgPSAkZm5fcm93cy5Db3VudAogICAgJGZuX3N0YXJ0ID0gMAogICAgaWYgKCRmbl9BZnRlci5MZW5ndGggLWdlIDM3IC1hbmQgJGZuX0FmdGVyWzM2XSAtZXEgJ3wnKSB7CiAgICAgICAgJGZuX2N1cnNvciA9IEdldC1Sb3dLZXkgJGZuX0FmdGVyLlN1YnN0cmluZygzNykgJGZuX0FmdGVyLlN1YnN0cmluZygwLCAzNikuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgJGZuX3N0YXJ0ID0gJGZuX3RvdGFsCiAgICAgICAgZm9yICgkZm5faSA9IDA7ICRmbl9pIC1sdCAkZm5fdG90YWw7ICRmbl9pKyspIHsKICAgICAgICAgICAgaWYgKFtzdHJpbmddOjpDb21wYXJlT3JkaW5hbCgoR2V0LVJvd0tleSAoR2V0LVJvd1RleHQgJGZuX3Jvd3NbJGZuX2ldICduYW1lJykgKEdldC1Sb3dUZXh0ICRmbl9yb3dzWyRmbl9pXSAnaWQnKSksICRmbl9jdXJzb3IpIC1ndCAwKSB7ICRmbl9zdGFydCA9ICRmbl9pOyBicmVhayB9CiAgICAgICAgfQogICAgfQogICAgJGZuX3Rha2UgPSBbbWF0aF06Ok1pbigkZm5fU2l6ZSwgJGZuX3RvdGFsIC0gJGZuX3N0YXJ0KQogICAgaWYgKCRmbl90YWtlIC1sdCAwKSB7ICRmbl90YWtlID0gMCB9CiAgICAkZm5fcGFnZSA9IEAoKQogICAgaWYgKCRmbl90YWtlIC1ndCAwKSB7ICRmbl9wYWdlID0gQCgkZm5fcm93c1skZm5fc3RhcnQuLigkZm5fc3RhcnQgKyAkZm5fdGFrZSAtIDEpXSkgfQogICAgd2hpbGUgKCRmbl9wYWdlLkNvdW50IC1ndCAxIC1hbmQgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fcGFnZSAtQ29tcHJlc3MgLURlcHRoIDYpLkxlbmd0aCAtZ3QgJGZuX01heEJ5dGVzKSB7CiAgICAgICAgJGZuX3BhZ2UgPSBAKCRmbl9wYWdlWzAuLihbaW50XVttYXRoXTo6Rmxvb3IoJGZuX3BhZ2UuQ291bnQgKiAzIC8gNCkgLSAxKV0pCiAgICB9CiAgICAkZm5fbmV4dCA9ICRudWxsCiAgICBpZiAoJGZuX3N0YXJ0ICsgJGZuX3BhZ2UuQ291bnQgLWx0ICRmbl90b3RhbCkgewogICAgICAgICRmbl9sYXN0ID0gJGZuX3BhZ2VbJGZuX3BhZ2UuQ291bnQgLSAxXQogICAgICAgICRmbl9uZXh0ID0gKFtzdHJpbmddJGZuX2xhc3QuaWQpICsgJ3wnICsgKFtzdHJpbmddJGZuX2xhc3QubmFtZSkKICAgIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBpdGVtcyA9ICRmbl9wYWdlOyBuZXh0ID0gJGZuX25leHQ7IHRvdGFsID0gJGZuX3RvdGFsIH0KfQoKIyBPbmUgcmVhZCBvZiB0aGUgd2hvbGUgaG9zdCBmb3IgdGhlIGxpc3RzOiBvbmUgR2V0LVZNLCBvbmUgcXVlcnkgZm9yIHRoZSBCSU9TIHNlcmlhbHMgb2YgdGhlIHJlYWxpemVkIHNldHRpbmdzIGFuZCBvbmUKIyBHZXQtVk1OZXR3b3JrQWRhcHRlciAtQWxsIGZvciB0aGUgTUFDcy4gTm8gcGVyLVZNIGNhbGwgYW5kIG5vIElQIGFkZHJlc3NlcyAodGhvc2UgYXJlIGluIHZtX2dldCkuCmZ1bmN0aW9uIEdldC1WbUluZGV4IHsKICAgICRmbl92bXMgPSBAKEh5cGVyLVZcR2V0LVZNKQogICAgJGZuX2lkcyA9IEB7fQogICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciKSkgewogICAgICAgICRmbl9pZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5WaXJ0dWFsU3lzdGVtSWRlbnRpZmllcildID0gW3BzY3VzdG9tb2JqZWN0XUB7IHNlcmlhbCA9IFtzdHJpbmddJGZuX3MuQklPU1NlcmlhbE51bWJlcjsgZ3VpZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5CSU9TR1VJRCB9CiAgICB9CiAgICAkZm5fbWFjcyA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2EgaW4gQChIeXBlci1WXEdldC1WTU5ldHdvcmtBZGFwdGVyIC1BbGwpKSB7CiAgICAgICAgaWYgKCRmbl9hLklzTWFuYWdlbWVudE9zIC1lcSAkdHJ1ZSAtb3IgJG51bGwgLWVxICRmbl9hLlZNSWQpIHsgY29udGludWUgfQogICAgICAgICRmbl9rID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9hLlZNSWQKICAgICAgICAkZm5fbSA9IENvbnZlcnRUby1NYWNUZXh0ICRmbl9hLk1hY0FkZHJlc3MKICAgICAgICBpZiAoJGZuX20gLWVxICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoLW5vdCAkZm5fbWFjcy5Db250YWluc0tleSgkZm5faykpIHsgJGZuX21hY3NbJGZuX2tdID0gQCgpIH0KICAgICAgICAkZm5fbWFjc1skZm5fa10gKz0gJGZuX20KICAgIH0KICAgIHJldHVybiBAeyBWbXMgPSAkZm5fdm1zOyBJZHMgPSAkZm5faWRzOyBNYWNzID0gJGZuX21hY3MgfQp9CmZ1bmN0aW9uIENvbnZlcnRUby1WbVJvdygkZm5fVm0sICRmbl9JbmRleCkgewogICAgJGZuX2lkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9WbS5JZAogICAgJGZuX3NlcmlhbCA9ICcnCiAgICBpZiAoJGZuX0luZGV4Lklkcy5Db250YWluc0tleSgkZm5faWQpKSB7ICRmbl9zZXJpYWwgPSAkZm5fSW5kZXguSWRzWyRmbl9pZF0uc2VyaWFsIH0KICAgICRmbl9tID0gQCgpCiAgICBpZiAoJGZuX0luZGV4Lk1hY3MuQ29udGFpbnNLZXkoJGZuX2lkKSkgeyAkZm5fbSA9IEAoJGZuX0luZGV4Lk1hY3NbJGZuX2lkXSkgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgaWQgPSAkZm5faWQKICAgICAgICBuYW1lID0gW3N0cmluZ10kZm5fVm0uTmFtZQogICAgICAgIHN0YXRlID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5TdGF0ZQogICAgICAgIGdlbmVyYXRpb24gPSBbaW50XSRmbl9WbS5HZW5lcmF0aW9uCiAgICAgICAgdmVyc2lvbiA9IFtzdHJpbmddJGZuX1ZtLlZlcnNpb24KICAgICAgICBjcHVDb3VudCA9IFtpbnRdJGZuX1ZtLlByb2Nlc3NvckNvdW50CiAgICAgICAgY3B1VXNhZ2UgPSBbaW50XSRmbl9WbS5DUFVVc2FnZQogICAgICAgIG1lbW9yeUFzc2lnbmVkID0gW2xvbmddJGZuX1ZtLk1lbW9yeUFzc2lnbmVkCiAgICAgICAgbWVtb3J5RGVtYW5kID0gW2xvbmddJGZuX1ZtLk1lbW9yeURlbWFuZAogICAgICAgIG1lbW9yeVN0YXJ0dXAgPSBbbG9uZ10kZm5fVm0uTWVtb3J5U3RhcnR1cAogICAgICAgIGR5bmFtaWNNZW1vcnkgPSAoJGZuX1ZtLkR5bmFtaWNNZW1vcnlFbmFibGVkIC1lcSAkdHJ1ZSkKICAgICAgICB1cHRpbWVTZWNvbmRzID0gW2xvbmddKFt0aW1lc3Bhbl0kZm5fVm0uVXB0aW1lKS5Ub3RhbFNlY29uZHMKICAgICAgICBoZWFydGJlYXQgPSBDb252ZXJ0VG8tRW51bVRleHQgJGZuX1ZtLkhlYXJ0YmVhdAogICAgICAgIHJlcGxpY2F0aW9uSGVhbHRoID0gQ29udmVydFRvLUVudW1UZXh0ICRmbl9WbS5SZXBsaWNhdGlvbkhlYWx0aAogICAgICAgIGNsdXN0ZXJlZCA9ICgkZm5fVm0uSXNDbHVzdGVyZWQgLWVxICR0cnVlKQogICAgICAgIGluY29tcGxldGUgPSAoVGVzdC1WbUluY29tcGxldGUgJGZuX1ZtKQogICAgICAgIGJ1c3kgPSAoVGVzdC1WbUJ1c3kgJGZuX1ZtKQogICAgICAgIGJpb3NTZXJpYWwgPSAkZm5fc2VyaWFsCiAgICAgICAgbWFjcyA9ICRmbl9tCiAgICB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIEZhaWx1cmUgc2FmZXR5IChBRFItMDA5OSBzZWN0aW9uIDFiLCBkb2NzL25vdGVzL2h5cGVydi1zYWZldHktY29udHJhY3QubWQpOiB0aGUgam91cm5hbCwgdGhlIGhvc3QgaG9sZCwgdGhlIGpvYiByZWFkZXJzLAojIHRoZSBmaWxlcyB0aGF0IG11c3Qgbm90IGJlIGRlbGV0ZWQsIGFuZCB0aGUgcnVubmVyJ3MgZmlsZXMgYW5kIHRhc2suIFRoZSBqb3VybmFsIGFuZCB0aGUgaG9sZHMgYXJlIGluIHRoZSByZWdpc3RyeSB1bmRlcgojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cSHlwZXJWLCBhbmQgZXZlcnkgd3JpdGVyIHRha2VzIHRoZSBtYWNoaW5lLXdpZGUgam91cm5hbCBtdXRleC4gQ2FsbCB0aGVzZSBmdW5jdGlvbnMgd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKIyAtLS0tIHRoZSByZWdpc3RyeSBhbmQgdGhlIG11dGV4OiBob3N0cnVuJ3MgaGVscGVycyAod2lubW9kL2hvc3RydW4vc3JjL2xpYi50eHQpIHdpdGggdGhpcyBtb2R1bGUncyByb290LCB1bmRlciB0b2RheSdzIG5hbWVzIC0tLS0KZnVuY3Rpb24gR2V0LU9wUmVnaXN0cnlCYXNlIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkJhc2UpIH0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5IHsgSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkgJ0h5cGVyVicgQCgnT3BzJywgJ1RvbWJzdG9uZXMnLCAnSG9sZCcpIH0KZnVuY3Rpb24gT3Blbi1PcEtleShbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgeyByZXR1cm4gKE9wZW4tSG9zdFJ1bktleSAnSHlwZXJWJyAkZm5fU3ViICRmbl9Xcml0ZSkgfQpmdW5jdGlvbiBUZXN0LU9wU3ViS2V5KFtzdHJpbmddJGZuX1N1YikgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blN1YktleSAnSHlwZXJWJyAkZm5fU3ViKSB9CmZ1bmN0aW9uIE5ldy1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgTmV3LUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YiB9CmZ1bmN0aW9uIFJlbW92ZS1PcFN1YktleShbc3RyaW5nXSRmbl9TdWIpIHsgUmVtb3ZlLUhvc3RSdW5TdWJLZXkgJ0h5cGVyVicgJGZuX1N1YiB9CmZ1bmN0aW9uIEdldC1PcFN1YktleU5hbWVzKFtzdHJpbmddJGZuX1N1YikgeyByZXR1cm4gKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0h5cGVyVicgJGZuX1N1YikgfQpmdW5jdGlvbiBHZXQtT3BWYWx1ZShbc3RyaW5nXSRmbl9TdWIsIFtzdHJpbmddJGZuX05hbWUpIHsgcmV0dXJuIChHZXQtSG9zdFJ1blZhbHVlICdIeXBlclYnICRmbl9TdWIgJGZuX05hbWUpIH0KZnVuY3Rpb24gU2V0LU9wVmFsdWUoW3N0cmluZ10kZm5fU3ViLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0KSB7IFNldC1Ib3N0UnVuVmFsdWUgJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSAkZm5fVGV4dCB9CmZ1bmN0aW9uIFJlYWQtT3BKc29uKFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKFJlYWQtSG9zdFJ1bkpzb24gJ0h5cGVyVicgJGZuX1N1YiAkZm5fTmFtZSkgfQojIEV2ZXJ5IGpvdXJuYWwsIHRvbWJzdG9uZSBhbmQgaG9sZCB3cml0ZXIgaG9sZHMgdGhpcyBtdXRleCB3aGlsZSBpdCByZWFkcyBhbmQgd3JpdGVzLiBSZXR1cm5zIHRoZSBtdXRleDsgVW5sb2NrLU9wSm91cm5hbCBsZXRzIGl0IGdvLgpmdW5jdGlvbiBMb2NrLU9wSm91cm5hbCB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdIeXBlclYnKSB9CmZ1bmN0aW9uIFVubG9jay1PcEpvdXJuYWwoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CgojIC0tLS0gdGhlIGhvc3QgaG9sZCAoY29udHJhY3Qgc2VjdGlvbiAzKTogd3JpdHRlbiBiZWZvcmUgdGhlIGpvdXJuYWwgZW50cnksIHJlYWQgYnkgdGhlIGhvc3QncyBvd24gY2xvY2sgLS0tLQpmdW5jdGlvbiBOZXctSG9zdEhvbGRPYmplY3QoW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fVm0sICRmbl9MaW1pdHMpIHsKICAgICRmbl9ub3cgPSBHZXQtTm93VGV4dAogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIHN0YXJ0ZWRBdCA9ICRmbl9ub3cKICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ub3cKICAgICAgICBzdGFsbGVkTGltaXRTZWNvbmRzID0gKENvbnZlcnRUby1TZWNvbmRzTGltaXQgKEdldC1GaWVsZCAkZm5fTGltaXRzICdzdGFsbGVkTGltaXRTZWNvbmRzJykgMjg4MDApCiAgICAgICAgY2VpbGluZ1NlY29uZHMgPSAoQ29udmVydFRvLVNlY29uZHNMaW1pdCAoR2V0LUZpZWxkICRmbl9MaW1pdHMgJ2NlaWxpbmdTZWNvbmRzJykgNjA0ODAwKQogICAgICAgIGtpbmQgPSAkZm5fS2luZAogICAgICAgIHZtID0gJGZuX1ZtCiAgICB9Cn0KZnVuY3Rpb24gV3JpdGUtSG9zdEhvbGQoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0hvbGQpIHsKICAgIE5ldy1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKQogICAgU2V0LU9wVmFsdWUgKCdIb2xkXCcgKyAkZm5fT3BJZCkgJ2hvbGQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0hvbGQgLUNvbXByZXNzKQp9CmZ1bmN0aW9uIFJlbW92ZS1Ib3N0SG9sZChbc3RyaW5nXSRmbl9PcElkKSB7IFJlbW92ZS1PcFN1YktleSAoJ0hvbGRcJyArICRmbl9PcElkKSB9CiMgTGl2ZSB3aGVuIGJvdGggYXJlIHRydWUgYnkgdGhlIGhvc3QncyBjbG9jazogdW5kZXIgdGhlIGNlaWxpbmcgc2luY2UgaXQgc3RhcnRlZCwgYW5kIG5vdCBzdGFsbGVkLiBBIGNsb2NrIHRoYXQgd2VudCBiYWNrIGlzIGxpdmUuCiMgQSB2YWx1ZSB0aGF0IGNhbm5vdCBiZSByZWFkIGlzIGxpdmUgdG9vOiBub3QgaG9sZGluZyBpcyB0aGUgb25lIG1pc3Rha2UgdGhhdCBtYXR0ZXJzLgpmdW5jdGlvbiBUZXN0LUhvbGRMaXZlKCRmbl9Ib2xkLCBbZGF0ZXRpbWVdJGZuX05vdykgewogICAgdHJ5IHsKICAgICAgICAkZm5fc3RhcnRlZCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl9Ib2xkLnN0YXJ0ZWRBdAogICAgICAgICRmbl9sYXN0ID0gQ29udmVydFRvLVV0Y1RpbWUgJGZuX0hvbGQubGFzdFByb2dyZXNzQXQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9zdGFydGVkIC1vciAkbnVsbCAtZXEgJGZuX2xhc3QpIHsgcmV0dXJuICR0cnVlIH0KICAgICAgICAkZm5fYWdlID0gKCRmbl9Ob3cgLSAkZm5fc3RhcnRlZCkuVG90YWxTZWNvbmRzCiAgICAgICAgJGZuX2lkbGUgPSAoJGZuX05vdyAtICRmbl9sYXN0KS5Ub3RhbFNlY29uZHMKICAgICAgICByZXR1cm4gKCRmbl9hZ2UgLWx0IFtkb3VibGVdJGZuX0hvbGQuY2VpbGluZ1NlY29uZHMgLWFuZCAkZm5faWRsZSAtbHQgW2RvdWJsZV0kZm5fSG9sZC5zdGFsbGVkTGltaXRTZWNvbmRzKQogICAgfSBjYXRjaCB7IHJldHVybiAkdHJ1ZSB9Cn0KIyBFdmVyeSBob2xkIG9uIHRoaXMgY29tcHV0ZXI6IHtvcElkLCBob2xkLCBsaXZlLCBoYXNFbnRyeX0uCmZ1bmN0aW9uIEdldC1Ib3N0SG9sZHMgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgICRmbl9ub3cgPSBbZGF0ZXRpbWVdOjpVdGNOb3cKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdIb2xkJykpIHsKICAgICAgICAkZm5faG9sZCA9ICRudWxsCiAgICAgICAgJGZuX2xpdmUgPSAkdHJ1ZQogICAgICAgIHRyeSB7ICRmbl9ob2xkID0gUmVhZC1PcEpzb24gKCdIb2xkXCcgKyAkZm5faWQpICdob2xkJyB9IGNhdGNoIHsgJGZuX2hvbGQgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5faG9sZCkgeyAkZm5fbGl2ZSA9IFRlc3QtSG9sZExpdmUgJGZuX2hvbGQgJGZuX25vdyB9CiAgICAgICAgJGZuX3Jvd3MgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9wSWQgPSAkZm5faWQ7IGhvbGQgPSAkZm5faG9sZDsgbGl2ZSA9ICRmbl9saXZlOyBoYXNFbnRyeSA9IChUZXN0LU9wU3ViS2V5ICgnT3BzXCcgKyAkZm5faWQpKSB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQpmdW5jdGlvbiBUZXN0LUhvc3RIb2xkIHsKICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoR2V0LUhvc3RIb2xkcykpIHsgaWYgKCRmbl9oLmxpdmUpIHsgcmV0dXJuICR0cnVlIH0gfQogICAgcmV0dXJuICRmYWxzZQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2YgYSBob2xkLiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBqb3VybmFsIG11dGV4LgpmdW5jdGlvbiBTZXQtSG9zdEhvbGRGaWVsZHMoW3N0cmluZ10kZm5fT3BJZCwgJGZuX0ZpZWxkcykgewogICAgJGZuX2hvbGQgPSBSZWFkLU9wSnNvbiAoJ0hvbGRcJyArICRmbl9PcElkKSAnaG9sZCcKICAgIGlmICgkbnVsbCAtZXEgJGZuX2hvbGQpIHsgcmV0dXJuIH0KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgeyBTZXQtUHJvcCAkZm5faG9sZCAoW3N0cmluZ10kZm5faykgJGZuX0ZpZWxkc1skZm5fa10gfQogICAgV3JpdGUtSG9zdEhvbGQgJGZuX09wSWQgJGZuX2hvbGQKfQoKIyAtLS0tIHRoZSBqb3VybmFsIGVudHJ5IChjb250cmFjdCBzZWN0aW9uIDEpIC0tLS0KZnVuY3Rpb24gUmVhZC1PcEVudHJ5KFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLU9wSnNvbiAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBTYWlkIGJlZm9yZSBldmVyeSB3cml0ZSBvZiB0aGUgam91cm5hbCwgc28gdGhhdCBhIHdyaXRlIHRoYXQgZmFpbHMgaGFsZi13YXkgY291bnRzIGFzICJtYXkgaGF2ZSBzdGFydGVkIi4gQSB2YWx1ZSBvZiB0aGUgYXBwbGljYXRpb24KIyBkb21haW4sIGFzIHRoZSBsaWIncyB2YXJpYWJsZXMgYXJlIHJlbmFtZWQgYW5kIGEgYm9keSdzIHNjb3BlIGlzIG5vdCBzaGFyZWQuCmZ1bmN0aW9uIFNldC1IdlN0YXJ0ZWQgeyBbU3lzdGVtLkFwcERvbWFpbl06OkN1cnJlbnREb21haW4uU2V0RGF0YSgnRWFzeVJNTS5IdlN0YXJ0ZWQnLCAkdHJ1ZSkgfQojIFdyaXRlcyB0aGUgZW50cnk6IHJldmlzaW9uIHBsdXMgb25lLCB0aGUgYm9vdCB0aW1lIGFuZCB0aGUgdGltZSBvZiB0aGUgd3JpdGUsIGZsdXNoZWQuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGpvdXJuYWwgbXV0ZXguCmZ1bmN0aW9uIFdyaXRlLU9wRW50cnkoJGZuX0UpIHsKICAgIFNldC1IdlN0YXJ0ZWQKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdJGZuX0UucmV2aXNpb24gKyAxKQogICAgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkKICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl90ZXh0ID0gQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTIKICAgIGlmICgkZm5fdGV4dC5MZW5ndGggLWd0IDI2MjE0NCkgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAnVGhlIHJlY29yZCBvZiB0aGlzIG9wZXJhdGlvbiBpcyB0b28gbGFyZ2UuJyB9CiAgICBTZXQtT3BWYWx1ZSAoJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkKSAnZW50cnknICRmbl90ZXh0CiAgICByZXR1cm4gJGZuX0UKfQpmdW5jdGlvbiBOZXctT3BTdGVwT2JqZWN0KFtpbnRdJGZuX0luZGV4LCAkZm5fRGVmKSB7CiAgICAkZm5fb25GYWlsID0gJ2ludGVycnVwdCcKICAgIGlmIChbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAnb25GYWlsJykgLWVxICdlbmQnKSB7ICRmbl9vbkZhaWwgPSAnZW5kJyB9CiAgICAkZm5fcm9sbGJhY2sgPSAkbnVsbAogICAgaWYgKFtzdHJpbmddKEdldC1GaWVsZCAkZm5fRGVmICdyb2xsYmFjaycpIC1uZSAnJykgeyAkZm5fcm9sbGJhY2sgPSBbc3RyaW5nXShHZXQtRmllbGQgJGZuX0RlZiAncm9sbGJhY2snKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgaW5kZXggPSAkZm5fSW5kZXgKICAgICAgICBuYW1lID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ25hbWUnKQogICAgICAgIHRpdGxlID0gW3N0cmluZ10oR2V0LUZpZWxkICRmbl9EZWYgJ3RpdGxlJykKICAgICAgICBzdGF0ZSA9ICdwZW5kaW5nJwogICAgICAgIHdyaXRpbmcgPSAoKEdldC1GaWVsZCAkZm5fRGVmICd3cml0aW5nJykgLWVxICR0cnVlKQogICAgICAgIGF0b21pYyA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F0b21pYycpIC1lcSAkdHJ1ZSkKICAgICAgICBhd2FpdCA9ICgoR2V0LUZpZWxkICRmbl9EZWYgJ2F3YWl0JykgLWVxICR0cnVlKQogICAgICAgIG9uRmFpbCA9ICRmbl9vbkZhaWwKICAgICAgICByb2xsYmFjayA9ICRmbl9yb2xsYmFjawogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBqb2JLaW5kID0gJG51bGwKICAgICAgICBzdGFydGluZ0F0ID0gJG51bGwKICAgICAgICBzdGFydGVkQXQgPSAkbnVsbAogICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgIHBlcmNlbnQgPSAwCiAgICAgICAgcHJvZ3Jlc3MgPSAkbnVsbAogICAgICAgIGpvYiA9ICRudWxsCiAgICAgICAgd29yayA9ICRudWxsCiAgICAgICAgYXR0ZW1wdCA9IDEKICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgb3V0cHV0cyA9IEAoKQogICAgfQp9CiMgQ3JlYXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnkgZm9yIG9uZSBvcGVyYXRpb24sIHVuZGVyIHRoZSBqb3VybmFsIG11dGV4LiB7Y3JlYXRlZCwgZW50cnl9OiBjcmVhdGVkIGlzIGZhbHNlIHdoZW4gdGhlCiMgb3BlcmF0aW9uIElEIGlzIGFscmVhZHkgdGhlcmUgKGFuIGVudHJ5IG9yIGEgdG9tYnN0b25lKSwgYW5kIG5vdGhpbmcgaXMgY2hhbmdlZCB0aGVuLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mCiMge25hbWUsIHRpdGxlLCB3cml0aW5nLCBhdG9taWMsIG9uRmFpbCwgcm9sbGJhY2t9OyAkZm5fTGltaXRzIGlzIHRoZSBzZXJ2ZXIncyBfaG9sZCAoe3N0YWxsZWRMaW1pdFNlY29uZHMsIGNlaWxpbmdTZWNvbmRzfSkgb3IgJG51bGwuCmZ1bmN0aW9uIE5ldy1PcEpvdXJuYWwoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fQWN0aW9uLCBbc3RyaW5nXSRmbl9WbUlkLCBbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmdbXV0kZm5fUGFydHMsICRmbl9QYXJhbXMsICRmbl9TdGVwcywgW3N0cmluZ10kZm5fU3RlcHNTaGEsIFtzdHJpbmddJGZuX1J1blNoYSwgJGZuX0xpbWl0cywgW3N0cmluZ10kZm5fU2FmZVRleHQpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgIEluaXRpYWxpemUtT3BSZWdpc3RyeQogICAgICAgICMgQW4gZW50cnkgdGhhdCBpcyB0aGVyZSBhbHJlYWR5IGNvdW50cyB0b286IHNvbWV0aGluZyB3YXMgc3RhcnRlZCB1bmRlciB0aGlzIElELgogICAgICAgIFNldC1IdlN0YXJ0ZWQKICAgICAgICBpZiAoKFRlc3QtT3BTdWJLZXkgKCdPcHNcJyArICRmbl9PcElkKSkgLW9yIChUZXN0LU9wU3ViS2V5ICgnVG9tYnN0b25lc1wnICsgJGZuX09wSWQpKSkgewogICAgICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNyZWF0ZWQgPSAkZmFsc2U7IGVudHJ5ID0gKFJlYWQtT3BFbnRyeSAkZm5fT3BJZCkgfQogICAgICAgIH0KICAgICAgICAkZm5faG9sZCA9IE5ldy1Ib3N0SG9sZE9iamVjdCAkZm5fS2luZCAkZm5fVm1OYW1lICRmbl9MaW1pdHMKICAgICAgICBXcml0ZS1Ib3N0SG9sZCAkZm5fT3BJZCAkZm5faG9sZAogICAgICAgICRmbl9saXN0ID0gQCgpCiAgICAgICAgJGZuX2kgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX2QgaW4gQCgkZm5fU3RlcHMpKSB7ICRmbl9saXN0ICs9IChOZXctT3BTdGVwT2JqZWN0ICRmbl9pICRmbl9kKTsgJGZuX2krKyB9CiAgICAgICAgJGZuX25vdyA9IEdldC1Ob3dUZXh0CiAgICAgICAgJGZuX2UgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICAgICAgam91cm5hbFZlcnNpb24gPSAxCiAgICAgICAgICAgIHJ1bm5lckpvdXJuYWxWZXJzaW9uID0gMQogICAgICAgICAgICBvcElkID0gJGZuX09wSWQKICAgICAgICAgICAga2luZCA9ICRmbl9LaW5kCiAgICAgICAgICAgIGFjdGlvbiA9ICRmbl9BY3Rpb24KICAgICAgICAgICAgdm1JZCA9ICQoaWYgKCRmbl9WbUlkIC1lcSAnJykgeyAkbnVsbCB9IGVsc2UgeyAkZm5fVm1JZCB9KQogICAgICAgICAgICB2bU5hbWUgPSAkKGlmICgkZm5fVm1OYW1lIC1lcSAnJykgeyAkbnVsbCB9IGVsc2UgeyAkZm5fVm1OYW1lIH0pCiAgICAgICAgICAgIGhvc3ROYW1lID0gW0Vudmlyb25tZW50XTo6TWFjaGluZU5hbWUKICAgICAgICAgICAgcGFydHMgPSBAKCRmbl9QYXJ0cykKICAgICAgICAgICAgcGFyYW1zID0gJGZuX1BhcmFtcwogICAgICAgICAgICBzdGF0ZSA9ICdzdGFydGluZycKICAgICAgICAgICAgZGlyZWN0aW9uID0gJ2ZvcndhcmQnCiAgICAgICAgICAgIHNhZmVTdGF0ZSA9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gKCRmbl9LaW5kICsgJy5zdGFydCcpOyB0ZXh0ID0gJGZuX1NhZmVUZXh0IH0KICAgICAgICAgICAgZXBvY2ggPSAxCiAgICAgICAgICAgIHJldmlzaW9uID0gMAogICAgICAgICAgICBib290VGltZSA9ICRudWxsCiAgICAgICAgICAgIHN0ZXBzU2hhID0gJGZuX1N0ZXBzU2hhCiAgICAgICAgICAgIGh2cnVuU2hhID0gJGZuX1J1blNoYQogICAgICAgICAgICBjcmVhdGVkQXQgPSAkZm5fbm93CiAgICAgICAgICAgIGFja0F0ID0gJG51bGwKICAgICAgICAgICAgc3RhcnRlZEF0ID0gJG51bGwKICAgICAgICAgICAgdXBkYXRlZEF0ID0gJGZuX25vdwogICAgICAgICAgICBsYXN0UHJvZ3Jlc3NBdCA9ICRmbl9ob2xkLmxhc3RQcm9ncmVzc0F0CiAgICAgICAgICAgIGVuZGVkQXQgPSAkbnVsbAogICAgICAgICAgICBwZXJjZW50ID0gMAogICAgICAgICAgICBzdGVwcyA9IEAoJGZuX2xpc3QpCiAgICAgICAgICAgIG91dHB1dHMgPSBAKCkKICAgICAgICAgICAgY2xvc2VkQnkgPSAkbnVsbAogICAgICAgICAgICBlcnJvciA9ICRudWxsCiAgICAgICAgICAgIHJ1bm5lciA9ICRudWxsCiAgICAgICAgfQogICAgICAgIE5ldy1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgJG51bGwgPSBXcml0ZS1PcEVudHJ5ICRmbl9lCiAgICAgICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjcmVhdGVkID0gJHRydWU7IGVudHJ5ID0gKFJlYWQtT3BFbnRyeSAkZm5fT3BJZCkgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLU9wSm91cm5hbCAkZm5fbXggfQp9CiMgQ2hhbmdlcyBmaWVsZHMgb2Ygb25lIHN0ZXAgKGEgaGFzaHRhYmxlIG9mIG5hbWUgYW5kIHZhbHVlKS4gQSBjaGFuZ2Ugb2YgcGVyY2VudCwgcHJvZ3Jlc3Mgb3Igc3RhdGUgaXMgcHJvZ3Jlc3M6IHRoZSBlbnRyeSdzIGxhc3QKIyBwcm9ncmVzcyB0aW1lIG1vdmVzLCBhbmQgdGhlIGNhbGxlciB0aGVuIG1vdmVzIHRoZSBob2xkJ3MgKFNhdmUtT3BFbnRyeSBkb2VzIGJvdGgpLgpmdW5jdGlvbiBTZXQtT3BTdGVwKCRmbl9FLCBbaW50XSRmbl9JbmRleCwgJGZuX0ZpZWxkcykgewogICAgJGZuX3MgPSBAKCRmbl9FLnN0ZXBzKVskZm5fSW5kZXhdCiAgICAkZm5fcHJvZ3Jlc3MgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoJGZuX0ZpZWxkcy5LZXlzKSkgewogICAgICAgICRmbl9uYW1lID0gW3N0cmluZ10kZm5fawogICAgICAgICMgQSBqb2IncyBvd24gcGVyY2VudGFnZSBjYW4gZmFsbCBiZXR3ZWVuIHR3byByZWFkcyAoMjAsIDc2LCA0MCB3YXMgc2VlbiBvbiBhIHNhdmUpOyBhIHN0ZXAncyBuZXZlciBkb2VzIHdoaWxlIGl0IHJ1bnMuIEEgY2hhbmdlCiAgICAgICAgIyB0aGF0IGFsc28gc2V0cyB0aGUgc3RlcCdzIHN0YXRlIChhIHN0YXJ0LCBhIHJlc3RhcnQgb2YgdGhlIHN0ZXApIG1heSBzZXQgYW55IHZhbHVlLgogICAgICAgIGlmICgkZm5fbmFtZSAtZXEgJ3BlcmNlbnQnIC1hbmQgQCgkZm5fRmllbGRzLktleXMpIC1ub3Rjb250YWlucyAnc3RhdGUnKSB7CiAgICAgICAgICAgICRmbl9vbGQgPSBHZXQtUHJvcCAkZm5fcyAncGVyY2VudCcKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fb2xkIC1hbmQgW2ludF0kZm5fRmllbGRzWyRmbl9rXSAtbHQgW2ludF0kZm5fb2xkKSB7IGNvbnRpbnVlIH0KICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9uYW1lIC1lcSAncGVyY2VudCcgLW9yICRmbl9uYW1lIC1lcSAncHJvZ3Jlc3MnIC1vciAkZm5fbmFtZSAtZXEgJ3N0YXRlJykgewogICAgICAgICAgICBpZiAoKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAoR2V0LVByb3AgJGZuX3MgJGZuX25hbWUpIC1Db21wcmVzcyAtRGVwdGggNCkgLW5lIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0ZpZWxkc1skZm5fa10gLUNvbXByZXNzIC1EZXB0aCA0KSkgeyAkZm5fcHJvZ3Jlc3MgPSAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIFNldC1Qcm9wICRmbl9zICRmbl9uYW1lICRmbl9GaWVsZHNbJGZuX2tdCiAgICB9CiAgICBpZiAoJGZuX3Byb2dyZXNzKSB7IFNldC1Qcm9wICRmbl9FICdsYXN0UHJvZ3Jlc3NBdCcgKEdldC1Ob3dUZXh0KSB9CiAgICByZXR1cm4gJGZuX3Byb2dyZXNzCn0KIyBBbiBvdXRwdXQgaXMgd3JpdHRlbiBiZWZvcmUgdGhlIHN0ZXAgdGhhdCBtYWtlcyBpdCBydW5zIChzdGF0ZSBwbGFubmVkKSBhbmQgc2V0IHRvIGV4aXN0cyBvbmNlIHRoZSBlZmZlY3QgaXMgc2Vlbi4KZnVuY3Rpb24gQWRkLU9wT3V0cHV0KCRmbl9FLCBbc3RyaW5nXSRmbl9LaW5kLCBbc3RyaW5nXSRmbl9WYWx1ZSwgW2ludF0kZm5fU3RlcCwgW2Jvb2xdJGZuX0NhbmRpZGF0ZSwgJGZuX1NpemUpIHsKICAgICRmbl9pbmRleCA9IEAoJGZuX0Uub3V0cHV0cykuQ291bnQKICAgICRmbl9vID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGluZGV4ID0gJGZuX2luZGV4OyBraW5kID0gJGZuX0tpbmQ7IHZhbHVlID0gJGZuX1ZhbHVlOyBzdGVwID0gJGZuX1N0ZXA7IHN0YXRlID0gJ3BsYW5uZWQnOyBsZWZ0b3ZlckNhbmRpZGF0ZSA9ICRmbl9DYW5kaWRhdGU7IHNpemUgPSAkZm5fU2l6ZSB9CiAgICBTZXQtUHJvcCAkZm5fRSAnb3V0cHV0cycgQChAKCRmbl9FLm91dHB1dHMpICsgJGZuX28pCiAgICAkZm5fcyA9IEAoJGZuX0Uuc3RlcHMpWyRmbl9TdGVwXQogICAgU2V0LVByb3AgJGZuX3MgJ291dHB1dHMnIEAoQCgkZm5fcy5vdXRwdXRzKSArICRmbl9pbmRleCkKICAgIHJldHVybiAkZm5faW5kZXgKfQojIFdyaXRlcyB0aGUgZW50cnkgdW5kZXIgdGhlIG11dGV4IGFuZCwgd2hlbiBwcm9ncmVzcyB3YXMgbWFkZSwgbW92ZXMgdGhlIGhvbGQncyBwcm9ncmVzcyB0aW1lIHRvIHRoZSBlbnRyeSdzLiBSZXR1cm5zIHRoZSBlbnRyeS4KZnVuY3Rpb24gU2F2ZS1PcEVudHJ5KCRmbl9FLCBbYm9vbF0kZm5fUHJvZ3Jlc3MpIHsKICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRudWxsID0gV3JpdGUtT3BFbnRyeSAkZm5fRQogICAgICAgIGlmICgkZm5fUHJvZ3Jlc3MgLWFuZCAoVGVzdC1PcFN1YktleSAoJ0hvbGRcJyArIFtzdHJpbmddJGZuX0Uub3BJZCkpKSB7IFNldC1Ib3N0SG9sZEZpZWxkcyAoW3N0cmluZ10kZm5fRS5vcElkKSBAeyBsYXN0UHJvZ3Jlc3NBdCA9IFtzdHJpbmddJGZuX0UubGFzdFByb2dyZXNzQXQgfSB9CiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX0UKfQojIC0tLS0gdGhlIGZvbGRlcnMgYSBtYWNoaW5lIGxlYXZlcyBlbXB0eSAob25seSBSZW1vdmUtRm9sZGVySWZFbXB0eSByZW1vdmVzIG9uZSwgYW5kIGl0IG5ldmVyIHRha2VzIGEgZm9sZGVyIHRoYXQgaG9sZHMgYW55dGhpbmcpIC0tLS0KIyBUaGUgZm9sZGVycyBIeXBlci1WIG1ha2VzIGluc2lkZSBhIG1hY2hpbmUncyBmb2xkZXIuIEEgbW92ZSBsZWF2ZXMgIlVuZG9Mb2cgQ29uZmlndXJhdGlvbiIgYmVoaW5kLCBlbXB0eS4KZnVuY3Rpb24gR2V0LVZtU3ViRm9sZGVyTmFtZXMgeyByZXR1cm4gQCgnVmlydHVhbCBNYWNoaW5lcycsICdTbmFwc2hvdHMnLCAnVmlydHVhbCBIYXJkIERpc2tzJywgJ1VuZG9Mb2cgQ29uZmlndXJhdGlvbicsICdQbGFubmVkIFZpcnR1YWwgTWFjaGluZXMnKSB9CgojIEEgZm9sZGVyIGdvZXMgb25seSB3aGVuIGl0IGlzIGVtcHR5LCBpcyBub3QgYSBkcml2ZSByb290IG9yIGEgZGVmYXVsdCBmb2xkZXIgb2YgdGhlIGhvc3QsIGFuZCBwYXNzZXMgdGhlIHBhdGggcnVsZXMuCmZ1bmN0aW9uIFJlbW92ZS1FbXB0eUZvbGRlcihbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fRm9sZGVyKSAtb3IgJGZuX0ZvbGRlci5UcmltRW5kKCdcJykuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX0RlZmF1bHRzKSB7IGlmICgkZm5fZCAtYW5kICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkVxdWFscygkZm5fZC5UcmltRW5kKCdcJyksICdPcmRpbmFsSWdub3JlQ2FzZScpKSB7IHJldHVybiAkZmFsc2UgfSB9CiAgICByZXR1cm4gKFJlbW92ZS1Gb2xkZXJJZkVtcHR5ICRmbl9Gb2xkZXIpCn0KCiMgQSBmb2xkZXIgYW5kIHRoZSBmb2xkZXJzIGluIGl0LCBkZWVwZXN0IGZpcnN0LCBlYWNoIG9ubHkgd2hlbiBpdCBob2xkcyBub3RoaW5nLiBOZXZlciB0aHJvdWdoIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUVtcHR5VHJlZShbc3RyaW5nXSRmbl9Gb2xkZXIsIFtpbnRdJGZuX0RlcHRoKSB7CiAgICBpZiAoJGZuX0RlcHRoIC1ndCA0IC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9Gb2xkZXIgLVBhdGhUeXBlIENvbnRhaW5lcikgLW9yIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fRm9sZGVyKSkgeyByZXR1cm4gfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpHZXREaXJlY3RvcmllcygkZm5fRm9sZGVyKSkgeyBSZW1vdmUtRW1wdHlUcmVlICRmbl9kICgkZm5fRGVwdGggKyAxKSB9CiAgICBbdm9pZF0oUmVtb3ZlLUZvbGRlcklmRW1wdHkgJGZuX0ZvbGRlcikKfQoKIyBUaGUgZm9sZGVycyB0aGlzIGhvc3QncyByZWNvcmRzLCBhbmQgdGhlIHRvbWJzdG9uZXMgb2YgaXRzIG9sZCBvbmVzLCBrbm93IGFzIHRoaXMgdmlydHVhbCBtYWNoaW5lJ3Mgb3duIChHZXQtT3BGb2xkZXJzKS4KZnVuY3Rpb24gR2V0LVZtS25vd25Gb2xkZXJzKFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9mb3VuZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LU9wU3ViS2V5TmFtZXMgJ09wcycpKSB7CiAgICAgICAgJGZuX2UgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9pZCB9IGNhdGNoIHsgJGZuX2UgPSAkbnVsbCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kIChbc3RyaW5nXSRmbl9lLnZtSWQgLWVxICRmbl9WbUlkIC1vciAoR2V0LUltcG9ydGVkVm1JZCAkZm5fZSkgLWVxICRmbl9WbUlkKSkgeyAkZm5fZm91bmQgKz0gQChHZXQtT3BGb2xkZXJzICRmbl9lKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVG9tYnN0b25lcycpKSB7CiAgICAgICAgJGZuX3QgPSAkbnVsbAogICAgICAgIHRyeSB7ICRmbl90ID0gUmVhZC1PcEpzb24gKCdUb21ic3RvbmVzXCcgKyAkZm5faWQpICd0b21ic3RvbmUnIH0gY2F0Y2ggeyAkZm5fdCA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lICRmbl90IC1hbmQgKFtzdHJpbmddKEdldC1Qcm9wICRmbl90ICd2bUlkJykgLWVxICRmbl9WbUlkIC1vciBbc3RyaW5nXShHZXQtUHJvcCAkZm5fdCAnaW1wb3J0ZWRWbUlkJykgLWVxICRmbl9WbUlkKSkgeyAkZm5fZm91bmQgKz0gQChHZXQtUHJvcCAkZm5fdCAnZm9sZGVycycpIH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9mb3VuZCB8IFdoZXJlLU9iamVjdCB7ICRudWxsIC1uZSAkXyB9KQp9CgojIFdoZXRoZXIgYW4gZW1wdHkgZm9sZGVyIHRoZSBtYWNoaW5lJ3MgZmlsZXMgd2VyZSBpbiBtYXkgZ286IG9ubHkgb25lIEVhc3lSTU0gbWFkZSBmb3IgaXQgKGEgbW92ZSdzIG5ldyBmb2xkZXIpIG9yIG9uZSB3aXRoCiMgdGhlIG1hY2hpbmUncyBuYW1lLCBhbmQgbmV2ZXIgYSBkcml2ZSByb290LCBhIGRlZmF1bHQgZm9sZGVyIG9mIHRoZSBob3N0IG9yIGEgZm9sZGVyIGFib3ZlIG9uZS4gQSBmb2xkZXIgc29tZW9uZSBjaG9zZQojIHRoYXQgaGVsZCB0aGlzIG1hY2hpbmUncyBmaWxlcyBhbmQgbm93IGhvbGRzIG5vdGhpbmcgc3RheXM6IGl0IG1heSBiZSB3aGVyZSBvdGhlcnMgZ28gbmV4dC4KZnVuY3Rpb24gVGVzdC1WbU93bkZvbGRlcihbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1ZtTmFtZSwgW2Jvb2xdJGZuX01hZGUsIFtzdHJpbmdbXV0kZm5fRGVmYXVsdHMpIHsKICAgICRmbl9kaXIgPSAkZm5fRm9sZGVyLlRyaW1FbmQoJ1wnKQogICAgaWYgKCRmbl9kaXIuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAkZmFsc2UgfQogICAgZm9yZWFjaCAoJGZuX2QgaW4gJGZuX0RlZmF1bHRzKSB7IGlmICgkZm5fZCAtYW5kICgkZm5fZC5UcmltRW5kKCdcJykgKyAnXCcpLlN0YXJ0c1dpdGgoJGZuX2RpciArICdcJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICRmYWxzZSB9IH0KICAgIHJldHVybiAoJGZuX01hZGUgLW9yICgkZm5fVm1OYW1lIC1uZSAnJyAtYW5kIFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAkZm5fVm1OYW1lKSkKfQoKIyBSZW1vdmVzIHRoZSBmb2xkZXJzIG9mIGEgbWFjaGluZSB0aGF0IGFyZSBsZWZ0IGVtcHR5IG9uY2UgaXQsIG9yIGl0cyBmaWxlcywgYXJlIGdvbmUuIFR3byBraW5kcywgYm90aCB0aGUgbWFjaGluZSdzIG93bjoKIyAgICogdGhlIGZvbGRlcnMgbmFtZWQgYnkgaXRzIElEIHRoYXQgSHlwZXItViBtYWtlcyAoYSByZXBsaWNhJ3MgIkh5cGVyLVYgUmVwbGljYVxWaXJ0dWFsIGhhcmQgZGlza3NcPElEPiIgYW5kIGl0cyBsaWtlKSwKIyAgICAgYmVsb3cgdGhlIG1hY2hpbmUncyBvd24gZm9sZGVycywgdGhlIGhvc3QncyBkZWZhdWx0IGZvbGRlcnMgYW5kIHRoZSBmb2xkZXJzIGl0cyBmaWxlcyB3ZXJlIGluOwojICAgKiB0aGUgZm9sZGVycyBpdHMgZmlsZXMgd2VyZSBpbjogb25lIGEgbW92ZSBtYWRlIG9yIGEgcmVjb3JkIG5hbWVzLCBvciBvbmUgd2l0aCB0aGUgbWFjaGluZSdzIG5hbWUuCiMgJGZuX0ZpbGVzIGFyZSBmaWxlcyBvZiB0aGUgbWFjaGluZSB0aGF0IHdlcmUgZGVsZXRlZCBvciBsZWZ0IGJlaGluZCwgJGZuX1Jvb3RzIGl0cyBmb2xkZXJzIGFzIEh5cGVyLVYgaGFkIHRoZW0uCmZ1bmN0aW9uIFJlbW92ZS1WbUVtcHR5Rm9sZGVycyhbc3RyaW5nXSRmbl9WbU5hbWUsIFtzdHJpbmddJGZuX1ZtSWQsICRmbl9GaWxlcywgW3N0cmluZ1tdXSRmbl9Sb290cywgW3N0cmluZ1tdXSRmbl9EZWZhdWx0cykgewogICAgJGZuX2J5SWQgPSBOZXctT2JqZWN0IFN5c3RlbS5Db2xsZWN0aW9ucy5BcnJheUxpc3QKICAgIGlmICgkZm5fVm1JZCAtbmUgJycpIHsKICAgICAgICAjIEEgZm9sZGVyIG5hbWVkIGJ5IHRoZSBJRCBzaXRzIGluIG9uZSBvZiB0aG9zZSBIeXBlci1WIG1ha2VzOiB0aGUgb25lIGFib3ZlIHRoYXQgaXMgd2hlcmUgaXRzIG90aGVycyBhcmUuCiAgICAgICAgJGZuX2Jhc2VzID0gQChAKCRmbl9Sb290cykgKyBAKCRmbl9EZWZhdWx0cykpCiAgICAgICAgZm9yZWFjaCAoJGZuX2F0IGluIEAoQCgkZm5fUm9vdHMpICsgQCgkZm5fRmlsZXMgfCBXaGVyZS1PYmplY3QgeyAkXyB9IHwgRm9yRWFjaC1PYmplY3QgeyBbU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKFtzdHJpbmddJF8pIH0pIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSkpIHsKICAgICAgICAgICAgJGZuX2RpciA9IChbc3RyaW5nXSRmbl9hdCkuVHJpbUVuZCgnXCcpCiAgICAgICAgICAgIGlmIChbU3lzdGVtLklPLlBhdGhdOjpHZXRGaWxlTmFtZSgkZm5fZGlyKSAtbmUgJGZuX1ZtSWQpIHsgY29udGludWUgfQogICAgICAgICAgICBbdm9pZF0kZm5fYnlJZC5BZGQoJGZuX2RpcikKICAgICAgICAgICAgJGZuX2Jhc2VzICs9IFtzdHJpbmddW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZShbc3RyaW5nXVtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX2RpcikpCiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9iYXNlIGluIEAoJGZuX2Jhc2VzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSB8IFNlbGVjdC1PYmplY3QgLVVuaXF1ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Jvb3QgaW4gQCgkZm5fYmFzZSwgKEpvaW4tUGF0aCAkZm5fYmFzZSAnSHlwZXItViBSZXBsaWNhJykpKSB7CiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5fc3ViIGluIChHZXQtVm1TdWJGb2xkZXJOYW1lcykpIHsgW3ZvaWRdJGZuX2J5SWQuQWRkKChKb2luLVBhdGggKEpvaW4tUGF0aCAkZm5fcm9vdCAkZm5fc3ViKSAkZm5fVm1JZCkpIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9mb3VuZCA9IEB7fQogICAgZm9yZWFjaCAoJGZuX2sgaW4gQChHZXQtVm1Lbm93bkZvbGRlcnMgJGZuX1ZtSWQpKSB7CiAgICAgICAgJGZuX2RpciA9IChbc3RyaW5nXSRmbl9rLnBhdGgpLlRyaW1FbmQoJ1wnKQogICAgICAgIGlmICgkZm5fZGlyIC1uZSAnJykgeyAkZm5fZm91bmRbJGZuX2Rpcl0gPSAoJGZuX2ZvdW5kWyRmbl9kaXJdIC1lcSAkdHJ1ZSAtb3IgJGZuX2subWFkZSAtZXEgJHRydWUpIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZpbGVzIHwgV2hlcmUtT2JqZWN0IHsgJF8gfSkpIHsKICAgICAgICAkZm5fZGlyID0gW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKFtzdHJpbmddJGZuX2YpCiAgICAgICAgaWYgKCRmbl9WbUlkIC1uZSAnJyAtYW5kIFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAkZm5fVm1JZCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAnVmlydHVhbCBIYXJkIERpc2tzJykgeyAkZm5fZGlyID0gW3N0cmluZ11bU3lzdGVtLklPLlBhdGhdOjpHZXREaXJlY3RvcnlOYW1lKCRmbl9kaXIpIH0KICAgICAgICBpZiAoJGZuX1ZtTmFtZSAtbmUgJycgLWFuZCAkZm5fZGlyIC1uZSAnJyAtYW5kIFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lKCRmbl9kaXIpIC1lcSAkZm5fVm1OYW1lIC1hbmQgLW5vdCAkZm5fZm91bmQuQ29udGFpbnNLZXkoJGZuX2RpcikpIHsgJGZuX2ZvdW5kWyRmbl9kaXJdID0gJGZhbHNlIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9kaXIgaW4gJGZuX2J5SWQpIHsgUmVtb3ZlLUVtcHR5VHJlZSAkZm5fZGlyIDAgfQogICAgZm9yZWFjaCAoJGZuX2RpciBpbiBAKCRmbl9mb3VuZC5LZXlzIHwgU29ydC1PYmplY3QgLVByb3BlcnR5IExlbmd0aCAtRGVzY2VuZGluZykpIHsKICAgICAgICBpZiAoLW5vdCAoVGVzdC1WbU93bkZvbGRlciAkZm5fZGlyICRmbl9WbU5hbWUgJGZuX2ZvdW5kWyRmbl9kaXJdICRmbl9EZWZhdWx0cykpIHsgY29udGludWUgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zdWIgaW4gKEdldC1WbVN1YkZvbGRlck5hbWVzKSkgeyBbdm9pZF0oUmVtb3ZlLUVtcHR5Rm9sZGVyIChKb2luLVBhdGggJGZuX2RpciAkZm5fc3ViKSAkZm5fRGVmYXVsdHMpIH0KICAgICAgICBbdm9pZF0oUmVtb3ZlLUVtcHR5Rm9sZGVyICRmbl9kaXIgJGZuX0RlZmF1bHRzKQogICAgfQp9CgojIFRoZSBmb2xkZXJzIGEgcmVjb3JkIGtub3dzIGFzIGl0cyB2aXJ0dWFsIG1hY2hpbmUncyBvd246IG9uZSBpdCBtYWRlIGZvciB0aGUgbWFjaGluZSdzIGZpbGVzIChtYWRlKSwgYW5kIHRoZSBvbmVzIHRoZQojIG1hY2hpbmUgd2FzIG1vdmVkIG9yIGNvcGllZCBmcm9tIG9yIHRvLgpmdW5jdGlvbiBHZXQtT3BGb2xkZXJzKCRmbl9FKSB7CiAgICAkZm5fZm91bmQgPSBAKCkKICAgICRmbl9tb3ZlcyA9IEAoJ3N0b3JhZ2VfbW92ZScsICdtaWdyYXRlX3NlbmQnLCAnbWlncmF0ZV9yZWNlaXZlJywgJ2ltcG9ydF9jb3B5JykKICAgIGZvcmVhY2ggKCRmbl9vIGluIEAoR2V0LVByb3AgJGZuX0UgJ291dHB1dHMnKSkgewogICAgICAgICRmbl9rID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX28gJ2tpbmQnKQogICAgICAgICMgQSBmb2xkZXIgbWFkZSBvbiBhIHNoYXJlIGlzIG5vdCBhIGZvbGRlciBvZiB0aGlzIGNvbXB1dGVyOiBubyBsYXRlciBjbGVhbi11cCBoZXJlIGdvZXMgdG8gaXQuCiAgICAgICAgaWYgKCRmbl9rIC1lcSAnbWFkZUZvbGRlcicpIHsgaWYgKC1ub3QgKFtzdHJpbmddJGZuX28udmFsdWUpLlN0YXJ0c1dpdGgoJ1xcJykpIHsgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBwYXRoID0gW3N0cmluZ10kZm5fby52YWx1ZTsgbWFkZSA9ICR0cnVlIH0gfSB9CiAgICAgICAgZWxzZWlmICgkZm5fayAtZXEgJ2ZvbGRlcicgLWFuZCAkZm5fbW92ZXMgLWNvbnRhaW5zIFtzdHJpbmddJGZuX0Uua2luZCkgeyAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IHBhdGggPSBbc3RyaW5nXSRmbl9vLnZhbHVlOyBtYWRlID0gJGZhbHNlIH0gfQogICAgfQogICAgcmV0dXJuICRmbl9mb3VuZAp9CmZ1bmN0aW9uIE5ldy1PcFRvbWJzdG9uZSgkZm5fRSkgewogICAgJGZuX3QgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICBvcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAgICAga2luZCA9IFtzdHJpbmddJGZuX0Uua2luZAogICAgICAgIGFjdGlvbiA9IFtzdHJpbmddJGZuX0UuYWN0aW9uCiAgICAgICAgdm1JZCA9ICRmbl9FLnZtSWQKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddJGZuX0Uuc3RhdGUKICAgICAgICBlbmRlZEF0ID0gJGZuX0UuZW5kZWRBdAogICAgICAgIGVwb2NoID0gW2ludF0kZm5fRS5lcG9jaAogICAgICAgIHRvbWJzdG9uZWRBdCA9IChHZXQtTm93VGV4dCkKICAgICAgICBmb2xkZXJzID0gQChHZXQtT3BGb2xkZXJzICRmbl9FKQogICAgfQogICAgIyBBbiBpbXBvcnQga2VlcHMgdGhlIElEIG9mIHRoZSBtYWNoaW5lIGl0IHJlZ2lzdGVyZWQsIGFuZCB3aGF0IGl0IGNvcGllZCB1bmRlciBhbm90aGVyIElELCBzbyBib3RoIGFyZSBrbm93biBhZnRlciB0aGUgcmVjb3JkIGdvZXMuCiAgICAkZm5faWQgPSBHZXQtSW1wb3J0ZWRWbUlkICRmbl9FCiAgICBpZiAoJGZuX2lkIC1uZSAnJykgeyBTZXQtUHJvcCAkZm5fdCAnaW1wb3J0ZWRWbUlkJyAkZm5faWQgfQogICAgJGZuX2NvcHkgPSBHZXQtSW1wb3J0ZWRDb3B5ICRmbl9FCiAgICBpZiAoJG51bGwgLW5lICRmbl9jb3B5IC1hbmQgW3N0cmluZ10kZm5fRS5zdGF0ZSAtZXEgJ3N1Y2NlZWRlZCcpIHsgU2V0LVByb3AgJGZuX3QgJ2ltcG9ydGVkJyAkZm5fY29weSB9CiAgICByZXR1cm4gJGZuX3QKfQoKIyAtLS0tIGEgZm9sZGVyIGEgcmVxdWVzdCBhc2tzIHRvIGhhdmUgbWFkZSAoY3JlYXRlRm9sZGVyKTogb25seSB0aGUgbGV2ZWxzIHRoYXQgYXJlIG1pc3NpbmcsIG5ldmVyIGluIGEgc3lzdGVtIGZvbGRlciBvciB0aHJvdWdoIGEgbGluayAtLS0tCiMgV2h5IGEgZm9sZGVyIG9mIHRoaXMgY29tcHV0ZXIgbWF5IG5vdCBiZSBtYWRlICgnJyB3aGVuIGl0IG1heSkuCmZ1bmN0aW9uIEdldC1OZXdGb2xkZXJSZWFzb24oW3N0cmluZ10kZm5fUGF0aCkgewogICAgaWYgKCRmbl9QYXRoLkxlbmd0aCAtZ3QgMjQ4IC1vciAkZm5fUGF0aCAtbm90bWF0Y2ggJ15bQS1aYS16XTpcXCcpIHsgcmV0dXJuICdBIG5ldyBmb2xkZXIgbXVzdCBiZSBvbiBhIGRpc2sgb2YgdGhpcyBjb21wdXRlciwgYXMgRDpcRXhwb3J0cywgYW5kIG5vdCBsb25nZXIgdGhhbiAyNDggY2hhcmFjdGVycy4nIH0KICAgIGlmICgkZm5fUGF0aC5JbmRleE9mQW55KFtjaGFyW11dQCgnWycsICddJywgJ2AnLCAnKicsICc/JywgJyInLCAnPCcsICc+JywgJ3wnKSkgLWdlIDAgLW9yICRmbl9QYXRoLkluZGV4T2YoJzonLCAyKSAtZ2UgMCkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIGNoYXJhY3RlciB0aGF0IGlzIG5vdCBhbGxvd2VkLicgfQogICAgZm9yZWFjaCAoJGZuX3NlZyBpbiAkZm5fUGF0aC5TdWJzdHJpbmcoMykuU3BsaXQoW2NoYXJbXV1AKCdcJyksIFtTdHJpbmdTcGxpdE9wdGlvbnNdOjpSZW1vdmVFbXB0eUVudHJpZXMpKSB7CiAgICAgICAgaWYgKCRmbl9zZWcgLW1hdGNoICd+WzAtOV0nKSB7IHJldHVybiAnQSBzaG9ydCAoOC4zKSBuYW1lIGlzIG5vdCBhbGxvd2VkIGluIHRoZSBwYXRoLicgfQogICAgICAgIGlmICgkZm5fc2VnLkVuZHNXaXRoKCcuJykgLW9yICRmbl9zZWcuRW5kc1dpdGgoJyAnKSkgeyByZXR1cm4gJ1RoZSBwYXRoIGhhcyBhIHBhcnQgdGhhdCBpcyBub3QgYSBwbGFpbiBuYW1lLicgfQogICAgfQogICAgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpCiAgICBpZiAoJGZuX2Z1bGwuTGVuZ3RoIC1sZSAyKSB7IHJldHVybiAnQSBkcml2ZSByb290IGlzIG5vdCBtYWRlLicgfQogICAgJGZuX2RyaXZlID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICAkZm5fYmxvY2tlZCA9IEAoKCRmbl9kcml2ZSArICdXaW5kb3dzJyksICgkZm5fZHJpdmUgKyAnUHJvZ3JhbSBGaWxlcycpLCAoJGZuX2RyaXZlICsgJ1Byb2dyYW0gRmlsZXMgKHg4NiknKSwgKCRmbl9kcml2ZSArICdQcm9ncmFtRGF0YScpKQogICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnV2luZG93cycsICdQcm9ncmFtRmlsZXMnLCAnUHJvZ3JhbUZpbGVzWDg2JywgJ0NvbW1vbkFwcGxpY2F0aW9uRGF0YScpKSB7ICRmbl9ibG9ja2VkICs9IFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJGZuX24pIH0KICAgIGZvcmVhY2ggKCRmbl9iIGluICRmbl9ibG9ja2VkKSB7CiAgICAgICAgaWYgKCRmbl9iIC1hbmQgKCRmbl9mdWxsLkVxdWFscygkZm5fYiwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2IgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSkgeyByZXR1cm4gJ0EgZm9sZGVyIGlzIG5vdCBtYWRlIGluIFdpbmRvd3MsIFByb2dyYW0gRmlsZXMgb3IgUHJvZ3JhbURhdGEuJyB9CiAgICB9CiAgICBpZiAoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX2Z1bGwpIHsgcmV0dXJuICdUaGUgcGF0aCBnb2VzIHRocm91Z2ggYSBsaW5rIChhIHJlcGFyc2UgcG9pbnQpLCB3aGljaCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIGxldmVscyBvZiBhIGZvbGRlciB0aGF0IGFyZSBub3QgdGhlcmUsIHRoZSBoaWdoZXN0IGZpcnN0LiBBIGxldmVsIHRoYXQgaXMgYSBmaWxlIHJlZnVzZXMuCmZ1bmN0aW9uIEdldC1NaXNzaW5nTGV2ZWxzKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl93YWxrID0gJGZuX1BhdGguVHJpbUVuZCgnXCcpCiAgICAkZm5fbWlzc2luZyA9IEAoKQogICAgd2hpbGUgKC1ub3QgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX3dhbGspIC1hbmQgJGZuX3dhbGsuTGVuZ3RoIC1ndCAyIC1hbmQgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtUGF0aFR5cGUgQ29udGFpbmVyKSkgewogICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl93YWxrKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAnQSBmaWxlIGhhcyB0aGUgbmFtZSBvZiBvbmUgb2YgdGhlIGZvbGRlcnMsIHNvIGl0IGNhbm5vdCBiZSBtYWRlLicgfQogICAgICAgICRmbl9taXNzaW5nID0gQCgkZm5fd2FsaykgKyAkZm5fbWlzc2luZwogICAgICAgICRmbl93YWxrID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RGlyZWN0b3J5TmFtZSgkZm5fd2FsaykKICAgIH0KICAgIHJldHVybiAkZm5fbWlzc2luZwp9CiMgV2hhdCBhIHNjcmlwdCBhc2tzIGJlZm9yZSBpdCBzdGFydHM6IGEgbWlzc2luZyBmb2xkZXIgb2YgdGhpcyBjb21wdXRlciBjYW4gYmUgbWFkZS4gTm90aGluZyBpcyBtYWRlIGhlcmUuCmZ1bmN0aW9uIEFzc2VydC1OZXdGb2xkZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3doeSA9IEdldC1OZXdGb2xkZXJSZWFzb24gJGZuX1BhdGgKICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhdGhfcmVmdXNlZCcgJGZuX3doeSB9CiAgICAkbnVsbCA9IEAoR2V0LU1pc3NpbmdMZXZlbHMgJGZuX1BhdGgpCn0KIyBXcml0ZXMgZG93biB0aGUgZm9sZGVycyAoJGZuX0xldmVscykgYSBzdGVwIGlzIGFib3V0IHRvIG1ha2UsIGVhY2ggb25jZS4KZnVuY3Rpb24gQWRkLU1hZGVGb2xkZXJSZWNvcmRzKCRmbl9FLCBbc3RyaW5nW11dJGZuX0xldmVscywgW2ludF0kZm5fU3RlcCkgewogICAgZm9yZWFjaCAoJGZuX2xldmVsIGluIEAoJGZuX0xldmVscykpIHsKICAgICAgICBpZiAoQCgkZm5fRS5vdXRwdXRzIHwgV2hlcmUtT2JqZWN0IHsgW3N0cmluZ10kXy5raW5kIC1lcSAnbWFkZUZvbGRlcicgLWFuZCBbc3RyaW5nXSRfLnZhbHVlIC1lcSAkZm5fbGV2ZWwgLWFuZCBbc3RyaW5nXSRfLnN0YXRlIC1uZSAnZ29uZScgfSkuQ291bnQgLWVxIDApIHsgJG51bGwgPSBBZGQtT3BPdXRwdXQgJGZuX0UgJ21hZGVGb2xkZXInICRmbl9sZXZlbCAkZm5fU3RlcCAkZmFsc2UgJG51bGwgfQogICAgfQp9CiMgTWFrZXMgYSByZXF1ZXN0ZWQgZm9sZGVyIGxldmVsIGJ5IGxldmVsLiBFdmVyeSBsZXZlbCBpcyB3cml0dGVuIGRvd24gKG1hZGVGb2xkZXIpIGJlZm9yZSBpdCBpcyBtYWRlLCBzbyB0aGF0IGEgUm9sbCBiYWNrIGFuZCBhIGxhdGVyCiMgY2xlYW4tdXAgY2FuIHRha2UgaXQgYXdheSBhZ2FpbiB3aGlsZSBpdCBpcyBlbXB0eS4gQSBzaGFyZSdzIGZvbGRlciBpcyBjaGVja2VkIGJ5IGl0cyBjYWxsZXIsIHdoaWNoIG9wZW5lZCB0aGUgc2hhcmUuCmZ1bmN0aW9uIE5ldy1SZXF1ZXN0ZWRGb2xkZXIoJGZuX0UsIFtzdHJpbmddJGZuX1BhdGgsIFtpbnRdJGZuX1N0ZXApIHsKICAgICRmbl9sb2NhbCA9IC1ub3QgJGZuX1BhdGguU3RhcnRzV2l0aCgnXFwnKQogICAgaWYgKCRmbl9sb2NhbCkgeyAkZm5fd2h5ID0gR2V0LU5ld0ZvbGRlclJlYXNvbiAkZm5fUGF0aDsgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGF0aF9yZWZ1c2VkJyAkZm5fd2h5IH0gfQogICAgJGZuX2xldmVscyA9IEAoR2V0LU1pc3NpbmdMZXZlbHMgJGZuX1BhdGgpCiAgICBpZiAoJGZuX2xldmVscy5Db3VudCAtZXEgMCkgeyByZXR1cm4gfQogICAgQWRkLU1hZGVGb2xkZXJSZWNvcmRzICRmbl9FICRmbl9sZXZlbHMgJGZuX1N0ZXAKICAgICRudWxsID0gU2F2ZS1PcEVudHJ5ICRmbl9FICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX2xldmVsIGluICRmbl9sZXZlbHMpIHsKICAgICAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRmbl9sZXZlbCkKICAgICAgICBpZiAoJGZuX2xvY2FsIC1hbmQgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9sZXZlbCkpIHsgU3RvcC1XaXRoICdwYXRoX3JlZnVzZWQnICdUaGUgcGF0aCBnb2VzIHRocm91Z2ggYSBsaW5rIChhIHJlcGFyc2UgcG9pbnQpLCB3aGljaCBpcyBub3QgYWxsb3dlZC4nIH0KICAgIH0KfQojIFRoZSBmb2xkZXJzIGFuIG9wZXJhdGlvbiBtYWRlIGdvIHdoZW4gaXQgZGlkIG5vdCBzdWNjZWVkLCBlYWNoIG9ubHkgd2hpbGUgaXQgaG9sZHMgbm90aGluZywgZGVlcGVzdCBmaXJzdC4gV2hhdCB3ZW50IGlzIHJlY29yZGVkOiBpdHMKIyBvdXRwdXQsIGFuZCBhIGZvbGRlciBvdXRwdXQgb2YgdGhlIHNhbWUgcGF0aCwgc2F5IGdvbmUuCmZ1bmN0aW9uIFJlbW92ZS1NYWRlRm9sZGVycygkZm5fRSkgewogICAgJGZuX21hZGUgPSBAKEAoJGZuX0Uub3V0cHV0cykgfCBXaGVyZS1PYmplY3QgeyAkbnVsbCAtbmUgJF8gLWFuZCBbc3RyaW5nXSRfLmtpbmQgLWVxICdtYWRlRm9sZGVyJyAtYW5kIFtzdHJpbmddJF8uc3RhdGUgLW5lICdnb25lJyB9KQogICAgZm9yZWFjaCAoJGZuX28gaW4gQCgkZm5fbWFkZSB8IFNvcnQtT2JqZWN0IC1Qcm9wZXJ0eSB7IChbc3RyaW5nXSRfLnZhbHVlKS5MZW5ndGggfSAtRGVzY2VuZGluZykpIHsKICAgICAgICAkZm5fZGlyID0gW3N0cmluZ10kZm5fby52YWx1ZQogICAgICAgICRmbl93ZW50ID0gJGZhbHNlCiAgICAgICAgaWYgKCRmbl9kaXIuU3RhcnRzV2l0aCgnXFwnKSkgewogICAgICAgICAgICAjIEEgc2hhcmUncyBmb2xkZXI6IGEgbGluayBpcyBsZWZ0IGFsb25lLCBhbmQgYSBkZWxldGUgdGhhdCBpcyBub3QgcmVjdXJzaXZlIHRha2VzIG9ubHkgYW4gZW1wdHkgZm9sZGVyLgogICAgICAgICAgICB0cnkgeyBpZiAoKFtpbnRdW1N5c3RlbS5JTy5GaWxlXTo6R2V0QXR0cmlidXRlcygkZm5fZGlyKSAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1lcSAwKSB7IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9kaXIsICRmYWxzZSk7ICRmbl93ZW50ID0gJHRydWUgfSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgfSBlbHNlIHsKICAgICAgICAgICAgJGZuX3dlbnQgPSBSZW1vdmUtRm9sZGVySWZFbXB0eSAkZm5fZGlyCiAgICAgICAgfQogICAgICAgIGlmICgkZm5fd2VudCkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5feCBpbiBAKCRmbl9FLm91dHB1dHMpKSB7IGlmIChAKCdtYWRlRm9sZGVyJywgJ2ZvbGRlcicpIC1jb250YWlucyBbc3RyaW5nXSRmbl94LmtpbmQgLWFuZCBbc3RyaW5nXSRmbl94LnZhbHVlIC1lcSAkZm5fZGlyKSB7IFNldC1Qcm9wICRmbl94ICdzdGF0ZScgJ2dvbmUnIH0gfQogICAgICAgIH0KICAgIH0KfQoKIyAtLS0tIHdoYXQgYW4gaW1wb3J0IHdpdGggYSBuZXcgSUQgbGVhdmVzIG9mIHRoZSBleHBvcnQgaXQgY29waWVkIC0tLS0KIyBUaGUgU0hBLTI1NiBvZiBhIGZpbGUsIHJlYWQgaW4gbGFyZ2UgYmxvY2tzOiBHZXQtRmlsZUhhc2ggcmVhZHMgNCBLQiBhdCBhIHRpbWUsIGFuZCBpbiBhIHJ1bm5lciB0YXNrIHRvb2sgb3ZlciAxNiBtaW51dGVzIGZvciBhIDQgR0IgZGlzawojIG9uIHRoZSBsYWIgaG9zdDsgdGhpcyB0b29rIHVuZGVyIDIgKDIwMjYtMTItMjYpLgpmdW5jdGlvbiBHZXQtVHhTaGEyNTYoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3N0cmVhbSA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkZpbGVTdHJlYW0oJGZuX1BhdGgsIFtTeXN0ZW0uSU8uRmlsZU1vZGVdOjpPcGVuLCBbU3lzdGVtLklPLkZpbGVBY2Nlc3NdOjpSZWFkLCBbU3lzdGVtLklPLkZpbGVTaGFyZV06OlJlYWQsIDQxOTQzMDQsIFtTeXN0ZW0uSU8uRmlsZU9wdGlvbnNdOjpTZXF1ZW50aWFsU2NhbikKICAgIHRyeSB7CiAgICAgICAgJGZuX3NoYSA9IFtTeXN0ZW0uU2VjdXJpdHkuQ3J5cHRvZ3JhcGh5LlNIQTI1Nl06OkNyZWF0ZSgpCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX2Jsb2NrID0gTmV3LU9iamVjdCBieXRlW10gNDE5NDMwNAogICAgICAgICAgICB3aGlsZSAoKCRmbl9uID0gJGZuX3N0cmVhbS5SZWFkKCRmbl9ibG9jaywgMCwgJGZuX2Jsb2NrLkxlbmd0aCkpIC1ndCAwKSB7ICRudWxsID0gJGZuX3NoYS5UcmFuc2Zvcm1CbG9jaygkZm5fYmxvY2ssIDAsICRmbl9uLCAkbnVsbCwgMCkgfQogICAgICAgICAgICAkbnVsbCA9ICRmbl9zaGEuVHJhbnNmb3JtRmluYWxCbG9jaygkZm5fYmxvY2ssIDAsIDApCiAgICAgICAgICAgIHJldHVybiAoW1N5c3RlbS5CaXRDb252ZXJ0ZXJdOjpUb1N0cmluZygkZm5fc2hhLkhhc2gpIC1yZXBsYWNlICctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIH0gZmluYWxseSB7ICRmbl9zaGEuRGlzcG9zZSgpIH0KICAgIH0gZmluYWxseSB7ICRmbl9zdHJlYW0uRGlzcG9zZSgpIH0KfQojIFRoZSBJRCBvZiB0aGUgdmlydHVhbCBtYWNoaW5lIGFuIGltcG9ydCByZWNvcmQgcmVnaXN0ZXJlZCwgb3IgJycuCmZ1bmN0aW9uIEdldC1JbXBvcnRlZFZtSWQoJGZuX0UpIHsKICAgIGlmIChAKCdpbXBvcnQnLCAnaW1wb3J0X2NvcHknKSAtbm90Y29udGFpbnMgW3N0cmluZ10kZm5fRS5raW5kKSB7IHJldHVybiAnJyB9CiAgICBmb3JlYWNoICgkZm5fbyBpbiBAKEdldC1Qcm9wICRmbl9FICdvdXRwdXRzJykpIHsgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9vICdraW5kJykgLWVxICd2bScpIHsgcmV0dXJuIFtzdHJpbmddJGZuX28udmFsdWUgfSB9CiAgICByZXR1cm4gJycKfQojIFdoYXQgYW4gaW1wb3J0IHdpdGggYSBjb3B5IGFuZCBhIG5ldyBJRCBjb3BpZWQgdW5kZXIgdGhlIGV4cG9ydGVkIG1hY2hpbmUncyBJRCwgYXMgaXRzIHJlY29yZCBrZWVwcyBpdDoge3ZtSWQgKHRoZSBuZXcgb25lKSwgbmFtZSwgcm9vdCwKIyBmaWxlc307ICRudWxsIGZvciBhbnl0aGluZyBlbHNlLiBPbmx5IGNvbmZpZ3VyYXRpb24sIGd1ZXN0IHN0YXRlIGFuZCBydW50aW1lIHN0YXRlIGZpbGVzIG9mIHRoZSBleHBvcnQncyBtYW5pZmVzdCBhcmUgaW4gaXQuCmZ1bmN0aW9uIEdldC1JbXBvcnRlZENvcHkoJGZuX0UpIHsKICAgIGlmIChbc3RyaW5nXSRmbl9FLmtpbmQgLW5lICdpbXBvcnRfY29weScgLW9yIFtzdHJpbmddKEdldC1Qcm9wIChHZXQtUHJvcCAkZm5fRSAncGFyYW1zJykgJ21vZGUnKSAtbmUgJ25ld0lkJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2lkID0gR2V0LUltcG9ydGVkVm1JZCAkZm5fRQogICAgJGZuX3Jvb3QgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRS5wYXJhbXMgJ2ZpbmFsJykKICAgIGlmICgkZm5faWQgLWVxICcnIC1vciAkZm5fcm9vdCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9maWxlcyA9IEAoR2V0LVByb3AgJGZuX0UucGFyYW1zICdmaWxlcycgfCBXaGVyZS1PYmplY3QgeyBbc3RyaW5nXShHZXQtUHJvcCAkXyAncGF0aCcpIC1tYXRjaCAnXihWaXJ0dWFsIE1hY2hpbmVzfFNuYXBzaG90cylcXFteXFxdK1wuKHZtY3h8dm1yc3x2bWdzfHZzdnxiaW4pJCcgfSkKICAgIGlmICgkZm5fZmlsZXMuQ291bnQgLWVxIDApIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgdm1JZCA9ICRmbl9pZDsgbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9FLnBhcmFtcyAndm1OYW1lJyk7IHJvb3QgPSAkZm5fcm9vdDsgZmlsZXMgPSAkZm5fZmlsZXMgfQp9CiMgVGhlIGZpbmlzaGVkIGltcG9ydHMgdGhpcyBob3N0IHJlbWVtYmVycywgZnJvbSBpdHMgcmVjb3JkcyBhbmQgZnJvbSB0aGUgdG9tYnN0b25lcyBvZiBvbGQgb25lczoge29wSWQsIGNvcHl9LgpmdW5jdGlvbiBHZXQtSW1wb3J0ZWRDb3BpZXMgewogICAgJGZuX2ZvdW5kID0gQCgpCiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnT3BzJykpIHsKICAgICAgICAkZm5fZSA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX2lkIH0gY2F0Y2ggeyAkZm5fZSA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lIC1vciBbc3RyaW5nXSRmbl9lLnN0YXRlIC1uZSAnc3VjY2VlZGVkJykgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2NvcHkgPSBHZXQtSW1wb3J0ZWRDb3B5ICRmbl9lCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fY29weSkgeyAkZm5fZm91bmQgKz0gW3BzY3VzdG9tb2JqZWN0XUB7IG9wSWQgPSAkZm5faWQ7IGNvcHkgPSAkZm5fY29weSB9IH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUb21ic3RvbmVzJykpIHsKICAgICAgICAkZm5fdCA9ICRudWxsCiAgICAgICAgdHJ5IHsgJGZuX3QgPSBSZWFkLU9wSnNvbiAoJ1RvbWJzdG9uZXNcJyArICRmbl9pZCkgJ3RvbWJzdG9uZScgfSBjYXRjaCB7ICRmbl90ID0gJG51bGwgfQogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3QgLWFuZCAkbnVsbCAtbmUgKEdldC1Qcm9wICRmbl90ICdpbXBvcnRlZCcpKSB7ICRmbl9mb3VuZCArPSBbcHNjdXN0b21vYmplY3RdQHsgb3BJZCA9ICRmbl9pZDsgY29weSA9ICRmbl90LmltcG9ydGVkIH0gfQogICAgfQogICAgcmV0dXJuICRmbl9mb3VuZAp9CiMgV2hpY2ggb2YgdGhvc2UgY29waWVkIGZpbGVzIGFyZSBzdGlsbCB0aGVyZSBhbmQgYXJlIG5vYm9keSdzOiB7aW5kZXgsIHBhdGgsIHNpemV9LiBBIGZpbGUgaXMgb25lIG9ubHkgd2hlbiBpdCBpcyBzdGlsbCB3aGF0IHdhcyBjb3BpZWQKIyAoc2l6ZSBhbmQgU0hBLTI1NiksIGluIHRoZSBmb2xkZXIgdGhlIGltcG9ydCBtYWRlLCBuYW1lZCBieSBhbiBJRCB0aGF0IGlzIG5laXRoZXIgdGhlIG5ldyBtYWNoaW5lJ3Mgbm9yIG9uZSBvZiBpdHMgY2hlY2twb2ludHMnLCBhbmQgbm90CiMgbmFtZWQgYnkgYW55IG9mIGl0cyBzZXR0aW5ncy4gTm90aGluZyBpcyBvbmUgd2hpbGUgYW5vdGhlciBtYWNoaW5lIHVzZXMgdGhlIGZvbGRlciwgb3Igd2hpbGUgSHlwZXItViBjYW5ub3QgYmUgcmVhZC4KZnVuY3Rpb24gR2V0LUltcG9ydFN0cmF5cygkZm5fQ29weSkgewogICAgJGZuX3Jvb3QgPSAoW3N0cmluZ10kZm5fQ29weS5yb290KS5UcmltRW5kKCdcJykKICAgIGlmICgkZm5fcm9vdCAtZXEgJycgLW9yIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3Jvb3QgLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIEAoKSB9CiAgICAkZm5faWQgPSAoW3N0cmluZ10kZm5fQ29weS52bUlkKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICRmbl9rZWVwID0gQHsgJGZuX2lkID0gJHRydWUgfQogICAgJGZuX25hbWVkID0gQHt9CiAgICB0cnkgewogICAgICAgICRmbl9mdSA9IEdldC1WbUZpbGVVc2UgQCgpCiAgICAgICAgJGZuX3RvcCA9ICRmbl9yb290LlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fZnUuUm9vdHMuS2V5cykpIHsKICAgICAgICAgICAgaWYgKCgkZm5fa2V5IC1lcSAkZm5fdG9wIC1vciAkZm5fa2V5LlN0YXJ0c1dpdGgoJGZuX3RvcCArICdcJykpIC1hbmQgW3N0cmluZ10kZm5fZnUuUm9vdHNbJGZuX2tleV0ub3duZXIgLW5lICRmbl9pZCkgeyByZXR1cm4gQCgpIH0KICAgICAgICB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3ZtIGluIEAoSHlwZXItVlxHZXQtVk0gLUVycm9yQWN0aW9uIFN0b3AgfCBXaGVyZS1PYmplY3QgeyAoQ29udmVydFRvLUd1aWRUZXh0ICRfLklkKSAtZXEgJGZuX2lkIH0pKSB7CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoSHlwZXItVlxHZXQtVk1TbmFwc2hvdCAtVk0gJGZuX3ZtIC1FcnJvckFjdGlvbiBTdG9wKSkgeyAkZm5fa2VlcFsoQ29udmVydFRvLUd1aWRUZXh0ICRmbl9zLklkKV0gPSAkdHJ1ZSB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgoW3N0cmluZ10oR2V0LVByb3AgJGZuX3NldCAnVmlydHVhbFN5c3RlbUlkZW50aWZpZXInKSkuVG9Mb3dlckludmFyaWFudCgpIC1uZSAkZm5faWQpIHsgY29udGludWUgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fcHJvcCBpbiAkZm5fc2V0LlBTT2JqZWN0LlByb3BlcnRpZXMpIHsKICAgICAgICAgICAgICAgICRmbl90ZXh0ID0gW3N0cmluZ10kZm5fcHJvcC5WYWx1ZQogICAgICAgICAgICAgICAgaWYgKCRmbl90ZXh0IC1tYXRjaCAnXC4odm1jeHx2bXJzfHZtZ3N8dnN2fGJpbikkJykgeyAkZm5fbmFtZWRbKCRmbl90ZXh0IC1zcGxpdCAnXFwnKVstMV0uVG9Mb3dlckludmFyaWFudCgpXSA9ICR0cnVlIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gQCgpIH0KICAgICRmbl9mb3VuZCA9IEAoKQogICAgJGZuX2luZGV4ID0gLTEKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0NvcHkuZmlsZXMpKSB7CiAgICAgICAgJGZuX2luZGV4KysKICAgICAgICAkZm5fcGFydHMgPSAoW3N0cmluZ10kZm5fZi5wYXRoKS5TcGxpdChbY2hhcltdXUAoJ1wnKSkKICAgICAgICAkZm5fbGVhZiA9IFtzdHJpbmddJGZuX3BhcnRzWyRmbl9wYXJ0cy5Db3VudCAtIDFdCiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKC1ub3QgW2d1aWRdOjpUcnlQYXJzZSgoJGZuX2xlYWYgLXJlcGxhY2UgJ1wuW14uXSokJywgJycpLCBbcmVmXSRmbl9nKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9rZWVwLkNvbnRhaW5zS2V5KCRmbl9nLlRvU3RyaW5nKCkpIC1vciAkZm5fbmFtZWQuQ29udGFpbnNLZXkoJGZuX2xlYWYuVG9Mb3dlckludmFyaWFudCgpKSkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3BhdGggPSBKb2luLVBhdGggJGZuX3Jvb3QgKFtzdHJpbmddJGZuX2YucGF0aCkKICAgICAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgLW9yIChUZXN0LVJlcGFyc2VVbmRlciAkZm5fcGF0aCkgLW9yIChHZXQtUGF0aFJlYXNvbiAkZm5fcGF0aCAkdHJ1ZSkgLW5lICcnKSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fc2l6ZSA9IFtsb25nXShbU3lzdGVtLklPLkZpbGVJbmZvXSRmbl9wYXRoKS5MZW5ndGgKICAgICAgICAgICAgaWYgKCRmbl9zaXplIC1uZSBbbG9uZ10kZm5fZi5zaXplIC1vciAoR2V0LVR4U2hhMjU2ICRmbl9wYXRoKSAtbmUgW3N0cmluZ10kZm5fZi5zaGEyNTYpIHsgY29udGludWUgfQogICAgICAgIH0gY2F0Y2ggeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2ZvdW5kICs9IFtwc2N1c3RvbW9iamVjdF1AeyBpbmRleCA9ICRmbl9pbmRleDsgcGF0aCA9ICRmbl9wYXRoOyBzaXplID0gJGZuX3NpemUgfQogICAgfQogICAgcmV0dXJuICRmbl9mb3VuZAp9CiMgRGVsZXRlcyB3aGF0IEdldC1JbXBvcnRTdHJheXMgbmFtZXMgKGFsbCBvZiBpdCwgb3IgdGhlIG9uZSBhdCAkZm5fT25seSkgYW5kIHJldHVybnMgdGhlIHBhdGhzIHRoYXQgd2VudC4gQSBmaWxlIEh5cGVyLVYgaG9sZHMgb3BlbiBzdGF5cy4KIyBUaGV5IGNhcnJ5IHRoZSBleHBvcnRlZCBtYWNoaW5lJ3MgSUQsIHdoaWNoIHRoZSBzZXJ2ZXIgbWF5IGxpc3QgYXMgcmVnaXN0ZXJlZCBlbHNld2hlcmUsIHNvIFJlbW92ZS1GaWxlU2FmZWx5IHdvdWxkIGtlZXAgZXZlcnkgb25lLgpmdW5jdGlvbiBSZW1vdmUtSW1wb3J0U3RyYXlzKCRmbl9Db3B5LCBbaW50XSRmbl9Pbmx5ID0gLTEpIHsKICAgICRmbl9nb25lID0gQCgpCiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKEdldC1JbXBvcnRTdHJheXMgJGZuX0NvcHkpKSB7CiAgICAgICAgaWYgKCRmbl9Pbmx5IC1nZSAwIC1hbmQgW2ludF0kZm5fcy5pbmRleCAtbmUgJGZuX09ubHkpIHsgY29udGludWUgfQogICAgICAgIHRyeSB7IFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZShbc3RyaW5nXSRmbl9zLnBhdGgpOyAkZm5fZ29uZSArPSBbc3RyaW5nXSRmbl9zLnBhdGggfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgfQogICAgcmV0dXJuICRmbl9nb25lCn0KCiMgLS0tLSBpcyBhIHJlc3RhcnQgb3Igc2h1dGRvd24gY291bnRpbmcgZG93biBvbiB0aGlzIGNvbXB1dGVyIChldmVudCAxMDc0IHNpbmNlIHRoZSBsYXN0IGJvb3QpIC0tLS0KZnVuY3Rpb24gVGVzdC1SZXN0YXJ0UGVuZGluZyB7CiAgICB0cnkgewogICAgICAgICRmbl9ib290ID0gR2V0LUhvc3RCb290VGltZQogICAgICAgICRmbl9ldiA9IEAoR2V0LVdpbkV2ZW50IC1GaWx0ZXJIYXNodGFibGUgQHsgTG9nTmFtZSA9ICdTeXN0ZW0nOyBJZCA9IDEwNzQ7IFN0YXJ0VGltZSA9ICRmbl9ib290IH0gLU1heEV2ZW50cyAxIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKQogICAgICAgIGlmICgkZm5fZXYuQ291bnQgLWVxIDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgIyBXaW5kb3dzIGtlZXBzIG5vIGFib3J0IGV2ZW50IHRoYXQgaXMga25vd24gYnkgbnVtYmVyIGhlcmUsIHNvIGEgcmVxdWVzdCBvZiB0aGUgbGFzdCAxMCBtaW51dGVzIGNvdW50cyBhcyBjb3VudGluZyBkb3duLgogICAgICAgIHJldHVybiAoKFtkYXRldGltZV06OlV0Y05vdyAtICRmbl9ldlswXS5UaW1lQ3JlYXRlZC5Ub1VuaXZlcnNhbFRpbWUoKSkuVG90YWxNaW51dGVzIC1sdCAxMCkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQoKIyAtLS0tIGpvYnM6IGV2ZXJ5IFZNTVMgam9iIGNsYXNzIGlzIHJlYWQgdGhyb3VnaCBDSU1fQ29uY3JldGVKb2IgKE1zdm1fQ29uY3JldGVKb2IsIE1zdm1fU3RvcmFnZUpvYiwgTXN2bV9NaWdyYXRpb25Kb2IgYW5kIHRoZSByZXN0KSAtLS0tCmZ1bmN0aW9uIENvbnZlcnRUby1Kb2JTdGF0ZShbaW50XSRmbl9Db2RlKSB7CiAgICBzd2l0Y2ggKCRmbl9Db2RlKSB7CiAgICAgICAgMiB7IHJldHVybiAnbmV3JyB9CiAgICAgICAgMyB7IHJldHVybiAnc3RhcnRpbmcnIH0KICAgICAgICA0IHsgcmV0dXJuICdydW5uaW5nJyB9CiAgICAgICAgNSB7IHJldHVybiAnc3VzcGVuZGVkJyB9CiAgICAgICAgNiB7IHJldHVybiAnc2h1dHRpbmdfZG93bicgfQogICAgICAgIDcgeyByZXR1cm4gJ2NvbXBsZXRlZCcgfQogICAgICAgIDggeyByZXR1cm4gJ3Rlcm1pbmF0ZWQnIH0KICAgICAgICA5IHsgcmV0dXJuICdraWxsZWQnIH0KICAgICAgICAxMCB7IHJldHVybiAnZXhjZXB0aW9uJyB9CiAgICAgICAgMTEgeyByZXR1cm4gJ3NlcnZpY2UnIH0KICAgIH0KICAgIHJldHVybiAndW5rbm93bicKfQojIFdpbmRvd3MgcmVtb3ZlcyBhIGZpbmlzaGVkIGpvYiBhYm91dCBmaXZlIG1pbnV0ZXMgYWZ0ZXIgaXQgZW5kcyAoVGltZUJlZm9yZVJlbW92YWwgaXMgMDA6MDU6MDAgb24gZXZlcnkgam9iIHNlZW4pLCBzbyB0aGUgaG91cgojIGtlcHQgaGVyZSBpcyBvbmx5IGEgY2VpbGluZzogbm90aGluZyBvbGRlciB0aGFuIHRoYXQgaXMgZXZlciB0aGVyZS4gQSBmaW5pc2hlZCBvcGVyYXRpb24ncyBqb2JzIGFyZSBpbiBpdHMgam91cm5hbCByZWNvcmQuCmZ1bmN0aW9uIEdldC1Kb2JSb3dzIHsKICAgICRmbl9jdXRvZmYgPSAoR2V0LURhdGUpLkFkZEhvdXJzKC0xKQogICAgJGZuX3Jvd3MgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fc3RhdGUgPSBDb252ZXJ0VG8tSm9iU3RhdGUgKFtpbnRdJGZuX2ouSm9iU3RhdGUpCiAgICAgICAgJGZuX2NoYW5nZWQgPSAkZm5fai5UaW1lT2ZMYXN0U3RhdGVDaGFuZ2UKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9jaGFuZ2VkKSB7ICRmbl9jaGFuZ2VkID0gJGZuX2ouU3RhcnRUaW1lIH0KICAgICAgICAkZm5fZW5kZWQgPSAoJGZuX3N0YXRlIC1uZSAnbmV3JyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3N0YXJ0aW5nJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3J1bm5pbmcnIC1hbmQgJGZuX3N0YXRlIC1uZSAnc3VzcGVuZGVkJyAtYW5kICRmbl9zdGF0ZSAtbmUgJ3NodXR0aW5nX2Rvd24nKQogICAgICAgIGlmICgkZm5fZW5kZWQgLWFuZCAoJG51bGwgLWVxICRmbl9jaGFuZ2VkIC1vciAoW2RhdGV0aW1lXSRmbl9jaGFuZ2VkKSAtbHQgJGZuX2N1dG9mZikpIHsgY29udGludWUgfQogICAgICAgICRmbl92bUlkID0gJycKICAgICAgICAkZm5fdm1OYW1lID0gJycKICAgICAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9qIC1Bc3NvY2lhdGlvbiBNc3ZtX0FmZmVjdGVkSm9iRWxlbWVudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9hLkNpbUNsYXNzLkNpbUNsYXNzTmFtZSAtZXEgJ01zdm1fQ29tcHV0ZXJTeXN0ZW0nIC1hbmQgW2d1aWRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl9hLk5hbWUsIFtyZWZdJGZuX2cpKSB7CiAgICAgICAgICAgICAgICAkZm5fdm1JZCA9ICRmbl9nLlRvU3RyaW5nKCkKICAgICAgICAgICAgICAgICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9hLkVsZW1lbnROYW1lCiAgICAgICAgICAgICAgICBicmVhawogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRmbl9zdGFydGVkID0gJGZuX2ouU3RhcnRUaW1lCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fc3RhcnRlZCkgeyAkZm5fc3RhcnRlZCA9ICRmbl9qLlRpbWVTdWJtaXR0ZWQgfQogICAgICAgICRmbl9yb3dzICs9IFtvcmRlcmVkXUB7CiAgICAgICAgICAgIGlkID0gQ29udmVydFRvLUd1aWRUZXh0ICRmbl9qLkluc3RhbmNlSUQKICAgICAgICAgICAgaW5zdGFuY2VJZCA9IFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRAogICAgICAgICAgICB0eXBlID0gW3N0cmluZ10kZm5fai5FbGVtZW50TmFtZQogICAgICAgICAgICB0eXBlQ29kZSA9IFtpbnRdJGZuX2ouSm9iVHlwZQogICAgICAgICAgICB2bUlkID0gJGZuX3ZtSWQKICAgICAgICAgICAgdm1OYW1lID0gJGZuX3ZtTmFtZQogICAgICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICAgICAgc3RhdGUgPSAkZm5fc3RhdGUKICAgICAgICAgICAgc3RhcnRlZCA9IEdldC1VdGNUZXh0ICRmbl9zdGFydGVkCiAgICAgICAgICAgIGVycm9yQ29kZSA9IFtpbnRdJGZuX2ouRXJyb3JDb2RlCiAgICAgICAgICAgIG1lc3NhZ2UgPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fcm93cykKfQojIE9uZSBqb2IgYnkgaXRzIEluc3RhbmNlSUQgKGFueSBjYXNlKSwgdGhyb3VnaCB0aGUgYmFzZSBjbGFzczsgJG51bGwgd2hlbiB0aGVyZSBpcyBub25lLgpmdW5jdGlvbiBHZXQtSm9iQnlJZChbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgaWYgKCRmbl9Kb2JJZCAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgIGZvcmVhY2ggKCRmbl9qIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIENJTV9Db25jcmV0ZUpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoKFtzdHJpbmddJGZuX2ouSW5zdGFuY2VJRCkuRXF1YWxzKCRmbl9Kb2JJZCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICRmbl9qIH0KICAgIH0KICAgIHJldHVybiAkbnVsbAp9CiMgV2hhdCB0aGUgam91cm5hbCBrZWVwcyBvZiBhIGpvYiByZWFkIGJ5IElEOiB7Zm91bmQsIGpvYlN0YXRlLCBwZXJjZW50LCBlcnJvckNvZGUsIGVycm9yRGVzY3JpcHRpb24sIHJlYWRBdH0uCmZ1bmN0aW9uIFJlYWQtSm9iSW5mbyhbc3RyaW5nXSRmbl9Kb2JJZCkgewogICAgJGZuX2ogPSBHZXQtSm9iQnlJZCAkZm5fSm9iSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2opIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBmb3VuZCA9ICRmYWxzZTsgam9iU3RhdGUgPSAwOyBwZXJjZW50ID0gMDsgZXJyb3JDb2RlID0gMDsgZXJyb3JEZXNjcmlwdGlvbiA9ICcnOyByZWFkQXQgPSAoR2V0LU5vd1RleHQpIH0gfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AewogICAgICAgIGZvdW5kID0gJHRydWUKICAgICAgICBqb2JTdGF0ZSA9IFtpbnRdJGZuX2ouSm9iU3RhdGUKICAgICAgICBwZXJjZW50ID0gW2ludF0kZm5fai5QZXJjZW50Q29tcGxldGUKICAgICAgICBlcnJvckNvZGUgPSBbaW50XSRmbl9qLkVycm9yQ29kZQogICAgICAgIGVycm9yRGVzY3JpcHRpb24gPSBbc3RyaW5nXSRmbl9qLkVycm9yRGVzY3JpcHRpb24KICAgICAgICByZWFkQXQgPSAoR2V0LU5vd1RleHQpCiAgICB9Cn0KIyBBIGpvYiB0aGF0IGlzIHN0aWxsIGdvaW5nOiBuZXcsIHN0YXJ0aW5nLCBydW5uaW5nLCBzdXNwZW5kZWQgb3Igc2h1dHRpbmcgZG93bi4KZnVuY3Rpb24gVGVzdC1Kb2JBY3RpdmUoW2ludF0kZm5fU3RhdGUpIHsgcmV0dXJuICgkZm5fU3RhdGUgLWdlIDIgLWFuZCAkZm5fU3RhdGUgLWxlIDYpIH0KCiMgLS0tLSB0aGUgdHdvIGhvc3RzIG9mIGEgcGFpciAoQURSLTAxMTUgc2VjdGlvbiAxLjIpOiB3aGF0IGEgcmVjZWl2ZSB3YWl0cyBmb3IsIGFuZCBhIHNlbmQncyBtaWdyYXRpb24gam9iIGZvdW5kIGFnYWluIC0tLS0KIyBBIEdVSUQgaW4gaXRzIGNhbm9uaWNhbCBsb3dlci1jYXNlIGZvcm0gd2l0aG91dCBicmFjZXMsIG9yICcnIHdoZW4gaXQgaXMgbm9uZS4KZnVuY3Rpb24gQ29udmVydFRvLVBsYWluR3VpZCgkZm5fdikgewogICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICBpZiAoJG51bGwgLWVxICRmbl92IC1vciAtbm90IFtndWlkXTo6VHJ5UGFyc2UoKFtzdHJpbmddJGZuX3YpLlRyaW0oJ3snLCAnfScpLCBbcmVmXSRmbl9nKSkgeyByZXR1cm4gJycgfQogICAgcmV0dXJuICRmbl9nLlRvU3RyaW5nKCkKfQojIFRydWUgd2hlbiB0aGUgcGF0aCBpcyB0aGUgZm9sZGVyIG9yIGFueXRoaW5nIHVuZGVyIGl0IChib3RoIG1hZGUgZnVsbCBmaXJzdDsgYSBwYXRoIHRoYXQgY2Fubm90IGJlIG1hZGUgZnVsbCBpcyBub3QgaW5zaWRlKS4KZnVuY3Rpb24gVGVzdC1QYXRoSW5zaWRlKFtzdHJpbmddJGZuX1BhdGgsIFtzdHJpbmddJGZuX0ZvbGRlcikgewogICAgaWYgKFtzdHJpbmddOjpJc051bGxPckVtcHR5KCRmbl9QYXRoKSAtb3IgW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikpIHsgcmV0dXJuICRmYWxzZSB9CiAgICB0cnkgewogICAgICAgICRmbl9mdWxsID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpLlRyaW1FbmQoJ1wnKQogICAgICAgICRmbl9iYXNlID0gW1N5c3RlbS5JTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX0ZvbGRlcikuVHJpbUVuZCgnXCcpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gKCRmbl9mdWxsLkVxdWFscygkZm5fYmFzZSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9mdWxsLlN0YXJ0c1dpdGgoJGZuX2Jhc2UgKyAnXCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKQp9CiMgQSBWTSBieSBpdHMgSUQgYXMgSHlwZXItVidzIFdNSSBzaG93cyBpdCBhdCB0aGlzIG1vbWVudDoge3N0YXR1c2VzIChPcGVyYXRpb25hbFN0YXR1cyksIGVuYWJsZWRTdGF0ZSwgcm9vdCAod2hlcmUgaXRzIGNvbmZpZ3VyYXRpb24gaXMpfSwKIyBvciAkbnVsbCB3aGVuIHRoaXMgaG9zdCBoYXMgbm8gc3VjaCBWTS4gTmV2ZXIgZnJvbSBHZXQtVk06IGluIGEgcHJvY2VzcyB0aGF0IGxpdmVzIG9uICh0aGUgcnVubmVyKSwgR2V0LVZNIGhhbmRzIGJhY2sgdGhlIG9iamVjdCBpdCBtYWRlCiMgYmVmb3JlLCBhbmQgYSBWTSB0aGF0IGFycml2ZWQgZHVyaW5nIGEgbW92ZSBrZXB0ICJtaWdyYXRpbmciIHRoZXJlIGZvciBnb29kIChzZWVuIG9uIHRoZSBsYWIsIFczLTMpOyBNc3ZtX0NvbXB1dGVyU3lzdGVtIGlzIHJlYWQgYW5ldy4KZnVuY3Rpb24gR2V0LVZtQ2ltTm93KFtzdHJpbmddJGZuX1ZtSWQpIHsKICAgICRmbl9pZCA9IENvbnZlcnRUby1QbGFpbkd1aWQgJGZuX1ZtSWQKICAgIGlmICgkZm5faWQgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fY3MgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX0NvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIHwgV2hlcmUtT2JqZWN0IHsgKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRfICdOYW1lJykpIC1lcSAkZm5faWQgfSkKICAgIGlmICgkZm5fY3MuQ291bnQgLW5lIDEpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9yb290ID0gJycKICAgIGZvcmVhY2ggKCRmbl9zZXQgaW4gQChHZXQtQ2ltSW5zdGFuY2UgLU5hbWVzcGFjZSByb290XHZpcnR1YWxpemF0aW9uXHYyIC1DbGFzc05hbWUgTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGEgLUZpbHRlciAiVmlydHVhbFN5c3RlbVR5cGU9J01pY3Jvc29mdDpIeXBlci1WOlN5c3RlbTpSZWFsaXplZCciIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX3NldCAnVmlydHVhbFN5c3RlbUlkZW50aWZpZXInKSkgLWVxICRmbl9pZCkgeyAkZm5fcm9vdCA9IEdldC1UZXh0ICRmbl9zZXQgJ0NvbmZpZ3VyYXRpb25EYXRhUm9vdCcgfQogICAgfQogICAgJGZuX3N0YXR1c2VzID0gQCgpCiAgICBmb3JlYWNoICgkZm5fdiBpbiBAKEdldC1Qcm9wICRmbl9jc1swXSAnT3BlcmF0aW9uYWxTdGF0dXMnKSkgeyBpZiAoJG51bGwgLW5lICRmbl92KSB7ICRmbl9zdGF0dXNlcyArPSBbaW50XSRmbl92IH0gfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBzdGF0dXNlcyA9ICRmbl9zdGF0dXNlczsgZW5hYmxlZFN0YXRlID0gW2ludF0oR2V0LVByb3AgJGZuX2NzWzBdICdFbmFibGVkU3RhdGUnKTsgcm9vdCA9ICRmbl9yb290IH0KfQojIFRoZSBhd2FpdCBzdGVwIG9mIGEgcmVjZWl2ZTogJ2RvbmUnIHdoZW4gYSBWTSB3aXRoIHRoaXMgSUQgaXMgcmVnaXN0ZXJlZCBvbiB0aGlzIGhvc3QgYW5kIHNldHRsZWQgKG5vIHNlY29uZGFyeSBzdGF0dXM6IEh5cGVyLVYgaXMgbm90CiMgd29ya2luZyBvbiBpdCksIGFuZCBpdHMgY29uZmlndXJhdGlvbiBpcyBpbiB0aGUgZm9sZGVyIHRoZSByZWNlaXZlIG1hZGU7ICdub3Rkb25lJyBvdGhlcndpc2U6IG5vdCB0aGVyZSB5ZXQsIHN0aWxsIGFycml2aW5nLCBvciBzb21ld2hlcmUKIyBlbHNlLiBJdCBvbmx5IHJlYWRzLgpmdW5jdGlvbiBUZXN0LVZtUmVnaXN0ZXJlZEhlcmUoW3N0cmluZ10kZm5fVm1JZCwgW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICAkZm5fbm93ID0gR2V0LVZtQ2ltTm93ICRmbl9WbUlkCiAgICBpZiAoJG51bGwgLWVxICRmbl9ub3cpIHsgcmV0dXJuICdub3Rkb25lJyB9CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9ub3cuc3RhdHVzZXMpKSB7IGlmICgkZm5fcyAtZ2UgMzI3NjgpIHsgcmV0dXJuICdub3Rkb25lJyB9IH0KICAgIGlmICgtbm90IChUZXN0LVBhdGhJbnNpZGUgKFtzdHJpbmddJGZuX25vdy5yb290KSAkZm5fRm9sZGVyKSkgeyByZXR1cm4gJ25vdGRvbmUnIH0KICAgIHJldHVybiAnZG9uZScKfQojIFRydWUgd2hlbiB0aGlzIGhvc3QgaGFzIHRoZSBWTSwgcmVnaXN0ZXJlZCBvciBwbGFubmVkIChhIFZNIEh5cGVyLVYgaXMgc3RpbGwgYnJpbmdpbmcgaW4gaXMgcGxhbm5lZCBmaXJzdCk6IGEgcmVjZWl2ZSBpcyB0aGVuIG5ldmVyCiMgcmVsZWFzZWQgKHZtX2Fycml2ZWQpLgpmdW5jdGlvbiBUZXN0LVZtSGVyZU9yUGxhbm5lZChbc3RyaW5nXSRmbl9WbUlkKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkICRmbl9WbUlkCiAgICBpZiAoJGZuX2lkIC1lcSAnJykgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgkbnVsbCAtbmUgKEdldC1WbUNpbU5vdyAkZm5faWQpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICBmb3JlYWNoICgkZm5fcGNzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgoQ29udmVydFRvLVBsYWluR3VpZCAoR2V0LVRleHQgJGZuX3BjcyAnTmFtZScpKSAtZXEgJGZuX2lkKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBUaGUgVk0gYSBtaWdyYXRpb24gam9iIG1vdmVzOiBpdHMgVmlydHVhbFN5c3RlbU5hbWUsIGVsc2UgdGhlIGNvbXB1dGVyIHN5c3RlbSB0aGUgam9iIG5hbWVzIGFzIGFmZmVjdGVkOyAnJyB3aGVuIG5laXRoZXIgc2F5cy4KZnVuY3Rpb24gR2V0LU1pZ3JhdGlvbkpvYlZtKCRmbl9KKSB7CiAgICAkZm5faWQgPSBDb252ZXJ0VG8tUGxhaW5HdWlkIChHZXQtVGV4dCAkZm5fSiAnVmlydHVhbFN5c3RlbU5hbWUnKQogICAgaWYgKCRmbl9pZCAtbmUgJycpIHsgcmV0dXJuICRmbl9pZCB9CiAgICBmb3JlYWNoICgkZm5fYSBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9KIC1Bc3NvY2lhdGlvbiBNc3ZtX0FmZmVjdGVkSm9iRWxlbWVudCAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoW3N0cmluZ10kZm5fYS5DaW1DbGFzcy5DaW1DbGFzc05hbWUgLWVxICdNc3ZtX0NvbXB1dGVyU3lzdGVtJykgeyByZXR1cm4gKENvbnZlcnRUby1QbGFpbkd1aWQgKEdldC1UZXh0ICRmbl9hICdOYW1lJykpIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgVGhlIEluc3RhbmNlSUQgb2YgdGhlIG5ld2VzdCBtaWdyYXRpb24gam9iIChNc3ZtX01pZ3JhdGlvbkpvYikgb2YgdGhpcyBWTSBzdWJtaXR0ZWQgYXQgb3IgYWZ0ZXIgJGZuX0FmdGVyLCBvciAkbnVsbC4gJGZuX0FmdGVyIGlzIHRoZSBzdGVwJ3MKIyBzdGFydGluZ0F0LCB3aGljaCB0aGUgam91cm5hbCBmbHVzaGVkIGJlZm9yZSBhbnl0aGluZyB3YXMgc3RhcnRlZCwgc28gYSBqb2IgZm91bmQgaGVyZSBpcyB0aGUgc3RlcCdzIG93biAodGhlIGNvbnRyYWN0J3MgbG9zdC1JRCBydWxlKS4KIyBIeXBlci1WIGdpdmVzIFRpbWVTdWJtaXR0ZWQgaW4gd2hvbGUgc2Vjb25kcyAoYSBqb2Igc3VibWl0dGVkIDAuNCBzIGFmdGVyIHN0YXJ0aW5nQXQgc2hvd3MgdGhlIHNlY29uZCBiZWZvcmUgaXQpLCBzbyB0aGUgdHdvIGFyZQojIGNvbXBhcmVkIHRvIHRoZSBzZWNvbmQuIEEgc3RlcCB1c2VzIGl0IGluIGl0cyBGaW5kLVN0ZXAgZnVuY3Rpb247IHRoZSBydW5uZXIgdGhlbiB3YXRjaGVzIHRoZSBqb2IgYnkgdGhhdCBJRCBhbmQgbmV2ZXIgc3RhcnRzIGEgc2Vjb25kIG9uZS4KZnVuY3Rpb24gRmluZC1NaWdyYXRpb25Kb2IoW3N0cmluZ10kZm5fVm1JZCwgJGZuX0FmdGVyKSB7CiAgICAkZm5fc2luY2UgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fQWZ0ZXIKICAgICRmbl93YW50ID0gQ29udmVydFRvLVBsYWluR3VpZCAkZm5fVm1JZAogICAgaWYgKCRudWxsIC1lcSAkZm5fc2luY2UgLW9yICRmbl93YW50IC1lcSAnJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NpbmNlID0gJGZuX3NpbmNlLkFkZFRpY2tzKC0oJGZuX3NpbmNlLlRpY2tzICUgW1RpbWVTcGFuXTo6VGlja3NQZXJTZWNvbmQpKQogICAgJGZuX2Jlc3QgPSAkbnVsbAogICAgJGZuX2Jlc3RBdCA9IFtkYXRldGltZV06Ok1pblZhbHVlCiAgICBmb3JlYWNoICgkZm5faiBpbiBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlIHJvb3RcdmlydHVhbGl6YXRpb25cdjIgLUNsYXNzTmFtZSBNc3ZtX01pZ3JhdGlvbkpvYiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAkZm5fYXQgPSBHZXQtUHJvcCAkZm5faiAnVGltZVN1Ym1pdHRlZCcKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9hdCkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX2F0ID0gKFtkYXRldGltZV0kZm5fYXQpLlRvVW5pdmVyc2FsVGltZSgpCiAgICAgICAgaWYgKCRmbl9hdCAtbHQgJGZuX3NpbmNlIC1vciAkZm5fYXQgLWxlICRmbl9iZXN0QXQpIHsgY29udGludWUgfQogICAgICAgIGlmICgoR2V0LU1pZ3JhdGlvbkpvYlZtICRmbl9qKSAtbmUgJGZuX3dhbnQpIHsgY29udGludWUgfQogICAgICAgICRmbl9iZXN0ID0gW3N0cmluZ10kZm5fai5JbnN0YW5jZUlECiAgICAgICAgJGZuX2Jlc3RBdCA9ICRmbl9hdAogICAgfQogICAgcmV0dXJuICRmbl9iZXN0Cn0KCiMgLS0tLSB3aG8gdXNlcyB3aGljaCBmaWxlLCBhbmQgdGhlIG9ubHkgZnVuY3Rpb25zIHRoYXQgZGVsZXRlIG9uZSAoQURSLTAwOTkgc2VjdGlvbiAxYi43KSAtLS0tCiMgVHJ1ZSB3aGVuIHRoZSBwYXRoLCBvciBhbnkgZm9sZGVyIGFib3ZlIGl0IHRoYXQgZXhpc3RzLCBpcyBhIGxpbms6IGEgbW91bnQgcG9pbnQsIGEganVuY3Rpb24sIGEgc3ltYm9saWMgbGluay4gRXZlcnkgY2x1c3RlciBzaGFyZWQKIyB2b2x1bWUgaXMgb25lIChDOlxDbHVzdGVyU3RvcmFnZVxWb2x1bWVOKSwgc28gbm90aGluZyBpcyBkZWxldGVkIHRoZXJlLgpmdW5jdGlvbiBUZXN0LVJlcGFyc2VVbmRlcihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fZnVsbCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKS5UcmltRW5kKCdcJykKICAgICRmbl93YWxrID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDAsIDIpICsgJ1wnCiAgICAkZm5fcGFydHMgPSBAKCkKICAgIGlmICgkZm5fZnVsbC5MZW5ndGggLWd0IDMpIHsgJGZuX3BhcnRzID0gJGZuX2Z1bGwuU3Vic3RyaW5nKDMpLlNwbGl0KFtjaGFyW11dQCgnXCcpLCBbU3RyaW5nU3BsaXRPcHRpb25zXTo6UmVtb3ZlRW1wdHlFbnRyaWVzKSB9CiAgICBmb3JlYWNoICgkZm5fc2VnIGluICRmbl9wYXJ0cykgewogICAgICAgICRmbl93YWxrID0gSm9pbi1QYXRoICRmbl93YWxrICRmbl9zZWcKICAgICAgICAkZm5faXRlbSA9IEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fd2FsayAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9pdGVtKSB7IGJyZWFrIH0KICAgICAgICBpZiAoKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KZnVuY3Rpb24gQWRkLVVzZWRQYXRoKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fS2luZCwgW3N0cmluZ10kZm5fT3duZXIpIHsKICAgIGlmIChbc3RyaW5nXTo6SXNOdWxsT3JFbXB0eSgkZm5fUGF0aCkpIHsgcmV0dXJuIH0KICAgICRmbl9rZXkgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICBpZiAoLW5vdCAkZm5fRnUuUm9vdHMuQ29udGFpbnNLZXkoJGZuX2tleSkpIHsgJGZuX0Z1LlJvb3RzWyRmbl9rZXldID0gW3BzY3VzdG9tb2JqZWN0XUB7IHBhdGggPSAkZm5fUGF0aDsga2luZCA9ICRmbl9LaW5kOyBvd25lciA9ICRmbl9Pd25lciB9IH0KfQojIEV2ZXJ5IGZvbGRlciBhbmQgZmlsZSB0aGF0IGEgcmVnaXN0ZXJlZCBvciBwbGFubmVkIFZNLCBvciBvbmUgb2YgaXRzIGNoZWNrcG9pbnRzLCB1c2VzLCBhbmQgdGhlIElEcyBvZiB0aG9zZSBWTXMgYW5kCiMgY2hlY2twb2ludHM6IHtSb290cywgSWRzLCBEaXNrfS4gRGlzayBpcyBHZXQtRGlza1VzZSAoZXZlcnkgY2hhaW4sIERWRCBhbmQgdGhlIHBhcmVudHMgdW5hdHRhY2hlZCBkaXNrcyBuYW1lKS4KZnVuY3Rpb24gR2V0LVZtRmlsZVVzZShbc3RyaW5nW11dJGZuX0ZvbGRlcnMpIHsKICAgICRmbl9mdSA9IEB7IFJvb3RzID0gQHt9OyBJZHMgPSBAe307IERpc2sgPSAkbnVsbCB9CiAgICBmb3JlYWNoICgkZm5fdm0gaW4gQChIeXBlci1WXEdldC1WTSkpIHsKICAgICAgICAkZm5faWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3ZtLklkCiAgICAgICAgJGZuX2Z1Lklkc1skZm5faWRdID0gJHRydWUKICAgICAgICBmb3JlYWNoICgkZm5fbiBpbiBAKCdQYXRoJywgJ0NvbmZpZ3VyYXRpb25Mb2NhdGlvbicsICdTbmFwc2hvdEZpbGVMb2NhdGlvbicsICdTbWFydFBhZ2luZ0ZpbGVQYXRoJykpIHsgQWRkLVVzZWRQYXRoICRmbl9mdSAoR2V0LVRleHQgJGZuX3ZtICRmbl9uKSAndm0nICRmbl9pZCB9CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChIeXBlci1WXEdldC1WTVNuYXBzaG90IC1WTSAkZm5fdm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICRmbl9mdS5JZHNbKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fcy5JZCldID0gJHRydWUKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnUGF0aCcsICdDb25maWd1cmF0aW9uTG9jYXRpb24nLCAnU25hcHNob3RGaWxlTG9jYXRpb24nLCAnU21hcnRQYWdpbmdGaWxlUGF0aCcpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKEdldC1UZXh0ICRmbl9zICRmbl9uKSAnY2hlY2twb2ludCcgJGZuX2lkIH0KICAgICAgICB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fcGNzIGluIEAoR2V0LUNpbUluc3RhbmNlIC1OYW1lc3BhY2Ugcm9vdFx2aXJ0dWFsaXphdGlvblx2MiAtQ2xhc3NOYW1lIE1zdm1fUGxhbm5lZENvbXB1dGVyU3lzdGVtIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgICRmbl9wbGFuSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX3Bjcy5OYW1lCiAgICAgICAgJGZuX2Z1Lklkc1skZm5fcGxhbklkXSA9ICR0cnVlCiAgICAgICAgZm9yZWFjaCAoJGZuX3NldCBpbiBAKEdldC1DaW1Bc3NvY2lhdGVkSW5zdGFuY2UgLUlucHV0T2JqZWN0ICRmbl9wY3MgLUFzc29jaWF0aW9uIE1zdm1fU2V0dGluZ3NEZWZpbmVTdGF0ZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICAgICAgZm9yZWFjaCAoJGZuX24gaW4gQCgnQ29uZmlndXJhdGlvbkRhdGFSb290JywgJ1NuYXBzaG90RGF0YVJvb3QnLCAnU3dhcEZpbGVEYXRhUm9vdCcsICdMb2dEYXRhUm9vdCcsICdDb25maWd1cmF0aW9uRmlsZScsICdSZWNvdmVyeUZpbGUnKSkgeyBBZGQtVXNlZFBhdGggJGZuX2Z1IChHZXQtVGV4dCAkZm5fc2V0ICRmbl9uKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9kIGluIEAoR2V0LUNpbUFzc29jaWF0ZWRJbnN0YW5jZSAtSW5wdXRPYmplY3QgJGZuX3NldCAtQXNzb2NpYXRpb24gTXN2bV9WaXJ0dWFsU3lzdGVtU2V0dGluZ0RhdGFDb21wb25lbnQgLVJlc3VsdENsYXNzTmFtZSBNc3ZtX1N0b3JhZ2VBbGxvY2F0aW9uU2V0dGluZ0RhdGEgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgICAgICAgICBmb3JlYWNoICgkZm5faHIgaW4gQCgkZm5fZC5Ib3N0UmVzb3VyY2UpKSB7IEFkZC1Vc2VkUGF0aCAkZm5fZnUgKFtzdHJpbmddJGZuX2hyKSAncGxhbm5lZCcgJGZuX3BsYW5JZCB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZnUuRGlzayA9IEdldC1EaXNrVXNlICRmbl9Gb2xkZXJzCiAgICByZXR1cm4gJGZuX2Z1Cn0KIyAnaW5fdXNlJyBvciAndmhkX2lzX3BhcmVudCcgd2hlbiBhIFZNLCBjaGVja3BvaW50IG9yIGRpc2sgY2hhaW4gdXNlcyB0aGUgcGF0aCBvciBhbnl0aGluZyB1bmRlciBpdDsgJycgd2hlbiBub25lIGRvZXMuCmZ1bmN0aW9uIEdldC1Vc2VSZWFzb24oJGZuX0Z1LCBbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fYyA9ICRmbl9QYXRoLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX2tleSAtZXEgJGZuX2MgLW9yICRmbl9rZXkuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2UnIH0KICAgIH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuRGlzay5GaWxlcy5LZXlzKSkgewogICAgICAgIGlmICgkZm5fa2V5IC1lcSAkZm5fYyAtb3IgJGZuX2tleS5TdGFydHNXaXRoKCRmbl9jICsgJ1wnKSkgewogICAgICAgICAgICBmb3JlYWNoICgkZm5fdSBpbiBAKCRmbl9GdS5EaXNrLkZpbGVzWyRmbl9rZXldKSkgewogICAgICAgICAgICAgICAgaWYgKFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ3BhcmVudCcgLW9yIFtzdHJpbmddJGZuX3Uua2luZCAtZXEgJ2NoaWxkJykgeyByZXR1cm4gJ3ZoZF9pc19wYXJlbnQnIH0KICAgICAgICAgICAgfQogICAgICAgICAgICByZXR1cm4gJ2luX3VzZScKICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIEFub3RoZXIgaG9zdCdzIFZNIGNvdWxkIHVzZSBhIGZvbGRlciBvdmVyIFNNQiwgb3IgaGF2ZSBvbmUgb2YgaXRzIGZpbGVzIG9wZW46IGEgbm9uLXNwZWNpYWwgc2hhcmUgb3ZlciBvciB1bmRlciB0aGUgcGF0aCwgb3IgYW4KIyBvcGVuIGZpbGUgdW5kZXIgaXQsIHJlZnVzZXMuIEEgc2VydmVyIHRoYXQgY2Fubm90IGJlIGFza2VkIHdoaWxlIGl0IHJ1bnMgcmVmdXNlcyBhcyB3ZWxsLgpmdW5jdGlvbiBHZXQtU21iQmxvY2soW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX2MgPSAkZm5fUGF0aC5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgTGFubWFuU2VydmVyIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9zdmMgLW9yIFtpbnRdJGZuX3N2Yy5TdGF0dXMgLW5lIDQpIHsgcmV0dXJuICcnIH0KICAgIHRyeSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQChHZXQtU21iU2hhcmUgLUVycm9yQWN0aW9uIFN0b3ApKSB7CiAgICAgICAgICAgIGlmICgkZm5fcy5TcGVjaWFsIC1lcSAkdHJ1ZSkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9zcCA9IChbc3RyaW5nXSRmbl9zLlBhdGgpLlRyaW1FbmQoJ1wnKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgaWYgKCRmbl9zcCAtZXEgJycpIHsgY29udGludWUgfQogICAgICAgICAgICBpZiAoJGZuX2MgLWVxICRmbl9zcCAtb3IgJGZuX2MuU3RhcnRzV2l0aCgkZm5fc3AgKyAnXCcpIC1vciAkZm5fc3AuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl9zaGFyZWRfZm9sZGVyJyB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LVNtYk9wZW5GaWxlIC1FcnJvckFjdGlvbiBTdG9wKSkgewogICAgICAgICAgICAkZm5fZnAgPSAoW3N0cmluZ10kZm5fZi5QYXRoKS5UcmltRW5kKCdcJykuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgIGlmICgkZm5fZnAgLWVxICRmbl9jIC1vciAkZm5fZnAuU3RhcnRzV2l0aCgkZm5fYyArICdcJykpIHsgcmV0dXJuICdpbl91c2VfcmVtb3RlJyB9CiAgICAgICAgfQogICAgfSBjYXRjaCB7IHJldHVybiAnaW5fdXNlX3JlbW90ZScgfQogICAgcmV0dXJuICcnCn0KIyBUaGUgc2VydmVyJ3MgX3JlZ2lzdGVyZWRWbUlkcyBhcyBhIHNldCBvZiA4LWNoYXJhY3RlciBsb3dlci1jYXNlIGhleCBwcmVmaXhlcyBvZiBWTSBJRHMuIFRoZSBzZXJ2ZXIgc2VuZHMgb25lIHRleHQgb2YgcHJlZml4ZXMgd2l0aCBubwojIHNlcGFyYXRvciAodGhlIGJvdW5kIG9uIGEgam9iJ3MgcGFyYW1ldGVycyBob2xkcyBhYm91dCAxLDYwMCBvZiB0aGVtLCBub3QgNDAwIGZ1bGwgSURzKTsgYW4gYXJyYXkgb2YgcHJlZml4ZXMgb3Igb2YgZnVsbCBJRHMgaXMgcmVhZAojIHRoZSBzYW1lIHdheS4gQSBmaWxlIHdob3NlIG5hbWUgc3RhcnRzIHdpdGggYSBsaXN0ZWQgcHJlZml4IGlzIGtlcHQsIHNvIGEgY29sbGlzaW9uIG9ubHkga2VlcHMgYSBmaWxlIHRoYXQgY291bGQgaGF2ZSBiZWVuIGRlbGV0ZWQuCiMgJG51bGwgc3RheXMgJG51bGwgKHRoZSBzZXJ2ZXIgc2VudCBub25lKTsgYW55dGhpbmcgdGhhdCBpcyBub3QgaGV4IGlzIHJlZnVzZWQsIG5ldmVyIHJlYWQgYXMgYW4gZW1wdHkgbGlzdC4KZnVuY3Rpb24gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQoJGZuX0lkcykgewogICAgaWYgKCRudWxsIC1lcSAkZm5fSWRzKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc2V0ID0gTmV3LU9iamVjdCBTeXN0ZW0uQ29sbGVjdGlvbnMuR2VuZXJpYy5MaXN0W3N0cmluZ10KICAgIGZvcmVhY2ggKCRmbl9lIGluIEAoJGZuX0lkcykpIHsKICAgICAgICAkZm5fdCA9IChbc3RyaW5nXSRmbl9lKS5UcmltKCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgaWYgKCRmbl90IC1lcSAnJykgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl90IC1tYXRjaCAnXlswLTlhLWZdezh9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezR9LVswLTlhLWZdezEyfSQnKSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygwLCA4KSk7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3QgLW5vdG1hdGNoICdeWzAtOWEtZl0rJCcgLW9yICgkZm5fdC5MZW5ndGggJSA4KSAtbmUgMCkgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhlIGxpc3Qgb2YgdmlydHVhbCBtYWNoaW5lcyB0aGUgc2VydmVyIHNlbnQgaXMgbm90IHZhbGlkLCBzbyBub3RoaW5nIHdhcyBkZWxldGVkLicgfQogICAgICAgIGZvciAoJGZuX2kgPSAwOyAkZm5faSAtbHQgJGZuX3QuTGVuZ3RoOyAkZm5faSArPSA4KSB7ICRmbl9zZXQuQWRkKCRmbl90LlN1YnN0cmluZygkZm5faSwgOCkpIH0KICAgIH0KICAgIHJldHVybiAsKCRmbl9zZXQuVG9BcnJheSgpKQp9CmZ1bmN0aW9uIE5ldy1GaWxlVmVyZGljdChbYm9vbF0kZm5fT2ssIFtzdHJpbmddJGZuX1JlYXNvbikgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG9rID0gJGZuX09rOyByZWFzb24gPSAkZm5fUmVhc29uIH0gfQojIFdoZXRoZXIgYSBmaWxlIGxpZXMgdW5kZXIgYSBjb25maWd1cmF0aW9uLCBzbmFwc2hvdCwgc21hcnQgcGFnaW5nIG9yIGNoZWNrcG9pbnQgbG9jYXRpb24gdGhhdCBIeXBlci1WIHJlcG9ydHMgZm9yIHRoZSBWTSAkZm5fSWQgKHRoZSBWTSdzIG93biByb290cywKIyBhbmQgaXRzIGNoZWNrcG9pbnRzJywgd2hpY2ggYXJlIHJlY29yZGVkIHVuZGVyIHRoZSBWTSdzIElEKS4gRm9yIHRoZSBJRCBvZiBhIGNoZWNrcG9pbnQgb3IgYSBwbGFubmVkIFZNLCB3aGljaCBubyByb290IG5hbWVzIGFzIGl0cyBvd25lciwKIyBhbnkgcmVwb3J0ZWQgbG9jYXRpb24gY291bnRzOiB0aGF0IG9ubHkga2VlcHMgbW9yZS4KZnVuY3Rpb24gVGVzdC1MaXZlVm1GaWxlKCRmbl9GdSwgW3N0cmluZ10kZm5fUGF0aCwgW3N0cmluZ10kZm5fSWQpIHsKICAgICRmbl9jID0gJGZuX1BhdGguVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fb3duZWQgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoJGZuX0Z1LlJvb3RzLlZhbHVlcykpIHsgaWYgKFtzdHJpbmddJGZuX3Iub3duZXIgLWVxICRmbl9JZCkgeyAkZm5fb3duZWQgPSAkdHJ1ZSB9IH0KICAgIGZvcmVhY2ggKCRmbl9rZXkgaW4gQCgkZm5fRnUuUm9vdHMuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX293bmVkIC1hbmQgW3N0cmluZ10kZm5fRnUuUm9vdHNbJGZuX2tleV0ub3duZXIgLW5lICRmbl9JZCkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl9jIC1lcSAkZm5fa2V5IC1vciAkZm5fYy5TdGFydHNXaXRoKCRmbl9rZXkgKyAnXCcpKSB7IHJldHVybiAkdHJ1ZSB9CiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KIyBXaGV0aGVyIG9uZSBmaWxlIG1heSBiZSBkZWxldGVkLCBhbmQgd2h5IG5vdC4gJGZuX1JlZ2lzdGVyZWRJZHMgaXMgdGhlIHNlcnZlcidzIF9yZWdpc3RlcmVkVm1JZHMgKCRudWxsIHdoZW4gaXQgZGlkIG5vdCBzZW5kIG9uZToKIyB0aGUgZmlsZXMgbmFtZWQgYnkgYSBHVUlEIGFyZSB0aGVuIHJlZnVzZWQpLiBUaGUgdXNlIGlzIHJlYWQgYWdhaW4gaGVyZSwgYXQgdGhlIG1vbWVudCBvZiBhc2tpbmcuCmZ1bmN0aW9uIEdldC1GaWxlVmVyZGljdChbc3RyaW5nXSRmbl9QYXRoLCAkZm5fUmVnaXN0ZXJlZElkcykgewogICAgaWYgKFRlc3QtUmVwYXJzZVVuZGVyICRmbl9QYXRoKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnY3N2X2RlbGV0ZV9yZWZ1c2VkJykgfQogICAgaWYgKChHZXQtUGF0aFJlYXNvbiAkZm5fUGF0aCAkdHJ1ZSkgLW5lICcnKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAncGF0aF9yZWZ1c2VkJykgfQogICAgJGZuX2V4dCA9IFtTeXN0ZW0uSU8uUGF0aF06OkdldEV4dGVuc2lvbigkZm5fUGF0aCkuVG9Mb3dlckludmFyaWFudCgpCiAgICAkZm5fYnlHdWlkID0gQCgnLnZtY3gnLCAnLnZtcnMnLCAnLnZtZ3MnLCAnLnZzdicsICcuYmluJykgLWNvbnRhaW5zICRmbl9leHQKICAgIGlmICgtbm90ICRmbl9ieUd1aWQgLWFuZCBAKCcudmhkJywgJy52aGR4JywgJy5hdmhkJywgJy5hdmhkeCcsICcuaXNvJykgLW5vdGNvbnRhaW5zICRmbl9leHQpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICd1bmtub3duX2ZpbGVzJykgfQogICAgIyB0aGUgZmlsZSdzIG93biBmb2xkZXIgaXMgcmVhZCB0b286IGEgY2hpbGQgZGlzayBuZXh0IHRvIGl0cyBwYXJlbnQgaXMgdGhlIHVzdWFsIGNhc2UsIGFuZCBpdCBtYXkgYmUgYXR0YWNoZWQgbm93aGVyZQogICAgJGZuX2Z1ID0gR2V0LVZtRmlsZVVzZSBAKFtTeXN0ZW0uSU8uUGF0aF06OkdldERpcmVjdG9yeU5hbWUoJGZuX1BhdGgpKQogICAgJGZuX3VzZSA9IEdldC1Vc2VSZWFzb24gJGZuX2Z1ICRmbl9QYXRoCiAgICBpZiAoJGZuX3VzZSAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl91c2UpIH0KICAgIGlmICgkZm5fYnlHdWlkKSB7CiAgICAgICAgJGZuX2cgPSBbZ3VpZF06OkVtcHR5CiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fUmVnaXN0ZXJlZElkcyAtb3IgLW5vdCBbZ3VpZF06OlRyeVBhcnNlKFtTeXN0ZW0uSU8uUGF0aF06OkdldEZpbGVOYW1lV2l0aG91dEV4dGVuc2lvbigkZm5fUGF0aCksIFtyZWZdJGZuX2cpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAndW5rbm93bl9maWxlcycpIH0KICAgICAgICAkZm5faWQgPSAkZm5fZy5Ub1N0cmluZygpCiAgICAgICAgJGZuX3ByZWZpeGVzID0gQ29udmVydFRvLVJlZ2lzdGVyZWRTZXQgJGZuX1JlZ2lzdGVyZWRJZHMKICAgICAgICBpZiAoJGZuX2Z1Lklkcy5Db250YWluc0tleSgkZm5faWQpKSB7CiAgICAgICAgICAgICMgQSBWTSBvciBjaGVja3BvaW50IHRoaXMgaG9zdCBrbm93czogb25seSBpdHMgb3duIGxpdmUgZmlsZXMgYXJlIGtlcHQsIHRob3NlIHVuZGVyIGEgbG9jYXRpb24gSHlwZXItViByZXBvcnRzIGZvciBpdC4gQSBjb3B5IHdpdGgKICAgICAgICAgICAgIyBpdHMgSUQgaW4gYSBuYW1lIGVsc2V3aGVyZSAoYSBzdGFnZWQgZXhwb3J0KSBpcyBub3QgdGhlIFZNJ3MgZmlsZS4KICAgICAgICAgICAgaWYgKFRlc3QtTGl2ZVZtRmlsZSAkZm5fZnUgJGZuX1BhdGggJGZuX2lkKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnaW5fdXNlJykgfQogICAgICAgIH0gZWxzZWlmICgkZm5fcHJlZml4ZXMgLWNvbnRhaW5zICRmbl9pZC5TdWJzdHJpbmcoMCwgOCkpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICdpbl91c2UnKSB9CiAgICB9CiAgICAkZm5fc21iID0gR2V0LVNtYkJsb2NrICRmbl9QYXRoCiAgICBpZiAoJGZuX3NtYiAtbmUgJycpIHsgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJGZhbHNlICRmbl9zbWIpIH0KICAgIHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICR0cnVlICcnKQp9CiMgVGhlIG9uZSBmdW5jdGlvbiB0aGF0IGRlbGV0ZXMgYSBmaWxlIG9mIGEgVk0sIGEgZGlzayBvciBhIGxlZnRvdmVyOiB0aGUgY2hlY2tzIGFib3ZlLCB0aGVuIHRoZSBkZWxldGUuIHtvaywgcmVhc29ufTsgYSBmaWxlIHRoYXQKIyBpcyBub3QgdGhlcmUgaXMge2ZhbHNlLCBtaXNzaW5nfS4KZnVuY3Rpb24gUmVtb3ZlLUZpbGVTYWZlbHkoW3N0cmluZ10kZm5fUGF0aCwgJGZuX1JlZ2lzdGVyZWRJZHMpIHsKICAgICRmbl92ID0gR2V0LUZpbGVWZXJkaWN0ICRmbl9QYXRoICRmbl9SZWdpc3RlcmVkSWRzCiAgICBpZiAoLW5vdCAkZm5fdi5vaykgeyByZXR1cm4gJGZuX3YgfQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVBhdGhUeXBlIExlYWYpKSB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnbWlzc2luZycpIH0KICAgIHRyeSB7IFtTeXN0ZW0uSU8uRmlsZV06OkRlbGV0ZSgkZm5fUGF0aCkgfSBjYXRjaCB7IHJldHVybiAoTmV3LUZpbGVWZXJkaWN0ICRmYWxzZSAnZmFpbGVkJykgfQogICAgcmV0dXJuIChOZXctRmlsZVZlcmRpY3QgJHRydWUgJycpCn0KIyBBbiBlbXB0eSBmb2xkZXIgZ29lcywgYW5kIG5vdGhpbmcgZWxzZTogbm90IGEgZHJpdmUgcm9vdCwgbm90IHRocm91Z2ggYSBsaW5rLCBub3Qgb25lIHRoZSBwYXRoIHJ1bGVzIHJlZnVzZS4KZnVuY3Rpb24gUmVtb3ZlLUZvbGRlcklmRW1wdHkoW3N0cmluZ10kZm5fRm9sZGVyKSB7CiAgICBpZiAoW3N0cmluZ106OklzTnVsbE9yRW1wdHkoJGZuX0ZvbGRlcikgLW9yICRmbl9Gb2xkZXIuVHJpbUVuZCgnXCcpLkxlbmd0aCAtbGUgMikgeyByZXR1cm4gJGZhbHNlIH0KICAgIGlmICgoVGVzdC1SZXBhcnNlVW5kZXIgJGZuX0ZvbGRlcikgLW9yIChHZXQtUGF0aFJlYXNvbiAkZm5fRm9sZGVyICR0cnVlKSAtbmUgJycpIHsgcmV0dXJuICRmYWxzZSB9CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRm9sZGVyIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiAkZmFsc2UgfQogICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZvbGRlciAtRm9yY2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1ndCAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX0ZvbGRlciwgJGZhbHNlKSB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQoKIyBUaGUgb3RoZXIgZnVuY3Rpb24gdGhhdCBkZWxldGVzIGEgZmlsZTogRWFzeVJNTSdzIG93biBmaWxlcyB1bmRlciAlUHJvZ3JhbUZpbGVzJVxFYXN5Uk1NXEh5cGVyViBhbmQgbm90aGluZyBlbHNlIChob3N0cnVuJ3MKIyBSZW1vdmUtSG9zdFJ1bkZpbGUpOiB0aGUgcnVubmVyJ3MgZmlsZXMsIGFuZCB0aGUgZm9sZGVyIGl0c2VsZiBvbmNlIGl0IGlzIGVtcHR5LiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLU93bkZpbGUoW3N0cmluZ10kZm5fUGF0aCkgeyByZXR1cm4gKFJlbW92ZS1Ib3N0UnVuRmlsZSAnSHlwZXJWJyAkZm5fUGF0aCkgfQojIEV2ZXJ5IGZpbGUgdW5kZXIgYSBmb2xkZXIsIGF0IG1vc3QgZWlnaHQgbGV2ZWxzIGFuZCAyLDAwMCBmaWxlcyBkZWVwIChhIGxlZnRvdmVyJ3Mgb3IgYW4gYXJyaXZpbmcgVk0ncyBmb2xkZXIsIG5ldmVyIGEgd2hvbGUgdm9sdW1lKS4KZnVuY3Rpb24gR2V0LVRyZWVGaWxlcyhbc3RyaW5nXSRmbl9EaXIsICRmbl9BY2MsIFtpbnRdJGZuX0RlcHRoKSB7CiAgICBpZiAoJGZuX0RlcHRoIC1ndCA4IC1vciAkZm5fQWNjLkNvdW50IC1ndCAyMDAwKSB7IHJldHVybiB9CiAgICBmb3JlYWNoICgkZm5fZiBpbiBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkdldEZpbGVzKCRmbl9EaXIpKSB7IFt2b2lkXSRmbl9BY2MuQWRkKCRmbl9mKSB9CiAgICBmb3JlYWNoICgkZm5fZCBpbiBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkdldERpcmVjdG9yaWVzKCRmbl9EaXIpKSB7IEdldC1UcmVlRmlsZXMgJGZuX2QgJGZuX0FjYyAoJGZuX0RlcHRoICsgMSkgfQp9CiMgVGhlIGJ5dGVzIG9mIHRoZSBmaWxlcyB1bmRlciBhIGZvbGRlciAoR2V0LVRyZWVGaWxlcycgYm91bmRzKS4KZnVuY3Rpb24gR2V0LUZvbGRlckJ5dGVzKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9maWxlcyA9IE5ldy1PYmplY3QgU3lzdGVtLkNvbGxlY3Rpb25zLkFycmF5TGlzdAogICAgR2V0LVRyZWVGaWxlcyAkZm5fUGF0aCAkZm5fZmlsZXMgMAogICAgJGZuX3N1bSA9IFtsb25nXTAKICAgIGZvcmVhY2ggKCRmbl9mIGluICRmbl9maWxlcykgeyAkZm5fc3VtICs9IChbU3lzdGVtLklPLkZpbGVJbmZvXSRmbl9mKS5MZW5ndGggfQogICAgcmV0dXJuICRmbl9zdW0KfQojIFRoZSB3aG9sZSBqb3VybmFsIGtleSwgd2hlbiBub3RoaW5nIGlzIGxlZnQgdG8ga2VlcCAodGhlIHVuaW5zdGFsbCBydWxlKTogbmV2ZXIgd2hpbGUgYW55IGVudHJ5IGlzIG9wZW4uCmZ1bmN0aW9uIFJlbW92ZS1PcFJlZ2lzdHJ5IHsgUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeSAnSHlwZXJWJyB9CgojIC0tLS0gdGhlIHJ1bm5lcidzIGZvbGRlciwgZmlsZXMgYW5kIHRhc2sgKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyIHsgcmV0dXJuIChHZXQtSG9zdFJ1bkZvbGRlciAnSHlwZXJWJykgfQpmdW5jdGlvbiBHZXQtUnVubmVyQWNsVGV4dCB7IHJldHVybiAoR2V0LUhvc3RSdW5BY2xUZXh0KSB9CmZ1bmN0aW9uIEdldC1SdW5uZXJUYXNrTmFtZSB7IHJldHVybiAnRWFzeVJNTSBIeXBlci1WIHJ1bm5lcicgfQpmdW5jdGlvbiBHZXQtUnVubmVyRm9sZGVyU3RhdGUgeyByZXR1cm4gKEdldC1Ib3N0UnVuRm9sZGVyU3RhdGUgJ0h5cGVyVicpIH0KZnVuY3Rpb24gTmV3LVJ1bm5lckZvbGRlciB7IE5ldy1Ib3N0UnVuRm9sZGVyICdIeXBlclYnIH0KZnVuY3Rpb24gV3JpdGUtUnVubmVyRmlsZShbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9UZXh0LCBbc3RyaW5nXSRmbl9TaGEpIHsgV3JpdGUtSG9zdFJ1bkZpbGUgJ0h5cGVyVicgJGZuX05hbWUgJGZuX1RleHQgJGZuX1NoYSB9CiMgVGhlIHRhc2sncyB3aG9sZSBhY3Rpb24gKGhvc3RydW4ncyBHZXQtSG9zdFJ1bkNvbW1hbmQpOiB0aGUgcnVubmVyIGZpbGUgaHZydW4tPHNoYTg+LnBzMSwgY2hlY2tlZCBpbmxpbmUuCmZ1bmN0aW9uIEdldC1SdW5uZXJDb21tYW5kKFtzdHJpbmddJGZuX0ZvbGRlciwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgpIHsKICAgIHJldHVybiAoR2V0LUhvc3RSdW5Db21tYW5kICRmbl9Gb2xkZXIgKCdodnJ1bi0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpICRmbl9TaGEgJGZuX1ByZWZpeCAnSHZSdW5TaGEnKQp9CiMgUmVnaXN0ZXJzIHRoZSB0YXNrIChTWVNURU0sIGhpZ2hlc3QgcmlnaHRzLCBubyB0aW1lIGxpbWl0LCBvbmUgaW5zdGFuY2UgYXQgYSB0aW1lKSB1bmxlc3MgaXQgYWxyZWFkeSBydW5zIGV4YWN0bHkgdGhpcyBjb21tYW5kLgpmdW5jdGlvbiBSZWdpc3Rlci1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgW2Jvb2xdJGZuX0F0U3RhcnR1cCkgewogICAgJGZuX3RyaWdnZXJzID0gQCgpCiAgICBpZiAoJGZuX0F0U3RhcnR1cCkgeyAkZm5fdHJpZ2dlcnMgPSBAKE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtQXRTdGFydHVwKSB9CiAgICBSZWdpc3Rlci1Ib3N0UnVuVGFzayAkZm5fTmFtZSAkZm5fQ29tbWFuZCAkZm5fdHJpZ2dlcnMgJGZhbHNlCn0KIyBUcnVlIHdoZW4gYSBwcm9jZXNzIGhvbGRzIHRoZSBydW5uZXIncyBtdXRleC4KZnVuY3Rpb24gVGVzdC1PcFJ1bm5lclJ1bm5pbmcgeyByZXR1cm4gKFRlc3QtSG9zdFJ1blJ1bm5pbmcgJ0h5cGVyVicpIH0KIyBNYWtlcyB0aGUgcnVubmVyIHJlYWR5OiB0aGUgZm9sZGVyLCB0aGUgcGlubmVkIHJ1bm5lciBmaWxlIGFuZCB0aGUgc3RlcHMgZmlsZSwgYW5kIHRoZSB0YXNrLiBSZXR1cm5zICcnIHdoZW4gaXQgaXMsIGVsc2UgdGhlCiMgcmVhc29uIHRoZSBydW5uZXIgY2Fubm90IGJlIHVzZWQ6IGFsbF9zaWduZWQsIGZvbGRlcl9hY2wsIGZpbGVzX2NoYW5nZWQgb3Igbm90X2FybWVkLiBJdCBuZXZlciBzdGFydHMgdGhlIHJ1bm5lci4KZnVuY3Rpb24gSW5zdGFsbC1PcFJ1bm5lcihbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEsIFtzdHJpbmddJGZuX1N0ZXBzUHJlZml4LCBbc3RyaW5nXSRmbl9TdGVwc1RleHQsIFtzdHJpbmddJGZuX1N0ZXBzU2hhKSB7CiAgICAkZm5fcG9saWN5ID0gJycKICAgIHRyeSB7ICRmbl9wb2xpY3kgPSAoR2V0LUV4ZWN1dGlvblBvbGljeSAtU2NvcGUgTWFjaGluZVBvbGljeSkuVG9TdHJpbmcoKSB9IGNhdGNoIHsgJGZuX3BvbGljeSA9ICcnIH0KICAgIGlmICgkZm5fcG9saWN5IC1lcSAnQWxsU2lnbmVkJykgeyByZXR1cm4gJ2FsbF9zaWduZWQnIH0KICAgIGlmICgoR2V0LVNoYTI1NlRleHQgJGZuX1J1blRleHQpIC1uZSAkZm5fUnVuU2hhIC1vciAoJGZuX1N0ZXBzVGV4dCAtbmUgJycgLWFuZCAoR2V0LVNoYTI1NlRleHQgJGZuX1N0ZXBzVGV4dCkgLW5lICRmbl9TdGVwc1NoYSkpIHsgcmV0dXJuICdmaWxlc19jaGFuZ2VkJyB9CiAgICB0cnkgewogICAgICAgICRmbl9zdGF0ZSA9IEdldC1SdW5uZXJGb2xkZXJTdGF0ZQogICAgICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctUnVubmVyRm9sZGVyOyAkZm5fc3RhdGUgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUgfQogICAgICAgIGlmICgkZm5fc3RhdGUgLW5lICdvaycpIHsgcmV0dXJuICdmb2xkZXJfYWNsJyB9CiAgICAgICAgV3JpdGUtUnVubmVyRmlsZSAoJ2h2cnVuLScgKyAkZm5fUnVuU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgICAgIGlmICgkZm5fU3RlcHNUZXh0IC1uZSAnJykgeyBXcml0ZS1SdW5uZXJGaWxlICgkZm5fU3RlcHNQcmVmaXggKyAnLXN0ZXBzLScgKyAkZm5fU3RlcHNTaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wc20xJykgJGZuX1N0ZXBzVGV4dCAkZm5fU3RlcHNTaGEgfQogICAgICAgIFJlZ2lzdGVyLU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKSAoR2V0LVJ1bm5lckNvbW1hbmQgKEdldC1SdW5uZXJGb2xkZXIpICRmbl9SdW5TaGEgJycpICR0cnVlCiAgICB9IGNhdGNoIHsgcmV0dXJuICdub3RfYXJtZWQnIH0KICAgIHJldHVybiAnJwp9CiMgUnVucyB0aGUgcnVubmVyIHRhc2sgbm93LiBUaGUgcnVubmVyIGV4aXRzIGF0IG9uY2Ugd2hlbiBhbm90aGVyIHByb2Nlc3MgaG9sZHMgaXRzIG11dGV4LgpmdW5jdGlvbiBTdGFydC1PcFJ1bm5lciB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVJ1bm5lclRhc2tOYW1lKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFdhaXRzIHVwIHRvICRmbl9TZWNvbmRzIGZvciB0aGUgcnVubmVyIHRvIGFja25vd2xlZGdlIGFuIGVudHJ5IChpdCBzZXRzIGFja0F0KTsgdHJ1ZSB3aGVuIGl0IGRpZC4gQSBydW5uZXIgdGhhdCBpcyBmaW5pc2hpbmcgYXMgdGhlIGVudHJ5CiMgaXMgbWFkZSBkb2VzIG5vdCBzZWUgaXQsIHNvIHdoaWxlIG5vbmUgcnVucyB0aGUgdGFzayBpcyBzdGFydGVkIGFnYWluLgpmdW5jdGlvbiBXYWl0LU9wQWNrKFtzdHJpbmddJGZuX09wSWQsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKCRmbl9TZWNvbmRzKQogICAgJGZuX25leHQgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcygyKQogICAgd2hpbGUgKCR0cnVlKSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLU9wRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgJG51bGwgLW5lICRmbl9lLmFja0F0KSB7IHJldHVybiAkdHJ1ZSB9CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ2UgJGZuX3VudGlsKSB7IHJldHVybiAkZmFsc2UgfQogICAgICAgIGlmIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWdlICRmbl9uZXh0KSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LU9wUnVubmVyUnVubmluZykpIHsgJG51bGwgPSBTdGFydC1PcFJ1bm5lciB9CiAgICAgICAgICAgICRmbl9uZXh0ID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMikKICAgICAgICB9CiAgICAgICAgU3RhcnQtU2xlZXAgLU1pbGxpc2Vjb25kcyAyNTAKICAgIH0KfQojIFRoZSBzdGFydCBoYW5kc2hha2UgYWZ0ZXIgdGhlIGpvdXJuYWwgZW50cnkgZXhpc3RzIChjb250cmFjdCA2LjQpOiBhcm0gdGhlIHJ1bm5lciwgc3RhcnQgaXQsIHdhaXQgMTUgc2Vjb25kcyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBXaGVuIGl0IG5ldmVyIGNvbWVzIGFuZCB0aGUgcnVubmVyIGlzIG5vdCBydW5uaW5nLCB0aGUgc2NyaXB0IHJlbW92ZXMgaXRzIG93biBuZXZlci1hY2tub3dsZWRnZWQgZW50cnkgYW5kIGhvbGQKIyBhbmQgc2F5cyBzby4gUmV0dXJucyAnJyB3aGVuIHRoZSBvcGVyYXRpb24gaXMgc3RhcnRlZCwgZWxzZSB0aGUgcmVhc29uIChub3RoaW5nIHdhcyBzdGFydGVkKS4KZnVuY3Rpb24gU3RhcnQtT3BXaXRoUnVubmVyKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX1J1blRleHQsIFtzdHJpbmddJGZuX1J1blNoYSwgW3N0cmluZ10kZm5fU3RlcHNQcmVmaXgsIFtzdHJpbmddJGZuX1N0ZXBzVGV4dCwgW3N0cmluZ10kZm5fU3RlcHNTaGEpIHsKICAgICRmbl93aHkgPSBJbnN0YWxsLU9wUnVubmVyICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgJGZuX1N0ZXBzUHJlZml4ICRmbl9TdGVwc1RleHQgJGZuX1N0ZXBzU2hhCiAgICBpZiAoJGZuX3doeSAtZXEgJycpIHsKICAgICAgICBpZiAoLW5vdCAoU3RhcnQtT3BSdW5uZXIpKSB7ICRmbl93aHkgPSAnbm90X2FybWVkJyB9IGVsc2VpZiAoV2FpdC1PcEFjayAkZm5fT3BJZCAxNSkgeyByZXR1cm4gJycgfSBlbHNlIHsgJGZuX3doeSA9ICdub19hY2snIH0KICAgIH0KICAgICRmbl9teCA9IExvY2stT3BKb3VybmFsCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1PcEVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kICRudWxsIC1uZSAkZm5fZS5hY2tBdCkgeyByZXR1cm4gJycgfQogICAgICAgIGlmIChUZXN0LU9wUnVubmVyUnVubmluZykgeyByZXR1cm4gJycgfQogICAgICAgIFJlbW92ZS1PcFN1YktleSAoJ09wc1wnICsgJGZuX09wSWQpCiAgICAgICAgUmVtb3ZlLUhvc3RIb2xkICRmbl9PcElkCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9teCB9CiAgICByZXR1cm4gJGZuX3doeQp9CiMgVGhlIHN0YXJ0IGJvZHkgb2YgZXZlcnkgb3BlcmF0aW9uLXN0YXJ0aW5nIGFjdGlvbiAoY29udHJhY3QgNi40IGFuZCA3LjEpLCBzbyBubyBwYWNrYWdlIGNvcGllcyBpdC4gQ2FsbCBpdCB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzOgojICAgV3JpdGUtUmVzdWx0ICR0cnVlIChTdGFydC1Idk9wZXJhdGlvbiAnY3JlYXRlJyAndm1fY3JlYXRlJyAoR2V0LVRleHQgJHAgJ29wSWQnKSAoR2V0LVByb3AgJHAgJ19ob2xkJykgJG51bGwgQCgnZGlzaycsICd2bScpICRmbl9wYXJhbXMgJGZuX3N0ZXBzICdOb3RoaW5nIGhhcyBiZWVuIGNyZWF0ZWQgeWV0LicgJGZuX0h2UnVuVGV4dCAkZm5fSHZSdW5TaGEgJGZuX0h2U3RlcHNQcmVmaXggJGZuX0h2U3RlcHNUZXh0ICRmbl9IdlN0ZXBzU2hhKSAkbnVsbCAkbnVsbAojICRmbl9WbSBpcyB0aGUgVk0gb2JqZWN0IHRoZSBvcGVyYXRpb24gbmFtZXMsIG9yICRudWxsLiAkZm5fU3RlcHMgaXMgYSBsaXN0IG9mIHtuYW1lLCB0aXRsZSwgd3JpdGluZywgYXRvbWljLCBvbkZhaWwsIHJvbGxiYWNrfS4gVGhlIGJvZHkgaGFzCiMgZG9uZSBpdHMgY2hlY2tzIChzcGFjZSwgbmFtZXMsIGJ1c3kpIGJlZm9yZSB0aGlzIGNhbGwgYW5kIHJlZnVzZXMgd2l0aCBhIGNvZGUgb2YgdGhlIGNvbnRyYWN0J3MgNy4xIGxpc3QsIHNvIHRoZSByZWNvcmQgc2V0dGxlcyAibm90CiMgc3RhcnRlZCIuIFRoZSBib2R5IHBhc3NlcyB0aGUgcmVxdWVzdCdzIG9wSWQgYW5kIF9ob2xkIChhIGxpYnJhcnkgbmV2ZXIgcmVhZHMgJHApLiBUaGlzIGZ1bmN0aW9uIHdyaXRlcyB0aGUgaG9sZCBhbmQgdGhlbiB0aGUgZW50cnksIGFybXMgYW5kIHN0YXJ0cyB0aGUgcnVubmVyIGFuZCB3YWl0cyBmb3IgaXRzCiMgYWNrbm93bGVkZ2VtZW50LiBUaGUgc2FtZSBvcElkIGEgc2Vjb25kIHRpbWUgY2hhbmdlcyBub3RoaW5nIGFuZCBhbnN3ZXJzIGFscmVhZHlTdGFydGVkLiBJdCByZXR1cm5zIHRoZSBzdGFydCByZXN1bHQKIyB7b3BJZCwgam9iSWQsIHN0YXRlLCByZXZpc2lvbiwgZXBvY2gsIGFscmVhZHlTdGFydGVkfTsgdGhlIHJ1bm5lciBzdGFydHMgdGhlIFZNTVMgam9iLCBzbyBqb2JJZCBpcyBudWxsIGhlcmUuCmZ1bmN0aW9uIFN0YXJ0LUh2T3BlcmF0aW9uKFtzdHJpbmddJGZuX0tpbmQsIFtzdHJpbmddJGZuX0FjdGlvbiwgW3N0cmluZ10kZm5fT3BJZFRleHQsICRmbl9MaW1pdHMsICRmbl9WbSwgW3N0cmluZ1tdXSRmbl9QYXJ0cywgJGZuX1BhcmFtcywgJGZuX1N0ZXBzLCBbc3RyaW5nXSRmbl9TYWZlVGV4dCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhLCBbc3RyaW5nXSRmbl9TdGVwc1ByZWZpeCwgW3N0cmluZ10kZm5fU3RlcHNUZXh0LCBbc3RyaW5nXSRmbl9TdGVwc1NoYSkgewogICAgJGZuX29wSWQgPSBDb252ZXJ0VG8tR3VpZFRleHQgJGZuX09wSWRUZXh0CiAgICBpZiAoJGZuX29wSWQgLWVxICcnKSB7IFN0b3AtV2l0aCAnaW52YWxpZF9wYXJhbXMnICdUaGUgcmVxdWVzdCBkb2VzIG5vdCBjYXJyeSB0aGUgb3BlcmF0aW9uJydzIElELicgfQogICAgJGZuX3ZtSWQgPSAnJwogICAgJGZuX3ZtTmFtZSA9ICcnCiAgICBpZiAoJG51bGwgLW5lICRmbl9WbSkgeyAkZm5fdm1JZCA9IENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQ7ICRmbl92bU5hbWUgPSBbc3RyaW5nXSRmbl9WbS5OYW1lIH0KICAgICRmbl9tYWRlID0gTmV3LU9wSm91cm5hbCAkZm5fb3BJZCAkZm5fS2luZCAkZm5fQWN0aW9uICRmbl92bUlkICRmbl92bU5hbWUgJGZuX1BhcnRzICRmbl9QYXJhbXMgJGZuX1N0ZXBzICRmbl9TdGVwc1NoYSAkZm5fUnVuU2hhICRmbl9MaW1pdHMgJGZuX1NhZmVUZXh0CiAgICAkZm5fYWdhaW4gPSAoLW5vdCAkZm5fbWFkZS5jcmVhdGVkKQogICAgaWYgKC1ub3QgJGZuX2FnYWluKSB7CiAgICAgICAgJGZuX3doeSA9IFN0YXJ0LU9wV2l0aFJ1bm5lciAkZm5fb3BJZCAkZm5fUnVuVGV4dCAkZm5fUnVuU2hhICRmbl9TdGVwc1ByZWZpeCAkZm5fU3RlcHNUZXh0ICRmbl9TdGVwc1NoYQogICAgICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3J1bm5lcl91bmF2YWlsYWJsZScgKCdUaGUgSHlwZXItViBydW5uZXIgY291bGQgbm90IGJlIHN0YXJ0ZWQgb24gdGhpcyBjb21wdXRlciAoJyArICRmbl93aHkgKyAnKSwgc28gbm90aGluZyB3YXMgc3RhcnRlZC4nKSB9CiAgICB9CiAgICAkZm5fZSA9IFJlYWQtT3BFbnRyeSAkZm5fb3BJZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyAkZm5fZSA9ICRmbl9tYWRlLmVudHJ5IH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIG9wSWQgPSAkZm5fb3BJZAogICAgICAgIGpvYklkID0gJG51bGwKICAgICAgICBzdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICAgICAgcmV2aXNpb24gPSBbaW50XShHZXQtUHJvcCAkZm5fZSAncmV2aXNpb24nKQogICAgICAgIGVwb2NoID0gW2ludF0oR2V0LVByb3AgJGZuX2UgJ2Vwb2NoJykKICAgICAgICBhbHJlYWR5U3RhcnRlZCA9ICRmbl9hZ2FpbgogICAgfQp9CiMgV2hhdCB0aGUgcnVubmVyIGxvb2tzIGxpa2Ugbm93LCBmb3Igb3Bfc3RhdHVzIGFuZCBydW5uZXJfcmVwYWlyOiB7YXJtZWQsIGZvbGRlck9rLCB0YXNrUHJlc2VudCwgdGFza0VuYWJsZWQsIGZpbGVzT2ssIHJ1bm5pbmcsIHBpZCwKIyBodnJ1blNoYSwgam91cm5hbFZlcnNpb24sIHJlYXNvbn0uICRmbl9PcGVuIGlzIHdoZXRoZXIgYW4gZW50cnkgaXMgd2FpdGluZyBmb3IgdGhlIHJ1bm5lci4KZnVuY3Rpb24gR2V0LU9wUnVubmVyU3RhdGUoW2Jvb2xdJGZuX09wZW4pIHsKICAgICRmbl9mb2xkZXIgPSBHZXQtUnVubmVyRm9sZGVyU3RhdGUKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAoR2V0LVJ1bm5lclRhc2tOYW1lKQogICAgJGZuX3ByZXNlbnQgPSAoJG51bGwgLW5lICRmbl90YXNrKQogICAgJGZuX2VuYWJsZWQgPSAoJGZuX3ByZXNlbnQgLWFuZCAkZm5fdGFzay5TZXR0aW5ncy5FbmFibGVkIC1lcSAkdHJ1ZSkKICAgICRmbl9zaGEgPSAkbnVsbAogICAgJGZuX2ZpbGVzT2sgPSAkZmFsc2UKICAgIGlmICgkZm5fcHJlc2VudCAtYW5kIEAoJGZuX3Rhc2suQWN0aW9ucykuQ291bnQgLWVxIDEpIHsKICAgICAgICAkZm5fbSA9IFtyZWdleF06Ok1hdGNoKFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMsICJIdlJ1blNoYT0nKFswLTlhLWZdezY0fSknIikKICAgICAgICBpZiAoJGZuX20uU3VjY2VzcykgewogICAgICAgICAgICAkZm5fc2hhID0gJGZuX20uR3JvdXBzWzFdLlZhbHVlCiAgICAgICAgICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChHZXQtUnVubmVyRm9sZGVyKSAoJ2h2cnVuLScgKyAkZm5fc2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykKICAgICAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2ZpbGUgLVBhdGhUeXBlIExlYWYpIHsKICAgICAgICAgICAgICAgICRmbl9maWxlc09rID0gKChHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX2ZpbGUsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpKSAtZXEgJGZuX3NoYSkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9ydW5uaW5nID0gVGVzdC1PcFJ1bm5lclJ1bm5pbmcKICAgICRmbl9pbmZvID0gJG51bGwKICAgIHRyeSB7ICRmbl9pbmZvID0gUmVhZC1PcEpzb24gJycgJ1J1bm5lcicgfSBjYXRjaCB7ICRmbl9pbmZvID0gJG51bGwgfQogICAgJGZuX3Byb2NJZCA9ICRudWxsCiAgICBpZiAoJGZuX3J1bm5pbmcgLWFuZCAkbnVsbCAtbmUgJGZuX2luZm8pIHsgJGZuX3Byb2NJZCA9IEdldC1Qcm9wICRmbl9pbmZvICdwaWQnIH0KICAgICRmbl9yZWFzb24gPSAkbnVsbAogICAgaWYgKCRmbl9mb2xkZXIgLWVxICdhY2wnKSB7ICRmbl9yZWFzb24gPSAnZm9sZGVyX2FjbCcgfQogICAgZWxzZWlmICgkZm5fZm9sZGVyIC1lcSAnbWlzc2luZycgLW9yIC1ub3QgJGZuX3ByZXNlbnQpIHsgJGZuX3JlYXNvbiA9ICdub3RfYXJtZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZW5hYmxlZCkgeyAkZm5fcmVhc29uID0gJ3Rhc2tfZGlzYWJsZWQnIH0KICAgIGVsc2VpZiAoLW5vdCAkZm5fZmlsZXNPaykgeyAkZm5fcmVhc29uID0gJ2ZpbGVzX2NoYW5nZWQnIH0KICAgIGVsc2VpZiAoJGZuX09wZW4gLWFuZCAtbm90ICRmbl9ydW5uaW5nKSB7ICRmbl9yZWFzb24gPSAncnVubmVyX2RlYWQnIH0KICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7ICRmbl9yZWFzb24gPSAnYWxsX3NpZ25lZCcgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7CiAgICAgICAgYXJtZWQgPSAoJGZuX2ZvbGRlciAtbmUgJ21pc3NpbmcnIC1hbmQgJGZuX3ByZXNlbnQpCiAgICAgICAgZm9sZGVyT2sgPSAoJGZuX2ZvbGRlciAtZXEgJ29rJykKICAgICAgICB0YXNrUHJlc2VudCA9ICRmbl9wcmVzZW50CiAgICAgICAgdGFza0VuYWJsZWQgPSAkZm5fZW5hYmxlZAogICAgICAgIGZpbGVzT2sgPSAkZm5fZmlsZXNPawogICAgICAgIHJ1bm5pbmcgPSAkZm5fcnVubmluZwogICAgICAgIHBpZCA9ICRmbl9wcm9jSWQKICAgICAgICBodnJ1blNoYSA9ICRmbl9zaGEKICAgICAgICBqb3VybmFsVmVyc2lvbiA9IDEKICAgICAgICByZWFzb24gPSAkZm5fcmVhc29uCiAgICB9Cn0KCiMgV2hhdCBhIGd1ZXN0IHdyaXRlcyBpcyB1bnRydXN0ZWQgKEFEUi0wMTA0KTogdGV4dCBmcm9tIGEgZ3Vlc3QgaXMgY3V0IGFuZCBzdHJpcHBlZCwgYW5kIHRoZSBPUyBoaW50IGlzIGEgaGludCBvbmx5LgojIFRleHQgdGhhdCBjYW1lIGZyb20gYSBndWVzdCBvciBmcm9tIEh5cGVyLVYncyBvd24gd29yZHM6IGF0IG1vc3QgJGZuX01heCBjaGFyYWN0ZXJzLCBubyBjb250cm9sIGNoYXJhY3RlcnMuCmZ1bmN0aW9uIENvbnZlcnRUby1HdWVzdFRleHQoJGZuX3YsIFtpbnRdJGZuX01heCkgewogICAgaWYgKCRudWxsIC1lcSAkZm5fdikgeyByZXR1cm4gJycgfQogICAgJGZuX3NiID0gTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5TdHJpbmdCdWlsZGVyCiAgICBmb3JlYWNoICgkZm5fY2ggaW4gKFtzdHJpbmddJGZuX3YpLlRvQ2hhckFycmF5KCkpIHsKICAgICAgICBpZiAoW2NoYXJdOjpJc0NvbnRyb2woJGZuX2NoKSAtb3IgW2NoYXJdOjpJc1N1cnJvZ2F0ZSgkZm5fY2gpKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoJGZuX3NiLkxlbmd0aCAtZ2UgJGZuX01heCkgeyBicmVhayB9CiAgICAgICAgW3ZvaWRdJGZuX3NiLkFwcGVuZCgkZm5fY2gpCiAgICB9CiAgICByZXR1cm4gJGZuX3NiLlRvU3RyaW5nKCkuVHJpbSgpCn0KCiMgVGhlIGd1ZXN0J3Mga2V5LXZhbHVlIGl0ZW1zIGFzIHtDb250YWN0LCBJbnRyaW5zaWMsIEd1ZXN0fTogbmFtZXMgdG8gZGF0YSwgYXQgbW9zdCA2NCBpdGVtcyBlYWNoLCBlYWNoIHZhbHVlIGN1dCBhdCAyNTYKIyBjaGFyYWN0ZXJzLiBDb250YWN0IGlzIHRydWUgb25seSB3aGVuIHRoZSBLZXktVmFsdWUgUGFpciBFeGNoYW5nZSBpbnRlZ3JhdGlvbiBzZXJ2aWNlIGlzIE9LOyBvdGhlcndpc2UgYm90aCBsaXN0cyBhcmUgZW1wdHkuCmZ1bmN0aW9uIEdldC1HdWVzdEt2cCgkZm5fVm0pIHsKICAgICRmbl9vdXQgPSBAeyBDb250YWN0ID0gJGZhbHNlOyBJbnRyaW5zaWMgPSBAe307IEd1ZXN0ID0gQHt9IH0KICAgICRmbl9zdmMgPSBAKEh5cGVyLVZcR2V0LVZNSW50ZWdyYXRpb25TZXJ2aWNlIC1WTSAkZm5fVm0gLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKSAtY2VxICdLZXktVmFsdWUgUGFpciBFeGNoYW5nZScgfSkKICAgIGlmICgkZm5fc3ZjLkNvdW50IC1uZSAxIC1vciAoQ29udmVydFRvLUVudW1UZXh0ICRmbl9zdmNbMF0uUHJpbWFyeU9wZXJhdGlvbmFsU3RhdHVzKSAtbmUgJ29rJykgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fbnMgPSAncm9vdFx2aXJ0dWFsaXphdGlvblx2MicKICAgICRmbl93YW50ID0gKENvbnZlcnRUby1HdWlkVGV4dCAkZm5fVm0uSWQpCiAgICAkZm5fY3MgPSBAKEdldC1DaW1JbnN0YW5jZSAtTmFtZXNwYWNlICRmbl9ucyAtQ2xhc3NOYW1lIE1zdm1fQ29tcHV0ZXJTeXN0ZW0gfCBXaGVyZS1PYmplY3QgeyAoW3N0cmluZ10kXy5OYW1lKS5Ub0xvd2VySW52YXJpYW50KCkgLWNlcSAkZm5fd2FudCB9KQogICAgaWYgKCRmbl9jcy5Db3VudCAtbmUgMSkgeyByZXR1cm4gJGZuX291dCB9CiAgICAkZm5fa3ZwID0gQChHZXQtQ2ltQXNzb2NpYXRlZEluc3RhbmNlIC1JbnB1dE9iamVjdCAkZm5fY3NbMF0gLVJlc3VsdENsYXNzTmFtZSBNc3ZtX0t2cEV4Y2hhbmdlQ29tcG9uZW50KQogICAgaWYgKCRmbl9rdnAuQ291bnQgLWx0IDEpIHsgcmV0dXJuICRmbl9vdXQgfQogICAgJGZuX291dC5Db250YWN0ID0gJHRydWUKICAgIGZvcmVhY2ggKCRmbl9wYWlyIGluIEAoQCgnR3Vlc3RJbnRyaW5zaWNFeGNoYW5nZUl0ZW1zJywgJ0ludHJpbnNpYycpLCBAKCdHdWVzdEV4Y2hhbmdlSXRlbXMnLCAnR3Vlc3QnKSkpIHsKICAgICAgICAkZm5fY291bnQgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX3htbCBpbiBAKCRmbl9rdnBbMF0uKCRmbl9wYWlyWzBdKSkpIHsKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5feG1sIC1vciAkZm5fY291bnQgLWdlIDY0KSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX2NvdW50KysKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9kID0gW3htbF0oW3N0cmluZ10kZm5feG1sKQogICAgICAgICAgICAgICAgJGZuX24gPSAnJwogICAgICAgICAgICAgICAgJGZuX3YgPSAnJwogICAgICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3Byb3AgaW4gQCgkZm5fZC5JTlNUQU5DRS5QUk9QRVJUWSkpIHsKICAgICAgICAgICAgICAgICAgICBpZiAoW3N0cmluZ10kZm5fcHJvcC5OQU1FIC1jZXEgJ05hbWUnKSB7ICRmbl9uID0gW3N0cmluZ10kZm5fcHJvcC5Jbm5lclRleHQgfQogICAgICAgICAgICAgICAgICAgIGlmIChbc3RyaW5nXSRmbl9wcm9wLk5BTUUgLWNlcSAnRGF0YScpIHsgJGZuX3YgPSBbc3RyaW5nXSRmbl9wcm9wLklubmVyVGV4dCB9CiAgICAgICAgICAgICAgICB9CiAgICAgICAgICAgICAgICBpZiAoJGZuX24gLW5lICcnIC1hbmQgJGZuX24uTGVuZ3RoIC1sZSAyNTUpIHsgJGZuX291dFskZm5fcGFpclsxXV1bJGZuX25dID0gKENvbnZlcnRUby1HdWVzdFRleHQgJGZuX3YgMjU2KSB9CiAgICAgICAgICAgIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX291dAp9CgojIHdpbmRvd3MsIGxpbnV4IG9yIHVua25vd246IGEgaGludCBmcm9tIHRoZSBndWVzdCdzIG93biBPUyBuYW1lLCBub3RoaW5nIG1vcmUuIE91dCBvZiBjb250YWN0LCBpdCBpcyB1bmtub3duLgpmdW5jdGlvbiBHZXQtR3Vlc3RPc0hpbnQoJGZuX0t2cCkgewogICAgaWYgKC1ub3QgJGZuX0t2cC5Db250YWN0KSB7IHJldHVybiAndW5rbm93bicgfQogICAgJGZuX25hbWUgPSAnJwogICAgaWYgKCRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdPU05hbWUnKSkgeyAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX0t2cC5JbnRyaW5zaWNbJ09TTmFtZSddIH0KICAgIGlmICgkZm5fbmFtZS5TdGFydHNXaXRoKCdXaW5kb3dzJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkgLW9yICRmbl9LdnAuSW50cmluc2ljLkNvbnRhaW5zS2V5KCdQcm9kdWN0VHlwZScpKSB7IHJldHVybiAnd2luZG93cycgfQogICAgaWYgKCRmbl9uYW1lIC1uZSAnJykgeyByZXR1cm4gJ2xpbnV4JyB9CiAgICByZXR1cm4gJ3Vua25vd24nCn0KCiMgVHJ1c3QgYmV0d2VlbiBIeXBlci1WIGhvc3RzIChBRFItMDExNSBzZWN0aW9ucyAyLjMgYW5kIDIuNCkuIEEgZ3JhbnQgYWRkcyBhbm90aGVyIGhvc3QncyBjb21wdXRlciBhY2NvdW50IHRvIHRoaXMgY29tcHV0ZXIncwojIEh5cGVyLVYgQWRtaW5pc3RyYXRvcnMgZ3JvdXAgZm9yIHNvbWUgaG91cnMsIGFuZCBhIFNZU1RFTSB0YXNrIHRha2VzIGl0IG91dCBhZ2FpbiB3aGVuIHRoZSB0aW1lIGlzIHVwLiBBIGdyYW50IGlzIG9uZSByZWNvcmQKIyB1bmRlciBIS0xNOlxTT0ZUV0FSRVxFYXN5Uk1NXEh5cGVyVlxUcnVzdFw8Z3JhbnRJZD47IGFuIGVuZGVkIG9uZSBpcyBrZXB0IHVuZGVyIFRydXN0RW5kZWQgZm9yIDMwIGRheXMsIHNvIHRoYXQgdGhlIHNlcnZlcgojIHNlZXMgaXQgZW5kLiBFdmVyeSB3cml0ZSBpcyB1bmRlciBHbG9iYWxcRWFzeVJNTS1UcnVzdC4gT25seSBhIG1lbWJlciBFYXN5Uk1NIGFkZGVkIGl0c2VsZiBpcyBldmVyIHJlbW92ZWQuCiMgQ2FsbCB0aGVzZSB3aXRoIHBvc2l0aW9uYWwgYXJndW1lbnRzIG9ubHkuCgpmdW5jdGlvbiBHZXQtVHJ1c3RHcm91cFNpZCB7IHJldHVybiAnUy0xLTUtMzItNTc4JyB9CgojIFRoaXMgY29tcHV0ZXIgaW4gaXRzIGRvbWFpbi4gQSBkb21haW4gY29udHJvbGxlciBoYXMgbm8gbG9jYWwgZ3JvdXBzOiBhIG1lbWJlciBhZGRlZCB0aGVyZSB3b3VsZCBiZSBhZGRlZCBmb3IgdGhlIHdob2xlIGRvbWFpbi4KZnVuY3Rpb24gR2V0LVRydXN0RG9tYWluIHsKICAgICRmbl9jcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX0NvbXB1dGVyU3lzdGVtCiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgbWVtYmVyID0gKCRmbl9jcy5QYXJ0T2ZEb21haW4gLWVxICR0cnVlKQogICAgICAgIGNvbnRyb2xsZXIgPSAoW2ludF0oR2V0LVByb3AgJGZuX2NzICdEb21haW5Sb2xlJykgLWdlIDQpCiAgICAgICAgZG9tYWluID0gJChpZiAoJGZuX2NzLlBhcnRPZkRvbWFpbiAtZXEgJHRydWUpIHsgW3N0cmluZ10kZm5fY3MuRG9tYWluIH0gZWxzZSB7ICcnIH0pCiAgICAgICAgY29tcHV0ZXIgPSBbc3RyaW5nXSRmbl9jcy5OYW1lCiAgICB9Cn0KCiMgVGhlIGNvbXB1dGVyIGFjY291bnQgb2YgYSBuYW1lIGluIHRoaXMgY29tcHV0ZXIncyBvd24gZG9tYWluLCBhc2tlZCBvZiBBY3RpdmUgRGlyZWN0b3J5OiAkbnVsbCB3aGVuIHRoZXJlIGlzIG5vbmUuIEl0IHRocm93cwojIHdoZW4gdGhlIGRpcmVjdG9yeSBjYW5ub3QgYmUgYXNrZWQuIFRoZSBuYW1lIGlzIGNoZWNrZWQgYmVmb3JlIGl0IGdvZXMgaW50byB0aGUgc2VhcmNoLgpmdW5jdGlvbiBGaW5kLVRydXN0Q29tcHV0ZXIoW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9OYW1lIC1ub3RtYXRjaCAnXltBLVphLXowLTlfLV17MSwxNX0kJykgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX3NlYXJjaCA9IE5ldy1PYmplY3QgU3lzdGVtLkRpcmVjdG9yeVNlcnZpY2VzLkRpcmVjdG9yeVNlYXJjaGVyCiAgICB0cnkgewogICAgICAgICRmbl9zZWFyY2guRmlsdGVyID0gJygmKG9iamVjdENhdGVnb3J5PWNvbXB1dGVyKShzQU1BY2NvdW50TmFtZT0nICsgJGZuX05hbWUgKyAnJCkpJwogICAgICAgICRudWxsID0gJGZuX3NlYXJjaC5Qcm9wZXJ0aWVzVG9Mb2FkLkFkZCgnb2JqZWN0c2lkJykKICAgICAgICAkZm5faGl0ID0gJGZuX3NlYXJjaC5GaW5kT25lKCkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9oaXQpIHsgcmV0dXJuICRudWxsIH0KICAgICAgICAkZm5fc2lkID0gW1N5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyXTo6bmV3KFtieXRlW11dJGZuX2hpdC5Qcm9wZXJ0aWVzWydvYmplY3RzaWQnXVswXSwgMCkKICAgICAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IHNpZCA9ICRmbl9zaWQuVmFsdWUgfQogICAgfSBmaW5hbGx5IHsgJGZuX3NlYXJjaC5EaXNwb3NlKCkgfQp9CgojIFdoZXRoZXIgdGhlIGFjY291bnQgYSBwZWVyIHJlcG9ydGVkIGlzIHJlYWxseSB0aGF0IGNvbXB1dGVyJ3MgYWNjb3VudCBpbiB0aGlzIGRvbWFpbiAoIlNJRCB2ZXJpZmllZCBpbiBBRCIpLiBSZWZ1c2VzLCBlbHNlIHJldHVybnMuCmZ1bmN0aW9uIEFzc2VydC1UcnVzdFBlZXIoJGZuX1BlZXIpIHsKICAgICRmbl9kb21haW4gPSBHZXQtVHJ1c3REb21haW4KICAgIGlmICgtbm90ICRmbl9kb21haW4ubWVtYmVyKSB7IFN0b3AtV2l0aCAndHJ1c3Rfbm90X2RvbWFpbicgJ1RoaXMgY29tcHV0ZXIgaXMgbm90IGEgbWVtYmVyIG9mIGFuIEFjdGl2ZSBEaXJlY3RvcnkgZG9tYWluLiBUcnVzdCBiZXR3ZWVuIEh5cGVyLVYgaG9zdHMgbmVlZHMgb25lLicgfQogICAgaWYgKCRmbl9kb21haW4uY29udHJvbGxlcikgeyBTdG9wLVdpdGggJ3RydXN0X2RvbWFpbl9jb250cm9sbGVyJyAnVGhpcyBjb21wdXRlciBpcyBhIGRvbWFpbiBjb250cm9sbGVyLCB3aGVyZSB0aGUgZ3JvdXAgaXMgc2hhcmVkIGJ5IHRoZSB3aG9sZSBkb21haW4uIEVhc3lSTU0gZG9lcyBub3QgZ3JhbnQgdHJ1c3Qgb24gaXQuJyB9CiAgICAkZm5fbmFtZSA9IEdldC1UZXh0ICRmbl9QZWVyICduYW1lJwogICAgaWYgKC1ub3QgKEdldC1UZXh0ICRmbl9QZWVyICdkb21haW4nKS5FcXVhbHMoJGZuX2RvbWFpbi5kb21haW4sIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IFN0b3AtV2l0aCAnbm90X3NhbWVfZG9tYWluJyAnVGhlIHR3byBob3N0cyBhcmUgbm90IGluIHRoZSBzYW1lIEFjdGl2ZSBEaXJlY3RvcnkgZG9tYWluLicgfQogICAgaWYgKCRmbl9uYW1lLkVxdWFscygkZm5fZG9tYWluLmNvbXB1dGVyLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnQSBjb21wdXRlciBjYW5ub3QgYmUgdHJ1c3RlZCBieSBpdHNlbGYuJyB9CiAgICAkZm5fZm91bmQgPSAkbnVsbAogICAgdHJ5IHsgJGZuX2ZvdW5kID0gRmluZC1UcnVzdENvbXB1dGVyICRmbl9uYW1lIH0gY2F0Y2ggeyBTdG9wLVdpdGggJ3RydXN0X2FkX3VucmVhZGFibGUnICdBY3RpdmUgRGlyZWN0b3J5IGNvdWxkIG5vdCBiZSBhc2tlZCBmb3IgdGhlIG90aGVyIGNvbXB1dGVyJydzIGFjY291bnQuIENoZWNrIHRoYXQgdGhpcyBjb21wdXRlciByZWFjaGVzIGEgZG9tYWluIGNvbnRyb2xsZXIuJyB9CiAgICBpZiAoJG51bGwgLWVxICRmbl9mb3VuZCAtb3IgLW5vdCAoW3N0cmluZ10kZm5fZm91bmQuc2lkKS5FcXVhbHMoKEdldC1UZXh0ICRmbl9QZWVyICdzaWQnKSwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsKICAgICAgICBTdG9wLVdpdGggJ3RydXN0X3NpZF9taXNtYXRjaCcgJ0FjdGl2ZSBEaXJlY3RvcnknJ3MgYWNjb3VudCBmb3IgdGhlIG90aGVyIGNvbXB1dGVyIGlzIG5vdCB0aGUgb25lIHRoYXQgY29tcHV0ZXIgcmVwb3J0ZWQuIE5vdGhpbmcgd2FzIGNoYW5nZWQuJwogICAgfQp9CgojIFRoZSBtZW1iZXJzIG9mIEh5cGVyLVYgQWRtaW5pc3RyYXRvcnMsIGFzIHtzaWQsIG5hbWV9LiBSZWFkIHRocm91Z2ggQURTSSwgd2hpY2ggYWxzbyBsaXN0cyBhIG1lbWJlciB3aG9zZSBhY2NvdW50IGlzIGdvbmUuCmZ1bmN0aW9uIEdldC1UcnVzdE1lbWJlcnMgewogICAgJGZuX3NpZCA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXIgKEdldC1UcnVzdEdyb3VwU2lkKQogICAgJGZuX2dyb3VwID0gKCRmbl9zaWQuVHJhbnNsYXRlKFtTeXN0ZW0uU2VjdXJpdHkuUHJpbmNpcGFsLk5UQWNjb3VudF0pLlZhbHVlIC1zcGxpdCAnXFwnKVstMV0KICAgICRmbl9hZHNpID0gW0FEU0ldKCdXaW5OVDovLy4vJyArICRmbl9ncm91cCArICcsZ3JvdXAnKQogICAgZm9yZWFjaCAoJGZuX20gaW4gQCgkZm5fYWRzaS5wc2Jhc2UuSW52b2tlKCdNZW1iZXJzJykpKSB7CiAgICAgICAgJGZuX2J5dGVzID0gW2J5dGVbXV0kZm5fbS5HZXRUeXBlKCkuSW52b2tlTWVtYmVyKCdvYmplY3RTaWQnLCAnR2V0UHJvcGVydHknLCAkbnVsbCwgJGZuX20sICRudWxsKQogICAgICAgICRmbl9vbmUgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyICgkZm5fYnl0ZXMsIDApCiAgICAgICAgJGZuX25hbWUgPSAnJwogICAgICAgIHRyeSB7ICRmbl9uYW1lID0gJGZuX29uZS5UcmFuc2xhdGUoW1N5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuTlRBY2NvdW50XSkuVmFsdWUgfSBjYXRjaCB7ICRmbl9uYW1lID0gJycgfQogICAgICAgIFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBzaWQgPSAkZm5fb25lLlZhbHVlOyBuYW1lID0gJGZuX25hbWUgfQogICAgfQp9CmZ1bmN0aW9uIFRlc3QtVHJ1c3RNZW1iZXIoW3N0cmluZ10kZm5fU2lkKSB7CiAgICByZXR1cm4gKEAoR2V0LVRydXN0TWVtYmVycyB8IFdoZXJlLU9iamVjdCB7ICRfLnNpZCAtZXEgJGZuX1NpZCB9KS5Db3VudCAtZ3QgMCkKfQoKZnVuY3Rpb24gTG9jay1UcnVzdCB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdUcnVzdCcpIH0KZnVuY3Rpb24gVW5sb2NrLVRydXN0KCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQpmdW5jdGlvbiBJbml0aWFsaXplLVRydXN0UmVnaXN0cnkgewogICAgSW5pdGlhbGl6ZS1PcFJlZ2lzdHJ5CiAgICBOZXctT3BTdWJLZXkgJ1RydXN0JwogICAgTmV3LU9wU3ViS2V5ICdUcnVzdEVuZGVkJwp9CmZ1bmN0aW9uIFJlYWQtVHJ1c3QoW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuIChSZWFkLU9wSnNvbiAoJ1RydXN0XCcgKyAkZm5fSWQpICdncmFudCcpIH0KZnVuY3Rpb24gV3JpdGUtVHJ1c3QoJGZuX0cpIHsKICAgIE5ldy1PcFN1YktleSAoJ1RydXN0XCcgKyBbc3RyaW5nXSRmbl9HLmdyYW50SWQpCiAgICBTZXQtT3BWYWx1ZSAoJ1RydXN0XCcgKyBbc3RyaW5nXSRmbl9HLmdyYW50SWQpICdncmFudCcgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRyAtQ29tcHJlc3MgLURlcHRoIDUpCn0KZnVuY3Rpb24gR2V0LVRydXN0R3JhbnRzIHsKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1PcFN1YktleU5hbWVzICdUcnVzdCcpKSB7CiAgICAgICAgJGZuX2cgPSBSZWFkLVRydXN0ICRmbl9pZAogICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2cpIHsgJGZuX2cgfQogICAgfQp9CiMgR3JhbnRzIHRoYXQgYXJlIG92ZXIsIG5ld2VzdCBmaXJzdDsgdGhvc2Ugb2xkZXIgdGhhbiAzMCBkYXlzIGFyZSByZW1vdmVkIHdoZW4gJGZuX1BydW5lIGlzIHNldCAob25seSBhIGNoYW5nZSBkb2VzIHRoYXQpLgpmdW5jdGlvbiBHZXQtVHJ1c3RFbmRlZChbYm9vbF0kZm5fUHJ1bmUpIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtT3BTdWJLZXlOYW1lcyAnVHJ1c3RFbmRlZCcpKSB7CiAgICAgICAgJGZuX2cgPSBSZWFkLU9wSnNvbiAoJ1RydXN0RW5kZWRcJyArICRmbl9pZCkgJ2dyYW50JwogICAgICAgICRmbl9hdCA9IENvbnZlcnRUby1VdGNUaW1lIChHZXQtUHJvcCAkZm5fZyAnZW5kZWRBdCcpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYXQgLW9yIChbZGF0ZXRpbWVdOjpVdGNOb3cgLSAkZm5fYXQpLlRvdGFsRGF5cyAtZ3QgMzApIHsKICAgICAgICAgICAgaWYgKCRmbl9QcnVuZSkgeyBSZW1vdmUtT3BTdWJLZXkgKCdUcnVzdEVuZGVkXCcgKyAkZm5faWQpIH0KICAgICAgICAgICAgY29udGludWUKICAgICAgICB9CiAgICAgICAgJGZuX3Jvd3MgKz0gJGZuX2cKICAgIH0KICAgIHJldHVybiBAKCRmbl9yb3dzIHwgU29ydC1PYmplY3QgLVByb3BlcnR5IGVuZGVkQXQgLURlc2NlbmRpbmcgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAyMCkKfQoKZnVuY3Rpb24gR2V0LVRydXN0VGFza05hbWUoW3N0cmluZ10kZm5fSWQpIHsgcmV0dXJuICgnRWFzeVJNTSBIeXBlci1WIHRydXN0ICcgKyAkZm5fSWQuU3Vic3RyaW5nKDAsIDgpKSB9CmZ1bmN0aW9uIEdldC1UcnVzdEZpbGVOYW1lKFtzdHJpbmddJGZuX1NoYSkgeyByZXR1cm4gKCd0cnVzdC1leHBpcnktJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSB9CgojIFRoZSBleHBpcnkgdGFzazogYXQgdGhlIGRlYWRsaW5lLCB0aGVuIGV2ZXJ5IDE1IG1pbnV0ZXMgKHdoaWxlIGEgaG9sZCBkZWZlcnMgaXQpLCBhbmQgYXQgZXZlcnkgc3RhcnQgb2YgdGhlIGNvbXB1dGVyLiBUaGUKIyBydW5uZXIgaXMgcGlubmVkIGJ5IGl0cyBTSEEtMjU2IGluIHRoZSB0YXNrJ3MgY29tbWFuZCwgYXMgZXZlcnkgRWFzeVJNTSB0YXNrJ3MgaXMuIFJlZ2lzdGVyaW5nIGFnYWluIHJlcGxhY2VzIGl0IGF0IG9uY2UuCmZ1bmN0aW9uIFJlZ2lzdGVyLVRydXN0VGFzayhbc3RyaW5nXSRmbl9JZCwgW2RhdGV0aW1lXSRmbl9BdCwgW3N0cmluZ10kZm5fUnVuVGV4dCwgW3N0cmluZ10kZm5fUnVuU2hhKSB7CiAgICAkZm5fc3RhdGUgPSBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdUcnVzdCcKICAgIGlmICgkZm5fc3RhdGUgLWVxICdtaXNzaW5nJykgeyBOZXctSG9zdFJ1bkZvbGRlciAnVHJ1c3QnOyAkZm5fc3RhdGUgPSBHZXQtSG9zdFJ1bkZvbGRlclN0YXRlICdUcnVzdCcgfQogICAgaWYgKCRmbl9zdGF0ZSAtbmUgJ29rJykgeyB0aHJvdyAndGhlIGZvbGRlciBvZiB0aGUgZXhwaXJ5IHNjcmlwdCBoYXMgYW4gYWNjZXNzIGxpc3QgRWFzeVJNTSBkaWQgbm90IHNldCcgfQogICAgaWYgKChHZXQtU2hhMjU2VGV4dCAkZm5fUnVuVGV4dCkgLW5lICRmbl9SdW5TaGEpIHsgdGhyb3cgJ3RoZSBleHBpcnkgc2NyaXB0IGlzIG5vdCB0aGUgb25lIHRoZSBzZXJ2ZXIgcGlubmVkJyB9CiAgICAkZm5fZmlsZSA9IEdldC1UcnVzdEZpbGVOYW1lICRmbl9SdW5TaGEKICAgIFdyaXRlLUhvc3RSdW5GaWxlICdUcnVzdCcgJGZuX2ZpbGUgJGZuX1J1blRleHQgJGZuX1J1blNoYQogICAgJGZuX2NtZCA9IEdldC1Ib3N0UnVuQ29tbWFuZCAoR2V0LUhvc3RSdW5Gb2xkZXIgJ1RydXN0JykgJGZuX2ZpbGUgJGZuX1J1blNoYSAoJ35UcnVzdEdyYW50SWQ9JycnICsgJGZuX0lkICsgJycnOycpICdUcnVzdFJ1blNoYScKICAgICRmbl9leGUgPSBKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ1dpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAkZm5fYWN0aW9uID0gTmV3LVNjaGVkdWxlZFRhc2tBY3Rpb24gLUV4ZWN1dGUgJGZuX2V4ZSAtQXJndW1lbnQgKEdldC1UYXNrQXJndW1lbnRzICRmbl9jbWQpCiAgICAkZm5fcHJpbmNpcGFsID0gTmV3LVNjaGVkdWxlZFRhc2tQcmluY2lwYWwgLVVzZXJJZCAnUy0xLTUtMTgnIC1Mb2dvblR5cGUgU2VydmljZUFjY291bnQgLVJ1bkxldmVsIEhpZ2hlc3QKICAgICRmbl9zZXR0aW5ncyA9IE5ldy1TY2hlZHVsZWRUYXNrU2V0dGluZ3NTZXQgLU11bHRpcGxlSW5zdGFuY2VzIElnbm9yZU5ldyAtRXhlY3V0aW9uVGltZUxpbWl0IChOZXctVGltZVNwYW4gLU1pbnV0ZXMgMTApIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMgLVN0YXJ0V2hlbkF2YWlsYWJsZQogICAgJGZuX2F0U3RhcnQgPSBOZXctU2NoZWR1bGVkVGFza1RyaWdnZXIgLUF0U3RhcnR1cAogICAgJGZuX2R1ZSA9IE5ldy1TY2hlZHVsZWRUYXNrVHJpZ2dlciAtT25jZSAtQXQgJGZuX0F0LlRvTG9jYWxUaW1lKCkgLVJlcGV0aXRpb25JbnRlcnZhbCAoTmV3LVRpbWVTcGFuIC1NaW51dGVzIDE1KSAtUmVwZXRpdGlvbkR1cmF0aW9uIChOZXctVGltZVNwYW4gLURheXMgMzY1MCkKICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1UcnVzdFRhc2tOYW1lICRmbl9JZCkgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1UcmlnZ2VyIEAoJGZuX2F0U3RhcnQsICRmbl9kdWUpIC1Gb3JjZQp9CiMgUmVtb3ZlcyB0aGUgZ3JhbnQncyB0YXNrLCBhbmQgdGhlIGV4cGlyeSBmaWxlcyBhbmQgZm9sZGVyIHdoZW4gbm8gZ3JhbnQgaXMgbGVmdC4KZnVuY3Rpb24gUmVtb3ZlLVRydXN0VGFzayhbc3RyaW5nXSRmbl9JZCkgewogICAgaWYgKEAoR2V0LU9wU3ViS2V5TmFtZXMgJ1RydXN0JykuQ291bnQgLWVxIDApIHsKICAgICAgICAkZm5fZm9sZGVyID0gR2V0LUhvc3RSdW5Gb2xkZXIgJ1RydXN0JwogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2ZvbGRlciAtRmlsZSAtRmlsdGVyICd0cnVzdC1leHBpcnktKi5wczEnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkbnVsbCA9IFJlbW92ZS1Ib3N0UnVuRmlsZSAnVHJ1c3QnICRmbl9mLkZ1bGxOYW1lIH0KICAgICAgICAkbnVsbCA9IFJlbW92ZS1Ib3N0UnVuRmlsZSAnVHJ1c3QnICRmbl9mb2xkZXIKICAgIH0KICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1UcnVzdFRhc2tOYW1lICRmbl9JZCkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFRoZSBkcnkgcnVuOiB0aGUgdGFzayBpcyBzdGFydGVkIG9uY2UgYW5kIG11c3QgcmVjb3JkIHRoYXQgaXQgcmFuLCByZWFkIHRoZSBncmFudCBhbmQgcmVhZCB0aGUgZ3JvdXAuIFRoZSBjYWxsZXIgZG9lcyBub3QKIyBob2xkIHRoZSB0cnVzdCBsb2NrLCBvciB0aGUgdGFzayBjb3VsZCBub3QgdGFrZSBpdC4KZnVuY3Rpb24gVGVzdC1UcnVzdFRhc2tSdW5zKFtzdHJpbmddJGZuX0lkKSB7CiAgICB0cnkgeyBTdGFydC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAoR2V0LVRydXN0VGFza05hbWUgJGZuX0lkKSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICAkZm5fdW50aWwgPSBbZGF0ZXRpbWVdOjpVdGNOb3cuQWRkU2Vjb25kcyg0NSkKICAgIHdoaWxlIChbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICRmbl91bnRpbCkgewogICAgICAgICRmbl9nID0gJG51bGwKICAgICAgICB0cnkgeyAkZm5fZyA9IFJlYWQtVHJ1c3QgJGZuX0lkIH0gY2F0Y2ggeyAkZm5fZyA9ICRudWxsIH0KICAgICAgICBpZiAoJG51bGwgLW5lIChHZXQtUHJvcCAkZm5fZyAncHJvYmVkQXQnKSkgeyByZXR1cm4gJHRydWUgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1NaWxsaXNlY29uZHMgNTAwCiAgICB9CiAgICByZXR1cm4gJGZhbHNlCn0KCiMgVGFrZXMgdGhlIGdyYW50J3MgbWVtYmVyIG91dCAob25seSBvbmUgRWFzeVJNTSBhZGRlZCksIGtlZXBzIHRoZSBncmFudCBhcyBlbmRlZCBhbmQgcmVtb3ZlcyBpdHMgdGFzay4gJGZuX0hvdyBpcyBleHBpcmVkIG9yCiMgcmV2b2tlZC4gVGhlIGNhbGxlciBob2xkcyB0aGUgdHJ1c3QgbG9jay4gUmV0dXJucyAnJyBvciB3aHkgdGhlIG1lbWJlciBjb3VsZCBub3QgYmUgcmVtb3ZlZCAodGhlIGdyYW50IHRoZW4gc3RheXMpLgpmdW5jdGlvbiBSZW1vdmUtVHJ1c3RHcmFudCgkZm5fRywgW3N0cmluZ10kZm5fSG93KSB7CiAgICAkZm5fcmVtb3ZlZCA9ICRmYWxzZQogICAgaWYgKChHZXQtUHJvcCAkZm5fRyAnYWRkZWQnKSAtZXEgJHRydWUpIHsKICAgICAgICAkZm5fc2lkID0gW3N0cmluZ10kZm5fRy5wZWVyU2lkCiAgICAgICAgJGZuX3doeSA9ICcnCiAgICAgICAgaWYgKFRlc3QtVHJ1c3RNZW1iZXIgJGZuX3NpZCkgewogICAgICAgICAgICB0cnkgeyBSZW1vdmUtTG9jYWxHcm91cE1lbWJlciAtU0lEIChHZXQtVHJ1c3RHcm91cFNpZCkgLU1lbWJlciAkZm5fc2lkIC1FcnJvckFjdGlvbiBTdG9wOyAkZm5fcmVtb3ZlZCA9ICR0cnVlIH0gY2F0Y2ggeyAkZm5fd2h5ID0gW3N0cmluZ10kXy5FeGNlcHRpb24uTWVzc2FnZSB9CiAgICAgICAgICAgIGlmIChUZXN0LVRydXN0TWVtYmVyICRmbl9zaWQpIHsKICAgICAgICAgICAgICAgIGlmICgkZm5fd2h5IC1lcSAnJykgeyAkZm5fd2h5ID0gJ3RoZSBhY2NvdW50IGlzIHN0aWxsIGEgbWVtYmVyJyB9CiAgICAgICAgICAgICAgICBTZXQtUHJvcCAkZm5fRyAnbGFzdEVycm9yJyAkZm5fd2h5CiAgICAgICAgICAgICAgICBXcml0ZS1UcnVzdCAkZm5fRwogICAgICAgICAgICAgICAgcmV0dXJuICRmbl93aHkKICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgICRmbl9pZCA9IFtzdHJpbmddJGZuX0cuZ3JhbnRJZAogICAgU2V0LVByb3AgJGZuX0cgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgIFNldC1Qcm9wICRmbl9HICdob3cnICRmbl9Ib3cKICAgIFNldC1Qcm9wICRmbl9HICdyZW1vdmVkTWVtYmVyJyAkZm5fcmVtb3ZlZAogICAgU2V0LVByb3AgJGZuX0cgJ2xhc3RFcnJvcicgJG51bGwKICAgIE5ldy1PcFN1YktleSAoJ1RydXN0RW5kZWRcJyArICRmbl9pZCkKICAgIFNldC1PcFZhbHVlICgnVHJ1c3RFbmRlZFwnICsgJGZuX2lkKSAnZ3JhbnQnIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0cgLUNvbXByZXNzIC1EZXB0aCA1KQogICAgUmVtb3ZlLU9wU3ViS2V5ICgnVHJ1c3RcJyArICRmbl9pZCkKICAgIFJlbW92ZS1UcnVzdFRhc2sgJGZuX2lkCiAgICByZXR1cm4gJycKfQoKIyBUaGUgZXhwaXJ5IHRhc2sncyB3aG9sZSB3b3JrLiBBIGxpdmUgSHlwZXItViBob2xkIGRlZmVycyBpdCwgc28gdGhhdCBhIHRydXN0IG5ldmVyIGVuZHMgaW4gdGhlIG1pZGRsZSBvZiBhIG1vdmU7IHRoZSBob2xkIGlzCiMgcmVhZCBhbmQgdGhlIG1lbWJlciByZW1vdmVkIHVuZGVyIHRoZSBqb3VybmFsJ3MgbXV0ZXgsIHNvIHRoYXQgbm8gb3BlcmF0aW9uIHN0YXJ0cyBiZXR3ZWVuIHRoZSB0d28uCmZ1bmN0aW9uIEludm9rZS1UcnVzdEV4cGlyeShbc3RyaW5nXSRmbl9JZCkgewogICAgJGZuX214ID0gTG9jay1UcnVzdAogICAgdHJ5IHsKICAgICAgICAkZm5fZyA9IFJlYWQtVHJ1c3QgJGZuX0lkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZykgeyBSZW1vdmUtVHJ1c3RUYXNrICRmbl9JZDsgcmV0dXJuIH0KICAgICAgICBpZiAoJG51bGwgLWVxIChHZXQtUHJvcCAkZm5fZyAncHJvYmVkQXQnKSkgewogICAgICAgICAgICAkbnVsbCA9IEAoR2V0LVRydXN0TWVtYmVycykKICAgICAgICAgICAgU2V0LVByb3AgJGZuX2cgJ3Byb2JlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgICAgIFdyaXRlLVRydXN0ICRmbl9nCiAgICAgICAgfQogICAgICAgICRmbl9lbmQgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fZy5leHBpcmVzQXQKICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lbmQgLWFuZCBbZGF0ZXRpbWVdOjpVdGNOb3cgLWx0ICRmbl9lbmQpIHsgcmV0dXJuIH0KICAgICAgICAkZm5fam91cm5hbCA9IExvY2stT3BKb3VybmFsCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgaWYgKFRlc3QtSG9zdEhvbGQpIHsKICAgICAgICAgICAgICAgIFNldC1Qcm9wICRmbl9nICdkZWZlcnJlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgICAgICAgICBXcml0ZS1UcnVzdCAkZm5fZwogICAgICAgICAgICAgICAgcmV0dXJuCiAgICAgICAgICAgIH0KICAgICAgICAgICAgJG51bGwgPSBSZW1vdmUtVHJ1c3RHcmFudCAkZm5fZyAnZXhwaXJlZCcKICAgICAgICB9IGZpbmFsbHkgeyBVbmxvY2stT3BKb3VybmFsICRmbl9qb3VybmFsIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1UcnVzdCAkZm5fbXggfQp9CgojIEFkZHMgdGhlIHBlZXIgZm9yICRmbl9Ib3VycyBob3Vycywgb3IgZXh0ZW5kcyB0aGUgbGl2ZSBncmFudCBvZiB0aGUgc2FtZSBhY2NvdW50LiBUaGUgcmVjb3JkIGlzIHdyaXR0ZW4gZmlyc3QsIHRoZSBleHBpcnkgaXMgYXJtZWQKIyBhbmQgcHJvdmVuIGJ5IGEgZHJ5IHJ1biwgYW5kIG9ubHkgdGhlbiBpcyB0aGUgbWVtYmVyIGFkZGVkOiBhIG1lbWJlciBpcyBuZXZlciBhZGRlZCB0aGF0IG5vdGhpbmcgd291bGQgdGFrZSBvdXQgYWdhaW4uCmZ1bmN0aW9uIEFkZC1UcnVzdEdyYW50KFtzdHJpbmddJGZuX1BlZXJTaWQsIFtzdHJpbmddJGZuX1BlZXJOYW1lLCBbc3RyaW5nXSRmbl9QZWVyRGV2aWNlSWQsIFtzdHJpbmddJGZuX0dyYW50SWQsIFtpbnRdJGZuX0hvdXJzLCBbc3RyaW5nXSRmbl9SdW5UZXh0LCBbc3RyaW5nXSRmbl9SdW5TaGEpIHsKICAgICRmbl9wb2xpY3kgPSAnJwogICAgdHJ5IHsgJGZuX3BvbGljeSA9IChHZXQtRXhlY3V0aW9uUG9saWN5IC1TY29wZSBNYWNoaW5lUG9saWN5KS5Ub1N0cmluZygpIH0gY2F0Y2ggeyAkZm5fcG9saWN5ID0gJycgfQogICAgaWYgKCRmbl9wb2xpY3kgLWVxICdBbGxTaWduZWQnKSB7IFN0b3AtV2l0aCAndHJ1c3RfdW5hdmFpbGFibGUnICdBIHBvbGljeSBvbiB0aGlzIGNvbXB1dGVyIGFsbG93cyBzaWduZWQgc2NyaXB0cyBvbmx5LCBzbyB0aGUgdHJ1c3QgY291bGQgbm90IGJlIGVuZGVkIGJ5IGl0c2VsZi4gTm90aGluZyB3YXMgY2hhbmdlZC4nIH0KICAgICRmbl9teCA9IExvY2stVHJ1c3QKICAgIHRyeSB7CiAgICAgICAgSW5pdGlhbGl6ZS1UcnVzdFJlZ2lzdHJ5CiAgICAgICAgJG51bGwgPSBHZXQtVHJ1c3RFbmRlZCAkdHJ1ZQogICAgICAgICRmbl9vbGQgPSBAKEdldC1UcnVzdEdyYW50cyB8IFdoZXJlLU9iamVjdCB7IFtzdHJpbmddJF8ucGVlclNpZCAtZXEgJGZuX1BlZXJTaWQgfSkgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAxCiAgICAgICAgJGZuX2VuZCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRIb3VycygkZm5fSG91cnMpCiAgICAgICAgJGZuX2JlZm9yZSA9ICRudWxsCiAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fb2xkKSB7CiAgICAgICAgICAgICRmbl9iZWZvcmUgPSBDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX29sZCAtQ29tcHJlc3MgLURlcHRoIDUKICAgICAgICAgICAgJGZuX2cgPSAkZm5fb2xkCiAgICAgICAgICAgICRmbl93YXMgPSBDb252ZXJ0VG8tVXRjVGltZSAkZm5fZy5leHBpcmVzQXQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fd2FzIC1hbmQgJGZuX3dhcyAtZ3QgJGZuX2VuZCkgeyAkZm5fZW5kID0gJGZuX3dhcyB9CiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9nICdleHBpcmVzQXQnIChDb252ZXJ0VG8tVGltZVRleHQgJGZuX2VuZCkKICAgICAgICAgICAgU2V0LVByb3AgJGZuX2cgJ3Byb2JlZEF0JyAkbnVsbAogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZyAnZGVmZXJyZWRBdCcgJG51bGwKICAgICAgICB9IGVsc2UgewogICAgICAgICAgICBpZiAoJG51bGwgLW5lIChSZWFkLVRydXN0ICRmbl9HcmFudElkKSkgeyBTdG9wLVdpdGggJ2ludmFsaWRfcGFyYW1zJyAnVGhpcyBncmFudCB3YXMgYWxyZWFkeSByZXF1ZXN0ZWQgZm9yIGFub3RoZXIgY29tcHV0ZXIuJyB9CiAgICAgICAgICAgICRmbl9nID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgICAgICAgICBncmFudElkID0gJGZuX0dyYW50SWQKICAgICAgICAgICAgICAgIHBlZXJEZXZpY2VJZCA9ICRmbl9QZWVyRGV2aWNlSWQKICAgICAgICAgICAgICAgIHBlZXJOYW1lID0gJGZuX1BlZXJOYW1lCiAgICAgICAgICAgICAgICBwZWVyU2lkID0gJGZuX1BlZXJTaWQKICAgICAgICAgICAgICAgIGNyZWF0ZWRBdCA9IChHZXQtTm93VGV4dCkKICAgICAgICAgICAgICAgIGV4cGlyZXNBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgJGZuX2VuZCkKICAgICAgICAgICAgICAgIGFkZGVkID0gKC1ub3QgKFRlc3QtVHJ1c3RNZW1iZXIgJGZuX1BlZXJTaWQpKQogICAgICAgICAgICAgICAgcHJvYmVkQXQgPSAkbnVsbAogICAgICAgICAgICAgICAgZGVmZXJyZWRBdCA9ICRudWxsCiAgICAgICAgICAgICAgICBsYXN0RXJyb3IgPSAkbnVsbAogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIFdyaXRlLVRydXN0ICRmbl9nCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stVHJ1c3QgJGZuX214IH0KICAgICRmbl9pZCA9IFtzdHJpbmddJGZuX2cuZ3JhbnRJZAogICAgJGZuX3doeSA9ICcnCiAgICB0cnkgeyBSZWdpc3Rlci1UcnVzdFRhc2sgJGZuX2lkICRmbl9lbmQgJGZuX1J1blRleHQgJGZuX1J1blNoYSB9IGNhdGNoIHsgJGZuX3doeSA9IFtzdHJpbmddJF8uRXhjZXB0aW9uLk1lc3NhZ2UgfQogICAgaWYgKCRmbl93aHkgLWVxICcnIC1hbmQgLW5vdCAoVGVzdC1UcnVzdFRhc2tSdW5zICRmbl9pZCkpIHsgJGZuX3doeSA9ICdpdHMgdGVzdCBydW4gZGlkIG5vdCBhbnN3ZXInIH0KICAgIGlmICgkZm5fd2h5IC1lcSAnJykgewogICAgICAgIHRyeSB7CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LVRydXN0TWVtYmVyICRmbl9QZWVyU2lkKSkgeyBBZGQtTG9jYWxHcm91cE1lbWJlciAtU0lEIChHZXQtVHJ1c3RHcm91cFNpZCkgLU1lbWJlciAkZm5fUGVlclNpZCAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAgICAgfSBjYXRjaCB7ICRmbl93aHkgPSAndGhlIGFjY291bnQgY291bGQgbm90IGJlIGFkZGVkOiAnICsgJF8uRXhjZXB0aW9uLk1lc3NhZ2UgfQogICAgfQogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7CiAgICAgICAgJGZuX214ID0gTG9jay1UcnVzdAogICAgICAgIHRyeSB7CiAgICAgICAgICAgICMgQW4gZXh0ZW5zaW9uIHRoYXQgZmFpbGVkIGxlYXZlcyB0aGUgZ3JhbnQgYXMgaXQgd2FzOyBhIG5ldyBncmFudCBsZWF2ZXMgbm90aGluZy4KICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fYmVmb3JlKSB7CiAgICAgICAgICAgICAgICAkZm5fd2FzID0gQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgJGZuX2JlZm9yZQogICAgICAgICAgICAgICAgV3JpdGUtVHJ1c3QgJGZuX3dhcwogICAgICAgICAgICAgICAgdHJ5IHsgUmVnaXN0ZXItVHJ1c3RUYXNrICRmbl9pZCAoQ29udmVydFRvLVV0Y1RpbWUgJGZuX3dhcy5leHBpcmVzQXQpICRmbl9SdW5UZXh0ICRmbl9SdW5TaGEgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICB9IGVsc2UgewogICAgICAgICAgICAgICAgUmVtb3ZlLU9wU3ViS2V5ICgnVHJ1c3RcJyArICRmbl9pZCkKICAgICAgICAgICAgICAgIFJlbW92ZS1UcnVzdFRhc2sgJGZuX2lkCiAgICAgICAgICAgIH0KICAgICAgICB9IGZpbmFsbHkgeyBVbmxvY2stVHJ1c3QgJGZuX214IH0KICAgICAgICBTdG9wLVdpdGggJ3RydXN0X3VuYXZhaWxhYmxlJyAoJ1RoZSB0cnVzdCBjb3VsZCBub3QgYmUgc2V0IHVwIHNvIHRoYXQgaXQgZW5kcyBieSBpdHNlbGYgKCcgKyAkZm5fd2h5ICsgJyksIHNvIG5vdGhpbmcgd2FzIGNoYW5nZWQuJykKICAgIH0KICAgIHJldHVybiBbb3JkZXJlZF1AewogICAgICAgIGRvbmUgPSAkdHJ1ZQogICAgICAgIGdyYW50SWQgPSAkZm5faWQKICAgICAgICBwZWVyTmFtZSA9ICRmbl9QZWVyTmFtZQogICAgICAgIHBlZXJTaWQgPSAkZm5fUGVlclNpZAogICAgICAgIGV4cGlyZXNBdCA9IChDb252ZXJ0VG8tVGltZVRleHQgJGZuX2VuZCkKICAgICAgICBhZGRlZCA9ICgoR2V0LVByb3AgJGZuX2cgJ2FkZGVkJykgLWVxICR0cnVlKQogICAgICAgIGV4dGVuZGVkID0gKCRudWxsIC1uZSAkZm5fYmVmb3JlKQogICAgfQp9CgojIEVuZHMgYSBncmFudCBub3cuIFRoZSBncmFudCBtdXN0IGJlIHRoZSBuYW1lZCBjb21wdXRlcidzOiB0aGUgc2VydmVyIGNoZWNrZWQgdGhhdCBubyBtb3ZlIGJldHdlZW4gdGhlIHR3byBpcyBvcGVuLgpmdW5jdGlvbiBJbnZva2UtVHJ1c3RSZXZva2UoW3N0cmluZ10kZm5fR3JhbnRJZCwgW3N0cmluZ10kZm5fUGVlckRldmljZUlkKSB7CiAgICAkZm5fbXggPSBMb2NrLVRydXN0CiAgICB0cnkgewogICAgICAgICRmbl9nID0gUmVhZC1UcnVzdCAkZm5fR3JhbnRJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2cgLW9yIFtzdHJpbmddJGZuX2cucGVlckRldmljZUlkIC1uZSAkZm5fUGVlckRldmljZUlkKSB7IFN0b3AtV2l0aCAndHJ1c3RfZ29uZScgJ1RoYXQgdHJ1c3QgaXMgbm90IHRoZXJlIGFueSBtb3JlLiBJdCBtYXkgaGF2ZSBlbmRlZC4nIH0KICAgICAgICAkZm5fd2h5ID0gUmVtb3ZlLVRydXN0R3JhbnQgJGZuX2cgJ3Jldm9rZWQnCiAgICAgICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlIGFjY291bnQgY291bGQgbm90IGJlIHJlbW92ZWQgZnJvbSBIeXBlci1WIEFkbWluaXN0cmF0b3JzOiAnICsgJGZuX3doeSkgfQogICAgICAgIHJldHVybiBbb3JkZXJlZF1AeyBkb25lID0gJHRydWU7IGdyYW50SWQgPSAkZm5fR3JhbnRJZDsgcGVlck5hbWUgPSBbc3RyaW5nXSRmbl9nLnBlZXJOYW1lOyBwZWVyU2lkID0gW3N0cmluZ10kZm5fZy5wZWVyU2lkOyByZW1vdmVkID0gKChHZXQtUHJvcCAkZm5fZyAncmVtb3ZlZE1lbWJlcicpIC1lcSAkdHJ1ZSkgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLVRydXN0ICRmbl9teCB9Cn0KCiMgLS0tLSBtaWdyYXRpb24gc2V0dGluZ3MgKHNlY3Rpb24gMi40KSAtLS0tCmZ1bmN0aW9uIEdldC1NaWdyYXRpb25SdWxlTmFtZXMgeyByZXR1cm4gQCgnRlBTLVNNQi1Jbi1UQ1AnLCAnVklSVC1NSUdMLUluLVRDUC1Ob1Njb3BlJykgfQpmdW5jdGlvbiBHZXQtTWlncmF0aW9uUnVsZShbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICByZXR1cm4gKEAoR2V0LU5ldEZpcmV3YWxsUnVsZSAtTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfCBTZWxlY3QtT2JqZWN0IC1GaXJzdCAxKQp9CiMgV2hldGhlciBhIHJ1bGUgaXMgZW5hYmxlZCwgb3IgJG51bGwgd2hlbiB0aGUgY29tcHV0ZXIgZG9lcyBub3QgaGF2ZSBpdC4KZnVuY3Rpb24gR2V0LU1pZ3JhdGlvblJ1bGVTdGF0ZShbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fciA9IEdldC1NaWdyYXRpb25SdWxlICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLWVxICRmbl9yKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKFtzdHJpbmddJGZuX3IuRW5hYmxlZCAtZXEgJ1RydWUnKQp9CmZ1bmN0aW9uIEdldC1TbWJFbmNyeXB0aW9uIHsKICAgIHRyeSB7IHJldHVybiAoW2Jvb2xdKEdldC1TbWJTZXJ2ZXJDb25maWd1cmF0aW9uIC1FcnJvckFjdGlvbiBTdG9wKS5FbmNyeXB0RGF0YSkgfSBjYXRjaCB7IHJldHVybiAkbnVsbCB9Cn0KCiMgRXZlcnl0aGluZyBtaWdyYXRpb25fY29uZmlndXJlIG1heSBjaGFuZ2UsIGFzIGl0IGlzIG5vdy4KZnVuY3Rpb24gR2V0LU1pZ3JhdGlvblN0YXRlIHsKICAgICRmbl9oID0gSHlwZXItVlxHZXQtVk1Ib3N0CiAgICAkZm5fbmV0cyA9IEAoKQogICAgdHJ5IHsgJGZuX25ldHMgPSBAKEh5cGVyLVZcR2V0LVZNTWlncmF0aW9uTmV0d29yayAtRXJyb3JBY3Rpb24gU3RvcCB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXy5TdWJuZXQgfSkgfSBjYXRjaCB7ICRmbl9uZXRzID0gQCgpIH0KICAgICRmbl9ydWxlcyA9IFtvcmRlcmVkXUB7fQogICAgZm9yZWFjaCAoJGZuX24gaW4gQChHZXQtTWlncmF0aW9uUnVsZU5hbWVzKSkgeyAkZm5fcnVsZXNbJGZuX25dID0gR2V0LU1pZ3JhdGlvblJ1bGVTdGF0ZSAkZm5fbiB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7CiAgICAgICAgZW5hYmxlZCA9ICgkZm5faC5WaXJ0dWFsTWFjaGluZU1pZ3JhdGlvbkVuYWJsZWQgLWVxICR0cnVlKQogICAgICAgIGF1dGhlbnRpY2F0aW9uID0gW3N0cmluZ10kZm5faC5WaXJ0dWFsTWFjaGluZU1pZ3JhdGlvbkF1dGhlbnRpY2F0aW9uVHlwZQogICAgICAgIHBlcmZvcm1hbmNlID0gW3N0cmluZ10kZm5faC5WaXJ0dWFsTWFjaGluZU1pZ3JhdGlvblBlcmZvcm1hbmNlT3B0aW9uCiAgICAgICAgbWF4TWlncmF0aW9ucyA9IFtpbnRdJGZuX2guTWF4aW11bVZpcnR1YWxNYWNoaW5lTWlncmF0aW9ucwogICAgICAgIGFueU5ldHdvcmsgPSAoJGZuX2guVXNlQW55TmV0d29ya0Zvck1pZ3JhdGlvbiAtZXEgJHRydWUpCiAgICAgICAgbmV0d29ya3MgPSBAKCRmbl9uZXRzKQogICAgICAgIHJ1bGVzID0gW3BzY3VzdG9tb2JqZWN0XSRmbl9ydWxlcwogICAgICAgIHNtYkVuY3J5cHRpb24gPSAoR2V0LVNtYkVuY3J5cHRpb24pCiAgICB9Cn0KCiMgTWFrZXMgdGhlIGhvc3QncyBtaWdyYXRpb24gc2V0dGluZ3MgdGhlIGdpdmVuIHN0YXRlLiBPbmx5IHdoYXQgZGlmZmVycyBpcyBjaGFuZ2VkLgpmdW5jdGlvbiBTZXQtTWlncmF0aW9uU3RhdGUoJGZuX1MpIHsKICAgICRmbl9ub3cgPSBHZXQtTWlncmF0aW9uU3RhdGUKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LU1pZ3JhdGlvblJ1bGVOYW1lcykpIHsKICAgICAgICAkZm5fd2FudCA9IEdldC1Qcm9wICRmbl9TLnJ1bGVzICRmbl9uCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fd2FudCAtb3IgJGZuX3dhbnQgLWVxIChHZXQtUHJvcCAkZm5fbm93LnJ1bGVzICRmbl9uKSkgeyBjb250aW51ZSB9CiAgICAgICAgaWYgKCRmbl93YW50IC1lcSAkdHJ1ZSkgeyBFbmFibGUtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICRmbl9uIC1FcnJvckFjdGlvbiBTdG9wIH0gZWxzZSB7IERpc2FibGUtTmV0RmlyZXdhbGxSdWxlIC1OYW1lICRmbl9uIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIH0KICAgIGlmICgkZm5fUy5lbmFibGVkIC1lcSAkdHJ1ZSAtYW5kIC1ub3QgJGZuX25vdy5lbmFibGVkKSB7IEh5cGVyLVZcRW5hYmxlLVZNTWlncmF0aW9uIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIGlmIChbc3RyaW5nXSRmbl9TLmF1dGhlbnRpY2F0aW9uIC1uZSAkZm5fbm93LmF1dGhlbnRpY2F0aW9uKSB7IEh5cGVyLVZcU2V0LVZNSG9zdCAtVmlydHVhbE1hY2hpbmVNaWdyYXRpb25BdXRoZW50aWNhdGlvblR5cGUgKFtzdHJpbmddJGZuX1MuYXV0aGVudGljYXRpb24pIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIGlmIChbc3RyaW5nXSRmbl9TLnBlcmZvcm1hbmNlIC1uZSAkZm5fbm93LnBlcmZvcm1hbmNlKSB7IEh5cGVyLVZcU2V0LVZNSG9zdCAtVmlydHVhbE1hY2hpbmVNaWdyYXRpb25QZXJmb3JtYW5jZU9wdGlvbiAoW3N0cmluZ10kZm5fUy5wZXJmb3JtYW5jZSkgLUVycm9yQWN0aW9uIFN0b3AgfQogICAgaWYgKFtpbnRdJGZuX1MubWF4TWlncmF0aW9ucyAtbmUgJGZuX25vdy5tYXhNaWdyYXRpb25zKSB7IEh5cGVyLVZcU2V0LVZNSG9zdCAtTWF4aW11bVZpcnR1YWxNYWNoaW5lTWlncmF0aW9ucyAoW2ludF0kZm5fUy5tYXhNaWdyYXRpb25zKSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICAkZm5faGF2ZSA9IChAKCRmbl9ub3cubmV0d29ya3MpIHwgU29ydC1PYmplY3QpIC1qb2luICcsJwogICAgJGZuX25lZWQgPSAoQCgkZm5fUy5uZXR3b3JrcykgfCBTb3J0LU9iamVjdCkgLWpvaW4gJywnCiAgICBpZiAoJGZuX2hhdmUgLW5lICRmbl9uZWVkKSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX25ldCBpbiBAKCRmbl9ub3cubmV0d29ya3MpKSB7IGlmIChAKCRmbl9TLm5ldHdvcmtzKSAtbm90Y29udGFpbnMgJGZuX25ldCkgeyBIeXBlci1WXFJlbW92ZS1WTU1pZ3JhdGlvbk5ldHdvcmsgLVN1Ym5ldCAkZm5fbmV0IC1FcnJvckFjdGlvbiBTdG9wIH0gfQogICAgICAgIGZvcmVhY2ggKCRmbl9uZXQgaW4gQCgkZm5fUy5uZXR3b3JrcykpIHsgaWYgKEAoJGZuX25vdy5uZXR3b3JrcykgLW5vdGNvbnRhaW5zICRmbl9uZXQpIHsgSHlwZXItVlxBZGQtVk1NaWdyYXRpb25OZXR3b3JrIC1TdWJuZXQgJGZuX25ldCAtRXJyb3JBY3Rpb24gU3RvcCB9IH0KICAgIH0KICAgIGlmIChbYm9vbF0kZm5fUy5hbnlOZXR3b3JrIC1uZSAkZm5fbm93LmFueU5ldHdvcmspIHsgSHlwZXItVlxTZXQtVk1Ib3N0IC1Vc2VBbnlOZXR3b3JrRm9yTWlncmF0aW9uIChbYm9vbF0kZm5fUy5hbnlOZXR3b3JrKSAtRXJyb3JBY3Rpb24gU3RvcCB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9TLnNtYkVuY3J5cHRpb24gLWFuZCAkZm5fUy5zbWJFbmNyeXB0aW9uIC1uZSAkZm5fbm93LnNtYkVuY3J5cHRpb24pIHsgU2V0LVNtYlNlcnZlckNvbmZpZ3VyYXRpb24gLUVuY3J5cHREYXRhIChbYm9vbF0kZm5fUy5zbWJFbmNyeXB0aW9uKSAtRm9yY2UgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTdG9wIH0KICAgIGlmICgkZm5fUy5lbmFibGVkIC1uZSAkdHJ1ZSAtYW5kICRmbl9ub3cuZW5hYmxlZCkgeyBIeXBlci1WXERpc2FibGUtVk1NaWdyYXRpb24gLUVycm9yQWN0aW9uIFN0b3AgfQp9CgpmdW5jdGlvbiBDb252ZXJ0VG8tTWlncmF0aW9uQXVkaXQoJGZuX1MpIHsKICAgIHJldHVybiAoQ29udmVydFRvLUF1ZGl0VGV4dCAoW29yZGVyZWRdQHsKICAgICAgICAgICAgICAgIGVuYWJsZWQgPSBbYm9vbF0kZm5fUy5lbmFibGVkCiAgICAgICAgICAgICAgICBhdXRoZW50aWNhdGlvbiA9IFtzdHJpbmddJGZuX1MuYXV0aGVudGljYXRpb24KICAgICAgICAgICAgICAgIHBlcmZvcm1hbmNlID0gW3N0cmluZ10kZm5fUy5wZXJmb3JtYW5jZQogICAgICAgICAgICAgICAgbWF4TWlncmF0aW9ucyA9IFtpbnRdJGZuX1MubWF4TWlncmF0aW9ucwogICAgICAgICAgICAgICAgYW55TmV0d29yayA9IFtib29sXSRmbl9TLmFueU5ldHdvcmsKICAgICAgICAgICAgICAgIG5ldHdvcmtzID0gQCgkZm5fUy5uZXR3b3JrcykKICAgICAgICAgICAgICAgIHJ1bGVzID0gJGZuX1MucnVsZXMKICAgICAgICAgICAgICAgIHNtYkVuY3J5cHRpb24gPSAkZm5fUy5zbWJFbmNyeXB0aW9uCiAgICAgICAgICAgIH0pKQp9CgojIE1vdmVzIHRoZSBob3N0IGZyb20gd2hhdCBpdCBpcyB0byAkZm5fVGFyZ2V0LCBhbmQgcHV0cyBldmVyeXRoaW5nIGJhY2sgd2hlbiBhIHBhcnQgb2YgaXQgZmFpbHMuCmZ1bmN0aW9uIEludm9rZS1NaWdyYXRpb25DaGFuZ2UoJGZuX0JlZm9yZSwgJGZuX1RhcmdldCkgewogICAgdHJ5IHsKICAgICAgICBTZXQtTWlncmF0aW9uU3RhdGUgJGZuX1RhcmdldAogICAgfSBjYXRjaCB7CiAgICAgICAgJGZuX2ZhaWx1cmUgPSBbc3RyaW5nXSRfLkV4Y2VwdGlvbi5NZXNzYWdlCiAgICAgICAgdHJ5IHsgU2V0LU1pZ3JhdGlvblN0YXRlICRmbl9CZWZvcmUgfSBjYXRjaCB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnV2luZG93cyByZWZ1c2VkIGEgY2hhbmdlICgnICsgJGZuX2ZhaWx1cmUgKyAnKSwgYW5kIHRoZSBlYXJsaWVyIHNldHRpbmdzIGNvdWxkIG5vdCBhbGwgYmUgcHV0IGJhY2suIENoZWNrIHRoZSBob3N0JydzIG1pZ3JhdGlvbiBzZXR0aW5ncyBhbmQgZmlyZXdhbGwuJykgfQogICAgICAgIFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnV2luZG93cyByZWZ1c2VkIGEgY2hhbmdlLCBhbmQgdGhlIGVhcmxpZXIgc2V0dGluZ3Mgd2VyZSBwdXQgYmFjazogJyArICRmbl9mYWlsdXJlKQogICAgfQp9CgojIFRoZSBydW5uZXIgaGFzIG5vYm9keSB0byBhbnN3ZXIuIFRoZXNlIHR3byByZXBsYWNlIGh2bGliJ3M6IGEgcmVmdXNhbCBpbnNpZGUgYSBmdW5jdGlvbiBpdCBjYWxscyBpcyBhbiBleGNlcHRpb24gdGhhdCB0aGUgbG9vcAojIGNhdGNoZXMsIHdpdGggaXRzIGNvZGUgYW5kIHRleHQga2VwdDsgYW5kIGEgcmVzdWx0IGlzIG5ldmVyIHByaW50ZWQuCmZ1bmN0aW9uIFdyaXRlLVJlc3VsdCgkb2ssICRkYXRhLCAkY29kZSwgJG1lc3NhZ2UpIHsgfQpmdW5jdGlvbiBTdG9wLVdpdGgoJGNvZGUsICRtZXNzYWdlKSB7IHRocm93ICgnRUFTWVJNTS1TVE9QOicgKyBbc3RyaW5nXSRjb2RlICsgJzonICsgW3N0cmluZ10kbWVzc2FnZSkgfQoKIyBUaGUgdGFzaydzIGNvbW1hbmQgc2V0cyAkVHJ1c3RHcmFudElkIGJlZm9yZSB0aGlzIGZpbGUgcnVucy4KSW52b2tlLVRydXN0RXhwaXJ5ICRUcnVzdEdyYW50SWQK'))
$TaskRunSha = '60a078d61035fb189e159994cfec835a9dec5c87f66cff005ee71a3816c7ca56'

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
