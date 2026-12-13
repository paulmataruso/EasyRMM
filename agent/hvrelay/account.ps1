# The temporary console account (ADR-0104, amendment). Runs as SYSTEM in Windows PowerShell 5.1 on the Hyper-V host, from the agent,
# with one JSON object on standard input: {op, user, vmId, expires, all, keep, password}. It writes one line of JSON to standard
# output: {ok, code, removed}. It never writes the password anywhere, never builds a command line from a value, and never prints a
# message that came from Windows (only a code). The password reaches a .NET SecureString one character at a time, so no cmdlet
# parameter holds it (PowerShell module logging writes cmdlet parameters).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The one place the script writes to standard output. A function of its own so a test can catch it.
function Send-Output($fn_text) {
    [Console]::Out.Write($fn_text)
}

function Write-Out($fn_ok, $fn_code, $fn_removed) {
    $fn_o = [ordered]@{ ok = [bool]$fn_ok; code = [string]$fn_code; removed = @($fn_removed) }
    Send-Output ($fn_o | ConvertTo-Json -Compress)
}

function Get-Field($fn_o, $fn_name) {
    if ($null -ne $fn_o -and $null -ne $fn_o.PSObject.Properties[$fn_name]) { return $fn_o.$fn_name }
    return $null
}

function Test-AccountName($fn_n) {
    return ([string]$fn_n) -cmatch '^EasyRMM-C-[0-9a-f]{8}$'
}

# Writes the effective user-rights assignments to a file (secedit's own format). A function of its own so a test can replace it.
function Export-UserRights($fn_root, $fn_cfg) {
    $null = & "$fn_root\System32\secedit.exe" /export /cfg $fn_cfg /areas USER_RIGHTS 2>&1
}

