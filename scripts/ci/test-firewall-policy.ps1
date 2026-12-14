# Proves the Windows firewall policy wizard (server/internal/winmod/firewall/policy, package FW3W) on a real Windows firewall, through the
# real Task Scheduler as SYSTEM. It runs the generated scripts as the agent does: parameters as JSON on standard input.
#
# Windows PowerShell 5.1, elevated, on a throwaway computer (the hosted runner). It adds rules named EasyRMM-P-*, changes the three profiles'
# inbound default, and puts the profiles back at the end whatever happens.
#
#   powershell -File scripts/ci/test-firewall-policy.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$base = Join-Path $repo 'server/internal/winmod/firewall/policy/scripts'
if ($PSVersionTable.PSEdition -eq 'Core') { throw 'The scripts run in Windows PowerShell 5.1: run this file with powershell.exe.' }
# A computer that already has what this proof makes (a real agent's journal, folder or tasks) is not a throwaway: nothing is changed there.
. (Join-Path $PSScriptRoot 'real-machine-guard.ps1')
$claim = Get-GuardClaim -Keys @('SOFTWARE\EasyRMM\Change', 'SOFTWARE\Policies\Microsoft\WindowsFirewall\DomainProfile') -Folders @('EasyRMM\Change') -Tasks @('EasyRMM change revert *')
if ($claim -ne '') { Write-Host "skipped: $claim"; exit 0 }
$prefix = 'EasyRMM-P-0a1b2c3d-'
$pass = 0
$fail = 0

