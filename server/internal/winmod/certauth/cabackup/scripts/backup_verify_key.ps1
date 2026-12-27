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
# What the two verify scripts share (ADR-0103, package C1): the structural checks of a stored backup, run on the CA's computer on
# the parts the server sends as the run's inputs (WP-M2). A check names what it looked at and never a file's content.
# ======================================================================================================================
function New-CaCheck([string]$fn_Name, [bool]$fn_Ok, [string]$fn_Note) {
    return [ordered]@{ name = $fn_Name; ok = $fn_Ok; note = $fn_Note }
}
# The file of a part among the inputs: part-<name>.
function Get-CaInputPath([string]$fn_Dir, [string]$fn_Name) { return (Join-Path $fn_Dir ('part-' + $fn_Name)) }
# The structural checks of a backup: every part is there with the recorded size and SHA-256, the database is an archive that holds a
# database and nothing that leaves its folder, the configuration holds only CertSvc's keys, the template list reads, the key file has
# the shape of a PKCS#12 file. Returns the checks.
function Get-CaVerifyChecks([string]$fn_Dir, $fn_Parts, [bool]$fn_IncludeKey) {
    $fn_checks = @()
    $fn_names = @()
    $fn_bad = ''
    foreach ($fn_part in @($fn_Parts)) {
        $fn_n = [string](Get-Prop $fn_part 'name')
        $fn_names += $fn_n
        $fn_why = Get-CaPartProblem $fn_Dir $fn_part 'part-'
        if ($fn_why -ne '') { $fn_bad = $fn_bad + $fn_n + ' (' + $fn_why + ') ' }
    }
    if ($fn_bad -ne '') { $fn_checks += (New-CaCheck 'parts_intact' $false ('A part is missing or changed: ' + $fn_bad.Trim())) } else { $fn_checks += (New-CaCheck 'parts_intact' $true ('' + @($fn_Parts).Count + ' parts match their size and SHA-256.')) }
    if ($fn_names -notcontains 'database.zip') {
        $fn_checks += (New-CaCheck 'database_archive' $false 'The backup holds no database part.')
    } else {
        $fn_why = Get-CaZipProblem (Get-CaInputPath $fn_Dir 'database.zip') ([int64]4294967296)
        if ($fn_why -eq '') { $fn_checks += (New-CaCheck 'database_archive' $true 'The database archive holds the database files.') } else { $fn_checks += (New-CaCheck 'database_archive' $false ('The database archive is not usable (' + $fn_why + ').')) }
    }
    if ($fn_names -contains 'config.reg') {
        $fn_why = Get-CaRegProblem (Get-CaInputPath $fn_Dir 'config.reg')
        if ($fn_why -eq '') { $fn_checks += (New-CaCheck 'config_file' $true 'The configuration export holds only the CA service keys.') } else { $fn_checks += (New-CaCheck 'config_file' $false ('The configuration export is not usable (' + $fn_why + ').')) }
    }
    if ($fn_names -contains 'templates.json') {
        $fn_ok = $false
        try {
            $fn_t = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((Get-CaInputPath $fn_Dir 'templates.json')))
            $fn_ok = ($null -ne $fn_t.PSObject.Properties['published'])
        } catch { $fn_ok = $false }
        $fn_checks += (New-CaCheck 'templates_file' $fn_ok $(if ($fn_ok) { 'The template list reads.' } else { 'The template list does not read.' }))
    }
    if ($fn_names -contains 'certenroll.zip') {
        $fn_ok = $false
        try {
            Initialize-CaZip
            $fn_z = [System.IO.Compression.ZipFile]::OpenRead((Get-CaInputPath $fn_Dir 'certenroll.zip'))
            try { $fn_ok = ($fn_z.Entries.Count -gt 0) } finally { $fn_z.Dispose() }
        } catch { $fn_ok = $false }
        $fn_checks += (New-CaCheck 'certenroll_archive' $fn_ok $(if ($fn_ok) { 'The CertEnroll archive opens.' } else { 'The CertEnroll archive does not open.' }))
    }
    if ($fn_IncludeKey) {
        $fn_ok = $false
        if ($fn_names -contains 'ca-key.p12') {
            $fn_b = [IO.File]::ReadAllBytes((Get-CaInputPath $fn_Dir 'ca-key.p12'))
            $fn_ok = ($fn_b.Length -gt 64 -and $fn_b[0] -eq 0x30)
        }
        $fn_checks += (New-CaCheck 'key_file' $fn_ok $(if ($fn_ok) { 'The key file has the shape of a PKCS#12 file.' } else { 'The key file is missing or is not a PKCS#12 file.' }))
    } elseif ($fn_names -contains 'ca-key.p12') {
        $fn_checks += (New-CaCheck 'key_file' $false 'The backup is database-only but holds a key file.')
    }
    return @($fn_checks)
}
# True when every check passed.
function Test-CaChecks($fn_Checks) {
    foreach ($fn_c in @($fn_Checks)) { if (-not [bool]$fn_c.ok) { return $false } }
    return $true
}
# Opens the key file with the backup's password in memory only (the key is never written to disk: EphemeralKeySet), finds the
# certificate that holds a private key, and signs and verifies a small text with it. Returns {thumbprint, checks[]}.
function Test-CaKeyFile([string]$fn_Path, [string]$fn_Phrase, [string]$fn_Expected) {
    $fn_checks = @()
    $fn_thumb = ''
    $fn_col = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
    $fn_opened = $false
    try {
        $fn_col.Import($fn_Path, $fn_Phrase, [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]32)
        $fn_opened = $true
    } catch { $fn_opened = $false }
    if (-not $fn_opened) {
        $fn_checks += (New-CaCheck 'password_opens_key' $false 'The password does not open the key file.')
        return [pscustomobject]@{ thumbprint = ''; checks = @($fn_checks) }
    }
    $fn_checks += (New-CaCheck 'password_opens_key' $true 'The password opens the key file.')
    $fn_withKey = @($fn_col | Where-Object { $_.HasPrivateKey })
    if ($fn_withKey.Count -eq 0) {
        $fn_checks += (New-CaCheck 'key_present' $false 'The key file holds no private key.')
        return [pscustomobject]@{ thumbprint = ''; checks = @($fn_checks) }
    }
    $fn_pick = $null
    foreach ($fn_c in $fn_withKey) { if ([string]::Equals($fn_c.Thumbprint, $fn_Expected, [StringComparison]::OrdinalIgnoreCase)) { $fn_pick = $fn_c } }
    if ($null -eq $fn_pick) { $fn_pick = $fn_withKey[0] }
    $fn_thumb = [string]$fn_pick.Thumbprint
    $fn_checks += (New-CaCheck 'key_present' $true 'The key file holds a private key.')
    $fn_usable = $false
    try {
        $fn_data = [System.Text.Encoding]::UTF8.GetBytes('easyrmm ca backup key check')
        $fn_rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($fn_pick)
        if ($null -ne $fn_rsa) {
            $fn_sig = $fn_rsa.SignData($fn_data, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $fn_pub = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($fn_pick)
            $fn_usable = $fn_pub.VerifyData($fn_data, $fn_sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        } else {
            $fn_ec = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPrivateKey($fn_pick)
            if ($null -ne $fn_ec) {
                $fn_sig = $fn_ec.SignData($fn_data, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
                $fn_pub = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($fn_pick)
                $fn_usable = $fn_pub.VerifyData($fn_data, $fn_sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
            }
        }
    } catch { $fn_usable = $false }
    $fn_checks += (New-CaCheck 'key_signs' $fn_usable $(if ($fn_usable) { 'The key signs, and the certificate verifies the signature.' } else { 'The key cannot sign.' }))
    $fn_match = [string]::Equals($fn_thumb, $fn_Expected, [StringComparison]::OrdinalIgnoreCase)
    $fn_checks += (New-CaCheck 'key_matches_backup' $fn_match $(if ($fn_match) { 'The key belongs to the CA certificate the backup recorded.' } else { 'The key belongs to another certificate than the one the backup recorded.' }))
    return [pscustomobject]@{ thumbprint = $fn_thumb; checks = @($fn_checks) }
}

$secrets = @()
try {
    if ($null -eq (Get-CaState)) { Stop-With 'module_missing' 'No certification authority is configured on this computer.' }
    $dir = Get-JobInputsDir
    if (-not (Test-JobDir $dir)) { Stop-With 'no_inputs_folder' 'The backup parts did not arrive on this computer.' }
    $parts = Get-Prop $p '_parts'
    if ($null -eq $parts) { Stop-With 'invalid_request' 'The list of the backup parts was not sent.' }
    if (-not [bool](Get-Prop $p 'includeKey')) { Stop-With 'no_key' 'This backup holds no key to check.' }
    $pw = [string](Get-Prop $p 'password')
    if ($pw -eq '') { Stop-With 'invalid_request' 'The backup password was not sent.' }
    $secrets = @($pw)
    $checks = @(Get-CaVerifyChecks $dir $parts $true)
    $thumb = ''
    $keyPath = Get-CaInputPath $dir 'ca-key.p12'
    if (Test-Path -LiteralPath $keyPath -PathType Leaf) {
        $k = Test-CaKeyFile $keyPath $pw ([string](Get-Prop $p 'thumbprint'))
        $thumb = [string]$k.thumbprint
        $checks += @($k.checks)
    }
    Write-Result $true ([ordered]@{ ok = (Test-CaChecks $checks); thumbprint = $thumb; checks = $checks }) $null $null
} catch {
    Stop-ForCaError $_ $secrets
} finally {
    $pw = ''
}