# The reason a temporary account cannot work here, or '' when it can. Nothing is made.
function Get-AccountBlock($fn_user) {
    $fn_role = [int](Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole
    if ($fn_role -ge 4) { return 'account_dc' }
    if ($null -eq (Get-Command -Name 'Grant-VMConnectAccess' -ErrorAction SilentlyContinue) -or $null -eq (Get-Command -Name 'Revoke-VMConnectAccess' -ErrorAction SilentlyContinue)) { return 'account_no_grant' }
    # "Deny access to this computer from the network": the effective local policy. Local account (S-1-5-113), Everyone, Users,
    # Authenticated Users and the account's own name would all stop the console's sign-in.
    $fn_root = [Environment]::GetEnvironmentVariable('SystemRoot')
    $fn_cfg = Join-Path $fn_root ('Temp\ercu-' + [guid]::NewGuid().ToString('N') + '.inf')
    try {
        Export-UserRights $fn_root $fn_cfg
        if (Test-Path -LiteralPath $fn_cfg) {
            foreach ($fn_line in @(Get-Content -LiteralPath $fn_cfg -ErrorAction SilentlyContinue)) {
                if (([string]$fn_line) -notmatch '^\s*SeDenyNetworkLogonRight\s*=\s*(.*)$') { continue }
                foreach ($fn_e in @($Matches[1].Split(','))) {
                    $fn_t = $fn_e.Trim().TrimStart('*')
                    if ($fn_t -in @('S-1-5-113', 'S-1-1-0', 'S-1-5-32-545', 'S-1-5-11', 'Everyone', 'Users', $fn_user)) { return 'account_denied_network' }
                }
            }
        }
    } finally {
        Remove-Item -LiteralPath $fn_cfg -Force -ErrorAction SilentlyContinue
    }
    return ''
}

# True when the text is the SID of an account of this computer that no longer exists. Get-VMConnectAccess lists a grant by SID
# only when Windows cannot resolve it, and these can only come from a temporary account that was deleted (a grant of an account
# that exists is listed by name, so the owner's own grants never match).
function Test-OrphanSid($fn_sid) {
    $fn_m = [regex]::Match([string]$fn_sid, '^(S-1-5-21-[0-9]+-[0-9]+-[0-9]+)-([0-9]+)$')
    if (-not $fn_m.Success -or [int64]$fn_m.Groups[2].Value -lt 1000) { return $false }
    $fn_own = @(Get-LocalUser -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($fn_own.Count -lt 1 -or -not ([string]$fn_own[0].SID.Value).StartsWith($fn_m.Groups[1].Value + '-')) { return $false }
    try { $null = ([System.Security.Principal.SecurityIdentifier]$fn_sid).Translate([System.Security.Principal.NTAccount]); return $false } catch { return $true }
}

# Revokes the account's console access (to one VM, or to every VM) and only then removes the user. The Hyper-V cmdlets take the
# VM by -VMId (they have no -VM parameter), and a revoke that fails stops the removal of the user, so the next call can try
# again: deleting the user first leaves a grant that names a SID nobody owns. Safe to call again.
function Remove-ConsoleAccount($fn_user, $fn_vm) {
    if (-not (Test-AccountName $fn_user)) { return $false }
    $fn_fqn = [Environment]::MachineName + '\' + $fn_user
    $fn_vms = @()
    if ($fn_vm -ne '') { $fn_vms = @(Get-VM -Id ([guid]$fn_vm) -ErrorAction SilentlyContinue) } else { $fn_vms = @(Get-VM -ErrorAction SilentlyContinue) }
    foreach ($fn_v in $fn_vms) {
        foreach ($fn_a in @(Get-VMConnectAccess -VMId $fn_v.Id -ErrorAction Stop)) {
            if (([string]$fn_a.UserName) -ieq $fn_fqn) { Revoke-VMConnectAccess -VMId $fn_v.Id -UserName $fn_fqn -ErrorAction Stop }
        }
    }
    if ($null -ne (Get-LocalUser -Name $fn_user -ErrorAction SilentlyContinue)) {
        Remove-LocalUser -Name $fn_user -ErrorAction Stop
    }
    return $true
}

# Revokes every grant that a deleted temporary account left behind (see Test-OrphanSid).
function Remove-OrphanGrants() {
    foreach ($fn_v in @(Get-VM -ErrorAction SilentlyContinue)) {
        foreach ($fn_a in @(Get-VMConnectAccess -VMId $fn_v.Id -ErrorAction SilentlyContinue)) {
            $fn_n = [string]$fn_a.UserName
            if (Test-OrphanSid $fn_n) { try { Revoke-VMConnectAccess -VMId $fn_v.Id -UserName $fn_n -ErrorAction Stop } catch { } }
        }
    }
}

function Get-ExpiryOf($fn_u) {
    $fn_d = [string]$fn_u.Description
    if ($fn_d -cmatch ' exp ([0-9]{8}T[0-9]{6}Z)$') {
        return [datetime]::ParseExact($Matches[1], "yyyyMMdd'T'HHmmss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    return $null
}

function Invoke-AccountOp($fn_in) {
    $fn_op = [string](Get-Field $fn_in 'op')
    if ($fn_op -ceq 'create') {
        $fn_user = [string](Get-Field $fn_in 'user')
        if (-not (Test-AccountName $fn_user)) { return Write-Out $false 'account_refused' @() }
        $fn_block = Get-AccountBlock $fn_user
        if ($fn_block -ne '') { return Write-Out $false $fn_block @() }
        $fn_vm = ([guid][string](Get-Field $fn_in 'vmId')).ToString()
        $fn_exp = [datetime]::ParseExact([string](Get-Field $fn_in 'expires'), "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        $fn_ss = New-Object System.Security.SecureString
        foreach ($fn_c in ([string](Get-Field $fn_in 'password')).ToCharArray()) { $fn_ss.AppendChar($fn_c) }
        $fn_ss.MakeReadOnly()
        $fn_made = $false
        try {
            $fn_desc = 'EasyRMM console ' + $fn_user.Substring($fn_user.Length - 8) + ' exp ' + $fn_exp.ToString("yyyyMMdd'T'HHmmss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            $null = New-LocalUser -Name $fn_user -Password $fn_ss -Description $fn_desc -PasswordNeverExpires -UserMayNotChangePassword -AccountExpires $fn_exp.ToLocalTime()
            $fn_made = $true
            Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $fn_user -ErrorAction Stop
            $fn_fqn = [Environment]::MachineName + '\' + $fn_user
            Grant-VMConnectAccess -VMId ([guid]$fn_vm) -UserName $fn_fqn -ErrorAction Stop
            $fn_seen = @(Get-VMConnectAccess -VMId ([guid]$fn_vm) -UserName $fn_fqn -ErrorAction Stop)
            if ($fn_seen.Count -lt 1) { throw 'the grant is not there' }
            return Write-Out $true '' @()
        } catch {
            if ($fn_made) { try { $null = Remove-ConsoleAccount $fn_user $fn_vm } catch { } }
            return Write-Out $false 'account_refused' @()
        } finally {
            $fn_ss.Dispose()
        }
    }
    if ($fn_op -ceq 'remove') {
        $fn_vm = [string](Get-Field $fn_in 'vmId')
        try {
            if ($fn_vm -ne '') { $fn_vm = ([guid]$fn_vm).ToString() }
            if (-not (Remove-ConsoleAccount ([string](Get-Field $fn_in 'user')) $fn_vm)) { return Write-Out $false 'account_refused' @() }
        } catch { return Write-Out $false 'account_refused' @() }
        return Write-Out $true '' @([string](Get-Field $fn_in 'user'))
    }
    if ($fn_op -ceq 'sweep') {
        $fn_all = ([string](Get-Field $fn_in 'all')) -ceq 'True'
        $fn_keep = @()
        $fn_keep = @((Get-Field $fn_in 'keep') | ForEach-Object { [string]$_ })
        $fn_now = [datetime]::UtcNow
        $fn_done = @()
        foreach ($fn_u in @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { Test-AccountName $_.Name })) {
            if ($fn_keep -ccontains [string]$fn_u.Name) { continue }
            $fn_e = Get-ExpiryOf $fn_u
            # No readable expiry is treated as past: nothing but this agent makes these names.
            if ($fn_all -or $null -eq $fn_e -or $fn_e -le $fn_now) {
                try { if (Remove-ConsoleAccount ([string]$fn_u.Name) '') { $fn_done += [string]$fn_u.Name } } catch { }
            }
        }
        try { Remove-OrphanGrants } catch { }
        return Write-Out $true '' $fn_done
    }
    return Write-Out $false 'account_refused' @()
}

# The test harness loads this file without its last line, so it can define stand-ins for the cmdlets first.
Invoke-AccountOp ([Console]::In.ReadToEnd() | ConvertFrom-Json)