# keep, revert and status of a change are the firewall package's change_control script (one path for every Windows change); the cases
# below ask for them under the old names and get the answer in the old shape: data.change.state
$control = Join-Path $repo 'server/internal/winmod/firewall/scripts/change_control.ps1'
function Invoke-Control([string]$Name, [string]$Op) {
    $verb = @{ change_keep = 'keep'; change_revert = 'revert'; policy_status = 'status' }[$Name]
    $r = Invoke-File $control ([ordered]@{ verb = $verb; opId = $Op }) $Name
    $state = [string]$r.data.state
    if ($verb -eq 'keep' -and [string]$r.data.code -eq 'already_reverted') { $state = 'already_reverted' }
    if ($verb -eq 'revert') {
        $until = (Get-Date).AddSeconds(120)
        while (($state -eq 'reverting' -or $state -eq 'armed') -and (Get-Date) -lt $until) {
            Start-Sleep -Seconds 2
            $state = [string](Invoke-File $control ([ordered]@{ verb = 'status'; opId = $Op }) $Name).data.state
        }
    }
    return [pscustomobject]@{ ok = $r.ok; data = [pscustomobject]@{ change = [pscustomobject]@{ state = $state } } }
}
function Invoke-Script([string]$Name, $Params) {
    if ($Name -in 'change_keep', 'change_revert', 'policy_status') { return (Invoke-Control $Name ([string]$Params.opId)) }
    return (Invoke-File (Join-Path $base ($Name + '.ps1')) $Params $Name)
}
function Invoke-File([string]$file, $Params, [string]$Name) {
    $json = ConvertTo-Json -InputObject $Params -Depth 8 -Compress
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Write($json); $proc.StandardInput.Close()
    $out = $proc.StandardOutput.ReadToEnd()
    $null = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    $line = @($out -split "`n" | Where-Object { $_.Trim() -ne '' })[-1]
    if (-not $line.StartsWith('EASYRMM-WINMOD-RESULT-V1 ')) { throw ($Name + ' gave no result: ' + $out) }
    return (ConvertFrom-Json $line.Substring('EASYRMM-WINMOD-RESULT-V1 '.Length))
}
function Case([string]$Name, [scriptblock]$Body) {
    try { & $Body; Write-Host "ok   $Name"; $script:pass++ } catch { Write-Host "FAIL $Name`n    $($_.Exception.Message)"; $script:fail++ }
}
function Assert($Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }
function Get-Request([string]$Op, [int]$Window) {
    return [ordered]@{
        opId = $Op; specSha = 'x'; windowSeconds = $Window; profiles = @('Domain', 'Private', 'Public'); echo = 'block'
        management = @('10.255.255.0/24'); virtualNetworks = $false; prefix = $prefix; hostRdp = @(); keep = @(); acknowledged = @(); vnet = @()
        rules = @(
            [ordered]@{ name = ($prefix + '01'); displayName = 'EasyRMM policy: management networks'; text = 'management'; protocol = 'Any'; localPort = ''; icmpType = ''; remote = @('10.255.255.0/24') },
            [ordered]@{ name = ($prefix + '02'); displayName = 'EasyRMM policy: test port'; text = 'test port'; protocol = 'TCP'; localPort = '48555'; icmpType = ''; remote = @() }
        )
    }
}
function Get-State {
    $o = @()
    foreach ($n in 'Domain', 'Private', 'Public') {
        $x = Get-NetFirewallProfile -Name $n -PolicyStore PersistentStore
        $o += ($n + ':' + [string]$x.Enabled + ':' + [string]$x.DefaultInboundAction + ':' + [string]$x.DefaultOutboundAction + ':' + [string]$x.AllowInboundRules)
    }
    $rules = @(Get-NetFirewallRule -PolicyStore PersistentStore | ForEach-Object { $_.Name + '=' + [string]$_.Enabled } | Sort-Object)
    return (($o -join '|') + '#' + ($rules -join ','))
}
function Clear-All {
    foreach ($t in @(Get-ScheduledTask -TaskName 'EasyRMM change revert *' -ErrorAction SilentlyContinue)) {
        Stop-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-NetFirewallRule -PolicyStore PersistentStore -Name ($prefix + '*') -ErrorAction SilentlyContinue
    $k = 'HKLM:\SOFTWARE\EasyRMM\Change'
    if (Test-Path $k) { Remove-Item -LiteralPath $k -Recurse -Force }
    $f = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\Change'
    if (Test-Path $f) { Remove-Item -LiteralPath $f -Recurse -Force -ErrorAction SilentlyContinue }
    # %ProgramFiles%\EasyRMM was made for the folder: the agent tests that follow need a computer without it
    $up = Split-Path -Parent $f
    if ((Test-Path -LiteralPath $up) -and @(Get-ChildItem -LiteralPath $up -Force).Count -eq 0) { Remove-Item -LiteralPath $up -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsFirewall\DomainProfile' -Recurse -Force -ErrorAction SilentlyContinue
}
Clear-All
$state0 = Get-State
try {
    Case 'preview changes nothing and lists refusals empty' {
        $r = Invoke-Script 'policy_preview' (Get-Request ([guid]::NewGuid().ToString()) 600)
        Assert $r.ok ('preview refused: ' + $r.error.message)
        Assert ((Get-State) -eq $state0) 'the preview changed the firewall'
        Assert (@($r.data.before).Count -eq 3) 'no profiles in the preview'
        Assert ($null -ne $r.data.sessions) 'no sessions field'
    }
    Case 'apply puts rules before the block, for every profile, and outbound stays' {
        $op = [guid]::NewGuid().ToString()
        $r = Invoke-Script 'policy_apply' (Get-Request $op 600)
        Assert $r.ok ('apply refused: ' + $r.error.code + ' ' + $r.error.message)
        Assert ($r.data.change.state -eq 'armed') 'not armed'
        foreach ($n in '01', '02') {
            $x = Get-NetFirewallRule -PolicyStore PersistentStore -Name ($prefix + $n)
            Assert (([string]$x.Profile).Replace(' ', '') -eq 'Any') 'a rule is not -Profile Any'
        }
        foreach ($n in 'Domain', 'Private', 'Public') {
            $x = Get-NetFirewallProfile -Name $n -PolicyStore PersistentStore
            Assert ([string]$x.DefaultInboundAction -eq 'Block' -and [string]$x.Enabled -eq 'True') ($n + ' does not block')
        }
        $k = Invoke-Script 'change_keep' ([ordered]@{ opId = $op })
        Assert ($k.data.change.state -eq 'kept') ('keep said ' + $k.data.change.state)
        Assert (@(Get-ScheduledTask -TaskName 'EasyRMM change revert *' -ErrorAction SilentlyContinue).Count -eq 0) 'the task is still there after keep'
        $f = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\Change'
        Assert (-not (Test-Path $f) -or @(Get-ChildItem $f -Filter 'firewall-revert-*').Count -eq 0) 'the runner file is still there after keep'
        # undo removes only the policy's rules
        $before = @(Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.Name -notlike ($prefix + '*') }).Count
        $u = [ordered]@{ opId = [guid]::NewGuid().ToString(); undoes = $op; windowSeconds = 600 }
        $ur = Invoke-Script 'policy_undo' $u
        Assert $ur.ok ('undo refused: ' + $ur.error.code + ' ' + $ur.error.message)
        Assert (@(Get-NetFirewallRule -PolicyStore PersistentStore -Name ($prefix + '*') -ErrorAction SilentlyContinue).Count -eq 0) 'the policy rules are still there after undo'
        Assert (@(Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.Name -notlike ($prefix + '*') }).Count -eq $before) 'undo removed a rule that is not the policy''s'
        $kk = Invoke-Script 'change_keep' ([ordered]@{ opId = $u.opId })
        Assert ($kk.data.change.state -eq 'kept') 'the undo was not kept'
    }
    Clear-All
    Case 'a change that is not kept is put back with no agent' {
        $s0 = Get-State
        $op = [guid]::NewGuid().ToString()
        $r = Invoke-Script 'policy_apply' (Get-Request $op 60)
        Assert $r.ok ('apply refused: ' + $r.error.message)
        $until = (Get-Date).AddSeconds(240)
        $st = ''
        while ((Get-Date) -lt $until) {
            $st = (Invoke-Script 'policy_status' ([ordered]@{ opId = $op })).data.change.state
            if ($st -eq 'reverted' -or $st -eq 'revert_failed') { break }
            Start-Sleep -Seconds 5
        }
        Assert ($st -eq 'reverted') ('the change ended as ' + $st)
        Assert ((Get-State) -eq $s0) 'the firewall is not as it was after the revert'
    }
    Clear-All
    Case 'revert now puts it back and a late keep says already_reverted' {
        $s0 = Get-State
        $op = [guid]::NewGuid().ToString()
        $r = Invoke-Script 'policy_apply' (Get-Request $op 600)
        Assert $r.ok ('apply refused: ' + $r.error.message)
        $v = Invoke-Script 'change_revert' ([ordered]@{ opId = $op })
        Assert ($v.data.change.state -eq 'reverted') ('revert said ' + $v.data.change.state)
        Assert ((Get-State) -eq $s0) 'the firewall is not as it was'
        $k = Invoke-Script 'change_keep' ([ordered]@{ opId = $op })
        Assert ($k.data.change.state -eq 'already_reverted') ('late keep said ' + $k.data.change.state)
    }
    Clear-All
    Case 'a blocked dry run refuses with nothing changed' {
        $s0 = Get-State
        $r1 = Invoke-Script 'policy_apply' (Get-Request ([guid]::NewGuid().ToString()) 600)
        Assert $r1.ok 'the first apply failed'
        $r2 = Invoke-Script 'policy_apply' (Get-Request ([guid]::NewGuid().ToString()) 600)
        Assert ((-not $r2.ok) -and $r2.error.code -eq 'revert_pending') 'a second change was not refused'
        $null = Invoke-Script 'change_revert' ([ordered]@{ opId = (@(Get-ChildItem 'HKLM:\SOFTWARE\EasyRMM\Change\Ops')[0].PSChildName) })
        Assert ((Get-State) -eq $s0) 'not back as it was'
    }
    Clear-All
    Case 'policy values refuse: local_rules_ignored and inbound_rules_blocked_by_policy' {
        $k = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsFirewall\DomainProfile'
        $null = New-Item -Path $k -Force
        Set-ItemProperty -LiteralPath $k -Name AllowLocalPolicyMerge -Value 0 -Type DWord
        $r = Invoke-Script 'policy_preview' (Get-Request ([guid]::NewGuid().ToString()) 600)
        Assert (@($r.data.refusals | Where-Object { $_.code -eq 'local_rules_ignored' }).Count -eq 1) 'no local_rules_ignored'
        Set-ItemProperty -LiteralPath $k -Name DoNotAllowExceptions -Value 1 -Type DWord
        $r = Invoke-Script 'policy_apply' (Get-Request ([guid]::NewGuid().ToString()) 600)
        Assert (-not $r.ok) 'apply went on under a blocking policy'
        $r = Invoke-Script 'policy_preview' (Get-Request ([guid]::NewGuid().ToString()) 600)
        Assert (@($r.data.refusals | Where-Object { $_.code -eq 'inbound_rules_blocked_by_policy' }).Count -eq 1) 'no inbound_rules_blocked_by_policy'
        Remove-Item -LiteralPath $k -Recurse -Force
        Assert ((Get-State) -eq $state0) 'a refused apply changed the firewall'
    }
    Clear-All
    Case 'local AllowInboundRules False is set True and reverted' {
        Set-NetFirewallProfile -Name Public -PolicyStore PersistentStore -AllowInboundRules False
        $s0 = Get-State
        $op = [guid]::NewGuid().ToString()
        $r = Invoke-Script 'policy_apply' (Get-Request $op 600)
        Assert $r.ok ('apply refused: ' + $r.error.message)
        Assert ([string](Get-NetFirewallProfile -Name Public -PolicyStore PersistentStore).AllowInboundRules -eq 'True') 'AllowInboundRules was not set True'
        $null = Invoke-Script 'change_revert' ([ordered]@{ opId = $op })
        Assert ([string](Get-NetFirewallProfile -Name Public -PolicyStore PersistentStore).AllowInboundRules -eq 'False') 'AllowInboundRules was not put back'
        Assert ((Get-State) -eq $s0) 'not as it was'
        Set-NetFirewallProfile -Name Public -PolicyStore PersistentStore -AllowInboundRules NotConfigured
    }
} finally {
    Clear-All
}
Write-Host "passed $pass, failed $fail"
if ($fail -gt 0) { exit 1 }
