# Runs the temporary console account script (agent/hvrelay/account.ps1, ADR-0104 amendment) on stand-ins for Windows' account and
# Hyper-V cmdlets, in any PowerShell on any system. The script's own last line (the call that reads standard input) is left out;
# each case calls Invoke-AccountOp with an input object, as the agent's JSON would give.
#
#   pwsh -File scripts/ci/test-console-account.ps1
#
# The real accounts and a real VM are exercised by the Go test TestAccountsOnWindows (agent/hvrelay/account_windows_test.go).
$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
$script:AllOutput = New-Object System.Text.StringBuilder
$secret = 'Zq9!kD3#vB7$xW2&mN5*pL8@tR4^yH6+sJ1_cF0-'

# The script writes a file under %SystemRoot%\Temp for the rights export (the stand-in writes it too). On Windows that is the
# real folder; elsewhere there is no SystemRoot, so one is made for the run. It is never changed on Windows: PowerShell needs it.
$root = $env:SystemRoot
$madeRoot = $false
if (-not $root) {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('erca-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'Temp') -Force | Out-Null
    $env:SystemRoot = $root
    $madeRoot = $true
}

$accountPs1 = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') 'agent') 'hvrelay\account.ps1'
$text = Get-Content -LiteralPath $accountPs1 -Raw
$lines = @($text -split "`r?`n")
$last = @($lines | Where-Object { $_.Trim() -ne '' })[-1]
if ($last -notmatch '^Invoke-AccountOp ') { throw "the script's last line is not the call: $last" }
$body = ($lines[0..([array]::LastIndexOf($lines, $last) - 1)]) -join "`n"
# Dot-sourcing the body in this scope defines its functions; the stand-ins come after, so they replace the cmdlets.
. ([scriptblock]::Create($body))

function Assert($ok, $what) {
    if ($ok) { $script:Pass++; Write-Host "ok    $what" } else { $script:Fail++; Write-Host "FAIL  $what" }
}

# ---- stand-ins: Windows' local accounts and Hyper-V's console access, in memory ------------------------------------------------
$script:Users = @{}
$script:Grants = @{}      # vm id -> list of 'COMPUTER\name'
$script:Domain = 1
$script:Rights = ''
$script:GrantFails = $false
$script:RevokeFails = $false
$script:PwTypes = @()
$script:Vms = @('0a1b2c3d-1111-4222-8333-444455556666', '0a1b2c3d-1111-4222-8333-444455557777')

$script:HideGrant = $false
function Get-Command { param($Name, $ErrorAction)
    if ($script:HideGrant -and ([string]$Name) -like '*-VMConnectAccess') { return $null }
    Microsoft.PowerShell.Core\Get-Command -Name $Name -ErrorAction SilentlyContinue
}
function Get-CimInstance { param([string]$ClassName) [pscustomobject]@{ DomainRole = $script:Domain } }
function Export-UserRights($fn_root, $fn_cfg) { Set-Content -LiteralPath $fn_cfg -Value ("[Privilege Rights]`r`nSeDenyNetworkLogonRight = " + $script:Rights) }
function Get-LocalUser { param($Name, $ErrorAction)
    foreach ($k in @($script:Users.Keys)) {
        if ($null -eq $Name -or $Name -ceq $k) { [pscustomobject]@{ Name = $k; Description = $script:Users[$k].Description; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
    }
}
function New-LocalUser { param($Name, $Password, $Description, [switch]$PasswordNeverExpires, [switch]$UserMayNotChangePassword, $AccountExpires)
    if ($script:Users.ContainsKey($Name)) { throw 'exists' }
    $script:PwTypes += $Password.GetType().FullName
    $script:Users[$Name] = @{ Description = $Description; Expires = $AccountExpires; Groups = @(); NeverExpires = [bool]$PasswordNeverExpires; NoChange = [bool]$UserMayNotChangePassword }
}
function Add-LocalGroupMember { param($SID, $Member, $ErrorAction) $script:Users[$Member].Groups += $SID }
function Remove-LocalUser { param($Name, $ErrorAction) $script:Users.Remove($Name) }
# The real Hyper-V cmdlets have no -VM parameter (only -VMId and -VMName): a call that uses -VM fails here too.
function Get-VM { param($Id, $ErrorAction)
    foreach ($v in $script:Vms) { if ($null -eq $Id -or $Id.ToString() -ieq $v) { [pscustomobject]@{ Id = [guid]$v } } }
}
function Grant-VMConnectAccess { param($VMId, $UserName, $ErrorAction)
    if ($script:GrantFails) { throw 'denied' }
    $k = $VMId.ToString()
    if (-not $script:Grants.ContainsKey($k)) { $script:Grants[$k] = @() }
    $script:Grants[$k] += $UserName
}
function Get-VMConnectAccess { param($VMId, $UserName, $ErrorAction)
    $k = $VMId.ToString()
    foreach ($g in @($script:Grants[$k])) { if ($null -eq $UserName -or $g -ieq $UserName) { [pscustomobject]@{ UserName = $g } } }
}
function Revoke-VMConnectAccess { param($VMId, $UserName, $ErrorAction)
    if ($script:RevokeFails) { throw 'denied' }
    $k = $VMId.ToString()
    $script:Grants[$k] = @($script:Grants[$k] | Where-Object { $_ -ine $UserName })
}

function GrantCount($k) { if ($script:Grants.ContainsKey($k)) { return @($script:Grants[$k]).Count } else { return 0 } }
function Reset-World {
    $script:Users = @{}; $script:Grants = @{}; $script:Domain = 1; $script:Rights = ''; $script:GrantFails = $false; $script:RevokeFails = $false; $script:PwTypes = @()
    if ($madeRoot) { Get-ChildItem -LiteralPath (Join-Path $root 'Temp') -ErrorAction SilentlyContinue | Remove-Item -Force }
}
# What the script wrote to standard output (replaces the script's own writer, so no console is involved).
$script:Out = ''
function Send-Output($fn_text) { $script:Out += [string]$fn_text }
function Invoke-Op($obj) {
    $script:Out = ''
    Invoke-AccountOp ([pscustomobject]$obj)
    $o = $script:Out
    [void]$script:AllOutput.Append($o)
    return ($o | ConvertFrom-Json)
}
$vm = $script:Vms[0]
$future = [datetime]::UtcNow.AddHours(9).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$name = 'EasyRMM-C-0a1b2c3d'
function New-Create($n) { @{ op = 'create'; user = $n; vmId = $vm; expires = $future; password = $secret } }

# ---- create --------------------------------------------------------------------------------------------------------------------
Reset-World
$r = Invoke-Op (New-Create $name)
Assert ($r.ok -eq $true -and $r.code -eq '') 'create succeeds on a member server'
Assert ($script:Users.ContainsKey($name)) 'the user exists'
Assert ($script:Users[$name].Description.Length -le 48 -and $script:Users[$name].Description -cmatch '^EasyRMM console 0a1b2c3d exp [0-9]{8}T[0-9]{6}Z$') ('the description names the account and its expiry and fits 48 characters: ' + $script:Users[$name].Description)
Assert ($script:Users[$name].NeverExpires -and $script:Users[$name].NoChange) 'the password never expires and cannot be changed'
Assert (($script:Users[$name].Groups -join ',') -eq 'S-1-5-32-545' -and -not ($script:Users[$name].Groups -contains 'S-1-5-32-544')) 'the user is in Users only, never Administrators'
Assert ($script:Pwtypes.Count -eq 1 -and $script:PwTypes[0] -eq 'System.Security.SecureString') 'the password reached New-LocalUser as a SecureString'
Assert ((GrantCount $vm) -eq 1 -and $script:Grants[$vm][0] -ieq ([Environment]::MachineName + '\' + $name)) 'one grant, to this VM, for this user'
Assert ((GrantCount $script:Vms[1]) -eq 0) 'no grant on any other VM'
Assert ($script:Users[$name].Expires -gt [datetime]::Now) 'the account itself expires'

# ---- every fallback is found before anything is made ------------------------------------------------------------------------------
Reset-World; $script:Domain = 5
$r = Invoke-Op (New-Create $name)
Assert ($r.ok -eq $false -and $r.code -eq 'account_dc' -and $script:Users.Count -eq 0 -and $script:Grants.Count -eq 0) 'a domain controller: account_dc, nothing made'
Reset-World; $script:Domain = 4
$r = Invoke-Op (New-Create $name)
Assert ($r.code -eq 'account_dc') 'a backup domain controller too'
foreach ($policy in @('*S-1-5-113', '*S-1-5-32-546,*S-1-5-113', 'Guest,Everyone', '*S-1-5-32-545', '*S-1-5-11', "$name")) {
    Reset-World; $script:Rights = $policy
    $r = Invoke-Op (New-Create $name)
    Assert ($r.ok -eq $false -and $r.code -eq 'account_denied_network' -and $script:Users.Count -eq 0) "deny network sign-in holds '$policy': account_denied_network, nothing made"
}
Reset-World; $script:Rights = '*S-1-5-114,*S-1-5-32-546,Guest'
$r = Invoke-Op (New-Create $name)
Assert ($r.ok -eq $true) 'deny rights for administrators and guests only do not stop it'
Reset-World
$script:HideGrant = $true
$r = Invoke-Op (New-Create $name)
$script:HideGrant = $false
Assert ($r.ok -eq $false -and $r.code -eq 'account_no_grant' -and $script:Users.Count -eq 0) 'no Grant-VMConnectAccess in the module: account_no_grant, nothing made'
Reset-World; $script:GrantFails = $true
$r = Invoke-Op (New-Create $name)
Assert ($r.ok -eq $false -and $r.code -eq 'account_refused' -and $script:Users.Count -eq 0) 'the grant fails: account_refused, and the half-made user is rolled back'
Reset-World
$r = Invoke-Op (New-Create 'Administrator')
Assert ($r.ok -eq $false -and $script:Users.Count -eq 0) 'a name that is not the agent''s is never made'
$r = Invoke-Op (New-Create 'EasyRMM-C-ZZZZZZZZ')
Assert ($r.ok -eq $false -and $script:Users.Count -eq 0) 'a name with the wrong shape is never made'

# ---- remove is idempotent ------------------------------------------------------------------------------------------------------
Reset-World
[void](Invoke-Op (New-Create $name))
$r = Invoke-Op @{ op = 'remove'; user = $name; vmId = $vm }
Assert ($r.ok -eq $true -and -not $script:Users.ContainsKey($name) -and (GrantCount $vm) -eq 0) 'remove revokes the grant and deletes the user'
$r = Invoke-Op @{ op = 'remove'; user = $name; vmId = $vm }
Assert ($r.ok -eq $true -and $script:Users.Count -eq 0) 'remove again is fine'
$r = Invoke-Op @{ op = 'remove'; user = $name }
Assert ($r.ok -eq $true) 'remove with no VM is fine'
$script:Users['Administrator'] = @{ Description = 'built-in'; Groups = @() }
$r = Invoke-Op @{ op = 'remove'; user = 'Administrator' }
Assert ($r.ok -eq $false -and $script:Users.ContainsKey('Administrator')) 'remove never touches an account that is not the agent''s'
$r = Invoke-Op @{ op = 'remove'; user = $name; vmId = 'not-a-guid' }
Assert ($r.ok -eq $false) 'remove with a bad VM ID is refused'

# A revoke that fails keeps the user, so the grant never names a deleted account; the next call finishes the job.
Reset-World
[void](Invoke-Op (New-Create $name))
$script:RevokeFails = $true
$r = Invoke-Op @{ op = 'remove'; user = $name; vmId = $vm }
Assert ($r.ok -eq $false -and $script:Users.ContainsKey($name) -and (GrantCount $vm) -eq 1) 'a failed revoke keeps the user (never an orphan grant)'
$script:RevokeFails = $false
$r = Invoke-Op @{ op = 'remove'; user = $name; vmId = $vm }
Assert ($r.ok -eq $true -and -not $script:Users.ContainsKey($name) -and (GrantCount $vm) -eq 0) 'the next remove revokes and deletes'

# ---- orphan grants: only the SIDs of deleted accounts of this computer ----------------------------------------------------------
Reset-World
# The script learns this computer's SID from a local account, and a real computer always has the built-in one.
$script:Users['Administrator'] = @{ Description = 'built-in'; Groups = @() }
$script:Grants[$vm] = @('S-1-5-21-1-2-3-1011', 'S-1-5-21-9-9-9-1012', 'S-1-5-21-1-2-3-500', 'CONTOSO\owner', 'S-1-5-32-544')
$r = Invoke-Op @{ op = 'sweep'; keep = @() }
Assert ($r.ok -eq $true -and (GrantCount $vm) -eq 4 -and -not ($script:Grants[$vm] -contains 'S-1-5-21-1-2-3-1011')) 'sweep revokes the orphan SID of this computer'
Assert (($script:Grants[$vm] -contains 'S-1-5-21-9-9-9-1012') -and ($script:Grants[$vm] -contains 'S-1-5-21-1-2-3-500') -and ($script:Grants[$vm] -contains 'CONTOSO\owner') -and ($script:Grants[$vm] -contains 'S-1-5-32-544')) 'sweep leaves another domain''s SID, a built-in RID, a named grant and a well-known SID alone'

# ---- the dead-man --------------------------------------------------------------------------------------------------------------
function Add-Account($n, $expiresText, $vmId) {
    $d = if ($expiresText) { "EasyRMM console $($n.Substring($n.Length - 8)) exp $expiresText" } else { 'something else' }
    $script:Users[$n] = @{ Description = $d; Groups = @() }
    if ($vmId) { if (-not $script:Grants.ContainsKey($vmId)) { $script:Grants[$vmId] = @() }; $script:Grants[$vmId] += ([Environment]::MachineName + '\' + $n) }
}
$past = [datetime]::UtcNow.AddMinutes(-5).ToString("yyyyMMdd'T'HHmmss'Z'")
$soon = [datetime]::UtcNow.AddHours(2).ToString("yyyyMMdd'T'HHmmss'Z'")
Reset-World
Add-Account 'EasyRMM-C-00000001' $past $vm
Add-Account 'EasyRMM-C-00000002' $soon $vm
Add-Account 'EasyRMM-C-00000003' $null $vm
Add-Account 'EasyRMM-C-00000004' $past $script:Vms[1]
$script:Users['Administrator'] = @{ Description = 'built-in'; Groups = @() }
$script:Users['EasyRMM-svc'] = @{ Description = 'not ours'; Groups = @() }
$r = Invoke-Op @{ op = 'sweep'; keep = @('EasyRMM-C-00000004') }
Assert ($r.ok -eq $true -and (@($r.removed) -join ',') -match '00000001' -and (@($r.removed) -join ',') -match '00000003') 'sweep removes the expired account and the one with no readable expiry'
Assert ($script:Users.ContainsKey('EasyRMM-C-00000002')) 'sweep keeps an account that has not expired'
Assert ($script:Users.ContainsKey('EasyRMM-C-00000004')) 'sweep keeps an account of a running session, even past its expiry'
Assert ($script:Users.ContainsKey('Administrator') -and $script:Users.ContainsKey('EasyRMM-svc')) 'sweep never touches another account'
Assert ((GrantCount $vm) -eq 1 -and $script:Grants[$vm][0] -like '*00000002') 'sweep revokes the removed accounts'' grants'
# An agent that has just started owns none: all removes every one, however long it has left (the agent was cut mid-session).
$r = Invoke-Op @{ op = 'sweep'; all = $true }
Assert ($r.ok -eq $true -and -not $script:Users.ContainsKey('EasyRMM-C-00000002') -and -not $script:Users.ContainsKey('EasyRMM-C-00000004') -and $script:Users.ContainsKey('Administrator') -and (GrantCount $vm) -eq 0) 'sweep at start removes every account of the agent and its grants'
$r = Invoke-Op @{ op = 'sweep'; all = $true }
Assert ($r.ok -eq $true -and @($r.removed).Count -eq 0) 'a second sweep finds nothing'
$r = Invoke-Op @{ op = 'nonsense' }
Assert ($r.ok -eq $false) 'an unknown operation is refused'

# ---- the password is nowhere in anything the script wrote ----------------------------------------------------------------------
$all = $script:AllOutput.ToString()
Assert (-not $all.Contains($secret) -and -not $all.Contains($secret.Substring(0, 12))) 'the password is in no output of any case'
$ds = ($script:Users.Values | ForEach-Object { $_.Description }) -join ' '
Assert (-not $ds.Contains($secret.Substring(0, 12))) 'the password is in no account description'
Assert ((Get-Content -LiteralPath $accountPs1 -Raw) -notmatch 'ConvertTo-SecureString|-AsPlainText') 'the script never turns the password into a SecureString with a cmdlet (module logging would write it)'

if ($madeRoot) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue; $env:SystemRoot = $null }
Write-Host "$($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0 -or $script:Pass -lt 30) { exit 1 }
exit 0
