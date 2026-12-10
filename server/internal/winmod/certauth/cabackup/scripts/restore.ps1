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

$CaRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKZnVuY3Rpb24gU3RvcC1XaXRoKCRjb2RlLCAkbWVzc2FnZSkgeyB0aHJvdyAoJ0VBU1lSTU0tU1RPUCAnICsgJGNvZGUgKyAnOiAnICsgJG1lc3NhZ2UpIH0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4gKEFEUi0wMTAxLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCk6IHdoYXQgYSBtb2R1bGUgbmVlZHMgdG8gcnVuIHNvbWV0aGluZyBvbiBhIGNvbXB1dGVyIHRoYXQgc3Vydml2ZXMgdGhlIGFnZW50LCB0aGUKIyBzZXJ2ZXIgYW5kIGEgcmVzdGFydC4gQSBqb3VybmFsIGluIHRoZSByZWdpc3RyeSAob25lIEpTT04gdmFsdWUgcGVyIGVudHJ5LCB3cml0dGVuIGFuZCBmbHVzaGVkIHVuZGVyIGEgbWFjaGluZS13aWRlIG11dGV4KSwgYQojIHByb3RlY3RlZCBmb2xkZXIgZm9yIHRoZSBmaWxlcyBhIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBydW5zLCBhbmQgdGhhdCB0YXNrLiBFYWNoIGhlbHBlciB0YWtlcyBhIFJPT1QgbmFtZTogSHlwZXJWICh0aGUgSHlwZXItVgojIHJ1bm5lciksIENoYW5nZSAoa2VlcC1vci1yZXZlcnQgb2YgYSBjaGFuZ2UsIGNoYW5nZS50eHQpIG9yIENBIChhbiBBRCBDUyByZXN0b3JlKS4gVGhlIHJvb3QgbmFtZXMgdGhlIHJlZ2lzdHJ5IGtleQojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cPFJvb3Q+IGFuZCB0aGUgZm9sZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cPFJvb3Q+LgojCiMgVGhlIG1vZHVsZSB0aGF0IGluY2x1ZGVzIHRoaXMgZmlsZSBwcm92aWRlcyBTdG9wLVdpdGggKGl0IGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCkuIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkIChob3N0cnVuL3ByZWZpeC5weSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKZnVuY3Rpb24gR2V0LVByb3AoJGZuX28sICRmbl9uYW1lKSB7CiAgICBpZiAoJG51bGwgLW5lICRmbl9vIC1hbmQgJG51bGwgLW5lICRmbl9vLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKSB7IHJldHVybiAkZm5fby4kZm5fbmFtZSB9CiAgICByZXR1cm4gJG51bGwKfQoKZnVuY3Rpb24gR2V0LU5vd1RleHQgewogICAgcmV0dXJuIFtkYXRldGltZV06OlV0Y05vdy5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQojIEEgdGltZSBmcm9tIHRoZSBqb3VybmFsICh0ZXh0LCBvciBhIGRhdGUgd2hlbiBQb3dlclNoZWxsIDcgYWxyZWFkeSBtYWRlIG9uZSkgYXMgVVRDLCBvciAkbnVsbCBmb3Igbm90aGluZy4KZnVuY3Rpb24gQ29udmVydFRvLVV0Y1RpbWUoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YgLW9yIFtzdHJpbmddJGZuX3YgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBpZiAoJGZuX3YgLWlzIFtkYXRldGltZV0pIHsgcmV0dXJuICRmbl92LlRvVW5pdmVyc2FsVGltZSgpIH0KICAgICRmbl9zdHlsZXMgPSBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbAogICAgcmV0dXJuIFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX3YsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsICRmbl9zdHlsZXMpCn0KZnVuY3Rpb24gQ29udmVydFRvLVRpbWVUZXh0KCRmbl92KSB7CiAgICAkZm5fdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl92CiAgICBpZiAoJG51bGwgLWVxICRmbl90KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX3QuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3MuZmZmWicsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUpCn0KZnVuY3Rpb24gR2V0LUhvc3RCb290VGltZSB7CiAgICAkZm5fb3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl9vcy5MYXN0Qm9vdFVwVGltZSkuVG9Vbml2ZXJzYWxUaW1lKCkKfQojIFNldHMgYSBwcm9wZXJ0eSwgYWRkaW5nIGl0IHRvIGFuIG9iamVjdCByZWFkIGZyb20gSlNPTiB0aGF0IGRvZXMgbm90IGhhdmUgaXQgeWV0ICh0aGUgc2NoZW1hIG9ubHkgZXZlciBncm93cykuCmZ1bmN0aW9uIFNldC1Qcm9wKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lLCAkZm5fVmFsdWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fTmFtZV0pIHsgJGZuX28uJGZuX05hbWUgPSAkZm5fVmFsdWUgfSBlbHNlIHsgQWRkLU1lbWJlciAtSW5wdXRPYmplY3QgJGZuX28gLU5vdGVQcm9wZXJ0eU5hbWUgJGZuX05hbWUgLU5vdGVQcm9wZXJ0eVZhbHVlICRmbl9WYWx1ZSAtRm9yY2UgfQp9CiMgQSBmaWVsZCBvZiBhbiBvYmplY3Qgb3Igb2YgYSBoYXNodGFibGUgKEdldC1Qcm9wIHJlYWRzIGFuIG9iamVjdCdzIHByb3BlcnRpZXMgb25seSkuCmZ1bmN0aW9uIEdldC1GaWVsZCgkZm5fbywgW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9vIC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fby5Db250YWlucygkZm5fTmFtZSkpIHsgcmV0dXJuICRmbl9vWyRmbl9OYW1lXSB9CiAgICAgICAgcmV0dXJuICRudWxsCiAgICB9CiAgICByZXR1cm4gKEdldC1Qcm9wICRmbl9vICRmbl9OYW1lKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1TZWNvbmRzTGltaXQoJGZuX3YsIFtpbnRdJGZuX0RlZmF1bHQpIHsKICAgICRmbl9uID0gMAogICAgaWYgKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl92LCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1ndCAwKSB7IHJldHVybiAkZm5fbiB9CiAgICByZXR1cm4gJGZuX0RlZmF1bHQKfQoKIyAtLS0tIHRoZSByZWdpc3RyeTogb25lIGtleSBwZXIgb3BlcmF0aW9uLCBvbmUgSlNPTiB2YWx1ZSBpbiBpdCAoYWxsIG9yIG5vdGhpbmcpIC0tLS0KIyBUaGUgd29yZHMgYSByZWZ1c2FsIHVzZXMgZm9yIGEgcm9vdC4KZnVuY3Rpb24gR2V0LUhvc3RSdW5MYWJlbChbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnSHlwZXItVicgfQogICAgaWYgKCRmbl9Sb290IC1lcSAnQ2hhbmdlJykgeyByZXR1cm4gJ2NoYW5nZScgfQogICAgcmV0dXJuICRmbl9Sb290Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5CYXNlIHsKICAgIHJldHVybiBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKfQojIFRoZSByb290IGtleSBpcyBtYWRlIHdpdGggYW4gYWNjZXNzIGxpc3Qgb2YgU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5LCBzbyBhIHVzZXIgY2Fubm90IHdyaXRlIGEgam91cm5hbCBlbnRyeSBvciBhIGhvbGQuCmZ1bmN0aW9uIEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmdbXV0kZm5fU3VicykgewogICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgewogICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkdHJ1ZSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9ycyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuUmVnaXN0cnlTZWN1cml0eQogICAgICAgICAgICAgICAgJGZuX3JzLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlBBSShBO0NJO0tBOzs7U1kpKEE7Q0k7S0E7OztCQSknKQogICAgICAgICAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLkNyZWF0ZVN1YktleSgkZm5fcGF0aCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleVBlcm1pc3Npb25DaGVja106OlJlYWRXcml0ZVN1YlRyZWUsICRmbl9ycykKICAgICAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1N1YnMpKSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX3MpOyAkZm5fay5DbG9zZSgpIH0KICAgICAgICAkZm5fa2V5LkNsb3NlKCkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIE9wZW4tSG9zdFJ1bktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgewogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICAgICBpZiAoJGZuX1N1YiAtbmUgJycpIHsgJGZuX3BhdGggPSAkZm5fcGF0aCArICdcJyArICRmbl9TdWIgfQogICAgICAgIHJldHVybiAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkZm5fV3JpdGUpCiAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBUZXN0LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9rLkNsb3NlKCkKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIE5ldy1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX1N1Yik7ICRmbl9rLkNsb3NlKCkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rZXkgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJycgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgeyByZXR1cm4gfQogICAgdHJ5IHsgJGZuX2tleS5EZWxldGVTdWJLZXlUcmVlKCRmbl9TdWIsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blN1YktleU5hbWVzKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuIEAoKSB9CiAgICB0cnkgeyByZXR1cm4gQCgkZm5fay5HZXRTdWJLZXlOYW1lcygpKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuICRudWxsIH0KICAgIHRyeSB7IHJldHVybiAkZm5fay5HZXRWYWx1ZSgkZm5fTmFtZSkgfSBmaW5hbGx5IHsgJGZuX2suQ2xvc2UoKSB9Cn0KIyBBIHZhbHVlIGlzIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdG8gZGlzayBiZWZvcmUgYW55dGhpbmcgZWxzZSBnb2VzIG9uLgpmdW5jdGlvbiBTZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIGlzIG5vdCB0aGVyZS4nKSB9CiAgICB0cnkgewogICAgICAgICRmbl9rLlNldFZhbHVlKCRmbl9OYW1lLCAkZm5fVGV4dCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZhbHVlS2luZF06OlN0cmluZykKICAgICAgICAkZm5fay5GbHVzaCgpCiAgICB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZWFkLUhvc3RSdW5Kc29uKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX3QgPSBHZXQtSG9zdFJ1blZhbHVlICRmbl9Sb290ICRmbl9TdWIgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QgLW9yIFtzdHJpbmddJGZuX3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRmbl90KSkKfQojIFRoZSB3aG9sZSBrZXkgb2YgYSByb290LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsgJGZuX2Jhc2UuRGVsZXRlU3ViS2V5VHJlZSgnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KCiMgLS0tLSB0aGUgbXV0ZXhlcyAoU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5KSAtLS0tCmZ1bmN0aW9uIE5ldy1OYW1lZE11dGV4KFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9jcmVhdGVkID0gJGZhbHNlCiAgICB0cnkgewogICAgICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4U2VjdXJpdHkKICAgICAgICBmb3JlYWNoICgkZm5fc2lkIGluIEAoJ1MtMS01LTE4JywgJ1MtMS01LTMyLTU0NCcpKSB7CiAgICAgICAgICAgICRmbl93aG8gPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyICRmbl9zaWQKICAgICAgICAgICAgJGZuX3J1bGUgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4QWNjZXNzUnVsZSAoJGZuX3dobywgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4UmlnaHRzXTo6RnVsbENvbnRyb2wsIFtTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5BY2Nlc3NDb250cm9sVHlwZV06OkFsbG93KQogICAgICAgICAgICAkZm5fc2VjLkFkZEFjY2Vzc1J1bGUoJGZuX3J1bGUpCiAgICAgICAgfQogICAgICAgIHJldHVybiAoTmV3LU9iamVjdCBTeXN0ZW0uVGhyZWFkaW5nLk11dGV4KCRmYWxzZSwgJGZuX05hbWUsIFtyZWZdJGZuX2NyZWF0ZWQsICRmbl9zZWMpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSkpCiAgICB9Cn0KIyBUaGUgam91cm5hbCdzIG11dGV4OiBHbG9iYWxcRWFzeVJNTS1IeXBlclYtSm91cm5hbCwgR2xvYmFsXEVhc3lSTU0tQ2hhbmdlLCBHbG9iYWxcRWFzeVJNTS1DQS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5NdXRleE5hbWUoW3N0cmluZ10kZm5fUm9vdCkgewogICAgaWYgKCRmbl9Sb290IC1lcSAnSHlwZXJWJykgeyByZXR1cm4gJ0dsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsJyB9CiAgICByZXR1cm4gKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QpCn0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1Ib3N0UnVuIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stSG9zdFJ1bihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoR2V0LUhvc3RSdW5NdXRleE5hbWUgJGZuX1Jvb3QpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMzAwMDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsKICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBvbiB0aGlzIGNvbXB1dGVyIGlzIGJ1c3kuIFRyeSBhZ2Fpbi4nKQogICAgfQogICAgcmV0dXJuICRmbl9teAp9CmZ1bmN0aW9uIFVubG9jay1Ib3N0UnVuKCRmbl9NeCkgewogICAgdHJ5IHsgJGZuX014LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRmbl9NeC5EaXNwb3NlKCkKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJvb3QncyBydW5uZXIgbXV0ZXg6IHRoZSBtdXRleCBpcyBhc2tlZCBmb3IsIGFuZCB0YWtlbiBvbmx5IGlmIG5vYm9keSBoYXMgaXQuCmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blJ1bm5pbmcoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX214ID0gTmV3LU5hbWVkTXV0ZXggKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QgKyAnLVJ1bm5lcicpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKCRmbl9nb3QpIHsgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgJGZuX214LkRpc3Bvc2UoKQogICAgcmV0dXJuICgtbm90ICRmbl9nb3QpCn0KCiMgLS0tLSB0aGUgZm9sZGVyIGFuZCBmaWxlcyBvZiBhIHJvb3QsIGFuZCB0aGUgc2NoZWR1bGVkIHRhc2sgdGhhdCBydW5zIHRoZW0gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtU2hhMjU2VGV4dChbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgIHRyeSB7IHJldHVybiAoW0JpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRmbl9zaGEuQ29tcHV0ZUhhc2goW1N5c3RlbS5UZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRCeXRlcygkZm5fVGV4dCkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSkgfSBmaW5hbGx5IHsgJGZuX3NoYS5EaXNwb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuRm9sZGVyKFtzdHJpbmddJGZuX1Jvb3QpIHsgcmV0dXJuIChKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpKSAoJ0Vhc3lSTU1cJyArICRmbl9Sb290KSkgfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkFjbFRleHQgeyByZXR1cm4gJ0Q6UChBO09JQ0k7RkE7OztTWSkoQTtPSUNJO0ZBOzs7QkEpJyB9CiMgJ29rJywgJ21pc3NpbmcnLCBvciAnYWNsJyAoYW4gb3duZXIgb3RoZXIgdGhhbiBTWVNURU0gb3IgQWRtaW5pc3RyYXRvcnMsIG9yIGFueSBvdGhlciBhY2Nlc3MgbGlzdDogbmV2ZXIgcmVwYWlyZWQgYnkgaXRzZWxmKS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZiAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJ21pc3NpbmcnIH0KICAgICRmbl9hY2wgPSBHZXQtQWNsIC1MaXRlcmFsUGF0aCAkZm5fZgogICAgJGZuX293bmVyID0gJGZuX2FjbC5HZXRPd25lcihbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZQogICAgaWYgKCRmbl9vd25lciAtbmUgJ1MtMS01LTE4JyAtYW5kICRmbl9vd25lciAtbmUgJ1MtMS01LTMyLTU0NCcpIHsgcmV0dXJuICdhY2wnIH0KICAgICMgV2luZG93cyBhZGRzIHRoZSBhdXRvLWluaGVyaXRlZCBmbGFnIChBSSkgd2hlbmV2ZXIgYW4gYWRtaW5pc3RyYXRvciBlZGl0cyBhIHByb3RlY3RlZCBsaXN0OyB3aG8gaGFzIGFjY2VzcyBkb2VzIG5vdCBjaGFuZ2UKICAgIGlmICgoJGZuX2FjbC5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnQWNjZXNzJykgLXJlcGxhY2UgJ15EOlBBSScsICdEOlAnKSAtbmUgKEdldC1Ib3N0UnVuQWNsVGV4dCkpIHsgcmV0dXJuICdhY2wnIH0KICAgIHJldHVybiAnb2snCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX2YgPSBHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdAogICAgJGZuX3BhcmVudCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhcmVudCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX3BhcmVudCB9CiAgICAkZm5fc2VjID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5EaXJlY3RvcnlTZWN1cml0eQogICAgJGZuX3NlYy5TZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgoR2V0LUhvc3RSdW5BY2xUZXh0KSkKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2YsICRmbl9zZWMpCn0KZnVuY3Rpb24gV3JpdGUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpICRmbl9OYW1lCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRmbl9ub3cgPSBHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX3BhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpCiAgICAgICAgaWYgKCRmbl9ub3cgLWVxICRmbl9TaGEpIHsgcmV0dXJuIH0KICAgIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06OldyaXRlQWxsVGV4dCgkZm5fcGF0aCwgJGZuX1RleHQsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKfQojIEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgdGhlIHJvb3QncyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSAoYSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHksIGFuZAojICVQcm9ncmFtRmlsZXMlXEVhc3lSTU0gd2hlbiB0aGF0IGlzIHRoZW4gZW1wdHkpLiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5GaWxlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaXIgPSAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpLlRyaW1FbmQoJ1wnKQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSAtb3IgKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9kaXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9mdWxsLCAkZmFsc2UpCiAgICAgICAgICAgICMgdGhlIGZvbGRlciBhYm92ZSBpdCwgbWFkZSBmb3IgdGhlIHJ1bm5lciwgZ29lcyB0b28gd2hlbiBub3RoaW5nIGVsc2UgKHRoZSBhZ2VudCdzIGZpbGVzKSBpcyBpbiBpdAogICAgICAgICAgICAkZm5fdXAgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2Z1bGwKICAgICAgICAgICAgdHJ5IHsgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3VwIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX3VwLCAkZmFsc2UpIH0gfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICByZXR1cm4gJHRydWUKICAgICAgICB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2l0ZW0uUFNJc0NvbnRhaW5lcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX2Z1bGwpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uOiBhIGZpeGVkIHRleHQsIHdyaXR0ZW4gaGVyZSBhbmQgbm93aGVyZSBlbHNlLiBCZWZvcmUgaXQgcnVucyB0aGUgZmlsZSBpdCBjaGVja3MgdGhlIGZvbGRlcidzIG93bmVyIGFuZAojIGFjY2VzcyBsaXN0IGFuZCB0aGUgZmlsZSdzIFNIQS0yNTYsIHJlYWRpbmcgdGhlIGJ5dGVzIG9uY2UgYW5kIHJ1bm5pbmcgdGhvc2UgYnl0ZXM7IGl0IGVuZHMgd2l0aCBleGl0IGNvZGUgOSBvbiBhbnkgZGlmZmVyZW5jZS4KIyBQcmVmaXggaXMgUG93ZXJTaGVsbCB0ZXh0IHRoYXQgc2V0cyB2YXJpYWJsZXMgZm9yIHRoZSBydW5uZXIgZmlyc3QgKGEgd29yayB0YXNrIG5hbWVzIGl0cyBvcGVyYXRpb24gYW5kIHN0ZXApOyBTaGFWYXIgaXMgdGhlIG5hbWUKIyBvZiB0aGUgdmFyaWFibGUgdGhlIGNvbW1hbmQgc2V0cyB0byB0aGUgcnVubmVyJ3MgU0hBLTI1NiAoSHZSdW5TaGEgZm9yIEh5cGVyLVYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9GaWxlTmFtZSwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgsIFtzdHJpbmddJGZuX1NoYVZhcikgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggJGZuX0ZvbGRlciAkZm5fRmlsZU5hbWUKICAgICMgV3JpdHRlbiB3aXRoIH4gZm9yIHRoZSBkb2xsYXIgc2lnbjogZ2VuLnNoIHJlbmFtZXMgZXZlcnkgZG9sbGFyLW5hbWUgb2YgdGhpcyBmaWxlLCBzdHJpbmdzIGluY2x1ZGVkLgogICAgJGZuX3QgPSAne1BSRUZJWH1+e1ZBUn09Jyd7U0hBfScnO35mPScne0ZJTEV9Jyc7fmE9R2V0LUFjbCAtTGl0ZXJhbFBhdGggKFNwbGl0LVBhdGggLUxpdGVyYWxQYXRoIH5mKTsnCiAgICAkZm5fdCArPSAnfm89fmEuR2V0T3duZXIoW1NlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZTtpZih+byAtbmUgJydTLTEtNS0xOCcnIC1hbmQgfm8gLW5lICcnUy0xLTUtMzItNTQ0Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ2lmKCh+YS5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnJ0FjY2VzcycnKSAtcmVwbGFjZSAnJ15EOlBBSScnLCcnRDpQJycpIC1uZSAnJ3tBQ0x9Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ35iPVtJTy5GaWxlXTo6UmVhZEFsbEJ5dGVzKH5mKTt+aD1bQml0Q29udmVydGVyXTo6VG9TdHJpbmcoW1NlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKS5Db21wdXRlSGFzaCh+YikpLlJlcGxhY2UoJyctJycsJycnJykuVG9Mb3dlcigpOycKICAgICRmbl90ICs9ICdpZih+aCAtbmUgJyd7U0hBfScnKXtleGl0IDl9Oy4gKFtzY3JpcHRibG9ja106OkNyZWF0ZShbVGV4dC5FbmNvZGluZ106OlVURjguR2V0U3RyaW5nKH5iKSkpJwogICAgcmV0dXJuICRmbl90LlJlcGxhY2UoJ3tQUkVGSVh9JywgJGZuX1ByZWZpeCkuUmVwbGFjZSgne1ZBUn0nLCAkZm5fU2hhVmFyKS5SZXBsYWNlKCd7U0hBfScsICRmbl9TaGEpLlJlcGxhY2UoJ3tGSUxFfScsICRmbl9maWxlKS5SZXBsYWNlKCd7QUNMfScsIChHZXQtSG9zdFJ1bkFjbFRleHQpKS5SZXBsYWNlKCd+JywgW3N0cmluZ11bY2hhcl0zNikKfQpmdW5jdGlvbiBHZXQtVGFza0FyZ3VtZW50cyhbc3RyaW5nXSRmbl9Db21tYW5kKSB7CiAgICByZXR1cm4gKCctTm9Qcm9maWxlIC1Ob25JbnRlcmFjdGl2ZSAtRXhlY3V0aW9uUG9saWN5IEJ5cGFzcyAtQ29tbWFuZCAiJyArICRmbl9Db21tYW5kICsgJyInKQp9CmZ1bmN0aW9uIEdldC1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KIyAkZm5fVHJpZ2dlcnMgaXMgYSBsaXN0IG9mIHRyaWdnZXJzIChub25lOiB0aGUgdGFzayBydW5zIG9ubHkgd2hlbiBzdGFydGVkKTsgJGZuX1doZW5BdmFpbGFibGUgcnVucyBhIG1pc3NlZCBzdGFydCBhcyBzb29uIGFzIGl0IGNhbi4KZnVuY3Rpb24gUmVnaXN0ZXItSG9zdFJ1blRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgJGZuX1RyaWdnZXJzLCBbYm9vbF0kZm5fV2hlbkF2YWlsYWJsZSkgewogICAgJGZuX3Rhc2tBcmdzID0gR2V0LVRhc2tBcmd1bWVudHMgJGZuX0NvbW1hbmQKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlIC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSAtYW5kIFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMgLWNlcSAkZm5fdGFza0FyZ3MpIHsgcmV0dXJuIH0KICAgICRmbl9leGUgPSBKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ1dpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAkZm5fYWN0aW9uID0gTmV3LVNjaGVkdWxlZFRhc2tBY3Rpb24gLUV4ZWN1dGUgJGZuX2V4ZSAtQXJndW1lbnQgJGZuX3Rhc2tBcmdzCiAgICAkZm5fcHJpbmNpcGFsID0gTmV3LVNjaGVkdWxlZFRhc2tQcmluY2lwYWwgLVVzZXJJZCAnUy0xLTUtMTgnIC1Mb2dvblR5cGUgU2VydmljZUFjY291bnQgLVJ1bkxldmVsIEhpZ2hlc3QKICAgICRmbl9zZXR0aW5ncyA9IE5ldy1TY2hlZHVsZWRUYXNrU2V0dGluZ3NTZXQgLU11bHRpcGxlSW5zdGFuY2VzIElnbm9yZU5ldyAtRXhlY3V0aW9uVGltZUxpbWl0IChbVGltZVNwYW5dOjpaZXJvKSAtQWxsb3dTdGFydElmT25CYXR0ZXJpZXMgLURvbnRTdG9wSWZHb2luZ09uQmF0dGVyaWVzCiAgICBpZiAoJGZuX1doZW5BdmFpbGFibGUpIHsgJGZuX3NldHRpbmdzLlN0YXJ0V2hlbkF2YWlsYWJsZSA9ICR0cnVlIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX1RyaWdnZXJzIC1hbmQgQCgkZm5fVHJpZ2dlcnMpLkNvdW50IC1ndCAwKSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLVRyaWdnZXIgQCgkZm5fVHJpZ2dlcnMpIC1Gb3JjZQogICAgfSBlbHNlIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtRm9yY2UKICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgQ0EgYmFja3VwIGFuZCByZXN0b3JlIChBRFItMDEwMywgcGFja2FnZSBDMSk6IHdoYXQgdGhlIGJhY2t1cCwgdmVyaWZ5IGFuZCByZXN0b3JlIHNjcmlwdHMgYW5kIHRoZSByZXN0b3JlIHJ1bm5lciBzaGFyZS4KIyBOZWVkcyBob3N0cnVuJ3MgbGliIChHZXQtUHJvcCwgR2V0LU5vd1RleHQsIHRoZSBmb2xkZXIgYW5kIGpvdXJuYWwgaGVscGVycykgaW4gZnJvbnQgb2YgaXQuIENhbGwgZXZlcnkgZnVuY3Rpb24gd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIwojIFdoYXQgdGhpcyBmaWxlIG5ldmVyIGRvZXMgKHRoZSBHbyB0ZXN0IFRlc3RBbGxvd2xpc3QgaG9sZHMgaXQgdG8gdGhpcyk6IGEgQ0Ega2V5IG9wZXJhdGlvbiBvZiBpdHMgb3duICh0aGUga2V5IHRyYXZlbHMgb25seSBpbnNpZGUKIyBCYWNrdXAtQ0FSb2xlU2VydmljZSdzIC5wMTIsIHdpdGggYSBwYXNzd29yZCB0aGUgc2NyaXB0IG1hZGUpLCBjZXJ0dXRpbCB3aXRoIGFueSB2ZXJiIGJ1dCAtZHVtcCAtQ1JMIC12aWV3IC1nZXRyZWcgLWltcG9ydGNlcnQKIyAtcmV2b2tlIC1waW5nLCByZWcuZXhlIHdpdGggYW55IHZlcmIgYnV0IGV4cG9ydCBhbmQgaW1wb3J0LCBhbnkgb3RoZXIgQ0EgY21kbGV0IHRoYW4gdGhlIHR3byAqLUNBUm9sZVNlcnZpY2Ugb25lcyBhbmQKIyBHZXQtL0FkZC1DQVRlbXBsYXRlLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgQ0Egb2YgdGhpcyBjb21wdXRlciAtLS0tCmZ1bmN0aW9uIEdldC1DYUNvbmZpZ0tleSB7IHJldHVybiAnSEtMTTpcU1lTVEVNXEN1cnJlbnRDb250cm9sU2V0XFNlcnZpY2VzXENlcnRTdmNcQ29uZmlndXJhdGlvbicgfQojIHtOYW1lLCBLZXksIFR5cGUsIEVudGVycHJpc2UsIENvbmZpZywgUm9vdCwgU2VydmVyfSwgb3IgJG51bGwgd2hlbiBubyBDQSBpcyBjb25maWd1cmVkIGhlcmUuCmZ1bmN0aW9uIEdldC1DYVN0YXRlIHsKICAgICRmbl9rZXkgPSBHZXQtQ2FDb25maWdLZXkKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9rZXkpKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9IEdldC1JdGVtUHJvcGVydHkgLUxpdGVyYWxQYXRoICRmbl9rZXkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICRmbl9uYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX3Jvb3QgJ0FjdGl2ZScpCiAgICBpZiAoJGZuX25hbWUgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc3ViID0gJGZuX2tleSArICdcJyArICRmbl9uYW1lCiAgICAkZm5fY2ZnID0gR2V0LUl0ZW1Qcm9wZXJ0eSAtTGl0ZXJhbFBhdGggJGZuX3N1YiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fY2ZnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fbiA9IDAKICAgICRmbl9yYXcgPSBHZXQtUHJvcCAkZm5fY2ZnICdDQVR5cGUnCiAgICBpZiAoJG51bGwgLW5lICRmbl9yYXcpIHsgdHJ5IHsgJGZuX24gPSBbaW50XSRmbl9yYXcgfSBjYXRjaCB7ICRmbl9uID0gLTEgfSB9IGVsc2UgeyAkZm5fbiA9IC0xIH0KICAgICRmbl90eXBlID0gJ3Vua25vd24nCiAgICBpZiAoJGZuX24gLWVxIDApIHsgJGZuX3R5cGUgPSAnZW50ZXJwcmlzZV9yb290JyB9IGVsc2VpZiAoJGZuX24gLWVxIDEpIHsgJGZuX3R5cGUgPSAnZW50ZXJwcmlzZV9zdWJvcmRpbmF0ZScgfSBlbHNlaWYgKCRmbl9uIC1lcSAzKSB7ICRmbl90eXBlID0gJ3N0YW5kYWxvbmVfcm9vdCcgfSBlbHNlaWYgKCRmbl9uIC1lcSA0KSB7ICRmbl90eXBlID0gJ3N0YW5kYWxvbmVfc3Vib3JkaW5hdGUnIH0KICAgICRmbl9zZXJ2ZXIgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fY2ZnICdDQVNlcnZlck5hbWUnKQogICAgaWYgKCRmbl9zZXJ2ZXIgLWVxICcnKSB7ICRmbl9zZXJ2ZXIgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IE5hbWUgPSAkZm5fbmFtZTsgS2V5ID0gJGZuX3N1YjsgVHlwZSA9ICRmbl90eXBlOyBFbnRlcnByaXNlID0gKCRmbl9uIC1lcSAwIC1vciAkZm5fbiAtZXEgMSk7IENvbmZpZyA9ICRmbl9jZmc7IFJvb3QgPSAkZm5fcm9vdDsgU2VydmVyID0gJGZuX3NlcnZlciB9Cn0KIyBUaGUgQ0EgYXMgY2VydHV0aWwgYW5kIHRoZSBDQSdzIENPTSB2aWV3IG5hbWUgaXQ6IDxzZXJ2ZXI+XDxuYW1lPi4KZnVuY3Rpb24gR2V0LUNhQ29uZmlnU3RyaW5nKCRmbl9DYSkgeyByZXR1cm4gKCRmbl9DYS5TZXJ2ZXIgKyAnXCcgKyAkZm5fQ2EuTmFtZSkgfQojIFRoZSBDQSBjZXJ0aWZpY2F0ZXMnIGhhc2hlcyAodXBwZXIgY2FzZSBoZXgsIG5vIHNwYWNlcyksIHRoZSBuZXdlc3QgZmlyc3QgYXMgdGhlIHJlZ2lzdHJ5IGxpc3RzIHRoZW0uCmZ1bmN0aW9uIEdldC1DYUNlcnRIYXNoZXMoJGZuX0NhKSB7CiAgICAkZm5fb3V0ID0gQCgpCiAgICAkZm5fcmF3ID0gR2V0LVByb3AgJGZuX0NhLkNvbmZpZyAnQ0FDZXJ0SGFzaCcKICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoJGZuX3JhdykpIHsKICAgICAgICAkZm5fdCA9ICcnCiAgICAgICAgaWYgKCRmbl9oIC1pcyBbYnl0ZV0pIHsgJGZuX3QgPSAkZm5faC5Ub1N0cmluZygnWDInKSB9IGVsc2UgeyAkZm5fdCA9IFtzdHJpbmddJGZuX2ggfQogICAgICAgICRmbl90ID0gKCRmbl90IC1yZXBsYWNlICdccycsICcnKS5Ub1VwcGVySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3QgLW5lICcnIC1hbmQgJGZuX291dCAtbm90Y29udGFpbnMgJGZuX3QpIHsgJGZuX291dCArPSAkZm5fdCB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fb3V0KQp9CmZ1bmN0aW9uIEdldC1DYVNlcnZpY2VNb2RlIHsKICAgICRmbl9zID0gR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfU2VydmljZSAtRmlsdGVyICJOYW1lPSdDZXJ0U3ZjJyIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3MpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl9zLlN0YXJ0TW9kZQp9CmZ1bmN0aW9uIFRlc3QtQ2FTZXJ2aWNlUnVubmluZyB7CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgcmV0dXJuICgkbnVsbCAtbmUgJGZuX3N2YyAtYW5kIFtzdHJpbmddJGZuX3N2Yy5TdGF0dXMgLWVxICdSdW5uaW5nJykKfQpmdW5jdGlvbiBUZXN0LUNhQ2x1c3RlcmVkIHsKICAgICRmbl9zdmMgPSBHZXQtU2VydmljZSAtTmFtZSBDbHVzU3ZjIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlCiAgICByZXR1cm4gKCRudWxsIC1uZSAkZm5fc3ZjIC1hbmQgW3N0cmluZ10kZm5fc3ZjLlN0YXR1cyAtZXEgJ1J1bm5pbmcnKQp9CmZ1bmN0aW9uIFRlc3QtQ2FSb2xlU2VwYXJhdGlvbigkZm5fQ2EpIHsKICAgICRmbl92ID0gR2V0LVByb3AgJGZuX0NhLkNvbmZpZyAnUm9sZVNlcGFyYXRpb25FbmFibGVkJwogICAgcmV0dXJuICgkbnVsbCAtbmUgJGZuX3YgLWFuZCBbaW50XSRmbl92IC1uZSAwKQp9CiMgVGhlIHB1Ymxpc2hlZCB0ZW1wbGF0ZXMsIGJ5IG5hbWUgKGFuIGVudGVycHJpc2UgQ0EpOyAkbnVsbCB3aGVuIHRoZXkgY2Fubm90IGJlIHJlYWQuCmZ1bmN0aW9uIEdldC1DYVB1Ymxpc2hlZFRlbXBsYXRlcyB7CiAgICB0cnkgeyByZXR1cm4gQChHZXQtQ0FUZW1wbGF0ZSB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXy5OYW1lIH0pIH0gY2F0Y2ggeyByZXR1cm4gJG51bGwgfQp9CmZ1bmN0aW9uIEdldC1Pc1ZlcnNpb25UZXh0IHsKICAgICRmbl9vcyA9IEdldC1DaW1JbnN0YW5jZSAtQ2xhc3NOYW1lIFdpbjMyX09wZXJhdGluZ1N5c3RlbQogICAgcmV0dXJuIFtzdHJpbmddJGZuX29zLlZlcnNpb24KfQojIFRydWUgd2hlbiB0aGUgdmVyc2lvbiB0ZXh0IGEgYmFja3VwIHJlY29yZGVkIGlzIG5ld2VyIHRoYW4gdGhpcyBjb21wdXRlcidzIChhIGRhdGFiYXNlIGRvZXMgbm90IGdvIGJhY2sgdG8gYW4gb2xkZXIgV2luZG93cykuCmZ1bmN0aW9uIFRlc3QtT3NPbGRlcihbc3RyaW5nXSRmbl9CYWNrdXAsIFtzdHJpbmddJGZuX05vdykgewogICAgdHJ5IHsKICAgICAgICAkZm5fYiA9IFt2ZXJzaW9uXSRmbl9CYWNrdXAKICAgICAgICAkZm5fbiA9IFt2ZXJzaW9uXSRmbl9Ob3cKICAgICAgICByZXR1cm4gKCRmbl9uLk1ham9yIC1sdCAkZm5fYi5NYWpvciAtb3IgKCRmbl9uLk1ham9yIC1lcSAkZm5fYi5NYWpvciAtYW5kICgkZm5fbi5NaW5vciAtbHQgJGZuX2IuTWlub3IgLW9yICgkZm5fbi5NaW5vciAtZXEgJGZuX2IuTWlub3IgLWFuZCAkZm5fbi5CdWlsZCAtbHQgJGZuX2IuQnVpbGQpKSkpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9Cn0KZnVuY3Rpb24gR2V0LUNhQ2VydEVucm9sbERpciB7IHJldHVybiAoSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdDZXJ0U3J2XENlcnRFbnJvbGwnKSB9CiMgY2VydHV0aWwuZXhlIHRocm91Z2ggdGhlIGNhbGwgb3BlcmF0b3IgYW5kIGFuIGFyZ3VtZW50IGFycmF5LCBuZXZlciBhIGNvbW1hbmQgc3RyaW5nLiBWZXJiczogc2VlIHRoZSBoZWFkZXIuCmZ1bmN0aW9uIEludm9rZS1DYUNlcnR1dGlsKFtzdHJpbmdbXV0kZm5fQXJndW1lbnRzKSB7CiAgICAkZm5fcHJldiA9ICRFcnJvckFjdGlvblByZWZlcmVuY2UKICAgICRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnQ29udGludWUnCiAgICB0cnkgewogICAgICAgICRmbl9saW5lcyA9IEAoJiBjZXJ0dXRpbC5leGUgQGZuX0FyZ3VtZW50cyAyPiYxIHwgRm9yRWFjaC1PYmplY3QgeyBbc3RyaW5nXSRfIH0pCiAgICAgICAgJGZuX2NvZGUgPSAkTEFTVEVYSVRDT0RFCiAgICB9IGZpbmFsbHkgeyAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlID0gJGZuX3ByZXYgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBDb2RlID0gJGZuX2NvZGU7IExpbmVzID0gJGZuX2xpbmVzIH0KfQojIFRoZSBDUkwgbnVtYmVyIG9mIHRoZSBuZXdlc3QgcHVibGlzaGVkIGJhc2UgQ1JMICh0aGUgQ1JMIGZpbGVzIG9mIENlcnRFbnJvbGw6IDxuYW1lPi5jcmwsIDxuYW1lPigxKS5jcmw7IGEgZGVsdGEgQ1JMIGlzIDxuYW1lPisuY3JsKSwgb3IgJG51bGwuCmZ1bmN0aW9uIEdldC1DYUNybE51bWJlciB7CiAgICAkZm5fZGlyID0gR2V0LUNhQ2VydEVucm9sbERpcgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2RpcikpIHsgcmV0dXJuICRudWxsIH0KICAgICRmbl9iZXN0ID0gJG51bGwKICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2RpciAtRmlsZSAtRmlsdGVyICcqLmNybCcgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7CiAgICAgICAgaWYgKCRmbl9mLk5hbWUuRW5kc1dpdGgoJysuY3JsJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgY29udGludWUgfQogICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWR1bXAnLCAkZm5fZi5GdWxsTmFtZSkKICAgICAgICBmb3JlYWNoICgkZm5fbCBpbiAkZm5fci5MaW5lcykgewogICAgICAgICAgICAkZm5fbSA9IFtyZWdleF06Ok1hdGNoKCRmbl9sLCAnXlxzKkNSTCBOdW1iZXI9KFswLTlBLUZhLWZdKylccyokJykKICAgICAgICAgICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsKICAgICAgICAgICAgICAgICRmbl9uID0gW0NvbnZlcnRdOjpUb0ludDY0KCRmbl9tLkdyb3Vwc1sxXS5WYWx1ZSwgMTYpCiAgICAgICAgICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9iZXN0IC1vciAkZm5fbiAtZ3QgJGZuX2Jlc3QpIHsgJGZuX2Jlc3QgPSAkZm5fbiB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICByZXR1cm4gJGZuX2Jlc3QKfQojIFRoZSBDQSBkYXRhYmFzZSdzIHNpemUgaW4gYnl0ZXMgKHRoZSAuZWRiIGluIHRoZSBkYXRhYmFzZSBkaXJlY3RvcnkpLCAwIHdoZW4gaXQgY2Fubm90IGJlIHRvbGQuCmZ1bmN0aW9uIEdldC1DYURiQnl0ZXMoJGZuX0NhKSB7CiAgICAkZm5fZGlyID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0NhLlJvb3QgJ0RCRGlyZWN0b3J5JykKICAgIGlmICgkZm5fZGlyIC1lcSAnJykgeyAkZm5fZGlyID0gSm9pbi1QYXRoIChbRW52aXJvbm1lbnRdOjpTeXN0ZW1EaXJlY3RvcnkpICdDZXJ0TG9nJyB9CiAgICAkZm5fZGlyID0gW0Vudmlyb25tZW50XTo6RXhwYW5kRW52aXJvbm1lbnRWYXJpYWJsZXMoJGZuX2RpcikKICAgICRmbl9zdW0gPSBbaW50NjRdMAogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2RpcikgewogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2RpciAtRmlsZSAtRmlsdGVyICcqLmVkYicgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpKSB7ICRmbl9zdW0gKz0gW2ludDY0XSRmbl9mLkxlbmd0aCB9CiAgICB9CiAgICByZXR1cm4gJGZuX3N1bQp9CmZ1bmN0aW9uIEdldC1GcmVlQnl0ZXMoW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3Jvb3QgPSBbSU8uUGF0aF06OkdldFBhdGhSb290KFtJTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX1BhdGgpKQogICAgJGZuX2QgPSBOZXctT2JqZWN0IFN5c3RlbS5JTy5Ecml2ZUluZm8oJGZuX3Jvb3QpCiAgICByZXR1cm4gW2ludDY0XSRmbl9kLkF2YWlsYWJsZUZyZWVTcGFjZQp9CiMgLS0tLSB0aGUgQ0EncyBkYXRhYmFzZSwgcmVhZCB0aHJvdWdoIGl0cyBDT00gdmlldyAtLS0tCiMgRWFjaCBmaWx0ZXIgaXMgQChjb2x1bW4sIG9wZXJhdG9yLCB2YWx1ZSk7IG9wZXJhdG9yczogMSBlcXVhbCwgMiBsZXNzLCA0IGxlc3Mgb3IgZXF1YWwsIDggZ3JlYXRlciBvciBlcXVhbCwgMTYgZ3JlYXRlci4KIyBSZXR1cm5zIG9uZSBoYXNodGFibGUgcGVyIHJvdywga2V5ZWQgYnkgdGhlIGNvbHVtbnMgYXNrZWQgZm9yIChSYXdDZXJ0aWZpY2F0ZSBhcyBiYXNlNjQpLiAkbnVsbCB3aGVuIHRoZSBkYXRhYmFzZSBjYW5ub3QgYmUgb3BlbmVkLgpmdW5jdGlvbiBHZXQtQ2FSb3dzKFtzdHJpbmddJGZuX0NvbmZpZywgW3N0cmluZ1tdXSRmbl9Db2x1bW5zLCAkZm5fRmlsdGVycykgewogICAgJGZuX3Jvd3MgPSBAKCkKICAgIHRyeSB7CiAgICAgICAgJGZuX3YgPSBOZXctT2JqZWN0IC1Db21PYmplY3QgQ2VydGlmaWNhdGVBdXRob3JpdHkuVmlldwogICAgICAgICRmbl92Lk9wZW5Db25uZWN0aW9uKCRmbl9Db25maWcpCiAgICAgICAgJGZuX3YuU2V0UmVzdWx0Q29sdW1uQ291bnQoJGZuX0NvbHVtbnMuQ291bnQpCiAgICAgICAgZm9yZWFjaCAoJGZuX2MgaW4gJGZuX0NvbHVtbnMpIHsgJGZuX3YuU2V0UmVzdWx0Q29sdW1uKCRmbl92LkdldENvbHVtbkluZGV4KDAsICRmbl9jKSkgfQogICAgICAgIGZvcmVhY2ggKCRmbl9mIGluIEAoJGZuX0ZpbHRlcnMpKSB7ICRmbl92LlNldFJlc3RyaWN0aW9uKCRmbl92LkdldENvbHVtbkluZGV4KDAsIFtzdHJpbmddJGZuX2ZbMF0pLCBbaW50XSRmbl9mWzFdLCAwLCAkZm5fZlsyXSkgfQogICAgICAgICRmbl9yID0gJGZuX3YuT3BlblZpZXcoKQogICAgICAgIHdoaWxlICgkZm5fci5OZXh0KCkgLW5lIC0xKSB7CiAgICAgICAgICAgICRmbl9lID0gJGZuX3IuRW51bUNlcnRWaWV3Q29sdW1uKCkKICAgICAgICAgICAgJGZuX3JvdyA9IEB7fQogICAgICAgICAgICAkZm5faSA9IDAKICAgICAgICAgICAgd2hpbGUgKCRmbl9lLk5leHQoKSAtbmUgLTEpIHsKICAgICAgICAgICAgICAgICRmbl92YWwgPSAkZm5fZS5HZXRWYWx1ZSgxKQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fdmFsKSB7ICRmbl9yb3dbJGZuX0NvbHVtbnNbJGZuX2ldXSA9ICRudWxsIH0gZWxzZSB7ICRmbl9yb3dbJGZuX0NvbHVtbnNbJGZuX2ldXSA9ICRmbl92YWwgfQogICAgICAgICAgICAgICAgJGZuX2krKwogICAgICAgICAgICB9CiAgICAgICAgICAgICRmbl9yb3dzICs9ICRmbl9yb3cKICAgICAgICB9CiAgICB9IGNhdGNoIHsgcmV0dXJuICRudWxsIH0KICAgIHJldHVybiAsJGZuX3Jvd3MKfQpmdW5jdGlvbiBHZXQtQ2FSZXZvY2F0aW9uQ29kZShbc3RyaW5nXSRmbl9OYW1lKSB7CiAgICAkZm5fbWFwID0gQHsgdW5zcGVjaWZpZWQgPSAwOyBrZXlfY29tcHJvbWlzZSA9IDE7IGNhX2NvbXByb21pc2UgPSAyOyBhZmZpbGlhdGlvbl9jaGFuZ2VkID0gMzsgc3VwZXJzZWRlZCA9IDQ7IGNlc3NhdGlvbl9vZl9vcGVyYXRpb24gPSA1OyBjZXJ0aWZpY2F0ZV9ob2xkID0gNiB9CiAgICBpZiAoJGZuX21hcC5Db250YWluc0tleSgkZm5fTmFtZSkpIHsgcmV0dXJuIFtpbnRdJGZuX21hcFskZm5fTmFtZV0gfQogICAgcmV0dXJuIDAKfQojIC0tLS0gZmlsZXMgLS0tLQpmdW5jdGlvbiBHZXQtRmlsZVNoYTI1NlRleHQoW3N0cmluZ10kZm5fUGF0aCkgewogICAgcmV0dXJuICgoR2V0LUZpbGVIYXNoIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtQWxnb3JpdGhtIFNIQTI1NikuSGFzaC5Ub0xvd2VySW52YXJpYW50KCkpCn0KIyBBIGZvbGRlciBvbmx5IFNZU1RFTSBhbmQgQWRtaW5pc3RyYXRvcnMgY2FuIHVzZS4gTWFkZSB3aXRoIHRoYXQgYWNjZXNzIGxpc3QgZnJvbSB0aGUgc3RhcnQuCmZ1bmN0aW9uIE5ldy1Qcm90ZWN0ZWRGb2xkZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLVBhdGhUeXBlIENvbnRhaW5lcikgeyByZXR1cm4gfQogICAgJGZuX3NlYyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuRGlyZWN0b3J5U2VjdXJpdHkKICAgICRmbl9zZWMuU2V0U2VjdXJpdHlEZXNjcmlwdG9yU2RkbEZvcm0oJ0Q6UChBO09JQ0k7RkE7OztTWSkoQTtPSUNJO0ZBOzs7QkEpJykKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX1BhdGgsICRmbl9zZWMpCn0KIyBUaGUgam9iJ3MgZm9sZGVycyAoc2V0IGJ5IHRoZSBhZ2VudCk6IHdoZXJlIGEgc2NyaXB0IHB1dHMgd2hhdCBpdCBoYW5kcyBiYWNrLCBhbmQgd2hlcmUgaXRzIGlucHV0cyB3ZXJlIGZldGNoZWQgdG8uCmZ1bmN0aW9uIEdldC1Kb2JGaWxlc0RpciB7IHJldHVybiBbRW52aXJvbm1lbnRdOjpFeHBhbmRFbnZpcm9ubWVudFZhcmlhYmxlcygnJUVBU1lSTU1fSk9CX0ZJTEVTJScpIH0KZnVuY3Rpb24gR2V0LUpvYklucHV0c0RpciB7IHJldHVybiBbRW52aXJvbm1lbnRdOjpFeHBhbmRFbnZpcm9ubWVudFZhcmlhYmxlcygnJUVBU1lSTU1fSk9CX0lOUFVUUyUnKSB9CmZ1bmN0aW9uIFRlc3QtSm9iRGlyKFtzdHJpbmddJGZuX0RpcikgewogICAgcmV0dXJuICgkZm5fRGlyIC1uZSAnJyAtYW5kIC1ub3QgJGZuX0Rpci5Db250YWlucygnJScpIC1hbmQgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX0RpciAtUGF0aFR5cGUgQ29udGFpbmVyKSkKfQojIEEgZm9sZGVyIG9mIHRoaXMgc2NyaXB0J3Mgb3duIGZvciBzdGFnaW5nLCB1bmRlciB0aGUgc3lzdGVtIHRlbXAgZm9sZGVyLCB3aXRoIHRoZSBwcm90ZWN0ZWQgYWNjZXNzIGxpc3QuCmZ1bmN0aW9uIE5ldy1TdGFnZUZvbGRlciB7CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAoW0lPLlBhdGhdOjpHZXRUZW1wUGF0aCgpKSAoJ2Vhc3lybW0tY2EtJyArIFtndWlkXTo6TmV3R3VpZCgpLlRvU3RyaW5nKCdOJykuU3Vic3RyaW5nKDAsIDEyKSkKICAgIE5ldy1Qcm90ZWN0ZWRGb2xkZXIgJGZuX3BhdGgKICAgIHJldHVybiAkZm5fcGF0aAp9CmZ1bmN0aW9uIFJlbW92ZS1TdGFnZUZvbGRlcihbc3RyaW5nXSRmbl9QYXRoKSB7CiAgICBpZiAoJGZuX1BhdGggLWVxICcnIC1vciAtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBDb250YWluZXIpKSB7IHJldHVybiB9CiAgICBpZiAoLW5vdCAoKFNwbGl0LVBhdGggLUxlYWYgJGZuX1BhdGgpIC1saWtlICdlYXN5cm1tLWNhLSonKSkgeyByZXR1cm4gfQogICAgdHJ5IHsgUmVtb3ZlLUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1SZWN1cnNlIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9Cn0KIyAtLS0tIHppcCBmaWxlcyAoYSBiYWNrdXAncyBkYXRhYmFzZSBpcyBhIHppcCBvZiBCYWNrdXAtQ0FSb2xlU2VydmljZSdzIGZvbGRlcikgLS0tLQpmdW5jdGlvbiBJbml0aWFsaXplLUNhWmlwIHsgQWRkLVR5cGUgLUFzc2VtYmx5TmFtZSBTeXN0ZW0uSU8uQ29tcHJlc3Npb24uRmlsZVN5c3RlbSB9CmZ1bmN0aW9uIE5ldy1DYVppcChbc3RyaW5nXSRmbl9Gb2xkZXIsIFtzdHJpbmddJGZuX1ppcCkgewogICAgSW5pdGlhbGl6ZS1DYVppcAogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX1ppcCkgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX1ppcCAtRm9yY2UgfQogICAgW1N5c3RlbS5JTy5Db21wcmVzc2lvbi5aaXBGaWxlXTo6Q3JlYXRlRnJvbURpcmVjdG9yeSgkZm5fRm9sZGVyLCAkZm5fWmlwLCBbU3lzdGVtLklPLkNvbXByZXNzaW9uLkNvbXByZXNzaW9uTGV2ZWxdOjpPcHRpbWFsLCAkZmFsc2UpCn0KIyAnJyB3aGVuIGV2ZXJ5IGVudHJ5IG9mIHRoZSB6aXAgaXMgYSBmaWxlIHVuZGVyIERhdGFCYXNlLyB3aXRoIG5vIHdheSBvdXQgb2YgdGhlIGZvbGRlciBhbmQgYXQgbGVhc3Qgb25lIGlzIGFuIC5lZGI7IGVsc2Ugd2h5IG5vdC4KIyAkZm5fTWF4Qnl0ZXMgYm91bmRzIHdoYXQgdGhlIHppcCBtYXkgdW5wYWNrIHRvLgpmdW5jdGlvbiBHZXQtQ2FaaXBQcm9ibGVtKFtzdHJpbmddJGZuX1ppcCwgW2ludDY0XSRmbl9NYXhCeXRlcykgewogICAgSW5pdGlhbGl6ZS1DYVppcAogICAgJGZuX3ogPSAkbnVsbAogICAgdHJ5IHsKICAgICAgICAkZm5feiA9IFtTeXN0ZW0uSU8uQ29tcHJlc3Npb24uWmlwRmlsZV06Ok9wZW5SZWFkKCRmbl9aaXApCiAgICAgICAgJGZuX3RvdGFsID0gW2ludDY0XTAKICAgICAgICAkZm5fZWRiID0gJGZhbHNlCiAgICAgICAgJGZuX2NvdW50ID0gMAogICAgICAgIGZvcmVhY2ggKCRmbl9lIGluICRmbl96LkVudHJpZXMpIHsKICAgICAgICAgICAgJGZuX2NvdW50KysKICAgICAgICAgICAgJGZuX25hbWUgPSAoW3N0cmluZ10kZm5fZS5GdWxsTmFtZSkuUmVwbGFjZSgnXCcsICcvJykKICAgICAgICAgICAgaWYgKCRmbl9uYW1lLkVuZHNXaXRoKCcvJykpIHsgY29udGludWUgfQogICAgICAgICAgICAkZm5fc2VncyA9IEAoJGZuX25hbWUgLXNwbGl0ICcvJykKICAgICAgICAgICAgaWYgKCRmbl9uYW1lLlN0YXJ0c1dpdGgoJy8nKSAtb3IgJGZuX25hbWUuQ29udGFpbnMoJzonKSAtb3IgJGZuX3NlZ3MgLWNvbnRhaW5zICcuLicgLW9yICRmbl9zZWdzIC1jb250YWlucyAnJykgeyByZXR1cm4gJ3Vuc2FmZV9lbnRyeScgfQogICAgICAgICAgICBpZiAoLW5vdCAkZm5fbmFtZS5TdGFydHNXaXRoKCdEYXRhQmFzZS8nLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSkgeyByZXR1cm4gJ3VuZXhwZWN0ZWRfZW50cnknIH0KICAgICAgICAgICAgaWYgKCRmbl9uYW1lLkVuZHNXaXRoKCcuZWRiJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgJGZuX2VkYiA9ICR0cnVlIH0KICAgICAgICAgICAgJGZuX3RvdGFsICs9IFtpbnQ2NF0kZm5fZS5MZW5ndGgKICAgICAgICB9CiAgICAgICAgaWYgKCRmbl9jb3VudCAtZXEgMCkgeyByZXR1cm4gJ2VtcHR5JyB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2VkYikgeyByZXR1cm4gJ25vX2RhdGFiYXNlJyB9CiAgICAgICAgaWYgKCRmbl90b3RhbCAtZ3QgJGZuX01heEJ5dGVzKSB7IHJldHVybiAndG9vX2xhcmdlJyB9CiAgICAgICAgcmV0dXJuICcnCiAgICB9IGNhdGNoIHsgcmV0dXJuICdub3RfYV96aXAnIH0gZmluYWxseSB7IGlmICgkbnVsbCAtbmUgJGZuX3opIHsgJGZuX3ouRGlzcG9zZSgpIH0gfQp9CiMgVW5wYWNrcyBhIHppcCB0aGF0IEdldC1DYVppcFByb2JsZW0gcGFzc2VkIGludG8gYW4gZW1wdHkgZm9sZGVyLCBlbnRyeSBieSBlbnRyeSwgZWFjaCBjaGVja2VkIHRvIGxhbmQgaW5zaWRlIGl0LgpmdW5jdGlvbiBFeHBhbmQtQ2FaaXAoW3N0cmluZ10kZm5fWmlwLCBbc3RyaW5nXSRmbl9EZXN0KSB7CiAgICBJbml0aWFsaXplLUNhWmlwCiAgICAkZm5fcm9vdCA9IFtJTy5QYXRoXTo6R2V0RnVsbFBhdGgoJGZuX0Rlc3QpLlRyaW1FbmQoJ1wnKSArICdcJwogICAgJGZuX3ogPSBbU3lzdGVtLklPLkNvbXByZXNzaW9uLlppcEZpbGVdOjpPcGVuUmVhZCgkZm5fWmlwKQogICAgdHJ5IHsKICAgICAgICBmb3JlYWNoICgkZm5fZSBpbiAkZm5fei5FbnRyaWVzKSB7CiAgICAgICAgICAgICRmbl9uYW1lID0gKFtzdHJpbmddJGZuX2UuRnVsbE5hbWUpLlJlcGxhY2UoJ1wnLCAnLycpCiAgICAgICAgICAgIGlmICgkZm5fbmFtZS5FbmRzV2l0aCgnLycpKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3RhcmdldCA9IFtJTy5QYXRoXTo6R2V0RnVsbFBhdGgoKEpvaW4tUGF0aCAkZm5fRGVzdCAkZm5fbmFtZS5SZXBsYWNlKCcvJywgJ1wnKSkpCiAgICAgICAgICAgIGlmICgtbm90ICRmbl90YXJnZXQuU3RhcnRzV2l0aCgkZm5fcm9vdCwgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgU3RvcC1XaXRoICd1bnNhZmVfZW50cnknICdUaGUgYmFja3VwIGhvbGRzIGEgZmlsZSB0aGF0IHdvdWxkIGxhbmQgb3V0c2lkZSBpdHMgZm9sZGVyLicgfQogICAgICAgICAgICAkZm5fZGlyID0gU3BsaXQtUGF0aCAtUGFyZW50ICRmbl90YXJnZXQKICAgICAgICAgICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2RpcikpIHsgJG51bGwgPSBOZXctSXRlbSAtSXRlbVR5cGUgRGlyZWN0b3J5IC1QYXRoICRmbl9kaXIgfQogICAgICAgICAgICBbU3lzdGVtLklPLkNvbXByZXNzaW9uLlppcEZpbGVFeHRlbnNpb25zXTo6RXh0cmFjdFRvRmlsZSgkZm5fZSwgJGZuX3RhcmdldCwgJHRydWUpCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgJGZuX3ouRGlzcG9zZSgpIH0KfQojIC0tLS0gdGhlIGNvbmZpZ3VyYXRpb24gZXhwb3J0IC0tLS0KIyAnJyB3aGVuIHRoZSAucmVnIGZpbGUgaG9sZHMgb25seSBrZXlzIGF0IG9yIHVuZGVyIENlcnRTdmNcQ29uZmlndXJhdGlvbiBhbmQgZGVsZXRlcyBub3RoaW5nOyBlbHNlIHdoeSBub3QuCmZ1bmN0aW9uIEdldC1DYVJlZ1Byb2JsZW0oW3N0cmluZ10kZm5fUGF0aCkgewogICAgJGZuX3RleHQgPSAnJwogICAgdHJ5IHsgJGZuX3RleHQgPSBbSU8uRmlsZV06OlJlYWRBbGxUZXh0KCRmbl9QYXRoLCBbU3lzdGVtLlRleHQuRW5jb2RpbmddOjpVbmljb2RlKSB9IGNhdGNoIHsgcmV0dXJuICd1bnJlYWRhYmxlJyB9CiAgICAkZm5fbGluZXMgPSBAKCRmbl90ZXh0IC1zcGxpdCAiYHI/YG4iKQogICAgaWYgKCRmbl9saW5lcy5Db3VudCAtbHQgMiAtb3IgJGZuX2xpbmVzWzBdLlRyaW1TdGFydChbY2hhcl0weEZFRkYpIC1uZSAnV2luZG93cyBSZWdpc3RyeSBFZGl0b3IgVmVyc2lvbiA1LjAwJykgeyByZXR1cm4gJ25vdF9hX3JlZ19maWxlJyB9CiAgICAkZm5fa2V5cyA9IDAKICAgIGZvcmVhY2ggKCRmbl9sIGluICRmbl9saW5lcykgewogICAgICAgIGlmICgkZm5fbC5TdGFydHNXaXRoKCdbJykpIHsKICAgICAgICAgICAgJGZuX2tleXMrKwogICAgICAgICAgICBpZiAoLW5vdCBbcmVnZXhdOjpJc01hdGNoKCRmbl9sLCAnXlxbSEtFWV9MT0NBTF9NQUNISU5FXFxTWVNURU1cXEN1cnJlbnRDb250cm9sU2V0XFxTZXJ2aWNlc1xcQ2VydFN2Y1xcQ29uZmlndXJhdGlvbihcXFteXF1cW10rKT9cXSQnKSkgeyByZXR1cm4gJ2ZvcmVpZ25fa2V5JyB9CiAgICAgICAgfQogICAgfQogICAgaWYgKCRmbl9rZXlzIC1lcSAwKSB7IHJldHVybiAnbm9fa2V5cycgfQogICAgcmV0dXJuICcnCn0KZnVuY3Rpb24gRXhwb3J0LUNhQ29uZmlnKFtzdHJpbmddJGZuX0ZpbGUpIHsKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9GaWxlKSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fRmlsZSAtRm9yY2UgfQogICAgJGZuX3ByZXYgPSAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlCiAgICAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlID0gJ0NvbnRpbnVlJwogICAgdHJ5IHsgJG51bGwgPSAmIHJlZy5leGUgZXhwb3J0ICdIS0xNXFNZU1RFTVxDdXJyZW50Q29udHJvbFNldFxTZXJ2aWNlc1xDZXJ0U3ZjXENvbmZpZ3VyYXRpb24nICRmbl9GaWxlIC95IDI+JjE7ICRmbl9jb2RlID0gJExBU1RFWElUQ09ERSB9IGZpbmFsbHkgeyAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlID0gJGZuX3ByZXYgfQogICAgcmV0dXJuICgkZm5fY29kZSAtZXEgMCAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9GaWxlKSkKfQpmdW5jdGlvbiBJbXBvcnQtQ2FDb25maWcoW3N0cmluZ10kZm5fRmlsZSkgewogICAgJGZuX3ByZXYgPSAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlCiAgICAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlID0gJ0NvbnRpbnVlJwogICAgdHJ5IHsgJG51bGwgPSAmIHJlZy5leGUgaW1wb3J0ICRmbl9GaWxlIDI+JjE7ICRmbl9jb2RlID0gJExBU1RFWElUQ09ERSB9IGZpbmFsbHkgeyAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlID0gJGZuX3ByZXYgfQogICAgcmV0dXJuICgkZm5fY29kZSAtZXEgMCkKfQojIC0tLS0gYSBiYWNrdXAncyBwYXJ0cyBhcyBhbiBhY3Rpb24gaXMgdG9sZCBvZiB0aGVtIC0tLS0KIyAnJyB3aGVuIHRoZSBwYXJ0IGlzIGluIHRoZSBmb2xkZXIgd2l0aCB0aGUgc2l6ZSBhbmQgU0hBLTI1NiB0aGUgc2VydmVyIHJlY29yZGVkOyBlbHNlIHdoeSBub3QuCmZ1bmN0aW9uIEdldC1DYVBhcnRQcm9ibGVtKFtzdHJpbmddJGZuX0RpciwgJGZuX1BhcnQsIFtzdHJpbmddJGZuX1ByZWZpeCkgewogICAgJGZuX25hbWUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fUGFydCAnbmFtZScpCiAgICBpZiAoJGZuX25hbWUgLW5vdG1hdGNoICdeW0EtWmEtejAtOV1bQS1aYS16MC05Ll8tXXswLDYzfSQnKSB7IHJldHVybiAnYmFkX25hbWUnIH0KICAgICRmbl9wYXRoID0gSm9pbi1QYXRoICRmbl9EaXIgKCRmbl9QcmVmaXggKyAkZm5fbmFtZSkKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9wYXRoIC1QYXRoVHlwZSBMZWFmKSkgeyByZXR1cm4gJ21pc3NpbmcnIH0KICAgIGlmIChbaW50NjRdKEdldC1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCkuTGVuZ3RoIC1uZSBbaW50NjRdKEdldC1Qcm9wICRmbl9QYXJ0ICdzaXplJykpIHsgcmV0dXJuICdzaXplJyB9CiAgICBpZiAoKEdldC1GaWxlU2hhMjU2VGV4dCAkZm5fcGF0aCkgLW5lIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fUGFydCAnc2hhMjU2JykpLlRvTG93ZXJJbnZhcmlhbnQoKSkgeyByZXR1cm4gJ2hhc2gnIH0KICAgIHJldHVybiAnJwp9CgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KIyBUaGUgcmVzdG9yZSdzIGpvdXJuYWwgKEFEUi0wMTAzLCBwYWNrYWdlIEMxKTogb25lIGVudHJ5IHBlciByZXN0b3JlIHVuZGVyIEhLTE1cU09GVFdBUkVcRWFzeVJNTVxDQVxPcHNcPG9wSWQ+LCB2YWx1ZSAiZW50cnkiLCBpbgojIGhvc3RydW4ncyBlbnZlbG9wZSAoam91cm5hbFZlcnNpb24sIG9wSWQsIGtpbmQsIGFjdGlvbiwgc3RhdGUsIHJldmlzaW9uLCBib290VGltZSwgY3JlYXRlZEF0LCB1cGRhdGVkQXQsIGVuZGVkQXQsIGVycm9yKSB3aXRoIHRoZQojIHJlc3RvcmUncyBvd24gZmllbGRzLiBJdCBpcyB3cml0dGVuIHVuZGVyIHRoZSBtYWNoaW5lLXdpZGUgbXV0ZXggR2xvYmFsXEVhc3lSTU0tQ0EgYW5kIGZsdXNoZWQgYmVmb3JlIGFueXRoaW5nIGVsc2UgZ29lcyBvbi4KIyBUaGUgc3RhdGVzOiBzdGFydGluZywgcnVubmluZywgaW50ZXJydXB0ZWQgKG5ldmVyIHdyaXR0ZW46IHRoZSBydW5uZXIgZGVjaWRlcyBhdCBpdHMgbmV4dCBzdGFydCksIHN1Y2NlZWRlZCwgcm9sbGVkX2JhY2ssIGZhaWxlZC4KIyBTaGFyZWQgYnkgdGhlIHJlc3RvcmUgc2NyaXB0LCB0aGUgc3RhdHVzIHNjcmlwdCBhbmQgdGhlIHJ1bm5lci4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIEdldC1DYVN0ZXBOYW1lcyB7IHJldHVybiBAKCdwcmVwYXJlJywgJ2NvbGxlY3QnLCAnc2FmZXR5X2NvcHknLCAnc3RvcCcsICdyZXN0b3JlX2RiJywgJ3Jlc3RvcmVfY29uZmlnJywgJ3N0YXJ0JywgJ3JlYXBwbHknLCAndGVtcGxhdGVzJywgJ2NybCcsICd2ZXJpZnknKSB9CmZ1bmN0aW9uIEdldC1DYVRhc2tOYW1lKFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuICgnRWFzeVJNTSBDQSByZXN0b3JlICcgKyAkZm5fT3BJZC5TdWJzdHJpbmcoMCwgOCkpIH0KZnVuY3Rpb24gR2V0LUNhUnVubmVyRmlsZShbc3RyaW5nXSRmbl9TaGEpIHsgcmV0dXJuICgnY2EtcmVzdG9yZS0nICsgJGZuX1NoYS5TdWJzdHJpbmcoMCwgOCkgKyAnLnBzMScpIH0KIyBUaGUgdGFzaydzIGZvbGRlcjogcGFydHMsIHRoZSB1bnBhY2tlZCBkYXRhYmFzZSwgdGhlIHNhZmV0eSBjb3B5LCB3aGF0IGNvbGxlY3QgcmVhZC4gSW5zaWRlIHRoZSByb290J3MgcHJvdGVjdGVkIGZvbGRlci4KZnVuY3Rpb24gR2V0LUNhV29ya0ZvbGRlcihbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoSm9pbi1QYXRoIChHZXQtSG9zdFJ1bkZvbGRlciAnQ0EnKSAkZm5fT3BJZC5TdWJzdHJpbmcoMCwgOCkpIH0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1DYVJlZ2lzdHJ5IHsgSW5pdGlhbGl6ZS1Ib3N0UnVuUmVnaXN0cnkgJ0NBJyBAKCdPcHMnKSB9CmZ1bmN0aW9uIExvY2stQ2EgeyByZXR1cm4gKExvY2stSG9zdFJ1biAnQ0EnKSB9CmZ1bmN0aW9uIFVubG9jay1DYSgkZm5fTXgpIHsgVW5sb2NrLUhvc3RSdW4gJGZuX014IH0KZnVuY3Rpb24gUmVhZC1DYUVudHJ5KFtzdHJpbmddJGZuX09wSWQpIHsgcmV0dXJuIChSZWFkLUhvc3RSdW5Kc29uICdDQScgKCdPcHNcJyArICRmbl9PcElkKSAnZW50cnknKSB9CiMgV3JpdGVzIGFuIGVudHJ5LiBUaGUgY2FsbGVyIGhvbGRzIHRoZSBsb2NrLiBFdmVyeSB3cml0ZSByYWlzZXMgdGhlIHJldmlzaW9uIGFuZCBzZXRzIHRoZSBjb21wdXRlcidzIGJvb3QgdGltZSBhbmQgdGhlIHRpbWUuCmZ1bmN0aW9uIFdyaXRlLUNhRW50cnkoJGZuX0UpIHsKICAgIFNldC1Qcm9wICRmbl9FICdyZXZpc2lvbicgKFtpbnRdKEdldC1Qcm9wICRmbl9FICdyZXZpc2lvbicpICsgMSkKICAgIHRyeSB7IFNldC1Qcm9wICRmbl9FICdib290VGltZScgKENvbnZlcnRUby1UaW1lVGV4dCAoR2V0LUhvc3RCb290VGltZSkpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIFNldC1Qcm9wICRmbl9FICd1cGRhdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICRmbl9zdWIgPSAnT3BzXCcgKyBbc3RyaW5nXSRmbl9FLm9wSWQKICAgIE5ldy1Ib3N0UnVuU3ViS2V5ICdDQScgJGZuX3N1YgogICAgU2V0LUhvc3RSdW5WYWx1ZSAnQ0EnICRmbl9zdWIgJ2VudHJ5JyAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9FIC1Db21wcmVzcyAtRGVwdGggMTApCn0KZnVuY3Rpb24gVGVzdC1DYVN0YXRlT3Blbihbc3RyaW5nXSRmbl9TdGF0ZSkgeyByZXR1cm4gKCRmbl9TdGF0ZSAtZXEgJ3N0YXJ0aW5nJyAtb3IgJGZuX1N0YXRlIC1lcSAncnVubmluZycgLW9yICRmbl9TdGF0ZSAtZXEgJ2ludGVycnVwdGVkJykgfQojIFRoZSBvcElkIG9mIHRoZSByZXN0b3JlIHRoYXQgaXMgbm90IG92ZXIsIG9yICcnLiBBIHJlc3RvcmUgd2hvc2UgZW50cnkgY2Fubm90IGJlIHJlYWQgY291bnRzIGFzIG9wZW4uCmZ1bmN0aW9uIEdldC1DYU9wZW5PcElkIHsKICAgIGZvcmVhY2ggKCRmbl9pZCBpbiBAKEdldC1Ib3N0UnVuU3ViS2V5TmFtZXMgJ0NBJyAnT3BzJykpIHsKICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5faWQKICAgICAgICAgICAgaWYgKCRudWxsIC1uZSAkZm5fZSAtYW5kIChUZXN0LUNhU3RhdGVPcGVuIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKSkpKSB7IHJldHVybiAkZm5faWQgfQogICAgICAgIH0gY2F0Y2ggeyByZXR1cm4gJGZuX2lkIH0KICAgIH0KICAgIHJldHVybiAnJwp9CmZ1bmN0aW9uIE5ldy1DYVN0ZXBzIHsKICAgICRmbl9vdXQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl9uIGluIEAoR2V0LUNhU3RlcE5hbWVzKSkgeyAkZm5fb3V0ICs9IFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBuYW1lID0gJGZuX247IHN0YXRlID0gJ3BlbmRpbmcnOyBhdCA9ICRudWxsOyBub3RlID0gJycgfSB9CiAgICByZXR1cm4gQCgkZm5fb3V0KQp9CiMgU2V0cyBhIHN0ZXAncyBzdGF0ZSBpbiB0aGUgZW50cnkgKGluIG1lbW9yeSkuIFN0YXRlczogcGVuZGluZywgcnVubmluZywgZG9uZSwgc2tpcHBlZCwgZmFpbGVkLgpmdW5jdGlvbiBTZXQtQ2FTdGVwKCRmbl9FLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9TdGF0ZSwgW3N0cmluZ10kZm5fTm90ZSkgewogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fRS5zdGVwcykpIHsKICAgICAgICBpZiAoW3N0cmluZ10kZm5fcy5uYW1lIC1lcSAkZm5fTmFtZSkgewogICAgICAgICAgICBTZXQtUHJvcCAkZm5fcyAnc3RhdGUnICRmbl9TdGF0ZQogICAgICAgICAgICBTZXQtUHJvcCAkZm5fcyAnYXQnIChHZXQtTm93VGV4dCkKICAgICAgICAgICAgU2V0LVByb3AgJGZuX3MgJ25vdGUnICRmbl9Ob3RlCiAgICAgICAgfQogICAgfQp9CiMgVGhlIG5hbWUgb2YgdGhlIGZpcnN0IHN0ZXAgdGhhdCBpcyBub3QgZG9uZSBvciBza2lwcGVkLCAnJyB3aGVuIG5vbmUgaXMgbGVmdC4KZnVuY3Rpb24gR2V0LUNhRmlyc3RPcGVuU3RlcCgkZm5fRSkgewogICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fRS5zdGVwcykpIHsKICAgICAgICAkZm5fc3QgPSBbc3RyaW5nXSRmbl9zLnN0YXRlCiAgICAgICAgaWYgKCRmbl9zdCAtbmUgJ2RvbmUnIC1hbmQgJGZuX3N0IC1uZSAnc2tpcHBlZCcpIHsgcmV0dXJuIFtzdHJpbmddJGZuX3MubmFtZSB9CiAgICB9CiAgICByZXR1cm4gJycKfQojIHJlc3RvcmVfc3RhdHVzJ3MgYW5zd2VyOiB7c3RhdGUsIHN0ZXBzLCByZWFwcGxpZWQsIHJlYXNvbn0uIHN0YXRlIGlzIHJ1bm5pbmcsIHN1Y2NlZWRlZCwgcm9sbGVkX2JhY2ssIGZhaWxlZCBvciBub25lLgpmdW5jdGlvbiBHZXQtQ2FTdGF0dXNEYXRhKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiBbb3JkZXJlZF1AeyBzdGF0ZSA9ICdub25lJzsgc3RlcHMgPSBAKCk7IHJlYXBwbGllZCA9ICRudWxsOyByZWFzb24gPSAnJyB9IH0KICAgICRmbl9zID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykKICAgIGlmIChUZXN0LUNhU3RhdGVPcGVuICRmbl9zKSB7ICRmbl9zID0gJ3J1bm5pbmcnIH0KICAgICRmbl9zdGVwcyA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3ggaW4gQCgkZm5fZS5zdGVwcykpIHsgJGZuX3N0ZXBzICs9IFtvcmRlcmVkXUB7IG5hbWUgPSBbc3RyaW5nXSRmbl94Lm5hbWU7IHN0YXRlID0gW3N0cmluZ10kZm5feC5zdGF0ZTsgYXQgPSAoR2V0LVByb3AgJGZuX3ggJ2F0Jyk7IG5vdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5feCAnbm90ZScpIH0gfQogICAgJGZuX3JlYXNvbiA9ICcnCiAgICAkZm5fZXJyID0gR2V0LVByb3AgJGZuX2UgJ2Vycm9yJwogICAgaWYgKCRudWxsIC1uZSAkZm5fZXJyKSB7ICRmbl9yZWFzb24gPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZXJyICdjb2RlJykgfQogICAgcmV0dXJuIFtvcmRlcmVkXUB7IHN0YXRlID0gJGZuX3M7IHN0ZXBzID0gQCgkZm5fc3RlcHMpOyByZWFwcGxpZWQgPSAoR2V0LVByb3AgJGZuX2UgJ3JlYXBwbGllZCcpOyByZWFzb24gPSAkZm5fcmVhc29uIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgVGhlIENBIHJlc3RvcmUgcnVubmVyIChBRFItMDEwMyBzZWN0aW9uIDUuNCwgcGFja2FnZSBDMSkuIEl0IHJ1bnMgb24gdGhlIENBJ3MgY29tcHV0ZXIgYXMgU1lTVEVNLCBmcm9tIHRoZSBzY2hlZHVsZWQgdGFzawojICJFYXN5Uk1NIENBIHJlc3RvcmUgPG9wSWQ4PiIgKGhvc3RydW4gcm9vdCBDQSksIHNvIGl0IHN1cnZpdmVzIHRoZSBhZ2VudCwgdGhlIHNlcnZlciBhbmQgYSByZXN0YXJ0LiBUaGUgdGFzayBhbHNvIHN0YXJ0cyBhdCBib290LgojCiMgV2hhdCBpdCBkb2VzIHdoZW4gaXQgaXMgc3RhcnRlZCBhbmQgZmluZHMgYW4gZW50cnkgdGhhdCBpcyBhbHJlYWR5IHJ1bm5pbmcgKHRoZSBjb21wdXRlciByZXN0YXJ0ZWQsIG9yIHRoZSBwcm9jZXNzIHdhcyBraWxsZWQpOgojCiMgICBmaXJzdCBzdGVwIG5vdCBkb25lICAgICAgICB3aGF0IHRoZSBydW5uZXIgZG9lcwojICAgcHJlcGFyZSAgICAgICAgICAgICAgICAgICAgZW5kcyAiZmFpbGVkIjsgbm90aGluZyB3YXMgY2hhbmdlZAojICAgY29sbGVjdCwgc2FmZXR5X2NvcHkgICAgICAgZ29lcyBvbiBmcm9tIHRoZXJlICh0aGV5IG9ubHkgcmVhZCwgb3Igd3JpdGUgdGhlIHNhZmV0eSBjb3B5IGFnYWluKQojICAgc3RvcCAgICAgICAgICAgICAgICAgICAgICAgZW5kcyAiZmFpbGVkIjogdGhlIHN0YXJ0IHR5cGUgaXMgcHV0IGJhY2sgYW5kIENlcnRTdmMgaXMgc3RhcnRlZAojICAgcmVzdG9yZV9kYiwgcmVzdG9yZV9jb25maWcgcm9sbHMgYmFjazogdGhlIHNhZmV0eSBjb3B5IGdvZXMgYmFjaywgdGhlIHN0YXJ0IHR5cGUgZ29lcyBiYWNrLCBDZXJ0U3ZjIHN0YXJ0cwojICAgc3RhcnQgLi4gdmVyaWZ5ICAgICAgICAgICAgZ29lcyBvbiBmcm9tIHRoZXJlIChldmVyeSBvbmUgaXMgc2FmZSB0byByZXBlYXQpCiMKIyBBIHJvbGxiYWNrIHRoYXQgd2FzIGFscmVhZHkgYmVndW4gaXMgZmluaXNoZWQgdGhlIHNhbWUgd2F5IHdoYXRldmVyIHRoZSBzdGVwcyBzYXkuCiMgVGhpcyBmaWxlIGhvbGRzIGZ1bmN0aW9uIGRlZmluaXRpb25zIG9ubHk7IGdlbi5zaCBwdXRzIHRoZSBsaWJyYXJpZXMgaW4gZnJvbnQgb2YgaXQgYW5kIHRoZSBjYWxsIGFmdGVyIGl0LgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KZnVuY3Rpb24gR2V0LUNhU3RvcFBhcnRzKFtzdHJpbmddJGZuX1RleHQpIHsKICAgICRmbl9tID0gW3JlZ2V4XTo6TWF0Y2goJGZuX1RleHQsICdFQVNZUk1NLVNUT1AgKFthLXpdW2EtejAtOV9dezAsMzl9KTogKFteIl0qKScpCiAgICBpZiAoJGZuX20uU3VjY2VzcykgeyByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IGNvZGUgPSAkZm5fbS5Hcm91cHNbMV0uVmFsdWU7IG1lc3NhZ2UgPSAkZm5fbS5Hcm91cHNbMl0uVmFsdWUuVHJpbSgpIH0gfQogICAgJGZuX3QgPSAkZm5fVGV4dAogICAgaWYgKCRmbl90Lkxlbmd0aCAtZ3QgMzAwKSB7ICRmbl90ID0gJGZuX3QuU3Vic3RyaW5nKDAsIDMwMCkgfQogICAgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJ2NvbW1hbmRfZmFpbGVkJzsgbWVzc2FnZSA9ICRmbl90IH0KfQpmdW5jdGlvbiBHZXQtQ2FFcnJvclBhcnRzKCRmbl9FcnIpIHsKICAgICRmbl90ZXh0ID0gJycKICAgICRmbl9leCA9ICRmbl9FcnIuRXhjZXB0aW9uCiAgICB3aGlsZSAoJG51bGwgLW5lICRmbl9leCkgeyAkZm5fdGV4dCArPSAnICcgKyAkZm5fZXguTWVzc2FnZTsgJGZuX2V4ID0gJGZuX2V4LklubmVyRXhjZXB0aW9uIH0KICAgIHJldHVybiAoR2V0LUNhU3RvcFBhcnRzICRmbl90ZXh0KQp9CgojIC0tLS0gY2hhbmdpbmcgdGhlIGVudHJ5IChlYWNoIHJlYWQgYWdhaW4gdW5kZXIgdGhlIGxvY2ssIHNvIG5vdGhpbmcgdGhlIHN0YXR1cyBvciBhbm90aGVyIHdyaXRlIHNldCBpcyBsb3N0KSAtLS0tCmZ1bmN0aW9uIFNhdmUtQ2FTdGVwKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX05hbWUsIFtzdHJpbmddJGZuX1N0YXRlLCBbc3RyaW5nXSRmbl9Ob3RlKSB7CiAgICAkZm5fbXggPSBMb2NrLUNhCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gfQogICAgICAgIFNldC1DYVN0ZXAgJGZuX2UgJGZuX05hbWUgJGZuX1N0YXRlICRmbl9Ob3RlCiAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9Cn0KZnVuY3Rpb24gU2V0LUNhRmllbGQoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fRmllbGQsICRmbl9WYWx1ZSkgewogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIH0KICAgICAgICBTZXQtUHJvcCAkZm5fZSAkZm5fRmllbGQgJGZuX1ZhbHVlCiAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9Cn0KIyBFbmRzIHRoZSBlbnRyeS4gJGZuX1N0YXRlIGlzIHN1Y2NlZWRlZCwgcm9sbGVkX2JhY2sgb3IgZmFpbGVkOyAkZm5fQ29kZSBhbmQgJGZuX01lc3NhZ2Ugc2F5IHdoeSB3aGVuIGl0IGlzIG5vdCBzdWNjZWVkZWQuCmZ1bmN0aW9uIENsb3NlLUNhRW50cnkoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fU3RhdGUsIFtzdHJpbmddJGZuX0NvZGUsIFtzdHJpbmddJGZuX01lc3NhZ2UpIHsKICAgICRmbl9teCA9IExvY2stQ2EKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ3N0YXRlJyAkZm5fU3RhdGUKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnZW5kZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgIGlmICgkZm5fQ29kZSAtbmUgJycpIHsgU2V0LVByb3AgJGZuX2UgJ2Vycm9yJyAoW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGNvZGUgPSAkZm5fQ29kZTsgbWVzc2FnZSA9ICRmbl9NZXNzYWdlIH0pIH0KICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICB9IGZpbmFsbHkgeyBVbmxvY2stQ2EgJGZuX214IH0KfQoKIyAtLS0tIHRoZSBzZXJ2aWNlIC0tLS0KZnVuY3Rpb24gV2FpdC1DYVNlcnZpY2UoW3N0cmluZ10kZm5fU3RhdHVzLCBbaW50XSRmbl9TZWNvbmRzKSB7CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtRXJyb3JBY3Rpb24gU3RvcAogICAgJGZuX3N2Yy5XYWl0Rm9yU3RhdHVzKCRmbl9TdGF0dXMsIFtUaW1lU3Bhbl06OkZyb21TZWNvbmRzKCRmbl9TZWNvbmRzKSkKfQojIFB1dHMgdGhlIHN0YXJ0IHR5cGUgYmFjayBhcyB0aGUgZW50cnkgcmVjb3JkZWQgaXQgKCdBdXRvJywgJ01hbnVhbCcgb3IgJ0Rpc2FibGVkJyBhcyBXTUkgbmFtZXMgdGhlbSkuCmZ1bmN0aW9uIFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSgkZm5fRSkgewogICAgJGZuX21vZGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fRSAnc3RhcnRNb2RlJykKICAgIGlmICgkZm5fbW9kZSAtZXEgJ0F1dG8nKSB7IFNldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLVN0YXJ0dXBUeXBlIEF1dG9tYXRpYyB9CiAgICBlbHNlaWYgKCRmbl9tb2RlIC1lcSAnTWFudWFsJykgeyBTZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1TdGFydHVwVHlwZSBNYW51YWwgfQogICAgZWxzZWlmICgkZm5fbW9kZSAtZXEgJ0Rpc2FibGVkJykgeyBTZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1TdGFydHVwVHlwZSBEaXNhYmxlZCB9Cn0KIyBTdGFydHMgdGhlIHNlcnZpY2UgYWdhaW4gd2hlbiBpdCByYW4gYmVmb3JlIHRoZSByZXN0b3JlIGJlZ2FuIChhIENBIHRoYXQgd2FzIHN0b3BwZWQgaXMgbGVmdCBzdG9wcGVkKS4KZnVuY3Rpb24gUmVzdG9yZS1DYVNlcnZpY2VSdW4oJGZuX0UpIHsKICAgICRmbl93YXMgPSBHZXQtUHJvcCAkZm5fRSAnd2FzUnVubmluZycKICAgIGlmICgkbnVsbCAtZXEgJGZuX3dhcyAtb3IgW2Jvb2xdJGZuX3dhcykgeyBTdGFydC1DYVNlcnZpY2UgfQp9CmZ1bmN0aW9uIFN0YXJ0LUNhU2VydmljZSB7CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtzdHJpbmddJGZuX3N2Yy5TdGF0dXMgLW5lICdSdW5uaW5nJykgewogICAgICAgIFN0YXJ0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YwogICAgICAgIFdhaXQtQ2FTZXJ2aWNlICdSdW5uaW5nJyA2MDAKICAgIH0KfQpmdW5jdGlvbiBTdG9wLUNhU2VydmljZSB7CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtRXJyb3JBY3Rpb24gU3RvcAogICAgaWYgKFtzdHJpbmddJGZuX3N2Yy5TdGF0dXMgLW5lICdTdG9wcGVkJykgewogICAgICAgIFN0b3AtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1Gb3JjZQogICAgICAgIFdhaXQtQ2FTZXJ2aWNlICdTdG9wcGVkJyAxMjAKICAgIH0KfQoKIyAtLS0tIHRoZSBzdGVwcy4gRWFjaCB0YWtlcyB0aGUgZW50cnkgYXMgaXQgd2FzIHJlYWQsIG1heSBjaGFuZ2UgdGhlIGZpbGVzIGFuZCB0aGUgQ0EsIGFuZCByZWNvcmRzIHdoYXQgaXQgZm91bmQgaW4gdGhlIGVudHJ5LiAtLS0tCmZ1bmN0aW9uIFN0ZXAtQ2FQcmVwYXJlKCRmbl9FKSB7CiAgICAkZm5fZGlyID0gR2V0LUNhV29ya0ZvbGRlciAoW3N0cmluZ10kZm5fRS5vcElkKQogICAgJGZuX3BhcnRzID0gSm9pbi1QYXRoICRmbl9kaXIgJ3BhcnRzJwogICAgZm9yZWFjaCAoJGZuX3BhcnQgaW4gQCgkZm5fRS5wYXJ0cykpIHsKICAgICAgICAkZm5fd2h5ID0gR2V0LUNhUGFydFByb2JsZW0gJGZuX3BhcnRzICRmbl9wYXJ0ICcnCiAgICAgICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAncGFydF9jaGFuZ2VkJyAoJ0EgcGFydCBvZiB0aGUgYmFja3VwIGlzIG1pc3Npbmcgb3IgY2hhbmdlZCAoJyArIFtzdHJpbmddJGZuX3BhcnQubmFtZSArICcsICcgKyAkZm5fd2h5ICsgJykuJykgfQogICAgfQogICAgJGZuX2RiID0gSm9pbi1QYXRoICRmbl9kaXIgJ2RiJwogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2RiKSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fZGIgLVJlY3Vyc2UgLUZvcmNlIH0KICAgICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fZGIKICAgICRmbl93aHkgPSBHZXQtQ2FaaXBQcm9ibGVtIChKb2luLVBhdGggJGZuX3BhcnRzICdkYXRhYmFzZS56aXAnKSAoW2ludDY0XTQyOTQ5NjcyOTYpCiAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdiYWNrdXBfYmFkJyAoJ1RoZSBkYXRhYmFzZSBwYXJ0IG9mIHRoZSBiYWNrdXAgaXMgbm90IHVzYWJsZSAoJyArICRmbl93aHkgKyAnKS4nKSB9CiAgICBFeHBhbmQtQ2FaaXAgKEpvaW4tUGF0aCAkZm5fcGFydHMgJ2RhdGFiYXNlLnppcCcpICRmbl9kYgogICAgaWYgKFtib29sXShHZXQtUHJvcCAkZm5fRSAncmVzdG9yZUNvbmZpZycpKSB7CiAgICAgICAgJGZuX3doeSA9IEdldC1DYVJlZ1Byb2JsZW0gKEpvaW4tUGF0aCAkZm5fcGFydHMgJ2NvbmZpZy5yZWcnKQogICAgICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ2JhY2t1cF9iYWQnICgnVGhlIGNvbmZpZ3VyYXRpb24gcGFydCBvZiB0aGUgYmFja3VwIGlzIG5vdCB1c2FibGUgKCcgKyAkZm5fd2h5ICsgJykuJykgfQogICAgfQogICAgJGZuX2xpdmUgPSBHZXQtQ2FDcmxOdW1iZXIKICAgICRmbl9wcmUgPSAkZm5fbGl2ZQogICAgJGZuX2JrID0gR2V0LVByb3AgJGZuX0UgJ2NybE51bWJlcicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2JrIC1hbmQgKCRudWxsIC1lcSAkZm5fcHJlIC1vciBbaW50NjRdJGZuX2JrIC1ndCAkZm5fcHJlKSkgeyAkZm5fcHJlID0gW2ludDY0XSRmbl9iayB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9saXZlIC1hbmQgJG51bGwgLW5lICRmbl9iayAtYW5kICgkZm5fbGl2ZSAtIFtpbnQ2NF0kZm5fYmspIC1ndCBbaW50NjRdKEdldC1Qcm9wICRmbl9FICdtYXhDcmxHYXAnKSkgeyBTdG9wLVdpdGggJ2NybF9nYXBfdG9vX2xhcmdlJyAnVGhlIENSTCBudW1iZXIgaGFzIG1vdmVkIHRvbyBmYXIgc2luY2UgdGhlIGJhY2t1cC4nIH0KICAgIFNldC1DYUZpZWxkIChbc3RyaW5nXSRmbl9FLm9wSWQpICdwcmVDcmwnICRmbl9wcmUKICAgIFNldC1DYUZpZWxkIChbc3RyaW5nXSRmbl9FLm9wSWQpICdzdGFydE1vZGUnIChHZXQtQ2FTZXJ2aWNlTW9kZSkKICAgIFNldC1DYUZpZWxkIChbc3RyaW5nXSRmbl9FLm9wSWQpICd3YXNSdW5uaW5nJyAoVGVzdC1DYVNlcnZpY2VSdW5uaW5nKQogICAgcmV0dXJuICdUaGUgcGFydHMgYXJlIGluIHBsYWNlIGFuZCB0aGUgZGF0YWJhc2UgaXMgdW5wYWNrZWQuJwp9CmZ1bmN0aW9uIFN0ZXAtQ2FDb2xsZWN0KCRmbl9FKSB7CiAgICAkZm5fb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgJGZuX2NhID0gR2V0LUNhU3RhdGUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2NhKSB7IFN0b3AtV2l0aCAnbW9kdWxlX21pc3NpbmcnICdObyBjZXJ0aWZpY2F0aW9uIGF1dGhvcml0eSBpcyBjb25maWd1cmVkIG9uIHRoaXMgY29tcHV0ZXIuJyB9CiAgICAkZm5fY2ZnID0gR2V0LUNhQ29uZmlnU3RyaW5nICRmbl9jYQogICAgJGZuX3NpbmNlID0gKENvbnZlcnRUby1VdGNUaW1lICRmbl9FLmJhY2t1cFRpbWUpLlRvTG9jYWxUaW1lKCkKICAgICRmbl9yZXZva2VkID0gR2V0LUNhUm93cyAkZm5fY2ZnIEAoJ1NlcmlhbE51bWJlcicsICdSZXZva2VkUmVhc29uJywgJ1Jldm9rZWRXaGVuJykgQChAKCdEaXNwb3NpdGlvbicsIDEsIDIxKSwgQCgnUmV2b2tlZFdoZW4nLCA4LCAkZm5fc2luY2UpKQogICAgJGZuX291dCA9IFtvcmRlcmVkXUB7IGRiT3BlbiA9ICRmYWxzZTsgcmV2b2tlZCA9IEAoKTsgaXNzdWVkID0gQCgpIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX3Jldm9rZWQpIHsKICAgICAgICAkZm5fb3V0LmRiT3BlbiA9ICR0cnVlCiAgICAgICAgJGZuX2xpc3QgPSBAKCkKICAgICAgICBmb3JlYWNoICgkZm5fciBpbiBAKCRmbl9yZXZva2VkKSkgewogICAgICAgICAgICAkZm5fd2hlbiA9ICRudWxsCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX3JbJ1Jldm9rZWRXaGVuJ10pIHsgJGZuX3doZW4gPSBDb252ZXJ0VG8tVGltZVRleHQgKFtkYXRldGltZV0kZm5fclsnUmV2b2tlZFdoZW4nXSkuVG9Vbml2ZXJzYWxUaW1lKCkgfQogICAgICAgICAgICAkZm5fbGlzdCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAoW3N0cmluZ10kZm5fclsnU2VyaWFsTnVtYmVyJ10pLlRvTG93ZXJJbnZhcmlhbnQoKTsgcmVhc29uID0gW2ludF0kZm5fclsnUmV2b2tlZFJlYXNvbiddOyBhdCA9ICRmbl93aGVuIH0KICAgICAgICB9CiAgICAgICAgJGZuX291dC5yZXZva2VkID0gQCgkZm5fbGlzdCkKICAgICAgICAjIGVhY2ggY2VydGlmaWNhdGUgaXNzdWVkIHNpbmNlIGdvZXMgdG8gaXRzIG93biBmaWxlIChhIGxpc3Qgb2YgdGhlbSBpbiBvbmUgdGV4dCB3b3VsZCBiZSB0b28gbGFyZ2UgZm9yIFdpbmRvd3MgUG93ZXJTaGVsbCA1LjEgdG8gcmVhZCBiYWNrKQogICAgICAgICRmbl9pc3N1ZWREaXIgPSBKb2luLVBhdGggKEdldC1DYVdvcmtGb2xkZXIgJGZuX29wSWQpICdpc3N1ZWQnCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2lzc3VlZERpcikgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2lzc3VlZERpciAtUmVjdXJzZSAtRm9yY2UgfQogICAgICAgICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5faXNzdWVkRGlyCiAgICAgICAgJGZuX2lzc3VlZCA9IEAoKQogICAgICAgIGZvcmVhY2ggKCRmbl9kaXNwIGluIEAoMjAsIDIxKSkgewogICAgICAgICAgICAkZm5fcm93cyA9IEdldC1DYVJvd3MgJGZuX2NmZyBAKCdTZXJpYWxOdW1iZXInLCAnUmF3Q2VydGlmaWNhdGUnKSBAKEAoJ0Rpc3Bvc2l0aW9uJywgMSwgJGZuX2Rpc3ApLCBAKCdTdWJtaXR0ZWRXaGVuJywgOCwgJGZuX3NpbmNlKSkKICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fcm93cykgeyBTdG9wLVdpdGggJ2RhdGFiYXNlX2Nsb3NlZCcgJ1RoZSBDQSBkYXRhYmFzZSBzdG9wcGVkIGFuc3dlcmluZyB3aGlsZSBpdCB3YXMgcmVhZC4nIH0KICAgICAgICAgICAgZm9yZWFjaCAoJGZuX3IgaW4gQCgkZm5fcm93cykpIHsKICAgICAgICAgICAgICAgICRmbl9zZXJpYWwgPSAoW3N0cmluZ10kZm5fclsnU2VyaWFsTnVtYmVyJ10pLlRvTG93ZXJJbnZhcmlhbnQoKQogICAgICAgICAgICAgICAgaWYgKCRmbl9zZXJpYWwgLW5vdG1hdGNoICdeWzAtOWEtZl17Miw0MH0kJykgeyBjb250aW51ZSB9CiAgICAgICAgICAgICAgICBbSU8uRmlsZV06OldyaXRlQWxsQnl0ZXMoKEpvaW4tUGF0aCAkZm5faXNzdWVkRGlyICgkZm5fc2VyaWFsICsgJy5jZXInKSksIFtDb252ZXJ0XTo6RnJvbUJhc2U2NFN0cmluZygoW3N0cmluZ10kZm5fclsnUmF3Q2VydGlmaWNhdGUnXSAtcmVwbGFjZSAnXHMnLCAnJykpKQogICAgICAgICAgICAgICAgJGZuX2lzc3VlZCArPSAkZm5fc2VyaWFsCiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICAgICAgJGZuX291dC5pc3N1ZWQgPSBAKCRmbl9pc3N1ZWQpCiAgICB9CiAgICBbSU8uRmlsZV06OldyaXRlQWxsVGV4dCgoSm9pbi1QYXRoIChHZXQtQ2FXb3JrRm9sZGVyICRmbl9vcElkKSAnY29sbGVjdC5qc29uJyksIChDb252ZXJ0VG8tSnNvbiAtSW5wdXRPYmplY3QgJGZuX291dCAtQ29tcHJlc3MgLURlcHRoIDYpLCAoTmV3LU9iamVjdCBTeXN0ZW0uVGV4dC5VVEY4RW5jb2RpbmcoJGZhbHNlKSkpCiAgICBTZXQtQ2FGaWVsZCAkZm5fb3BJZCAnZGJPcGVuJyAoW2Jvb2xdJGZuX291dC5kYk9wZW4pCiAgICBpZiAoLW5vdCBbYm9vbF0kZm5fb3V0LmRiT3BlbiAtYW5kIC1ub3QgW2Jvb2xdKEdldC1Qcm9wICRmbl9FICdhY2tPdXRzaWRlJykpIHsgU3RvcC1XaXRoICduZWVkc19hY2snICdUaGUgQ0EgZGF0YWJhc2UgZG9lcyBub3Qgb3Blbiwgc28gd2hhdCB3YXMgcmV2b2tlZCBvciBpc3N1ZWQgc2luY2UgdGhlIGJhY2t1cCBjYW5ub3QgYmUgcmVhZCwgYW5kIHRoZSByZXN0b3JlIHdhcyBub3QgY29uZmlybWVkIHdpdGhvdXQgaXQuJyB9CiAgICBpZiAoLW5vdCBbYm9vbF0kZm5fb3V0LmRiT3BlbikgeyByZXR1cm4gJ1RoZSBkYXRhYmFzZSBkaWQgbm90IG9wZW47IG9ubHkgdGhlIHJldm9jYXRpb25zIEVhc3lSTU0gbWFkZSBhcmUgcmUtYXBwbGllZC4nIH0KICAgIHJldHVybiAoJycgKyBAKCRmbl9vdXQucmV2b2tlZCkuQ291bnQgKyAnIHJldm9rZWQgYW5kICcgKyBAKCRmbl9vdXQuaXNzdWVkKS5Db3VudCArICcgaXNzdWVkIHNpbmNlIHRoZSBiYWNrdXAuJykKfQpmdW5jdGlvbiBTdGVwLUNhU2FmZXR5Q29weSgkZm5fRSkgewogICAgJGZuX29wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICRmbl9kaXIgPSBKb2luLVBhdGggKEdldC1DYVdvcmtGb2xkZXIgJGZuX29wSWQpICdzYWZldHknCiAgICBpZiAoLW5vdCBbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ2RiT3BlbicpKSB7IHJldHVybiAnc2tpcHBlZDogdGhlIGxpdmUgZGF0YWJhc2UgZGlkIG5vdCBvcGVuLCBzbyB0aGVyZSBpcyBub3RoaW5nIHRvIGNvcHkuJyB9CiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGlyKSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fZGlyIC1SZWN1cnNlIC1Gb3JjZSB9CiAgICAkZm5fY2EgPSBKb2luLVBhdGggJGZuX2RpciAnY2EnCiAgICAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX2NhIC1Gb3JjZQogICAgJG51bGwgPSBCYWNrdXAtQ0FSb2xlU2VydmljZSAtUGF0aCAkZm5fY2EgLURhdGFiYXNlT25seSAtRm9yY2UKICAgIGlmICgtbm90IChFeHBvcnQtQ2FDb25maWcgKEpvaW4tUGF0aCAkZm5fZGlyICdjb25maWcucmVnJykpKSB7IFN0b3AtV2l0aCAnc2FmZXR5X2NvcHlfZmFpbGVkJyAnVGhlIENBIGNvbmZpZ3VyYXRpb24gY291bGQgbm90IGJlIGNvcGllZC4nIH0KICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoIChKb2luLVBhdGggJGZuX2NhICdEYXRhQmFzZScpIC1GaWx0ZXIgJyouZWRiJyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgU3RvcC1XaXRoICdzYWZldHlfY29weV9mYWlsZWQnICdUaGUgc2FmZXR5IGNvcHkgb2YgdGhlIGRhdGFiYXNlIGlzIGVtcHR5LicgfQogICAgU2V0LUNhRmllbGQgJGZuX29wSWQgJ2hhc1NhZmV0eScgJHRydWUKICAgIHJldHVybiAnVGhlIGRhdGFiYXNlIGFuZCB0aGUgY29uZmlndXJhdGlvbiBhcmUgY29waWVkLicKfQpmdW5jdGlvbiBTdGVwLUNhU3RvcCgkZm5fRSkgewogICAgJGZuX29wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICRmbl9tb2RlID0gR2V0LUNhU2VydmljZU1vZGUKICAgIGlmIChbc3RyaW5nXShHZXQtUHJvcCAkZm5fRSAnc3RhcnRNb2RlJykgLWVxICcnKSB7IFNldC1DYUZpZWxkICRmbl9vcElkICdzdGFydE1vZGUnICRmbl9tb2RlIH0KICAgIFNldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLVN0YXJ0dXBUeXBlIE1hbnVhbAogICAgU3RvcC1DYVNlcnZpY2UKICAgIHJldHVybiAnQ2VydGlmaWNhdGUgU2VydmljZXMgaXMgc3RvcHBlZCBhbmQgc2V0IHRvIHN0YXJ0IGJ5IGhhbmQgdW50aWwgdGhlIHJlc3RvcmUgZW5kcy4nCn0KZnVuY3Rpb24gU3RlcC1DYVJlc3RvcmVEYigkZm5fRSkgewogICAgJGZuX2RiID0gSm9pbi1QYXRoIChHZXQtQ2FXb3JrRm9sZGVyIChbc3RyaW5nXSRmbl9FLm9wSWQpKSAnZGInCiAgICAkbnVsbCA9IFJlc3RvcmUtQ0FSb2xlU2VydmljZSAtUGF0aCAkZm5fZGIgLURhdGFiYXNlT25seSAtRm9yY2UKICAgIHJldHVybiAnVGhlIGRhdGFiYXNlIGlzIHJlc3RvcmVkLicKfQpmdW5jdGlvbiBTdGVwLUNhUmVzdG9yZUNvbmZpZygkZm5fRSkgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggKEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAoW3N0cmluZ10kZm5fRS5vcElkKSkgJ3BhcnRzJykgJ2NvbmZpZy5yZWcnCiAgICBpZiAoLW5vdCAoSW1wb3J0LUNhQ29uZmlnICRmbl9maWxlKSkgeyBTdG9wLVdpdGggJ2NvbmZpZ19pbXBvcnRfZmFpbGVkJyAnVGhlIENBIGNvbmZpZ3VyYXRpb24gY291bGQgbm90IGJlIGltcG9ydGVkLicgfQogICAgU2V0LUNhRmllbGQgKFtzdHJpbmddJGZuX0Uub3BJZCkgJ2NvbmZpZ1Jlc3RvcmVkJyAkdHJ1ZQogICAgcmV0dXJuICdUaGUgY29uZmlndXJhdGlvbiBpcyByZXN0b3JlZC4nCn0KZnVuY3Rpb24gU3RlcC1DYVN0YXJ0KCRmbl9FKSB7CiAgICBTdGFydC1DYVNlcnZpY2UKICAgICMgdGhlIHNlcnZpY2UgcnVucyBiZWZvcmUgaXRzIGRhdGFiYXNlIGFuc3dlcnM6IHdhaXQgZm9yIGl0ICh0aGUgbmV4dCBzdGVwcyByZWFkIGFuZCBjaGFuZ2UgaXQpCiAgICAkZm5fY2ZnID0gR2V0LUNhQ29uZmlnU3RyaW5nIChHZXQtQ2FTdGF0ZSkKICAgICRmbl91bnRpbCA9IFtkYXRldGltZV06OlV0Y05vdy5BZGRTZWNvbmRzKDMwMCkKICAgIHdoaWxlICgkbnVsbCAtZXEgKEdldC1DYVJvd3MgJGZuX2NmZyBAKCdSZXF1ZXN0SUQnKSBAKCxAKCdSZXF1ZXN0SUQnLCAxLCAxKSkpKSB7CiAgICAgICAgaWYgKFtkYXRldGltZV06OlV0Y05vdyAtZ3QgJGZuX3VudGlsKSB7IFN0b3AtV2l0aCAnZGF0YWJhc2VfY2xvc2VkJyAnVGhlIENBIGRhdGFiYXNlIGRpZCBub3Qgb3BlbiBhZnRlciB0aGUgc2VydmljZSBzdGFydGVkLicgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDMKICAgIH0KICAgIHJldHVybiAnQ2VydGlmaWNhdGUgU2VydmljZXMgaXMgcnVubmluZy4nCn0KZnVuY3Rpb24gU3RlcC1DYVJlYXBwbHkoJGZuX0UpIHsKICAgICRmbl9vcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAkZm5fY2EgPSBHZXQtQ2FTdGF0ZQogICAgJGZuX2NmZyA9IEdldC1DYUNvbmZpZ1N0cmluZyAkZm5fY2EKICAgICRmbl9kaXIgPSBHZXQtQ2FXb3JrRm9sZGVyICRmbl9vcElkCiAgICAkZm5fY29sID0gW0lPLkZpbGVdOjpSZWFkQWxsVGV4dCgoSm9pbi1QYXRoICRmbl9kaXIgJ2NvbGxlY3QuanNvbicpKQogICAgJGZuX2MgPSBDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAkZm5fY29sCiAgICAkZm5faW1wb3J0ZWQgPSAwCiAgICAkZm5fcmV2b2tlZE4gPSAwCiAgICAkZm5fZmFpbGVkID0gQCgpCiAgICAjIHRoZSBjZXJ0aWZpY2F0ZXMgaXNzdWVkIHNpbmNlIHRoZSBiYWNrdXAgdGhhdCB0aGUgcmVzdG9yZWQgZGF0YWJhc2UgZG9lcyBub3QgaGF2ZQogICAgZm9yZWFjaCAoJGZuX2kgaW4gQChHZXQtUHJvcCAkZm5fYyAnaXNzdWVkJykpIHsKICAgICAgICAkZm5fc2VyaWFsID0gW3N0cmluZ10kZm5faQogICAgICAgIGlmICgkZm5fc2VyaWFsIC1ub3RtYXRjaCAnXlswLTlhLWZdezIsNDB9JCcpIHsgY29udGludWUgfQogICAgICAgICRmbl9yb3dzID0gR2V0LUNhUm93cyAkZm5fY2ZnIEAoJ1NlcmlhbE51bWJlcicpIEAoLEAoJ1NlcmlhbE51bWJlcicsIDEsICRmbl9zZXJpYWwpKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3Jvd3MpIHsgJGZuX2ZhaWxlZCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAkZm5fc2VyaWFsOyB3aHkgPSAnZGF0YWJhc2VfY2xvc2VkJyB9OyBjb250aW51ZSB9CiAgICAgICAgaWYgKEAoJGZuX3Jvd3MpLkNvdW50IC1ndCAwKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9kaXIgJ2lzc3VlZCcpICgkZm5fc2VyaWFsICsgJy5jZXInKQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsICRmbl9jZmcsICctaW1wb3J0Y2VydCcsICRmbl9maWxlKQogICAgICAgICAgICBpZiAoJGZuX3IuQ29kZSAtZXEgMCkgeyAkZm5faW1wb3J0ZWQrKyB9IGVsc2UgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdpbXBvcnRfZmFpbGVkJyB9IH0KICAgICAgICB9IGNhdGNoIHsgJGZuX2ZhaWxlZCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAkZm5fc2VyaWFsOyB3aHkgPSAnaW1wb3J0X2ZhaWxlZCcgfSB9CiAgICB9CiAgICAjIGV2ZXJ5IHJldm9jYXRpb24gbWFkZSBzaW5jZSB0aGUgYmFja3VwOiB0aGUgb25lcyByZWFkIGZyb20gdGhlIGxpdmUgZGF0YWJhc2UsIHRoZW4gdGhlIG9uZXMgRWFzeVJNTSBtYWRlIGl0c2VsZgogICAgJGZuX3dhbnQgPSBbb3JkZXJlZF1Ae30KICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoR2V0LVByb3AgJGZuX2MgJ3Jldm9rZWQnKSkgeyAkZm5fd2FudFtbc3RyaW5nXSRmbl9yLnNlcmlhbF0gPSBbaW50XSRmbl9yLnJlYXNvbiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKEdldC1Qcm9wICRmbl9FICdrbm93bicpKSB7CiAgICAgICAgJGZuX3MgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2sgJ3NlcmlhbCcpKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3MgLW1hdGNoICdeWzAtOWEtZl17Miw0MH0kJyAtYW5kIC1ub3QgJGZuX3dhbnQuQ29udGFpbnMoJGZuX3MpKSB7ICRmbl93YW50WyRmbl9zXSA9IChHZXQtQ2FSZXZvY2F0aW9uQ29kZSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2sgJ3JlYXNvbicpKSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3NlcmlhbCBpbiBAKCRmbl93YW50LktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9zZXJpYWwgLW5vdG1hdGNoICdeWzAtOWEtZl17Miw0MH0kJykgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3Jvd3MgPSBHZXQtQ2FSb3dzICRmbl9jZmcgQCgnU2VyaWFsTnVtYmVyJywgJ0Rpc3Bvc2l0aW9uJykgQCgsQCgnU2VyaWFsTnVtYmVyJywgMSwgJGZuX3NlcmlhbCkpCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fcm93cykgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdkYXRhYmFzZV9jbG9zZWQnIH07IGNvbnRpbnVlIH0KICAgICAgICBpZiAoQCgkZm5fcm93cykuQ291bnQgLWVxIDApIHsgJGZuX2ZhaWxlZCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAkZm5fc2VyaWFsOyB3aHkgPSAnbm90X2luX2RhdGFiYXNlJyB9OyBjb250aW51ZSB9CiAgICAgICAgaWYgKFtpbnRdJGZuX3Jvd3NbMF1bJ0Rpc3Bvc2l0aW9uJ10gLWVxIDIxKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fciA9IEludm9rZS1DYUNlcnR1dGlsIEAoJy1jb25maWcnLCAkZm5fY2ZnLCAnLXJldm9rZScsICRmbl9zZXJpYWwsIFtzdHJpbmddJGZuX3dhbnRbJGZuX3NlcmlhbF0pCiAgICAgICAgaWYgKCRmbl9yLkNvZGUgLWVxIDApIHsgJGZuX3Jldm9rZWROKysgfSBlbHNlIHsgJGZuX2ZhaWxlZCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAkZm5fc2VyaWFsOyB3aHkgPSAncmV2b2tlX2ZhaWxlZCcgfSB9CiAgICB9CiAgICAkZm5fcmVzID0gW3BzY3VzdG9tb2JqZWN0XVtvcmRlcmVkXUB7IGltcG9ydGVkID0gJGZuX2ltcG9ydGVkOyByZXZva2VkID0gJGZuX3Jldm9rZWROOyBmYWlsZWQgPSBAKCRmbl9mYWlsZWQpOyBub3RlID0gJ0EgY2VydGlmaWNhdGUgcmV2b2tlZCBhZ2FpbiBoZXJlIHNob3dzIHRoZSB0aW1lIG9mIHRoZSByZXN0b3JlIGFzIGl0cyByZXZvY2F0aW9uIGRhdGUuJyB9CiAgICBTZXQtQ2FGaWVsZCAkZm5fb3BJZCAncmVhcHBsaWVkJyAkZm5fcmVzCiAgICBpZiAoJGZuX2ZhaWxlZC5Db3VudCAtZ3QgMCkgeyBTdG9wLVdpdGggJ3JlYXBwbHlfaW5jb21wbGV0ZScgKCcnICsgJGZuX2ZhaWxlZC5Db3VudCArICcgY2VydGlmaWNhdGVzIGNvdWxkIG5vdCBiZSBwdXQgYmFjayBhcyB0aGV5IHdlcmUuJykgfQogICAgcmV0dXJuICgnJyArICRmbl9pbXBvcnRlZCArICcgaW1wb3J0ZWQgYW5kICcgKyAkZm5fcmV2b2tlZE4gKyAnIHJldm9rZWQgYWdhaW4uJykKfQpmdW5jdGlvbiBTdGVwLUNhVGVtcGxhdGVzKCRmbl9FKSB7CiAgICAkZm5fY2EgPSBHZXQtQ2FTdGF0ZQogICAgaWYgKC1ub3QgJGZuX2NhLkVudGVycHJpc2UpIHsgcmV0dXJuICdza2lwcGVkOiBhIHN0YW5kYWxvbmUgQ0EgaGFzIG5vIHRlbXBsYXRlcy4nIH0KICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChKb2luLVBhdGggKEdldC1DYVdvcmtGb2xkZXIgKFtzdHJpbmddJGZuX0Uub3BJZCkpICdwYXJ0cycpICd0ZW1wbGF0ZXMuanNvbicKICAgICRmbl93YW50ID0gQCgoQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgKFtJTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX2ZpbGUpKSkucHVibGlzaGVkKQogICAgJGZuX2hhdmUgPSBAKEdldC1DYVB1Ymxpc2hlZFRlbXBsYXRlcykKICAgICRmbl9hZGRlZCA9IDAKICAgICRmbl9mYWlsZWQgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl90IGluICRmbl93YW50KSB7CiAgICAgICAgJGZuX25hbWUgPSBbc3RyaW5nXSRmbl90CiAgICAgICAgaWYgKCRmbl9uYW1lIC1ub3RtYXRjaCAnXltBLVphLXowLTldW0EtWmEtejAtOSBfLi1dezAsNjN9JCcgLW9yICRmbl9oYXZlIC1jb250YWlucyAkZm5fbmFtZSkgeyBjb250aW51ZSB9CiAgICAgICAgdHJ5IHsgQWRkLUNBVGVtcGxhdGUgLU5hbWUgJGZuX25hbWUgLUZvcmNlIC1FcnJvckFjdGlvbiBTdG9wOyAkZm5fYWRkZWQrKyB9IGNhdGNoIHsgJGZuX2ZhaWxlZCArPSAkZm5fbmFtZSB9CiAgICB9CiAgICBpZiAoJGZuX2ZhaWxlZC5Db3VudCAtZ3QgMCkgeyBTZXQtQ2FGaWVsZCAoW3N0cmluZ10kZm5fRS5vcElkKSAndGVtcGxhdGVzRmFpbGVkJyBAKCRmbl9mYWlsZWQpIH0KICAgIHJldHVybiAoJycgKyAkZm5fYWRkZWQgKyAnIHRlbXBsYXRlcyBwdWJsaXNoZWQgYWdhaW4sICcgKyAkZm5fZmFpbGVkLkNvdW50ICsgJyBjb3VsZCBub3QgYmUuJykKfQpmdW5jdGlvbiBTdGVwLUNhQ3JsKCRmbl9FKSB7CiAgICAkZm5fY2EgPSBHZXQtQ2FTdGF0ZQogICAgJGZuX2NmZyA9IEdldC1DYUNvbmZpZ1N0cmluZyAkZm5fY2EKICAgICRmbl90YXJnZXQgPSBHZXQtUHJvcCAkZm5fRSAncHJlQ3JsJwogICAgJGZuX2xpbWl0ID0gW2ludF0oR2V0LVByb3AgJGZuX0UgJ21heENybEdhcCcpICsgNQogICAgJGZuX2kgPSAwCiAgICB3aGlsZSAoJHRydWUpIHsKICAgICAgICAkZm5fciA9IEludm9rZS1DYUNlcnR1dGlsIEAoJy1jb25maWcnLCAkZm5fY2ZnLCAnLUNSTCcpCiAgICAgICAgaWYgKCRmbl9yLkNvZGUgLW5lIDApIHsgU3RvcC1XaXRoICdjcmxfZmFpbGVkJyAnVGhlIENBIGRpZCBub3QgcHVibGlzaCB0aGUgcmV2b2NhdGlvbiBsaXN0LicgfQogICAgICAgICRmbl9pKysKICAgICAgICAkZm5fbm93ID0gR2V0LUNhQ3JsTnVtYmVyCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fdGFyZ2V0IC1vciAkbnVsbCAtZXEgJGZuX25vdyAtb3IgJGZuX25vdyAtZ3QgW2ludDY0XSRmbl90YXJnZXQpIHsgcmV0dXJuICgnVGhlIHJldm9jYXRpb24gbGlzdCBpcyBwdWJsaXNoZWQgKG51bWJlciAnICsgJGZuX25vdyArICcpLicpIH0KICAgICAgICBpZiAoJGZuX2kgLWdlICRmbl9saW1pdCkgeyBTdG9wLVdpdGggJ2NybF9udW1iZXInICdUaGUgcmV2b2NhdGlvbiBsaXN0IG51bWJlciBkaWQgbm90IG1vdmUgYWJvdmUgdGhlIG51bWJlciBpdCBoYWQgYmVmb3JlIHRoZSByZXN0b3JlLicgfQogICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDEKICAgIH0KfQpmdW5jdGlvbiBTdGVwLUNhVmVyaWZ5KCRmbl9FKSB7CiAgICBSZXN0b3JlLUNhU2VydmljZU1vZGUgJGZuX0UKICAgIGlmICgtbm90IChUZXN0LUNhU2VydmljZVJ1bm5pbmcpKSB7IFN0b3AtV2l0aCAnY2Ffbm90X3J1bm5pbmcnICdDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyBpcyBub3QgcnVubmluZy4nIH0KICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICAkZm5fciA9IEludm9rZS1DYUNlcnR1dGlsIEAoJy1jb25maWcnLCAoR2V0LUNhQ29uZmlnU3RyaW5nICRmbl9jYSksICctcGluZycpCiAgICBpZiAoJGZuX3IuQ29kZSAtbmUgMCkgeyBTdG9wLVdpdGggJ2NhX25vdF9hbnN3ZXJpbmcnICdUaGUgQ0EgZG9lcyBub3QgYW5zd2VyLicgfQogICAgcmV0dXJuICdDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyBydW5zIGFuZCBhbnN3ZXJzOyBpdHMgc3RhcnQgdHlwZSBpcyBiYWNrLicKfQpmdW5jdGlvbiBJbnZva2UtQ2FTdGVwTmFtZWQoW3N0cmluZ10kZm5fTmFtZSwgJGZuX0UpIHsKICAgIHN3aXRjaCAoJGZuX05hbWUpIHsKICAgICAgICAncHJlcGFyZScgeyByZXR1cm4gKFN0ZXAtQ2FQcmVwYXJlICRmbl9FKSB9CiAgICAgICAgJ2NvbGxlY3QnIHsgcmV0dXJuIChTdGVwLUNhQ29sbGVjdCAkZm5fRSkgfQogICAgICAgICdzYWZldHlfY29weScgeyByZXR1cm4gKFN0ZXAtQ2FTYWZldHlDb3B5ICRmbl9FKSB9CiAgICAgICAgJ3N0b3AnIHsgcmV0dXJuIChTdGVwLUNhU3RvcCAkZm5fRSkgfQogICAgICAgICdyZXN0b3JlX2RiJyB7IHJldHVybiAoU3RlcC1DYVJlc3RvcmVEYiAkZm5fRSkgfQogICAgICAgICdyZXN0b3JlX2NvbmZpZycgeyByZXR1cm4gKFN0ZXAtQ2FSZXN0b3JlQ29uZmlnICRmbl9FKSB9CiAgICAgICAgJ3N0YXJ0JyB7IHJldHVybiAoU3RlcC1DYVN0YXJ0ICRmbl9FKSB9CiAgICAgICAgJ3JlYXBwbHknIHsgcmV0dXJuIChTdGVwLUNhUmVhcHBseSAkZm5fRSkgfQogICAgICAgICd0ZW1wbGF0ZXMnIHsgcmV0dXJuIChTdGVwLUNhVGVtcGxhdGVzICRmbl9FKSB9CiAgICAgICAgJ2NybCcgeyByZXR1cm4gKFN0ZXAtQ2FDcmwgJGZuX0UpIH0KICAgICAgICAndmVyaWZ5JyB7IHJldHVybiAoU3RlcC1DYVZlcmlmeSAkZm5fRSkgfQogICAgfQogICAgU3RvcC1XaXRoICd1bmtub3duX3N0ZXAnICdUaGlzIHN0ZXAgaXMgbm90IGtub3duLicKfQojIEEgc3RlcCB0aGF0IGlzIG5vdCBhc2tlZCBmb3IgaXMgc2tpcHBlZC4KZnVuY3Rpb24gVGVzdC1DYVN0ZXBXYW50ZWQoW3N0cmluZ10kZm5fTmFtZSwgJGZuX0UpIHsKICAgIGlmICgkZm5fTmFtZSAtZXEgJ3Jlc3RvcmVfY29uZmlnJykgeyByZXR1cm4gW2Jvb2xdKEdldC1Qcm9wICRmbl9FICdyZXN0b3JlQ29uZmlnJykgfQogICAgaWYgKCRmbl9OYW1lIC1lcSAndGVtcGxhdGVzJykgeyByZXR1cm4gW2Jvb2xdKEdldC1Qcm9wICRmbl9FICdyZXN0b3JlVGVtcGxhdGVzJykgfQogICAgcmV0dXJuICR0cnVlCn0KCiMgLS0tLSBlbmRpbmcgLS0tLQojIFdoYXQgcmVtYWlucyBvZiBhIHJlc3RvcmUgdGhhdCBpcyBvdmVyOiB0aGUgdGFzaydzIGZvbGRlciAodW5sZXNzIGEgcGVyc29uIG5lZWRzIHdoYXQgaXMgaW4gaXQpIGFuZCB0aGUgdGFzayBpdHNlbGYuIFRoZSB0YXNrIGdvZXMgbGFzdCwKIyBzaW5jZSByZW1vdmluZyBpdCBjYW4gZW5kIHRoaXMgcHJvY2Vzcy4KZnVuY3Rpb24gQ29tcGxldGUtQ2FSZXN0b3JlKFtzdHJpbmddJGZuX09wSWQsIFtib29sXSRmbl9LZWVwRm9sZGVyKSB7CiAgICBpZiAoLW5vdCAkZm5fS2VlcEZvbGRlcikgewogICAgICAgICRmbl9kaXIgPSBHZXQtQ2FXb3JrRm9sZGVyICRmbl9PcElkCiAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2RpcikgeyB0cnkgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2RpciAtUmVjdXJzZSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRudWxsID0gJF8gfSB9CiAgICB9CiAgICB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2FUYXNrTmFtZSAkZm5fT3BJZCkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KfQojIFB1dHMgdGhlIENBIGJhY2sgYXMgaXQgd2FzIGJlZm9yZSB0aGUgcmVzdG9yZSBiZWdhbiBhbmQgZW5kcyAiZmFpbGVkIjogdGhlIHN0YXJ0IHR5cGUgYW5kLCBpZiBpdCByYW4sIHRoZSBzZXJ2aWNlLgpmdW5jdGlvbiBTdG9wLUNhRmFpbGVkKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0NvZGUsIFtzdHJpbmddJGZuX01lc3NhZ2UpIHsKICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICB0cnkgeyBSZXN0b3JlLUNhU2VydmljZU1vZGUgJGZuX2UgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgdHJ5IHsgUmVzdG9yZS1DYVNlcnZpY2VSdW4gJGZuX2UgfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgQ2xvc2UtQ2FFbnRyeSAkZm5fT3BJZCAnZmFpbGVkJyAkZm5fQ29kZSAkZm5fTWVzc2FnZQogICAgQ29tcGxldGUtQ2FSZXN0b3JlICRmbl9PcElkICRmYWxzZQp9CiMgVGhlIHNhZmV0eSBjb3B5IGdvZXMgYmFjayAoZGF0YWJhc2UsIGFuZCB0aGUgY29uZmlndXJhdGlvbiB3aGVuIGl0IHdhcyBjaGFuZ2VkKSwgdGhlIHN0YXJ0IHR5cGUgZ29lcyBiYWNrLCBhbmQgQ2VydFN2YyBzdGFydHMuCmZ1bmN0aW9uIEludm9rZS1DYVJvbGxiYWNrKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0NhdXNlLCBbc3RyaW5nXSRmbl9DYXVzZU1lc3NhZ2UpIHsKICAgICRmbl9teCA9IExvY2stQ2EKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxIChHZXQtUHJvcCAkZm5fZSAncm9sbGJhY2snKSkgewogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAncm9sbGJhY2snIChbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgY2F1c2UgPSAkZm5fQ2F1c2U7IG1lc3NhZ2UgPSAkZm5fQ2F1c2VNZXNzYWdlOyBhdCA9IChHZXQtTm93VGV4dCkgfSkKICAgICAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgICAgIH0KICAgIH0gZmluYWxseSB7IFVubG9jay1DYSAkZm5fbXggfQogICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICRmbl9kaXIgPSBHZXQtQ2FXb3JrRm9sZGVyICRmbl9PcElkCiAgICBpZiAoLW5vdCBbYm9vbF0oR2V0LVByb3AgJGZuX2UgJ2hhc1NhZmV0eScpKSB7CiAgICAgICAgIyBub3RoaW5nIHdhcyBjb3BpZWQgYmVmb3JlIHRoZSBjaGFuZ2UgKHRoZSBsaXZlIGRhdGFiYXNlIGRpZCBub3Qgb3Blbik6IHRoZSBDQSBpcyBsZWZ0IGFzIGl0IGlzIGFuZCBhIHBlcnNvbiBpcyB0b2xkCiAgICAgICAgdHJ5IHsgUmVzdG9yZS1DYVNlcnZpY2VNb2RlICRmbl9lOyBSZXN0b3JlLUNhU2VydmljZVJ1biAkZm5fZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgQ2xvc2UtQ2FFbnRyeSAkZm5fT3BJZCAnZmFpbGVkJyAncm9sbGJhY2tfaW1wb3NzaWJsZScgJ1RoZSByZXN0b3JlIGZhaWxlZCBhbmQgdGhlcmUgd2FzIG5vIHNhZmV0eSBjb3B5IHRvIGdvIGJhY2sgdG8uJwogICAgICAgIENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkdHJ1ZQogICAgICAgIHJldHVybgogICAgfQogICAgdHJ5IHsKICAgICAgICBTdG9wLUNhU2VydmljZQogICAgICAgICRudWxsID0gUmVzdG9yZS1DQVJvbGVTZXJ2aWNlIC1QYXRoIChKb2luLVBhdGggKEpvaW4tUGF0aCAkZm5fZGlyICdzYWZldHknKSAnY2EnKSAtRGF0YWJhc2VPbmx5IC1Gb3JjZQogICAgICAgIGlmIChbYm9vbF0oR2V0LVByb3AgJGZuX2UgJ2NvbmZpZ1Jlc3RvcmVkJykgLW9yIFtib29sXShHZXQtUHJvcCAkZm5fZSAncmVzdG9yZUNvbmZpZycpKSB7CiAgICAgICAgICAgICRmbl9jZmcgPSBKb2luLVBhdGggKEpvaW4tUGF0aCAkZm5fZGlyICdzYWZldHknKSAnY29uZmlnLnJlZycKICAgICAgICAgICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2NmZykgeyBpZiAoLW5vdCAoSW1wb3J0LUNhQ29uZmlnICRmbl9jZmcpKSB7IFN0b3AtV2l0aCAncm9sbGJhY2tfZmFpbGVkJyAnVGhlIENBIGNvbmZpZ3VyYXRpb24gY291bGQgbm90IGJlIHB1dCBiYWNrLicgfSB9CiAgICAgICAgfQogICAgICAgIFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSAkZm5fZQogICAgICAgIFJlc3RvcmUtQ2FTZXJ2aWNlUnVuICRmbl9lCiAgICAgICAgJGZuX3dhcyA9IEdldC1Qcm9wICRmbl9lICd3YXNSdW5uaW5nJwogICAgICAgIGlmICgoJG51bGwgLWVxICRmbl93YXMgLW9yIFtib29sXSRmbl93YXMpIC1hbmQgLW5vdCAoVGVzdC1DYVNlcnZpY2VSdW5uaW5nKSkgeyBTdG9wLVdpdGggJ3JvbGxiYWNrX2ZhaWxlZCcgJ0NlcnRpZmljYXRlIFNlcnZpY2VzIGRpZCBub3Qgc3RhcnQgYWZ0ZXIgdGhlIHJvbGxiYWNrLicgfQogICAgfSBjYXRjaCB7CiAgICAgICAgJGZuX3ggPSBHZXQtQ2FFcnJvclBhcnRzICRfCiAgICAgICAgQ2xvc2UtQ2FFbnRyeSAkZm5fT3BJZCAnZmFpbGVkJyAncm9sbGJhY2tfZmFpbGVkJyAoJ1RoZSByZXN0b3JlIGZhaWxlZCBhbmQgc28gZGlkIGdvaW5nIGJhY2s6ICcgKyAkZm5feC5tZXNzYWdlICsgJyBUaGUgc2FmZXR5IGNvcHkgaXMgaW4gJyArICRmbl9kaXIgKyAnLicpCiAgICAgICAgQ29tcGxldGUtQ2FSZXN0b3JlICRmbl9PcElkICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdyb2xsZWRfYmFjaycgJGZuX0NhdXNlICRmbl9DYXVzZU1lc3NhZ2UKICAgIENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2UKfQoKIyAtLS0tIHRoZSBydW4gLS0tLQpmdW5jdGlvbiBJbnZva2UtQ2FSZXN0b3JlTWFpbihbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2FUYXNrTmFtZSAkZm5fT3BJZCkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH07IHJldHVybiB9CiAgICAkZm5fc3RhdGUgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fZSAnc3RhdGUnKQogICAgaWYgKC1ub3QgKFRlc3QtQ2FTdGF0ZU9wZW4gJGZuX3N0YXRlKSkgeyB0cnkgeyBVbnJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lIChHZXQtQ2FUYXNrTmFtZSAkZm5fT3BJZCkgLUNvbmZpcm06JGZhbHNlIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH07IHJldHVybiB9CiAgICAkZm5fZmlyc3QgPSBHZXQtQ2FGaXJzdE9wZW5TdGVwICRmbl9lCiAgICAkZm5fcmVzdW1lZCA9ICgkZm5fc3RhdGUgLW5lICdzdGFydGluZycpCiAgICBpZiAoJGZuX3Jlc3VtZWQpIHsKICAgICAgICAjIHRoZSBydW5uZXIgb3IgdGhlIGNvbXB1dGVyIHN0b3BwZWQgaW4gdGhlIG1pZGRsZTogd2hhdCB0aGUgZmlyc3Qgc3RlcCB0aGF0IGlzIG5vdCBkb25lIHNheXMgdG8gZG8KICAgICAgICAkZm5fbXggPSBMb2NrLUNhCiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICAgICAgU2V0LVByb3AgJGZuX2UgJ2ludGVycnVwdGVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICAgICAgU2V0LVByb3AgJGZuX2UgJ2ludGVycnVwdGVkQmVmb3JlJyAkZm5fZmlyc3QKICAgICAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgICAgIH0gZmluYWxseSB7IFVubG9jay1DYSAkZm5fbXggfQogICAgICAgIGlmICgkbnVsbCAtbmUgKEdldC1Qcm9wICRmbl9lICdyb2xsYmFjaycpKSB7IEludm9rZS1DYVJvbGxiYWNrICRmbl9PcElkIChbc3RyaW5nXSRmbl9lLnJvbGxiYWNrLmNhdXNlKSAoW3N0cmluZ10kZm5fZS5yb2xsYmFjay5tZXNzYWdlKTsgcmV0dXJuIH0KICAgICAgICBpZiAoJGZuX2ZpcnN0IC1lcSAnJykgeyBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdzdWNjZWVkZWQnICcnICcnOyBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJGZhbHNlOyByZXR1cm4gfQogICAgICAgIGlmICgkZm5fZmlyc3QgLWVxICdwcmVwYXJlJykgeyBTdG9wLUNhRmFpbGVkICRmbl9PcElkICdpbnRlcnJ1cHRlZCcgJ1RoZSByZXN0b3JlIHdhcyBpbnRlcnJ1cHRlZCBiZWZvcmUgYW55dGhpbmcgd2FzIGNoYW5nZWQuJzsgcmV0dXJuIH0KICAgICAgICBpZiAoJGZuX2ZpcnN0IC1lcSAnc3RvcCcpIHsgU3RvcC1DYUZhaWxlZCAkZm5fT3BJZCAnaW50ZXJydXB0ZWQnICdUaGUgcmVzdG9yZSB3YXMgaW50ZXJydXB0ZWQgd2hpbGUgQ2VydGlmaWNhdGUgU2VydmljZXMgd2FzIGJlaW5nIHN0b3BwZWQuIEl0IHdhcyBzdGFydGVkIGFnYWluLic7IHJldHVybiB9CiAgICAgICAgaWYgKCRmbl9maXJzdCAtZXEgJ3Jlc3RvcmVfZGInIC1vciAkZm5fZmlyc3QgLWVxICdyZXN0b3JlX2NvbmZpZycpIHsgSW52b2tlLUNhUm9sbGJhY2sgJGZuX09wSWQgJ2ludGVycnVwdGVkJyAnVGhlIHJlc3RvcmUgd2FzIGludGVycnVwdGVkIHdoaWxlIHRoZSBDQSB3YXMgc3RvcHBlZC4gVGhlIENBIHdhcyBwdXQgYmFjayBhcyBpdCB3YXMuJzsgcmV0dXJuIH0KICAgIH0KICAgICRmbl9teCA9IExvY2stQ2EKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICBTZXQtUHJvcCAkZm5fZSAnc3RhdGUnICdydW5uaW5nJwogICAgICAgIFdyaXRlLUNhRW50cnkgJGZuX2UKICAgIH0gZmluYWxseSB7IFVubG9jay1DYSAkZm5fbXggfQogICAgJGZuX2luY29tcGxldGUgPSAkZmFsc2UKICAgIGZvcmVhY2ggKCRmbl9uYW1lIGluIEAoR2V0LUNhU3RlcE5hbWVzKSkgewogICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICAgICAgJGZuX3N0ZXBTdGF0ZSA9ICcnCiAgICAgICAgZm9yZWFjaCAoJGZuX3MgaW4gQCgkZm5fZS5zdGVwcykpIHsgaWYgKFtzdHJpbmddJGZuX3MubmFtZSAtZXEgJGZuX25hbWUpIHsgJGZuX3N0ZXBTdGF0ZSA9IFtzdHJpbmddJGZuX3Muc3RhdGUgfSB9CiAgICAgICAgaWYgKCRmbl9zdGVwU3RhdGUgLWVxICdkb25lJyAtb3IgJGZuX3N0ZXBTdGF0ZSAtZXEgJ3NraXBwZWQnKSB7IGNvbnRpbnVlIH0KICAgICAgICBpZiAoLW5vdCAoVGVzdC1DYVN0ZXBXYW50ZWQgJGZuX25hbWUgJGZuX2UpKSB7IFNhdmUtQ2FTdGVwICRmbl9PcElkICRmbl9uYW1lICdza2lwcGVkJyAnTm90IGFza2VkIGZvci4nOyBjb250aW51ZSB9CiAgICAgICAgU2F2ZS1DYVN0ZXAgJGZuX09wSWQgJGZuX25hbWUgJ3J1bm5pbmcnICcnCiAgICAgICAgJGZuX25vdGUgPSAnJwogICAgICAgICRmbl9mYWlsZWQgPSAkbnVsbAogICAgICAgIGZvciAoJGZuX3RyeSA9IDE7ICRmbl90cnkgLWxlIDM7ICRmbl90cnkrKykgewogICAgICAgICAgICAkZm5fZmFpbGVkID0gJG51bGwKICAgICAgICAgICAgdHJ5IHsgJGZuX25vdGUgPSBbc3RyaW5nXShJbnZva2UtQ2FTdGVwTmFtZWQgJGZuX25hbWUgJGZuX2UpOyBicmVhayB9IGNhdGNoIHsgJGZuX2ZhaWxlZCA9IEdldC1DYUVycm9yUGFydHMgJF8gfQogICAgICAgICAgICAjIGEgc3RlcCB0aGF0IG9ubHkgcmVhZHMgb3IgcmVwZWF0cyBzYWZlbHkgaXMgdHJpZWQgYWdhaW47IHRoZSBvdGhlcnMgYXJlIG5vdAogICAgICAgICAgICBpZiAoJGZuX25hbWUgLW5lICdjcmwnIC1hbmQgJGZuX25hbWUgLW5lICd2ZXJpZnknIC1hbmQgJGZuX25hbWUgLW5lICdzdGFydCcpIHsgYnJlYWsgfQogICAgICAgICAgICBTdGFydC1TbGVlcCAtU2Vjb25kcyAxMAogICAgICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIH0KICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9mYWlsZWQpIHsgU2F2ZS1DYVN0ZXAgJGZuX09wSWQgJGZuX25hbWUgJ2RvbmUnICRmbl9ub3RlOyBjb250aW51ZSB9CiAgICAgICAgU2F2ZS1DYVN0ZXAgJGZuX09wSWQgJGZuX25hbWUgJ2ZhaWxlZCcgJGZuX2ZhaWxlZC5tZXNzYWdlCiAgICAgICAgc3dpdGNoICgkZm5fbmFtZSkgewogICAgICAgICAgICB7ICRfIC1lcSAncHJlcGFyZScgLW9yICRfIC1lcSAnY29sbGVjdCcgLW9yICRfIC1lcSAnc2FmZXR5X2NvcHknIC1vciAkXyAtZXEgJ3N0b3AnIH0geyBTdG9wLUNhRmFpbGVkICRmbl9PcElkICRmbl9mYWlsZWQuY29kZSAkZm5fZmFpbGVkLm1lc3NhZ2U7IHJldHVybiB9CiAgICAgICAgICAgIHsgJF8gLWVxICdyZXN0b3JlX2RiJyAtb3IgJF8gLWVxICdyZXN0b3JlX2NvbmZpZycgLW9yICRfIC1lcSAnc3RhcnQnIH0geyBJbnZva2UtQ2FSb2xsYmFjayAkZm5fT3BJZCAkZm5fZmFpbGVkLmNvZGUgJGZuX2ZhaWxlZC5tZXNzYWdlOyByZXR1cm4gfQogICAgICAgICAgICBkZWZhdWx0IHsgJGZuX2luY29tcGxldGUgPSAkdHJ1ZSB9CiAgICAgICAgfQogICAgfQogICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgIHRyeSB7IFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSAkZm5fZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBpZiAoJGZuX2luY29tcGxldGUpIHsKICAgICAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICdpbmNvbXBsZXRlJyAnVGhlIGRhdGFiYXNlIGlzIHJlc3RvcmVkIGFuZCBDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyBydW5zLCBidXQgYSBsYXRlciBzdGVwIGRpZCBub3QgZmluaXNoOyB0aGUgc3RlcHMgc2F5IHdoaWNoLicKICAgICAgICBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJGZhbHNlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdzdWNjZWVkZWQnICcnICcnCiAgICBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJGZhbHNlCn0KIyBUaGUgcnVubmVyJ3Mgd2hvbGUgcnVuLiBPbmx5IG9uZSBydW5uZXIgd29ya3MgYXQgYSB0aW1lIG9uIGEgY29tcHV0ZXIuCmZ1bmN0aW9uIEludm9rZS1DYVJlc3RvcmVSdW5uZXIoW3N0cmluZ10kZm5fT3BJZCkgewogICAgJGZuX214ID0gTmV3LU5hbWVkTXV0ZXggJ0dsb2JhbFxFYXN5Uk1NLUNBLVJ1bm5lcicKICAgICRmbl9nb3QgPSAkZmFsc2UKICAgIHRyeSB7ICRmbl9nb3QgPSAkZm5fbXguV2FpdE9uZSgwKSB9IGNhdGNoIFtTeXN0ZW0uVGhyZWFkaW5nLkFiYW5kb25lZE11dGV4RXhjZXB0aW9uXSB7ICRmbl9nb3QgPSAkdHJ1ZSB9CiAgICBpZiAoLW5vdCAkZm5fZ290KSB7ICRmbl9teC5EaXNwb3NlKCk7IHJldHVybiB9CiAgICB0cnkgeyBJbnZva2UtQ2FSZXN0b3JlTWFpbiAkZm5fT3BJZCB9IGZpbmFsbHkgewogICAgICAgIHRyeSB7ICRmbl9teC5SZWxlYXNlTXV0ZXgoKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICAgICAgJGZuX214LkRpc3Bvc2UoKQogICAgfQp9CgojIFRoZSB0YXNrJ3MgY29tbWFuZCBzZXRzICRDYU9wSWQgYmVmb3JlIHRoaXMgZmlsZSBydW5zLgpJbnZva2UtQ2FSZXN0b3JlUnVubmVyICRDYU9wSWQK'))
$CaRunSha = '8dcb23ce3f2a90e2dd57b5f090f92fc0530e404eb1258e4e7a123a3f49fa3c3f'

# @runner
try {
    $data = Invoke-CaRestoreStart $p $CaRunText $CaRunSha
    Write-Result $true $data $null $null
} catch {
    Stop-ForCaError $_ @()
}
