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

# ======================================================================================================================
# CA backup and restore (ADR-0103, package C1): what the backup, verify and restore scripts and the restore runner share.
# Needs hostrun's lib (Get-Prop, Get-NowText, the folder and journal helpers) in front of it. Call every function with positional
# arguments only: gen.sh renames the variables of this file, parameter names included (hostrun/prefix.py).
#
# What this file never does (the Go test TestAllowlist holds it to this): a CA key operation of its own (the key travels only inside
# Backup-CARoleService's .p12, with a password the script made), certutil with any verb but -dump -CRL -view -getreg -importcert
# -revoke -ping, reg.exe with any verb but export and import, any other CA cmdlet than the two *-CARoleService ones and
# Get-/Add-CATemplate.
# ======================================================================================================================

# ---- the CA of this computer ----
function Get-CaConfigKey { return 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' }
# {Name, Key, Type, Enterprise, Config, Root, Server}, or $null when no CA is configured here.
function Get-CaState {
    $fn_key = Get-CaConfigKey
    if (-not (Test-Path -LiteralPath $fn_key)) { return $null }
    $fn_root = Get-ItemProperty -LiteralPath $fn_key -ErrorAction SilentlyContinue
    $fn_name = [string](Get-Prop $fn_root 'Active')
    if ($fn_name -eq '') { return $null }
    $fn_sub = $fn_key + '\' + $fn_name
    $fn_cfg = Get-ItemProperty -LiteralPath $fn_sub -ErrorAction SilentlyContinue
    if ($null -eq $fn_cfg) { return $null }
    $fn_n = 0
    $fn_raw = Get-Prop $fn_cfg 'CAType'
    if ($null -ne $fn_raw) { try { $fn_n = [int]$fn_raw } catch { $fn_n = -1 } } else { $fn_n = -1 }
    $fn_type = 'unknown'
    if ($fn_n -eq 0) { $fn_type = 'enterprise_root' } elseif ($fn_n -eq 1) { $fn_type = 'enterprise_subordinate' } elseif ($fn_n -eq 3) { $fn_type = 'standalone_root' } elseif ($fn_n -eq 4) { $fn_type = 'standalone_subordinate' }
    $fn_server = [string](Get-Prop $fn_cfg 'CAServerName')
    if ($fn_server -eq '') { $fn_server = [Environment]::MachineName }
    return [pscustomobject]@{ Name = $fn_name; Key = $fn_sub; Type = $fn_type; Enterprise = ($fn_n -eq 0 -or $fn_n -eq 1); Config = $fn_cfg; Root = $fn_root; Server = $fn_server }
}
# The CA as certutil and the CA's COM view name it: <server>\<name>.
function Get-CaConfigString($fn_Ca) { return ($fn_Ca.Server + '\' + $fn_Ca.Name) }
# The CA certificates' hashes (upper case hex, no spaces), the newest first as the registry lists them.
function Get-CaCertHashes($fn_Ca) {
    $fn_out = @()
    $fn_raw = Get-Prop $fn_Ca.Config 'CACertHash'
    foreach ($fn_h in @($fn_raw)) {
        $fn_t = ''
        if ($fn_h -is [byte]) { $fn_t = $fn_h.ToString('X2') } else { $fn_t = [string]$fn_h }
        $fn_t = ($fn_t -replace '\s', '').ToUpperInvariant()
        if ($fn_t -ne '' -and $fn_out -notcontains $fn_t) { $fn_out += $fn_t }
    }
    return @($fn_out)
}
function Get-CaServiceMode {
    $fn_s = Get-CimInstance -ClassName Win32_Service -Filter "Name='CertSvc'" -ErrorAction SilentlyContinue
    if ($null -eq $fn_s) { return '' }
    return [string]$fn_s.StartMode
}
function Test-CaServiceRunning {
    $fn_svc = Get-Service -Name CertSvc -ErrorAction SilentlyContinue
    return ($null -ne $fn_svc -and [string]$fn_svc.Status -eq 'Running')
}
function Test-CaClustered {
    $fn_svc = Get-Service -Name ClusSvc -ErrorAction SilentlyContinue
    return ($null -ne $fn_svc -and [string]$fn_svc.Status -eq 'Running')
}
function Test-CaRoleSeparation($fn_Ca) {
    $fn_v = Get-Prop $fn_Ca.Config 'RoleSeparationEnabled'
    return ($null -ne $fn_v -and [int]$fn_v -ne 0)
}
# The published templates, by name (an enterprise CA); $null when they cannot be read.
function Get-CaPublishedTemplates {
    try { return @(Get-CATemplate | ForEach-Object { [string]$_.Name }) } catch { return $null }
}
function Get-OsVersionText {
    $fn_os = Get-CimInstance -ClassName Win32_OperatingSystem
    return [string]$fn_os.Version
}
# True when the version text a backup recorded is newer than this computer's (a database does not go back to an older Windows).
function Test-OsOlder([string]$fn_Backup, [string]$fn_Now) {
    try {
        $fn_b = [version]$fn_Backup
        $fn_n = [version]$fn_Now
        return ($fn_n.Major -lt $fn_b.Major -or ($fn_n.Major -eq $fn_b.Major -and ($fn_n.Minor -lt $fn_b.Minor -or ($fn_n.Minor -eq $fn_b.Minor -and $fn_n.Build -lt $fn_b.Build))))
    } catch { return $false }
}
function Get-CaCertEnrollDir { return (Join-Path ([Environment]::SystemDirectory) 'CertSrv\CertEnroll') }
# certutil.exe through the call operator and an argument array, never a command string. Verbs: see the header.
function Invoke-CaCertutil([string[]]$fn_Arguments) {
    $fn_prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $fn_lines = @(& certutil.exe @fn_Arguments 2>&1 | ForEach-Object { [string]$_ })
        $fn_code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $fn_prev }
    return [pscustomobject]@{ Code = $fn_code; Lines = $fn_lines }
}
# The CRL number of the newest published base CRL (the CRL files of CertEnroll: <name>.crl, <name>(1).crl; a delta CRL is <name>+.crl), or $null.
function Get-CaCrlNumber {
    $fn_dir = Get-CaCertEnrollDir
    if (-not (Test-Path -LiteralPath $fn_dir)) { return $null }
    $fn_best = $null
    foreach ($fn_f in @(Get-ChildItem -LiteralPath $fn_dir -File -Filter '*.crl' -ErrorAction SilentlyContinue)) {
        if ($fn_f.Name.EndsWith('+.crl', [StringComparison]::OrdinalIgnoreCase)) { continue }
        $fn_r = Invoke-CaCertutil @('-dump', $fn_f.FullName)
        foreach ($fn_l in $fn_r.Lines) {
            $fn_m = [regex]::Match($fn_l, '^\s*CRL Number=([0-9A-Fa-f]+)\s*$')
            if ($fn_m.Success) {
                $fn_n = [Convert]::ToInt64($fn_m.Groups[1].Value, 16)
                if ($null -eq $fn_best -or $fn_n -gt $fn_best) { $fn_best = $fn_n }
            }
        }
    }
    return $fn_best
}
# The CA database's size in bytes (the .edb in the database directory), 0 when it cannot be told.
function Get-CaDbBytes($fn_Ca) {
    $fn_dir = [string](Get-Prop $fn_Ca.Root 'DBDirectory')
    if ($fn_dir -eq '') { $fn_dir = Join-Path ([Environment]::SystemDirectory) 'CertLog' }
    $fn_dir = [Environment]::ExpandEnvironmentVariables($fn_dir)
    $fn_sum = [int64]0
    if (Test-Path -LiteralPath $fn_dir) {
        foreach ($fn_f in @(Get-ChildItem -LiteralPath $fn_dir -File -Filter '*.edb' -ErrorAction SilentlyContinue)) { $fn_sum += [int64]$fn_f.Length }
    }
    return $fn_sum
}
function Get-FreeBytes([string]$fn_Path) {
    $fn_root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($fn_Path))
    $fn_d = New-Object System.IO.DriveInfo($fn_root)
    return [int64]$fn_d.AvailableFreeSpace
}
# ---- the CA's database, read through its COM view ----
# Each filter is @(column, operator, value); operators: 1 equal, 2 less, 4 less or equal, 8 greater or equal, 16 greater.
# Returns one hashtable per row, keyed by the columns asked for (RawCertificate as base64). $null when the database cannot be opened.
function Get-CaRows([string]$fn_Config, [string[]]$fn_Columns, $fn_Filters) {
    $fn_rows = @()
    try {
        $fn_v = New-Object -ComObject CertificateAuthority.View
        $fn_v.OpenConnection($fn_Config)
        $fn_v.SetResultColumnCount($fn_Columns.Count)
        foreach ($fn_c in $fn_Columns) { $fn_v.SetResultColumn($fn_v.GetColumnIndex(0, $fn_c)) }
        foreach ($fn_f in @($fn_Filters)) { $fn_v.SetRestriction($fn_v.GetColumnIndex(0, [string]$fn_f[0]), [int]$fn_f[1], 0, $fn_f[2]) }
        $fn_r = $fn_v.OpenView()
        while ($fn_r.Next() -ne -1) {
            $fn_e = $fn_r.EnumCertViewColumn()
            $fn_row = @{}
            $fn_i = 0
            while ($fn_e.Next() -ne -1) {
                $fn_val = $fn_e.GetValue(1)
                if ($null -eq $fn_val) { $fn_row[$fn_Columns[$fn_i]] = $null } else { $fn_row[$fn_Columns[$fn_i]] = $fn_val }
                $fn_i++
            }
            $fn_rows += $fn_row
        }
    } catch { return $null }
    return ,$fn_rows
}
function Get-CaRevocationCode([string]$fn_Name) {
    $fn_map = @{ unspecified = 0; key_compromise = 1; ca_compromise = 2; affiliation_changed = 3; superseded = 4; cessation_of_operation = 5; certificate_hold = 6 }
    if ($fn_map.ContainsKey($fn_Name)) { return [int]$fn_map[$fn_Name] }
    return 0
}
# ---- files ----
function Get-FileSha256Text([string]$fn_Path) {
    return ((Get-FileHash -LiteralPath $fn_Path -Algorithm SHA256).Hash.ToLowerInvariant())
}
# A folder only SYSTEM and Administrators can use. Made with that access list from the start.
function New-ProtectedFolder([string]$fn_Path) {
    if (Test-Path -LiteralPath $fn_Path -PathType Container) { return }
    $fn_sec = New-Object System.Security.AccessControl.DirectorySecurity
    $fn_sec.SetSecurityDescriptorSddlForm('D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    $null = [System.IO.Directory]::CreateDirectory($fn_Path, $fn_sec)
}
# The job's folders (set by the agent): where a script puts what it hands back, and where its inputs were fetched to.
function Get-JobFilesDir { return [Environment]::ExpandEnvironmentVariables('%EASYRMM_JOB_FILES%') }
function Get-JobInputsDir { return [Environment]::ExpandEnvironmentVariables('%EASYRMM_JOB_INPUTS%') }
function Test-JobDir([string]$fn_Dir) {
    return ($fn_Dir -ne '' -and -not $fn_Dir.Contains('%') -and (Test-Path -LiteralPath $fn_Dir -PathType Container))
}
# A folder of this script's own for staging, under the system temp folder, with the protected access list.
function New-StageFolder {
    $fn_path = Join-Path ([IO.Path]::GetTempPath()) ('easyrmm-ca-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-ProtectedFolder $fn_path
    return $fn_path
}
function Remove-StageFolder([string]$fn_Path) {
    if ($fn_Path -eq '' -or -not (Test-Path -LiteralPath $fn_Path -PathType Container)) { return }
    if (-not ((Split-Path -Leaf $fn_Path) -like 'easyrmm-ca-*')) { return }
    try { Remove-Item -LiteralPath $fn_Path -Recurse -Force -ErrorAction Stop } catch { $null = $_ }
}
# ---- zip files (a backup's database is a zip of Backup-CARoleService's folder) ----
function Initialize-CaZip { Add-Type -AssemblyName System.IO.Compression.FileSystem }
function New-CaZip([string]$fn_Folder, [string]$fn_Zip) {
    Initialize-CaZip
    if (Test-Path -LiteralPath $fn_Zip) { Remove-Item -LiteralPath $fn_Zip -Force }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($fn_Folder, $fn_Zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
}
# '' when every entry of the zip is a file under DataBase/ with no way out of the folder and at least one is an .edb; else why not.
# $fn_MaxBytes bounds what the zip may unpack to.
function Get-CaZipProblem([string]$fn_Zip, [int64]$fn_MaxBytes) {
    Initialize-CaZip
    $fn_z = $null
    try {
        $fn_z = [System.IO.Compression.ZipFile]::OpenRead($fn_Zip)
        $fn_total = [int64]0
        $fn_edb = $false
        $fn_count = 0
        foreach ($fn_e in $fn_z.Entries) {
            $fn_count++
            $fn_name = ([string]$fn_e.FullName).Replace('\', '/')
            if ($fn_name.EndsWith('/')) { continue }
            $fn_segs = @($fn_name -split '/')
            if ($fn_name.StartsWith('/') -or $fn_name.Contains(':') -or $fn_segs -contains '..' -or $fn_segs -contains '') { return 'unsafe_entry' }
            if (-not $fn_name.StartsWith('DataBase/', [StringComparison]::OrdinalIgnoreCase)) { return 'unexpected_entry' }
            if ($fn_name.EndsWith('.edb', [StringComparison]::OrdinalIgnoreCase)) { $fn_edb = $true }
            $fn_total += [int64]$fn_e.Length
        }
        if ($fn_count -eq 0) { return 'empty' }
        if (-not $fn_edb) { return 'no_database' }
        if ($fn_total -gt $fn_MaxBytes) { return 'too_large' }
        return ''
    } catch { return 'not_a_zip' } finally { if ($null -ne $fn_z) { $fn_z.Dispose() } }
}
# Unpacks a zip that Get-CaZipProblem passed into an empty folder, entry by entry, each checked to land inside it.
function Expand-CaZip([string]$fn_Zip, [string]$fn_Dest) {
    Initialize-CaZip
    $fn_root = [IO.Path]::GetFullPath($fn_Dest).TrimEnd('\') + '\'
    $fn_z = [System.IO.Compression.ZipFile]::OpenRead($fn_Zip)
    try {
        foreach ($fn_e in $fn_z.Entries) {
            $fn_name = ([string]$fn_e.FullName).Replace('\', '/')
            if ($fn_name.EndsWith('/')) { continue }
            $fn_target = [IO.Path]::GetFullPath((Join-Path $fn_Dest $fn_name.Replace('/', '\')))
            if (-not $fn_target.StartsWith($fn_root, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'unsafe_entry' 'The backup holds a file that would land outside its folder.' }
            $fn_dir = Split-Path -Parent $fn_target
            if (-not (Test-Path -LiteralPath $fn_dir)) { $null = New-Item -ItemType Directory -Path $fn_dir }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($fn_e, $fn_target, $true)
        }
    } finally { $fn_z.Dispose() }
}
# ---- the configuration export ----
# '' when the .reg file holds only keys at or under CertSvc\Configuration and deletes nothing; else why not.
function Get-CaRegProblem([string]$fn_Path) {
    $fn_text = ''
    try { $fn_text = [IO.File]::ReadAllText($fn_Path, [System.Text.Encoding]::Unicode) } catch { return 'unreadable' }
    $fn_lines = @($fn_text -split "`r?`n")
    if ($fn_lines.Count -lt 2 -or $fn_lines[0].TrimStart([char]0xFEFF) -ne 'Windows Registry Editor Version 5.00') { return 'not_a_reg_file' }
    $fn_keys = 0
    foreach ($fn_l in $fn_lines) {
        if ($fn_l.StartsWith('[')) {
            $fn_keys++
            if (-not [regex]::IsMatch($fn_l, '^\[HKEY_LOCAL_MACHINE\\SYSTEM\\CurrentControlSet\\Services\\CertSvc\\Configuration(\\[^\]\[]+)?\]$')) { return 'foreign_key' }
        }
    }
    if ($fn_keys -eq 0) { return 'no_keys' }
    return ''
}
function Export-CaConfig([string]$fn_File) {
    if (Test-Path -LiteralPath $fn_File) { Remove-Item -LiteralPath $fn_File -Force }
    $fn_prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $null = & reg.exe export 'HKLM\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' $fn_File /y 2>&1; $fn_code = $LASTEXITCODE } finally { $ErrorActionPreference = $fn_prev }
    return ($fn_code -eq 0 -and (Test-Path -LiteralPath $fn_File))
}
function Import-CaConfig([string]$fn_File) {
    $fn_prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $null = & reg.exe import $fn_File 2>&1; $fn_code = $LASTEXITCODE } finally { $ErrorActionPreference = $fn_prev }
    return ($fn_code -eq 0)
}
# ---- a backup's parts as an action is told of them ----
# '' when the part is in the folder with the size and SHA-256 the server recorded; else why not.
function Get-CaPartProblem([string]$fn_Dir, $fn_Part, [string]$fn_Prefix) {
    $fn_name = [string](Get-Prop $fn_Part 'name')
    if ($fn_name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { return 'bad_name' }
    $fn_path = Join-Path $fn_Dir ($fn_Prefix + $fn_name)
    if (-not (Test-Path -LiteralPath $fn_path -PathType Leaf)) { return 'missing' }
    if ([int64](Get-Item -LiteralPath $fn_path).Length -ne [int64](Get-Prop $fn_Part 'size')) { return 'size' }
    if ((Get-FileSha256Text $fn_path) -ne ([string](Get-Prop $fn_Part 'sha256')).ToLowerInvariant()) { return 'hash' }
    return ''
}

# ======================================================================================================================
# What every CA backup script shares for its answer (ADR-0103, package C1). The runner has its own Stop-With (it throws).
# ======================================================================================================================
function Write-Result($fn_ok, $fn_data, $fn_code, $fn_message) {
    $fn_r = [ordered]@{ ok = $fn_ok; version = $version; data = $fn_data; error = $null }
    if (-not $fn_ok) { $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $fn_r -Compress -Depth 8))
}
function Stop-With($fn_code, $fn_message) {
    Write-Result $false $null $fn_code $fn_message
    exit 0
}
function Get-Text($fn_o, $fn_name) {
    $fn_v = Get-Prop $fn_o $fn_name
    if ($null -eq $fn_v) { return '' }
    return [string]$fn_v
}
# Text with every secret the script holds taken out of it: no password, however it got into a message, reaches a result, the
# job's output or the audit.
function Get-SafeText([string]$fn_Text, [string[]]$fn_Secrets) {
    $fn_t = $fn_Text
    foreach ($fn_s in @($fn_Secrets)) {
        if ($null -ne $fn_s -and $fn_s.Length -ge 4) { $fn_t = $fn_t.Replace($fn_s, '***') }
    }
    $fn_t = ($fn_t -replace '[\r\n]+', ' ')
    if ($fn_t.Length -gt 240) { $fn_t = $fn_t.Substring(0, 240) }
    return $fn_t
}
# A caught error: its type and a short text, secrets out. A refusal made by Stop-With inside a runner-style helper keeps its code.
function Stop-ForCaError($fn_err, [string[]]$fn_Secrets) {
    $fn_ex = $fn_err.Exception
    $fn_text = Get-SafeText ([string]$fn_ex.Message) $fn_Secrets
    $fn_m = [regex]::Match($fn_text, 'EASYRMM-STOP ([a-z][a-z0-9_]{0,39}): (.*)$')
    if ($fn_m.Success) { Stop-With $fn_m.Groups[1].Value $fn_m.Groups[2].Value }
    Stop-With 'command_failed' ('The operation failed (' + $fn_ex.GetType().Name + '): ' + $fn_text)
}

# ======================================================================================================================
# What the backup script needs besides lib.txt (ADR-0103, package C1): the CA certificate and its key's provider, the refusals,
# the manifest's reads and the copies kept on the CA.
# ======================================================================================================================

# The CA's current certificate: of the certificates in the CA's hash list that are in the computer's store, the one that starts latest.
function Get-CaCurrentCert($fn_Ca) {
    $fn_best = $null
    foreach ($fn_h in @(Get-CaCertHashes $fn_Ca)) {
        $fn_c = Get-ChildItem -LiteralPath 'Cert:\LocalMachine\My' -ErrorAction SilentlyContinue | Where-Object { $_.Thumbprint -eq $fn_h } | Select-Object -First 1
        if ($null -ne $fn_c -and ($null -eq $fn_best -or $fn_c.NotBefore -gt $fn_best.NotBefore)) { $fn_best = $fn_c }
    }
    return $fn_best
}
# The name of the provider that holds the certificate's private key, '' when there is none, 'unknown' when it cannot be told.
function Get-CaKeyProvider($fn_Cert) {
    if ($null -eq $fn_Cert -or -not $fn_Cert.HasPrivateKey) { return '' }
    try {
        $fn_k = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($fn_Cert)
        if ($fn_k -is [System.Security.Cryptography.RSACng]) { return [string]$fn_k.Key.Provider.Provider }
        if ($fn_k -is [System.Security.Cryptography.RSACryptoServiceProvider]) { return [string]$fn_k.CspKeyContainerInfo.ProviderName }
    } catch { $null = $_ }
    try {
        $fn_e = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($fn_Cert)
        if ($fn_e -is [System.Security.Cryptography.ECDsaCng]) { return [string]$fn_e.Key.Provider.Provider }
    } catch { $null = $_ }
    return 'unknown'
}
# A key in Microsoft's software providers can be backed up with the CA; a smart card, a TPM or an HSM cannot.
function Test-SoftwareProvider([string]$fn_Name) {
    if ($fn_Name -eq '' -or $fn_Name -eq 'unknown') { return $false }
    return ($fn_Name -like 'Microsoft*' -and $fn_Name -notlike '*Smart Card*' -and $fn_Name -notlike '*Platform*')
}
# Where the newest backups also stay on the CA: a folder only SYSTEM and Administrators use, outside EasyRMM's own, so that
# uninstalling the agent leaves it.
function Get-CaLocalRoot { return (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'EasyRMM-CABackup') }
# Copies the parts into a folder named for the backup's time and keeps the newest $fn_Keep folders (none when $fn_Keep is 0).
function Save-CaLocalCopy([string]$fn_Folder, [string[]]$fn_Files, [string]$fn_StampName, [int]$fn_Keep, [string]$fn_ManifestText) {
    $fn_root = Get-CaLocalRoot
    New-ProtectedFolder $fn_root
    if ($fn_Keep -gt 0) {
        $fn_dest = Join-Path $fn_root $fn_StampName
        New-ProtectedFolder $fn_dest
        foreach ($fn_f in @($fn_Files)) { Copy-Item -LiteralPath (Join-Path $fn_Folder $fn_f) -Destination (Join-Path $fn_dest $fn_f) -Force }
        [IO.File]::WriteAllText((Join-Path $fn_dest 'manifest.json'), $fn_ManifestText, (New-Object System.Text.UTF8Encoding($false)))
    }
    $fn_old = @(Get-ChildItem -LiteralPath $fn_root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{8}T\d{6}Z$' -and ([int]$_.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -eq 0 } | Sort-Object -Property Name -Descending)
    $fn_i = 0
    foreach ($fn_d in $fn_old) {
        $fn_i++
        if ($fn_i -le $fn_Keep) { continue }
        try { Remove-Item -LiteralPath $fn_d.FullName -Recurse -Force -ErrorAction Stop } catch { $null = $_ }
    }
}
# One part of the backup as the result lists it: {name, kind, size, sha256}. A part is one run file, which holds at most 64 MiB.
function New-CaPartInfo([string]$fn_Dir, [string]$fn_Name, [string]$fn_Kind) {
    $fn_path = Join-Path $fn_Dir $fn_Name
    $fn_size = [int64](Get-Item -LiteralPath $fn_path).Length
    if ($fn_size -le 0) { Stop-With 'backup_empty' 'A part of the backup is empty.' }
    if ($fn_size -gt 67108864) { Stop-With 'part_too_large' 'A part of the backup is larger than the 64 MiB one file may be. The backup was not made.' }
    return [ordered]@{ name = $fn_Name; kind = $fn_Kind; size = $fn_size; sha256 = (Get-FileSha256Text $fn_path) }
}
# What a script that does not finish leaves in the job's files folder is not sent: the files in it, and nothing else, go.
function Clear-JobFiles([string]$fn_Dir) {
    if ($fn_Dir -eq '' -or -not (Test-Path -LiteralPath $fn_Dir -PathType Container)) { return }
    foreach ($fn_f in @(Get-ChildItem -LiteralPath $fn_Dir -File -ErrorAction SilentlyContinue)) {
        try { Remove-Item -LiteralPath $fn_f.FullName -Force -ErrorAction Stop } catch { $null = $_ }
    }
}
# CRL distribution points and authority information access as {uri, flags}, for the manifest. $null when they cannot be read.
function Get-CaDistributionPoints {
    $fn_out = [ordered]@{ cdp = @(); aia = @() }
    try { $fn_out.cdp = @(Get-CACrlDistributionPoint | ForEach-Object { [ordered]@{ uri = [string]$_.Uri; flags = [string]$_.AddToCertificateCdp } }) } catch { $null = $_ }
    try { $fn_out.aia = @(Get-CAAuthorityInformationAccess | ForEach-Object { [ordered]@{ uri = [string]$_.Uri; flags = [string]$_.AddToCertificateAia } }) } catch { $null = $_ }
    return $fn_out
}

# ======================================================================================================================
# Sealing the backup's password on the computer (ADR-0103, package C1). A key-bearing backup's .p12 needs a password; the computer
# makes it and seals it, at once, to the organization's credential key with HPKE (RFC 9180, base mode: DHKEM(X25519, HKDF-SHA256),
# HKDF-SHA256, AES-256-GCM), the suite the keystore opens (internal/escrowcrypto). Only the sealed text leaves the script.
#
# Windows PowerShell 5.1 has no X25519 and no AES-GCM, so both are written here in C# (BigInteger ladder; AES in ECB mode with the
# counter and GHASH done by hand). They are small, work on any .NET, and are proven against Go's crypto/hpke by a Go test.
# ======================================================================================================================
function Initialize-CaSeal {
    if ($null -ne ('EasyRmmHpke' -as [type])) { return }
    Add-Type -ReferencedAssemblies 'System.Numerics' -Language CSharp -TypeDefinition @'
using System;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;

public static class EasyRmmHpke
{
    static readonly BigInteger P = BigInteger.Pow(new BigInteger(2), 255) - new BigInteger(19);
    static readonly BigInteger A24 = new BigInteger(121665);

    static BigInteger Mod(BigInteger a)
    {
        BigInteger r = BigInteger.Remainder(a, P);
        if (r.Sign < 0) { r = r + P; }
        return r;
    }

    static BigInteger FromLe(byte[] b)
    {
        byte[] t = new byte[b.Length + 1];
        Array.Copy(b, t, b.Length);
        return new BigInteger(t);
    }

    static byte[] ToLe32(BigInteger v)
    {
        byte[] raw = v.ToByteArray();
        byte[] o = new byte[32];
        Array.Copy(raw, o, Math.Min(raw.Length, 32));
        return o;
    }

    // RFC 7748, section 5: X25519(k, u).
    public static byte[] X25519(byte[] k, byte[] u)
    {
        byte[] kk = (byte[])k.Clone();
        kk[0] &= 248;
        kk[31] &= 127;
        kk[31] |= 64;
        byte[] uu = (byte[])u.Clone();
        uu[31] &= 127;
        BigInteger x1 = Mod(FromLe(uu));
        BigInteger x2 = BigInteger.One;
        BigInteger z2 = BigInteger.Zero;
        BigInteger x3 = x1;
        BigInteger z3 = BigInteger.One;
        int swap = 0;
        for (int t = 254; t >= 0; t--)
        {
            int kt = (kk[t >> 3] >> (t & 7)) & 1;
            swap ^= kt;
            if (swap == 1) { BigInteger tx = x2; x2 = x3; x3 = tx; BigInteger tz = z2; z2 = z3; z3 = tz; }
            swap = kt;
            BigInteger A = Mod(x2 + z2);
            BigInteger AA = Mod(A * A);
            BigInteger B = Mod(x2 - z2);
            BigInteger BB = Mod(B * B);
            BigInteger E = Mod(AA - BB);
            BigInteger C = Mod(x3 + z3);
            BigInteger D = Mod(x3 - z3);
            BigInteger DA = Mod(D * A);
            BigInteger CB = Mod(C * B);
            BigInteger s = Mod(DA + CB);
            BigInteger d = Mod(DA - CB);
            x3 = Mod(s * s);
            z3 = Mod(x1 * Mod(d * d));
            x2 = Mod(AA * BB);
            z2 = Mod(E * Mod(AA + A24 * E));
        }
        if (swap == 1) { BigInteger tx2 = x2; x2 = x3; x3 = tx2; BigInteger tz2 = z2; z2 = z3; z3 = tz2; }
        BigInteger res = Mod(x2 * BigInteger.ModPow(z2, P - new BigInteger(2), P));
        return ToLe32(res);
    }

    static byte[] Ascii(string s) { return Encoding.ASCII.GetBytes(s); }

    static byte[] Cat(params byte[][] parts)
    {
        int n = 0;
        foreach (byte[] x in parts) { n += x.Length; }
        byte[] o = new byte[n];
        int at = 0;
        foreach (byte[] x in parts) { Array.Copy(x, 0, o, at, x.Length); at += x.Length; }
        return o;
    }

    static byte[] Hmac(byte[] key, byte[] data)
    {
        using (HMACSHA256 h = new HMACSHA256(key)) { return h.ComputeHash(data); }
    }

    // RFC 9180, section 4: LabeledExtract and LabeledExpand (one output block is enough: the longest output is 32 bytes).
    static byte[] LabeledExtract(byte[] suite, byte[] salt, string label, byte[] ikm)
    {
        byte[] s = salt.Length == 0 ? new byte[32] : salt;
        return Hmac(s, Cat(Ascii("HPKE-v1"), suite, Ascii(label), ikm));
    }

    static byte[] LabeledExpand(byte[] suite, byte[] prk, string label, byte[] info, int len)
    {
        byte[] labeled = Cat(new byte[] { (byte)(len >> 8), (byte)len }, Ascii("HPKE-v1"), suite, Ascii(label), info);
        byte[] t = Hmac(prk, Cat(labeled, new byte[] { 1 }));
        byte[] o = new byte[len];
        Array.Copy(t, o, len);
        return o;
    }

    static byte[] Aes16(byte[] key, byte[] block)
    {
        using (Aes aes = Aes.Create())
        {
            aes.Mode = CipherMode.ECB;
            aes.Padding = PaddingMode.None;
            aes.Key = key;
            using (ICryptoTransform t = aes.CreateEncryptor()) { return t.TransformFinalBlock(block, 0, 16); }
        }
    }

    static ulong Be64(byte[] b, int o)
    {
        ulong v = 0;
        for (int i = 0; i < 8; i++) { v = (v << 8) | b[o + i]; }
        return v;
    }

    static void PutBe64(byte[] b, int o, ulong v)
    {
        for (int i = 0; i < 8; i++) { b[o + i] = (byte)(v >> (56 - 8 * i)); }
    }

    // NIST SP 800-38D, algorithm 1: x = x * h in GF(2^128).
    static void GfMul(ref ulong xh, ref ulong xl, ulong hh, ulong hl)
    {
        ulong zh = 0, zl = 0, vh = hh, vl = hl;
        for (int i = 0; i < 128; i++)
        {
            ulong bit = i < 64 ? (xh >> (63 - i)) & 1UL : (xl >> (127 - i)) & 1UL;
            if (bit == 1UL) { zh ^= vh; zl ^= vl; }
            ulong lsb = vl & 1UL;
            vl = (vl >> 1) | (vh << 63);
            vh = vh >> 1;
            if (lsb == 1UL) { vh ^= 0xE100000000000000UL; }
        }
        xh = zh;
        xl = zl;
    }

    static void Absorb(ref ulong yh, ref ulong yl, ulong hh, ulong hl, byte[] data)
    {
        for (int i = 0; i < data.Length; i += 16)
        {
            byte[] blk = new byte[16];
            Array.Copy(data, i, blk, 0, Math.Min(16, data.Length - i));
            yh ^= Be64(blk, 0);
            yl ^= Be64(blk, 8);
            GfMul(ref yh, ref yl, hh, hl);
        }
    }

    static byte[] GcmSeal(byte[] key, byte[] iv, byte[] aad, byte[] pt)
    {
        byte[] h = Aes16(key, new byte[16]);
        byte[] j0 = new byte[16];
        Array.Copy(iv, j0, 12);
        j0[15] = 1;
        byte[] ct = new byte[pt.Length];
        int ctr = 2;
        for (int i = 0; i < pt.Length; i += 16)
        {
            byte[] cb = new byte[16];
            Array.Copy(iv, cb, 12);
            cb[12] = (byte)(ctr >> 24); cb[13] = (byte)(ctr >> 16); cb[14] = (byte)(ctr >> 8); cb[15] = (byte)ctr;
            byte[] ks = Aes16(key, cb);
            int n = Math.Min(16, pt.Length - i);
            for (int k = 0; k < n; k++) { ct[i + k] = (byte)(pt[i + k] ^ ks[k]); }
            ctr++;
        }
        ulong hh = Be64(h, 0), hl = Be64(h, 8), yh = 0, yl = 0;
        Absorb(ref yh, ref yl, hh, hl, aad);
        Absorb(ref yh, ref yl, hh, hl, ct);
        byte[] lens = new byte[16];
        PutBe64(lens, 0, (ulong)aad.Length * 8UL);
        PutBe64(lens, 8, (ulong)ct.Length * 8UL);
        yh ^= Be64(lens, 0);
        yl ^= Be64(lens, 8);
        GfMul(ref yh, ref yl, hh, hl);
        byte[] s = new byte[16];
        PutBe64(s, 0, yh);
        PutBe64(s, 8, yl);
        byte[] ej = Aes16(key, j0);
        byte[] o = new byte[ct.Length + 16];
        Array.Copy(ct, o, ct.Length);
        for (int k = 0; k < 16; k++) { o[ct.Length + k] = (byte)(s[k] ^ ej[k]); }
        return o;
    }

    // RFC 9180, section 6.1 (single-shot Seal, base mode, empty aad): returns { enc, ciphertext }. skE is the ephemeral private key;
    // null makes a random one (only a test passes its own).
    public static byte[][] Seal(byte[] pkR, byte[] info, byte[] pt, byte[] skE)
    {
        if (pkR == null || pkR.Length != 32) { throw new ArgumentException("The public key is not an X25519 key."); }
        if (skE == null)
        {
            skE = new byte[32];
            using (RandomNumberGenerator r = RandomNumberGenerator.Create()) { r.GetBytes(skE); }
        }
        byte[] basePoint = new byte[32];
        basePoint[0] = 9;
        byte[] enc = X25519(skE, basePoint);
        byte[] dh = X25519(skE, pkR);
        byte[] kemSuite = Cat(Ascii("KEM"), new byte[] { 0x00, 0x20 });
        byte[] eae = LabeledExtract(kemSuite, new byte[0], "eae_prk", dh);
        byte[] ss = LabeledExpand(kemSuite, eae, "shared_secret", Cat(enc, pkR), 32);
        byte[] suite = Cat(Ascii("HPKE"), new byte[] { 0x00, 0x20, 0x00, 0x01, 0x00, 0x02 });
        byte[] pskIdHash = LabeledExtract(suite, new byte[0], "psk_id_hash", new byte[0]);
        byte[] infoHash = LabeledExtract(suite, new byte[0], "info_hash", info);
        byte[] ctx = Cat(new byte[] { 0 }, pskIdHash, infoHash);
        byte[] secret = LabeledExtract(suite, ss, "secret", new byte[0]);
        byte[] key = LabeledExpand(suite, secret, "key", ctx, 32);
        byte[] nonce = LabeledExpand(suite, secret, "base_nonce", ctx, 12);
        byte[] ct = GcmSeal(key, nonce, new byte[0], pt);
        Array.Clear(skE, 0, skE.Length);
        Array.Clear(key, 0, key.Length);
        return new byte[][] { enc, ct };
    }
}
'@
}
# The keystore's context text for a credential (internal/keystore credentialContext, internal/escrowcrypto Info): a sealed password
# opens only as this credential of this organization, sealed to this key.
function Get-CaSealInfo([string]$fn_Org, [string]$fn_IdText, [string]$fn_KeyId) {
    return ('easyrmm-escrow-v1|' + $fn_Org + '|credential|' + $fn_IdText + '|secret|' + $fn_KeyId)
}
# Seals a text to the organization's credential key: {enc, ct} in base64.
function Protect-CaText([string]$fn_PublicKeyB64, [string]$fn_Info, [string]$fn_Text) {
    Initialize-CaSeal
    $fn_pub = [Convert]::FromBase64String($fn_PublicKeyB64)
    $fn_pt = [System.Text.Encoding]::UTF8.GetBytes($fn_Text)
    $fn_r = $null
    try { $fn_r = [EasyRmmHpke]::Seal($fn_pub, [System.Text.Encoding]::UTF8.GetBytes($fn_Info), $fn_pt, $null) } finally { [Array]::Clear($fn_pt, 0, $fn_pt.Length) }
    return [pscustomobject]@{ enc = [Convert]::ToBase64String($fn_r[0]); ct = [Convert]::ToBase64String($fn_r[1]) }
}
# The backup's password, sealed: {credentialId, keyId, enc, ct} as the server's SealedPassword reads it.
function New-CaSealedPassword([string]$fn_PublicKeyB64, [string]$fn_Org, [string]$fn_KeyId, [string]$fn_Phrase) {
    $fn_cred = [guid]::NewGuid().ToString()
    $fn_sealed = Protect-CaText $fn_PublicKeyB64 (Get-CaSealInfo $fn_Org $fn_cred $fn_KeyId) $fn_Phrase
    return [ordered]@{ credentialId = $fn_cred; keyId = $fn_KeyId; enc = $fn_sealed.enc; ct = $fn_sealed.ct }
}
# A password of 32 characters from an alphabet without look-alikes, made from the system's random generator (no modulo bias).
function New-CaPassword {
    $fn_alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $fn_limit = 256 - (256 % $fn_alphabet.Length)
    $fn_rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $fn_sb = New-Object System.Text.StringBuilder
    $fn_buf = New-Object byte[] 1
    try {
        while ($fn_sb.Length -lt 32) {
            $fn_rng.GetBytes($fn_buf)
            if ($fn_buf[0] -ge $fn_limit) { continue }
            $null = $fn_sb.Append($fn_alphabet[$fn_buf[0] % $fn_alphabet.Length])
        }
    } finally { $fn_rng.Dispose() }
    return $fn_sb.ToString()
}
# A SecureString made character by character (never ConvertTo-SecureString -AsPlainText).
function ConvertTo-CaSecure([string]$fn_Text) {
    $fn_s = New-Object System.Security.SecureString
    foreach ($fn_c in $fn_Text.ToCharArray()) { $fn_s.AppendChar($fn_c) }
    $fn_s.MakeReadOnly()
    return $fn_s
}

$stage = ''
$filesDir = ''
$secrets = @()
$done = $false
try {
    if ($null -eq (Get-CaState)) { Stop-With 'module_missing' 'No certification authority is configured on this computer.' }
    $filesDir = Get-JobFilesDir
    if (-not (Test-JobDir $filesDir)) { Stop-With 'no_files_folder' 'This agent cannot hand files back, so the backup cannot be sent.' }
    $ca = Get-CaState
    if ($null -eq $ca) { Stop-With 'module_missing' 'No certification authority is configured on this computer.' }
    if (-not [string]::Equals([string]$p.caName, $ca.Name, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'ca_mismatch' 'The certification authority on this computer has another name than the backup policy.' }
    if (-not (Test-CaServiceRunning)) { Stop-With 'ca_not_running' 'The Certificate Services service is not running.' }
    if (Test-CaClustered) { Stop-With 'clustered' 'This CA is on a cluster; its backup is not supported.' }
    if (Test-CaRoleSeparation $ca) { Stop-With 'role_separation' 'Role separation is on for this CA; its backup is not supported.' }
    $includeKey = [bool](Get-Prop $p 'includeKey')
    $keep = 0
    $keepRaw = Get-Prop $p 'localCopies'
    if ($null -ne $keepRaw) { $keep = [int]$keepRaw }
    if ($keep -lt 0 -or $keep -gt 3) { Stop-With 'invalid_request' 'A CA keeps 0 to 3 backups of its own.' }
    $cert = Get-CaCurrentCert $ca
    $provider = Get-CaKeyProvider $cert
    $ck = $null
    if ($includeKey) {
        if (-not (Test-SoftwareProvider $provider)) { Stop-With 'key_not_exportable' 'The CA key is not held by a software provider, so it cannot be backed up. Back up the database alone.' }
        $ck = Get-Prop $p '_credentialKey'
        if ($null -eq $ck -or [string](Get-Prop $ck 'id') -eq '' -or [string](Get-Prop $ck 'org') -eq '' -or [string](Get-Prop $ck 'publicKey') -eq '') { Stop-With 'no_credential_key' 'The organization key to seal the password to was not sent.' }
    }
    $dbBytes = Get-CaDbBytes $ca
    $need = ($dbBytes * 3) + [int64]268435456
    if ((Get-FreeBytes ([IO.Path]::GetTempPath())) -lt $need -or (Get-FreeBytes $filesDir) -lt $need) { Stop-With 'low_disk' 'There is not enough free disk space on this computer for the backup.' }
    if ($keep -gt 0 -and (Get-FreeBytes (Get-CaLocalRoot)) -lt ($dbBytes * 2 + [int64]134217728)) { Stop-With 'low_disk' 'There is not enough free disk space for the copy that stays on this computer.' }

    $backupTime = Get-NowText
    $crl = Get-CaCrlNumber
    $stage = New-StageFolder
    $caDir = Join-Path $stage 'ca'
    $null = New-Item -ItemType Directory -Path $caDir
    $password = ''
    if ($includeKey) {
        $password = New-CaPassword
        $secrets = @($password)
        $null = Backup-CARoleService -Path $caDir -Password (ConvertTo-CaSecure $password) -Force
    } else {
        $null = Backup-CARoleService -Path $caDir -DatabaseOnly -Force
    }

    # database.zip: the DataBase folder Backup-CARoleService made
    $dbSrc = Join-Path $caDir 'DataBase'
    if (-not (Test-Path -LiteralPath $dbSrc -PathType Container)) { Stop-With 'backup_empty' 'The CA backup holds no database.' }
    $zipSrc = Join-Path $stage 'zipsrc'
    $null = New-Item -ItemType Directory -Path $zipSrc
    Move-Item -LiteralPath $dbSrc -Destination (Join-Path $zipSrc 'DataBase')
    New-CaZip $zipSrc (Join-Path $filesDir 'database.zip')
    $parts = @(New-CaPartInfo $filesDir 'database.zip' 'database')
    if (Get-CaZipProblem (Join-Path $filesDir 'database.zip') ([int64]4294967296)) { Stop-With 'backup_bad' 'The database part of the backup is not a valid archive.' }

    if ($includeKey) {
        $p12 = @(Get-ChildItem -LiteralPath $caDir -File -Filter '*.p12')
        if ($p12.Count -ne 1) { Stop-With 'backup_no_key' 'The CA backup holds no key file.' }
        Copy-Item -LiteralPath $p12[0].FullName -Destination (Join-Path $filesDir 'ca-key.p12')
        $parts += @(New-CaPartInfo $filesDir 'ca-key.p12' 'key')
    }

    # the configuration (CRL and AIA addresses, policy and exit module settings, validity)
    if (-not (Export-CaConfig (Join-Path $filesDir 'config.reg'))) { Stop-With 'config_export_failed' 'The CA configuration could not be exported.' }
    $parts += @(New-CaPartInfo $filesDir 'config.reg' 'config')

    # the published templates (enterprise CAs; the definitions live in Active Directory and are not backed up here)
    $templates = $null
    if ($ca.Enterprise) {
        $templates = Get-CaPublishedTemplates
        if ($null -ne $templates) {
            $tj = ConvertTo-Json -InputObject ([ordered]@{ published = @($templates) }) -Compress
            [IO.File]::WriteAllText((Join-Path $filesDir 'templates.json'), $tj, (New-Object System.Text.UTF8Encoding($false)))
            $parts += @(New-CaPartInfo $filesDir 'templates.json' 'templates')
        }
    }

    # CertEnroll (the CA certificates and published lists) and CAPolicy.inf, for a rebuilt server
    $ceSrc = Join-Path $stage 'ce'
    $null = New-Item -ItemType Directory -Path $ceSrc
    $enroll = Get-CaCertEnrollDir
    if (Test-Path -LiteralPath $enroll -PathType Container) { Copy-Item -LiteralPath $enroll -Destination (Join-Path $ceSrc 'CertEnroll') -Recurse -Force }
    $policy = Join-Path ([Environment]::GetFolderPath('Windows')) 'CAPolicy.inf'
    if (Test-Path -LiteralPath $policy -PathType Leaf) { Copy-Item -LiteralPath $policy -Destination (Join-Path $ceSrc 'CAPolicy.inf') }
    if (@(Get-ChildItem -LiteralPath $ceSrc -Recurse -File).Count -gt 0) {
        New-CaZip $ceSrc (Join-Path $filesDir 'certenroll.zip')
        $parts += @(New-CaPartInfo $filesDir 'certenroll.zip' 'certenroll')
    }

    $hashes = @(Get-CaCertHashes $ca)
    $thumb = ''
    if ($null -ne $cert) { $thumb = [string]$cert.Thumbprint } elseif ($hashes.Count -gt 0) { $thumb = $hashes[$hashes.Count - 1] }
    if ($thumb -eq '') { Stop-With 'no_ca_certificate' 'The CA certificate could not be found.' }
    $osBuild = Get-OsVersionText
    $hostName = $ca.Server

    $manifest = [ordered]@{
        caName = $ca.Name; caType = $ca.Type; caThumbprint = $thumb; caCertHashes = $hashes; keyProvider = $provider; includeKey = $includeKey
        hostName = $hostName; osBuild = $osBuild; dbBytes = $dbBytes; crlNumber = $crl; backupTime = $backupTime
        templates = $templates; distribution = (Get-CaDistributionPoints); parts = $parts
        notIncluded = @('Web Enrollment', 'NDES and its RA keys', 'the OCSP responder', 'custom policy and exit modules', 'a key held in an HSM')
    }
    $manifestText = ConvertTo-Json -InputObject $manifest -Compress -Depth 8
    $partNames = @($parts | ForEach-Object { [string]$_.name })
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd\THHmmss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    Save-CaLocalCopy $filesDir $partNames $stamp $keep $manifestText

    $data = [ordered]@{
        caName = $ca.Name; caType = $ca.Type; caThumbprint = $thumb; caCertHashes = $hashes; keyProvider = $provider; includeKey = $includeKey
        hostName = $hostName; osBuild = $osBuild; crlNumber = $crl; backupTime = $backupTime; parts = $parts
    }
    if ($includeKey) { $data['password'] = New-CaSealedPassword ([string]$ck.publicKey) ([string]$ck.org) ([string]$ck.id) $password }
    $data['manifest'] = $manifest
    $done = $true
    Write-Result $true $data $null $null
} catch {
    Stop-ForCaError $_ $secrets
} finally {
    $password = ''
    Remove-StageFolder $stage
    if (-not $done -and $filesDir -ne '') { Clear-JobFiles $filesDir }
}
