# Cases for W3-2 (ADR-0115 sections 2.3 and 2.4; server/internal/winmod/hyperv/trust/src and its generated scripts). Dot-sourced by
# scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# A hosted runner is in no domain, so the whole grant script is run only for that refusal; Active Directory is stood in for by
# replacing the two functions that ask it. The grant, its task and the expiry are real: a local user's SID joins the computer's
# own Hyper-V Administrators, and the pinned expiry script runs as SYSTEM from its task. Every case removes only what it made.

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'trust'
$script:TrRepo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$script:TrRunText = [IO.File]::ReadAllText((Join-Path $script:TrRepo 'server/internal/winmod/hyperv/trust/task/trust-task.txt'), (New-Object System.Text.UTF8Encoding($false)))
$script:TrRunSha = Get-Sha256Text $script:TrRunText

# A local account to stand for the other host's computer account, and the grant's ids.
function New-TrPeer {
    $name = 'hvci' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $password = New-Object System.Security.SecureString
    foreach ($c in ('aA1!' + [guid]::NewGuid().ToString('N')).ToCharArray()) { $password.AppendChar($c) }
    $user = New-LocalUser -Name $name -Password $password
    return [pscustomobject]@{ name = $name; sid = $user.SID.Value; device = [guid]::NewGuid().ToString(); grant = [guid]::NewGuid().ToString() }
}
function Remove-TrPeer($Peer) {
    if (Test-TrustMember $Peer.sid) { Remove-LocalGroupMember -SID (Get-TrustGroupSid) -Member $Peer.sid }
    Remove-OpSubKey ('Trust\' + $Peer.grant)
    Remove-OpSubKey ('TrustEnded\' + $Peer.grant)
    Remove-TrustTask $Peer.grant
    Remove-LocalUser -Name $Peer.name
}
function Add-TrPeer($Peer) { return (Add-TrustGrant $Peer.sid $Peer.name $Peer.device $Peer.grant 1 $script:TrRunText $script:TrRunSha) }
# Puts the grant's deadline in the past without moving the task's own trigger.
function Set-TrDue($Peer) {
    $g = Read-Trust $Peer.grant
    Set-Prop $g 'expiresAt' (ConvertTo-TimeText ([datetime]::UtcNow.AddMinutes(-1)))
    Write-Trust $g
}
function Wait-TrEnded($Peer) {
    # the task removes itself last, after the grant's record
    $until = [datetime]::UtcNow.AddSeconds(90)
    while ([datetime]::UtcNow -lt $until -and ($null -ne (Read-Trust $Peer.grant) -or $null -ne (Get-ScheduledTask -TaskName (Get-TrustTaskName $Peer.grant) -ErrorAction SilentlyContinue))) { Start-Sleep -Seconds 2 }
}

Case 'host_trust_grant refuses a computer that is in no domain, and changes nothing' 'real' {
    if ((Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain) { Write-Host '    skipped: this computer is in a domain'; return }
    $q = @{ device = 'TEST-HOST'; peerDeviceId = [guid]::NewGuid().ToString(); grantId = [guid]::NewGuid().ToString(); _peer = @{ name = 'OTHER'; sid = 'S-1-5-21-1-2-3-1001'; domain = 'contoso.test' } }
    Check 'the refusal' (Get-HvCode (Invoke-HvScript 'trust' 'host_trust_grant' $q)) 'trust_not_domain'
    Check 'no record' (Test-OpSubKey ('Trust\' + $q.grantId)) $false
    Check 'a request with no peer' (Get-HvCode (Invoke-HvScript 'trust' 'host_trust_grant' @{ device = 'TEST-HOST' })) 'invalid_params'
}

Case 'the peer is trusted only when Active Directory names the same account' 'pure' {
    $domain = ${function:global:Get-TrustDomain}
    $find = ${function:global:Find-TrustComputer}
    try {
        $global:TrDomain = [pscustomobject]@{ member = $true; controller = $false; domain = 'contoso.test'; computer = 'HV2' }
        $global:TrFound = [pscustomobject]@{ sid = 'S-1-5-21-1-2-3-1001' }
        function global:Get-TrustDomain { return $global:TrDomain }
        function global:Find-TrustComputer([string]$Name) { if ($Name -eq 'BROKEN') { throw 'no domain controller' }; if ($Name -eq 'HV1') { return $global:TrFound }; return $null }
        $peer = [pscustomobject]@{ name = 'HV1'; sid = 'S-1-5-21-1-2-3-1001'; domain = 'CONTOSO.TEST' }
        Check 'the same account' (Get-Stop { Assert-TrustPeer $peer }) $null
        $peer.sid = 'S-1-5-21-1-2-3-1002'
        Check 'another SID' (Get-Stop { Assert-TrustPeer $peer }).code 'trust_sid_mismatch'
        $peer.name = 'NOSUCH'
        Check 'no such computer' (Get-Stop { Assert-TrustPeer $peer }).code 'trust_sid_mismatch'
        $peer.name = 'BROKEN'
        Check 'the directory cannot be asked' (Get-Stop { Assert-TrustPeer $peer }).code 'trust_ad_unreadable'
        $peer.name = 'HV2'
        Check 'itself' (Get-Stop { Assert-TrustPeer $peer }).code 'invalid_params'
        $peer.domain = 'fabrikam.test'
        Check 'another domain' (Get-Stop { Assert-TrustPeer $peer }).code 'not_same_domain'
        $global:TrDomain.controller = $true
        Check 'a domain controller' (Get-Stop { Assert-TrustPeer $peer }).code 'trust_domain_controller'
        $global:TrDomain.member = $false
        Check 'no domain' (Get-Stop { Assert-TrustPeer $peer }).code 'trust_not_domain'
    } finally {
        Set-Item -LiteralPath 'function:global:Get-TrustDomain' -Value $domain
        Set-Item -LiteralPath 'function:global:Find-TrustComputer' -Value $find
    }
}

Case 'a grant adds the account and arms its task; a hold defers the expiry; the task then removes it' 'real' {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { Write-Host '    (the expiry task is armed in Windows PowerShell 5.1 only, like every host runner)'; return }
    if (-not $script:HvClean) { Write-Host "    skipped: $(Get-GuardHyperVClaim) (the runner's world is a real machine's)"; return }
    $peer = New-TrPeer
    $hold = [guid]::NewGuid().ToString()
    try {
        $r = Add-TrPeer $peer
        Check 'added' $r.added $true
        Check 'not an extension' $r.extended $false
        Check 'a member' (Test-TrustMember $peer.sid) $true
        Check-True 'its task is there' (Get-ScheduledTask -TaskName (Get-TrustTaskName $peer.grant) -ErrorAction SilentlyContinue)
        Check-True 'the dry run ran as the task' (Get-Prop (Read-Trust $peer.grant) 'probedAt')
        $again = Add-TrustGrant $peer.sid $peer.name $peer.device ([guid]::NewGuid().ToString()) 2 $script:TrRunText $script:TrRunSha
        Check 'the same grant is extended' $again.grantId $peer.grant
        Check 'said so' $again.extended $true
        $status = Invoke-HvScript 'trust' 'host_trust_status' @{}
        $mine = @($status.data.grants | Where-Object { $_.grantId -eq $peer.grant })
        Check 'the status lists it' $mine.Count 1
        Check 'armed' $mine[0].armed $true
        # a live Hyper-V hold keeps the trust past its time
        Set-TrDue $peer
        Initialize-OpRegistry
        Write-HostHold $hold (New-HostHoldObject 'checkpoint' 'hvci-hold' $null)
        Invoke-TrustExpiry $peer.grant
        Check 'still a member' (Test-TrustMember $peer.sid) $true
        Check-True 'deferred' (Get-Prop (Read-Trust $peer.grant) 'deferredAt')
        Remove-HostHold $hold
        # the real task, as SYSTEM, from its pinned file
        Start-ScheduledTask -TaskName (Get-TrustTaskName $peer.grant)
        Wait-TrEnded $peer
        Check 'the grant is over' (Read-Trust $peer.grant) $null
        Check 'no longer a member' (Test-TrustMember $peer.sid) $false
        $ended = Read-OpJson ('TrustEnded\' + $peer.grant) 'grant'
        Check 'ended because its time was up' $ended.how 'expired'
        Check 'the account was removed' $ended.removedMember $true
        Check 'its task is gone' ($null -eq (Get-ScheduledTask -TaskName (Get-TrustTaskName $peer.grant) -ErrorAction SilentlyContinue)) $true
    } finally {
        Remove-HostHold $hold
        Remove-TrPeer $peer
    }
}

Case 'a member EasyRMM did not add stays; a revoke names its own host' 'real' {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { Write-Host '    (the expiry task is armed in Windows PowerShell 5.1 only, like every host runner)'; return }
    if (-not $script:HvClean) { Write-Host "    skipped: $(Get-GuardHyperVClaim) (the runner's world is a real machine's)"; return }
    $peer = New-TrPeer
    try {
        Add-LocalGroupMember -SID (Get-TrustGroupSid) -Member $peer.sid
        $r = Add-TrPeer $peer
        Check 'not added' $r.added $false
        Check 'another host cannot end it' (Get-Stop { Invoke-TrustRevoke $peer.grant ([guid]::NewGuid().ToString()) }).code 'trust_gone'
        $gone = Invoke-TrustRevoke $peer.grant $peer.device
        Check 'nothing removed' $gone.removed $false
        Check 'still a member' (Test-TrustMember $peer.sid) $true
        Check 'the grant is over' (Read-Trust $peer.grant) $null
    } finally { Remove-TrPeer $peer }
}

Case 'a grant whose expiry task does not answer its dry run adds nothing' 'real' {
    if (-not $script:HvClean) { Write-Host "    skipped: $(Get-GuardHyperVClaim) (the runner's world is a real machine's)"; return }
    $peer = New-TrPeer
    try {
        $text = "exit 0`n"
        $stop = Get-Stop { Add-TrustGrant $peer.sid $peer.name $peer.device $peer.grant 1 $text (Get-Sha256Text $text) }
        Check 'the refusal' $stop.code 'trust_unavailable'
        Check 'not a member' (Test-TrustMember $peer.sid) $false
        Check 'no record' (Read-Trust $peer.grant) $null
        Check 'no task' ($null -eq (Get-ScheduledTask -TaskName (Get-TrustTaskName $peer.grant) -ErrorAction SilentlyContinue)) $true
    } finally { Remove-TrPeer $peer }
}

# The registry key, tasks and folder the cases made, so that the proofs after this one still find a clean computer.
if ($script:HvClean) {
    Remove-HvRunnerWorld
    $trustFolder = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\Trust'
    if (Test-Path -LiteralPath $trustFolder) { Remove-Item -LiteralPath $trustFolder -Recurse -Force }
}
