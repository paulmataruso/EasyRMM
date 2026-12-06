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
        $fn_parts += [ordered]@{ name = $fn_n; size = [int64](Get-Prop $fn_x 'size'); sha256 = ([string](Get-Prop $fn_x 'sha256')).ToLowerInvariant() }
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
    $fn_dbOpen = ($null -ne (Get-CaRows (Get-CaConfigString $fn_ca) @('RequestID') @(@('RequestID', 1, 1))))
    if (-not $fn_dbOpen -and -not $fn_ack) { Stop-With 'needs_ack' 'The CA database does not open, so what was revoked or issued since the backup cannot be read. Confirm that the restore may go on without it.' }
    $fn_need = ($fn_sum * 4) + ((Get-CaDbBytes $fn_ca) * 2) + [int64]268435456
    if ((Get-FreeBytes (Get-HostRunFolder 'CA')) -lt $fn_need) { Stop-With 'low_disk' 'There is not enough free disk space on this computer for the restore.' }

    # the entry, the folder, the parts, the runner and its task
    $fn_state = Get-HostRunFolderState 'CA'
    if ($fn_state -eq 'missing') { New-HostRunFolder 'CA'; $fn_state = Get-HostRunFolderState 'CA' }
    if ($fn_state -ne 'ok') { Stop-With 'runner_unavailable' 'The folder for the restore is not protected as it must be; it was not changed.' }
    $fn_file = Get-CaRunnerFile $fn_RunSha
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
        if ($null -ne $fn_x -and [string](Get-Prop $fn_x 'state') -ne 'starting') { Remove-CaOldRecords $fn_file; return [ordered]@{ started = $true; opId = $fn_opId } }
        Start-Sleep -Milliseconds 500
    }
    Remove-CaStartup $fn_opId
    Stop-With 'runner_unavailable' 'The restore task did not start; nothing was changed.'
}

$CaRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('U2V0LVN0cmljdE1vZGUgLVZlcnNpb24gTGF0ZXN0CiRFcnJvckFjdGlvblByZWZlcmVuY2UgPSAnU3RvcCcKZnVuY3Rpb24gU3RvcC1XaXRoKCRjb2RlLCAkbWVzc2FnZSkgeyB0aHJvdyAoJ0VBU1lSTU0tU1RPUCAnICsgJGNvZGUgKyAnOiAnICsgJG1lc3NhZ2UpIH0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIGhvc3RydW4gKEFEUi0wMTAxLCBkb2NzL25vdGVzL2ZlYXQtaG9zdHJ1bi5tZCk6IHdoYXQgYSBtb2R1bGUgbmVlZHMgdG8gcnVuIHNvbWV0aGluZyBvbiBhIGNvbXB1dGVyIHRoYXQgc3Vydml2ZXMgdGhlIGFnZW50LCB0aGUKIyBzZXJ2ZXIgYW5kIGEgcmVzdGFydC4gQSBqb3VybmFsIGluIHRoZSByZWdpc3RyeSAob25lIEpTT04gdmFsdWUgcGVyIGVudHJ5LCB3cml0dGVuIGFuZCBmbHVzaGVkIHVuZGVyIGEgbWFjaGluZS13aWRlIG11dGV4KSwgYQojIHByb3RlY3RlZCBmb2xkZXIgZm9yIHRoZSBmaWxlcyBhIFNZU1RFTSBzY2hlZHVsZWQgdGFzayBydW5zLCBhbmQgdGhhdCB0YXNrLiBFYWNoIGhlbHBlciB0YWtlcyBhIFJPT1QgbmFtZTogSHlwZXJWICh0aGUgSHlwZXItVgojIHJ1bm5lciksIENoYW5nZSAoa2VlcC1vci1yZXZlcnQgb2YgYSBjaGFuZ2UsIGNoYW5nZS50eHQpIG9yIENBIChhbiBBRCBDUyByZXN0b3JlKS4gVGhlIHJvb3QgbmFtZXMgdGhlIHJlZ2lzdHJ5IGtleQojIEhLTE06XFNPRlRXQVJFXEVhc3lSTU1cPFJvb3Q+IGFuZCB0aGUgZm9sZGVyICVQcm9ncmFtRmlsZXMlXEVhc3lSTU1cPFJvb3Q+LgojCiMgVGhlIG1vZHVsZSB0aGF0IGluY2x1ZGVzIHRoaXMgZmlsZSBwcm92aWRlcyBTdG9wLVdpdGggKGl0IGVuZHMgdGhlIHNjcmlwdCB3aXRoIGEgcmVmdXNhbCkuIENhbGwgdGhlc2UgZnVuY3Rpb25zIHdpdGggcG9zaXRpb25hbAojIGFyZ3VtZW50cyBvbmx5OiBnZW4uc2ggcmVuYW1lcyB0aGUgdmFyaWFibGVzIG9mIHRoaXMgZmlsZSwgcGFyYW1ldGVyIG5hbWVzIGluY2x1ZGVkIChob3N0cnVuL3ByZWZpeC5weSkuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQoKZnVuY3Rpb24gR2V0LVByb3AoJGZuX28sICRmbl9uYW1lKSB7CiAgICBpZiAoJG51bGwgLW5lICRmbl9vIC1hbmQgJG51bGwgLW5lICRmbl9vLlBTT2JqZWN0LlByb3BlcnRpZXNbJGZuX25hbWVdKSB7IHJldHVybiAkZm5fby4kZm5fbmFtZSB9CiAgICByZXR1cm4gJG51bGwKfQoKZnVuY3Rpb24gR2V0LU5vd1RleHQgewogICAgcmV0dXJuIFtkYXRldGltZV06OlV0Y05vdy5Ub1N0cmluZygneXl5eS1NTS1kZFRISDptbTpzcy5mZmZaJywgW1N5c3RlbS5HbG9iYWxpemF0aW9uLkN1bHR1cmVJbmZvXTo6SW52YXJpYW50Q3VsdHVyZSkKfQojIEEgdGltZSBmcm9tIHRoZSBqb3VybmFsICh0ZXh0LCBvciBhIGRhdGUgd2hlbiBQb3dlclNoZWxsIDcgYWxyZWFkeSBtYWRlIG9uZSkgYXMgVVRDLCBvciAkbnVsbCBmb3Igbm90aGluZy4KZnVuY3Rpb24gQ29udmVydFRvLVV0Y1RpbWUoJGZuX3YpIHsKICAgIGlmICgkbnVsbCAtZXEgJGZuX3YgLW9yIFtzdHJpbmddJGZuX3YgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICBpZiAoJGZuX3YgLWlzIFtkYXRldGltZV0pIHsgcmV0dXJuICRmbl92LlRvVW5pdmVyc2FsVGltZSgpIH0KICAgICRmbl9zdHlsZXMgPSBbU3lzdGVtLkdsb2JhbGl6YXRpb24uRGF0ZVRpbWVTdHlsZXNdOjpBZGp1c3RUb1VuaXZlcnNhbCAtYm9yIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5EYXRlVGltZVN0eWxlc106OkFzc3VtZVVuaXZlcnNhbAogICAgcmV0dXJuIFtkYXRldGltZV06OlBhcnNlKFtzdHJpbmddJGZuX3YsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUsICRmbl9zdHlsZXMpCn0KZnVuY3Rpb24gQ29udmVydFRvLVRpbWVUZXh0KCRmbl92KSB7CiAgICAkZm5fdCA9IENvbnZlcnRUby1VdGNUaW1lICRmbl92CiAgICBpZiAoJG51bGwgLWVxICRmbl90KSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gJGZuX3QuVG9TdHJpbmcoJ3l5eXktTU0tZGRUSEg6bW06c3MuZmZmWicsIFtTeXN0ZW0uR2xvYmFsaXphdGlvbi5DdWx0dXJlSW5mb106OkludmFyaWFudEN1bHR1cmUpCn0KZnVuY3Rpb24gR2V0LUhvc3RCb290VGltZSB7CiAgICAkZm5fb3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0KICAgIHJldHVybiAoW2RhdGV0aW1lXSRmbl9vcy5MYXN0Qm9vdFVwVGltZSkuVG9Vbml2ZXJzYWxUaW1lKCkKfQojIFNldHMgYSBwcm9wZXJ0eSwgYWRkaW5nIGl0IHRvIGFuIG9iamVjdCByZWFkIGZyb20gSlNPTiB0aGF0IGRvZXMgbm90IGhhdmUgaXQgeWV0ICh0aGUgc2NoZW1hIG9ubHkgZXZlciBncm93cykuCmZ1bmN0aW9uIFNldC1Qcm9wKCRmbl9vLCBbc3RyaW5nXSRmbl9OYW1lLCAkZm5fVmFsdWUpIHsKICAgIGlmICgkbnVsbCAtbmUgJGZuX28uUFNPYmplY3QuUHJvcGVydGllc1skZm5fTmFtZV0pIHsgJGZuX28uJGZuX05hbWUgPSAkZm5fVmFsdWUgfSBlbHNlIHsgQWRkLU1lbWJlciAtSW5wdXRPYmplY3QgJGZuX28gLU5vdGVQcm9wZXJ0eU5hbWUgJGZuX05hbWUgLU5vdGVQcm9wZXJ0eVZhbHVlICRmbl9WYWx1ZSAtRm9yY2UgfQp9CiMgQSBmaWVsZCBvZiBhbiBvYmplY3Qgb3Igb2YgYSBoYXNodGFibGUgKEdldC1Qcm9wIHJlYWRzIGFuIG9iamVjdCdzIHByb3BlcnRpZXMgb25seSkuCmZ1bmN0aW9uIEdldC1GaWVsZCgkZm5fbywgW3N0cmluZ10kZm5fTmFtZSkgewogICAgaWYgKCRmbl9vIC1pcyBbU3lzdGVtLkNvbGxlY3Rpb25zLklEaWN0aW9uYXJ5XSkgewogICAgICAgIGlmICgkZm5fby5Db250YWlucygkZm5fTmFtZSkpIHsgcmV0dXJuICRmbl9vWyRmbl9OYW1lXSB9CiAgICAgICAgcmV0dXJuICRudWxsCiAgICB9CiAgICByZXR1cm4gKEdldC1Qcm9wICRmbl9vICRmbl9OYW1lKQp9CmZ1bmN0aW9uIENvbnZlcnRUby1TZWNvbmRzTGltaXQoJGZuX3YsIFtpbnRdJGZuX0RlZmF1bHQpIHsKICAgICRmbl9uID0gMAogICAgaWYgKCRudWxsIC1uZSAkZm5fdiAtYW5kIFtpbnRdOjpUcnlQYXJzZShbc3RyaW5nXSRmbl92LCBbcmVmXSRmbl9uKSAtYW5kICRmbl9uIC1ndCAwKSB7IHJldHVybiAkZm5fbiB9CiAgICByZXR1cm4gJGZuX0RlZmF1bHQKfQoKIyAtLS0tIHRoZSByZWdpc3RyeTogb25lIGtleSBwZXIgb3BlcmF0aW9uLCBvbmUgSlNPTiB2YWx1ZSBpbiBpdCAoYWxsIG9yIG5vdGhpbmcpIC0tLS0KIyBUaGUgd29yZHMgYSByZWZ1c2FsIHVzZXMgZm9yIGEgcm9vdC4KZnVuY3Rpb24gR2V0LUhvc3RSdW5MYWJlbChbc3RyaW5nXSRmbl9Sb290KSB7CiAgICBpZiAoJGZuX1Jvb3QgLWVxICdIeXBlclYnKSB7IHJldHVybiAnSHlwZXItVicgfQogICAgaWYgKCRmbl9Sb290IC1lcSAnQ2hhbmdlJykgeyByZXR1cm4gJ2NoYW5nZScgfQogICAgcmV0dXJuICRmbl9Sb290Cn0KZnVuY3Rpb24gR2V0LUhvc3RSdW5CYXNlIHsKICAgIHJldHVybiBbTWljcm9zb2Z0LldpbjMyLlJlZ2lzdHJ5S2V5XTo6T3BlbkJhc2VLZXkoW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUhpdmVdOjpMb2NhbE1hY2hpbmUsIFtNaWNyb3NvZnQuV2luMzIuUmVnaXN0cnlWaWV3XTo6UmVnaXN0cnk2NCkKfQojIFRoZSByb290IGtleSBpcyBtYWRlIHdpdGggYW4gYWNjZXNzIGxpc3Qgb2YgU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5LCBzbyBhIHVzZXIgY2Fubm90IHdyaXRlIGEgam91cm5hbCBlbnRyeSBvciBhIGhvbGQuCmZ1bmN0aW9uIEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmdbXV0kZm5fU3VicykgewogICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICRmbl9iYXNlID0gR2V0LUhvc3RSdW5CYXNlCiAgICB0cnkgewogICAgICAgICRmbl9rZXkgPSAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkdHJ1ZSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9rZXkpIHsKICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICRmbl9ycyA9IE5ldy1PYmplY3QgU3lzdGVtLlNlY3VyaXR5LkFjY2Vzc0NvbnRyb2wuUmVnaXN0cnlTZWN1cml0eQogICAgICAgICAgICAgICAgJGZuX3JzLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlBBSShBO0NJO0tBOzs7U1kpKEE7Q0k7S0E7OztCQSknKQogICAgICAgICAgICAgICAgJGZuX2tleSA9ICRmbl9iYXNlLkNyZWF0ZVN1YktleSgkZm5fcGF0aCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeUtleVBlcm1pc3Npb25DaGVja106OlJlYWRXcml0ZVN1YlRyZWUsICRmbl9ycykKICAgICAgICAgICAgfSBjYXRjaCB7CiAgICAgICAgICAgICAgICAkZm5fa2V5ID0gJGZuX2Jhc2UuQ3JlYXRlU3ViS2V5KCRmbl9wYXRoKQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX1N1YnMpKSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX3MpOyAkZm5fay5DbG9zZSgpIH0KICAgICAgICAkZm5fa2V5LkNsb3NlKCkKICAgIH0gZmluYWxseSB7ICRmbl9iYXNlLkNsb3NlKCkgfQp9CmZ1bmN0aW9uIE9wZW4tSG9zdFJ1bktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIsIFtib29sXSRmbl9Xcml0ZSkgewogICAgJGZuX2Jhc2UgPSBHZXQtSG9zdFJ1bkJhc2UKICAgIHRyeSB7CiAgICAgICAgJGZuX3BhdGggPSAnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QKICAgICAgICBpZiAoJGZuX1N1YiAtbmUgJycpIHsgJGZuX3BhdGggPSAkZm5fcGF0aCArICdcJyArICRmbl9TdWIgfQogICAgICAgIHJldHVybiAkZm5fYmFzZS5PcGVuU3ViS2V5KCRmbl9wYXRoLCAkZm5fV3JpdGUpCiAgICB9IGZpbmFsbHkgeyAkZm5fYmFzZS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBUZXN0LUhvc3RSdW5TdWJLZXkoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fU3ViKSB7CiAgICAkZm5fayA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAkZm5fU3ViICRmYWxzZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9rLkNsb3NlKCkKICAgIHJldHVybiAkdHJ1ZQp9CmZ1bmN0aW9uIE5ldy1Ib3N0UnVuU3ViS2V5KFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2tleSA9IE9wZW4tSG9zdFJ1bktleSAkZm5fUm9vdCAnJyAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fa2V5KSB7IFN0b3AtV2l0aCAnY29tbWFuZF9mYWlsZWQnICgnVGhlICcgKyAoR2V0LUhvc3RSdW5MYWJlbCAkZm5fUm9vdCkgKyAnIGpvdXJuYWwgaXMgbm90IHRoZXJlLicpIH0KICAgIHRyeSB7ICRmbl9rID0gJGZuX2tleS5DcmVhdGVTdWJLZXkoJGZuX1N1Yik7ICRmbl9rLkNsb3NlKCkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZW1vdmUtSG9zdFJ1blN1YktleShbc3RyaW5nXSRmbl9Sb290LCBbc3RyaW5nXSRmbl9TdWIpIHsKICAgICRmbl9rZXkgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJycgJHRydWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX2tleSkgeyByZXR1cm4gfQogICAgdHJ5IHsgJGZuX2tleS5EZWxldGVTdWJLZXlUcmVlKCRmbl9TdWIsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2tleS5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blN1YktleU5hbWVzKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YikgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuIEAoKSB9CiAgICB0cnkgeyByZXR1cm4gQCgkZm5fay5HZXRTdWJLZXlOYW1lcygpKSB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBHZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkZmFsc2UKICAgIGlmICgkbnVsbCAtZXEgJGZuX2spIHsgcmV0dXJuICRudWxsIH0KICAgIHRyeSB7IHJldHVybiAkZm5fay5HZXRWYWx1ZSgkZm5fTmFtZSkgfSBmaW5hbGx5IHsgJGZuX2suQ2xvc2UoKSB9Cn0KIyBBIHZhbHVlIGlzIHdyaXR0ZW4gYW5kIGZsdXNoZWQgdG8gZGlzayBiZWZvcmUgYW55dGhpbmcgZWxzZSBnb2VzIG9uLgpmdW5jdGlvbiBTZXQtSG9zdFJ1blZhbHVlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCkgewogICAgJGZuX2sgPSBPcGVuLUhvc3RSdW5LZXkgJGZuX1Jvb3QgJGZuX1N1YiAkdHJ1ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faykgeyBTdG9wLVdpdGggJ2NvbW1hbmRfZmFpbGVkJyAoJ1RoZSAnICsgKEdldC1Ib3N0UnVuTGFiZWwgJGZuX1Jvb3QpICsgJyBqb3VybmFsIGlzIG5vdCB0aGVyZS4nKSB9CiAgICB0cnkgewogICAgICAgICRmbl9rLlNldFZhbHVlKCRmbl9OYW1lLCAkZm5fVGV4dCwgW01pY3Jvc29mdC5XaW4zMi5SZWdpc3RyeVZhbHVlS2luZF06OlN0cmluZykKICAgICAgICAkZm5fay5GbHVzaCgpCiAgICB9IGZpbmFsbHkgeyAkZm5fay5DbG9zZSgpIH0KfQpmdW5jdGlvbiBSZWFkLUhvc3RSdW5Kc29uKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1N1YiwgW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX3QgPSBHZXQtSG9zdFJ1blZhbHVlICRmbl9Sb290ICRmbl9TdWIgJGZuX05hbWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3QgLW9yIFtzdHJpbmddJGZuX3QgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gKENvbnZlcnRGcm9tLUpzb24gLUlucHV0T2JqZWN0IChbc3RyaW5nXSRmbl90KSkKfQojIFRoZSB3aG9sZSBrZXkgb2YgYSByb290LCB3aGVuIG5vdGhpbmcgaXMgbGVmdCB0byBrZWVwICh0aGUgdW5pbnN0YWxsIHJ1bGUpOiBuZXZlciB3aGlsZSBhbnkgZW50cnkgaXMgb3Blbi4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5SZWdpc3RyeShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fYmFzZSA9IEdldC1Ib3N0UnVuQmFzZQogICAgdHJ5IHsgJGZuX2Jhc2UuRGVsZXRlU3ViS2V5VHJlZSgnU09GVFdBUkVcRWFzeVJNTVwnICsgJGZuX1Jvb3QsICRmYWxzZSkgfSBmaW5hbGx5IHsgJGZuX2Jhc2UuQ2xvc2UoKSB9Cn0KCiMgLS0tLSB0aGUgbXV0ZXhlcyAoU1lTVEVNIGFuZCBBZG1pbmlzdHJhdG9ycyBvbmx5KSAtLS0tCmZ1bmN0aW9uIE5ldy1OYW1lZE11dGV4KFtzdHJpbmddJGZuX05hbWUpIHsKICAgICRmbl9jcmVhdGVkID0gJGZhbHNlCiAgICB0cnkgewogICAgICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4U2VjdXJpdHkKICAgICAgICBmb3JlYWNoICgkZm5fc2lkIGluIEAoJ1MtMS01LTE4JywgJ1MtMS01LTMyLTU0NCcpKSB7CiAgICAgICAgICAgICRmbl93aG8gPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5QcmluY2lwYWwuU2VjdXJpdHlJZGVudGlmaWVyICRmbl9zaWQKICAgICAgICAgICAgJGZuX3J1bGUgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4QWNjZXNzUnVsZSAoJGZuX3dobywgW1N5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLk11dGV4UmlnaHRzXTo6RnVsbENvbnRyb2wsIFtTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5BY2Nlc3NDb250cm9sVHlwZV06OkFsbG93KQogICAgICAgICAgICAkZm5fc2VjLkFkZEFjY2Vzc1J1bGUoJGZuX3J1bGUpCiAgICAgICAgfQogICAgICAgIHJldHVybiAoTmV3LU9iamVjdCBTeXN0ZW0uVGhyZWFkaW5nLk11dGV4KCRmYWxzZSwgJGZuX05hbWUsIFtyZWZdJGZuX2NyZWF0ZWQsICRmbl9zZWMpKQogICAgfSBjYXRjaCB7CiAgICAgICAgcmV0dXJuIChOZXctT2JqZWN0IFN5c3RlbS5UaHJlYWRpbmcuTXV0ZXgoJGZhbHNlLCAkZm5fTmFtZSkpCiAgICB9Cn0KIyBUaGUgam91cm5hbCdzIG11dGV4OiBHbG9iYWxcRWFzeVJNTS1IeXBlclYtSm91cm5hbCwgR2xvYmFsXEVhc3lSTU0tQ2hhbmdlLCBHbG9iYWxcRWFzeVJNTS1DQS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5NdXRleE5hbWUoW3N0cmluZ10kZm5fUm9vdCkgewogICAgaWYgKCRmbl9Sb290IC1lcSAnSHlwZXJWJykgeyByZXR1cm4gJ0dsb2JhbFxFYXN5Uk1NLUh5cGVyVi1Kb3VybmFsJyB9CiAgICByZXR1cm4gKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QpCn0KIyBFdmVyeSBqb3VybmFsLCB0b21ic3RvbmUgYW5kIGhvbGQgd3JpdGVyIGhvbGRzIHRoaXMgbXV0ZXggd2hpbGUgaXQgcmVhZHMgYW5kIHdyaXRlcy4gUmV0dXJucyB0aGUgbXV0ZXg7IFVubG9jay1Ib3N0UnVuIGxldHMgaXQgZ28uCmZ1bmN0aW9uIExvY2stSG9zdFJ1bihbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAoR2V0LUhvc3RSdW5NdXRleE5hbWUgJGZuX1Jvb3QpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMzAwMDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsKICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICAgICAgU3RvcC1XaXRoICdjb21tYW5kX2ZhaWxlZCcgKCdUaGUgJyArIChHZXQtSG9zdFJ1bkxhYmVsICRmbl9Sb290KSArICcgam91cm5hbCBvbiB0aGlzIGNvbXB1dGVyIGlzIGJ1c3kuIFRyeSBhZ2Fpbi4nKQogICAgfQogICAgcmV0dXJuICRmbl9teAp9CmZ1bmN0aW9uIFVubG9jay1Ib3N0UnVuKCRmbl9NeCkgewogICAgdHJ5IHsgJGZuX014LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICRmbl9NeC5EaXNwb3NlKCkKfQojIFRydWUgd2hlbiBhIHByb2Nlc3MgaG9sZHMgdGhlIHJvb3QncyBydW5uZXIgbXV0ZXg6IHRoZSBtdXRleCBpcyBhc2tlZCBmb3IsIGFuZCB0YWtlbiBvbmx5IGlmIG5vYm9keSBoYXMgaXQuCmZ1bmN0aW9uIFRlc3QtSG9zdFJ1blJ1bm5pbmcoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX214ID0gTmV3LU5hbWVkTXV0ZXggKCdHbG9iYWxcRWFzeVJNTS0nICsgJGZuX1Jvb3QgKyAnLVJ1bm5lcicpCiAgICAkZm5fZ290ID0gJGZhbHNlCiAgICB0cnkgeyAkZm5fZ290ID0gJGZuX214LldhaXRPbmUoMCkgfSBjYXRjaCBbU3lzdGVtLlRocmVhZGluZy5BYmFuZG9uZWRNdXRleEV4Y2VwdGlvbl0geyAkZm5fZ290ID0gJHRydWUgfQogICAgaWYgKCRmbl9nb3QpIHsgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0gfQogICAgJGZuX214LkRpc3Bvc2UoKQogICAgcmV0dXJuICgtbm90ICRmbl9nb3QpCn0KCiMgLS0tLSB0aGUgZm9sZGVyIGFuZCBmaWxlcyBvZiBhIHJvb3QsIGFuZCB0aGUgc2NoZWR1bGVkIHRhc2sgdGhhdCBydW5zIHRoZW0gKEFEUi0wMDk5IHNlY3Rpb24gMWIuNSkgLS0tLQpmdW5jdGlvbiBHZXQtU2hhMjU2VGV4dChbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fc2hhID0gW1N5c3RlbS5TZWN1cml0eS5DcnlwdG9ncmFwaHkuU0hBMjU2XTo6Q3JlYXRlKCkKICAgIHRyeSB7IHJldHVybiAoW0JpdENvbnZlcnRlcl06OlRvU3RyaW5nKCRmbl9zaGEuQ29tcHV0ZUhhc2goW1N5c3RlbS5UZXh0LkVuY29kaW5nXTo6VVRGOC5HZXRCeXRlcygkZm5fVGV4dCkpKS5SZXBsYWNlKCctJywgJycpLlRvTG93ZXJJbnZhcmlhbnQoKSkgfSBmaW5hbGx5IHsgJGZuX3NoYS5EaXNwb3NlKCkgfQp9CmZ1bmN0aW9uIEdldC1Ib3N0UnVuRm9sZGVyKFtzdHJpbmddJGZuX1Jvb3QpIHsgcmV0dXJuIChKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OkdldEZvbGRlclBhdGgoJ1Byb2dyYW1GaWxlcycpKSAoJ0Vhc3lSTU1cJyArICRmbl9Sb290KSkgfQpmdW5jdGlvbiBHZXQtSG9zdFJ1bkFjbFRleHQgeyByZXR1cm4gJ0Q6UChBO09JQ0k7RkE7OztTWSkoQTtPSUNJO0ZBOzs7QkEpJyB9CiMgJ29rJywgJ21pc3NpbmcnLCBvciAnYWNsJyAoYW4gb3duZXIgb3RoZXIgdGhhbiBTWVNURU0gb3IgQWRtaW5pc3RyYXRvcnMsIG9yIGFueSBvdGhlciBhY2Nlc3MgbGlzdDogbmV2ZXIgcmVwYWlyZWQgYnkgaXRzZWxmKS4KZnVuY3Rpb24gR2V0LUhvc3RSdW5Gb2xkZXJTdGF0ZShbc3RyaW5nXSRmbl9Sb290KSB7CiAgICAkZm5fZiA9IEdldC1Ib3N0UnVuRm9sZGVyICRmbl9Sb290CiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZiAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gJ21pc3NpbmcnIH0KICAgICRmbl9hY2wgPSBHZXQtQWNsIC1MaXRlcmFsUGF0aCAkZm5fZgogICAgJGZuX293bmVyID0gJGZuX2FjbC5HZXRPd25lcihbU3lzdGVtLlNlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZQogICAgaWYgKCRmbl9vd25lciAtbmUgJ1MtMS01LTE4JyAtYW5kICRmbl9vd25lciAtbmUgJ1MtMS01LTMyLTU0NCcpIHsgcmV0dXJuICdhY2wnIH0KICAgICMgV2luZG93cyBhZGRzIHRoZSBhdXRvLWluaGVyaXRlZCBmbGFnIChBSSkgd2hlbmV2ZXIgYW4gYWRtaW5pc3RyYXRvciBlZGl0cyBhIHByb3RlY3RlZCBsaXN0OyB3aG8gaGFzIGFjY2VzcyBkb2VzIG5vdCBjaGFuZ2UKICAgIGlmICgoJGZuX2FjbC5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnQWNjZXNzJykgLXJlcGxhY2UgJ15EOlBBSScsICdEOlAnKSAtbmUgKEdldC1Ib3N0UnVuQWNsVGV4dCkpIHsgcmV0dXJuICdhY2wnIH0KICAgIHJldHVybiAnb2snCn0KZnVuY3Rpb24gTmV3LUhvc3RSdW5Gb2xkZXIoW3N0cmluZ10kZm5fUm9vdCkgewogICAgJGZuX2YgPSBHZXQtSG9zdFJ1bkZvbGRlciAkZm5fUm9vdAogICAgJGZuX3BhcmVudCA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fZgogICAgaWYgKC1ub3QgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX3BhcmVudCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX3BhcmVudCB9CiAgICAkZm5fc2VjID0gTmV3LU9iamVjdCBTeXN0ZW0uU2VjdXJpdHkuQWNjZXNzQ29udHJvbC5EaXJlY3RvcnlTZWN1cml0eQogICAgJGZuX3NlYy5TZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgoR2V0LUhvc3RSdW5BY2xUZXh0KSkKICAgICRudWxsID0gW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpDcmVhdGVEaXJlY3RvcnkoJGZuX2YsICRmbl9zZWMpCn0KZnVuY3Rpb24gV3JpdGUtSG9zdFJ1bkZpbGUoW3N0cmluZ10kZm5fUm9vdCwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fVGV4dCwgW3N0cmluZ10kZm5fU2hhKSB7CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpICRmbl9OYW1lCiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikgewogICAgICAgICRmbl9ub3cgPSBHZXQtU2hhMjU2VGV4dCAoW1N5c3RlbS5JTy5GaWxlXTo6UmVhZEFsbFRleHQoJGZuX3BhdGgsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkpCiAgICAgICAgaWYgKCRmbl9ub3cgLWVxICRmbl9TaGEpIHsgcmV0dXJuIH0KICAgIH0KICAgIFtTeXN0ZW0uSU8uRmlsZV06OldyaXRlQWxsVGV4dCgkZm5fcGF0aCwgJGZuX1RleHQsIChOZXctT2JqZWN0IFN5c3RlbS5UZXh0LlVURjhFbmNvZGluZygkZmFsc2UpKSkKfQojIEVhc3lSTU0ncyBvd24gZmlsZXMgdW5kZXIgdGhlIHJvb3QncyBmb2xkZXIgYW5kIG5vdGhpbmcgZWxzZSAoYSBydW5uZXIncyBmaWxlcywgYW5kIHRoZSBmb2xkZXIgaXRzZWxmIG9uY2UgaXQgaXMgZW1wdHksIGFuZAojICVQcm9ncmFtRmlsZXMlXEVhc3lSTU0gd2hlbiB0aGF0IGlzIHRoZW4gZW1wdHkpLiBJdCBuZXZlciBmb2xsb3dzIGEgbGluay4KZnVuY3Rpb24gUmVtb3ZlLUhvc3RSdW5GaWxlKFtzdHJpbmddJGZuX1Jvb3QsIFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9kaXIgPSAoR2V0LUhvc3RSdW5Gb2xkZXIgJGZuX1Jvb3QpLlRyaW1FbmQoJ1wnKQogICAgJGZuX2Z1bGwgPSAnJwogICAgdHJ5IHsgJGZuX2Z1bGwgPSBbU3lzdGVtLklPLlBhdGhdOjpHZXRGdWxsUGF0aCgkZm5fUGF0aCkuVHJpbUVuZCgnXCcpIH0gY2F0Y2ggeyByZXR1cm4gJGZhbHNlIH0KICAgICRmbl9pdGVtID0gR2V0LUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5faXRlbSAtb3IgKFtpbnRdJGZuX2l0ZW0uQXR0cmlidXRlcyAtYmFuZCBbaW50XVtTeXN0ZW0uSU8uRmlsZUF0dHJpYnV0ZXNdOjpSZXBhcnNlUG9pbnQpIC1uZSAwKSB7IHJldHVybiAkZmFsc2UgfQogICAgdHJ5IHsKICAgICAgICBpZiAoJGZuX2Z1bGwuRXF1YWxzKCRmbl9kaXIsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7CiAgICAgICAgICAgIGlmIChAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9mdWxsIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWd0IDApIHsgcmV0dXJuICRmYWxzZSB9CiAgICAgICAgICAgIFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6RGVsZXRlKCRmbl9mdWxsLCAkZmFsc2UpCiAgICAgICAgICAgICMgdGhlIGZvbGRlciBhYm92ZSBpdCwgbWFkZSBmb3IgdGhlIHJ1bm5lciwgZ29lcyB0b28gd2hlbiBub3RoaW5nIGVsc2UgKHRoZSBhZ2VudCdzIGZpbGVzKSBpcyBpbiBpdAogICAgICAgICAgICAkZm5fdXAgPSBTcGxpdC1QYXRoIC1QYXJlbnQgJGZuX2Z1bGwKICAgICAgICAgICAgdHJ5IHsgaWYgKEAoR2V0LUNoaWxkSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3VwIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkuQ291bnQgLWVxIDApIHsgW1N5c3RlbS5JTy5EaXJlY3RvcnldOjpEZWxldGUoJGZuX3VwLCAkZmFsc2UpIH0gfSBjYXRjaCB7ICRudWxsID0gJF8gfQogICAgICAgICAgICByZXR1cm4gJHRydWUKICAgICAgICB9CiAgICAgICAgaWYgKC1ub3QgJGZuX2Z1bGwuU3RhcnRzV2l0aCgkZm5fZGlyICsgJ1wnLCBbU3RyaW5nQ29tcGFyaXNvbl06Ok9yZGluYWxJZ25vcmVDYXNlKSAtb3IgJGZuX2l0ZW0uUFNJc0NvbnRhaW5lcikgeyByZXR1cm4gJGZhbHNlIH0KICAgICAgICBbU3lzdGVtLklPLkZpbGVdOjpEZWxldGUoJGZuX2Z1bGwpCiAgICB9IGNhdGNoIHsgcmV0dXJuICRmYWxzZSB9CiAgICByZXR1cm4gJHRydWUKfQojIFRoZSB0YXNrJ3Mgd2hvbGUgYWN0aW9uOiBhIGZpeGVkIHRleHQsIHdyaXR0ZW4gaGVyZSBhbmQgbm93aGVyZSBlbHNlLiBCZWZvcmUgaXQgcnVucyB0aGUgZmlsZSBpdCBjaGVja3MgdGhlIGZvbGRlcidzIG93bmVyIGFuZAojIGFjY2VzcyBsaXN0IGFuZCB0aGUgZmlsZSdzIFNIQS0yNTYsIHJlYWRpbmcgdGhlIGJ5dGVzIG9uY2UgYW5kIHJ1bm5pbmcgdGhvc2UgYnl0ZXM7IGl0IGVuZHMgd2l0aCBleGl0IGNvZGUgOSBvbiBhbnkgZGlmZmVyZW5jZS4KIyBQcmVmaXggaXMgUG93ZXJTaGVsbCB0ZXh0IHRoYXQgc2V0cyB2YXJpYWJsZXMgZm9yIHRoZSBydW5uZXIgZmlyc3QgKGEgd29yayB0YXNrIG5hbWVzIGl0cyBvcGVyYXRpb24gYW5kIHN0ZXApOyBTaGFWYXIgaXMgdGhlIG5hbWUKIyBvZiB0aGUgdmFyaWFibGUgdGhlIGNvbW1hbmQgc2V0cyB0byB0aGUgcnVubmVyJ3MgU0hBLTI1NiAoSHZSdW5TaGEgZm9yIEh5cGVyLVYpLgpmdW5jdGlvbiBHZXQtSG9zdFJ1bkNvbW1hbmQoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9GaWxlTmFtZSwgW3N0cmluZ10kZm5fU2hhLCBbc3RyaW5nXSRmbl9QcmVmaXgsIFtzdHJpbmddJGZuX1NoYVZhcikgewogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggJGZuX0ZvbGRlciAkZm5fRmlsZU5hbWUKICAgICMgV3JpdHRlbiB3aXRoIH4gZm9yIHRoZSBkb2xsYXIgc2lnbjogZ2VuLnNoIHJlbmFtZXMgZXZlcnkgZG9sbGFyLW5hbWUgb2YgdGhpcyBmaWxlLCBzdHJpbmdzIGluY2x1ZGVkLgogICAgJGZuX3QgPSAne1BSRUZJWH1+e1ZBUn09Jyd7U0hBfScnO35mPScne0ZJTEV9Jyc7fmE9R2V0LUFjbCAtTGl0ZXJhbFBhdGggKFNwbGl0LVBhdGggLUxpdGVyYWxQYXRoIH5mKTsnCiAgICAkZm5fdCArPSAnfm89fmEuR2V0T3duZXIoW1NlY3VyaXR5LlByaW5jaXBhbC5TZWN1cml0eUlkZW50aWZpZXJdKS5WYWx1ZTtpZih+byAtbmUgJydTLTEtNS0xOCcnIC1hbmQgfm8gLW5lICcnUy0xLTUtMzItNTQ0Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ2lmKCh+YS5HZXRTZWN1cml0eURlc2NyaXB0b3JTZGRsRm9ybSgnJ0FjY2VzcycnKSAtcmVwbGFjZSAnJ15EOlBBSScnLCcnRDpQJycpIC1uZSAnJ3tBQ0x9Jycpe2V4aXQgOX07JwogICAgJGZuX3QgKz0gJ35iPVtJTy5GaWxlXTo6UmVhZEFsbEJ5dGVzKH5mKTt+aD1bQml0Q29udmVydGVyXTo6VG9TdHJpbmcoW1NlY3VyaXR5LkNyeXB0b2dyYXBoeS5TSEEyNTZdOjpDcmVhdGUoKS5Db21wdXRlSGFzaCh+YikpLlJlcGxhY2UoJyctJycsJycnJykuVG9Mb3dlcigpOycKICAgICRmbl90ICs9ICdpZih+aCAtbmUgJyd7U0hBfScnKXtleGl0IDl9Oy4gKFtzY3JpcHRibG9ja106OkNyZWF0ZShbVGV4dC5FbmNvZGluZ106OlVURjguR2V0U3RyaW5nKH5iKSkpJwogICAgcmV0dXJuICRmbl90LlJlcGxhY2UoJ3tQUkVGSVh9JywgJGZuX1ByZWZpeCkuUmVwbGFjZSgne1ZBUn0nLCAkZm5fU2hhVmFyKS5SZXBsYWNlKCd7U0hBfScsICRmbl9TaGEpLlJlcGxhY2UoJ3tGSUxFfScsICRmbl9maWxlKS5SZXBsYWNlKCd7QUNMfScsIChHZXQtSG9zdFJ1bkFjbFRleHQpKS5SZXBsYWNlKCd+JywgW3N0cmluZ11bY2hhcl0zNikKfQpmdW5jdGlvbiBHZXQtVGFza0FyZ3VtZW50cyhbc3RyaW5nXSRmbl9Db21tYW5kKSB7CiAgICByZXR1cm4gKCctTm9Qcm9maWxlIC1Ob25JbnRlcmFjdGl2ZSAtRXhlY3V0aW9uUG9saWN5IEJ5cGFzcyAtQ29tbWFuZCAiJyArICRmbl9Db21tYW5kICsgJyInKQp9CmZ1bmN0aW9uIEdldC1PcFRhc2soW3N0cmluZ10kZm5fTmFtZSkgeyByZXR1cm4gKEdldC1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZSkgfQojIFJlZ2lzdGVycyB0aGUgdGFzayAoU1lTVEVNLCBoaWdoZXN0IHJpZ2h0cywgbm8gdGltZSBsaW1pdCwgb25lIGluc3RhbmNlIGF0IGEgdGltZSkgdW5sZXNzIGl0IGFscmVhZHkgcnVucyBleGFjdGx5IHRoaXMgY29tbWFuZC4KIyAkZm5fVHJpZ2dlcnMgaXMgYSBsaXN0IG9mIHRyaWdnZXJzIChub25lOiB0aGUgdGFzayBydW5zIG9ubHkgd2hlbiBzdGFydGVkKTsgJGZuX1doZW5BdmFpbGFibGUgcnVucyBhIG1pc3NlZCBzdGFydCBhcyBzb29uIGFzIGl0IGNhbi4KZnVuY3Rpb24gUmVnaXN0ZXItSG9zdFJ1blRhc2soW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fQ29tbWFuZCwgJGZuX1RyaWdnZXJzLCBbYm9vbF0kZm5fV2hlbkF2YWlsYWJsZSkgewogICAgJGZuX3Rhc2tBcmdzID0gR2V0LVRhc2tBcmd1bWVudHMgJGZuX0NvbW1hbmQKICAgICRmbl90YXNrID0gR2V0LU9wVGFzayAkZm5fTmFtZQogICAgaWYgKCRudWxsIC1uZSAkZm5fdGFzayAtYW5kICRmbl90YXNrLlNldHRpbmdzLkVuYWJsZWQgLWVxICR0cnVlIC1hbmQgQCgkZm5fdGFzay5BY3Rpb25zKS5Db3VudCAtZXEgMSAtYW5kIFtzdHJpbmddJGZuX3Rhc2suQWN0aW9uc1swXS5Bcmd1bWVudHMgLWNlcSAkZm5fdGFza0FyZ3MpIHsgcmV0dXJuIH0KICAgICRmbl9leGUgPSBKb2luLVBhdGggKFtFbnZpcm9ubWVudF06OlN5c3RlbURpcmVjdG9yeSkgJ1dpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAkZm5fYWN0aW9uID0gTmV3LVNjaGVkdWxlZFRhc2tBY3Rpb24gLUV4ZWN1dGUgJGZuX2V4ZSAtQXJndW1lbnQgJGZuX3Rhc2tBcmdzCiAgICAkZm5fcHJpbmNpcGFsID0gTmV3LVNjaGVkdWxlZFRhc2tQcmluY2lwYWwgLVVzZXJJZCAnUy0xLTUtMTgnIC1Mb2dvblR5cGUgU2VydmljZUFjY291bnQgLVJ1bkxldmVsIEhpZ2hlc3QKICAgICRmbl9zZXR0aW5ncyA9IE5ldy1TY2hlZHVsZWRUYXNrU2V0dGluZ3NTZXQgLU11bHRpcGxlSW5zdGFuY2VzIElnbm9yZU5ldyAtRXhlY3V0aW9uVGltZUxpbWl0IChbVGltZVNwYW5dOjpaZXJvKSAtQWxsb3dTdGFydElmT25CYXR0ZXJpZXMgLURvbnRTdG9wSWZHb2luZ09uQmF0dGVyaWVzCiAgICBpZiAoJGZuX1doZW5BdmFpbGFibGUpIHsgJGZuX3NldHRpbmdzLlN0YXJ0V2hlbkF2YWlsYWJsZSA9ICR0cnVlIH0KICAgIGlmICgkbnVsbCAtbmUgJGZuX1RyaWdnZXJzIC1hbmQgQCgkZm5fVHJpZ2dlcnMpLkNvdW50IC1ndCAwKSB7CiAgICAgICAgJG51bGwgPSBSZWdpc3Rlci1TY2hlZHVsZWRUYXNrIC1UYXNrTmFtZSAkZm5fTmFtZSAtQWN0aW9uICRmbl9hY3Rpb24gLVByaW5jaXBhbCAkZm5fcHJpbmNpcGFsIC1TZXR0aW5ncyAkZm5fc2V0dGluZ3MgLVRyaWdnZXIgQCgkZm5fVHJpZ2dlcnMpIC1Gb3JjZQogICAgfSBlbHNlIHsKICAgICAgICAkbnVsbCA9IFJlZ2lzdGVyLVNjaGVkdWxlZFRhc2sgLVRhc2tOYW1lICRmbl9OYW1lIC1BY3Rpb24gJGZuX2FjdGlvbiAtUHJpbmNpcGFsICRmbl9wcmluY2lwYWwgLVNldHRpbmdzICRmbl9zZXR0aW5ncyAtRm9yY2UKICAgIH0KfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgQ0EgYmFja3VwIGFuZCByZXN0b3JlIChBRFItMDEwMywgcGFja2FnZSBDMSk6IHdoYXQgdGhlIGJhY2t1cCwgdmVyaWZ5IGFuZCByZXN0b3JlIHNjcmlwdHMgYW5kIHRoZSByZXN0b3JlIHJ1bm5lciBzaGFyZS4KIyBOZWVkcyBob3N0cnVuJ3MgbGliIChHZXQtUHJvcCwgR2V0LU5vd1RleHQsIHRoZSBmb2xkZXIgYW5kIGpvdXJuYWwgaGVscGVycykgaW4gZnJvbnQgb2YgaXQuIENhbGwgZXZlcnkgZnVuY3Rpb24gd2l0aCBwb3NpdGlvbmFsCiMgYXJndW1lbnRzIG9ubHk6IGdlbi5zaCByZW5hbWVzIHRoZSB2YXJpYWJsZXMgb2YgdGhpcyBmaWxlLCBwYXJhbWV0ZXIgbmFtZXMgaW5jbHVkZWQgKGhvc3RydW4vcHJlZml4LnB5KS4KIwojIFdoYXQgdGhpcyBmaWxlIG5ldmVyIGRvZXMgKHRoZSBHbyB0ZXN0IFRlc3RBbGxvd2xpc3QgaG9sZHMgaXQgdG8gdGhpcyk6IGEgQ0Ega2V5IG9wZXJhdGlvbiBvZiBpdHMgb3duICh0aGUga2V5IHRyYXZlbHMgb25seSBpbnNpZGUKIyBCYWNrdXAtQ0FSb2xlU2VydmljZSdzIC5wMTIsIHdpdGggYSBwYXNzd29yZCB0aGUgc2NyaXB0IG1hZGUpLCBjZXJ0dXRpbCB3aXRoIGFueSB2ZXJiIGJ1dCAtZHVtcCAtQ1JMIC12aWV3IC1nZXRyZWcgLWltcG9ydGNlcnQKIyAtcmV2b2tlIC1waW5nLCByZWcuZXhlIHdpdGggYW55IHZlcmIgYnV0IGV4cG9ydCBhbmQgaW1wb3J0LCBhbnkgb3RoZXIgQ0EgY21kbGV0IHRoYW4gdGhlIHR3byAqLUNBUm9sZVNlcnZpY2Ugb25lcyBhbmQKIyBHZXQtL0FkZC1DQVRlbXBsYXRlLgojID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KCiMgLS0tLSB0aGUgQ0Egb2YgdGhpcyBjb21wdXRlciAtLS0tCmZ1bmN0aW9uIEdldC1DYUNvbmZpZ0tleSB7IHJldHVybiAnSEtMTTpcU1lTVEVNXEN1cnJlbnRDb250cm9sU2V0XFNlcnZpY2VzXENlcnRTdmNcQ29uZmlndXJhdGlvbicgfQojIHtOYW1lLCBLZXksIFR5cGUsIEVudGVycHJpc2UsIENvbmZpZywgUm9vdCwgU2VydmVyfSwgb3IgJG51bGwgd2hlbiBubyBDQSBpcyBjb25maWd1cmVkIGhlcmUuCmZ1bmN0aW9uIEdldC1DYVN0YXRlIHsKICAgICRmbl9rZXkgPSBHZXQtQ2FDb25maWdLZXkKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9rZXkpKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fcm9vdCA9IEdldC1JdGVtUHJvcGVydHkgLUxpdGVyYWxQYXRoICRmbl9rZXkgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgICRmbl9uYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX3Jvb3QgJ0FjdGl2ZScpCiAgICBpZiAoJGZuX25hbWUgLWVxICcnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fc3ViID0gJGZuX2tleSArICdcJyArICRmbl9uYW1lCiAgICAkZm5fY2ZnID0gR2V0LUl0ZW1Qcm9wZXJ0eSAtTGl0ZXJhbFBhdGggJGZuX3N1YiAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgaWYgKCRudWxsIC1lcSAkZm5fY2ZnKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fbiA9IDAKICAgICRmbl9yYXcgPSBHZXQtUHJvcCAkZm5fY2ZnICdDQVR5cGUnCiAgICBpZiAoJG51bGwgLW5lICRmbl9yYXcpIHsgdHJ5IHsgJGZuX24gPSBbaW50XSRmbl9yYXcgfSBjYXRjaCB7ICRmbl9uID0gLTEgfSB9IGVsc2UgeyAkZm5fbiA9IC0xIH0KICAgICRmbl90eXBlID0gJ3Vua25vd24nCiAgICBpZiAoJGZuX24gLWVxIDApIHsgJGZuX3R5cGUgPSAnZW50ZXJwcmlzZV9yb290JyB9IGVsc2VpZiAoJGZuX24gLWVxIDEpIHsgJGZuX3R5cGUgPSAnZW50ZXJwcmlzZV9zdWJvcmRpbmF0ZScgfSBlbHNlaWYgKCRmbl9uIC1lcSAzKSB7ICRmbl90eXBlID0gJ3N0YW5kYWxvbmVfcm9vdCcgfSBlbHNlaWYgKCRmbl9uIC1lcSA0KSB7ICRmbl90eXBlID0gJ3N0YW5kYWxvbmVfc3Vib3JkaW5hdGUnIH0KICAgICRmbl9zZXJ2ZXIgPSBbc3RyaW5nXShHZXQtUHJvcCAkZm5fY2ZnICdDQVNlcnZlck5hbWUnKQogICAgaWYgKCRmbl9zZXJ2ZXIgLWVxICcnKSB7ICRmbl9zZXJ2ZXIgPSBbRW52aXJvbm1lbnRdOjpNYWNoaW5lTmFtZSB9CiAgICByZXR1cm4gW3BzY3VzdG9tb2JqZWN0XUB7IE5hbWUgPSAkZm5fbmFtZTsgS2V5ID0gJGZuX3N1YjsgVHlwZSA9ICRmbl90eXBlOyBFbnRlcnByaXNlID0gKCRmbl9uIC1lcSAwIC1vciAkZm5fbiAtZXEgMSk7IENvbmZpZyA9ICRmbl9jZmc7IFJvb3QgPSAkZm5fcm9vdDsgU2VydmVyID0gJGZuX3NlcnZlciB9Cn0KIyBUaGUgQ0EgYXMgY2VydHV0aWwgYW5kIHRoZSBDQSdzIENPTSB2aWV3IG5hbWUgaXQ6IDxzZXJ2ZXI+XDxuYW1lPi4KZnVuY3Rpb24gR2V0LUNhQ29uZmlnU3RyaW5nKCRmbl9DYSkgeyByZXR1cm4gKCRmbl9DYS5TZXJ2ZXIgKyAnXCcgKyAkZm5fQ2EuTmFtZSkgfQojIFRoZSBDQSBjZXJ0aWZpY2F0ZXMnIGhhc2hlcyAodXBwZXIgY2FzZSBoZXgsIG5vIHNwYWNlcyksIHRoZSBuZXdlc3QgZmlyc3QgYXMgdGhlIHJlZ2lzdHJ5IGxpc3RzIHRoZW0uCmZ1bmN0aW9uIEdldC1DYUNlcnRIYXNoZXMoJGZuX0NhKSB7CiAgICAkZm5fb3V0ID0gQCgpCiAgICAkZm5fcmF3ID0gR2V0LVByb3AgJGZuX0NhLkNvbmZpZyAnQ0FDZXJ0SGFzaCcKICAgIGZvcmVhY2ggKCRmbl9oIGluIEAoJGZuX3JhdykpIHsKICAgICAgICAkZm5fdCA9ICcnCiAgICAgICAgaWYgKCRmbl9oIC1pcyBbYnl0ZV0pIHsgJGZuX3QgPSAkZm5faC5Ub1N0cmluZygnWDInKSB9IGVsc2UgeyAkZm5fdCA9IFtzdHJpbmddJGZuX2ggfQogICAgICAgICRmbl90ID0gKCRmbl90IC1yZXBsYWNlICdccycsICcnKS5Ub1VwcGVySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3QgLW5lICcnIC1hbmQgJGZuX291dCAtbm90Y29udGFpbnMgJGZuX3QpIHsgJGZuX291dCArPSAkZm5fdCB9CiAgICB9CiAgICByZXR1cm4gQCgkZm5fb3V0KQp9CmZ1bmN0aW9uIEdldC1DYVNlcnZpY2VNb2RlIHsKICAgICRmbl9zID0gR2V0LUNpbUluc3RhbmNlIC1DbGFzc05hbWUgV2luMzJfU2VydmljZSAtRmlsdGVyICJOYW1lPSdDZXJ0U3ZjJyIgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKICAgIGlmICgkbnVsbCAtZXEgJGZuX3MpIHsgcmV0dXJuICcnIH0KICAgIHJldHVybiBbc3RyaW5nXSRmbl9zLlN0YXJ0TW9kZQp9CmZ1bmN0aW9uIFRlc3QtQ2FTZXJ2aWNlUnVubmluZyB7CiAgICAkZm5fc3ZjID0gR2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtRXJyb3JBY3Rpb24gU2lsZW50bHlDb250aW51ZQogICAgcmV0dXJuICgkbnVsbCAtbmUgJGZuX3N2YyAtYW5kIFtzdHJpbmddJGZuX3N2Yy5TdGF0dXMgLWVxICdSdW5uaW5nJykKfQpmdW5jdGlvbiBHZXQtT3NWZXJzaW9uVGV4dCB7CiAgICAkZm5fb3MgPSBHZXQtQ2ltSW5zdGFuY2UgLUNsYXNzTmFtZSBXaW4zMl9PcGVyYXRpbmdTeXN0ZW0KICAgIHJldHVybiBbc3RyaW5nXSRmbl9vcy5WZXJzaW9uCn0KIyBUcnVlIHdoZW4gdGhlIHZlcnNpb24gdGV4dCBhIGJhY2t1cCByZWNvcmRlZCBpcyBuZXdlciB0aGFuIHRoaXMgY29tcHV0ZXIncyAoYSBkYXRhYmFzZSBkb2VzIG5vdCBnbyBiYWNrIHRvIGFuIG9sZGVyIFdpbmRvd3MpLgpmdW5jdGlvbiBUZXN0LU9zT2xkZXIoW3N0cmluZ10kZm5fQmFja3VwLCBbc3RyaW5nXSRmbl9Ob3cpIHsKICAgIHRyeSB7CiAgICAgICAgJGZuX2IgPSBbdmVyc2lvbl0kZm5fQmFja3VwCiAgICAgICAgJGZuX24gPSBbdmVyc2lvbl0kZm5fTm93CiAgICAgICAgcmV0dXJuICgkZm5fbi5NYWpvciAtbHQgJGZuX2IuTWFqb3IgLW9yICgkZm5fbi5NYWpvciAtZXEgJGZuX2IuTWFqb3IgLWFuZCAoJGZuX24uTWlub3IgLWx0ICRmbl9iLk1pbm9yIC1vciAoJGZuX24uTWlub3IgLWVxICRmbl9iLk1pbm9yIC1hbmQgJGZuX24uQnVpbGQgLWx0ICRmbl9iLkJ1aWxkKSkpKQogICAgfSBjYXRjaCB7IHJldHVybiAkZmFsc2UgfQp9CmZ1bmN0aW9uIEdldC1DYUNlcnRFbnJvbGxEaXIgeyByZXR1cm4gKEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnQ2VydFNydlxDZXJ0RW5yb2xsJykgfQojIGNlcnR1dGlsLmV4ZSB0aHJvdWdoIHRoZSBjYWxsIG9wZXJhdG9yIGFuZCBhbiBhcmd1bWVudCBhcnJheSwgbmV2ZXIgYSBjb21tYW5kIHN0cmluZy4gVmVyYnM6IHNlZSB0aGUgaGVhZGVyLgpmdW5jdGlvbiBJbnZva2UtQ2FDZXJ0dXRpbChbc3RyaW5nW11dJGZuX0FyZ3VtZW50cykgewogICAgJGZuX3ByZXYgPSAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlCiAgICAkRXJyb3JBY3Rpb25QcmVmZXJlbmNlID0gJ0NvbnRpbnVlJwogICAgdHJ5IHsKICAgICAgICAkZm5fbGluZXMgPSBAKCYgY2VydHV0aWwuZXhlIEBmbl9Bcmd1bWVudHMgMj4mMSB8IEZvckVhY2gtT2JqZWN0IHsgW3N0cmluZ10kXyB9KQogICAgICAgICRmbl9jb2RlID0gJExBU1RFWElUQ09ERQogICAgfSBmaW5hbGx5IHsgJEVycm9yQWN0aW9uUHJlZmVyZW5jZSA9ICRmbl9wcmV2IH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgQ29kZSA9ICRmbl9jb2RlOyBMaW5lcyA9ICRmbl9saW5lcyB9Cn0KIyBUaGUgQ1JMIG51bWJlciBvZiB0aGUgbmV3ZXN0IHB1Ymxpc2hlZCBiYXNlIENSTCAodGhlIENSTCBmaWxlcyBvZiBDZXJ0RW5yb2xsOiA8bmFtZT4uY3JsLCA8bmFtZT4oMSkuY3JsOyBhIGRlbHRhIENSTCBpcyA8bmFtZT4rLmNybCksIG9yICRudWxsLgpmdW5jdGlvbiBHZXQtQ2FDcmxOdW1iZXIgewogICAgJGZuX2RpciA9IEdldC1DYUNlcnRFbnJvbGxEaXIKICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9kaXIpKSB7IHJldHVybiAkbnVsbCB9CiAgICAkZm5fYmVzdCA9ICRudWxsCiAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9kaXIgLUZpbGUgLUZpbHRlciAnKi5jcmwnIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgewogICAgICAgIGlmICgkZm5fZi5OYW1lLkVuZHNXaXRoKCcrLmNybCcsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fciA9IEludm9rZS1DYUNlcnR1dGlsIEAoJy1kdW1wJywgJGZuX2YuRnVsbE5hbWUpCiAgICAgICAgZm9yZWFjaCAoJGZuX2wgaW4gJGZuX3IuTGluZXMpIHsKICAgICAgICAgICAgJGZuX20gPSBbcmVnZXhdOjpNYXRjaCgkZm5fbCwgJ15ccypDUkwgTnVtYmVyPShbMC05QS1GYS1mXSspXHMqJCcpCiAgICAgICAgICAgIGlmICgkZm5fbS5TdWNjZXNzKSB7CiAgICAgICAgICAgICAgICAkZm5fbiA9IFtDb252ZXJ0XTo6VG9JbnQ2NCgkZm5fbS5Hcm91cHNbMV0uVmFsdWUsIDE2KQogICAgICAgICAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fYmVzdCAtb3IgJGZuX24gLWd0ICRmbl9iZXN0KSB7ICRmbl9iZXN0ID0gJGZuX24gfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgfQogICAgcmV0dXJuICRmbl9iZXN0Cn0KIyBUaGUgQ0EgZGF0YWJhc2UncyBzaXplIGluIGJ5dGVzICh0aGUgLmVkYiBpbiB0aGUgZGF0YWJhc2UgZGlyZWN0b3J5KSwgMCB3aGVuIGl0IGNhbm5vdCBiZSB0b2xkLgpmdW5jdGlvbiBHZXQtQ2FEYkJ5dGVzKCRmbl9DYSkgewogICAgJGZuX2RpciA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9DYS5Sb290ICdEQkRpcmVjdG9yeScpCiAgICBpZiAoJGZuX2RpciAtZXEgJycpIHsgJGZuX2RpciA9IEpvaW4tUGF0aCAoW0Vudmlyb25tZW50XTo6U3lzdGVtRGlyZWN0b3J5KSAnQ2VydExvZycgfQogICAgJGZuX2RpciA9IFtFbnZpcm9ubWVudF06OkV4cGFuZEVudmlyb25tZW50VmFyaWFibGVzKCRmbl9kaXIpCiAgICAkZm5fc3VtID0gW2ludDY0XTAKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9kaXIpIHsKICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKEdldC1DaGlsZEl0ZW0gLUxpdGVyYWxQYXRoICRmbl9kaXIgLUZpbGUgLUZpbHRlciAnKi5lZGInIC1FcnJvckFjdGlvbiBTaWxlbnRseUNvbnRpbnVlKSkgeyAkZm5fc3VtICs9IFtpbnQ2NF0kZm5fZi5MZW5ndGggfQogICAgfQogICAgcmV0dXJuICRmbl9zdW0KfQpmdW5jdGlvbiBHZXQtRnJlZUJ5dGVzKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl9yb290ID0gW0lPLlBhdGhdOjpHZXRQYXRoUm9vdChbSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9QYXRoKSkKICAgICRmbl9kID0gTmV3LU9iamVjdCBTeXN0ZW0uSU8uRHJpdmVJbmZvKCRmbl9yb290KQogICAgcmV0dXJuIFtpbnQ2NF0kZm5fZC5BdmFpbGFibGVGcmVlU3BhY2UKfQojIC0tLS0gdGhlIENBJ3MgZGF0YWJhc2UsIHJlYWQgdGhyb3VnaCBpdHMgQ09NIHZpZXcgLS0tLQojIEVhY2ggZmlsdGVyIGlzIEAoY29sdW1uLCBvcGVyYXRvciwgdmFsdWUpOyBvcGVyYXRvcnM6IDEgZXF1YWwsIDIgbGVzcywgNCBsZXNzIG9yIGVxdWFsLCA4IGdyZWF0ZXIgb3IgZXF1YWwsIDE2IGdyZWF0ZXIuCiMgUmV0dXJucyBvbmUgaGFzaHRhYmxlIHBlciByb3csIGtleWVkIGJ5IHRoZSBjb2x1bW5zIGFza2VkIGZvciAoUmF3Q2VydGlmaWNhdGUgYXMgYmFzZTY0KS4gJG51bGwgd2hlbiB0aGUgZGF0YWJhc2UgY2Fubm90IGJlIG9wZW5lZC4KZnVuY3Rpb24gR2V0LUNhUm93cyhbc3RyaW5nXSRmbl9Db25maWcsIFtzdHJpbmdbXV0kZm5fQ29sdW1ucywgJGZuX0ZpbHRlcnMpIHsKICAgICRmbl9yb3dzID0gQCgpCiAgICB0cnkgewogICAgICAgICRmbl92ID0gTmV3LU9iamVjdCAtQ29tT2JqZWN0IENlcnRpZmljYXRlQXV0aG9yaXR5LlZpZXcKICAgICAgICAkZm5fdi5PcGVuQ29ubmVjdGlvbigkZm5fQ29uZmlnKQogICAgICAgICRmbl92LlNldFJlc3VsdENvbHVtbkNvdW50KCRmbl9Db2x1bW5zLkNvdW50KQogICAgICAgIGZvcmVhY2ggKCRmbl9jIGluICRmbl9Db2x1bW5zKSB7ICRmbl92LlNldFJlc3VsdENvbHVtbigkZm5fdi5HZXRDb2x1bW5JbmRleCgwLCAkZm5fYykpIH0KICAgICAgICBmb3JlYWNoICgkZm5fZiBpbiBAKCRmbl9GaWx0ZXJzKSkgeyAkZm5fdi5TZXRSZXN0cmljdGlvbigkZm5fdi5HZXRDb2x1bW5JbmRleCgwLCBbc3RyaW5nXSRmbl9mWzBdKSwgW2ludF0kZm5fZlsxXSwgMCwgJGZuX2ZbMl0pIH0KICAgICAgICAkZm5fciA9ICRmbl92Lk9wZW5WaWV3KCkKICAgICAgICB3aGlsZSAoJGZuX3IuTmV4dCgpIC1uZSAtMSkgewogICAgICAgICAgICAkZm5fZSA9ICRmbl9yLkVudW1DZXJ0Vmlld0NvbHVtbigpCiAgICAgICAgICAgICRmbl9yb3cgPSBAe30KICAgICAgICAgICAgJGZuX2kgPSAwCiAgICAgICAgICAgIHdoaWxlICgkZm5fZS5OZXh0KCkgLW5lIC0xKSB7CiAgICAgICAgICAgICAgICAkZm5fdmFsID0gJGZuX2UuR2V0VmFsdWUoMSkKICAgICAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3ZhbCkgeyAkZm5fcm93WyRmbl9Db2x1bW5zWyRmbl9pXV0gPSAkbnVsbCB9IGVsc2UgeyAkZm5fcm93WyRmbl9Db2x1bW5zWyRmbl9pXV0gPSAkZm5fdmFsIH0KICAgICAgICAgICAgICAgICRmbl9pKysKICAgICAgICAgICAgfQogICAgICAgICAgICAkZm5fcm93cyArPSAkZm5fcm93CiAgICAgICAgfQogICAgfSBjYXRjaCB7IHJldHVybiAkbnVsbCB9CiAgICByZXR1cm4gLCRmbl9yb3dzCn0KZnVuY3Rpb24gR2V0LUNhUmV2b2NhdGlvbkNvZGUoW3N0cmluZ10kZm5fTmFtZSkgewogICAgJGZuX21hcCA9IEB7IHVuc3BlY2lmaWVkID0gMDsga2V5X2NvbXByb21pc2UgPSAxOyBjYV9jb21wcm9taXNlID0gMjsgYWZmaWxpYXRpb25fY2hhbmdlZCA9IDM7IHN1cGVyc2VkZWQgPSA0OyBjZXNzYXRpb25fb2Zfb3BlcmF0aW9uID0gNTsgY2VydGlmaWNhdGVfaG9sZCA9IDYgfQogICAgaWYgKCRmbl9tYXAuQ29udGFpbnNLZXkoJGZuX05hbWUpKSB7IHJldHVybiBbaW50XSRmbl9tYXBbJGZuX05hbWVdIH0KICAgIHJldHVybiAwCn0KIyAtLS0tIGZpbGVzIC0tLS0KZnVuY3Rpb24gR2V0LUZpbGVTaGEyNTZUZXh0KFtzdHJpbmddJGZuX1BhdGgpIHsKICAgIHJldHVybiAoKEdldC1GaWxlSGFzaCAtTGl0ZXJhbFBhdGggJGZuX1BhdGggLUFsZ29yaXRobSBTSEEyNTYpLkhhc2guVG9Mb3dlckludmFyaWFudCgpKQp9CiMgQSBmb2xkZXIgb25seSBTWVNURU0gYW5kIEFkbWluaXN0cmF0b3JzIGNhbiB1c2UuIE1hZGUgd2l0aCB0aGF0IGFjY2VzcyBsaXN0IGZyb20gdGhlIHN0YXJ0LgpmdW5jdGlvbiBOZXctUHJvdGVjdGVkRm9sZGVyKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9QYXRoIC1QYXRoVHlwZSBDb250YWluZXIpIHsgcmV0dXJuIH0KICAgICRmbl9zZWMgPSBOZXctT2JqZWN0IFN5c3RlbS5TZWN1cml0eS5BY2Nlc3NDb250cm9sLkRpcmVjdG9yeVNlY3VyaXR5CiAgICAkZm5fc2VjLlNldFNlY3VyaXR5RGVzY3JpcHRvclNkZGxGb3JtKCdEOlAoQTtPSUNJO0ZBOzs7U1kpKEE7T0lDSTtGQTs7O0JBKScpCiAgICAkbnVsbCA9IFtTeXN0ZW0uSU8uRGlyZWN0b3J5XTo6Q3JlYXRlRGlyZWN0b3J5KCRmbl9QYXRoLCAkZm5fc2VjKQp9CiMgVGhlIGpvYidzIGZvbGRlcnMgKHNldCBieSB0aGUgYWdlbnQpOiB3aGVyZSBhIHNjcmlwdCBwdXRzIHdoYXQgaXQgaGFuZHMgYmFjaywgYW5kIHdoZXJlIGl0cyBpbnB1dHMgd2VyZSBmZXRjaGVkIHRvLgpmdW5jdGlvbiBHZXQtSm9iRmlsZXNEaXIgeyByZXR1cm4gW0Vudmlyb25tZW50XTo6RXhwYW5kRW52aXJvbm1lbnRWYXJpYWJsZXMoJyVFQVNZUk1NX0pPQl9GSUxFUyUnKSB9CmZ1bmN0aW9uIEdldC1Kb2JJbnB1dHNEaXIgeyByZXR1cm4gW0Vudmlyb25tZW50XTo6RXhwYW5kRW52aXJvbm1lbnRWYXJpYWJsZXMoJyVFQVNZUk1NX0pPQl9JTlBVVFMlJykgfQpmdW5jdGlvbiBUZXN0LUpvYkRpcihbc3RyaW5nXSRmbl9EaXIpIHsKICAgIHJldHVybiAoJGZuX0RpciAtbmUgJycgLWFuZCAtbm90ICRmbl9EaXIuQ29udGFpbnMoJyUnKSAtYW5kIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9EaXIgLVBhdGhUeXBlIENvbnRhaW5lcikpCn0KIyBBIGZvbGRlciBvZiB0aGlzIHNjcmlwdCdzIG93biBmb3Igc3RhZ2luZywgdW5kZXIgdGhlIHN5c3RlbSB0ZW1wIGZvbGRlciwgd2l0aCB0aGUgcHJvdGVjdGVkIGFjY2VzcyBsaXN0LgpmdW5jdGlvbiBOZXctU3RhZ2VGb2xkZXIgewogICAgJGZuX3BhdGggPSBKb2luLVBhdGggKFtJTy5QYXRoXTo6R2V0VGVtcFBhdGgoKSkgKCdlYXN5cm1tLWNhLScgKyBbZ3VpZF06Ok5ld0d1aWQoKS5Ub1N0cmluZygnTicpLlN1YnN0cmluZygwLCAxMikpCiAgICBOZXctUHJvdGVjdGVkRm9sZGVyICRmbl9wYXRoCiAgICByZXR1cm4gJGZuX3BhdGgKfQpmdW5jdGlvbiBSZW1vdmUtU3RhZ2VGb2xkZXIoW3N0cmluZ10kZm5fUGF0aCkgewogICAgaWYgKCRmbl9QYXRoIC1lcSAnJyAtb3IgLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtUGF0aFR5cGUgQ29udGFpbmVyKSkgeyByZXR1cm4gfQogICAgaWYgKC1ub3QgKChTcGxpdC1QYXRoIC1MZWFmICRmbl9QYXRoKSAtbGlrZSAnZWFzeXJtbS1jYS0qJykpIHsgcmV0dXJuIH0KICAgIHRyeSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fUGF0aCAtUmVjdXJzZSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3AgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgLS0tLSB6aXAgZmlsZXMgKGEgYmFja3VwJ3MgZGF0YWJhc2UgaXMgYSB6aXAgb2YgQmFja3VwLUNBUm9sZVNlcnZpY2UncyBmb2xkZXIpIC0tLS0KZnVuY3Rpb24gSW5pdGlhbGl6ZS1DYVppcCB7IEFkZC1UeXBlIC1Bc3NlbWJseU5hbWUgU3lzdGVtLklPLkNvbXByZXNzaW9uLkZpbGVTeXN0ZW0gfQpmdW5jdGlvbiBOZXctQ2FaaXAoW3N0cmluZ10kZm5fRm9sZGVyLCBbc3RyaW5nXSRmbl9aaXApIHsKICAgIEluaXRpYWxpemUtQ2FaaXAKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9aaXApIHsgUmVtb3ZlLUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9aaXAgLUZvcmNlIH0KICAgIFtTeXN0ZW0uSU8uQ29tcHJlc3Npb24uWmlwRmlsZV06OkNyZWF0ZUZyb21EaXJlY3RvcnkoJGZuX0ZvbGRlciwgJGZuX1ppcCwgW1N5c3RlbS5JTy5Db21wcmVzc2lvbi5Db21wcmVzc2lvbkxldmVsXTo6T3B0aW1hbCwgJGZhbHNlKQp9CiMgJycgd2hlbiBldmVyeSBlbnRyeSBvZiB0aGUgemlwIGlzIGEgZmlsZSB1bmRlciBEYXRhQmFzZS8gd2l0aCBubyB3YXkgb3V0IG9mIHRoZSBmb2xkZXIgYW5kIGF0IGxlYXN0IG9uZSBpcyBhbiAuZWRiOyBlbHNlIHdoeSBub3QuCiMgJGZuX01heEJ5dGVzIGJvdW5kcyB3aGF0IHRoZSB6aXAgbWF5IHVucGFjayB0by4KZnVuY3Rpb24gR2V0LUNhWmlwUHJvYmxlbShbc3RyaW5nXSRmbl9aaXAsIFtpbnQ2NF0kZm5fTWF4Qnl0ZXMpIHsKICAgIEluaXRpYWxpemUtQ2FaaXAKICAgICRmbl96ID0gJG51bGwKICAgIHRyeSB7CiAgICAgICAgJGZuX3ogPSBbU3lzdGVtLklPLkNvbXByZXNzaW9uLlppcEZpbGVdOjpPcGVuUmVhZCgkZm5fWmlwKQogICAgICAgICRmbl90b3RhbCA9IFtpbnQ2NF0wCiAgICAgICAgJGZuX2VkYiA9ICRmYWxzZQogICAgICAgICRmbl9jb3VudCA9IDAKICAgICAgICBmb3JlYWNoICgkZm5fZSBpbiAkZm5fei5FbnRyaWVzKSB7CiAgICAgICAgICAgICRmbl9jb3VudCsrCiAgICAgICAgICAgICRmbl9uYW1lID0gKFtzdHJpbmddJGZuX2UuRnVsbE5hbWUpLlJlcGxhY2UoJ1wnLCAnLycpCiAgICAgICAgICAgIGlmICgkZm5fbmFtZS5FbmRzV2l0aCgnLycpKSB7IGNvbnRpbnVlIH0KICAgICAgICAgICAgJGZuX3NlZ3MgPSBAKCRmbl9uYW1lIC1zcGxpdCAnLycpCiAgICAgICAgICAgIGlmICgkZm5fbmFtZS5TdGFydHNXaXRoKCcvJykgLW9yICRmbl9uYW1lLkNvbnRhaW5zKCc6JykgLW9yICRmbl9zZWdzIC1jb250YWlucyAnLi4nIC1vciAkZm5fc2VncyAtY29udGFpbnMgJycpIHsgcmV0dXJuICd1bnNhZmVfZW50cnknIH0KICAgICAgICAgICAgaWYgKC1ub3QgJGZuX25hbWUuU3RhcnRzV2l0aCgnRGF0YUJhc2UvJywgW1N0cmluZ0NvbXBhcmlzb25dOjpPcmRpbmFsSWdub3JlQ2FzZSkpIHsgcmV0dXJuICd1bmV4cGVjdGVkX2VudHJ5JyB9CiAgICAgICAgICAgIGlmICgkZm5fbmFtZS5FbmRzV2l0aCgnLmVkYicsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7ICRmbl9lZGIgPSAkdHJ1ZSB9CiAgICAgICAgICAgICRmbl90b3RhbCArPSBbaW50NjRdJGZuX2UuTGVuZ3RoCiAgICAgICAgfQogICAgICAgIGlmICgkZm5fY291bnQgLWVxIDApIHsgcmV0dXJuICdlbXB0eScgfQogICAgICAgIGlmICgtbm90ICRmbl9lZGIpIHsgcmV0dXJuICdub19kYXRhYmFzZScgfQogICAgICAgIGlmICgkZm5fdG90YWwgLWd0ICRmbl9NYXhCeXRlcykgeyByZXR1cm4gJ3Rvb19sYXJnZScgfQogICAgICAgIHJldHVybiAnJwogICAgfSBjYXRjaCB7IHJldHVybiAnbm90X2FfemlwJyB9IGZpbmFsbHkgeyBpZiAoJG51bGwgLW5lICRmbl96KSB7ICRmbl96LkRpc3Bvc2UoKSB9IH0KfQojIFVucGFja3MgYSB6aXAgdGhhdCBHZXQtQ2FaaXBQcm9ibGVtIHBhc3NlZCBpbnRvIGFuIGVtcHR5IGZvbGRlciwgZW50cnkgYnkgZW50cnksIGVhY2ggY2hlY2tlZCB0byBsYW5kIGluc2lkZSBpdC4KZnVuY3Rpb24gRXhwYW5kLUNhWmlwKFtzdHJpbmddJGZuX1ppcCwgW3N0cmluZ10kZm5fRGVzdCkgewogICAgSW5pdGlhbGl6ZS1DYVppcAogICAgJGZuX3Jvb3QgPSBbSU8uUGF0aF06OkdldEZ1bGxQYXRoKCRmbl9EZXN0KS5UcmltRW5kKCdcJykgKyAnXCcKICAgICRmbl96ID0gW1N5c3RlbS5JTy5Db21wcmVzc2lvbi5aaXBGaWxlXTo6T3BlblJlYWQoJGZuX1ppcCkKICAgIHRyeSB7CiAgICAgICAgZm9yZWFjaCAoJGZuX2UgaW4gJGZuX3ouRW50cmllcykgewogICAgICAgICAgICAkZm5fbmFtZSA9IChbc3RyaW5nXSRmbl9lLkZ1bGxOYW1lKS5SZXBsYWNlKCdcJywgJy8nKQogICAgICAgICAgICBpZiAoJGZuX25hbWUuRW5kc1dpdGgoJy8nKSkgeyBjb250aW51ZSB9CiAgICAgICAgICAgICRmbl90YXJnZXQgPSBbSU8uUGF0aF06OkdldEZ1bGxQYXRoKChKb2luLVBhdGggJGZuX0Rlc3QgJGZuX25hbWUuUmVwbGFjZSgnLycsICdcJykpKQogICAgICAgICAgICBpZiAoLW5vdCAkZm5fdGFyZ2V0LlN0YXJ0c1dpdGgoJGZuX3Jvb3QsIFtTdHJpbmdDb21wYXJpc29uXTo6T3JkaW5hbElnbm9yZUNhc2UpKSB7IFN0b3AtV2l0aCAndW5zYWZlX2VudHJ5JyAnVGhlIGJhY2t1cCBob2xkcyBhIGZpbGUgdGhhdCB3b3VsZCBsYW5kIG91dHNpZGUgaXRzIGZvbGRlci4nIH0KICAgICAgICAgICAgJGZuX2RpciA9IFNwbGl0LVBhdGggLVBhcmVudCAkZm5fdGFyZ2V0CiAgICAgICAgICAgIGlmICgtbm90IChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9kaXIpKSB7ICRudWxsID0gTmV3LUl0ZW0gLUl0ZW1UeXBlIERpcmVjdG9yeSAtUGF0aCAkZm5fZGlyIH0KICAgICAgICAgICAgW1N5c3RlbS5JTy5Db21wcmVzc2lvbi5aaXBGaWxlRXh0ZW5zaW9uc106OkV4dHJhY3RUb0ZpbGUoJGZuX2UsICRmbl90YXJnZXQsICR0cnVlKQogICAgICAgIH0KICAgIH0gZmluYWxseSB7ICRmbl96LkRpc3Bvc2UoKSB9Cn0KIyAtLS0tIHRoZSBjb25maWd1cmF0aW9uIGV4cG9ydCAtLS0tCiMgJycgd2hlbiB0aGUgLnJlZyBmaWxlIGhvbGRzIG9ubHkga2V5cyBhdCBvciB1bmRlciBDZXJ0U3ZjXENvbmZpZ3VyYXRpb24gYW5kIGRlbGV0ZXMgbm90aGluZzsgZWxzZSB3aHkgbm90LgpmdW5jdGlvbiBHZXQtQ2FSZWdQcm9ibGVtKFtzdHJpbmddJGZuX1BhdGgpIHsKICAgICRmbl90ZXh0ID0gJycKICAgIHRyeSB7ICRmbl90ZXh0ID0gW0lPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fUGF0aCwgW1N5c3RlbS5UZXh0LkVuY29kaW5nXTo6VW5pY29kZSkgfSBjYXRjaCB7IHJldHVybiAndW5yZWFkYWJsZScgfQogICAgJGZuX2xpbmVzID0gQCgkZm5fdGV4dCAtc3BsaXQgImByP2BuIikKICAgIGlmICgkZm5fbGluZXMuQ291bnQgLWx0IDIgLW9yICRmbl9saW5lc1swXS5UcmltU3RhcnQoW2NoYXJdMHhGRUZGKSAtbmUgJ1dpbmRvd3MgUmVnaXN0cnkgRWRpdG9yIFZlcnNpb24gNS4wMCcpIHsgcmV0dXJuICdub3RfYV9yZWdfZmlsZScgfQogICAgJGZuX2tleXMgPSAwCiAgICBmb3JlYWNoICgkZm5fbCBpbiAkZm5fbGluZXMpIHsKICAgICAgICBpZiAoJGZuX2wuU3RhcnRzV2l0aCgnWycpKSB7CiAgICAgICAgICAgICRmbl9rZXlzKysKICAgICAgICAgICAgaWYgKC1ub3QgW3JlZ2V4XTo6SXNNYXRjaCgkZm5fbCwgJ15cW0hLRVlfTE9DQUxfTUFDSElORVxcU1lTVEVNXFxDdXJyZW50Q29udHJvbFNldFxcU2VydmljZXNcXENlcnRTdmNcXENvbmZpZ3VyYXRpb24oXFxbXlxdXFtdKyk/XF0kJykpIHsgcmV0dXJuICdmb3JlaWduX2tleScgfQogICAgICAgIH0KICAgIH0KICAgIGlmICgkZm5fa2V5cyAtZXEgMCkgeyByZXR1cm4gJ25vX2tleXMnIH0KICAgIHJldHVybiAnJwp9CmZ1bmN0aW9uIEV4cG9ydC1DYUNvbmZpZyhbc3RyaW5nXSRmbl9GaWxlKSB7CiAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRmlsZSkgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX0ZpbGUgLUZvcmNlIH0KICAgICRmbl9wcmV2ID0gJEVycm9yQWN0aW9uUHJlZmVyZW5jZQogICAgJEVycm9yQWN0aW9uUHJlZmVyZW5jZSA9ICdDb250aW51ZScKICAgIHRyeSB7ICRudWxsID0gJiByZWcuZXhlIGV4cG9ydCAnSEtMTVxTWVNURU1cQ3VycmVudENvbnRyb2xTZXRcU2VydmljZXNcQ2VydFN2Y1xDb25maWd1cmF0aW9uJyAkZm5fRmlsZSAveSAyPiYxOyAkZm5fY29kZSA9ICRMQVNURVhJVENPREUgfSBmaW5hbGx5IHsgJEVycm9yQWN0aW9uUHJlZmVyZW5jZSA9ICRmbl9wcmV2IH0KICAgIHJldHVybiAoJGZuX2NvZGUgLWVxIDAgLWFuZCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fRmlsZSkpCn0KZnVuY3Rpb24gSW1wb3J0LUNhQ29uZmlnKFtzdHJpbmddJGZuX0ZpbGUpIHsKICAgICRmbl9wcmV2ID0gJEVycm9yQWN0aW9uUHJlZmVyZW5jZQogICAgJEVycm9yQWN0aW9uUHJlZmVyZW5jZSA9ICdDb250aW51ZScKICAgIHRyeSB7ICRudWxsID0gJiByZWcuZXhlIGltcG9ydCAkZm5fRmlsZSAyPiYxOyAkZm5fY29kZSA9ICRMQVNURVhJVENPREUgfSBmaW5hbGx5IHsgJEVycm9yQWN0aW9uUHJlZmVyZW5jZSA9ICRmbl9wcmV2IH0KICAgIHJldHVybiAoJGZuX2NvZGUgLWVxIDApCn0KIyAtLS0tIGEgYmFja3VwJ3MgcGFydHMgYXMgYW4gYWN0aW9uIGlzIHRvbGQgb2YgdGhlbSAtLS0tCiMgJycgd2hlbiB0aGUgcGFydCBpcyBpbiB0aGUgZm9sZGVyIHdpdGggdGhlIHNpemUgYW5kIFNIQS0yNTYgdGhlIHNlcnZlciByZWNvcmRlZDsgZWxzZSB3aHkgbm90LgpmdW5jdGlvbiBHZXQtQ2FQYXJ0UHJvYmxlbShbc3RyaW5nXSRmbl9EaXIsICRmbl9QYXJ0LCBbc3RyaW5nXSRmbl9QcmVmaXgpIHsKICAgICRmbl9uYW1lID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX1BhcnQgJ25hbWUnKQogICAgaWYgKCRmbl9uYW1lIC1ub3RtYXRjaCAnXltBLVphLXowLTldW0EtWmEtejAtOS5fLV17MCw2M30kJykgeyByZXR1cm4gJ2JhZF9uYW1lJyB9CiAgICAkZm5fcGF0aCA9IEpvaW4tUGF0aCAkZm5fRGlyICgkZm5fUHJlZml4ICsgJGZuX25hbWUpCiAgICBpZiAoLW5vdCAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fcGF0aCAtUGF0aFR5cGUgTGVhZikpIHsgcmV0dXJuICdtaXNzaW5nJyB9CiAgICBpZiAoW2ludDY0XShHZXQtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX3BhdGgpLkxlbmd0aCAtbmUgW2ludDY0XShHZXQtUHJvcCAkZm5fUGFydCAnc2l6ZScpKSB7IHJldHVybiAnc2l6ZScgfQogICAgaWYgKChHZXQtRmlsZVNoYTI1NlRleHQgJGZuX3BhdGgpIC1uZSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX1BhcnQgJ3NoYTI1NicpKS5Ub0xvd2VySW52YXJpYW50KCkpIHsgcmV0dXJuICdoYXNoJyB9CiAgICByZXR1cm4gJycKfQoKIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiMgVGhlIHJlc3RvcmUncyBqb3VybmFsIChBRFItMDEwMywgcGFja2FnZSBDMSk6IG9uZSBlbnRyeSBwZXIgcmVzdG9yZSB1bmRlciBIS0xNXFNPRlRXQVJFXEVhc3lSTU1cQ0FcT3BzXDxvcElkPiwgdmFsdWUgImVudHJ5IiwgaW4KIyBob3N0cnVuJ3MgZW52ZWxvcGUgKGpvdXJuYWxWZXJzaW9uLCBvcElkLCBraW5kLCBhY3Rpb24sIHN0YXRlLCByZXZpc2lvbiwgYm9vdFRpbWUsIGNyZWF0ZWRBdCwgdXBkYXRlZEF0LCBlbmRlZEF0LCBlcnJvcikgd2l0aCB0aGUKIyByZXN0b3JlJ3Mgb3duIGZpZWxkcy4gSXQgaXMgd3JpdHRlbiB1bmRlciB0aGUgbWFjaGluZS13aWRlIG11dGV4IEdsb2JhbFxFYXN5Uk1NLUNBIGFuZCBmbHVzaGVkIGJlZm9yZSBhbnl0aGluZyBlbHNlIGdvZXMgb24uCiMgVGhlIHN0YXRlczogc3RhcnRpbmcsIHJ1bm5pbmcsIGludGVycnVwdGVkIChuZXZlciB3cml0dGVuOiB0aGUgcnVubmVyIGRlY2lkZXMgYXQgaXRzIG5leHQgc3RhcnQpLCBzdWNjZWVkZWQsIHJvbGxlZF9iYWNrLCBmYWlsZWQuCiMgU2hhcmVkIGJ5IHRoZSByZXN0b3JlIHNjcmlwdCwgdGhlIHN0YXR1cyBzY3JpcHQgYW5kIHRoZSBydW5uZXIuCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQpmdW5jdGlvbiBHZXQtQ2FTdGVwTmFtZXMgeyByZXR1cm4gQCgncHJlcGFyZScsICdjb2xsZWN0JywgJ3NhZmV0eV9jb3B5JywgJ3N0b3AnLCAncmVzdG9yZV9kYicsICdyZXN0b3JlX2NvbmZpZycsICdzdGFydCcsICdyZWFwcGx5JywgJ3RlbXBsYXRlcycsICdjcmwnLCAndmVyaWZ5JykgfQpmdW5jdGlvbiBHZXQtQ2FUYXNrTmFtZShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoJ0Vhc3lSTU0gQ0EgcmVzdG9yZSAnICsgJGZuX09wSWQuU3Vic3RyaW5nKDAsIDgpKSB9CmZ1bmN0aW9uIEdldC1DYVJ1bm5lckZpbGUoW3N0cmluZ10kZm5fU2hhKSB7IHJldHVybiAoJ2NhLXJlc3RvcmUtJyArICRmbl9TaGEuU3Vic3RyaW5nKDAsIDgpICsgJy5wczEnKSB9CiMgVGhlIHRhc2sncyBmb2xkZXI6IHBhcnRzLCB0aGUgdW5wYWNrZWQgZGF0YWJhc2UsIHRoZSBzYWZldHkgY29weSwgd2hhdCBjb2xsZWN0IHJlYWQuIEluc2lkZSB0aGUgcm9vdCdzIHByb3RlY3RlZCBmb2xkZXIuCmZ1bmN0aW9uIEdldC1DYVdvcmtGb2xkZXIoW3N0cmluZ10kZm5fT3BJZCkgeyByZXR1cm4gKEpvaW4tUGF0aCAoR2V0LUhvc3RSdW5Gb2xkZXIgJ0NBJykgJGZuX09wSWQuU3Vic3RyaW5nKDAsIDgpKSB9CmZ1bmN0aW9uIEluaXRpYWxpemUtQ2FSZWdpc3RyeSB7IEluaXRpYWxpemUtSG9zdFJ1blJlZ2lzdHJ5ICdDQScgQCgnT3BzJykgfQpmdW5jdGlvbiBMb2NrLUNhIHsgcmV0dXJuIChMb2NrLUhvc3RSdW4gJ0NBJykgfQpmdW5jdGlvbiBVbmxvY2stQ2EoJGZuX014KSB7IFVubG9jay1Ib3N0UnVuICRmbl9NeCB9CmZ1bmN0aW9uIFJlYWQtQ2FFbnRyeShbc3RyaW5nXSRmbl9PcElkKSB7IHJldHVybiAoUmVhZC1Ib3N0UnVuSnNvbiAnQ0EnICgnT3BzXCcgKyAkZm5fT3BJZCkgJ2VudHJ5JykgfQojIFdyaXRlcyBhbiBlbnRyeS4gVGhlIGNhbGxlciBob2xkcyB0aGUgbG9jay4gRXZlcnkgd3JpdGUgcmFpc2VzIHRoZSByZXZpc2lvbiBhbmQgc2V0cyB0aGUgY29tcHV0ZXIncyBib290IHRpbWUgYW5kIHRoZSB0aW1lLgpmdW5jdGlvbiBXcml0ZS1DYUVudHJ5KCRmbl9FKSB7CiAgICBTZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nIChbaW50XShHZXQtUHJvcCAkZm5fRSAncmV2aXNpb24nKSArIDEpCiAgICB0cnkgeyBTZXQtUHJvcCAkZm5fRSAnYm9vdFRpbWUnIChDb252ZXJ0VG8tVGltZVRleHQgKEdldC1Ib3N0Qm9vdFRpbWUpKSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBTZXQtUHJvcCAkZm5fRSAndXBkYXRlZEF0JyAoR2V0LU5vd1RleHQpCiAgICAkZm5fc3ViID0gJ09wc1wnICsgW3N0cmluZ10kZm5fRS5vcElkCiAgICBOZXctSG9zdFJ1blN1YktleSAnQ0EnICRmbl9zdWIKICAgIFNldC1Ib3N0UnVuVmFsdWUgJ0NBJyAkZm5fc3ViICdlbnRyeScgKENvbnZlcnRUby1Kc29uIC1JbnB1dE9iamVjdCAkZm5fRSAtQ29tcHJlc3MgLURlcHRoIDEwKQp9CmZ1bmN0aW9uIFRlc3QtQ2FTdGF0ZU9wZW4oW3N0cmluZ10kZm5fU3RhdGUpIHsgcmV0dXJuICgkZm5fU3RhdGUgLWVxICdzdGFydGluZycgLW9yICRmbl9TdGF0ZSAtZXEgJ3J1bm5pbmcnIC1vciAkZm5fU3RhdGUgLWVxICdpbnRlcnJ1cHRlZCcpIH0KIyBUaGUgb3BJZCBvZiB0aGUgcmVzdG9yZSB0aGF0IGlzIG5vdCBvdmVyLCBvciAnJy4gQSByZXN0b3JlIHdob3NlIGVudHJ5IGNhbm5vdCBiZSByZWFkIGNvdW50cyBhcyBvcGVuLgpmdW5jdGlvbiBHZXQtQ2FPcGVuT3BJZCB7CiAgICBmb3JlYWNoICgkZm5faWQgaW4gQChHZXQtSG9zdFJ1blN1YktleU5hbWVzICdDQScgJ09wcycpKSB7CiAgICAgICAgdHJ5IHsKICAgICAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX2lkCiAgICAgICAgICAgIGlmICgkbnVsbCAtbmUgJGZuX2UgLWFuZCAoVGVzdC1DYVN0YXRlT3BlbiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2UgJ3N0YXRlJykpKSkgeyByZXR1cm4gJGZuX2lkIH0KICAgICAgICB9IGNhdGNoIHsgcmV0dXJuICRmbl9pZCB9CiAgICB9CiAgICByZXR1cm4gJycKfQpmdW5jdGlvbiBOZXctQ2FTdGVwcyB7CiAgICAkZm5fb3V0ID0gQCgpCiAgICBmb3JlYWNoICgkZm5fbiBpbiBAKEdldC1DYVN0ZXBOYW1lcykpIHsgJGZuX291dCArPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgbmFtZSA9ICRmbl9uOyBzdGF0ZSA9ICdwZW5kaW5nJzsgYXQgPSAkbnVsbDsgbm90ZSA9ICcnIH0gfQogICAgcmV0dXJuIEAoJGZuX291dCkKfQojIFNldHMgYSBzdGVwJ3Mgc3RhdGUgaW4gdGhlIGVudHJ5IChpbiBtZW1vcnkpLiBTdGF0ZXM6IHBlbmRpbmcsIHJ1bm5pbmcsIGRvbmUsIHNraXBwZWQsIGZhaWxlZC4KZnVuY3Rpb24gU2V0LUNhU3RlcCgkZm5fRSwgW3N0cmluZ10kZm5fTmFtZSwgW3N0cmluZ10kZm5fU3RhdGUsIFtzdHJpbmddJGZuX05vdGUpIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX0Uuc3RlcHMpKSB7CiAgICAgICAgaWYgKFtzdHJpbmddJGZuX3MubmFtZSAtZXEgJGZuX05hbWUpIHsKICAgICAgICAgICAgU2V0LVByb3AgJGZuX3MgJ3N0YXRlJyAkZm5fU3RhdGUKICAgICAgICAgICAgU2V0LVByb3AgJGZuX3MgJ2F0JyAoR2V0LU5vd1RleHQpCiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9zICdub3RlJyAkZm5fTm90ZQogICAgICAgIH0KICAgIH0KfQojIFRoZSBuYW1lIG9mIHRoZSBmaXJzdCBzdGVwIHRoYXQgaXMgbm90IGRvbmUgb3Igc2tpcHBlZCwgJycgd2hlbiBub25lIGlzIGxlZnQuCmZ1bmN0aW9uIEdldC1DYUZpcnN0T3BlblN0ZXAoJGZuX0UpIHsKICAgIGZvcmVhY2ggKCRmbl9zIGluIEAoJGZuX0Uuc3RlcHMpKSB7CiAgICAgICAgJGZuX3N0ID0gW3N0cmluZ10kZm5fcy5zdGF0ZQogICAgICAgIGlmICgkZm5fc3QgLW5lICdkb25lJyAtYW5kICRmbl9zdCAtbmUgJ3NraXBwZWQnKSB7IHJldHVybiBbc3RyaW5nXSRmbl9zLm5hbWUgfQogICAgfQogICAgcmV0dXJuICcnCn0KIyByZXN0b3JlX3N0YXR1cydzIGFuc3dlcjoge3N0YXRlLCBzdGVwcywgcmVhcHBsaWVkLCByZWFzb259LiBzdGF0ZSBpcyBydW5uaW5nLCBzdWNjZWVkZWQsIHJvbGxlZF9iYWNrLCBmYWlsZWQgb3Igbm9uZS4KZnVuY3Rpb24gR2V0LUNhU3RhdHVzRGF0YShbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gW29yZGVyZWRdQHsgc3RhdGUgPSAnbm9uZSc7IHN0ZXBzID0gQCgpOyByZWFwcGxpZWQgPSAkbnVsbDsgcmVhc29uID0gJycgfSB9CiAgICAkZm5fcyA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICBpZiAoVGVzdC1DYVN0YXRlT3BlbiAkZm5fcykgeyAkZm5fcyA9ICdydW5uaW5nJyB9CiAgICAkZm5fc3RlcHMgPSBAKCkKICAgIGZvcmVhY2ggKCRmbl94IGluIEAoJGZuX2Uuc3RlcHMpKSB7ICRmbl9zdGVwcyArPSBbb3JkZXJlZF1AeyBuYW1lID0gW3N0cmluZ10kZm5feC5uYW1lOyBzdGF0ZSA9IFtzdHJpbmddJGZuX3guc3RhdGU7IGF0ID0gKEdldC1Qcm9wICRmbl94ICdhdCcpOyBub3RlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX3ggJ25vdGUnKSB9IH0KICAgICRmbl9yZWFzb24gPSAnJwogICAgJGZuX2VyciA9IEdldC1Qcm9wICRmbl9lICdlcnJvcicKICAgIGlmICgkbnVsbCAtbmUgJGZuX2VycikgeyAkZm5fcmVhc29uID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX2VyciAnY29kZScpIH0KICAgIHJldHVybiBbb3JkZXJlZF1AeyBzdGF0ZSA9ICRmbl9zOyBzdGVwcyA9IEAoJGZuX3N0ZXBzKTsgcmVhcHBsaWVkID0gKEdldC1Qcm9wICRmbl9lICdyZWFwcGxpZWQnKTsgcmVhc29uID0gJGZuX3JlYXNvbiB9Cn0KCiMgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQojIFRoZSBDQSByZXN0b3JlIHJ1bm5lciAoQURSLTAxMDMgc2VjdGlvbiA1LjQsIHBhY2thZ2UgQzEpLiBJdCBydW5zIG9uIHRoZSBDQSdzIGNvbXB1dGVyIGFzIFNZU1RFTSwgZnJvbSB0aGUgc2NoZWR1bGVkIHRhc2sKIyAiRWFzeVJNTSBDQSByZXN0b3JlIDxvcElkOD4iIChob3N0cnVuIHJvb3QgQ0EpLCBzbyBpdCBzdXJ2aXZlcyB0aGUgYWdlbnQsIHRoZSBzZXJ2ZXIgYW5kIGEgcmVzdGFydC4gVGhlIHRhc2sgYWxzbyBzdGFydHMgYXQgYm9vdC4KIwojIFdoYXQgaXQgZG9lcyB3aGVuIGl0IGlzIHN0YXJ0ZWQgYW5kIGZpbmRzIGFuIGVudHJ5IHRoYXQgaXMgYWxyZWFkeSBydW5uaW5nICh0aGUgY29tcHV0ZXIgcmVzdGFydGVkLCBvciB0aGUgcHJvY2VzcyB3YXMga2lsbGVkKToKIwojICAgZmlyc3Qgc3RlcCBub3QgZG9uZSAgICAgICAgd2hhdCB0aGUgcnVubmVyIGRvZXMKIyAgIHByZXBhcmUgICAgICAgICAgICAgICAgICAgIGVuZHMgImZhaWxlZCI7IG5vdGhpbmcgd2FzIGNoYW5nZWQKIyAgIGNvbGxlY3QsIHNhZmV0eV9jb3B5ICAgICAgIGdvZXMgb24gZnJvbSB0aGVyZSAodGhleSBvbmx5IHJlYWQsIG9yIHdyaXRlIHRoZSBzYWZldHkgY29weSBhZ2FpbikKIyAgIHN0b3AgICAgICAgICAgICAgICAgICAgICAgIGVuZHMgImZhaWxlZCI6IHRoZSBzdGFydCB0eXBlIGlzIHB1dCBiYWNrIGFuZCBDZXJ0U3ZjIGlzIHN0YXJ0ZWQKIyAgIHJlc3RvcmVfZGIsIHJlc3RvcmVfY29uZmlnIHJvbGxzIGJhY2s6IHRoZSBzYWZldHkgY29weSBnb2VzIGJhY2ssIHRoZSBzdGFydCB0eXBlIGdvZXMgYmFjaywgQ2VydFN2YyBzdGFydHMKIyAgIHN0YXJ0IC4uIHZlcmlmeSAgICAgICAgICAgIGdvZXMgb24gZnJvbSB0aGVyZSAoZXZlcnkgb25lIGlzIHNhZmUgdG8gcmVwZWF0KQojCiMgQSByb2xsYmFjayB0aGF0IHdhcyBhbHJlYWR5IGJlZ3VuIGlzIGZpbmlzaGVkIHRoZSBzYW1lIHdheSB3aGF0ZXZlciB0aGUgc3RlcHMgc2F5LgojIFRoaXMgZmlsZSBob2xkcyBmdW5jdGlvbiBkZWZpbml0aW9ucyBvbmx5OyBnZW4uc2ggcHV0cyB0aGUgbGlicmFyaWVzIGluIGZyb250IG9mIGl0IGFuZCB0aGUgY2FsbCBhZnRlciBpdC4KIyA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CmZ1bmN0aW9uIEdldC1DYVN0b3BQYXJ0cyhbc3RyaW5nXSRmbl9UZXh0KSB7CiAgICAkZm5fbSA9IFtyZWdleF06Ok1hdGNoKCRmbl9UZXh0LCAnRUFTWVJNTS1TVE9QIChbYS16XVthLXowLTlfXXswLDM5fSk6IChbXiJdKiknKQogICAgaWYgKCRmbl9tLlN1Y2Nlc3MpIHsgcmV0dXJuIFtwc2N1c3RvbW9iamVjdF1AeyBjb2RlID0gJGZuX20uR3JvdXBzWzFdLlZhbHVlOyBtZXNzYWdlID0gJGZuX20uR3JvdXBzWzJdLlZhbHVlLlRyaW0oKSB9IH0KICAgICRmbl90ID0gJGZuX1RleHQKICAgIGlmICgkZm5fdC5MZW5ndGggLWd0IDMwMCkgeyAkZm5fdCA9ICRmbl90LlN1YnN0cmluZygwLCAzMDApIH0KICAgIHJldHVybiBbcHNjdXN0b21vYmplY3RdQHsgY29kZSA9ICdjb21tYW5kX2ZhaWxlZCc7IG1lc3NhZ2UgPSAkZm5fdCB9Cn0KZnVuY3Rpb24gR2V0LUNhRXJyb3JQYXJ0cygkZm5fRXJyKSB7CiAgICAkZm5fdGV4dCA9ICcnCiAgICAkZm5fZXggPSAkZm5fRXJyLkV4Y2VwdGlvbgogICAgd2hpbGUgKCRudWxsIC1uZSAkZm5fZXgpIHsgJGZuX3RleHQgKz0gJyAnICsgJGZuX2V4Lk1lc3NhZ2U7ICRmbl9leCA9ICRmbl9leC5Jbm5lckV4Y2VwdGlvbiB9CiAgICByZXR1cm4gKEdldC1DYVN0b3BQYXJ0cyAkZm5fdGV4dCkKfQoKIyAtLS0tIGNoYW5naW5nIHRoZSBlbnRyeSAoZWFjaCByZWFkIGFnYWluIHVuZGVyIHRoZSBsb2NrLCBzbyBub3RoaW5nIHRoZSBzdGF0dXMgb3IgYW5vdGhlciB3cml0ZSBzZXQgaXMgbG9zdCkgLS0tLQpmdW5jdGlvbiBTYXZlLUNhU3RlcChbc3RyaW5nXSRmbl9PcElkLCBbc3RyaW5nXSRmbl9OYW1lLCBbc3RyaW5nXSRmbl9TdGF0ZSwgW3N0cmluZ10kZm5fTm90ZSkgewogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2UpIHsgcmV0dXJuIH0KICAgICAgICBTZXQtQ2FTdGVwICRmbl9lICRmbl9OYW1lICRmbl9TdGF0ZSAkZm5fTm90ZQogICAgICAgIFdyaXRlLUNhRW50cnkgJGZuX2UKICAgIH0gZmluYWxseSB7IFVubG9jay1DYSAkZm5fbXggfQp9CmZ1bmN0aW9uIFNldC1DYUZpZWxkKFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX0ZpZWxkLCAkZm5fVmFsdWUpIHsKICAgICRmbl9teCA9IExvY2stQ2EKICAgIHRyeSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHJldHVybiB9CiAgICAgICAgU2V0LVByb3AgJGZuX2UgJGZuX0ZpZWxkICRmbl9WYWx1ZQogICAgICAgIFdyaXRlLUNhRW50cnkgJGZuX2UKICAgIH0gZmluYWxseSB7IFVubG9jay1DYSAkZm5fbXggfQp9CiMgRW5kcyB0aGUgZW50cnkuICRmbl9TdGF0ZSBpcyBzdWNjZWVkZWQsIHJvbGxlZF9iYWNrIG9yIGZhaWxlZDsgJGZuX0NvZGUgYW5kICRmbl9NZXNzYWdlIHNheSB3aHkgd2hlbiBpdCBpcyBub3Qgc3VjY2VlZGVkLgpmdW5jdGlvbiBDbG9zZS1DYUVudHJ5KFtzdHJpbmddJGZuX09wSWQsIFtzdHJpbmddJGZuX1N0YXRlLCBbc3RyaW5nXSRmbl9Db2RlLCBbc3RyaW5nXSRmbl9NZXNzYWdlKSB7CiAgICAkZm5fbXggPSBMb2NrLUNhCiAgICB0cnkgewogICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICAgICAgaWYgKCRudWxsIC1lcSAkZm5fZSkgeyByZXR1cm4gfQogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJGZuX1N0YXRlCiAgICAgICAgU2V0LVByb3AgJGZuX2UgJ2VuZGVkQXQnIChHZXQtTm93VGV4dCkKICAgICAgICBpZiAoJGZuX0NvZGUgLW5lICcnKSB7IFNldC1Qcm9wICRmbl9lICdlcnJvcicgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjb2RlID0gJGZuX0NvZGU7IG1lc3NhZ2UgPSAkZm5fTWVzc2FnZSB9KSB9CiAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9Cn0KCiMgLS0tLSB0aGUgc2VydmljZSAtLS0tCmZ1bmN0aW9uIFdhaXQtQ2FTZXJ2aWNlKFtzdHJpbmddJGZuX1N0YXR1cywgW2ludF0kZm5fU2Vjb25kcykgewogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLUVycm9yQWN0aW9uIFN0b3AKICAgICRmbl9zdmMuV2FpdEZvclN0YXR1cygkZm5fU3RhdHVzLCBbVGltZVNwYW5dOjpGcm9tU2Vjb25kcygkZm5fU2Vjb25kcykpCn0KIyBQdXRzIHRoZSBzdGFydCB0eXBlIGJhY2sgYXMgdGhlIGVudHJ5IHJlY29yZGVkIGl0ICgnQXV0bycsICdNYW51YWwnIG9yICdEaXNhYmxlZCcgYXMgV01JIG5hbWVzIHRoZW0pLgpmdW5jdGlvbiBSZXN0b3JlLUNhU2VydmljZU1vZGUoJGZuX0UpIHsKICAgICRmbl9tb2RlID0gW3N0cmluZ10oR2V0LVByb3AgJGZuX0UgJ3N0YXJ0TW9kZScpCiAgICBpZiAoJGZuX21vZGUgLWVxICdBdXRvJykgeyBTZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1TdGFydHVwVHlwZSBBdXRvbWF0aWMgfQogICAgZWxzZWlmICgkZm5fbW9kZSAtZXEgJ01hbnVhbCcpIHsgU2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtU3RhcnR1cFR5cGUgTWFudWFsIH0KICAgIGVsc2VpZiAoJGZuX21vZGUgLWVxICdEaXNhYmxlZCcpIHsgU2V0LVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtU3RhcnR1cFR5cGUgRGlzYWJsZWQgfQp9CiMgU3RhcnRzIHRoZSBzZXJ2aWNlIGFnYWluIHdoZW4gaXQgcmFuIGJlZm9yZSB0aGUgcmVzdG9yZSBiZWdhbiAoYSBDQSB0aGF0IHdhcyBzdG9wcGVkIGlzIGxlZnQgc3RvcHBlZCkuCmZ1bmN0aW9uIFJlc3RvcmUtQ2FTZXJ2aWNlUnVuKCRmbl9FKSB7CiAgICAkZm5fd2FzID0gR2V0LVByb3AgJGZuX0UgJ3dhc1J1bm5pbmcnCiAgICBpZiAoJG51bGwgLWVxICRmbl93YXMgLW9yIFtib29sXSRmbl93YXMpIHsgU3RhcnQtQ2FTZXJ2aWNlIH0KfQpmdW5jdGlvbiBTdGFydC1DYVNlcnZpY2UgewogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbc3RyaW5nXSRmbl9zdmMuU3RhdHVzIC1uZSAnUnVubmluZycpIHsKICAgICAgICBTdGFydC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMKICAgICAgICBXYWl0LUNhU2VydmljZSAnUnVubmluZycgNjAwCiAgICB9Cn0KZnVuY3Rpb24gU3RvcC1DYVNlcnZpY2UgewogICAgJGZuX3N2YyA9IEdldC1TZXJ2aWNlIC1OYW1lIENlcnRTdmMgLUVycm9yQWN0aW9uIFN0b3AKICAgIGlmIChbc3RyaW5nXSRmbl9zdmMuU3RhdHVzIC1uZSAnU3RvcHBlZCcpIHsKICAgICAgICBTdG9wLVNlcnZpY2UgLU5hbWUgQ2VydFN2YyAtRm9yY2UKICAgICAgICBXYWl0LUNhU2VydmljZSAnU3RvcHBlZCcgMTIwCiAgICB9Cn0KCiMgLS0tLSB0aGUgc3RlcHMuIEVhY2ggdGFrZXMgdGhlIGVudHJ5IGFzIGl0IHdhcyByZWFkLCBtYXkgY2hhbmdlIHRoZSBmaWxlcyBhbmQgdGhlIENBLCBhbmQgcmVjb3JkcyB3aGF0IGl0IGZvdW5kIGluIHRoZSBlbnRyeS4gLS0tLQpmdW5jdGlvbiBTdGVwLUNhUHJlcGFyZSgkZm5fRSkgewogICAgJGZuX2RpciA9IEdldC1DYVdvcmtGb2xkZXIgKFtzdHJpbmddJGZuX0Uub3BJZCkKICAgICRmbl9wYXJ0cyA9IEpvaW4tUGF0aCAkZm5fZGlyICdwYXJ0cycKICAgIGZvcmVhY2ggKCRmbl9wYXJ0IGluIEAoJGZuX0UucGFydHMpKSB7CiAgICAgICAgJGZuX3doeSA9IEdldC1DYVBhcnRQcm9ibGVtICRmbl9wYXJ0cyAkZm5fcGFydCAnJwogICAgICAgIGlmICgkZm5fd2h5IC1uZSAnJykgeyBTdG9wLVdpdGggJ3BhcnRfY2hhbmdlZCcgKCdBIHBhcnQgb2YgdGhlIGJhY2t1cCBpcyBtaXNzaW5nIG9yIGNoYW5nZWQgKCcgKyBbc3RyaW5nXSRmbl9wYXJ0Lm5hbWUgKyAnLCAnICsgJGZuX3doeSArICcpLicpIH0KICAgIH0KICAgICRmbl9kYiA9IEpvaW4tUGF0aCAkZm5fZGlyICdkYicKICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9kYikgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2RiIC1SZWN1cnNlIC1Gb3JjZSB9CiAgICAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX2RiCiAgICAkZm5fd2h5ID0gR2V0LUNhWmlwUHJvYmxlbSAoSm9pbi1QYXRoICRmbl9wYXJ0cyAnZGF0YWJhc2UuemlwJykgKFtpbnQ2NF00Mjk0OTY3Mjk2KQogICAgaWYgKCRmbl93aHkgLW5lICcnKSB7IFN0b3AtV2l0aCAnYmFja3VwX2JhZCcgKCdUaGUgZGF0YWJhc2UgcGFydCBvZiB0aGUgYmFja3VwIGlzIG5vdCB1c2FibGUgKCcgKyAkZm5fd2h5ICsgJykuJykgfQogICAgRXhwYW5kLUNhWmlwIChKb2luLVBhdGggJGZuX3BhcnRzICdkYXRhYmFzZS56aXAnKSAkZm5fZGIKICAgIGlmIChbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ3Jlc3RvcmVDb25maWcnKSkgewogICAgICAgICRmbl93aHkgPSBHZXQtQ2FSZWdQcm9ibGVtIChKb2luLVBhdGggJGZuX3BhcnRzICdjb25maWcucmVnJykKICAgICAgICBpZiAoJGZuX3doeSAtbmUgJycpIHsgU3RvcC1XaXRoICdiYWNrdXBfYmFkJyAoJ1RoZSBjb25maWd1cmF0aW9uIHBhcnQgb2YgdGhlIGJhY2t1cCBpcyBub3QgdXNhYmxlICgnICsgJGZuX3doeSArICcpLicpIH0KICAgIH0KICAgICRmbl9saXZlID0gR2V0LUNhQ3JsTnVtYmVyCiAgICAkZm5fcHJlID0gJGZuX2xpdmUKICAgICRmbl9iayA9IEdldC1Qcm9wICRmbl9FICdjcmxOdW1iZXInCiAgICBpZiAoJG51bGwgLW5lICRmbl9iayAtYW5kICgkbnVsbCAtZXEgJGZuX3ByZSAtb3IgW2ludDY0XSRmbl9iayAtZ3QgJGZuX3ByZSkpIHsgJGZuX3ByZSA9IFtpbnQ2NF0kZm5fYmsgfQogICAgaWYgKCRudWxsIC1uZSAkZm5fbGl2ZSAtYW5kICRudWxsIC1uZSAkZm5fYmsgLWFuZCAoJGZuX2xpdmUgLSBbaW50NjRdJGZuX2JrKSAtZ3QgW2ludDY0XShHZXQtUHJvcCAkZm5fRSAnbWF4Q3JsR2FwJykpIHsgU3RvcC1XaXRoICdjcmxfZ2FwX3Rvb19sYXJnZScgJ1RoZSBDUkwgbnVtYmVyIGhhcyBtb3ZlZCB0b28gZmFyIHNpbmNlIHRoZSBiYWNrdXAuJyB9CiAgICBTZXQtQ2FGaWVsZCAoW3N0cmluZ10kZm5fRS5vcElkKSAncHJlQ3JsJyAkZm5fcHJlCiAgICBTZXQtQ2FGaWVsZCAoW3N0cmluZ10kZm5fRS5vcElkKSAnc3RhcnRNb2RlJyAoR2V0LUNhU2VydmljZU1vZGUpCiAgICBTZXQtQ2FGaWVsZCAoW3N0cmluZ10kZm5fRS5vcElkKSAnd2FzUnVubmluZycgKFRlc3QtQ2FTZXJ2aWNlUnVubmluZykKICAgIHJldHVybiAnVGhlIHBhcnRzIGFyZSBpbiBwbGFjZSBhbmQgdGhlIGRhdGFiYXNlIGlzIHVucGFja2VkLicKfQpmdW5jdGlvbiBTdGVwLUNhQ29sbGVjdCgkZm5fRSkgewogICAgJGZuX29wSWQgPSBbc3RyaW5nXSRmbl9FLm9wSWQKICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICBpZiAoJG51bGwgLWVxICRmbl9jYSkgeyBTdG9wLVdpdGggJ21vZHVsZV9taXNzaW5nJyAnTm8gY2VydGlmaWNhdGlvbiBhdXRob3JpdHkgaXMgY29uZmlndXJlZCBvbiB0aGlzIGNvbXB1dGVyLicgfQogICAgJGZuX2NmZyA9IEdldC1DYUNvbmZpZ1N0cmluZyAkZm5fY2EKICAgICRmbl9zaW5jZSA9IChDb252ZXJ0VG8tVXRjVGltZSAkZm5fRS5iYWNrdXBUaW1lKS5Ub0xvY2FsVGltZSgpCiAgICAkZm5fcmV2b2tlZCA9IEdldC1DYVJvd3MgJGZuX2NmZyBAKCdTZXJpYWxOdW1iZXInLCAnUmV2b2tlZFJlYXNvbicsICdSZXZva2VkV2hlbicpIEAoQCgnRGlzcG9zaXRpb24nLCAxLCAyMSksIEAoJ1Jldm9rZWRXaGVuJywgOCwgJGZuX3NpbmNlKSkKICAgICRmbl9vdXQgPSBbb3JkZXJlZF1AeyBkYk9wZW4gPSAkZmFsc2U7IHJldm9rZWQgPSBAKCk7IGlzc3VlZCA9IEAoKSB9CiAgICBpZiAoJG51bGwgLW5lICRmbl9yZXZva2VkKSB7CiAgICAgICAgJGZuX291dC5kYk9wZW4gPSAkdHJ1ZQogICAgICAgICRmbl9saXN0ID0gQCgpCiAgICAgICAgZm9yZWFjaCAoJGZuX3IgaW4gQCgkZm5fcmV2b2tlZCkpIHsKICAgICAgICAgICAgJGZuX3doZW4gPSAkbnVsbAogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRmbl9yWydSZXZva2VkV2hlbiddKSB7ICRmbl93aGVuID0gQ29udmVydFRvLVRpbWVUZXh0IChbZGF0ZXRpbWVdJGZuX3JbJ1Jldm9rZWRXaGVuJ10pLlRvVW5pdmVyc2FsVGltZSgpIH0KICAgICAgICAgICAgJGZuX2xpc3QgKz0gW29yZGVyZWRdQHsgc2VyaWFsID0gKFtzdHJpbmddJGZuX3JbJ1NlcmlhbE51bWJlciddKS5Ub0xvd2VySW52YXJpYW50KCk7IHJlYXNvbiA9IFtpbnRdJGZuX3JbJ1Jldm9rZWRSZWFzb24nXTsgYXQgPSAkZm5fd2hlbiB9CiAgICAgICAgfQogICAgICAgICRmbl9vdXQucmV2b2tlZCA9IEAoJGZuX2xpc3QpCiAgICAgICAgIyBlYWNoIGNlcnRpZmljYXRlIGlzc3VlZCBzaW5jZSBnb2VzIHRvIGl0cyBvd24gZmlsZSAoYSBsaXN0IG9mIHRoZW0gaW4gb25lIHRleHQgd291bGQgYmUgdG9vIGxhcmdlIGZvciBXaW5kb3dzIFBvd2VyU2hlbGwgNS4xIHRvIHJlYWQgYmFjaykKICAgICAgICAkZm5faXNzdWVkRGlyID0gSm9pbi1QYXRoIChHZXQtQ2FXb3JrRm9sZGVyICRmbl9vcElkKSAnaXNzdWVkJwogICAgICAgIGlmIChUZXN0LVBhdGggLUxpdGVyYWxQYXRoICRmbl9pc3N1ZWREaXIpIHsgUmVtb3ZlLUl0ZW0gLUxpdGVyYWxQYXRoICRmbl9pc3N1ZWREaXIgLVJlY3Vyc2UgLUZvcmNlIH0KICAgICAgICAkbnVsbCA9IE5ldy1JdGVtIC1JdGVtVHlwZSBEaXJlY3RvcnkgLVBhdGggJGZuX2lzc3VlZERpcgogICAgICAgICRmbl9pc3N1ZWQgPSBAKCkKICAgICAgICBmb3JlYWNoICgkZm5fZGlzcCBpbiBAKDIwLCAyMSkpIHsKICAgICAgICAgICAgJGZuX3Jvd3MgPSBHZXQtQ2FSb3dzICRmbl9jZmcgQCgnU2VyaWFsTnVtYmVyJywgJ1Jhd0NlcnRpZmljYXRlJykgQChAKCdEaXNwb3NpdGlvbicsIDEsICRmbl9kaXNwKSwgQCgnU3VibWl0dGVkV2hlbicsIDgsICRmbl9zaW5jZSkpCiAgICAgICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3Jvd3MpIHsgU3RvcC1XaXRoICdkYXRhYmFzZV9jbG9zZWQnICdUaGUgQ0EgZGF0YWJhc2Ugc3RvcHBlZCBhbnN3ZXJpbmcgd2hpbGUgaXQgd2FzIHJlYWQuJyB9CiAgICAgICAgICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoJGZuX3Jvd3MpKSB7CiAgICAgICAgICAgICAgICAkZm5fc2VyaWFsID0gKFtzdHJpbmddJGZuX3JbJ1NlcmlhbE51bWJlciddKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICAgICAgICAgIGlmICgkZm5fc2VyaWFsIC1ub3RtYXRjaCAnXlswLTlhLWZdezIsNDB9JCcpIHsgY29udGludWUgfQogICAgICAgICAgICAgICAgW0lPLkZpbGVdOjpXcml0ZUFsbEJ5dGVzKChKb2luLVBhdGggJGZuX2lzc3VlZERpciAoJGZuX3NlcmlhbCArICcuY2VyJykpLCBbQ29udmVydF06OkZyb21CYXNlNjRTdHJpbmcoKFtzdHJpbmddJGZuX3JbJ1Jhd0NlcnRpZmljYXRlJ10gLXJlcGxhY2UgJ1xzJywgJycpKSkKICAgICAgICAgICAgICAgICRmbl9pc3N1ZWQgKz0gJGZuX3NlcmlhbAogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRmbl9vdXQuaXNzdWVkID0gQCgkZm5faXNzdWVkKQogICAgfQogICAgW0lPLkZpbGVdOjpXcml0ZUFsbFRleHQoKEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAkZm5fb3BJZCkgJ2NvbGxlY3QuanNvbicpLCAoQ29udmVydFRvLUpzb24gLUlucHV0T2JqZWN0ICRmbl9vdXQgLUNvbXByZXNzIC1EZXB0aCA2KSwgKE5ldy1PYmplY3QgU3lzdGVtLlRleHQuVVRGOEVuY29kaW5nKCRmYWxzZSkpKQogICAgU2V0LUNhRmllbGQgJGZuX29wSWQgJ2RiT3BlbicgKFtib29sXSRmbl9vdXQuZGJPcGVuKQogICAgaWYgKC1ub3QgW2Jvb2xdJGZuX291dC5kYk9wZW4gLWFuZCAtbm90IFtib29sXShHZXQtUHJvcCAkZm5fRSAnYWNrT3V0c2lkZScpKSB7IFN0b3AtV2l0aCAnbmVlZHNfYWNrJyAnVGhlIENBIGRhdGFiYXNlIGRvZXMgbm90IG9wZW4sIHNvIHdoYXQgd2FzIHJldm9rZWQgb3IgaXNzdWVkIHNpbmNlIHRoZSBiYWNrdXAgY2Fubm90IGJlIHJlYWQsIGFuZCB0aGUgcmVzdG9yZSB3YXMgbm90IGNvbmZpcm1lZCB3aXRob3V0IGl0LicgfQogICAgaWYgKC1ub3QgW2Jvb2xdJGZuX291dC5kYk9wZW4pIHsgcmV0dXJuICdUaGUgZGF0YWJhc2UgZGlkIG5vdCBvcGVuOyBvbmx5IHRoZSByZXZvY2F0aW9ucyBFYXN5Uk1NIG1hZGUgYXJlIHJlLWFwcGxpZWQuJyB9CiAgICByZXR1cm4gKCcnICsgQCgkZm5fb3V0LnJldm9rZWQpLkNvdW50ICsgJyByZXZva2VkIGFuZCAnICsgQCgkZm5fb3V0Lmlzc3VlZCkuQ291bnQgKyAnIGlzc3VlZCBzaW5jZSB0aGUgYmFja3VwLicpCn0KZnVuY3Rpb24gU3RlcC1DYVNhZmV0eUNvcHkoJGZuX0UpIHsKICAgICRmbl9vcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAkZm5fZGlyID0gSm9pbi1QYXRoIChHZXQtQ2FXb3JrRm9sZGVyICRmbl9vcElkKSAnc2FmZXR5JwogICAgaWYgKC1ub3QgW2Jvb2xdKEdldC1Qcm9wICRmbl9FICdkYk9wZW4nKSkgeyByZXR1cm4gJ3NraXBwZWQ6IHRoZSBsaXZlIGRhdGFiYXNlIGRpZCBub3Qgb3Blbiwgc28gdGhlcmUgaXMgbm90aGluZyB0byBjb3B5LicgfQogICAgaWYgKFRlc3QtUGF0aCAtTGl0ZXJhbFBhdGggJGZuX2RpcikgeyBSZW1vdmUtSXRlbSAtTGl0ZXJhbFBhdGggJGZuX2RpciAtUmVjdXJzZSAtRm9yY2UgfQogICAgJGZuX2NhID0gSm9pbi1QYXRoICRmbl9kaXIgJ2NhJwogICAgJG51bGwgPSBOZXctSXRlbSAtSXRlbVR5cGUgRGlyZWN0b3J5IC1QYXRoICRmbl9jYSAtRm9yY2UKICAgICRudWxsID0gQmFja3VwLUNBUm9sZVNlcnZpY2UgLVBhdGggJGZuX2NhIC1EYXRhYmFzZU9ubHkgLUZvcmNlCiAgICBpZiAoLW5vdCAoRXhwb3J0LUNhQ29uZmlnIChKb2luLVBhdGggJGZuX2RpciAnY29uZmlnLnJlZycpKSkgeyBTdG9wLVdpdGggJ3NhZmV0eV9jb3B5X2ZhaWxlZCcgJ1RoZSBDQSBjb25maWd1cmF0aW9uIGNvdWxkIG5vdCBiZSBjb3BpZWQuJyB9CiAgICBpZiAoQChHZXQtQ2hpbGRJdGVtIC1MaXRlcmFsUGF0aCAoSm9pbi1QYXRoICRmbl9jYSAnRGF0YUJhc2UnKSAtRmlsdGVyICcqLmVkYicgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUpLkNvdW50IC1lcSAwKSB7IFN0b3AtV2l0aCAnc2FmZXR5X2NvcHlfZmFpbGVkJyAnVGhlIHNhZmV0eSBjb3B5IG9mIHRoZSBkYXRhYmFzZSBpcyBlbXB0eS4nIH0KICAgIFNldC1DYUZpZWxkICRmbl9vcElkICdoYXNTYWZldHknICR0cnVlCiAgICByZXR1cm4gJ1RoZSBkYXRhYmFzZSBhbmQgdGhlIGNvbmZpZ3VyYXRpb24gYXJlIGNvcGllZC4nCn0KZnVuY3Rpb24gU3RlcC1DYVN0b3AoJGZuX0UpIHsKICAgICRmbl9vcElkID0gW3N0cmluZ10kZm5fRS5vcElkCiAgICAkZm5fbW9kZSA9IEdldC1DYVNlcnZpY2VNb2RlCiAgICBpZiAoW3N0cmluZ10oR2V0LVByb3AgJGZuX0UgJ3N0YXJ0TW9kZScpIC1lcSAnJykgeyBTZXQtQ2FGaWVsZCAkZm5fb3BJZCAnc3RhcnRNb2RlJyAkZm5fbW9kZSB9CiAgICBTZXQtU2VydmljZSAtTmFtZSBDZXJ0U3ZjIC1TdGFydHVwVHlwZSBNYW51YWwKICAgIFN0b3AtQ2FTZXJ2aWNlCiAgICByZXR1cm4gJ0NlcnRpZmljYXRlIFNlcnZpY2VzIGlzIHN0b3BwZWQgYW5kIHNldCB0byBzdGFydCBieSBoYW5kIHVudGlsIHRoZSByZXN0b3JlIGVuZHMuJwp9CmZ1bmN0aW9uIFN0ZXAtQ2FSZXN0b3JlRGIoJGZuX0UpIHsKICAgICRmbl9kYiA9IEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAoW3N0cmluZ10kZm5fRS5vcElkKSkgJ2RiJwogICAgJG51bGwgPSBSZXN0b3JlLUNBUm9sZVNlcnZpY2UgLVBhdGggJGZuX2RiIC1EYXRhYmFzZU9ubHkgLUZvcmNlCiAgICByZXR1cm4gJ1RoZSBkYXRhYmFzZSBpcyByZXN0b3JlZC4nCn0KZnVuY3Rpb24gU3RlcC1DYVJlc3RvcmVDb25maWcoJGZuX0UpIHsKICAgICRmbl9maWxlID0gSm9pbi1QYXRoIChKb2luLVBhdGggKEdldC1DYVdvcmtGb2xkZXIgKFtzdHJpbmddJGZuX0Uub3BJZCkpICdwYXJ0cycpICdjb25maWcucmVnJwogICAgaWYgKC1ub3QgKEltcG9ydC1DYUNvbmZpZyAkZm5fZmlsZSkpIHsgU3RvcC1XaXRoICdjb25maWdfaW1wb3J0X2ZhaWxlZCcgJ1RoZSBDQSBjb25maWd1cmF0aW9uIGNvdWxkIG5vdCBiZSBpbXBvcnRlZC4nIH0KICAgIFNldC1DYUZpZWxkIChbc3RyaW5nXSRmbl9FLm9wSWQpICdjb25maWdSZXN0b3JlZCcgJHRydWUKICAgIHJldHVybiAnVGhlIGNvbmZpZ3VyYXRpb24gaXMgcmVzdG9yZWQuJwp9CmZ1bmN0aW9uIFN0ZXAtQ2FTdGFydCgkZm5fRSkgewogICAgU3RhcnQtQ2FTZXJ2aWNlCiAgICByZXR1cm4gJ0NlcnRpZmljYXRlIFNlcnZpY2VzIGlzIHJ1bm5pbmcuJwp9CmZ1bmN0aW9uIFN0ZXAtQ2FSZWFwcGx5KCRmbl9FKSB7CiAgICAkZm5fb3BJZCA9IFtzdHJpbmddJGZuX0Uub3BJZAogICAgJGZuX2NhID0gR2V0LUNhU3RhdGUKICAgICRmbl9jZmcgPSBHZXQtQ2FDb25maWdTdHJpbmcgJGZuX2NhCiAgICAkZm5fZGlyID0gR2V0LUNhV29ya0ZvbGRlciAkZm5fb3BJZAogICAgJGZuX2NvbCA9IFtJTy5GaWxlXTo6UmVhZEFsbFRleHQoKEpvaW4tUGF0aCAkZm5fZGlyICdjb2xsZWN0Lmpzb24nKSkKICAgICRmbl9jID0gQ29udmVydEZyb20tSnNvbiAtSW5wdXRPYmplY3QgJGZuX2NvbAogICAgJGZuX2ltcG9ydGVkID0gMAogICAgJGZuX3Jldm9rZWROID0gMAogICAgJGZuX2ZhaWxlZCA9IEAoKQogICAgIyB0aGUgY2VydGlmaWNhdGVzIGlzc3VlZCBzaW5jZSB0aGUgYmFja3VwIHRoYXQgdGhlIHJlc3RvcmVkIGRhdGFiYXNlIGRvZXMgbm90IGhhdmUKICAgIGZvcmVhY2ggKCRmbl9pIGluIEAoR2V0LVByb3AgJGZuX2MgJ2lzc3VlZCcpKSB7CiAgICAgICAgJGZuX3NlcmlhbCA9IFtzdHJpbmddJGZuX2kKICAgICAgICBpZiAoJGZuX3NlcmlhbCAtbm90bWF0Y2ggJ15bMC05YS1mXXsyLDQwfSQnKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fcm93cyA9IEdldC1DYVJvd3MgJGZuX2NmZyBAKCdTZXJpYWxOdW1iZXInKSBAKEAoJ1NlcmlhbE51bWJlcicsIDEsICRmbl9zZXJpYWwpKQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX3Jvd3MpIHsgJGZuX2ZhaWxlZCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAkZm5fc2VyaWFsOyB3aHkgPSAnZGF0YWJhc2VfY2xvc2VkJyB9OyBjb250aW51ZSB9CiAgICAgICAgaWYgKEAoJGZuX3Jvd3MpLkNvdW50IC1ndCAwKSB7IGNvbnRpbnVlIH0KICAgICAgICAkZm5fZmlsZSA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9kaXIgJ2lzc3VlZCcpICgkZm5fc2VyaWFsICsgJy5jZXInKQogICAgICAgIHRyeSB7CiAgICAgICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsICRmbl9jZmcsICctaW1wb3J0Y2VydCcsICRmbl9maWxlKQogICAgICAgICAgICBpZiAoJGZuX3IuQ29kZSAtZXEgMCkgeyAkZm5faW1wb3J0ZWQrKyB9IGVsc2UgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdpbXBvcnRfZmFpbGVkJyB9IH0KICAgICAgICB9IGNhdGNoIHsgJGZuX2ZhaWxlZCArPSBbb3JkZXJlZF1AeyBzZXJpYWwgPSAkZm5fc2VyaWFsOyB3aHkgPSAnaW1wb3J0X2ZhaWxlZCcgfSB9CiAgICB9CiAgICAjIGV2ZXJ5IHJldm9jYXRpb24gbWFkZSBzaW5jZSB0aGUgYmFja3VwOiB0aGUgb25lcyByZWFkIGZyb20gdGhlIGxpdmUgZGF0YWJhc2UsIHRoZW4gdGhlIG9uZXMgRWFzeVJNTSBtYWRlIGl0c2VsZgogICAgJGZuX3dhbnQgPSBbb3JkZXJlZF1Ae30KICAgIGZvcmVhY2ggKCRmbl9yIGluIEAoR2V0LVByb3AgJGZuX2MgJ3Jldm9rZWQnKSkgeyAkZm5fd2FudFtbc3RyaW5nXSRmbl9yLnNlcmlhbF0gPSBbaW50XSRmbl9yLnJlYXNvbiB9CiAgICBmb3JlYWNoICgkZm5fayBpbiBAKEdldC1Qcm9wICRmbl9FICdrbm93bicpKSB7CiAgICAgICAgJGZuX3MgPSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2sgJ3NlcmlhbCcpKS5Ub0xvd2VySW52YXJpYW50KCkKICAgICAgICBpZiAoJGZuX3MgLW1hdGNoICdeWzAtOWEtZl17Miw0MH0kJyAtYW5kIC1ub3QgJGZuX3dhbnQuQ29udGFpbnMoJGZuX3MpKSB7ICRmbl93YW50WyRmbl9zXSA9IChHZXQtQ2FSZXZvY2F0aW9uQ29kZSAoW3N0cmluZ10oR2V0LVByb3AgJGZuX2sgJ3JlYXNvbicpKSkgfQogICAgfQogICAgZm9yZWFjaCAoJGZuX3NlcmlhbCBpbiBAKCRmbl93YW50LktleXMpKSB7CiAgICAgICAgaWYgKCRmbl9zZXJpYWwgLW5vdG1hdGNoICdeWzAtOWEtZl17Miw0MH0kJykgeyBjb250aW51ZSB9CiAgICAgICAgJGZuX3Jvd3MgPSBHZXQtQ2FSb3dzICRmbl9jZmcgQCgnU2VyaWFsTnVtYmVyJywgJ0Rpc3Bvc2l0aW9uJykgQChAKCdTZXJpYWxOdW1iZXInLCAxLCAkZm5fc2VyaWFsKSkKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl9yb3dzKSB7ICRmbl9mYWlsZWQgKz0gW29yZGVyZWRdQHsgc2VyaWFsID0gJGZuX3NlcmlhbDsgd2h5ID0gJ2RhdGFiYXNlX2Nsb3NlZCcgfTsgY29udGludWUgfQogICAgICAgIGlmIChAKCRmbl9yb3dzKS5Db3VudCAtZXEgMCkgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdub3RfaW5fZGF0YWJhc2UnIH07IGNvbnRpbnVlIH0KICAgICAgICBpZiAoW2ludF0kZm5fcm93c1swXVsnRGlzcG9zaXRpb24nXSAtZXEgMjEpIHsgY29udGludWUgfQogICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsICRmbl9jZmcsICctcmV2b2tlJywgJGZuX3NlcmlhbCwgW3N0cmluZ10kZm5fd2FudFskZm5fc2VyaWFsXSkKICAgICAgICBpZiAoJGZuX3IuQ29kZSAtZXEgMCkgeyAkZm5fcmV2b2tlZE4rKyB9IGVsc2UgeyAkZm5fZmFpbGVkICs9IFtvcmRlcmVkXUB7IHNlcmlhbCA9ICRmbl9zZXJpYWw7IHdoeSA9ICdyZXZva2VfZmFpbGVkJyB9IH0KICAgIH0KICAgICRmbl9yZXMgPSBbcHNjdXN0b21vYmplY3RdW29yZGVyZWRdQHsgaW1wb3J0ZWQgPSAkZm5faW1wb3J0ZWQ7IHJldm9rZWQgPSAkZm5fcmV2b2tlZE47IGZhaWxlZCA9IEAoJGZuX2ZhaWxlZCk7IG5vdGUgPSAnQSBjZXJ0aWZpY2F0ZSByZXZva2VkIGFnYWluIGhlcmUgc2hvd3MgdGhlIHRpbWUgb2YgdGhlIHJlc3RvcmUgYXMgaXRzIHJldm9jYXRpb24gZGF0ZS4nIH0KICAgIFNldC1DYUZpZWxkICRmbl9vcElkICdyZWFwcGxpZWQnICRmbl9yZXMKICAgIGlmICgkZm5fZmFpbGVkLkNvdW50IC1ndCAwKSB7IFN0b3AtV2l0aCAncmVhcHBseV9pbmNvbXBsZXRlJyAoJycgKyAkZm5fZmFpbGVkLkNvdW50ICsgJyBjZXJ0aWZpY2F0ZXMgY291bGQgbm90IGJlIHB1dCBiYWNrIGFzIHRoZXkgd2VyZS4nKSB9CiAgICByZXR1cm4gKCcnICsgJGZuX2ltcG9ydGVkICsgJyBpbXBvcnRlZCBhbmQgJyArICRmbl9yZXZva2VkTiArICcgcmV2b2tlZCBhZ2Fpbi4nKQp9CmZ1bmN0aW9uIFN0ZXAtQ2FUZW1wbGF0ZXMoJGZuX0UpIHsKICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICBpZiAoLW5vdCAkZm5fY2EuRW50ZXJwcmlzZSkgeyByZXR1cm4gJ3NraXBwZWQ6IGEgc3RhbmRhbG9uZSBDQSBoYXMgbm8gdGVtcGxhdGVzLicgfQogICAgJGZuX2ZpbGUgPSBKb2luLVBhdGggKEpvaW4tUGF0aCAoR2V0LUNhV29ya0ZvbGRlciAoW3N0cmluZ10kZm5fRS5vcElkKSkgJ3BhcnRzJykgJ3RlbXBsYXRlcy5qc29uJwogICAgJGZuX3dhbnQgPSBAKChDb252ZXJ0RnJvbS1Kc29uIC1JbnB1dE9iamVjdCAoW0lPLkZpbGVdOjpSZWFkQWxsVGV4dCgkZm5fZmlsZSkpKS5wdWJsaXNoZWQpCiAgICAkZm5faGF2ZSA9IEAoR2V0LUNhUHVibGlzaGVkVGVtcGxhdGVzKQogICAgJGZuX2FkZGVkID0gMAogICAgJGZuX2ZhaWxlZCA9IEAoKQogICAgZm9yZWFjaCAoJGZuX3QgaW4gJGZuX3dhbnQpIHsKICAgICAgICAkZm5fbmFtZSA9IFtzdHJpbmddJGZuX3QKICAgICAgICBpZiAoJGZuX25hbWUgLW5vdG1hdGNoICdeW0EtWmEtejAtOV1bQS1aYS16MC05IF8uLV17MCw2M30kJyAtb3IgJGZuX2hhdmUgLWNvbnRhaW5zICRmbl9uYW1lKSB7IGNvbnRpbnVlIH0KICAgICAgICB0cnkgeyBBZGQtQ0FUZW1wbGF0ZSAtTmFtZSAkZm5fbmFtZSAtRm9yY2UgLUVycm9yQWN0aW9uIFN0b3A7ICRmbl9hZGRlZCsrIH0gY2F0Y2ggeyAkZm5fZmFpbGVkICs9ICRmbl9uYW1lIH0KICAgIH0KICAgIGlmICgkZm5fZmFpbGVkLkNvdW50IC1ndCAwKSB7IFNldC1DYUZpZWxkIChbc3RyaW5nXSRmbl9FLm9wSWQpICd0ZW1wbGF0ZXNGYWlsZWQnIEAoJGZuX2ZhaWxlZCkgfQogICAgcmV0dXJuICgnJyArICRmbl9hZGRlZCArICcgdGVtcGxhdGVzIHB1Ymxpc2hlZCBhZ2FpbiwgJyArICRmbl9mYWlsZWQuQ291bnQgKyAnIGNvdWxkIG5vdCBiZS4nKQp9CmZ1bmN0aW9uIFN0ZXAtQ2FDcmwoJGZuX0UpIHsKICAgICRmbl9jYSA9IEdldC1DYVN0YXRlCiAgICAkZm5fY2ZnID0gR2V0LUNhQ29uZmlnU3RyaW5nICRmbl9jYQogICAgJGZuX3RhcmdldCA9IEdldC1Qcm9wICRmbl9FICdwcmVDcmwnCiAgICAkZm5fbGltaXQgPSBbaW50XShHZXQtUHJvcCAkZm5fRSAnbWF4Q3JsR2FwJykgKyA1CiAgICAkZm5faSA9IDAKICAgIHdoaWxlICgkdHJ1ZSkgewogICAgICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsICRmbl9jZmcsICctQ1JMJykKICAgICAgICBpZiAoJGZuX3IuQ29kZSAtbmUgMCkgeyBTdG9wLVdpdGggJ2NybF9mYWlsZWQnICdUaGUgQ0EgZGlkIG5vdCBwdWJsaXNoIHRoZSByZXZvY2F0aW9uIGxpc3QuJyB9CiAgICAgICAgJGZuX2krKwogICAgICAgICRmbl9ub3cgPSBHZXQtQ2FDcmxOdW1iZXIKICAgICAgICBpZiAoJG51bGwgLWVxICRmbl90YXJnZXQgLW9yICRudWxsIC1lcSAkZm5fbm93IC1vciAkZm5fbm93IC1ndCBbaW50NjRdJGZuX3RhcmdldCkgeyByZXR1cm4gKCdUaGUgcmV2b2NhdGlvbiBsaXN0IGlzIHB1Ymxpc2hlZCAobnVtYmVyICcgKyAkZm5fbm93ICsgJykuJykgfQogICAgICAgIGlmICgkZm5faSAtZ2UgJGZuX2xpbWl0KSB7IFN0b3AtV2l0aCAnY3JsX251bWJlcicgJ1RoZSByZXZvY2F0aW9uIGxpc3QgbnVtYmVyIGRpZCBub3QgbW92ZSBhYm92ZSB0aGUgbnVtYmVyIGl0IGhhZCBiZWZvcmUgdGhlIHJlc3RvcmUuJyB9CiAgICAgICAgU3RhcnQtU2xlZXAgLVNlY29uZHMgMQogICAgfQp9CmZ1bmN0aW9uIFN0ZXAtQ2FWZXJpZnkoJGZuX0UpIHsKICAgIFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSAkZm5fRQogICAgaWYgKC1ub3QgKFRlc3QtQ2FTZXJ2aWNlUnVubmluZykpIHsgU3RvcC1XaXRoICdjYV9ub3RfcnVubmluZycgJ0NlcnRpZmljYXRlIFNlcnZpY2VzIGlzIG5vdCBydW5uaW5nLicgfQogICAgJGZuX2NhID0gR2V0LUNhU3RhdGUKICAgICRmbl9yID0gSW52b2tlLUNhQ2VydHV0aWwgQCgnLWNvbmZpZycsIChHZXQtQ2FDb25maWdTdHJpbmcgJGZuX2NhKSwgJy1waW5nJykKICAgIGlmICgkZm5fci5Db2RlIC1uZSAwKSB7IFN0b3AtV2l0aCAnY2Ffbm90X2Fuc3dlcmluZycgJ1RoZSBDQSBkb2VzIG5vdCBhbnN3ZXIuJyB9CiAgICByZXR1cm4gJ0NlcnRpZmljYXRlIFNlcnZpY2VzIHJ1bnMgYW5kIGFuc3dlcnM7IGl0cyBzdGFydCB0eXBlIGlzIGJhY2suJwp9CmZ1bmN0aW9uIEludm9rZS1DYVN0ZXBOYW1lZChbc3RyaW5nXSRmbl9OYW1lLCAkZm5fRSkgewogICAgc3dpdGNoICgkZm5fTmFtZSkgewogICAgICAgICdwcmVwYXJlJyB7IHJldHVybiAoU3RlcC1DYVByZXBhcmUgJGZuX0UpIH0KICAgICAgICAnY29sbGVjdCcgeyByZXR1cm4gKFN0ZXAtQ2FDb2xsZWN0ICRmbl9FKSB9CiAgICAgICAgJ3NhZmV0eV9jb3B5JyB7IHJldHVybiAoU3RlcC1DYVNhZmV0eUNvcHkgJGZuX0UpIH0KICAgICAgICAnc3RvcCcgeyByZXR1cm4gKFN0ZXAtQ2FTdG9wICRmbl9FKSB9CiAgICAgICAgJ3Jlc3RvcmVfZGInIHsgcmV0dXJuIChTdGVwLUNhUmVzdG9yZURiICRmbl9FKSB9CiAgICAgICAgJ3Jlc3RvcmVfY29uZmlnJyB7IHJldHVybiAoU3RlcC1DYVJlc3RvcmVDb25maWcgJGZuX0UpIH0KICAgICAgICAnc3RhcnQnIHsgcmV0dXJuIChTdGVwLUNhU3RhcnQgJGZuX0UpIH0KICAgICAgICAncmVhcHBseScgeyByZXR1cm4gKFN0ZXAtQ2FSZWFwcGx5ICRmbl9FKSB9CiAgICAgICAgJ3RlbXBsYXRlcycgeyByZXR1cm4gKFN0ZXAtQ2FUZW1wbGF0ZXMgJGZuX0UpIH0KICAgICAgICAnY3JsJyB7IHJldHVybiAoU3RlcC1DYUNybCAkZm5fRSkgfQogICAgICAgICd2ZXJpZnknIHsgcmV0dXJuIChTdGVwLUNhVmVyaWZ5ICRmbl9FKSB9CiAgICB9CiAgICBTdG9wLVdpdGggJ3Vua25vd25fc3RlcCcgJ1RoaXMgc3RlcCBpcyBub3Qga25vd24uJwp9CiMgQSBzdGVwIHRoYXQgaXMgbm90IGFza2VkIGZvciBpcyBza2lwcGVkLgpmdW5jdGlvbiBUZXN0LUNhU3RlcFdhbnRlZChbc3RyaW5nXSRmbl9OYW1lLCAkZm5fRSkgewogICAgaWYgKCRmbl9OYW1lIC1lcSAncmVzdG9yZV9jb25maWcnKSB7IHJldHVybiBbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ3Jlc3RvcmVDb25maWcnKSB9CiAgICBpZiAoJGZuX05hbWUgLWVxICd0ZW1wbGF0ZXMnKSB7IHJldHVybiBbYm9vbF0oR2V0LVByb3AgJGZuX0UgJ3Jlc3RvcmVUZW1wbGF0ZXMnKSB9CiAgICByZXR1cm4gJHRydWUKfQoKIyAtLS0tIGVuZGluZyAtLS0tCiMgV2hhdCByZW1haW5zIG9mIGEgcmVzdG9yZSB0aGF0IGlzIG92ZXI6IHRoZSB0YXNrJ3MgZm9sZGVyICh1bmxlc3MgYSBwZXJzb24gbmVlZHMgd2hhdCBpcyBpbiBpdCkgYW5kIHRoZSB0YXNrIGl0c2VsZi4gVGhlIHRhc2sgZ29lcyBsYXN0LAojIHNpbmNlIHJlbW92aW5nIGl0IGNhbiBlbmQgdGhpcyBwcm9jZXNzLgpmdW5jdGlvbiBDb21wbGV0ZS1DYVJlc3RvcmUoW3N0cmluZ10kZm5fT3BJZCwgW2Jvb2xdJGZuX0tlZXBGb2xkZXIpIHsKICAgIGlmICgtbm90ICRmbl9LZWVwRm9sZGVyKSB7CiAgICAgICAgJGZuX2RpciA9IEdldC1DYVdvcmtGb2xkZXIgJGZuX09wSWQKICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fZGlyKSB7IHRyeSB7IFJlbW92ZS1JdGVtIC1MaXRlcmFsUGF0aCAkZm5fZGlyIC1SZWN1cnNlIC1Gb3JjZSAtRXJyb3JBY3Rpb24gU3RvcCB9IGNhdGNoIHsgJG51bGwgPSAkXyB9IH0KICAgIH0KICAgIHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DYVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfQp9CiMgUHV0cyB0aGUgQ0EgYmFjayBhcyBpdCB3YXMgYmVmb3JlIHRoZSByZXN0b3JlIGJlZ2FuIGFuZCBlbmRzICJmYWlsZWQiOiB0aGUgc3RhcnQgdHlwZSBhbmQsIGlmIGl0IHJhbiwgdGhlIHNlcnZpY2UuCmZ1bmN0aW9uIFN0b3AtQ2FGYWlsZWQoW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fQ29kZSwgW3N0cmluZ10kZm5fTWVzc2FnZSkgewogICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgIHRyeSB7IFJlc3RvcmUtQ2FTZXJ2aWNlTW9kZSAkZm5fZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICB0cnkgeyBSZXN0b3JlLUNhU2VydmljZVJ1biAkZm5fZSB9IGNhdGNoIHsgJG51bGwgPSAkXyB9CiAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICRmbl9Db2RlICRmbl9NZXNzYWdlCiAgICBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJGZhbHNlCn0KIyBUaGUgc2FmZXR5IGNvcHkgZ29lcyBiYWNrIChkYXRhYmFzZSwgYW5kIHRoZSBjb25maWd1cmF0aW9uIHdoZW4gaXQgd2FzIGNoYW5nZWQpLCB0aGUgc3RhcnQgdHlwZSBnb2VzIGJhY2ssIGFuZCBDZXJ0U3ZjIHN0YXJ0cy4KZnVuY3Rpb24gSW52b2tlLUNhUm9sbGJhY2soW3N0cmluZ10kZm5fT3BJZCwgW3N0cmluZ10kZm5fQ2F1c2UsIFtzdHJpbmddJGZuX0NhdXNlTWVzc2FnZSkgewogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIGlmICgkbnVsbCAtZXEgKEdldC1Qcm9wICRmbl9lICdyb2xsYmFjaycpKSB7CiAgICAgICAgICAgIFNldC1Qcm9wICRmbl9lICdyb2xsYmFjaycgKFtwc2N1c3RvbW9iamVjdF1bb3JkZXJlZF1AeyBjYXVzZSA9ICRmbl9DYXVzZTsgbWVzc2FnZSA9ICRmbl9DYXVzZU1lc3NhZ2U7IGF0ID0gKEdldC1Ob3dUZXh0KSB9KQogICAgICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICAgICAgfQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9CiAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgJGZuX2RpciA9IEdldC1DYVdvcmtGb2xkZXIgJGZuX09wSWQKICAgIGlmICgtbm90IFtib29sXShHZXQtUHJvcCAkZm5fZSAnaGFzU2FmZXR5JykpIHsKICAgICAgICAjIG5vdGhpbmcgd2FzIGNvcGllZCBiZWZvcmUgdGhlIGNoYW5nZSAodGhlIGxpdmUgZGF0YWJhc2UgZGlkIG5vdCBvcGVuKTogdGhlIENBIGlzIGxlZnQgYXMgaXQgaXMgYW5kIGEgcGVyc29uIGlzIHRvbGQKICAgICAgICB0cnkgeyBSZXN0b3JlLUNhU2VydmljZU1vZGUgJGZuX2U7IFJlc3RvcmUtQ2FTZXJ2aWNlUnVuICRmbl9lIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICdyb2xsYmFja19pbXBvc3NpYmxlJyAnVGhlIHJlc3RvcmUgZmFpbGVkIGFuZCB0aGVyZSB3YXMgbm8gc2FmZXR5IGNvcHkgdG8gZ28gYmFjayB0by4nCiAgICAgICAgQ29tcGxldGUtQ2FSZXN0b3JlICRmbl9PcElkICR0cnVlCiAgICAgICAgcmV0dXJuCiAgICB9CiAgICB0cnkgewogICAgICAgIFN0b3AtQ2FTZXJ2aWNlCiAgICAgICAgJG51bGwgPSBSZXN0b3JlLUNBUm9sZVNlcnZpY2UgLVBhdGggKEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9kaXIgJ3NhZmV0eScpICdjYScpIC1EYXRhYmFzZU9ubHkgLUZvcmNlCiAgICAgICAgaWYgKFtib29sXShHZXQtUHJvcCAkZm5fZSAnY29uZmlnUmVzdG9yZWQnKSAtb3IgW2Jvb2xdKEdldC1Qcm9wICRmbl9lICdyZXN0b3JlQ29uZmlnJykpIHsKICAgICAgICAgICAgJGZuX2NmZyA9IEpvaW4tUGF0aCAoSm9pbi1QYXRoICRmbl9kaXIgJ3NhZmV0eScpICdjb25maWcucmVnJwogICAgICAgICAgICBpZiAoVGVzdC1QYXRoIC1MaXRlcmFsUGF0aCAkZm5fY2ZnKSB7IGlmICgtbm90IChJbXBvcnQtQ2FDb25maWcgJGZuX2NmZykpIHsgU3RvcC1XaXRoICdyb2xsYmFja19mYWlsZWQnICdUaGUgQ0EgY29uZmlndXJhdGlvbiBjb3VsZCBub3QgYmUgcHV0IGJhY2suJyB9IH0KICAgICAgICB9CiAgICAgICAgUmVzdG9yZS1DYVNlcnZpY2VNb2RlICRmbl9lCiAgICAgICAgUmVzdG9yZS1DYVNlcnZpY2VSdW4gJGZuX2UKICAgICAgICAkZm5fd2FzID0gR2V0LVByb3AgJGZuX2UgJ3dhc1J1bm5pbmcnCiAgICAgICAgaWYgKCgkbnVsbCAtZXEgJGZuX3dhcyAtb3IgW2Jvb2xdJGZuX3dhcykgLWFuZCAtbm90IChUZXN0LUNhU2VydmljZVJ1bm5pbmcpKSB7IFN0b3AtV2l0aCAncm9sbGJhY2tfZmFpbGVkJyAnQ2VydGlmaWNhdGUgU2VydmljZXMgZGlkIG5vdCBzdGFydCBhZnRlciB0aGUgcm9sbGJhY2suJyB9CiAgICB9IGNhdGNoIHsKICAgICAgICAkZm5feCA9IEdldC1DYUVycm9yUGFydHMgJF8KICAgICAgICBDbG9zZS1DYUVudHJ5ICRmbl9PcElkICdmYWlsZWQnICdyb2xsYmFja19mYWlsZWQnICgnVGhlIHJlc3RvcmUgZmFpbGVkIGFuZCBzbyBkaWQgZ29pbmcgYmFjazogJyArICRmbl94Lm1lc3NhZ2UgKyAnIFRoZSBzYWZldHkgY29weSBpcyBpbiAnICsgJGZuX2RpciArICcuJykKICAgICAgICBDb21wbGV0ZS1DYVJlc3RvcmUgJGZuX09wSWQgJHRydWUKICAgICAgICByZXR1cm4KICAgIH0KICAgIENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ3JvbGxlZF9iYWNrJyAkZm5fQ2F1c2UgJGZuX0NhdXNlTWVzc2FnZQogICAgQ29tcGxldGUtQ2FSZXN0b3JlICRmbl9PcElkICRmYWxzZQp9CgojIC0tLS0gdGhlIHJ1biAtLS0tCmZ1bmN0aW9uIEludm9rZS1DYVJlc3RvcmVNYWluKFtzdHJpbmddJGZuX09wSWQpIHsKICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICBpZiAoJG51bGwgLWVxICRmbl9lKSB7IHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DYVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfTsgcmV0dXJuIH0KICAgICRmbl9zdGF0ZSA9IFtzdHJpbmddKEdldC1Qcm9wICRmbl9lICdzdGF0ZScpCiAgICBpZiAoLW5vdCAoVGVzdC1DYVN0YXRlT3BlbiAkZm5fc3RhdGUpKSB7IHRyeSB7IFVucmVnaXN0ZXItU2NoZWR1bGVkVGFzayAtVGFza05hbWUgKEdldC1DYVRhc2tOYW1lICRmbl9PcElkKSAtQ29uZmlybTokZmFsc2UgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUgfSBjYXRjaCB7ICRudWxsID0gJF8gfTsgcmV0dXJuIH0KICAgICRmbl9maXJzdCA9IEdldC1DYUZpcnN0T3BlblN0ZXAgJGZuX2UKICAgICRmbl9yZXN1bWVkID0gKCRmbl9zdGF0ZSAtbmUgJ3N0YXJ0aW5nJykKICAgIGlmICgkZm5fcmVzdW1lZCkgewogICAgICAgICMgdGhlIHJ1bm5lciBvciB0aGUgY29tcHV0ZXIgc3RvcHBlZCBpbiB0aGUgbWlkZGxlOiB3aGF0IHRoZSBmaXJzdCBzdGVwIHRoYXQgaXMgbm90IGRvbmUgc2F5cyB0byBkbwogICAgICAgICRmbl9teCA9IExvY2stQ2EKICAgICAgICB0cnkgewogICAgICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnaW50ZXJydXB0ZWRBdCcgKEdldC1Ob3dUZXh0KQogICAgICAgICAgICBTZXQtUHJvcCAkZm5fZSAnaW50ZXJydXB0ZWRCZWZvcmUnICRmbl9maXJzdAogICAgICAgICAgICBXcml0ZS1DYUVudHJ5ICRmbl9lCiAgICAgICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9CiAgICAgICAgaWYgKCRudWxsIC1uZSAoR2V0LVByb3AgJGZuX2UgJ3JvbGxiYWNrJykpIHsgSW52b2tlLUNhUm9sbGJhY2sgJGZuX09wSWQgKFtzdHJpbmddJGZuX2Uucm9sbGJhY2suY2F1c2UpIChbc3RyaW5nXSRmbl9lLnJvbGxiYWNrLm1lc3NhZ2UpOyByZXR1cm4gfQogICAgICAgIGlmICgkZm5fZmlyc3QgLWVxICcnKSB7IENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ3N1Y2NlZWRlZCcgJycgJyc7IENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2U7IHJldHVybiB9CiAgICAgICAgaWYgKCRmbl9maXJzdCAtZXEgJ3ByZXBhcmUnKSB7IFN0b3AtQ2FGYWlsZWQgJGZuX09wSWQgJ2ludGVycnVwdGVkJyAnVGhlIHJlc3RvcmUgd2FzIGludGVycnVwdGVkIGJlZm9yZSBhbnl0aGluZyB3YXMgY2hhbmdlZC4nOyByZXR1cm4gfQogICAgICAgIGlmICgkZm5fZmlyc3QgLWVxICdzdG9wJykgeyBTdG9wLUNhRmFpbGVkICRmbl9PcElkICdpbnRlcnJ1cHRlZCcgJ1RoZSByZXN0b3JlIHdhcyBpbnRlcnJ1cHRlZCB3aGlsZSBDZXJ0aWZpY2F0ZSBTZXJ2aWNlcyB3YXMgYmVpbmcgc3RvcHBlZC4gSXQgd2FzIHN0YXJ0ZWQgYWdhaW4uJzsgcmV0dXJuIH0KICAgICAgICBpZiAoJGZuX2ZpcnN0IC1lcSAncmVzdG9yZV9kYicgLW9yICRmbl9maXJzdCAtZXEgJ3Jlc3RvcmVfY29uZmlnJykgeyBJbnZva2UtQ2FSb2xsYmFjayAkZm5fT3BJZCAnaW50ZXJydXB0ZWQnICdUaGUgcmVzdG9yZSB3YXMgaW50ZXJydXB0ZWQgd2hpbGUgdGhlIENBIHdhcyBzdG9wcGVkLiBUaGUgQ0Egd2FzIHB1dCBiYWNrIGFzIGl0IHdhcy4nOyByZXR1cm4gfQogICAgfQogICAgJGZuX214ID0gTG9jay1DYQogICAgdHJ5IHsKICAgICAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgICAgIFNldC1Qcm9wICRmbl9lICdzdGF0ZScgJ3J1bm5pbmcnCiAgICAgICAgV3JpdGUtQ2FFbnRyeSAkZm5fZQogICAgfSBmaW5hbGx5IHsgVW5sb2NrLUNhICRmbl9teCB9CiAgICAkZm5faW5jb21wbGV0ZSA9ICRmYWxzZQogICAgZm9yZWFjaCAoJGZuX25hbWUgaW4gQChHZXQtQ2FTdGVwTmFtZXMpKSB7CiAgICAgICAgJGZuX2UgPSBSZWFkLUNhRW50cnkgJGZuX09wSWQKICAgICAgICAkZm5fc3RlcFN0YXRlID0gJycKICAgICAgICBmb3JlYWNoICgkZm5fcyBpbiBAKCRmbl9lLnN0ZXBzKSkgeyBpZiAoW3N0cmluZ10kZm5fcy5uYW1lIC1lcSAkZm5fbmFtZSkgeyAkZm5fc3RlcFN0YXRlID0gW3N0cmluZ10kZm5fcy5zdGF0ZSB9IH0KICAgICAgICBpZiAoJGZuX3N0ZXBTdGF0ZSAtZXEgJ2RvbmUnIC1vciAkZm5fc3RlcFN0YXRlIC1lcSAnc2tpcHBlZCcpIHsgY29udGludWUgfQogICAgICAgIGlmICgtbm90IChUZXN0LUNhU3RlcFdhbnRlZCAkZm5fbmFtZSAkZm5fZSkpIHsgU2F2ZS1DYVN0ZXAgJGZuX09wSWQgJGZuX25hbWUgJ3NraXBwZWQnICdOb3QgYXNrZWQgZm9yLic7IGNvbnRpbnVlIH0KICAgICAgICBTYXZlLUNhU3RlcCAkZm5fT3BJZCAkZm5fbmFtZSAncnVubmluZycgJycKICAgICAgICAkZm5fbm90ZSA9ICcnCiAgICAgICAgJGZuX2ZhaWxlZCA9ICRudWxsCiAgICAgICAgZm9yICgkZm5fdHJ5ID0gMTsgJGZuX3RyeSAtbGUgMzsgJGZuX3RyeSsrKSB7CiAgICAgICAgICAgICRmbl9mYWlsZWQgPSAkbnVsbAogICAgICAgICAgICB0cnkgeyAkZm5fbm90ZSA9IFtzdHJpbmddKEludm9rZS1DYVN0ZXBOYW1lZCAkZm5fbmFtZSAkZm5fZSk7IGJyZWFrIH0gY2F0Y2ggeyAkZm5fZmFpbGVkID0gR2V0LUNhRXJyb3JQYXJ0cyAkXyB9CiAgICAgICAgICAgICMgYSBzdGVwIHRoYXQgb25seSByZWFkcyBvciByZXBlYXRzIHNhZmVseSBpcyB0cmllZCBhZ2FpbjsgdGhlIG90aGVycyBhcmUgbm90CiAgICAgICAgICAgIGlmICgkZm5fbmFtZSAtbmUgJ2NybCcgLWFuZCAkZm5fbmFtZSAtbmUgJ3ZlcmlmeScgLWFuZCAkZm5fbmFtZSAtbmUgJ3N0YXJ0JykgeyBicmVhayB9CiAgICAgICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDEwCiAgICAgICAgICAgICRmbl9lID0gUmVhZC1DYUVudHJ5ICRmbl9PcElkCiAgICAgICAgfQogICAgICAgIGlmICgkbnVsbCAtZXEgJGZuX2ZhaWxlZCkgeyBTYXZlLUNhU3RlcCAkZm5fT3BJZCAkZm5fbmFtZSAnZG9uZScgJGZuX25vdGU7IGNvbnRpbnVlIH0KICAgICAgICBTYXZlLUNhU3RlcCAkZm5fT3BJZCAkZm5fbmFtZSAnZmFpbGVkJyAkZm5fZmFpbGVkLm1lc3NhZ2UKICAgICAgICBzd2l0Y2ggKCRmbl9uYW1lKSB7CiAgICAgICAgICAgIHsgJF8gLWVxICdwcmVwYXJlJyAtb3IgJF8gLWVxICdjb2xsZWN0JyAtb3IgJF8gLWVxICdzYWZldHlfY29weScgLW9yICRfIC1lcSAnc3RvcCcgfSB7IFN0b3AtQ2FGYWlsZWQgJGZuX09wSWQgJGZuX2ZhaWxlZC5jb2RlICRmbl9mYWlsZWQubWVzc2FnZTsgcmV0dXJuIH0KICAgICAgICAgICAgeyAkXyAtZXEgJ3Jlc3RvcmVfZGInIC1vciAkXyAtZXEgJ3Jlc3RvcmVfY29uZmlnJyAtb3IgJF8gLWVxICdzdGFydCcgfSB7IEludm9rZS1DYVJvbGxiYWNrICRmbl9PcElkICRmbl9mYWlsZWQuY29kZSAkZm5fZmFpbGVkLm1lc3NhZ2U7IHJldHVybiB9CiAgICAgICAgICAgIGRlZmF1bHQgeyAkZm5faW5jb21wbGV0ZSA9ICR0cnVlIH0KICAgICAgICB9CiAgICB9CiAgICAkZm5fZSA9IFJlYWQtQ2FFbnRyeSAkZm5fT3BJZAogICAgdHJ5IHsgUmVzdG9yZS1DYVNlcnZpY2VNb2RlICRmbl9lIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgIGlmICgkZm5faW5jb21wbGV0ZSkgewogICAgICAgIENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ2ZhaWxlZCcgJ2luY29tcGxldGUnICdUaGUgZGF0YWJhc2UgaXMgcmVzdG9yZWQgYW5kIENlcnRpZmljYXRlIFNlcnZpY2VzIHJ1bnMsIGJ1dCBhIGxhdGVyIHN0ZXAgZGlkIG5vdCBmaW5pc2g7IHRoZSBzdGVwcyBzYXkgd2hpY2guJwogICAgICAgIENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2UKICAgICAgICByZXR1cm4KICAgIH0KICAgIENsb3NlLUNhRW50cnkgJGZuX09wSWQgJ3N1Y2NlZWRlZCcgJycgJycKICAgIENvbXBsZXRlLUNhUmVzdG9yZSAkZm5fT3BJZCAkZmFsc2UKfQojIFRoZSBydW5uZXIncyB3aG9sZSBydW4uIE9ubHkgb25lIHJ1bm5lciB3b3JrcyBhdCBhIHRpbWUgb24gYSBjb21wdXRlci4KZnVuY3Rpb24gSW52b2tlLUNhUmVzdG9yZVJ1bm5lcihbc3RyaW5nXSRmbl9PcElkKSB7CiAgICAkZm5fbXggPSBOZXctTmFtZWRNdXRleCAnR2xvYmFsXEVhc3lSTU0tQ0EtUnVubmVyJwogICAgJGZuX2dvdCA9ICRmYWxzZQogICAgdHJ5IHsgJGZuX2dvdCA9ICRmbl9teC5XYWl0T25lKDApIH0gY2F0Y2ggW1N5c3RlbS5UaHJlYWRpbmcuQWJhbmRvbmVkTXV0ZXhFeGNlcHRpb25dIHsgJGZuX2dvdCA9ICR0cnVlIH0KICAgIGlmICgtbm90ICRmbl9nb3QpIHsgJGZuX214LkRpc3Bvc2UoKTsgcmV0dXJuIH0KICAgIHRyeSB7IEludm9rZS1DYVJlc3RvcmVNYWluICRmbl9PcElkIH0gZmluYWxseSB7CiAgICAgICAgdHJ5IHsgJGZuX214LlJlbGVhc2VNdXRleCgpIH0gY2F0Y2ggeyAkbnVsbCA9ICRfIH0KICAgICAgICAkZm5fbXguRGlzcG9zZSgpCiAgICB9Cn0KCiMgVGhlIHRhc2sncyBjb21tYW5kIHNldHMgJENhT3BJZCBiZWZvcmUgdGhpcyBmaWxlIHJ1bnMuCkludm9rZS1DYVJlc3RvcmVSdW5uZXIgJENhT3BJZAo='))
$CaRunSha = 'fa522b7083cb6ecc6c906adafa001a9878fc20b9def606604d2b1ed9d2532723'

# @runner
try {
    $data = Invoke-CaRestoreStart $p $CaRunText $CaRunSha
    Write-Result $true $data $null $null
} catch {
    Stop-ForCaError $_ @()
}
