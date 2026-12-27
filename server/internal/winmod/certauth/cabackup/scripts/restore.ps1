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
# The restore's journal (ADR-0103, package C1): one entry per restore under HKLM\SOFTWARE\EasyRMM\CA\Ops\<opId>, value "entry", in
# hostrun's envelope (journalVersion, opId, kind, action, state, revision, bootTime, createdAt, updatedAt, endedAt, error) with the
# restore's own fields. It is written under the machine-wide mutex Global\EasyRMM-CA and flushed before anything else goes on.
# The states: starting, running, interrupted (never written: the runner decides at its next start), succeeded, rolled_back, failed.
# Shared by the restore script, the status script and the runner.
# ======================================================================================================================
function Get-CaStepNames { return @('prepare', 'collect', 'safety_copy', 'stop', 'restore_db', 'restore_config', 'start', 'reapply', 'templates', 'crl', 'verify') }
function Get-CaTaskName([string]$fn_OpId) { return ('EasyRMM CA restore ' + $fn_OpId.Substring(0, 8)) }
function Get-CaRunnerFile([string]$fn_Sha) { return ('ca-restore-' + $fn_Sha.Substring(0, 8) + '.ps1') }
# The task's folder: parts, the unpacked database, the safety copy, what collect read. Inside the root's protected folder.
function Get-CaWorkFolder([string]$fn_OpId) { return (Join-Path (Get-HostRunFolder 'CA') $fn_OpId.Substring(0, 8)) }
function Initialize-CaRegistry { Initialize-HostRunRegistry 'CA' @('Ops') }
function Lock-Ca { return (Lock-HostRun 'CA') }
function Unlock-Ca($fn_Mx) { Unlock-HostRun $fn_Mx }
function Read-CaEntry([string]$fn_OpId) { return (Read-HostRunJson 'CA' ('Ops\' + $fn_OpId) 'entry') }
# Writes an entry. The caller holds the lock. Every write raises the revision and sets the computer's boot time and the time.
function Write-CaEntry($fn_E) {
    Set-Prop $fn_E 'revision' ([int](Get-Prop $fn_E 'revision') + 1)
    try { Set-Prop $fn_E 'bootTime' (ConvertTo-TimeText (Get-HostBootTime)) } catch { $null = $_ }
    Set-Prop $fn_E 'updatedAt' (Get-NowText)
    $fn_sub = 'Ops\' + [string]$fn_E.opId
    New-HostRunSubKey 'CA' $fn_sub
    Set-HostRunValue 'CA' $fn_sub 'entry' (ConvertTo-Json -InputObject $fn_E -Compress -Depth 10)
}
function Test-CaStateOpen([string]$fn_State) { return ($fn_State -eq 'starting' -or $fn_State -eq 'running' -or $fn_State -eq 'interrupted') }
# The opId of the restore that is not over, or ''. A restore whose entry cannot be read counts as open.
function Get-CaOpenOpId {
    foreach ($fn_id in @(Get-HostRunSubKeyNames 'CA' 'Ops')) {
        try {
            $fn_e = Read-CaEntry $fn_id
            if ($null -ne $fn_e -and (Test-CaStateOpen ([string](Get-Prop $fn_e 'state')))) { return $fn_id }
        } catch { return $fn_id }
    }
    return ''
}
function New-CaSteps {
    $fn_out = @()
    foreach ($fn_n in @(Get-CaStepNames)) { $fn_out += [pscustomobject][ordered]@{ name = $fn_n; state = 'pending'; at = $null; note = '' } }
    return @($fn_out)
}
# Sets a step's state in the entry (in memory). States: pending, running, done, skipped, failed.
function Set-CaStep($fn_E, [string]$fn_Name, [string]$fn_State, [string]$fn_Note) {
    foreach ($fn_s in @($fn_E.steps)) {
        if ([string]$fn_s.name -eq $fn_Name) {
            Set-Prop $fn_s 'state' $fn_State
            Set-Prop $fn_s 'at' (Get-NowText)
            Set-Prop $fn_s 'note' $fn_Note
        }
    }
}
# The name of the first step that is not done or skipped, '' when none is left.
function Get-CaFirstOpenStep($fn_E) {
    foreach ($fn_s in @($fn_E.steps)) {
        $fn_st = [string]$fn_s.state
        if ($fn_st -ne 'done' -and $fn_st -ne 'skipped') { return [string]$fn_s.name }
    }
    return ''
}
# restore_status's answer: {state, steps, reapplied, reason}. state is running, succeeded, rolled_back, failed or none.
function Get-CaStatusData([string]$fn_OpId) {
    $fn_e = Read-CaEntry $fn_OpId
    if ($null -eq $fn_e) { return [ordered]@{ state = 'none'; steps = @(); reapplied = $null; reason = '' } }
    $fn_s = [string](Get-Prop $fn_e 'state')
    if (Test-CaStateOpen $fn_s) { $fn_s = 'running' }
    $fn_steps = @()
    foreach ($fn_x in @($fn_e.steps)) { $fn_steps += [ordered]@{ name = [string]$fn_x.name; state = [string]$fn_x.state; at = (Get-Prop $fn_x 'at'); note = [string](Get-Prop $fn_x 'note') } }
    $fn_reason = ''
    $fn_err = Get-Prop $fn_e 'error'
    if ($null -ne $fn_err) { $fn_reason = [string](Get-Prop $fn_err 'code') }
    return [ordered]@{ state = $fn_s; steps = @($fn_steps); reapplied = (Get-Prop $fn_e 'reapplied'); reason = $fn_reason }
}

# ======================================================================================================================
# Starting a restore (ADR-0103 section 5.4, package C1): the restore script checks everything that can be checked before a change,
# moves the fetched parts from the run's inputs into the task's protected folder, writes the journal entry, arms the runner (hostrun's
# folder, file and SYSTEM task) and waits until the runner has taken over. After that the agent, the server and a restart may come and go.
# ======================================================================================================================
# Takes the old runner files and long-closed entries away. Nothing is removed while a restore is open.
function Remove-CaOldRecords([string]$fn_KeepFile) {
    if ((Get-CaOpenOpId) -ne '') { return }
    $fn_dir = Get-HostRunFolder 'CA'
    foreach ($fn_f in @(Get-ChildItem -LiteralPath $fn_dir -File -Filter 'ca-restore-*.ps1' -ErrorAction SilentlyContinue)) {
        if ($fn_f.Name -ne $fn_KeepFile) { $null = Remove-HostRunFile 'CA' $fn_f.FullName }
    }
    foreach ($fn_id in @(Get-HostRunSubKeyNames 'CA' 'Ops')) {
        $fn_e = $null
        try { $fn_e = Read-CaEntry $fn_id } catch { $fn_e = $null }
        $fn_end = $null
        if ($null -ne $fn_e) { $fn_end = ConvertTo-UtcTime (Get-Prop $fn_e 'endedAt') }
        if ($null -ne $fn_end -and ([datetime]::UtcNow - $fn_end).TotalDays -gt 30) {
            Remove-HostRunSubKey 'CA' ('Ops\' + $fn_id)
            $fn_w = Get-CaWorkFolder $fn_id
            if (Test-Path -LiteralPath $fn_w) { try { Remove-Item -LiteralPath $fn_w -Recurse -Force -ErrorAction Stop } catch { $null = $_ } }
        }
    }
}
# Takes away what a start that did not finish made: the task, the entry and the folder. Nothing of the CA was touched by then.
function Remove-CaStartup([string]$fn_OpId) {
    try { Unregister-ScheduledTask -TaskName (Get-CaTaskName $fn_OpId) -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
    $fn_mx = Lock-Ca
    try { Remove-HostRunSubKey 'CA' ('Ops\' + $fn_OpId) } finally { Unlock-Ca $fn_mx }
    $fn_w = Get-CaWorkFolder $fn_OpId
    if (Test-Path -LiteralPath $fn_w) { try { Remove-Item -LiteralPath $fn_w -Recurse -Force -ErrorAction Stop } catch { $null = $_ } }
}

function Invoke-CaRestoreStart($fn_P, [string]$fn_RunText, [string]$fn_RunSha) {
    if ($null -eq (Get-CaState)) { Stop-With 'module_missing' 'No certification authority is configured on this computer.' }
    $fn_policy = ''
    try { $fn_policy = (Get-ExecutionPolicy -Scope MachinePolicy).ToString() } catch { $fn_policy = '' }
    if ($fn_policy -eq 'AllSigned') { Stop-With 'runner_unavailable' 'This computer only runs signed scripts, so the restore cannot run as a task.' }
    if ((Get-Sha256Text $fn_RunText) -ne $fn_RunSha) { Stop-With 'runner_unavailable' 'The restore runner does not match its pin.' }
    $fn_opId = ([string](Get-Prop $fn_P 'opId')).ToLowerInvariant()
    if ($fn_opId -notmatch '^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$') { Stop-With 'invalid_request' 'The restore has no valid ID.' }
    $fn_caName = [string](Get-Prop $fn_P 'caName')
    $fn_thumb = ([string](Get-Prop $fn_P 'caThumbprint')).ToUpperInvariant()
    $fn_restoreConfig = [bool](Get-Prop $fn_P 'restoreConfig')
    $fn_restoreTemplates = [bool](Get-Prop $fn_P 'restoreTemplates')
    $fn_ack = [bool](Get-Prop $fn_P 'ackOutside')
    $fn_maxGap = 500
    $fn_g = Get-Prop $fn_P 'maxCrlGap'
    if ($null -ne $fn_g) { $fn_maxGap = [int]$fn_g }
    $fn_backupCrl = Get-Prop $fn_P 'crlNumber'
    $fn_bt = $null
    try { $fn_bt = ConvertTo-UtcTime (Get-Prop $fn_P 'backupTime') } catch { $fn_bt = $null }
    if ($null -eq $fn_bt) { Stop-With 'invalid_request' 'The time of the backup is not valid.' }
    $fn_parts = @()
    foreach ($fn_x in @(Get-Prop $fn_P '_parts')) {
        if ($null -eq $fn_x) { continue }
        $fn_n = [string](Get-Prop $fn_x 'name')
        if ($fn_n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { Stop-With 'invalid_request' 'A part of the backup has an invalid name.' }
        $fn_parts += [pscustomobject][ordered]@{ name = $fn_n; size = [int64](Get-Prop $fn_x 'size'); sha256 = ([string](Get-Prop $fn_x 'sha256')).ToLowerInvariant() }
    }
    $fn_names = @($fn_parts | ForEach-Object { [string]$_.name })
    if ($fn_names -notcontains 'database.zip') { Stop-With 'invalid_request' 'The backup holds no database part.' }
    if ($fn_restoreConfig -and $fn_names -notcontains 'config.reg') { Stop-With 'invalid_request' 'The backup holds no configuration part.' }
    if ($fn_restoreTemplates -and $fn_names -notcontains 'templates.json') { Stop-With 'invalid_request' 'The backup holds no template list.' }
    $fn_known = @()
    foreach ($fn_k in @(Get-Prop $fn_P '_knownRevocations')) {
        if ($null -eq $fn_k) { continue }
        $fn_s = ([string](Get-Prop $fn_k 'serial')).ToLowerInvariant()
        if ($fn_s -notmatch '^[0-9a-f]{2,40}$') { continue }
        $fn_known += [ordered]@{ serial = $fn_s; reason = [string](Get-Prop $fn_k 'reason'); at = [string](Get-Prop $fn_k 'at') }
    }

    # this computer's CA, and that it is the backup's
    $fn_ca = Get-CaState
    if ($null -eq $fn_ca) { Stop-With 'module_missing' 'No certification authority is configured on this computer.' }
    if (-not [string]::Equals($fn_caName, $fn_ca.Name, [StringComparison]::OrdinalIgnoreCase)) { Stop-With 'ca_mismatch' 'The certification authority on this computer has another name than the backup.' }
    if ((Get-CaCertHashes $fn_ca) -notcontains $fn_thumb) { Stop-With 'different_ca' 'The backup is of another CA: its certificate is not one this CA has had.' }
    if (Test-OsOlder ([string](Get-Prop $fn_P 'osBuild')) (Get-OsVersionText)) { Stop-With 'os_older' 'The backup was made on a newer Windows than this computer runs.' }
    if (Test-CaClustered) { Stop-With 'clustered' 'This CA is on a cluster; its restore is not supported.' }
    if (Test-CaRoleSeparation $fn_ca) { Stop-With 'role_separation' 'Role separation is on for this CA; its restore is not supported.' }

    # the parts, as they arrived
    $fn_inDir = Get-JobInputsDir
    if (-not (Test-JobDir $fn_inDir)) { Stop-With 'no_inputs_folder' 'The backup parts did not arrive on this computer.' }
    $fn_sum = [int64]0
    foreach ($fn_part in $fn_parts) {
        $fn_why = Get-CaPartProblem $fn_inDir $fn_part 'part-'
        if ($fn_why -ne '') { Stop-With 'part_changed' ('A part of the backup did not arrive whole (' + [string]$fn_part.name + ', ' + $fn_why + ').') }
        $fn_sum += [int64]$fn_part.size
    }
    $fn_why = Get-CaZipProblem (Join-Path $fn_inDir 'part-database.zip') ([int64]4294967296)
    if ($fn_why -ne '') { Stop-With 'backup_bad' ('The database part of the backup is not usable (' + $fn_why + ').') }
    if ($fn_restoreConfig) {
        $fn_why = Get-CaRegProblem (Join-Path $fn_inDir 'part-config.reg')
        if ($fn_why -ne '') { Stop-With 'backup_bad' ('The configuration part of the backup is not usable (' + $fn_why + ').') }
    }
    $fn_live = Get-CaCrlNumber
    if ($null -ne $fn_live -and $null -ne $fn_backupCrl -and ($fn_live - [int64]$fn_backupCrl) -gt $fn_maxGap) { Stop-With 'crl_gap_too_large' 'The CRL number has moved too far since the backup.' }
    $fn_dbOpen = ($null -ne (Get-CaRows (Get-CaConfigString $fn_ca) @('RequestID') @(,@('RequestID', 1, 1))))
    if (-not $fn_dbOpen -and -not $fn_ack) { Stop-With 'needs_ack' 'The CA database does not open, so what was revoked or issued since the backup cannot be read. Confirm that the restore may go on without it.' }
    $fn_need = ($fn_sum * 4) + ((Get-CaDbBytes $fn_ca) * 2) + [int64]268435456
    if ((Get-FreeBytes (Get-HostRunFolder 'CA')) -lt $fn_need) { Stop-With 'low_disk' 'There is not enough free disk space on this computer for the restore.' }

    # the entry, the folder, the parts, the runner and its task
    $fn_state = Get-HostRunFolderState 'CA'
    if ($fn_state -eq 'missing') { New-HostRunFolder 'CA'; $fn_state = Get-HostRunFolderState 'CA' }
    if ($fn_state -ne 'ok') { Stop-With 'runner_unavailable' 'The folder for the restore is not protected as it must be; it was not changed.' }
    $fn_file = Get-CaRunnerFile $fn_RunSha
    Remove-CaOldRecords $fn_file
    $fn_mx = Lock-Ca
    try {
        Initialize-CaRegistry
        if ((Get-CaOpenOpId) -ne '') { Stop-With 'restore_running' 'Another CA restore is still open on this computer.' }
        if ($null -ne (Read-CaEntry $fn_opId)) { Stop-With 'restore_running' 'This restore was started already.' }
        $fn_boot = $null
        try { $fn_boot = ConvertTo-TimeText (Get-HostBootTime) } catch { $fn_boot = $null }
        $fn_now = Get-NowText
        $fn_e = [pscustomobject][ordered]@{
            journalVersion = 1; opId = $fn_opId; kind = 'ca_restore'; action = 'certificate_authority.restore'; state = 'starting'; revision = 0
            bootTime = $fn_boot; createdAt = $fn_now; updatedAt = $fn_now; endedAt = $null; error = $null
            caName = $fn_ca.Name; caThumbprint = $fn_thumb; backupTime = (ConvertTo-TimeText $fn_bt); crlNumber = $fn_backupCrl; maxCrlGap = $fn_maxGap
            restoreConfig = $fn_restoreConfig; restoreTemplates = $fn_restoreTemplates; ackOutside = $fn_ack
            parts = @($fn_parts); known = @($fn_known); steps = @(New-CaSteps)
            dbOpen = $fn_dbOpen; hasSafety = $false; configRestored = $false; reapplied = $null
        }
        Write-CaEntry $fn_e
    } finally { Unlock-Ca $fn_mx }
    try {
        $fn_work = Get-CaWorkFolder $fn_opId
        $null = New-Item -ItemType Directory -Path (Join-Path $fn_work 'parts') -Force
        foreach ($fn_part in $fn_parts) { Move-Item -LiteralPath (Join-Path $fn_inDir ('part-' + [string]$fn_part.name)) -Destination (Join-Path (Join-Path $fn_work 'parts') ([string]$fn_part.name)) }
        Write-HostRunFile 'CA' $fn_file $fn_RunText $fn_RunSha
        $fn_cmd = Get-HostRunCommand (Get-HostRunFolder 'CA') $fn_file $fn_RunSha ('~CaOpId=''' + $fn_opId + ''';') 'CaRunSha'
        Register-HostRunTask (Get-CaTaskName $fn_opId) $fn_cmd @((New-ScheduledTaskTrigger -AtStartup)) $true
        Start-ScheduledTask -TaskName (Get-CaTaskName $fn_opId) -ErrorAction Stop
    } catch {
        Remove-CaStartup $fn_opId
        Stop-With 'runner_unavailable' 'The restore could not be armed on this computer; nothing was changed.'
    }
    $fn_until = [datetime]::UtcNow.AddSeconds(90)
    while ([datetime]::UtcNow -lt $fn_until) {
        $fn_x = $null
        try { $fn_x = Read-CaEntry $fn_opId } catch { $fn_x = $null }
        if ($null -ne $fn_x -and [string](Get-Prop $fn_x 'state') -ne 'starting') { return [ordered]@{ started = $true; opId = $fn_opId } }
        Start-Sleep -Milliseconds 500
    }
    Remove-CaStartup $fn_opId
    Stop-With 'runner_unavailable' 'The restore task did not start; nothing was changed.'
}

$CaRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKZnVuY3Rpb24gU3RvcC1XaXRoKCRjb2RlLCAkbWVzc2FnZSkgeyB0aHJvdyAoJ0VBU1lSTU0tU1RPUCAnICsgJGNvZGUgKyAnOiAnICsgJG1lc3NhZ2UpIH0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4gKEFEUi0wMTAxLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCk6IHdoYXQgYSBtb2R1bGUgbmVlZHMgdG8gcnVuIHNvbWV0aGluZyBvbiBhIGNvbXB1dGVyIHRoYXQgc3Vydml2ZXMgdGhlIGFnZW50LCB0aGUKIyBzZXJ2ZXIgYW5kIGEgcmVzdGFydC4gQSBqb3VybmFsIGluIHRoZSByZWdpc3RyeSAob25lIEpTT04gdmFsdWUgcGVyIGVudHJ5LCB3cml0dGVuIGFuZCBmbHVzaGVkIHVuZGVyIGEgbWFjaGluZS13aWRlIG11dGV4KSwgYQojIHByb3RlY3RlZCBmb2xkZXIgZm9yIHRoZSBmaWxlcyBhIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBydW5zLCBhbmQgdGhhdCB0YXNrLiBFYWNoIGhlbHBlciB0YWtlcyBhIFJPT1QgbmFtZTogSHlwZXJWICh0aGUgSHlwZXItVgojIHJ1bm5lciksIENoYW5nZSAoa2VlcC1vci1yZXZlcnQgb2YgYSBjaGFuZ2UsIGNoYW5nZS50eHQpIG9yIENBIChhbiBBRCBDUyByZXN0b3JlKS4gVGhlIHJvb3QgbmFtZXMgdGhlIHJlZ2lzdHJ5IGtleQojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cPFJvb3Q+IGFuZCB0aGUgZm9sZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cPFJvb3Q+LgojCiMgVGhlIG1vZHVsZSB0aGF0IGluY2x1ZGVzIHRoaXMgZmlsZSBwcm92aWRlcyBTdG9wLVdpdGggKGl0IGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCkuIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkIChob3N0cnVuL3ByZWZpeC5weSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKZnVuY3Rpb24gR2V0LVByb3AoJGZuX28sICRmbl9uYW1lKSB7CiAgICBpZiAoJG51bGwgLW5lICRmbl9vIC1hbmQgJG51bGwgLW5lICRmbl9vLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKSB7IHJldHVybiAkZm5fby4kZm5fbmFtZSB9CiAgICByZXR1cm4gJG51bGwKfQoKZnVuY3Rpb24gR2V0LU5vd1RleHQgewogICAgcmV0dXJuIFtkYXRldGltZV06OlV0Y05vdy5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQojIEEgdGltZSBmcm9tIHRoZSBqb3VybmFsICh0ZXh0LCBvciBhIGRhdGUgd2hlbiBQb3dlclNoZWxsIDcgYWxyZWFkeSBtYWRlIG9uZSkgYXMgVVRDLCBvciAkbnVsbCBmb3Igbm90aGluZy4KZnVuY3Rpb24gQ29udmVydFRvLVV0Y1RpbWUoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YgLW9yIFtzdHJpbmddJGZuX3YgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBpZiAoJGZuX3YgLWlzIFtkYXRldGltZV0pIHsgcmV0dXJuICRmbl92LlRvVW5pdmVyc2FsVGltZSgpIH0KICAgICRmbl9zdHlsZXMgPSBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbAogICAgcmV0dXJuIFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX3YsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsICRmbl9zdHlsZXMpCn0KZnVuY3Rpb24gQ29udmVydFRvLVRpbWVUZXh0KCRmbl92KSB7CiAgICAkZm5fdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl92CiAgICBpZiAoJG51bGwgLWVxICRmbl90KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX3QuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3MuZmZmWicsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUpCn0KZnVuY3Rpb24gR2V0LUhvc3RCb290VGltZSB7CiAgICAkZm5fb3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl9vcy5MYXN0Qm9vdFVwVGltZSkuVG9Vbml2ZXJzYWxUaW1lKCkKfQojIFNldHMgYSBwcm9wZXJ0eSwgYWRkaW5nIGl0IHRvIGFuIG9iamVjdCByZWFkIGZyb20gSlNPTiB0aGF0IGRvZXMgbm90IGhhdmUgaXQgeWV0ICh0aGUgc2NoZW1hIG9ubHkgZXZlciBncm93cykuCmZ1bmN0aW9uIFNldC1Qcm9wKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lLCAkZm5fVmFsdWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fTmFtZV0pIHsgJGZuX28uJGZuX05hbWUgPSAkZm5fVmFsdWUgfSBlbHNlIHsgQWRkLU1lbWJlciAtSW5wdXRPYmplY3QgJGZuX28gLU5vdGVQcm9wZXJ0eU5hbWUgJGZuX05hbWUgLU5vdGVQcm9wZXJ0eVZhbHVlICRmbl9WYWx1ZSAtRm9yY2UgfQp9CiMgQSBmaWVsZCBvZiBhbiBvYmplY3Qgb3Igb2YgYSBoYXNodGFibGUgKEdldC1Qcm9wIHJlYWRzIGFuIG9iamVjdCdzIHByb3BlcnRpZXMgb25seSkuCmZ1bmN0aW9uIEdldC1GaWVsZCgkZm5fbywgW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9vIC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fby5Db250YWlucygkZm5fTmFtZSkpIHsgcmV0dXJuICRmbl9vWyRmbl9OYW1lXSB9CiAgICAgICAgcmV0dXJuICRudWxsCiAgICB9CiAgICByZXR1cm4gKEdldC1Qcm9wICRmbl9vICRmbl9OYW1lKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1TZWNvbmRzTGltaXQoJGZuX3YsIFtpbnRdJGZuX0RlZmF1bHQpIHsKICAgICRmbl9uID0gMAogICAgaWYgKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl92LCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1ndCAwKSB7IHJldHVybiAkZm5fbiB9CiAgICByZXR1cm4gJGZuX0RlZmF1bHQKfQoKIyAtLS0tIHRoZSByZWdpc3RyeTogb25lIGtleSBwZXIgb3BlcmF0aW9uLCBvbmUgSlNPTiB2YWx1ZSBpbiBpdCAoYWxsIG9yIG5vdGhpbmcpIC0tLS0KIyBUaGUgd29yZHMgYSByZWZ1c2FsIHVzZXMgZm9yIGEgcm9vdC4KZnVuY3Rpb24gR2V0LUhvc3RSdW5MYWJlbChbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnSHlwZXItVicgfQogICAgaWYgKCRmbl9Sb290IC1lcSAnQ2hhbmdlJykgeyByZXR1cm4gJ2NoYW5nZScgfQogICAgcmV0dXJuICRmbl9Sb290Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5CYXNlIHsKICAgIHJldHVybiBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKfQojIFRoZSByb290IGtleSBpcyBtYWRlIHdpdGggYW4gYWNjZXNzIGxpc3Qgb2YgU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5LCBzbyBhIHVzZXIgY2Fubm90IHdyaXRlIGEgam91cm5hbCBlbnRyeSBvciBhIGhvbGQuCmZ1bmN0aW9uIEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmdbXV0kZm5fU3VicykgewogICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgewogICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkdHJ1ZSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9ycyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuUmVnaXN0cnlTZWN1cml0eQogICAgICAgICAgICAgICAgJGZuX3JzLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlBBSShBO0NJO0tBOzs7U1kpKEE7Q0k7S0E7OztCQSknKQogICAgICAgICAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLkNyZWF0ZVN1YktleSgkZm5fcGF0aCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleVBlcm1pc3Npb25DaGVja106OlJlYWRXcml0ZVN1YlRyZWUsICRmbl9ycykKICAgICAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1N1YnMpKSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX3MpOyAkZm5fay5DbG9zZSgpIH0KICAgICAgICAkZm5fa2V5LkNsb3NlKCkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIE9wZW4tSG9zdFJ1bktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgewogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICAgICBpZiAoJGZuX1N1YiAtbmUgJycpIHsgJGZuX3BhdGggPSAkZm5fcGF0aCArICdcJyArICRmbl9TdWIgfQogICAgICAgIHJldHVybiAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkZm5fV3JpdGUpCiAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBUZXN0LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9rLkNsb3NlKCkKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIE5ldy1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX1N1Yik7ICRmbl9rLkNsb3NlKCkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rZXkgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJycgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgeyByZXR1cm4gfQogICAgdHJ5IHsgJGZuX2tleS5EZWxldGVTdWJLZXlUcmVlKCRmbl9TdWIsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blN1YktleU5hbWVzKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuIEAoKSB9CiAgICB0cnkgeyByZXR1cm4gQCgkZm5fay5HZXRTdWJLZXlOYW1lcygpKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuICRudWxsIH0KICAgIHRyeSB7IHJldHVybiAkZm5fay5HZXRWYWx1ZSgkZm5fTmFtZSkgfSBmaW5hbGx5IHsgJGZuX2suQ2xvc2UoKSB9Cn0KIyBBIHZhbHVlIGlzIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdG8gZGlzayBiZWZvcmUgYW55dGhpbmcgZWxzZSBnb2VzIG9uLgpmdW5jdGlvbiBTZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIGlzIG5vdCB0aGVyZS4nKSB9CiAgICB0cnkgewogICAgICAgICRmbl9rLlNldFZhbHVlKCRmbl9OYW1lLCAkZm5fVGV4dCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZhbHVlS2luZF06OlN0cmluZykKICAgICAgICAkZm5fay5GbHVzaCgpCiAgICB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZWFkLUhvc3RSdW5Kc29uKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX3QgPSBHZXQtSG9zdFJ1blZhbHVlICRmbl9Sb290ICRmbl9TdWIgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QgLW9yIFtzdHJpbmddJGZuX3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRmbl90KSkKfQojIFRoZSB3aG9sZSBrZXkgb2YgYSByb290LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsgJGZuX2Jhc2UuRGVsZXRlU3ViS2V5VHJlZSgnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KCiMgLS0tLSB0aGUgbXV0ZXhlcyAoU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5KSAtLS0tCmZ1bmN0aW9uIE5ldy1OYW1lZE11dGV4KFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9jcmVhdGVkID0gJGZhbHNlCiAgICB0cnkgewogICAgICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4U2VjdXJpdHkKICAgICAgICBmb3JlYWNoICgkZm5fc2lkIGluIEAoJ1MtMS01LTE4JywgJ1MtMS01LTMyLTU0NCcpKSB7CiAgICAgICAgICAgICRmbl93aG8gPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyICRmbl9zaWQKICAgICAgICAgICAgJGZuX3J1bGUgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4QWNjZXNzUnVsZSAoJGZuX3dobywgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4UmlnaHRzXTo6RnVsbENvbnRyb2wsIFtTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5BY2Nlc3NDb250cm9sVHlwZV06OkFsbG93KQogICAgICAgICAgICAkZm5fc2VjLkFkZEFjY2Vzc1J1bGUoJGZuX3J1bGUpCiAgICAgICAgfQogICAgICAgIHJldHVybiAoTmV3LU9iamVjdCBTeXN0ZW0uVGhyZWFkaW5nLk11dGV4KCRmYWxzZSwgJGZuX05hbWUsIFtyZWZdJGZuX2NyZWF0ZWQsICRmbl9zZWMpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSkpCiAgICB9Cn0KIyBUaGUgam91cm5hbCdzIG11dGV4OiBHbG9iYWxcRWFzeVJNTS1IeXBlclYtSm91cm5hbCwgR2xvYmFsXEVhc3lSTU0tQ2hhbmdlLCBHbG9iYWxcRWFzeVJNTS1DQS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5NdXRleE5hbWUoW3N0cmluZ10kZm5fUm9vdCkgewogICAgaWYgKCRmbl9Sb290IC1lcSAnSHlwZXJWJykgeyByZXR1cm4gJ0dsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsJyB9CiAgICByZXR1cm4gKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QpCn0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1Ib3N0UnVuIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stSG9zdFJ1bihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoR2V0LUhvc3RSdW5NdXRleE5hbWUgJGZuX1Jvb3QpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMzAwMDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsKICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBvbiB0aGlzIGNvbXB1dGVyIGlzIGJ1c3kuIFRyeSBhZ2Fpbi4nKQogICAgfQogICAgcmV0dXJuICRmbl9teAp9CmZ1bmN0aW9uIFVubG9jay1Ib3N0UnVuKCRmbl9NeCkgewogICAgdHJ5IHsgJGZuX014LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRmbl9NeC5EaXNwb3NlKCkKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJvb3QncyBydW5uZXIgbXV0ZXg6IHRoZSBtdXRleCBpcyBhc2tlZCBmb3IsIGFuZCB0YWtlbiBvbmx5IGlmIG5vYm9keSBoYXMgaXQuCmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blJ1bm5pbmcoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX214ID0gTmV3LU5hbWVkTXV0ZXggKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QgKyAnLVJ1bm5lcicpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKCRmbl9nb3QpIHsgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgJGZuX214LkRpc3Bvc2UoKQogICAgcmV0dXJuICgtbm90ICRmbl9nb3QpCn0KCiMgLS0tLSB0aGUgZm9sZGVyIGFuZCBmaWxlcyBvZiBhIHJvb3QsIGFuZCB0aGUgc2NoZWR1bGVkIHRhc2sgdGhhdCBydW5zIHRoZW0gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtU2hhMjU2VGV4dChbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgIHRyeSB7IHJldHVybiAoW0JpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRmbl9zaGEuQ29tcHV0ZUhhc2goW1N5c3RlbS5UZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRCeXRlcygkZm5fVGV4dCkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSkgfSBmaW5hbGx5IHsgJGZuX3NoYS5EaXNwb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuRm9sZGVyKFtzdHJpbmddJGZuX1Jvb3QpIHsgcmV0dXJuIChKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpKSAoJ0Vhc3lSTU1cJyArICRmbl9Sb290KSkgfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkFjbFRleHQgeyByZXR1cm4gJ0Q6UChBO09JQ0k7RkE7OztTWSkoQTtPSUNJO0ZBOzs7QkEpJyB9CiMgJ29rJywgJ21pc3NpbmcnLCBvciAnYWNsJyAoYW4gb3duZXIgb3RoZXIgdGhhbiBTWVNURU0gb3IgQWRtaW5pc3RyYXRvcnMsIG9yIGFueSBvdGhlciBhY2Nlc3MgbGlzdDogbmV2ZXIgcmVwYWlyZWQgYnkgaXRzZWxmKS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZiAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJ21pc3NpbmcnIH0KICAgICRmbl9hY2wgPSBHZXQtQWNsIC1MaXRlcmFsUGF0aCAkZm5fZgogICAgJGZuX293bmVyID0gJGZuX2FjbC5HZXRPd25lcihbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZQogICAgaWYgKCRmbl9vd25lciAtbmUgJ1MtMS01LTE4JyAtYW5kICRmbl9vd25lciAtbmUgJ1MtMS01LTMyLTU0NCcpIHsgcmV0dXJuICdhY2wnIH0KICAgICMgV2luZG93cyBhZGRzIHRoZSBhdXRvLWluaGVyaXRlZCBmbGFnIChBSSkgd2hlbmV2ZXIgYW4gYWRtaW5pc3RyYXRvciBlZGl0cyBhIHByb3RlY3RlZCBsaXN0OyB3aG8gaGFzIGFjY2VzcyBkb2VzIG5vdCBjaGFuZ2UKICAgIGlmICgoJGZuX2FjbC5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnQWNjZXNzJykgLXJlcGxhY2UgJ15EOlBBSScsICdEOlAnKSAtbmUgKEdldC1Ib3N0UnVuQWNsVGV4dCkpIHsgcmV0dXJuICdhY2wnIH0KICAgIHJldHVybiAnb2snCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX2YgPSBHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdAogICAgJGZuX3BhcmVudCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhcmVudCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX3BhcmVudCB9CiAgICAkZm5fc2VjID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5EaXJlY3RvcnlTZWN1cml0eQogICAgJGZuX3NlYy5TZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgoR2V0LUhvc3RSdW5BY2xUZXh0KSkKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2YsICRmbl9zZWMpCn0KZnVuY3Rpb24gV3JpdGUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpICRmbl9OYW1lCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRmbl9ub3cgPSBHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX3BhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpCiAgICAgICAgaWYgKCRmbl9ub3cgLWVxICRmbl9TaGEpIHsgcmV0dXJuIH0KICAgIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06OldyaXRlQWxsVGV4dCgkZm5fcGF0aCwgJGZuX1RleHQsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKfQojIEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgdGhlIHJvb3QncyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSAoYSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHksIGFuZAojICVQcm9ncmFtRmlsZXMlXEVhc3lSTU0gd2hlbiB0aGF0IGlzIHRoZW4gZW1wdHkpLiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5GaWxlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaXIgPSAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpLlRyaW1FbmQoJ1wnKQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSAtb3IgKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9kaXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9mdWxsLCAkZmFsc2UpCiAgICAgICAgICAgICMgdGhlIGZvbGRlciBhYm92ZSBpdCwgbWFkZSBmb3IgdGhlIHJ1bm5lciwgZ29lcyB0b28gd2hlbiBub3RoaW5nIGVsc2UgKHRoZSBhZ2VudCdzIGZpbGVzKSBpcyBpbiBpdAogICAgICAgICAgICAkZm5fdXAgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2Z1bGwKICAgICAgICAgICAgdHJ5IHsgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3VwIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX3VwLCAkZmFsc2UpIH0gfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICByZXR1cm4gJHRydWUKICAgICAgICB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2l0ZW0uUFNJc0NvbnRhaW5lcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX2Z1bGwpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uOiBhIGZpeGVkIHRleHQsIHdyaXR0ZW4gaGVyZSBhbmQgbm93aGVyZSBlbHNlLiBCZWZvcmUgaXQgcnVucyB0aGUgZmlsZSBpdCBjaGVja3MgdGhlIGZvbGRlcidzIG93bmVyIGFuZAojIGFjY2VzcyBsaXN0IGFuZCB0aGUgZmlsZSdzIFNIQS0yNTYsIHJlYWRpbmcgdGhlIGJ5dGVzIG9uY2UgYW5kIHJ1bm5pbmcgdGhvc2UgYnl0ZXM7IGl0IGVuZHMgd2l0aCBleGl0IGNvZGUgOSBvbiBhbnkgZGlmZmVyZW5jZS4KIyBQcmVmaXggaXMgUG93ZXJTaGVsbCB0ZXh0IHRoYXQgc2V0cyB2YXJpYWJsZXMgZm9yIHRoZSBydW5uZXIgZmlyc3QgKGEgd29yayB0YXNrIG5hbWVzIGl0cyBvcGVyYXRpb24gYW5kIHN0ZXApOyBTaGFWYXIgaXMgdGhlIG5hbWUKIyBvZiB0aGUgdmFyaWFibGUgdGhlIGNvbW1hbmQgc2V0cyB0byB0aGUgcnVubmVyJ3MgU0hBLTI1NiAoSHZSdW5TaGEgZm9yIEh5cGVyLVYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9GaWxlTmFtZSwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgsIFtzdHJpbmddJGZuX1NoYVZhcikgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggJGZuX0ZvbGRlciAkZm5fRmlsZU5hbWUKICAgICMgV3JpdHRlbiB3aXRoIH4gZm9yIHRoZSBkb2xsYXIgc2lnbjogZ2VuLnNoIHJlbmFtZXMgZXZlcnkgZG9sbGFyLW5hbWUgb2YgdGhpcyBmaWxlLCBzdHJpbmdzIGluY2x1ZGVkLgogICAgJGZuX3QgPSAne1BSRUZJWH1+e1ZBUn09Jyd7U0hBfScnO35mPScne0ZJTEV9Jyc7fmE9R2V0LUFjbCAtTGl0ZXJhbFBhdGggKFNwbGl0LVBhdGggLUxpdGVyYWxQYXRoIH5mKTsnCiAgICAkZm5fdCArPSAnfm89fmEuR2V0T3duZXIoW1NlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZTtpZih+byAtbmUgJydTLTEtNS0xOCcnIC1hbmQgfm8gLW5lICcnUy0xLTUtMzItNTQ0Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ2lmKCh+YS5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnJ0FjY2VzcycnKSAtcmVwbGFjZSAnJ15EOlBBSScnLCcnRDpQJycpIC1uZSAnJ3tBQ0x9Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ35iPVtJTy5GaWxlXTo6UmVhZEFsbEJ5dGVzKH5mKTt+aD1bQml0Q29udmVydGVyXTo6VG9TdHJpbmcoW1NlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKS5Db21wdXRlSGFzaCh+YikpLlJlcGxhY2UoJyctJycsJycnJykuVG9Mb3dlcigpOycKICAgICRmbl90ICs9ICdpZih+aCAtbmUgJyd7U0hBfScnKXtleGl0IDl9Oy4gKFtzY3JpcHRibG9ja106OkNyZWF0ZShbVGV4dC5FbmNvZGluZ106OlVURjguR2V0U3RyaW5nKH5iKSkpJwogICAgcmV0dXJuICRmbl90LlJlcGxhY2UoJ3tQUkVGSVh9JywgJGZuX1ByZWZpeCkuUmVwbGFjZSgne1ZBUn0nLCAkZm5fU2hhVmFyKS5SZXBsYWNlKCd7U0hBfScsICRmbl9TaGEpLlJlcGxhY2UoJ3tGSUxFfScsICRmbl9maWxlKS5SZXBsYWNlKCd7QUNMfScsIChHZXQtSG9zdFJ1bkFjbFRleHQpKS5SZXBsYWNlKCd+JywgW3N0cmluZ11bY2hhcl0zNikKfQpmdW5jdGlvbiBHZXQtVGFza0FyZ3VtZW50cyhbc3RyaW5nXSRmbl9Db21tYW5kKSB7CiAgICByZXR1cm4gKCctTm9Qcm9maWxlIC1Ob25JbnRlcmFjdGl2ZSAtRXhlY3V0aW9uUG9saWN5IEJ5cGFzcyAtQ29tbWFuZCAiJyArICRmbl9Db21tYW5kICsgJyInKQp9CmZ1bmN0aW9uIEdldC1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KIyBQcmlvcml0eSA0OiBUYXNrIFNjaGVkdWxlcidzIGRlZmF1bHQsIDcsIGdpdmVzIHRoZSBwcm9jZXNzIGJlbG93LW5vcm1hbCBDUFUsIGxvdyBkaXNrIGFuZCBsb3cgbWVtb3J5IHByaW9yaXR5LCBhbmQgYSBsYXJnZSBmaWxlIHRoZW4KIyB0YWtlcyBhYm91dCB0aHJlZSB0aW1lcyBhcyBsb25nIHRvIHJlYWQgYW5kIGNoZWNrLgojICRmbl9UcmlnZ2VycyBpcyBhIGxpc3Qgb2YgdHJpZ2dlcnMgKG5vbmU6IHRoZSB0YXNrIHJ1bnMgb25seSB3aGVuIHN0YXJ0ZWQpOyAkZm5fV2hlbkF2YWlsYWJsZSBydW5zIGEgbWlzc2VkIHN0YXJ0IGFzIHNvb24gYXMgaXQgY2FuLgpmdW5jdGlvbiBSZWdpc3Rlci1Ib3N0UnVuVGFzayhbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9Db21tYW5kLCAkZm5fVHJpZ2dlcnMsIFtib29sXSRmbl9XaGVuQXZhaWxhYmxlKSB7CiAgICAkZm5fdGFza0FyZ3MgPSBHZXQtVGFza0FyZ3VtZW50cyAkZm5fQ29tbWFuZAogICAgJGZuX3Rhc2sgPSBHZXQtT3BUYXNrICRmbl9OYW1lCiAgICBpZiAoJG51bGwgLW5lICRmbl90YXNrIC1hbmQgJGZuX3Rhc2suU2V0dGluZ3MuRW5hYmxlZCAtZXEgJHRydWUgLWFuZCBAKCRmbl90YXNrLkFjdGlvbnMpLkNvdW50IC1lcSAxIC1hbmQgW3N0cmluZ10kZm5fdGFzay5BY3Rpb25zWzBdLkFyZ3VtZW50cyAtY2VxICRmbl90YXNrQXJncykgeyByZXR1cm4gfQogICAgJGZuX2V4ZSA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnV2luZG93c1Bvd2VyU2hlbGxcdjEuMFxwb3dlcnNoZWxsLmV4ZScKICAgICRmbl9hY3Rpb24gPSBOZXctU2NoZWR1bGVkVGFza0FjdGlvbiAtRXhlY3V0ZSAkZm5fZXhlIC1Bcmd1bWVudCAkZm5fdGFza0FyZ3MKICAgICRmbl9wcmluY2lwYWwgPSBOZXctU2NoZWR1bGVkVGFza1ByaW5jaXBhbCAtVXNlcklkICdTLTEtNS0xOCcgLUxvZ29uVHlwZSBTZXJ2aWNlQWNjb3VudCAtUnVuTGV2ZWwgSGlnaGVzdAogICAgJGZuX3NldHRpbmdzID0gTmV3LVNjaGVkdWxlZFRhc2tTZXR0aW5nc1NldCAtTXVsdGlwbGVJbnN0YW5jZXMgSWdub3JlTmV3IC1FeGVjdXRpb25UaW1lTGltaXQgKFtUaW1lU3Bhbl06Olplcm8pIC1BbGxvd1N0YXJ0SWZPbkJhdHRlcmllcyAtRG9udFN0b3BJZkdvaW5nT25CYXR0ZXJpZXMgLVByaW9yaXR5IDQKICAgIGlmICgkZm5fV2hlbkF2YWlsYWJsZSkgeyAkZm5fc2V0dGluZ3MuU3RhcnRXaGVuQXZhaWxhYmxlID0gJHRydWUgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fVHJpZ2dlcnMgLWFuZCBAKCRmbl9UcmlnZ2VycykuQ291bnQgLWd0IDApIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtVHJpZ2dlciBAKCRmbl9UcmlnZ2VycykgLUZvcmNlCiAgICB9IGVsc2UgewogICAgICAgICRudWxsID0gUmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgJGZuX05hbWUgLUFjdGlvbiAkZm5fYWN0aW9uIC1QcmluY2lwYWwgJGZuX3ByaW5jaXBhbCAtU2V0dGluZ3MgJGZuX3NldHRpbmdzIC1Gb3JjZQogICAgfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBDQSBiYWNrdXAgYW5kIHJlc3RvcmUgKEFEUi0wMTAzLCBwYWNrYWdlIEMxKTogd2hhdCB0aGUgYmFja3VwLCB2ZXJpZnkgYW5kIHJlc3RvcmUgc2NyaXB0cyBhbmQgdGhlIHJlc3RvcmUgcnVubmVyIHNoYXJlLgojIE5lZWRzIGhvc3RydW4ncyBsaWIgKEdldC1Qcm9wLCBHZXQtTm93VGV4dCwgdGhlIGZvbGRlciBhbmQgam91cm5hbCBoZWxwZXJzKSBpbiBmcm9udCBvZiBpdC4gQ2FsbCBldmVyeSBmdW5jdGlvbiB3aXRoIHBvc2l0aW9uYWwKIyBhcmd1bWVudHMgb25seTogZ2VuLnNoIHJlbmFtZXMgdGhlIHZhcmlhYmxlcyBvZiB0aGlzIGZpbGUsIHBhcmFtZXRlciBuYW1lcyBpbmNsdWRlZCAoaG9zdHJ1bi9wcmVmaXgucHkpLgojCiMgV2hhdCB0aGlzIGZpbGUgbmV2ZXIgZG9lcyAodGhlIEdvIHRlc3QgVGVzdEFsbG93bGlzdCBob2xkcyBpdCB0byB0aGlzKTogYSBDQSBrZXkgb3BlcmF0aW9uIG9mIGl0cyBvd24gKHRoZSBrZXkgdHJhdmVscyBvbmx5IGluc2lkZQojIEJhY2t1cC1DQVJvbGVTZXJ2aWNlJ3MgLnAxMiwgd2l0aCBhIHBhc3N3b3JkIHRoZSBzY3JpcHQgbWFkZSksIGNlcnR1dGlsIHdpdGggYW55IHZlcmIgYnV0IC1kdW1wIC1DUkwgLXZpZXcgLWdldHJlZyAtaW1wb3J0Y2VydAojIC1yZXZva2UgLXBpbmcsIHJlZy5leGUgd2l0aCBhbnkgdmVyYiBidXQgZXhwb3J0IGFuZCBpbXBvcnQsIGFueSBvdGhlciBDQSBjbWRsZXQgdGhhbiB0aGUgdHdvICotQ0FSb2xlU2VydmljZSBvbmVzIGFuZAojIEdldC0vQWRkLUNBVGVtcGxhdGUuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKIyAtLS0tIHRoZSBDQSBvZiB0aGlzIGNvbXB1dGVyIC0tLS0KZnVuY3Rpb24gR2V0LUNhQ29uZmlnS2V5IHsgcmV0dXJuICdIS0xNOlxTWVNURU1cQ3VycmVudENvbnRyb2xTZXRcU2VydmljZXNcQ2VydFN2Y1xDb25maWd1cmF0aW9uJyB9CiMge05hbWUsIEtleSwgVHlwZSwgRW50ZXJwcmlzZSwgQ29uZmlnLCBSb290LCBTZXJ2ZXJ9LCBvciAkbnVsbCB3aGVuIG5vIENBIGlzIGNvbmZpZ3VyZWQgaGVyZS4KZnVuY3Rpb24gR2V0LUNhU3RhdGUgewogICAgJGZuX2tleSA9IEdldC1DYUNvbmZpZ0tleQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2tleSkpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9yb290ID0gR2V0LUl0ZW1Qcm9wZXJ0eSAtTGl0ZXJhbFBhdGggJGZuX2tleSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgJGZuX25hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fcm9vdCAnQWN0aXZlJykKICAgIGlmICgkZm5fbmFtZSAtZXEgJycpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9zdWIgPSAkZm5fa2V5ICsgJ1wnICsgJGZuX25hbWUKICAgICRmbl9jZmcgPSBHZXQtSXRlbVByb3BlcnR5IC1MaXRlcmFsUGF0aCAkZm5fc3ViIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICBpZiAoJG51bGwgLWVxICRmbl9jZmcpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9uID0gMAogICAgJGZuX3JhdyA9IEdldC1Qcm9wICRmbl9jZmcgJ0NBVHlwZScKICAgIGlmICgkbnVsbCAtbmUgJGZuX3JhdykgeyB0cnkgeyAkZm5fbiA9IFtpbnRdJGZuX3JhdyB9IGNhdGNoIHsgJGZuX24gPSAtMSB9IH0gZWxzZSB7ICRmbl9uID0gLTEgfQogICAgJGZuX3R5cGUgPSAndW5rbm93bicKICAgIGlmICgkZm5fbiAtZXEgMCkgeyAkZm5fdHlwZSA9ICdlbnRlcnByaXNlX3Jvb3QnIH0gZWxzZWlmICgkZm5fbiAtZXEgMSkgeyAkZm5fdHlwZSA9ICdlbnRlcnByaXNlX3N1Ym9yZGluYXRlJyB9IGVsc2VpZiAoJGZuX24gLWVxIDMpIHsgJGZuX3R5cGUgPSAnc3RhbmRhbG9uZV9yb290JyB9IGVsc2VpZiAoJGZuX24gLWVxIDQpIHsgJGZuX3R5cGUgPSAnc3RhbmRhbG9uZV9zdWJvcmRpbmF0ZScgfQogICAgJGZuX3NlcnZlciA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9jZmcgJ0NBU2VydmVyTmFtZScpCiAgICBpZiAoJGZuX3NlcnZlciAtZXEgJycpIHsgJGZuX3NlcnZlciA9IFtFbnZpcm9ubWVudF06Ok1hY2hpbmVOYW1lIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgTmFtZSA9ICRmbl9uYW1lOyBLZXkgPSAkZm5fc3ViOyBUeXBlID0gJGZuX3R5cGU7IEVudGVycHJpc2UgPSAoJGZuX24gLWVxIDAgLW9yICRmbl9uIC1lcSAxKTsgQ29uZmlnID0gJGZuX2NmZzsgUm9vdCA9ICRmbl9yb290OyBTZXJ2ZXIgPSAkZm5fc2VydmVyIH0KfQojIFRoZSBDQSBhcyBjZXJ0dXRpbCBhbmQgdGhlIENBJ3MgQ09NIHZpZXcgbmFtZSBpdDogPHNlcnZlcj5cPG5hbWU+LgpmdW5jdGlvbiBHZXQtQ2FDb25maWdTdHJpbmcoJGZuX0NhKSB7IHJldHVybiAoJGZuX0NhLlNlcnZlciArICdcJyArICRmbl9DYS5OYW1lKSB9CiMgVGhlIENBIGNlcnRpZmljYXRlcycgaGFzaGVzICh1cHBlciBjYXNlIGhleCwgbm8gc3BhY2VzKSwgdGhlIG5ld2VzdCBmaXJzdCBhcyB0aGUgcmVnaXN0cnkgbGlzdHMgdGhlbS4KZnVuY3Rpb24gR2V0LUNhQ2VydEhhc2hlcygkZm5fQ2EpIHsKICAgICRmbl9vdXQgPSBAKCkKICAgICRmbl9yYXcgPSBHZXQtUHJvcCAkZm5fQ2EuQ29uZmlnICdDQUNlcnRIYXNoJwogICAgZm9yZWFjaCAoJGZuX2ggaW4gQCgkZm5fcmF3KSkgewogICAgICAgICRmbl90ID0gJycKICAgICAgICBpZiAoJGZuX2ggLWlzIFtieXRlXSkgeyAkZm5fdCA9ICRmbl9oLlRvU3RyaW5nKCdYMicpIH0gZWxzZSB7ICRmbl90ID0gW3N0cmluZ10kZm5faCB9CiAgICAgICAgJGZuX3QgPSAoJGZuX3QgLXJlcGxhY2UgJ1xzJywgJycpLlRvVXBwZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fdCAtbmUgJycgLWFuZCAkZm5fb3V0IC1ub3Rjb250YWlucyAkZm5fdCkgeyAkZm5fb3V0ICs9ICRmbl90IH0KICAgIH0KICAgIHJldHVybiBAKCRmbl9vdXQpCn0KZnVuY3Rpb24gR2V0LUNhU2VydmljZU1vZGUgewogICAgJGZuX3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9TZXJ2aWNlIC1GaWx0ZXIgIk5hbWU9J0NlcnRTdmMnIiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fcykgeyByZXR1cm4gJycgfQogICAgcmV0dXJuIFtzdHJpbmddJGZuX3MuU3RhcnRNb2RlCn0KZnVuY3Rpb24gVGVzdC1DYVNlcnZpY2VSdW5uaW5nIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICByZXR1cm4gKCRudWxsIC1uZSAkZm5fc3ZjIC1hbmQgW3N0cmluZ10kZm5fc3ZjLlN0YXR1cyAtZXEgJ1J1bm5pbmcnKQp9CmZ1bmN0aW9uIFRlc3QtQ2FDbHVzdGVyZWQgewogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIENsdXNTdmMgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIHJldHVybiAoJG51bGwgLW5lICRmbl9zdmMgLWFuZCBbc3RyaW5nXSRmbl9zdmMuU3RhdHVzIC1lcSAnUnVubmluZycpCn0KZnVuY3Rpb24gVGVzdC1DYVJvbGVTZXBhcmF0aW9uKCRmbl9DYSkgewogICAgJGZuX3YgPSBHZXQtUHJvcCAkZm5fQ2EuQ29uZmlnICdSb2xlU2VwYXJhdGlvbkVuYWJsZWQnCiAgICByZXR1cm4gKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtpbnRdJGZuX3YgLW5lIDApCn0KIyBUaGUgcHVibGlzaGVkIHRlbXBsYXRlcywgYnkgbmFtZSAoYW4gZW50ZXJwcmlzZSBDQSk7ICRudWxsIHdoZW4gdGhleSBjYW5ub3QgYmUgcmVhZC4KZnVuY3Rpb24gR2V0LUNhUHVibGlzaGVkVGVtcGxhdGVzIHsKICAgIHRyeSB7IHJldHVybiBAKEdldC1DQVRlbXBsYXRlIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfLk5hbWUgfSkgfSBjYXRjaCB7IHJldHVybiAkbnVsbCB9Cn0KZnVuY3Rpb24gR2V0LU9zVmVyc2lvblRleHQgewogICAgJGZuX29zID0gR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfT3BlcmF0aW5nU3lzdGVtCiAgICByZXR1cm4gW3N0cmluZ10kZm5fb3MuVmVyc2lvbgp9CiMgVHJ1ZSB3aGVuIHRoZSB2ZXJzaW9uIHRleHQgYSBiYWNrdXAgcmVjb3JkZWQgaXMgbmV3ZXIgdGhhbiB0aGlzIGNvbXB1dGVyJ3MgKGEgZGF0YWJhc2UgZG9lcyBub3QgZ28gYmFjayB0byBhbiBvbGRlciBXaW5kb3dzKS4KZnVuY3Rpb24gVGVzdC1Pc09sZGVyKFtzdHJpbmddJGZuX0JhY2t1cCwgW3N0cmluZ10kZm5fTm93KSB7CiAgICB0cnkgewogICAgICAgICRmbl9iID0gW3ZlcnNpb25dJGZuX0JhY2t1cAogICAgICAgICRmbl9uID0gW3ZlcnNpb25dJGZuX05vdwogICAgICAgIHJldHVybiAoJGZuX24uTWFqb3IgLWx0ICRmbl9iLk1ham9yIC1vciAoJGZuX24uTWFqb3IgLWVxICRmbl9iLk1ham9yIC1hbmQgKCRmbl9uLk1pbm9yIC1sdCAkZm5fYi5NaW5vciAtb3IgKCRmbl9uLk1pbm9yIC1lcSAkZm5fYi5NaW5vciAtYW5kICRmbl9uLkJ1aWxkIC1sdCAkZm5fYi5CdWlsZCkpKSkKICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KfQpmdW5jdGlvbiBHZXQtQ2FDZXJ0RW5yb2xsRGlyIHsgcmV0dXJuIChKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ0NlcnRTcnZcQ2VydEVucm9sbCcpIH0KIyBjZXJ0dXRpbC5leGUgdGhyb3VnaCB0aGUgY2FsbCBvcGVyYXRvciBhbmQgYW4gYXJndW1lbnQgYXJyYXksIG5ldmVyIGEgY29tbWFuZCBzdHJpbmcuIFZlcmJzOiBzZWUgdGhlIGhlYWRlci4KZnVuY3Rpb24gSW52b2tlLUNhQ2VydHV0aWwoW3N0cmluZ1tdXSRmbl9Bcmd1bWVudHMpIHsKICAgICRmbl9wcmV2ID0gJEVycm9yQWN0aW9uUHJlZmVyZW5jZQogICAgJEVycm9yQWN0aW9uUHJlZmVyZW5jZSA9ICdDb250aW51ZScKICAgIHRyeSB7CiAgICAgICAgJGZuX2xpbmVzID0gQCgmIGNlcnR1dGlsLmV4ZSBAZm5fQXJndW1lbnRzIDI+JjEgfCBGb3JFYWNoLU9iamVjdCB7IFtzdHJpbmddJF8gfSkKICAgICAgICAkZm5fY29kZSA9ICRMQVNURVhJVENPREUKICAgIH0gZmluYWxseSB7ICRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAkZm5fcHJldiB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IENvZGUgPSAkZm5fY29kZTsgTGluZXMgPSAkZm5fbGluZXMgfQp9CiMgVGhlIENSTCBudW1iZXIgb2YgdGhlIG5ld2VzdCBwdWJsaXNoZWQgYmFzZSBDUkwgKHRoZSBDUkwgZmlsZXMgb2YgQ2VydEVucm9sbDogPG5hbWU+LmNybCwgPG5hbWU+KDEpLmNybDsgYSBkZWx0YSBDUkwgaXMgPG5hbWU+Ky5jcmwpLCBvciAkbnVsbC4KZnVuY3Rpb24gR2V0LUNhQ3JsTnVtYmVyIHsKICAgICRmbl9kaXIgPSBHZXQtQ2FDZXJ0RW5yb2xsRGlyCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGlyKSkgeyByZXR1cm4gJG51bGwgfQogICAgJGZuX2Jlc3QgPSAkbnVsbAogICAgZm9yZWFjaCAoJGZuX2YgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fZGlyIC1GaWxlIC1GaWx0ZXIgJyouY3JsJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsKICAgICAgICBpZiAoJGZuX2YuTmFtZS5FbmRzV2l0aCgnKy5jcmwnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3IgPSBJbnZva2UtQ2FDZXJ0dXRpbCBAKCctZHVtcCcsICRmbl9mLkZ1bGxOYW1lKQogICAgICAgIGZvcmVhY2ggKCRmbl9sIGluICRmbl9yLkxpbmVzKSB7CiAgICAgICAgICAgICRmbl9tID0gW3JlZ2V4XTo6TWF0Y2goJGZuX2wsICdeXHMqQ1JMIE51bWJlcj0oWzAtOUEtRmEtZl0rKVxzKiQnKQogICAgICAgICAgICBpZiAoJGZuX20uU3VjY2VzcykgewogICAgICAgICAgICAgICAgJGZuX24gPSBbQ29udmVydF06OlRvSW50NjQoJGZuX20uR3JvdXBzWzFdLlZhbHVlLCAxNikKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2Jlc3QgLW9yICRmbl9uIC1ndCAkZm5fYmVzdCkgeyAkZm5fYmVzdCA9ICRmbl9uIH0KICAgICAgICAgICAgfQogICAgICAgIH0KICAgIH0KICAgIHJldHVybiAkZm5fYmVzdAp9CiMgVGhlIENBIGRhdGFiYXNlJ3Mgc2l6ZSBpbiBieXRlcyAodGhlIC5lZGIgaW4gdGhlIGRhdGFiYXNlIGRpcmVjdG9yeSksIDAgd2hlbiBpdCBjYW5ub3QgYmUgdG9sZC4KZnVuY3Rpb24gR2V0LUNhRGJCeXRlcygkZm5fQ2EpIHsKICAgICRmbl9kaXIgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fQ2EuUm9vdCAnREJEaXJlY3RvcnknKQogICAgaWYgKCRmbl9kaXIgLWVxICcnKSB7ICRmbl9kaXIgPSBKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ0NlcnRMb2cnIH0KICAgICRmbl9kaXIgPSBbRW52aXJvbm1lbnRdOjpFeHBhbmRFbnZpcm9ubWVudFZhcmlhYmxlcygkZm5fZGlyKQogICAgJGZuX3N1bSA9IFtpbnQ2NF0wCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGlyKSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAkZm5fZGlyIC1GaWxlIC1GaWx0ZXIgJyouZWRiJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkpIHsgJGZuX3N1bSArPSBbaW50NjRdJGZuX2YuTGVuZ3RoIH0KICAgIH0KICAgIHJldHVybiAkZm5fc3VtCn0KZnVuY3Rpb24gR2V0LUZyZWVCeXRlcyhbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fcm9vdCA9IFtJTy5QYXRoXTo6R2V0UGF0aFJvb3QoW0lPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkpCiAgICAkZm5fZCA9IE5ldy1PYmplY3QgU3lzdGVtLklPLkRyaXZlSW5mbygkZm5fcm9vdCkKICAgIHJldHVybiBbaW50NjRdJGZuX2QuQXZhaWxhYmxlRnJlZVNwYWNlCn0KIyAtLS0tIHRoZSBDQSdzIGRhdGFiYXNlLCByZWFkIHRocm91Z2ggaXRzIENPTSB2aWV3IC0tLS0KIyBFYWNoIGZpbHRlciBpcyBAKGNvbHVtbiwgb3BlcmF0b3IsIHZhbHVlKTsgb3BlcmF0b3JzOiAxIGVxdWFsLCAyIGxlc3MsIDQgbGVzcyBvciBlcXVhbCwgOCBncmVhdGVyIG9yIGVxdWFsLCAxNiBncmVhdGVyLgojIFJldHVybnMgb25lIGhhc2h0YWJsZSBwZXIgcm93LCBrZXllZCBieSB0aGUgY29sdW1ucyBhc2tlZCBmb3IgKFJhd0NlcnRpZmljYXRlIGFzIGJhc2U2NCkuICRudWxsIHdoZW4gdGhlIGRhdGFiYXNlIGNhbm5vdCBiZSBvcGVuZWQuCmZ1bmN0aW9uIEdldC1DYVJvd3MoW3N0cmluZ10kZm5fQ29uZmlnLCBbc3RyaW5nW11dJGZuX0NvbHVtbnMsICRmbl9GaWx0ZXJzKSB7CiAgICAkZm5fcm93cyA9IEAoKQogICAgdHJ5IHsKICAgICAgICAkZm5fdiA9IE5ldy1PYmplY3QgLUNvbU9iamVjdCBDZXJ0aWZpY2F0ZUF1dGhvcml0eS5WaWV3CiAgICAgICAgJGZuX3YuT3BlbkNvbm5lY3Rpb24oJGZuX0NvbmZpZykKICAgICAgICAkZm5fdi5TZXRSZXN1bHRDb2x1bW5Db3VudCgkZm5fQ29sdW1ucy5Db3VudCkKICAgICAgICBmb3JlYWNoICgkZm5fYyBpbiAkZm5fQ29sdW1ucykgeyAkZm5fdi5TZXRSZXN1bHRDb2x1bW4oJGZuX3YuR2V0Q29sdW1uSW5kZXgoMCwgJGZuX2MpKSB9CiAgICAgICAgZm9yZWFjaCAoJGZuX2YgaW4gQCgkZm5fRmlsdGVycykpIHsgJGZuX3YuU2V0UmVzdHJpY3Rpb24oJGZuX3YuR2V0Q29sdW1uSW5kZXgoMCwgW3N0cmluZ10kZm5fZlswXSksIFtpbnRdJGZuX2ZbMV0sIDAsICRmbl9mWzJdKSB9CiAgICAgICAgJGZuX3IgPSAkZm5fdi5PcGVuVmlldygpCiAgICAgICAgd2hpbGUgKCRmbl9yLk5leHQoKSAtbmUgLTEpIHsKICAgICAgICAgICAgJGZuX2UgPSAkZm5fci5FbnVtQ2VydFZpZXdDb2x1bW4oKQogICAgICAgICAgICAkZm5fcm93ID0gQHt9CiAgICAgICAgICAgICRmbl9pID0gMAogICAgICAgICAgICB3aGlsZSAoJGZuX2UuTmV4dCgpIC1uZSAtMSkgewogICAgICAgICAgICAgICAgJGZuX3ZhbCA9ICRmbl9lLkdldFZhbHVlKDEpCiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl92YWwpIHsgJGZuX3Jvd1skZm5fQ29sdW1uc1skZm5faV1dID0gJG51bGwgfSBlbHNlIHsgJGZuX3Jvd1skZm5fQ29sdW1uc1skZm5faV1dID0gJGZuX3ZhbCB9CiAgICAgICAgICAgICAgICAkZm5faSsrCiAgICAgICAgICAgIH0KICAgICAgICAgICAgJGZuX3Jvd3MgKz0gJGZuX3JvdwogICAgICAgIH0KICAgIH0gY2F0Y2ggeyByZXR1cm4gJG51bGwgfQogICAgcmV0dXJuICwkZm5fcm93cwp9CmZ1bmN0aW9uIEdldC1DYVJldm9jYXRpb25Db2RlKFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9tYXAgPSBAeyB1bnNwZWNpZmllZCA9IDA7IGtleV9jb21wcm9taXNlID0gMTsgY2FfY29tcHJvbWlzZSA9IDI7IGFmZmlsaWF0aW9uX2NoYW5nZWQgPSAzOyBzdXBlcnNlZGVkID0gNDsgY2Vzc2F0aW9uX29mX29wZXJhdGlvbiA9IDU7IGNlcnRpZmljYXRlX2hvbGQgPSA2IH0KICAgIGlmICgkZm5fbWFwLkNvbnRhaW5zS2V5KCRmbl9OYW1lKSkgeyByZXR1cm4gW2ludF0kZm5fbWFwWyRmbl9OYW1lXSB9CiAgICByZXR1cm4gMAp9CiMgLS0tLSBmaWxlcyAtLS0tCmZ1bmN0aW9uIEdldC1GaWxlU2hhMjU2VGV4dChbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICByZXR1cm4gKChHZXQtRmlsZUhhc2ggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1BbGdvcml0aG0gU0hBMjU2KS5IYXNoLlRvTG93ZXJJbnZhcmlhbnQoKSkKfQojIEEgZm9sZGVyIG9ubHkgU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBjYW4gdXNlLiBNYWRlIHdpdGggdGhhdCBhY2Nlc3MgbGlzdCBmcm9tIHRoZSBzdGFydC4KZnVuY3Rpb24gTmV3LVByb3RlY3RlZEZvbGRlcihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtUGF0aFR5cGUgQ29udGFpbmVyKSB7IHJldHVybiB9CiAgICAkZm5fc2VjID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5EaXJlY3RvcnlTZWN1cml0eQogICAgJGZuX3NlYy5TZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnRDpQKEE7T0lDSTtGQTs7O1NZKShBO09JQ0k7RkE7OztCQSknKQogICAgJG51bGwgPSBbU3lzdGVtLklPLkRpcmVjdG9yeV06OkNyZWF0ZURpcmVjdG9yeSgkZm5fUGF0aCwgJGZuX3NlYykKfQojIFRoZSBqb2IncyBmb2xkZXJzIChzZXQgYnkgdGhlIGFnZW50KTogd2hlcmUgYSBzY3JpcHQgcHV0cyB3aGF0IGl0IGhhbmRzIGJhY2ssIGFuZCB3aGVyZSBpdHMgaW5wdXRzIHdlcmUgZmV0Y2hlZCB0by4KZnVuY3Rpb24gR2V0LUpvYkZpbGVzRGlyIHsgcmV0dXJuIFtFbnZpcm9ubWVudF06OkV4cGFuZEVudmlyb25tZW50VmFyaWFibGVzKCclRUFTWVJNTV9KT0JfRklMRVMlJykgfQpmdW5jdGlvbiBHZXQtSm9iSW5wdXRzRGlyIHsgcmV0dXJuIFtFbnZpcm9ubWVudF06OkV4cGFuZEVudmlyb25tZW50VmFyaWFibGVzKCclRUFTWVJNTV9KT0JfSU5QVVRTJScpIH0KZnVuY3Rpb24gVGVzdC1Kb2JEaXIoW3N0cmluZ10kZm5fRGlyKSB7CiAgICByZXR1cm4gKCRmbl9EaXIgLW5lICcnIC1hbmQgLW5vdCAkZm5fRGlyLkNvbnRhaW5zKCclJykgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRGlyIC1QYXRoVHlwZSBDb250YWluZXIpKQp9CiMgQSBmb2xkZXIgb2YgdGhpcyBzY3JpcHQncyBvd24gZm9yIHN0YWdpbmcsIHVuZGVyIHRoZSBzeXN0ZW0gdGVtcCBmb2xkZXIsIHdpdGggdGhlIHByb3RlY3RlZCBhY2Nlc3MgbGlzdC4KZnVuY3Rpb24gTmV3LVN0YWdlRm9sZGVyIHsKICAgICRmbl9wYXRoID0gSm9pbi1QYXRoIChbSU8uUGF0aF06OkdldFRlbXBQYXRoKCkpICgnZWFzeXJtbS1jYS0nICsgW2d1aWRdOjpOZXdHdWlkKCkuVG9TdHJpbmcoJ04nKS5TdWJzdHJpbmcoMCwgMTIpKQogICAgTmV3LVByb3RlY3RlZEZvbGRlciAkZm5fcGF0aAogICAgcmV0dXJuICRmbl9wYXRoCn0KZnVuY3Rpb24gUmVtb3ZlLVN0YWdlRm9sZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgIGlmICgkZm5fUGF0aCAtZXEgJycgLW9yIC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVBhdGhUeXBlIENvbnRhaW5lcikpIHsgcmV0dXJuIH0KICAgIGlmICgtbm90ICgoU3BsaXQtUGF0aCAtTGVhZiAkZm5fUGF0aCkgLWxpa2UgJ2Vhc3lybW0tY2EtKicpKSB7IHJldHVybiB9CiAgICB0cnkgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVJlY3Vyc2UgLUZvcmNlIC1FcnJvckFjdGlvbiBTdG9wIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIC0tLS0gemlwIGZpbGVzIChhIGJhY2t1cCdzIGRhdGFiYXNlIGlzIGEgemlwIG9mIEJhY2t1cC1DQVJvbGVTZXJ2aWNlJ3MgZm9sZGVyKSAtLS0tCmZ1bmN0aW9uIEluaXRpYWxpemUtQ2FaaXAgeyBBZGQtVHlwZSAtQXNzZW1ibHlOYW1lIFN5c3RlbS5JTy5Db21wcmVzc2lvbi5GaWxlU3lzdGVtIH0KZnVuY3Rpb24gTmV3LUNhWmlwKFtzdHJpbmddJGZuX0ZvbGRlciwgW3N0cmluZ10kZm5fWmlwKSB7CiAgICBJbml0aWFsaXplLUNhWmlwCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fWmlwKSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fWmlwIC1Gb3JjZSB9CiAgICBbU3lzdGVtLklPLkNvbXByZXNzaW9uLlppcEZpbGVdOjpDcmVhdGVGcm9tRGlyZWN0b3J5KCRmbl9Gb2xkZXIsICRmbl9aaXAsIFtTeXN0ZW0uSU8uQ29tcHJlc3Npb24uQ29tcHJlc3Npb25MZXZlbF06Ok9wdGltYWwsICRmYWxzZSkKfQojICcnIHdoZW4gZXZlcnkgZW50cnkgb2YgdGhlIHppcCBpcyBhIGZpbGUgdW5kZXIgRGF0YUJhc2UvIHdpdGggbm8gd2F5IG91dCBvZiB0aGUgZm9sZGVyIGFuZCBhdCBsZWFzdCBvbmUgaXMgYW4gLmVkYjsgZWxzZSB3aHkgbm90LgojICRmbl9NYXhCeXRlcyBib3VuZHMgd2hhdCB0aGUgemlwIG1heSB1bnBhY2sgdG8uCmZ1bmN0aW9uIEdldC1DYVppcFByb2JsZW0oW3N0cmluZ10kZm5fWmlwLCBbaW50NjRdJGZuX01heEJ5dGVzKSB7CiAgICBJbml0aWFsaXplLUNhWmlwCiAgICAkZm5feiA9ICRudWxsCiAgICB0cnkgewogICAgICAgICRmbl96ID0gW1N5c3RlbS5JTy5Db21wcmVzc2lvbi5aaXBGaWxlXTo6T3BlblJlYWQoJGZuX1ppcCkKICAgICAgICAkZm5fdG90YWwgPSBbaW50NjRdMAogICAgICAgICRmbl9lZGIgPSAkZmFsc2UKICAgICAgICAkZm5fY291bnQgPSAwCiAgICAgICAgZm9yZWFjaCAoJGZuX2UgaW4gJGZuX3ouRW50cmllcykgewogICAgICAgICAgICAkZm5fY291bnQrKwogICAgICAgICAgICAkZm5fbmFtZSA9IChbc3RyaW5nXSRmbl9lLkZ1bGxOYW1lKS5SZXBsYWNlKCdcJywgJy8nKQogICAgICAgICAgICBpZiAoJGZuX25hbWUuRW5kc1dpdGgoJy8nKSkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl9zZWdzID0gQCgkZm5fbmFtZSAtc3BsaXQgJy8nKQogICAgICAgICAgICBpZiAoJGZuX25hbWUuU3RhcnRzV2l0aCgnLycpIC1vciAkZm5fbmFtZS5Db250YWlucygnOicpIC1vciAkZm5fc2VncyAtY29udGFpbnMgJy4uJyAtb3IgJGZuX3NlZ3MgLWNvbnRhaW5zICcnKSB7IHJldHVybiAndW5zYWZlX2VudHJ5JyB9CiAgICAgICAgICAgIGlmICgtbm90ICRmbl9uYW1lLlN0YXJ0c1dpdGgoJ0RhdGFCYXNlLycsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IHJldHVybiAndW5leHBlY3RlZF9lbnRyeScgfQogICAgICAgICAgICBpZiAoJGZuX25hbWUuRW5kc1dpdGgoJy5lZGInLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyAkZm5fZWRiID0gJHRydWUgfQogICAgICAgICAgICAkZm5fdG90YWwgKz0gW2ludDY0XSRmbl9lLkxlbmd0aAogICAgICAgIH0KICAgICAgICBpZiAoJGZuX2NvdW50IC1lcSAwKSB7IHJldHVybiAnZW1wdHknIH0KICAgICAgICBpZiAoLW5vdCAkZm5fZWRiKSB7IHJldHVybiAnbm9fZGF0YWJhc2UnIH0KICAgICAgICBpZiAoJGZuX3RvdGFsIC1ndCAkZm5fTWF4Qnl0ZXMpIHsgcmV0dXJuICd0b29fbGFyZ2UnIH0KICAgICAgICByZXR1cm4gJycKICAgIH0gY2F0Y2ggeyByZXR1cm4gJ25vdF9hX3ppcCcgfSBmaW5hbGx5IHsgaWYgKCRudWxsIC1uZSAkZm5feikgeyAkZm5fei5EaXNwb3NlKCkgfSB9Cn0KIyBVbnBhY2tzIGEgemlwIHRoYXQgR2V0LUNhWmlwUHJvYmxlbSBwYXNzZWQgaW50byBhbiBlbXB0eSBmb2xkZXIsIGVudHJ5IGJ5IGVudHJ5LCBlYWNoIGNoZWNrZWQgdG8gbGFuZCBpbnNpZGUgaXQuCmZ1bmN0aW9uIEV4cGFuZC1DYVppcChbc3RyaW5nXSRmbl9aaXAsIFtzdHJpbmddJGZuX0Rlc3QpIHsKICAgIEluaXRpYWxpemUtQ2FaaXAKICAgICRmbl9yb290ID0gW0lPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fRGVzdCkuVHJpbUVuZCgnXCcpICsgJ1wnCiAgICAkZm5feiA9IFtTeXN0ZW0uSU8uQ29tcHJlc3Npb24uWmlwRmlsZV06Ok9wZW5SZWFkKCRmbl9aaXApCiAgICB0cnkgewogICAgICAgIGZvcmVhY2ggKCRmbl9lIGluICRmbl96LkVudHJpZXMpIHsKICAgICAgICAgICAgJGZuX25hbWUgPSAoW3N0cmluZ10kZm5fZS5GdWxsTmFtZSkuUmVwbGFjZSgnXCcsICcvJykKICAgICAgICAgICAgaWYgKCRmbl9uYW1lLkVuZHNXaXRoKCcvJykpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fdGFyZ2V0ID0gW0lPLlBhdGhdOjpHZXRGdWxsUGF0aCgoSm9pbi1QYXRoICRmbl9EZXN0ICRmbl9uYW1lLlJlcGxhY2UoJy8nLCAnXCcpKSkKICAgICAgICAgICAgaWYgKC1ub3QgJGZuX3RhcmdldC5TdGFydHNXaXRoKCRmbl9yb290LCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyBTdG9wLVdpdGggJ3Vuc2FmZV9lbnRyeScgJ1RoZSBiYWNrdXAgaG9sZHMgYSBmaWxlIHRoYXQgd291bGQgbGFuZCBvdXRzaWRlIGl0cyBmb2xkZXIuJyB9CiAgICAgICAgICAgICRmbl9kaXIgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX3RhcmdldAogICAgICAgICAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGlyKSkgeyAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX2RpciB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uQ29tcHJlc3Npb24uWmlwRmlsZUV4dGVuc2lvbnNdOjpFeHRyYWN0VG9GaWxlKCRmbl9lLCAkZm5fdGFyZ2V0LCAkdHJ1ZSkKICAgICAgICB9CiAgICB9IGZpbmFsbHkgeyAkZm5fei5EaXNwb3NlKCkgfQp9CiMgLS0tLSB0aGUgY29uZmlndXJhdGlvbiBleHBvcnQgLS0tLQojICcnIHdoZW4gdGhlIC5yZWcgZmlsZSBob2xkcyBvbmx5IGtleXMgYXQgb3IgdW5kZXIgQ2VydFN2Y1xDb25maWd1cmF0aW9uIGFuZCBkZWxldGVzIG5vdGhpbmc7IGVsc2Ugd2h5IG5vdC4KZnVuY3Rpb24gR2V0LUNhUmVnUHJvYmxlbShbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICAkZm5fdGV4dCA9ICcnCiAgICB0cnkgeyAkZm5fdGV4dCA9IFtJTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX1BhdGgsIFtTeXN0ZW0uVGV4dC5FbmNvZGluZ106OlVuaWNvZGUpIH0gY2F0Y2ggeyByZXR1cm4gJ3VucmVhZGFibGUnIH0KICAgICRmbl9saW5lcyA9IEAoJGZuX3RleHQgLXNwbGl0ICJgcj9gbiIpCiAgICBpZiAoJGZuX2xpbmVzLkNvdW50IC1sdCAyIC1vciAkZm5fbGluZXNbMF0uVHJpbVN0YXJ0KFtjaGFyXTB4RkVGRikgLW5lICdXaW5kb3dzIFJlZ2lzdHJ5IEVkaXRvciBWZXJzaW9uIDUuMDAnKSB7IHJldHVybiAnbm90X2FfcmVnX2ZpbGUnIH0KICAgICRmbl9rZXlzID0gMAogICAgZm9yZWFjaCAoJGZuX2wgaW4gJGZuX2xpbmVzKSB7CiAgICAgICAgaWYgKCRmbl9sLlN0YXJ0c1dpdGgoJ1snKSkgewogICAgICAgICAgICAkZm5fa2V5cysrCiAgICAgICAgICAgIGlmICgtbm90IFtyZWdleF06OklzTWF0Y2goJGZuX2wsICdeXFtIS0VZX0xPQ0FMX01BQ0hJTkVcXFNZU1RFTVxcQ3VycmVudENvbnRyb2xTZXRcXFNlcnZpY2VzXFxDZXJ0U3ZjXFxDb25maWd1cmF0aW9uKFxcW15cXVxbXSspP1xdJCcpKSB7IHJldHVybiAnZm9yZWlnbl9rZXknIH0KICAgICAgICB9CiAgICB9CiAgICBpZiAoJGZuX2tleXMgLWVxIDApIHsgcmV0dXJuICdub19rZXlzJyB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBFeHBvcnQtQ2FDb25maWcoW3N0cmluZ10kZm5fRmlsZSkgewogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZpbGUpIHsgUmVtb3ZlLUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9GaWxlIC1Gb3JjZSB9CiAgICAkZm5fcHJldiA9ICRFcnJvckFjdGlvblByZWZlcmVuY2UKICAgICRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnQ29udGludWUnCiAgICB0cnkgeyAkbnVsbCA9ICYgcmVnLmV4ZSBleHBvcnQgJ0hLTE1cU1lTVEVNXEN1cnJlbnRDb250cm9sU2V0XFNlcnZpY2VzXENlcnRTdmNcQ29uZmlndXJhdGlvbicgJGZuX0ZpbGUgL3kgMj4mMTsgJGZuX2NvZGUgPSAkTEFTVEVYSVRDT0RFIH0gZmluYWxseSB7ICRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAkZm5fcHJldiB9CiAgICByZXR1cm4gKCRmbl9jb2RlIC1lcSAwIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0ZpbGUpKQp9CmZ1bmN0aW9uIEltcG9ydC1DYUNvbmZpZyhbc3RyaW5nXSRmbl9GaWxlKSB7CiAgICAkZm5fcHJldiA9ICRFcnJvckFjdGlvblByZWZlcmVuY2UKICAgICRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnQ29udGludWUnCiAgICB0cnkgeyAkbnVsbCA9ICYgcmVnLmV4ZSBpbXBvcnQgJGZuX0ZpbGUgMj4mMTsgJGZuX2NvZGUgPSAkTEFTVEVYSVRDT0RFIH0gZmluYWxseSB7ICRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAkZm5fcHJldiB9CiAgICByZXR1cm4gKCRmbl9jb2RlIC1lcSAwKQp9CiMgLS0tLSBhIGJhY2t1cCdzIHBhcnRzIGFzIGFuIGFjdGlvbiBpcyB0b2xkIG9mIHRoZW0gLS0tLQojICcnIHdoZW4gdGhlIHBhcnQgaXMgaW4gdGhlIGZvbGRlciB3aXRoIHRoZSBzaXplIGFuZCBTSEEtMjU2IHRoZSBzZXJ2ZXIgcmVjb3JkZWQ7IGVsc2Ugd2h5IG5vdC4KZnVuY3Rpb24gR2V0LUNhUGFydFByb2JsZW0oW3N0cmluZ10kZm5fRGlyLCAkZm5fUGFydCwgW3N0cmluZ10kZm5fUHJlZml4KSB7CiAgICAkZm5fbmFtZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9QYXJ0ICduYW1lJykKICAgIGlmICgkZm5fbmFtZSAtbm90bWF0Y2ggJ15bQS1aYS16MC05XVtBLVphLXowLTkuXy1dezAsNjN9JCcpIHsgcmV0dXJuICdiYWRfbmFtZScgfQogICAgJGZuX3BhdGggPSBKb2luLVBhdGggJGZuX0RpciAoJGZuX1ByZWZpeCArICRmbl9uYW1lKQogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhdGggLVBhdGhUeXBlIExlYWYpKSB7IHJldHVybiAnbWlzc2luZycgfQogICAgaWYgKFtpbnQ2NF0oR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9wYXRoKS5MZW5ndGggLW5lIFtpbnQ2NF0oR2V0LVByb3AgJGZuX1BhcnQgJ3NpemUnKSkgeyByZXR1cm4gJ3NpemUnIH0KICAgIGlmICgoR2V0LUZpbGVTaGEyNTZUZXh0ICRmbl9wYXRoKSAtbmUgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9QYXJ0ICdzaGEyNTYnKSkuVG9Mb3dlckludmFyaWFudCgpKSB7IHJldHVybiAnaGFzaCcgfQogICAgcmV0dXJuICcnCn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIFRoZSByZXN0b3JlJ3Mgam91cm5hbCAoQURSLTAxMDMsIHBhY2thZ2UgQzEpOiBvbmUgZW50cnkgcGVyIHJlc3RvcmUgdW5kZXIgSEtMTVxTT0ZUV0FSRVxFYXN5Uk1NXENBXE9wc1w8b3BJZD4sIHZhbHVlICJlbnRyeSIsIGluCiMgaG9zdHJ1bidzIGVudmVsb3BlIChqb3VybmFsVmVyc2lvbiwgb3BJZCwga2luZCwgYWN0aW9uLCBzdGF0ZSwgcmV2aXNpb24sIGJvb3RUaW1lLCBjcmVhdGVkQXQsIHVwZGF0ZWRBdCwgZW5kZWRBdCwgZXJyb3IpIHdpdGggdGhlCiMgcmVzdG9yZSdzIG93biBmaWVsZHMuIEl0IGlzIHdyaXR0ZW4gdW5kZXIgdGhlIG1hY2hpbmUtd2lkZSBtdXRleCBHbG9iYWxcRWFzeVJNTS1DQSBhbmQgZmx1c2hlZCBiZWZvcmUgYW55dGhpbmcgZWxzZSBnb2VzIG9uLgojIFRoZSBzdGF0ZXM6IHN0YXJ0aW5nLCBydW5uaW5nLCBpbnRlcnJ1cHRlZCAobmV2ZXIgd3JpdHRlbjogdGhlIHJ1bm5lciBkZWNpZGVzIGF0IGl0cyBuZXh0IHN0YXJ0KSwgc3VjY2VlZGVkLCByb2xsZWRfYmFjaywgZmFpbGVkLgojIFNoYXJlZCBieSB0aGUgcmVzdG9yZSBzY3JpcHQsIHRoZSBzdGF0dXMgc2NyaXB0IGFuZCB0aGUgcnVubmVyLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LUNhU3RlcE5hbWVzIHsgcmV0dXJuIEAoJ3ByZXBhcmUnLCAnY29sbGVjdCcsICdzYWZldHlfY29weScsICdzdG9wJywgJ3Jlc3RvcmVfZGInLCAncmVzdG9yZV9jb25maWcnLCAnc3RhcnQnLCAncmVhcHBseScsICd0ZW1wbGF0ZXMnLCAnY3JsJywgJ3ZlcmlmeScpIH0KZnVuY3Rpb24gR2V0LUNhVGFza05hbWUoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKCdFYXN5Uk1NIENBIHJlc3RvcmUgJyArICRmbl9PcElkLlN1YnN0cmluZygwLCA4KSkgfQpmdW5jdGlvbiBHZXQtQ2FSdW5uZXJGaWxlKFtzdHJpbmddJGZuX1NoYSkgeyByZXR1cm4gKCdjYS1yZXN0b3JlLScgKyAkZm5fU2hhLlN1YnN0cmluZygwLCA4KSArICcucHMxJykgfQojIFRoZSB0YXNrJ3MgZm9sZGVyOiBwYXJ0cywgdGhlIHVucGFja2VkIGRhdGFiYXNlLCB0aGUgc2FmZXR5IGNvcHksIHdoYXQgY29sbGVjdCByZWFkLiBJbnNpZGUgdGhlIHJvb3QncyBwcm90ZWN0ZWQgZm9sZGVyLgpmdW5jdGlvbiBHZXQtQ2FXb3JrRm9sZGVyKFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChKb2luLVBhdGggKEdldC1Ib3N0UnVuRm9sZGVyICdDQScpICRmbl9PcElkLlN1YnN0cmluZygwLCA4KSkgfQpmdW5jdGlvbiBJbml0aWFsaXplLUNhUmVnaXN0cnkgeyBJbml0aWFsaXplLUhvc3RSdW5SZWdpc3RyeSAnQ0EnIEAoJ09wcycpIH0KZnVuY3Rpb24gTG9jay1DYSB7IHJldHVybiAoTG9jay1Ib3N0UnVuICdDQScpIH0KZnVuY3Rpb24gVW5sb2NrLUNhKCRmbl9NeCkgeyBVbmxvY2stSG9zdFJ1biAkZm5fTXggfQpmdW5jdGlvbiBSZWFkLUNhRW50cnkoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKFJlYWQtSG9zdFJ1bkpzb24gJ0NBJyAoJ09wc1wnICsgJGZuX09wSWQpICdlbnRyeScpIH0KIyBXcml0ZXMgYW4gZW50cnkuIFRoZSBjYWxsZXIgaG9sZHMgdGhlIGxvY2suIEV2ZXJ5IHdyaXRlIHJhaXNlcyB0aGUgcmV2aXNpb24gYW5kIHNldHMgdGhlIGNvbXB1dGVyJ3MgYm9vdCB0aW1lIGFuZCB0aGUgdGltZS4KZnVuY3Rpb24gV3JpdGUtQ2FFbnRyeSgkZm5fRSkgewogICAgU2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJyAoW2ludF0oR2V0LVByb3AgJGZuX0UgJ3JldmlzaW9uJykgKyAxKQogICAgdHJ5IHsgU2V0LVByb3AgJGZuX0UgJ2Jvb3RUaW1lJyAoQ29udmVydFRvLVRpbWVUZXh0IChHZXQtSG9zdEJvb3RUaW1lKSkgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgU2V0LVByb3AgJGZuX0UgJ3VwZGF0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgJGZuX3N1YiA9ICdPcHNcJyArIFtzdHJpbmddJGZuX0Uub3BJZAogICAgTmV3LUhvc3RSdW5TdWJLZXkgJ0NBJyAkZm5fc3ViCiAgICBTZXQtSG9zdFJ1blZhbHVlICdDQScgJGZuX3N1YiAnZW50cnknIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX0UgLUNvbXByZXNzIC1EZXB0aCAxMCkKfQpmdW5jdGlvbiBUZXN0LUNhU3RhdGVPcGVuKFtzdHJpbmddJGZuX1N0YXRlKSB7IHJldHVybiAoJGZuX1N0YXRlIC1lcSAnc3RhcnRpbmcnIC1vciAkZm5fU3RhdGUgLWVxICdydW5uaW5nJyAtb3IgJGZuX1N0YXRlIC1lcSAnaW50ZXJydXB0ZWQnKSB9CiMgVGhlIG9wSWQgb2YgdGhlIHJlc3RvcmUgdGhhdCBpcyBub3Qgb3Zlciwgb3IgJycuIEEgcmVzdG9yZSB3aG9zZSBlbnRyeSBjYW5ub3QgYmUgcmVhZCBjb3VudHMgYXMgb3Blbi4KZnVuY3Rpb24gR2V0LUNhT3Blbk9wSWQgewogICAgZm9yZWFjaCAoJGZuX2lkIGluIEAoR2V0LUhvc3RSdW5TdWJLZXlOYW1lcyAnQ0EnICdPcHMnKSkgewogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9pZAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9lIC1hbmQgKFRlc3QtQ2FTdGF0ZU9wZW4gKFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpKSkpIHsgcmV0dXJuICRmbl9pZCB9CiAgICAgICAgfSBjYXRjaCB7IHJldHVybiAkZm5faWQgfQogICAgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gTmV3LUNhU3RlcHMgewogICAgJGZuX291dCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX24gaW4gQChHZXQtQ2FTdGVwTmFtZXMpKSB7ICRmbl9vdXQgKz0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IG5hbWUgPSAkZm5fbjsgc3RhdGUgPSAncGVuZGluZyc7IGF0ID0gJG51bGw7IG5vdGUgPSAnJyB9IH0KICAgIHJldHVybiBAKCRmbl9vdXQpCn0KIyBTZXRzIGEgc3RlcCdzIHN0YXRlIGluIHRoZSBlbnRyeSAoaW4gbWVtb3J5KS4gU3RhdGVzOiBwZW5kaW5nLCBydW5uaW5nLCBkb25lLCBza2lwcGVkLCBmYWlsZWQuCmZ1bmN0aW9uIFNldC1DYVN0ZXAoJGZuX0UsIFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1N0YXRlLCBbc3RyaW5nXSRmbl9Ob3RlKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9FLnN0ZXBzKSkgewogICAgICAgIGlmIChbc3RyaW5nXSRmbl9zLm5hbWUgLWVxICRmbl9OYW1lKSB7CiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9zICdzdGF0ZScgJGZuX1N0YXRlCiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9zICdhdCcgKEdldC1Ob3dUZXh0KQogICAgICAgICAgICBTZXQtUHJvcCAkZm5fcyAnbm90ZScgJGZuX05vdGUKICAgICAgICB9CiAgICB9Cn0KIyBUaGUgbmFtZSBvZiB0aGUgZmlyc3Qgc3RlcCB0aGF0IGlzIG5vdCBkb25lIG9yIHNraXBwZWQsICcnIHdoZW4gbm9uZSBpcyBsZWZ0LgpmdW5jdGlvbiBHZXQtQ2FGaXJzdE9wZW5TdGVwKCRmbl9FKSB7CiAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9FLnN0ZXBzKSkgewogICAgICAgICRmbl9zdCA9IFtzdHJpbmddJGZuX3Muc3RhdGUKICAgICAgICBpZiAoJGZuX3N0IC1uZSAnZG9uZScgLWFuZCAkZm5fc3QgLW5lICdza2lwcGVkJykgeyByZXR1cm4gW3N0cmluZ10kZm5fcy5uYW1lIH0KICAgIH0KICAgIHJldHVybiAnJwp9CiMgcmVzdG9yZV9zdGF0dXMncyBhbnN3ZXI6IHtzdGF0ZSwgc3RlcHMsIHJlYXBwbGllZCwgcmVhc29ufS4gc3RhdGUgaXMgcnVubmluZywgc3VjY2VlZGVkLCByb2xsZWRfYmFjaywgZmFpbGVkIG9yIG5vbmUuCmZ1bmN0aW9uIEdldC1DYVN0YXR1c0RhdGEoW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIFtvcmRlcmVkXUB7IHN0YXRlID0gJ25vbmUnOyBzdGVwcyA9IEAoKTsgcmVhcHBsaWVkID0gJG51bGw7IHJlYXNvbiA9ICcnIH0gfQogICAgJGZuX3MgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKFRlc3QtQ2FTdGF0ZU9wZW4gJGZuX3MpIHsgJGZuX3MgPSAncnVubmluZycgfQogICAgJGZuX3N0ZXBzID0gQCgpCiAgICBmb3JlYWNoICgkZm5feCBpbiBAKCRmbl9lLnN0ZXBzKSkgeyAkZm5fc3RlcHMgKz0gW29yZGVyZWRdQHsgbmFtZSA9IFtzdHJpbmddJGZuX3gubmFtZTsgc3RhdGUgPSBbc3RyaW5nXSRmbl94LnN0YXRlOyBhdCA9IChHZXQtUHJvcCAkZm5feCAnYXQnKTsgbm90ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl94ICdub3RlJykgfSB9CiAgICAkZm5fcmVhc29uID0gJycKICAgICRmbl9lcnIgPSBHZXQtUHJvcCAkZm5fZSAnZXJyb3InCiAgICBpZiAoJG51bGwgLW5lICRmbl9lcnIpIHsgJGZuX3JlYXNvbiA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lcnIgJ2NvZGUnKSB9CiAgICByZXR1cm4gW29yZGVyZWRdQHsgc3RhdGUgPSAkZm5fczsgc3RlcHMgPSBAKCRmbl9zdGVwcyk7IHJlYXBwbGllZCA9IChHZXQtUHJvcCAkZm5fZSAncmVhcHBsaWVkJyk7IHJlYXNvbiA9ICRmbl9yZWFzb24gfQp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBUaGUgQ0EgcmVzdG9yZSBydW5uZXIgKEFEUi0wMTAzIHNlY3Rpb24gNS40LCBwYWNrYWdlIEMxKS4gSXQgcnVucyBvbiB0aGUgQ0EncyBjb21wdXRlciBhcyBTWVNURU0sIGZyb20gdGhlIHNjaGVkdWxlZCB0YXNrCiMgIkVhc3lSTU0gQ0EgcmVzdG9yZSA8b3BJZDg+IiAoaG9zdHJ1biByb290IENBKSwgc28gaXQgc3Vydml2ZXMgdGhlIGFnZW50LCB0aGUgc2VydmVyIGFuZCBhIHJlc3RhcnQuIFRoZSB0YXNrIGFsc28gc3RhcnRzIGF0IGJvb3QuCiMKIyBXaGF0IGl0IGRvZXMgd2hlbiBpdCBpcyBzdGFydGVkIGFuZCBmaW5kcyBhbiBlbnRyeSB0aGF0IGlzIGFscmVhZHkgcnVubmluZyAodGhlIGNvbXB1dGVyIHJlc3RhcnRlZCwgb3IgdGhlIHByb2Nlc3Mgd2FzIGtpbGxlZCk6CiMKIyAgIGZpcnN0IHN0ZXAgbm90IGRvbmUgICAgICAgIHdoYXQgdGhlIHJ1bm5lciBkb2VzCiMgICBwcmVwYXJlICAgICAgICAgICAgICAgICAgICBlbmRzICJmYWlsZWQiOyBub3RoaW5nIHdhcyBjaGFuZ2VkCiMgICBjb2xsZWN0LCBzYWZldHlfY29weSAgICAgICBnb2VzIG9uIGZyb20gdGhlcmUgKHRoZXkgb25seSByZWFkLCBvciB3cml0ZSB0aGUgc2FmZXR5IGNvcHkgYWdhaW4pCiMgICBzdG9wICAgICAgICAgICAgICAgICAgICAgICBlbmRzICJmYWlsZWQiOiB0aGUgc3RhcnQgdHlwZSBpcyBwdXQgYmFjayBhbmQgQ2VydFN2YyBpcyBzdGFydGVkCiMgICByZXN0b3JlX2RiLCByZXN0b3JlX2NvbmZpZyByb2xscyBiYWNrOiB0aGUgc2FmZXR5IGNvcHkgZ29lcyBiYWNrLCB0aGUgc3RhcnQgdHlwZSBnb2VzIGJhY2ssIENlcnRTdmMgc3RhcnRzCiMgICBzdGFydCAuLiB2ZXJpZnkgICAgICAgICAgICBnb2VzIG9uIGZyb20gdGhlcmUgKGV2ZXJ5IG9uZSBpcyBzYWZlIHRvIHJlcGVhdCkKIwojIEEgcm9sbGJhY2sgdGhhdCB3YXMgYWxyZWFkeSBiZWd1biBpcyBmaW5pc2hlZCB0aGUgc2FtZSB3YXkgd2hhdGV2ZXIgdGhlIHN0ZXBzIHNheS4KIyBUaGlzIGZpbGUgaG9sZHMgZnVuY3Rpb24gZGVmaW5pdGlvbnMgb25seTsgZ2VuLnNoIHB1dHMgdGhlIGxpYnJhcmllcyBpbiBmcm9udCBvZiBpdCBhbmQgdGhlIGNhbGwgYWZ0ZXIgaXQuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtQ2FTdG9wUGFydHMoW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaCgkZm5fVGV4dCwgJ0VBU1lSTU0tU1RPUCAoW2Etel1bYS16MC05X117MCwzOX0pOiAoW14iXSopJykKICAgIGlmICgkZm5fbS5TdWNjZXNzKSB7IHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICRmbl9tLkdyb3Vwc1sxXS5WYWx1ZTsgbWVzc2FnZSA9ICRmbl9tLkdyb3Vwc1syXS5WYWx1ZS5UcmltKCkgfSB9CiAgICAkZm5fdCA9ICRmbl9UZXh0CiAgICBpZiAoJGZuX3QuTGVuZ3RoIC1ndCAzMDApIHsgJGZuX3QgPSAkZm5fdC5TdWJzdHJpbmcoMCwgMzAwKSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAnY29tbWFuZF9mYWlsZWQnOyBtZXNzYWdlID0gJGZuX3QgfQp9CmZ1bmN0aW9uIEdldC1DYUVycm9yUGFydHMoJGZuX0VycikgewogICAgJGZuX3RleHQgPSAnJwogICAgJGZuX2V4ID0gJGZuX0Vyci5FeGNlcHRpb24KICAgIHdoaWxlICgkbnVsbCAtbmUgJGZuX2V4KSB7ICRmbl90ZXh0ICs9ICcgJyArICRmbl9leC5NZXNzYWdlOyAkZm5fZXggPSAkZm5fZXguSW5uZXJFeGNlcHRpb24gfQogICAgcmV0dXJuIChHZXQtQ2FTdG9wUGFydHMgJGZuX3RleHQpCn0KCiMgLS0tLSBjaGFuZ2luZyB0aGUgZW50cnkgKGVhY2ggcmVhZCBhZ2FpbiB1bmRlciB0aGUgbG9jaywgc28gbm90aGluZyB0aGUgc3RhdHVzIG9yIGFub3RoZXIgd3JpdGUgc2V0IGlzIGxvc3QpIC0tLS0KZnVuY3Rpb24gU2F2ZS1DYVN0ZXAoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fU3RhdGUsIFtzdHJpbmddJGZuX05vdGUpIHsKICAgICRmbl9teCA9IExvY2stQ2EKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiB9CiAgICAgICAgU2V0LUNhU3RlcCAkZm5fZSAkZm5fTmFtZSAkZm5fU3RhdGUgJGZuX05vdGUKICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2EgJGZuX214IH0KfQpmdW5jdGlvbiBTZXQtQ2FGaWVsZChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9GaWVsZCwgJGZuX1ZhbHVlKSB7CiAgICAkZm5fbXggPSBMb2NrLUNhCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gfQogICAgICAgIFNldC1Qcm9wICRmbl9lICRmbl9GaWVsZCAkZm5fVmFsdWUKICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2EgJGZuX214IH0KfQojIEVuZHMgdGhlIGVudHJ5LiAkZm5fU3RhdGUgaXMgc3VjY2VlZGVkLCByb2xsZWRfYmFjayBvciBmYWlsZWQ7ICRmbl9Db2RlIGFuZCAkZm5fTWVzc2FnZSBzYXkgd2h5IHdoZW4gaXQgaXMgbm90IHN1Y2NlZWRlZC4KZnVuY3Rpb24gQ2xvc2UtQ2FFbnRyeShbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9TdGF0ZSwgW3N0cmluZ10kZm5fQ29kZSwgW3N0cmluZ10kZm5fTWVzc2FnZSkgewogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICRmbl9TdGF0ZQogICAgICAgIFNldC1Qcm9wICRmbl9lICdlbmRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgaWYgKCRmbl9Db2RlIC1uZSAnJykgeyBTZXQtUHJvcCAkZm5fZSAnZXJyb3InIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY29kZSA9ICRmbl9Db2RlOyBtZXNzYWdlID0gJGZuX01lc3NhZ2UgfSkgfQogICAgICAgIFdyaXRlLUNhRW50cnkgJGZuX2UKICAgIH0gZmluYWxseSB7IFVubG9jay1DYSAkZm5fbXggfQp9CgojIC0tLS0gdGhlIHNlcnZpY2UgLS0tLQpmdW5jdGlvbiBXYWl0LUNhU2VydmljZShbc3RyaW5nXSRmbl9TdGF0dXMsIFtpbnRdJGZuX1NlY29uZHMpIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1FcnJvckFjdGlvbiBTdG9wCiAgICAkZm5fc3ZjLldhaXRGb3JTdGF0dXMoJGZuX1N0YXR1cywgW1RpbWVTcGFuXTo6RnJvbVNlY29uZHMoJGZuX1NlY29uZHMpKQp9CiMgUHV0cyB0aGUgc3RhcnQgdHlwZSBiYWNrIGFzIHRoZSBlbnRyeSByZWNvcmRlZCBpdCAoJ0F1dG8nLCAnTWFudWFsJyBvciAnRGlzYWJsZWQnIGFzIFdNSSBuYW1lcyB0aGVtKS4KZnVuY3Rpb24gUmVzdG9yZS1DYVNlcnZpY2VNb2RlKCRmbl9FKSB7CiAgICAkZm5fbW9kZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9FICdzdGFydE1vZGUnKQogICAgaWYgKCRmbl9tb2RlIC1lcSAnQXV0bycpIHsgU2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtU3RhcnR1cFR5cGUgQXV0b21hdGljIH0KICAgIGVsc2VpZiAoJGZuX21vZGUgLWVxICdNYW51YWwnKSB7IFNldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLVN0YXJ0dXBUeXBlIE1hbnVhbCB9CiAgICBlbHNlaWYgKCRmbl9tb2RlIC1lcSAnRGlzYWJsZWQnKSB7IFNldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLVN0YXJ0dXBUeXBlIERpc2FibGVkIH0KfQojIFN0YXJ0cyB0aGUgc2VydmljZSBhZ2FpbiB3aGVuIGl0IHJhbiBiZWZvcmUgdGhlIHJlc3RvcmUgYmVnYW4gKGEgQ0EgdGhhdCB3YXMgc3RvcHBlZCBpcyBsZWZ0IHN0b3BwZWQpLgpmdW5jdGlvbiBSZXN0b3JlLUNhU2VydmljZVJ1bigkZm5fRSkgewogICAgJGZuX3dhcyA9IEdldC1Qcm9wICRmbl9FICd3YXNSdW5uaW5nJwogICAgaWYgKCRudWxsIC1lcSAkZm5fd2FzIC1vciBbYm9vbF0kZm5fd2FzKSB7IFN0YXJ0LUNhU2VydmljZSB9Cn0KZnVuY3Rpb24gU3RhcnQtQ2FTZXJ2aWNlIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1FcnJvckFjdGlvbiBTdG9wCiAgICBpZiAoW3N0cmluZ10kZm5fc3ZjLlN0YXR1cyAtbmUgJ1J1bm5pbmcnKSB7CiAgICAgICAgU3RhcnQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjCiAgICAgICAgV2FpdC1DYVNlcnZpY2UgJ1J1bm5pbmcnIDYwMAogICAgfQp9CmZ1bmN0aW9uIFN0b3AtQ2FTZXJ2aWNlIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1FcnJvckFjdGlvbiBTdG9wCiAgICBpZiAoW3N0cmluZ10kZm5fc3ZjLlN0YXR1cyAtbmUgJ1N0b3BwZWQnKSB7CiAgICAgICAgU3RvcC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLUZvcmNlCiAgICAgICAgV2FpdC1DYVNlcnZpY2UgJ1N0b3BwZWQnIDEyMAogICAgfQp9CgojIC0tLS0gdGhlIHN0ZXBzLiBFYWNoIHRha2VzIHRoZSBlbnRyeSBhcyBpdCB3YXMgcmVhZCwgbWF5IGNoYW5nZSB0aGUgZmlsZXMgYW5kIHRoZSBDQSwgYW5kIHJlY29yZHMgd2hhdCBpdCBmb3VuZCBpbiB0aGUgZW50cnkuIC0tLS0KZnVuY3Rpb24gU3RlcC1DYVByZXBhcmUoJGZuX0UpIHsKICAgICRmbl9kaXIgPSBHZXQtQ2FXb3JrRm9sZGVyIChbc3RyaW5nXSRmbl9FLm9wSWQpCiAgICAkZm5fcGFydHMgPSBKb2luLVBhdGggJGZuX2RpciAncGFydHMnCiAgICBmb3JlYWNoICgkZm5fcGFydCBpbiBAKCRmbl9FLnBhcnRzKSkgewogICAgICAgICRmbl93aHkgPSBHZXQtQ2FQYXJ0UHJvYmxlbSAkZm5fcGFydHMgJGZuX3BhcnQgJycKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdwYXJ0X2NoYW5nZWQnICgnQSBwYXJ0IG9mIHRoZSBiYWNrdXAgaXMgbWlzc2luZyBvciBjaGFuZ2VkICgnICsgW3N0cmluZ10kZm5fcGFydC5uYW1lICsgJywgJyArICRmbl93aHkgKyAnKS4nKSB9CiAgICB9CiAgICAkZm5fZGIgPSBKb2luLVBhdGggJGZuX2RpciAnZGInCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGIpIHsgUmVtb3ZlLUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9kYiAtUmVjdXJzZSAtRm9yY2UgfQogICAgJG51bGwgPSBOZXctSXRlbSAtSXRlbVR5cGUgRGlyZWN0b3J5IC1QYXRoICRmbl9kYgogICAgJGZuX3doeSA9IEdldC1DYVppcFByb2JsZW0gKEpvaW4tUGF0aCAkZm5fcGFydHMgJ2RhdGFiYXNlLnppcCcpIChbaW50NjRdNDI5NDk2NzI5NikKICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ2JhY2t1cF9iYWQnICgnVGhlIGRhdGFiYXNlIHBhcnQgb2YgdGhlIGJhY2t1cCBpcyBub3QgdXNhYmxlICgnICsgJGZuX3doeSArICcpLicpIH0KICAgIEV4cGFuZC1DYVppcCAoSm9pbi1QYXRoICRmbl9wYXJ0cyAnZGF0YWJhc2UuemlwJykgJGZuX2RiCiAgICBpZiAoW2Jvb2xdKEdldC1Qcm9wICRmbl9FICdyZXN0b3JlQ29uZmlnJykpIHsKICAgICAgICAkZm5fd2h5ID0gR2V0LUNhUmVnUHJvYmxlbSAoSm9pbi1QYXRoICRmbl9wYXJ0cyAnY29uZmlnLnJlZycpCiAgICAgICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnYmFja3VwX2JhZCcgKCdUaGUgY29uZmlndXJhdGlvbiBwYXJ0IG9mIHRoZSBiYWNrdXAgaXMgbm90IHVzYWJsZSAoJyArICRmbl93aHkgKyAnKS4nKSB9CiAgICB9CiAgICAkZm5fbGl2ZSA9IEdldC1DYUNybE51bWJlcgogICAgJGZuX3ByZSA9ICRmbl9saXZlCiAgICAkZm5fYmsgPSBHZXQtUHJvcCAkZm5fRSAnY3JsTnVtYmVyJwogICAgaWYgKCRudWxsIC1uZSAkZm5fYmsgLWFuZCAoJG51bGwgLWVxICRmbl9wcmUgLW9yIFtpbnQ2NF0kZm5fYmsgLWd0ICRmbl9wcmUpKSB7ICRmbl9wcmUgPSBbaW50NjRdJGZuX2JrIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX2xpdmUgLWFuZCAkbnVsbCAtbmUgJGZuX2JrIC1hbmQgKCRmbl9saXZlIC0gW2ludDY0XSRmbl9iaykgLWd0IFtpbnQ2NF0oR2V0LVByb3AgJGZuX0UgJ21heENybEdhcCcpKSB7IFN0b3AtV2l0aCAnY3JsX2dhcF90b29fbGFyZ2UnICdUaGUgQ1JMIG51bWJlciBoYXMgbW92ZWQgdG9vIGZhciBzaW5jZSB0aGUgYmFja3VwLicgfQogICAgU2V0LUNhRmllbGQgKFtzdHJpbmddJGZuX0Uub3BJZCkgJ3ByZUNybCcgJGZuX3ByZQogICAgU2V0LUNhRmllbGQgKFtzdHJpbmddJGZuX0Uub3BJZCkgJ3N0YXJ0TW9kZScgKEdldC1DYVNlcnZpY2VNb2RlKQogICAgU2V0LUNhRmllbGQgKFtzdHJpbmddJGZuX0Uub3BJZCkgJ3dhc1J1bm5pbmcnIChUZXN0LUNhU2VydmljZVJ1bm5pbmcpCiAgICByZXR1cm4gJ1RoZSBwYXJ0cyBhcmUgaW4gcGxhY2UgYW5kIHRoZSBkYXRhYmFzZSBpcyB1bnBhY2tlZC4nCn0KZnVuY3Rpb24gU3RlcC1DYUNvbGxlY3QoJGZuX0UpIHsKICAgICRmbl9vcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAkZm5fY2EgPSBHZXQtQ2FTdGF0ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fY2EpIHsgU3RvcC1XaXRoICdtb2R1bGVfbWlzc2luZycgJ05vIGNlcnRpZmljYXRpb24gYXV0aG9yaXR5IGlzIGNvbmZpZ3VyZWQgb24gdGhpcyBjb21wdXRlci4nIH0KICAgICRmbl9jZmcgPSBHZXQtQ2FDb25maWdTdHJpbmcgJGZuX2NhCiAgICAkZm5fc2luY2UgPSAoQ29udmVydFRvLVV0Y1RpbWUgJGZuX0UuYmFja3VwVGltZSkuVG9Mb2NhbFRpbWUoKQogICAgJGZuX3Jldm9rZWQgPSBHZXQtQ2FSb3dzICRmbl9jZmcgQCgnU2VyaWFsTnVtYmVyJywgJ1Jldm9rZWRSZWFzb24nLCAnUmV2b2tlZFdoZW4nKSBAKEAoJ0Rpc3Bvc2l0aW9uJywgMSwgMjEpLCBAKCdSZXZva2VkV2hlbicsIDgsICRmbl9zaW5jZSkpCiAgICAkZm5fb3V0ID0gW29yZGVyZWRdQHsgZGJPcGVuID0gJGZhbHNlOyByZXZva2VkID0gQCgpOyBpc3N1ZWQgPSBAKCkgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fcmV2b2tlZCkgewogICAgICAgICRmbl9vdXQuZGJPcGVuID0gJHRydWUKICAgICAgICAkZm5fbGlzdCA9IEAoKQogICAgICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoJGZuX3Jldm9rZWQpKSB7CiAgICAgICAgICAgICRmbl93aGVuID0gJG51bGwKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fclsnUmV2b2tlZFdoZW4nXSkgeyAkZm5fd2hlbiA9IENvbnZlcnRUby1UaW1lVGV4dCAoW2RhdGV0aW1lXSRmbl9yWydSZXZva2VkV2hlbiddKS5Ub1VuaXZlcnNhbFRpbWUoKSB9CiAgICAgICAgICAgICRmbl9saXN0ICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9IChbc3RyaW5nXSRmbl9yWydTZXJpYWxOdW1iZXInXSkuVG9Mb3dlckludmFyaWFudCgpOyByZWFzb24gPSBbaW50XSRmbl9yWydSZXZva2VkUmVhc29uJ107IGF0ID0gJGZuX3doZW4gfQogICAgICAgIH0KICAgICAgICAkZm5fb3V0LnJldm9rZWQgPSBAKCRmbl9saXN0KQogICAgICAgICMgZWFjaCBjZXJ0aWZpY2F0ZSBpc3N1ZWQgc2luY2UgZ29lcyB0byBpdHMgb3duIGZpbGUgKGEgbGlzdCBvZiB0aGVtIGluIG9uZSB0ZXh0IHdvdWxkIGJlIHRvbyBsYXJnZSBmb3IgV2luZG93cyBQb3dlclNoZWxsIDUuMSB0byByZWFkIGJhY2spCiAgICAgICAgJGZuX2lzc3VlZERpciA9IEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAkZm5fb3BJZCkgJ2lzc3VlZCcKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5faXNzdWVkRGlyKSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5faXNzdWVkRGlyIC1SZWN1cnNlIC1Gb3JjZSB9CiAgICAgICAgJG51bGwgPSBOZXctSXRlbSAtSXRlbVR5cGUgRGlyZWN0b3J5IC1QYXRoICRmbl9pc3N1ZWREaXIKICAgICAgICAkZm5faXNzdWVkID0gQCgpCiAgICAgICAgZm9yZWFjaCAoJGZuX2Rpc3AgaW4gQCgyMCwgMjEpKSB7CiAgICAgICAgICAgICRmbl9yb3dzID0gR2V0LUNhUm93cyAkZm5fY2ZnIEAoJ1NlcmlhbE51bWJlcicsICdSYXdDZXJ0aWZpY2F0ZScpIEAoQCgnRGlzcG9zaXRpb24nLCAxLCAkZm5fZGlzcCksIEAoJ1N1Ym1pdHRlZFdoZW4nLCA4LCAkZm5fc2luY2UpKQogICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9yb3dzKSB7IFN0b3AtV2l0aCAnZGF0YWJhc2VfY2xvc2VkJyAnVGhlIENBIGRhdGFiYXNlIHN0b3BwZWQgYW5zd2VyaW5nIHdoaWxlIGl0IHdhcyByZWFkLicgfQogICAgICAgICAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9yb3dzKSkgewogICAgICAgICAgICAgICAgJGZuX3NlcmlhbCA9IChbc3RyaW5nXSRmbl9yWydTZXJpYWxOdW1iZXInXSkuVG9Mb3dlckludmFyaWFudCgpCiAgICAgICAgICAgICAgICBpZiAoJGZuX3NlcmlhbCAtbm90bWF0Y2ggJ15bMC05YS1mXXsyLDQwfSQnKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgICAgIFtJTy5GaWxlXTo6V3JpdGVBbGxCeXRlcygoSm9pbi1QYXRoICRmbl9pc3N1ZWREaXIgKCRmbl9zZXJpYWwgKyAnLmNlcicpKSwgW0NvbnZlcnRdOjpGcm9tQmFzZTY0U3RyaW5nKChbc3RyaW5nXSRmbl9yWydSYXdDZXJ0aWZpY2F0ZSddIC1yZXBsYWNlICdccycsICcnKSkpCiAgICAgICAgICAgICAgICAkZm5faXNzdWVkICs9ICRmbl9zZXJpYWwKICAgICAgICAgICAgfQogICAgICAgIH0KICAgICAgICAkZm5fb3V0Lmlzc3VlZCA9IEAoJGZuX2lzc3VlZCkKICAgIH0KICAgIFtJTy5GaWxlXTo6V3JpdGVBbGxUZXh0KChKb2luLVBhdGggKEdldC1DYVdvcmtGb2xkZXIgJGZuX29wSWQpICdjb2xsZWN0Lmpzb24nKSwgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fb3V0IC1Db21wcmVzcyAtRGVwdGggNiksIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKICAgIFNldC1DYUZpZWxkICRmbl9vcElkICdkYk9wZW4nIChbYm9vbF0kZm5fb3V0LmRiT3BlbikKICAgIGlmICgtbm90IFtib29sXSRmbl9vdXQuZGJPcGVuIC1hbmQgLW5vdCBbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ2Fja091dHNpZGUnKSkgeyBTdG9wLVdpdGggJ25lZWRzX2FjaycgJ1RoZSBDQSBkYXRhYmFzZSBkb2VzIG5vdCBvcGVuLCBzbyB3aGF0IHdhcyByZXZva2VkIG9yIGlzc3VlZCBzaW5jZSB0aGUgYmFja3VwIGNhbm5vdCBiZSByZWFkLCBhbmQgdGhlIHJlc3RvcmUgd2FzIG5vdCBjb25maXJtZWQgd2l0aG91dCBpdC4nIH0KICAgIGlmICgtbm90IFtib29sXSRmbl9vdXQuZGJPcGVuKSB7IHJldHVybiAnVGhlIGRhdGFiYXNlIGRpZCBub3Qgb3Blbjsgb25seSB0aGUgcmV2b2NhdGlvbnMgRWFzeVJNTSBtYWRlIGFyZSByZS1hcHBsaWVkLicgfQogICAgcmV0dXJuICgnJyArIEAoJGZuX291dC5yZXZva2VkKS5Db3VudCArICcgcmV2b2tlZCBhbmQgJyArIEAoJGZuX291dC5pc3N1ZWQpLkNvdW50ICsgJyBpc3N1ZWQgc2luY2UgdGhlIGJhY2t1cC4nKQp9CmZ1bmN0aW9uIFN0ZXAtQ2FTYWZldHlDb3B5KCRmbl9FKSB7CiAgICAkZm5fb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgJGZuX2RpciA9IEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAkZm5fb3BJZCkgJ3NhZmV0eScKICAgIGlmICgtbm90IFtib29sXShHZXQtUHJvcCAkZm5fRSAnZGJPcGVuJykpIHsgcmV0dXJuICdza2lwcGVkOiB0aGUgbGl2ZSBkYXRhYmFzZSBkaWQgbm90IG9wZW4sIHNvIHRoZXJlIGlzIG5vdGhpbmcgdG8gY29weS4nIH0KICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9kaXIpIHsgUmVtb3ZlLUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9kaXIgLVJlY3Vyc2UgLUZvcmNlIH0KICAgICRmbl9jYSA9IEpvaW4tUGF0aCAkZm5fZGlyICdjYScKICAgICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fY2EgLUZvcmNlCiAgICAkbnVsbCA9IEJhY2t1cC1DQVJvbGVTZXJ2aWNlIC1QYXRoICRmbl9jYSAtRGF0YWJhc2VPbmx5IC1Gb3JjZQogICAgaWYgKC1ub3QgKEV4cG9ydC1DYUNvbmZpZyAoSm9pbi1QYXRoICRmbl9kaXIgJ2NvbmZpZy5yZWcnKSkpIHsgU3RvcC1XaXRoICdzYWZldHlfY29weV9mYWlsZWQnICdUaGUgQ0EgY29uZmlndXJhdGlvbiBjb3VsZCBub3QgYmUgY29waWVkLicgfQogICAgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggKEpvaW4tUGF0aCAkZm5fY2EgJ0RhdGFCYXNlJykgLUZpbHRlciAnKi5lZGInIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKS5Db3VudCAtZXEgMCkgeyBTdG9wLVdpdGggJ3NhZmV0eV9jb3B5X2ZhaWxlZCcgJ1RoZSBzYWZldHkgY29weSBvZiB0aGUgZGF0YWJhc2UgaXMgZW1wdHkuJyB9CiAgICBTZXQtQ2FGaWVsZCAkZm5fb3BJZCAnaGFzU2FmZXR5JyAkdHJ1ZQogICAgcmV0dXJuICdUaGUgZGF0YWJhc2UgYW5kIHRoZSBjb25maWd1cmF0aW9uIGFyZSBjb3BpZWQuJwp9CmZ1bmN0aW9uIFN0ZXAtQ2FTdG9wKCRmbl9FKSB7CiAgICAkZm5fb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgJGZuX21vZGUgPSBHZXQtQ2FTZXJ2aWNlTW9kZQogICAgaWYgKFtzdHJpbmddKEdldC1Qcm9wICRmbl9FICdzdGFydE1vZGUnKSAtZXEgJycpIHsgU2V0LUNhRmllbGQgJGZuX29wSWQgJ3N0YXJ0TW9kZScgJGZuX21vZGUgfQogICAgU2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtU3RhcnR1cFR5cGUgTWFudWFsCiAgICBTdG9wLUNhU2VydmljZQogICAgcmV0dXJuICdDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyBpcyBzdG9wcGVkIGFuZCBzZXQgdG8gc3RhcnQgYnkgaGFuZCB1bnRpbCB0aGUgcmVzdG9yZSBlbmRzLicKfQpmdW5jdGlvbiBTdGVwLUNhUmVzdG9yZURiKCRmbl9FKSB7CiAgICAkZm5fZGIgPSBKb2luLVBhdGggKEdldC1DYVdvcmtGb2xkZXIgKFtzdHJpbmddJGZuX0Uub3BJZCkpICdkYicKICAgICRudWxsID0gUmVzdG9yZS1DQVJvbGVTZXJ2aWNlIC1QYXRoICRmbl9kYiAtRGF0YWJhc2VPbmx5IC1Gb3JjZQogICAgcmV0dXJuICdUaGUgZGF0YWJhc2UgaXMgcmVzdG9yZWQuJwp9CmZ1bmN0aW9uIFN0ZXAtQ2FSZXN0b3JlQ29uZmlnKCRmbl9FKSB7CiAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoIChHZXQtQ2FXb3JrRm9sZGVyIChbc3RyaW5nXSRmbl9FLm9wSWQpKSAncGFydHMnKSAnY29uZmlnLnJlZycKICAgIGlmICgtbm90IChJbXBvcnQtQ2FDb25maWcgJGZuX2ZpbGUpKSB7IFN0b3AtV2l0aCAnY29uZmlnX2ltcG9ydF9mYWlsZWQnICdUaGUgQ0EgY29uZmlndXJhdGlvbiBjb3VsZCBub3QgYmUgaW1wb3J0ZWQuJyB9CiAgICBTZXQtQ2FGaWVsZCAoW3N0cmluZ10kZm5fRS5vcElkKSAnY29uZmlnUmVzdG9yZWQnICR0cnVlCiAgICByZXR1cm4gJ1RoZSBjb25maWd1cmF0aW9uIGlzIHJlc3RvcmVkLicKfQpmdW5jdGlvbiBTdGVwLUNhU3RhcnQoJGZuX0UpIHsKICAgIFN0YXJ0LUNhU2VydmljZQogICAgIyB0aGUgc2VydmljZSBydW5zIGJlZm9yZSBpdHMgZGF0YWJhc2UgYW5zd2Vyczogd2FpdCBmb3IgaXQgKHRoZSBuZXh0IHN0ZXBzIHJlYWQgYW5kIGNoYW5nZSBpdCkKICAgICRmbl9jZmcgPSBHZXQtQ2FDb25maWdTdHJpbmcgKEdldC1DYVN0YXRlKQogICAgJGZuX3VudGlsID0gW2RhdGV0aW1lXTo6VXRjTm93LkFkZFNlY29uZHMoMzAwKQogICAgd2hpbGUgKCRudWxsIC1lcSAoR2V0LUNhUm93cyAkZm5fY2ZnIEAoJ1JlcXVlc3RJRCcpIEAoLEAoJ1JlcXVlc3RJRCcsIDEsIDEpKSkpIHsKICAgICAgICBpZiAoW2RhdGV0aW1lXTo6VXRjTm93IC1ndCAkZm5fdW50aWwpIHsgU3RvcC1XaXRoICdkYXRhYmFzZV9jbG9zZWQnICdUaGUgQ0EgZGF0YWJhc2UgZGlkIG5vdCBvcGVuIGFmdGVyIHRoZSBzZXJ2aWNlIHN0YXJ0ZWQuJyB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgMwogICAgfQogICAgcmV0dXJuICdDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyBpcyBydW5uaW5nLicKfQpmdW5jdGlvbiBTdGVwLUNhUmVhcHBseSgkZm5fRSkgewogICAgJGZuX29wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICAkZm5fY2ZnID0gR2V0LUNhQ29uZmlnU3RyaW5nICRmbl9jYQogICAgJGZuX2RpciA9IEdldC1DYVdvcmtGb2xkZXIgJGZuX29wSWQKICAgICRmbl9jb2wgPSBbSU8uRmlsZV06OlJlYWRBbGxUZXh0KChKb2luLVBhdGggJGZuX2RpciAnY29sbGVjdC5qc29uJykpCiAgICAkZm5fYyA9IENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0ICRmbl9jb2wKICAgICRmbl9pbXBvcnRlZCA9IDAKICAgICRmbl9yZXZva2VkTiA9IDAKICAgICRmbl9mYWlsZWQgPSBAKCkKICAgICMgdGhlIGNlcnRpZmljYXRlcyBpc3N1ZWQgc2luY2UgdGhlIGJhY2t1cCB0aGF0IHRoZSByZXN0b3JlZCBkYXRhYmFzZSBkb2VzIG5vdCBoYXZlCiAgICBmb3JlYWNoICgkZm5faSBpbiBAKEdldC1Qcm9wICRmbl9jICdpc3N1ZWQnKSkgewogICAgICAgICRmbl9zZXJpYWwgPSBbc3RyaW5nXSRmbl9pCiAgICAgICAgaWYgKCRmbl9zZXJpYWwgLW5vdG1hdGNoICdeWzAtOWEtZl17Miw0MH0kJykgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3Jvd3MgPSBHZXQtQ2FSb3dzICRmbl9jZmcgQCgnU2VyaWFsTnVtYmVyJykgQCgsQCgnU2VyaWFsTnVtYmVyJywgMSwgJGZuX3NlcmlhbCkpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fcm93cykgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdkYXRhYmFzZV9jbG9zZWQnIH07IGNvbnRpbnVlIH0KICAgICAgICBpZiAoQCgkZm5fcm93cykuQ291bnQgLWd0IDApIHsgY29udGludWUgfQogICAgICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChKb2luLVBhdGggJGZuX2RpciAnaXNzdWVkJykgKCRmbl9zZXJpYWwgKyAnLmNlcicpCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX3IgPSBJbnZva2UtQ2FDZXJ0dXRpbCBAKCctY29uZmlnJywgJGZuX2NmZywgJy1pbXBvcnRjZXJ0JywgJGZuX2ZpbGUpCiAgICAgICAgICAgIGlmICgkZm5fci5Db2RlIC1lcSAwKSB7ICRmbl9pbXBvcnRlZCsrIH0gZWxzZSB7ICRmbl9mYWlsZWQgKz0gW29yZGVyZWRdQHsgc2VyaWFsID0gJGZuX3NlcmlhbDsgd2h5ID0gJ2ltcG9ydF9mYWlsZWQnIH0gfQogICAgICAgIH0gY2F0Y2ggeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdpbXBvcnRfZmFpbGVkJyB9IH0KICAgIH0KICAgICMgZXZlcnkgcmV2b2NhdGlvbiBtYWRlIHNpbmNlIHRoZSBiYWNrdXA6IHRoZSBvbmVzIHJlYWQgZnJvbSB0aGUgbGl2ZSBkYXRhYmFzZSwgdGhlbiB0aGUgb25lcyBFYXN5Uk1NIG1hZGUgaXRzZWxmCiAgICAkZm5fd2FudCA9IFtvcmRlcmVkXUB7fQogICAgZm9yZWFjaCAoJGZuX3IgaW4gQChHZXQtUHJvcCAkZm5fYyAncmV2b2tlZCcpKSB7ICRmbl93YW50W1tzdHJpbmddJGZuX3Iuc2VyaWFsXSA9IFtpbnRdJGZuX3IucmVhc29uIH0KICAgIGZvcmVhY2ggKCRmbl9rIGluIEAoR2V0LVByb3AgJGZuX0UgJ2tub3duJykpIHsKICAgICAgICAkZm5fcyA9IChbc3RyaW5nXShHZXQtUHJvcCAkZm5fayAnc2VyaWFsJykpLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgIGlmICgkZm5fcyAtbWF0Y2ggJ15bMC05YS1mXXsyLDQwfSQnIC1hbmQgLW5vdCAkZm5fd2FudC5Db250YWlucygkZm5fcykpIHsgJGZuX3dhbnRbJGZuX3NdID0gKEdldC1DYVJldm9jYXRpb25Db2RlIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fayAncmVhc29uJykpKSB9CiAgICB9CiAgICBmb3JlYWNoICgkZm5fc2VyaWFsIGluIEAoJGZuX3dhbnQuS2V5cykpIHsKICAgICAgICBpZiAoJGZuX3NlcmlhbCAtbm90bWF0Y2ggJ15bMC05YS1mXXsyLDQwfSQnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fcm93cyA9IEdldC1DYVJvd3MgJGZuX2NmZyBAKCdTZXJpYWxOdW1iZXInLCAnRGlzcG9zaXRpb24nKSBAKCxAKCdTZXJpYWxOdW1iZXInLCAxLCAkZm5fc2VyaWFsKSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9yb3dzKSB7ICRmbl9mYWlsZWQgKz0gW29yZGVyZWRdQHsgc2VyaWFsID0gJGZuX3NlcmlhbDsgd2h5ID0gJ2RhdGFiYXNlX2Nsb3NlZCcgfTsgY29udGludWUgfQogICAgICAgIGlmIChAKCRmbl9yb3dzKS5Db3VudCAtZXEgMCkgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdub3RfaW5fZGF0YWJhc2UnIH07IGNvbnRpbnVlIH0KICAgICAgICBpZiAoW2ludF0kZm5fcm93c1swXVsnRGlzcG9zaXRpb24nXSAtZXEgMjEpIHsgY29udGludWUgfQogICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsICRmbl9jZmcsICctcmV2b2tlJywgJGZuX3NlcmlhbCwgW3N0cmluZ10kZm5fd2FudFskZm5fc2VyaWFsXSkKICAgICAgICBpZiAoJGZuX3IuQ29kZSAtZXEgMCkgeyAkZm5fcmV2b2tlZE4rKyB9IGVsc2UgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdyZXZva2VfZmFpbGVkJyB9IH0KICAgIH0KICAgICRmbl9yZXMgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW1wb3J0ZWQgPSAkZm5faW1wb3J0ZWQ7IHJldm9rZWQgPSAkZm5fcmV2b2tlZE47IGZhaWxlZCA9IEAoJGZuX2ZhaWxlZCk7IG5vdGUgPSAnQSBjZXJ0aWZpY2F0ZSByZXZva2VkIGFnYWluIGhlcmUgc2hvd3MgdGhlIHRpbWUgb2YgdGhlIHJlc3RvcmUgYXMgaXRzIHJldm9jYXRpb24gZGF0ZS4nIH0KICAgIFNldC1DYUZpZWxkICRmbl9vcElkICdyZWFwcGxpZWQnICRmbl9yZXMKICAgIGlmICgkZm5fZmFpbGVkLkNvdW50IC1ndCAwKSB7IFN0b3AtV2l0aCAncmVhcHBseV9pbmNvbXBsZXRlJyAoJycgKyAkZm5fZmFpbGVkLkNvdW50ICsgJyBjZXJ0aWZpY2F0ZXMgY291bGQgbm90IGJlIHB1dCBiYWNrIGFzIHRoZXkgd2VyZS4nKSB9CiAgICByZXR1cm4gKCcnICsgJGZuX2ltcG9ydGVkICsgJyBpbXBvcnRlZCBhbmQgJyArICRmbl9yZXZva2VkTiArICcgcmV2b2tlZCBhZ2Fpbi4nKQp9CmZ1bmN0aW9uIFN0ZXAtQ2FUZW1wbGF0ZXMoJGZuX0UpIHsKICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICBpZiAoLW5vdCAkZm5fY2EuRW50ZXJwcmlzZSkgeyByZXR1cm4gJ3NraXBwZWQ6IGEgc3RhbmRhbG9uZSBDQSBoYXMgbm8gdGVtcGxhdGVzLicgfQogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggKEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAoW3N0cmluZ10kZm5fRS5vcElkKSkgJ3BhcnRzJykgJ3RlbXBsYXRlcy5qc29uJwogICAgJGZuX3dhbnQgPSBAKChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW0lPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fZmlsZSkpKS5wdWJsaXNoZWQpCiAgICAkZm5faGF2ZSA9IEAoR2V0LUNhUHVibGlzaGVkVGVtcGxhdGVzKQogICAgJGZuX2FkZGVkID0gMAogICAgJGZuX2ZhaWxlZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3QgaW4gJGZuX3dhbnQpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX3QKICAgICAgICBpZiAoJGZuX25hbWUgLW5vdG1hdGNoICdeW0EtWmEtejAtOV1bQS1aYS16MC05IF8uLV17MCw2M30kJyAtb3IgJGZuX2hhdmUgLWNvbnRhaW5zICRmbl9uYW1lKSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgeyBBZGQtQ0FUZW1wbGF0ZSAtTmFtZSAkZm5fbmFtZSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3A7ICRmbl9hZGRlZCsrIH0gY2F0Y2ggeyAkZm5fZmFpbGVkICs9ICRmbl9uYW1lIH0KICAgIH0KICAgIGlmICgkZm5fZmFpbGVkLkNvdW50IC1ndCAwKSB7IFNldC1DYUZpZWxkIChbc3RyaW5nXSRmbl9FLm9wSWQpICd0ZW1wbGF0ZXNGYWlsZWQnIEAoJGZuX2ZhaWxlZCkgfQogICAgcmV0dXJuICgnJyArICRmbl9hZGRlZCArICcgdGVtcGxhdGVzIHB1Ymxpc2hlZCBhZ2FpbiwgJyArICRmbl9mYWlsZWQuQ291bnQgKyAnIGNvdWxkIG5vdCBiZS4nKQp9CmZ1bmN0aW9uIFN0ZXAtQ2FDcmwoJGZuX0UpIHsKICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICAkZm5fY2ZnID0gR2V0LUNhQ29uZmlnU3RyaW5nICRmbl9jYQogICAgJGZuX3RhcmdldCA9IEdldC1Qcm9wICRmbl9FICdwcmVDcmwnCiAgICAkZm5fbGltaXQgPSBbaW50XShHZXQtUHJvcCAkZm5fRSAnbWF4Q3JsR2FwJykgKyA1CiAgICAkZm5faSA9IDAKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsICRmbl9jZmcsICctQ1JMJykKICAgICAgICBpZiAoJGZuX3IuQ29kZSAtbmUgMCkgeyBTdG9wLVdpdGggJ2NybF9mYWlsZWQnICdUaGUgQ0EgZGlkIG5vdCBwdWJsaXNoIHRoZSByZXZvY2F0aW9uIGxpc3QuJyB9CiAgICAgICAgJGZuX2krKwogICAgICAgICRmbl9ub3cgPSBHZXQtQ2FDcmxOdW1iZXIKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl90YXJnZXQgLW9yICRudWxsIC1lcSAkZm5fbm93IC1vciAkZm5fbm93IC1ndCBbaW50NjRdJGZuX3RhcmdldCkgeyByZXR1cm4gKCdUaGUgcmV2b2NhdGlvbiBsaXN0IGlzIHB1Ymxpc2hlZCAobnVtYmVyICcgKyAkZm5fbm93ICsgJykuJykgfQogICAgICAgIGlmICgkZm5faSAtZ2UgJGZuX2xpbWl0KSB7IFN0b3AtV2l0aCAnY3JsX251bWJlcicgJ1RoZSByZXZvY2F0aW9uIGxpc3QgbnVtYmVyIGRpZCBub3QgbW92ZSBhYm92ZSB0aGUgbnVtYmVyIGl0IGhhZCBiZWZvcmUgdGhlIHJlc3RvcmUuJyB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgMQogICAgfQp9CmZ1bmN0aW9uIFN0ZXAtQ2FWZXJpZnkoJGZuX0UpIHsKICAgIFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSAkZm5fRQogICAgaWYgKC1ub3QgKFRlc3QtQ2FTZXJ2aWNlUnVubmluZykpIHsgU3RvcC1XaXRoICdjYV9ub3RfcnVubmluZycgJ0NlcnRpZmljYXRlIFNlcnZpY2VzIGlzIG5vdCBydW5uaW5nLicgfQogICAgJGZuX2NhID0gR2V0LUNhU3RhdGUKICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsIChHZXQtQ2FDb25maWdTdHJpbmcgJGZuX2NhKSwgJy1waW5nJykKICAgIGlmICgkZm5fci5Db2RlIC1uZSAwKSB7IFN0b3AtV2l0aCAnY2Ffbm90X2Fuc3dlcmluZycgJ1RoZSBDQSBkb2VzIG5vdCBhbnN3ZXIuJyB9CiAgICByZXR1cm4gJ0NlcnRpZmljYXRlIFNlcnZpY2VzIHJ1bnMgYW5kIGFuc3dlcnM7IGl0cyBzdGFydCB0eXBlIGlzIGJhY2suJwp9CmZ1bmN0aW9uIEludm9rZS1DYVN0ZXBOYW1lZChbc3RyaW5nXSRmbl9OYW1lLCAkZm5fRSkgewogICAgc3dpdGNoICgkZm5fTmFtZSkgewogICAgICAgICdwcmVwYXJlJyB7IHJldHVybiAoU3RlcC1DYVByZXBhcmUgJGZuX0UpIH0KICAgICAgICAnY29sbGVjdCcgeyByZXR1cm4gKFN0ZXAtQ2FDb2xsZWN0ICRmbl9FKSB9CiAgICAgICAgJ3NhZmV0eV9jb3B5JyB7IHJldHVybiAoU3RlcC1DYVNhZmV0eUNvcHkgJGZuX0UpIH0KICAgICAgICAnc3RvcCcgeyByZXR1cm4gKFN0ZXAtQ2FTdG9wICRmbl9FKSB9CiAgICAgICAgJ3Jlc3RvcmVfZGInIHsgcmV0dXJuIChTdGVwLUNhUmVzdG9yZURiICRmbl9FKSB9CiAgICAgICAgJ3Jlc3RvcmVfY29uZmlnJyB7IHJldHVybiAoU3RlcC1DYVJlc3RvcmVDb25maWcgJGZuX0UpIH0KICAgICAgICAnc3RhcnQnIHsgcmV0dXJuIChTdGVwLUNhU3RhcnQgJGZuX0UpIH0KICAgICAgICAncmVhcHBseScgeyByZXR1cm4gKFN0ZXAtQ2FSZWFwcGx5ICRmbl9FKSB9CiAgICAgICAgJ3RlbXBsYXRlcycgeyByZXR1cm4gKFN0ZXAtQ2FUZW1wbGF0ZXMgJGZuX0UpIH0KICAgICAgICAnY3JsJyB7IHJldHVybiAoU3RlcC1DYUNybCAkZm5fRSkgfQogICAgICAgICd2ZXJpZnknIHsgcmV0dXJuIChTdGVwLUNhVmVyaWZ5ICRmbl9FKSB9CiAgICB9CiAgICBTdG9wLVdpdGggJ3Vua25vd25fc3RlcCcgJ1RoaXMgc3RlcCBpcyBub3Qga25vd24uJwp9CiMgQSBzdGVwIHRoYXQgaXMgbm90IGFza2VkIGZvciBpcyBza2lwcGVkLgpmdW5jdGlvbiBUZXN0LUNhU3RlcFdhbnRlZChbc3RyaW5nXSRmbl9OYW1lLCAkZm5fRSkgewogICAgaWYgKCRmbl9OYW1lIC1lcSAncmVzdG9yZV9jb25maWcnKSB7IHJldHVybiBbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ3Jlc3RvcmVDb25maWcnKSB9CiAgICBpZiAoJGZuX05hbWUgLWVxICd0ZW1wbGF0ZXMnKSB7IHJldHVybiBbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ3Jlc3RvcmVUZW1wbGF0ZXMnKSB9CiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIGVuZGluZyAtLS0tCiMgV2hhdCByZW1haW5zIG9mIGEgcmVzdG9yZSB0aGF0IGlzIG92ZXI6IHRoZSB0YXNrJ3MgZm9sZGVyICh1bmxlc3MgYSBwZXJzb24gbmVlZHMgd2hhdCBpcyBpbiBpdCkgYW5kIHRoZSB0YXNrIGl0c2VsZi4gVGhlIHRhc2sgZ29lcyBsYXN0LAojIHNpbmNlIHJlbW92aW5nIGl0IGNhbiBlbmQgdGhpcyBwcm9jZXNzLgpmdW5jdGlvbiBDb21wbGV0ZS1DYVJlc3RvcmUoW3N0cmluZ10kZm5fT3BJZCwgW2Jvb2xdJGZuX0tlZXBGb2xkZXIpIHsKICAgIGlmICgtbm90ICRmbl9LZWVwRm9sZGVyKSB7CiAgICAgICAgJGZuX2RpciA9IEdldC1DYVdvcmtGb2xkZXIgJGZuX09wSWQKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGlyKSB7IHRyeSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fZGlyIC1SZWN1cnNlIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9IH0KICAgIH0KICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DYVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgUHV0cyB0aGUgQ0EgYmFjayBhcyBpdCB3YXMgYmVmb3JlIHRoZSByZXN0b3JlIGJlZ2FuIGFuZCBlbmRzICJmYWlsZWQiOiB0aGUgc3RhcnQgdHlwZSBhbmQsIGlmIGl0IHJhbiwgdGhlIHNlcnZpY2UuCmZ1bmN0aW9uIFN0b3AtQ2FGYWlsZWQoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fQ29kZSwgW3N0cmluZ10kZm5fTWVzc2FnZSkgewogICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgIHRyeSB7IFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSAkZm5fZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICB0cnkgeyBSZXN0b3JlLUNhU2VydmljZVJ1biAkZm5fZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICRmbl9Db2RlICRmbl9NZXNzYWdlCiAgICBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJGZhbHNlCn0KIyBUaGUgc2FmZXR5IGNvcHkgZ29lcyBiYWNrIChkYXRhYmFzZSwgYW5kIHRoZSBjb25maWd1cmF0aW9uIHdoZW4gaXQgd2FzIGNoYW5nZWQpLCB0aGUgc3RhcnQgdHlwZSBnb2VzIGJhY2ssIGFuZCBDZXJ0U3ZjIHN0YXJ0cy4KZnVuY3Rpb24gSW52b2tlLUNhUm9sbGJhY2soW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fQ2F1c2UsIFtzdHJpbmddJGZuX0NhdXNlTWVzc2FnZSkgewogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgKEdldC1Qcm9wICRmbl9lICdyb2xsYmFjaycpKSB7CiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9lICdyb2xsYmFjaycgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjYXVzZSA9ICRmbl9DYXVzZTsgbWVzc2FnZSA9ICRmbl9DYXVzZU1lc3NhZ2U7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9CiAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgJGZuX2RpciA9IEdldC1DYVdvcmtGb2xkZXIgJGZuX09wSWQKICAgIGlmICgtbm90IFtib29sXShHZXQtUHJvcCAkZm5fZSAnaGFzU2FmZXR5JykpIHsKICAgICAgICAjIG5vdGhpbmcgd2FzIGNvcGllZCBiZWZvcmUgdGhlIGNoYW5nZSAodGhlIGxpdmUgZGF0YWJhc2UgZGlkIG5vdCBvcGVuKTogdGhlIENBIGlzIGxlZnQgYXMgaXQgaXMgYW5kIGEgcGVyc29uIGlzIHRvbGQKICAgICAgICB0cnkgeyBSZXN0b3JlLUNhU2VydmljZU1vZGUgJGZuX2U7IFJlc3RvcmUtQ2FTZXJ2aWNlUnVuICRmbl9lIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICdyb2xsYmFja19pbXBvc3NpYmxlJyAnVGhlIHJlc3RvcmUgZmFpbGVkIGFuZCB0aGVyZSB3YXMgbm8gc2FmZXR5IGNvcHkgdG8gZ28gYmFjayB0by4nCiAgICAgICAgQ29tcGxldGUtQ2FSZXN0b3JlICRmbl9PcElkICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICB0cnkgewogICAgICAgIFN0b3AtQ2FTZXJ2aWNlCiAgICAgICAgJG51bGwgPSBSZXN0b3JlLUNBUm9sZVNlcnZpY2UgLVBhdGggKEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9kaXIgJ3NhZmV0eScpICdjYScpIC1EYXRhYmFzZU9ubHkgLUZvcmNlCiAgICAgICAgaWYgKFtib29sXShHZXQtUHJvcCAkZm5fZSAnY29uZmlnUmVzdG9yZWQnKSAtb3IgW2Jvb2xdKEdldC1Qcm9wICRmbl9lICdyZXN0b3JlQ29uZmlnJykpIHsKICAgICAgICAgICAgJGZuX2NmZyA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9kaXIgJ3NhZmV0eScpICdjb25maWcucmVnJwogICAgICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fY2ZnKSB7IGlmICgtbm90IChJbXBvcnQtQ2FDb25maWcgJGZuX2NmZykpIHsgU3RvcC1XaXRoICdyb2xsYmFja19mYWlsZWQnICdUaGUgQ0EgY29uZmlndXJhdGlvbiBjb3VsZCBub3QgYmUgcHV0IGJhY2suJyB9IH0KICAgICAgICB9CiAgICAgICAgUmVzdG9yZS1DYVNlcnZpY2VNb2RlICRmbl9lCiAgICAgICAgUmVzdG9yZS1DYVNlcnZpY2VSdW4gJGZuX2UKICAgICAgICAkZm5fd2FzID0gR2V0LVByb3AgJGZuX2UgJ3dhc1J1bm5pbmcnCiAgICAgICAgaWYgKCgkbnVsbCAtZXEgJGZuX3dhcyAtb3IgW2Jvb2xdJGZuX3dhcykgLWFuZCAtbm90IChUZXN0LUNhU2VydmljZVJ1bm5pbmcpKSB7IFN0b3AtV2l0aCAncm9sbGJhY2tfZmFpbGVkJyAnQ2VydGlmaWNhdGUgU2VydmljZXMgZGlkIG5vdCBzdGFydCBhZnRlciB0aGUgcm9sbGJhY2suJyB9CiAgICB9IGNhdGNoIHsKICAgICAgICAkZm5feCA9IEdldC1DYUVycm9yUGFydHMgJF8KICAgICAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICdyb2xsYmFja19mYWlsZWQnICgnVGhlIHJlc3RvcmUgZmFpbGVkIGFuZCBzbyBkaWQgZ29pbmcgYmFjazogJyArICRmbl94Lm1lc3NhZ2UgKyAnIFRoZSBzYWZldHkgY29weSBpcyBpbiAnICsgJGZuX2RpciArICcuJykKICAgICAgICBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJHRydWUKICAgICAgICByZXR1cm4KICAgIH0KICAgIENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ3JvbGxlZF9iYWNrJyAkZm5fQ2F1c2UgJGZuX0NhdXNlTWVzc2FnZQogICAgQ29tcGxldGUtQ2FSZXN0b3JlICRmbl9PcElkICRmYWxzZQp9CgojIC0tLS0gdGhlIHJ1biAtLS0tCmZ1bmN0aW9uIEludm9rZS1DYVJlc3RvcmVNYWluKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DYVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfTsgcmV0dXJuIH0KICAgICRmbl9zdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICBpZiAoLW5vdCAoVGVzdC1DYVN0YXRlT3BlbiAkZm5fc3RhdGUpKSB7IHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DYVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfTsgcmV0dXJuIH0KICAgICRmbl9maXJzdCA9IEdldC1DYUZpcnN0T3BlblN0ZXAgJGZuX2UKICAgICRmbl9yZXN1bWVkID0gKCRmbl9zdGF0ZSAtbmUgJ3N0YXJ0aW5nJykKICAgIGlmICgkZm5fcmVzdW1lZCkgewogICAgICAgICMgdGhlIHJ1bm5lciBvciB0aGUgY29tcHV0ZXIgc3RvcHBlZCBpbiB0aGUgbWlkZGxlOiB3aGF0IHRoZSBmaXJzdCBzdGVwIHRoYXQgaXMgbm90IGRvbmUgc2F5cyB0byBkbwogICAgICAgICRmbl9teCA9IExvY2stQ2EKICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnaW50ZXJydXB0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnaW50ZXJydXB0ZWRCZWZvcmUnICRmbl9maXJzdAogICAgICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICAgICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX2UgJ3JvbGxiYWNrJykpIHsgSW52b2tlLUNhUm9sbGJhY2sgJGZuX09wSWQgKFtzdHJpbmddJGZuX2Uucm9sbGJhY2suY2F1c2UpIChbc3RyaW5nXSRmbl9lLnJvbGxiYWNrLm1lc3NhZ2UpOyByZXR1cm4gfQogICAgICAgIGlmICgkZm5fZmlyc3QgLWVxICcnKSB7IENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ3N1Y2NlZWRlZCcgJycgJyc7IENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2U7IHJldHVybiB9CiAgICAgICAgaWYgKCRmbl9maXJzdCAtZXEgJ3ByZXBhcmUnKSB7IFN0b3AtQ2FGYWlsZWQgJGZuX09wSWQgJ2ludGVycnVwdGVkJyAnVGhlIHJlc3RvcmUgd2FzIGludGVycnVwdGVkIGJlZm9yZSBhbnl0aGluZyB3YXMgY2hhbmdlZC4nOyByZXR1cm4gfQogICAgICAgIGlmICgkZm5fZmlyc3QgLWVxICdzdG9wJykgeyBTdG9wLUNhRmFpbGVkICRmbl9PcElkICdpbnRlcnJ1cHRlZCcgJ1RoZSByZXN0b3JlIHdhcyBpbnRlcnJ1cHRlZCB3aGlsZSBDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyB3YXMgYmVpbmcgc3RvcHBlZC4gSXQgd2FzIHN0YXJ0ZWQgYWdhaW4uJzsgcmV0dXJuIH0KICAgICAgICBpZiAoJGZuX2ZpcnN0IC1lcSAncmVzdG9yZV9kYicgLW9yICRmbl9maXJzdCAtZXEgJ3Jlc3RvcmVfY29uZmlnJykgeyBJbnZva2UtQ2FSb2xsYmFjayAkZm5fT3BJZCAnaW50ZXJydXB0ZWQnICdUaGUgcmVzdG9yZSB3YXMgaW50ZXJydXB0ZWQgd2hpbGUgdGhlIENBIHdhcyBzdG9wcGVkLiBUaGUgQ0Egd2FzIHB1dCBiYWNrIGFzIGl0IHdhcy4nOyByZXR1cm4gfQogICAgfQogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3J1bm5pbmcnCiAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9CiAgICAkZm5faW5jb21wbGV0ZSA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX25hbWUgaW4gQChHZXQtQ2FTdGVwTmFtZXMpKSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICAkZm5fc3RlcFN0YXRlID0gJycKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9lLnN0ZXBzKSkgeyBpZiAoW3N0cmluZ10kZm5fcy5uYW1lIC1lcSAkZm5fbmFtZSkgeyAkZm5fc3RlcFN0YXRlID0gW3N0cmluZ10kZm5fcy5zdGF0ZSB9IH0KICAgICAgICBpZiAoJGZuX3N0ZXBTdGF0ZSAtZXEgJ2RvbmUnIC1vciAkZm5fc3RlcFN0YXRlIC1lcSAnc2tpcHBlZCcpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90IChUZXN0LUNhU3RlcFdhbnRlZCAkZm5fbmFtZSAkZm5fZSkpIHsgU2F2ZS1DYVN0ZXAgJGZuX09wSWQgJGZuX25hbWUgJ3NraXBwZWQnICdOb3QgYXNrZWQgZm9yLic7IGNvbnRpbnVlIH0KICAgICAgICBTYXZlLUNhU3RlcCAkZm5fT3BJZCAkZm5fbmFtZSAncnVubmluZycgJycKICAgICAgICAkZm5fbm90ZSA9ICcnCiAgICAgICAgJGZuX2ZhaWxlZCA9ICRudWxsCiAgICAgICAgZm9yICgkZm5fdHJ5ID0gMTsgJGZuX3RyeSAtbGUgMzsgJGZuX3RyeSsrKSB7CiAgICAgICAgICAgICRmbl9mYWlsZWQgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZm5fbm90ZSA9IFtzdHJpbmddKEludm9rZS1DYVN0ZXBOYW1lZCAkZm5fbmFtZSAkZm5fZSk7IGJyZWFrIH0gY2F0Y2ggeyAkZm5fZmFpbGVkID0gR2V0LUNhRXJyb3JQYXJ0cyAkXyB9CiAgICAgICAgICAgICMgYSBzdGVwIHRoYXQgb25seSByZWFkcyBvciByZXBlYXRzIHNhZmVseSBpcyB0cmllZCBhZ2FpbjsgdGhlIG90aGVycyBhcmUgbm90CiAgICAgICAgICAgIGlmICgkZm5fbmFtZSAtbmUgJ2NybCcgLWFuZCAkZm5fbmFtZSAtbmUgJ3ZlcmlmeScgLWFuZCAkZm5fbmFtZSAtbmUgJ3N0YXJ0JykgeyBicmVhayB9CiAgICAgICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDEwCiAgICAgICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2ZhaWxlZCkgeyBTYXZlLUNhU3RlcCAkZm5fT3BJZCAkZm5fbmFtZSAnZG9uZScgJGZuX25vdGU7IGNvbnRpbnVlIH0KICAgICAgICBTYXZlLUNhU3RlcCAkZm5fT3BJZCAkZm5fbmFtZSAnZmFpbGVkJyAkZm5fZmFpbGVkLm1lc3NhZ2UKICAgICAgICBzd2l0Y2ggKCRmbl9uYW1lKSB7CiAgICAgICAgICAgIHsgJF8gLWVxICdwcmVwYXJlJyAtb3IgJF8gLWVxICdjb2xsZWN0JyAtb3IgJF8gLWVxICdzYWZldHlfY29weScgLW9yICRfIC1lcSAnc3RvcCcgfSB7IFN0b3AtQ2FGYWlsZWQgJGZuX09wSWQgJGZuX2ZhaWxlZC5jb2RlICRmbl9mYWlsZWQubWVzc2FnZTsgcmV0dXJuIH0KICAgICAgICAgICAgeyAkXyAtZXEgJ3Jlc3RvcmVfZGInIC1vciAkXyAtZXEgJ3Jlc3RvcmVfY29uZmlnJyAtb3IgJF8gLWVxICdzdGFydCcgfSB7IEludm9rZS1DYVJvbGxiYWNrICRmbl9PcElkICRmbl9mYWlsZWQuY29kZSAkZm5fZmFpbGVkLm1lc3NhZ2U7IHJldHVybiB9CiAgICAgICAgICAgIGRlZmF1bHQgeyAkZm5faW5jb21wbGV0ZSA9ICR0cnVlIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgdHJ5IHsgUmVzdG9yZS1DYVNlcnZpY2VNb2RlICRmbl9lIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIGlmICgkZm5faW5jb21wbGV0ZSkgewogICAgICAgIENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ2ZhaWxlZCcgJ2luY29tcGxldGUnICdUaGUgZGF0YWJhc2UgaXMgcmVzdG9yZWQgYW5kIENlcnRpZmljYXRlIFNlcnZpY2VzIHJ1bnMsIGJ1dCBhIGxhdGVyIHN0ZXAgZGlkIG5vdCBmaW5pc2g7IHRoZSBzdGVwcyBzYXkgd2hpY2guJwogICAgICAgIENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2UKICAgICAgICByZXR1cm4KICAgIH0KICAgIENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ3N1Y2NlZWRlZCcgJycgJycKICAgIENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2UKfQojIFRoZSBydW5uZXIncyB3aG9sZSBydW4uIE9ubHkgb25lIHJ1bm5lciB3b3JrcyBhdCBhIHRpbWUgb24gYSBjb21wdXRlci4KZnVuY3Rpb24gSW52b2tlLUNhUmVzdG9yZVJ1bm5lcihbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tQ0EtUnVubmVyJwogICAgJGZuX2dvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGZuX2dvdCA9ICRmbl9teC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsgJGZuX214LkRpc3Bvc2UoKTsgcmV0dXJuIH0KICAgIHRyeSB7IEludm9rZS1DYVJlc3RvcmVNYWluICRmbl9PcElkIH0gZmluYWxseSB7CiAgICAgICAgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICB9Cn0KCiMgVGhlIHRhc2sncyBjb21tYW5kIHNldHMgJENhT3BJZCBiZWZvcmUgdGhpcyBmaWxlIHJ1bnMuCkludm9rZS1DYVJlc3RvcmVSdW5uZXIgJENhT3BJZAo='))
$CaRunSha = '742634173041953bbc0cc188341fd39364e123cb9674ef336fc8ced32d130f1f'

# @runner
try {
    $data = Invoke-CaRestoreStart $p $CaRunText $CaRunSha
    Write-Result $true $data $null $null
} catch {
    Stop-ForCaError $_ @()
}
