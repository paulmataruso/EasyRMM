# A harness for the apply and undo logic of windows.ps1 (ADR-0054, W2) that
# runs on any PowerShell 7: the script's functions and the few variables
# they need are taken from its syntax tree, the registry is a hashtable and
# the ownership reader finds no owner. It prints one line per step,
# "name: value". Run: pwsh -File this.ps1 -Script windows.ps1 -Settings windows-settings.json
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingInvokeExpression', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '')]
param([string]$Script, [string]$Settings)
$ErrorActionPreference = 'Stop'
$ErSettingsJson = [IO.File]::ReadAllText($Settings)
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
$names = @('ErAllModules', 'ErOptionModule', 'ErListOptions', 'ErReportOnly', 'ErTaskName', 'ErTaskPath', 'ErProtectedFolder', 'ErInheritedFile',
    'ErFirewallDefaults', 'ErFirewallKeys', 'ErFirewallBase', 'ErRdpKey', 'ErRuleGroup', 'ErRestartIds',
    'ErAsrKey', 'ErReputationRules', 'ErHarvestTaskName', 'ErLsaDays', 'ErFirewallDays', 'ErHarvestMaxValues', 'ErHarvestLog', 'ErLsaIfeo', 'ErLockWaitMinutes', 'ErDenyRights')
foreach ($st in $ast.EndBlock.Statements) {
    if ($st -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        Invoke-Expression $st.Extent.Text
    } elseif ($st -is [System.Management.Automation.Language.AssignmentStatementAst] -and $st.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $names -contains $st.Left.VariablePath.UserPath) {
        Invoke-Expression $st.Extent.Text
    }
}
$ErSettings = @((ConvertFrom-Json $ErSettingsJson).settings)
$ErPlatform = @{ Build = 26100; Ubr = 1; Role = 'member_server'; Client = $false; Core = $false; Edition = 'ServerStandard'; Unread = @() }
$ErOptions = @{}
$ErPolicy = @{ Products = @{ antivirus = @(); firewall = @() } }
$ErCannotTell = @()
$ErCache = @{}
$script:Reg = @{}
$script:Saved = ''
$script:Fail = @{}
$script:Lose = @{}

function Limit-ErText { param($Text, $Max) $t = [string]$Text; if ($t.Length -gt $Max) { return $t.Substring(0, $Max) } return $t }
function Get-ErRegistryValue {
    param([string]$Path, [string]$Name)
    $k = "$Path|$Name"
    if ($script:Reg.ContainsKey($k)) { return @{ Exists = $true; Data = $script:Reg[$k].Data; Kind = $script:Reg[$k].Kind; Error = '' } }
    return @{ Exists = $false; Data = $null; Kind = ''; Error = '' }
}
function Set-ErRegistryData {
    param([string]$Path, [string]$Name, [string]$Kind, $Data)
    if ($script:Fail.ContainsKey($Name)) { throw 'access denied' }
    if ($script:Lose.ContainsKey($Name)) { return }
    $script:Reg["$Path|$Name"] = @{ Data = $Data; Kind = $Kind }
}
function Remove-ErRegistryData { param([string]$Path, [string]$Name) $script:Reg.Remove("$Path|$Name") }
function Get-ErMissingKeys { param([string]$Path) return , @() }
function Remove-ErEmptyKeys { param($Keys) }
function Resolve-ErRegistryOwner { return $null }
function Resolve-ErSecurityOwner { return $null }
function Get-ErModuleGate { return $null }
function Save-ErManifest { param($Manifest) $script:Saved = ($Manifest | ConvertTo-Json -Depth 10) }
$script:Sec = @{ MinimumPasswordLength = '7'; LockoutBadCount = '0'; PasswordComplexity = '0' }
$script:Smb = @{ 'server|EnableSMB1Protocol' = $true; 'server|RequireSecuritySignature' = $false }
function Get-ErSecurityPolicy { return $script:Sec }
$script:Rights = @{ SeDenyNetworkLogonRight = @('S-1-5-9') }
$script:Logon = @{ AgentSids = @('S-1-5-18'); EnabledAdmins = @('S-1-5-21-1-2-3-500'); NonLocalAdmin = $false; AgentLocal = $false; IsDC = $false; DomainSid = ''; Read = $true }
function Get-ErUserRights { return $script:Rights }
function Get-ErLogonContext { return $script:Logon }
function Set-ErRightsValue { param([string]$Right, $Data) $script:Rights[$Right] = @(([string]$Data -split ',') | Where-Object { $_ }) }
function Set-ErSecurityValue { param([string]$Key, $Data) $script:Sec[$Key] = [string]$Data }
function Get-SmbServerConfiguration { [CmdletBinding()] param() return [pscustomobject]@{ EnableSMB1Protocol = $script:Smb['server|EnableSMB1Protocol']; RequireSecuritySignature = $script:Smb['server|RequireSecuritySignature']; EnableSecuritySignature = $true } }
function Set-ErSmbValue { param([string]$Side, [string]$Property, $Data) $script:Smb["$Side|$Property"] = [bool]$Data }
function Get-ErExposure { return @{ Read = $true; Exposed = $false; Accounts = @(); Addresses = @(); Bursts = @(); Since = $null; SinceReason = 'none' } }
# The stores beyond the registry: Defender's preferences and rules, the
# firewall's local store and its rules, features, a restart that is pending
# and Remote Desktop's value are tables here.
$script:Mp = @{ PUAProtection = [byte]2; DisableRealtimeMonitoring = $false; MAPSReporting = [byte]2 }
$script:Asr = @{}
$script:Fw = @{ 'Public|Enabled' = 'False' }
$script:FwRules = @()
$script:FwCleared = @()
$script:Feat = @{ 'Telnet-Client' = $true; 'TFTP-Client' = $false }
$script:Pending = $false
$script:NeedsRestart = $false
function Get-ErMpPreference {
    return [pscustomobject]@{
        PUAProtection = $script:Mp.PUAProtection; DisableRealtimeMonitoring = $script:Mp.DisableRealtimeMonitoring; MAPSReporting = $script:Mp.MAPSReporting
        AttackSurfaceReductionRules_Ids = @($script:Asr.Keys); AttackSurfaceReductionRules_Actions = @($script:Asr.Keys | ForEach-Object { $script:Asr[$_] })
        AttackSurfaceReductionOnlyExclusions = @()
    }
}
function Get-ErMpStatus { return @{ Status = [pscustomobject]@{ AMRunningMode = 'Normal'; IsTamperProtected = $true; RealTimeProtectionEnabled = $true }; Error = '' } }
function Set-ErMpValue { param([string]$Property, $Data) $script:Mp[$Property] = $(if (@('True', 'False') -contains [string]$Data) { [string]$Data -eq 'True' } else { [byte]$Data }) }
function Set-ErAsrValue { param([string]$Rule, $Data) $script:Asr[$Rule] = [int]$Data }
function Remove-ErAsrRule { param([string]$Rule) $script:Asr.Remove($Rule) }
function Get-NetFirewallProfile {
    [CmdletBinding()] param($PolicyStore)
    foreach ($n in 'Domain', 'Private', 'Public') {
        $o = [ordered]@{ Name = $n }
        foreach ($p in 'Enabled', 'DefaultInboundAction', 'LogBlocked', 'LogMaxSizeKilobytes') {
            $o[$p] = $(if ($script:Fw.ContainsKey("$n|$p")) { $script:Fw["$n|$p"] } else { 'NotConfigured' })
        }
        [pscustomobject]$o
    }
}
function Read-ErFirewall {
    param($Rec)
    $k = "$($Rec.profile)|$($Rec.property)"
    if ($script:Fw.ContainsKey($k)) { return @{ Exists = $true; Data = [string]$script:Fw[$k]; Kind = 'Firewall'; Error = '' } }
    return @{ Exists = $false; Data = $null; Kind = ''; Error = '' }
}
function Set-ErFirewallValue { param([string]$FwProfile, [string]$Property, $Data) $script:Fw["$FwProfile|$Property"] = [string]$Data }
function Clear-ErFirewallValue { param([string]$FwProfile, [string]$Property) $script:Fw.Remove("$FwProfile|$Property"); $script:FwCleared += "$FwProfile|$Property" }
function Get-ErRuleSpecs {
    param([string]$FwProfile, [string[]]$Harvested = @())
    $s = @(@{ name = "r1-$FwProfile"; protocol = 'TCP'; port = 3389 }, @{ name = "r2-$FwProfile"; protocol = 'ICMPv4'; port = 8 })
    foreach ($h in $Harvested) { $s += @{ name = "h-$FwProfile-$h"; protocol = 'TCP'; port = 1 } }
    return $s
}
function Add-ErRule { param([string]$FwProfile, $Spec) $script:FwRules += $Spec.name }
function Remove-ErRules { param($Rec) foreach ($n in @($Rec.rules)) { if ($n) { $script:FwRules = @($script:FwRules | Where-Object { $_ -ne $n }) } } }
function Get-ErFeatures { return $script:Feat }
function Set-ErFeatureValue { param([string]$Name, $Data) $script:Feat[$Name] = ([string]$Data -eq 'True'); if ($script:NeedsRestart) { $script:ErRestartNeeded = $true } }
function Test-ErRestartPending { return $script:Pending }
$script:Uncovered = @()
function Get-ErUncoveredFolders { return @($script:Uncovered) }
function Test-ErRdpSetting {
    param($Def, $Module, [string]$WmiName, [string]$RegName, [string]$Want)
    $v = Get-ErRegistryValue $ErRdpKey $RegName
    $shown = $(if ($v.Exists) { [string]$v.Data } else { 'not set' })
    return New-ErSetting $Def $(if ($v.Exists -and [int]$v.Data -ge 3) { 'in_place' } else { 'not_in_place' }) $shown '>= 3'
}
function Set-ErRdpValue { param([string]$Name, $Data) $script:Reg["$ErRdpKey|$Name"] = @{ Data = [uint32]$Data; Kind = 'DWord' } }
# The harvest's task, LSA's audit mode, the agents' files and what Defender
# reports of per-rule exclusions are tables here.
$script:Harv = @{ registered = $false }
$script:LsaAudit = $true
$script:AgentFiles = @()
$script:MergeOff = $false
$script:ExActive = $true
$script:Stale = @()
function Register-ErHarvest { param($Harvest) $script:Harv.registered = $true }
function Unregister-ErHarvest { $script:Harv.registered = $false }
function Get-ErLsaAuditMode { return $script:LsaAudit }
function Get-ErAgentFiles { return @($script:AgentFiles) }
function Test-ErLocalMergeOff { return $script:MergeOff }
function Test-ErRuleExclusionsActive { param($Rule, $Files) return $script:ExActive }
function Get-ErStaleAgents { param($Files, $After) return @($script:Stale) }
function Get-Service { [CmdletBinding()] param($Name) return [pscustomobject]@{ Name = 'EasyRMMAgent' } }
function Show { param($Name, $Value) "${Name}: $Value" }
function Get-Reg { param($Name) $m = $script:Reg.Keys | Where-Object { $_ -like "*|$Name" }; if ($m) { return [string]$script:Reg[$m].Data } return 'absent' }
function Get-Setting { param($Module, $Id) return @($Module.settings | Where-Object { $_.id -eq $Id })[0] }

$now = '2026-11-26T10:00:00Z'
$changed = New-Object System.Collections.ArrayList

# 1. Apply autoplay on a computer that has NoAutorun = 0 already.
$script:Reg['HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer|NoAutorun'] = @{ Data = [uint32]0; Kind = 'DWord' }
$man = New-ErManifest
$m = Invoke-ErApply 'autoplay' @() $man $now $changed
Show 'apply1 outcome' $m.outcome
Show 'apply1 state' $m.state
Show 'apply1 changed' ($changed -join ',')
Show 'apply1 NoAutorun' (Get-Reg 'NoAutorun')
Show 'apply1 NoDriveTypeAutoRun' (Get-Reg 'NoDriveTypeAutoRun')
Show 'apply1 setting outcome' (Get-Setting $m 'autoplay-autorun').outcome
Show 'apply1 before' (Get-Setting $m 'autoplay-autorun').before
Show 'apply1 recorded' $m.recorded
Show 'manifest done' ($man.modules['autoplay'].done -eq $now)

# 2. Apply again changes nothing.
$changed2 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'autoplay' @() $man $now $changed2
Show 'apply2 outcome' $m.outcome
Show 'apply2 changed' $changed2.Count

# 3. The manifest as it was saved, read back; undo returns the originals.
$man2 = ConvertTo-ErPlain (ConvertFrom-Json $script:Saved)
$m = Invoke-ErUndo 'autoplay' @() $man2 $now
Show 'undo1 outcome' $m.outcome
Show 'undo1 NoAutorun' (Get-Reg 'NoAutorun')
Show 'undo1 NoDriveTypeAutoRun' (Get-Reg 'NoDriveTypeAutoRun')
Show 'undo1 NoAutoplayfornonVolume' (Get-Reg 'NoAutoplayfornonVolume')
Show 'undo1 record left' $man2.modules.Count

# 4. Undo with nothing recorded.
$m = Invoke-ErUndo 'autoplay' @() $man2 $now
Show 'undo2 outcome' $m.outcome

# 5. A value changed after apply is left.
$man = New-ErManifest
$changed3 = New-Object System.Collections.ArrayList
[void](Invoke-ErApply 'autoplay' @() $man $now $changed3)
$script:Reg['HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer|NoAutorun'] = @{ Data = [uint32]7; Kind = 'DWord' }
$m = Invoke-ErUndo 'autoplay' @() $man $now
Show 'undo3 outcome' $m.outcome
Show 'undo3 NoAutorun' (Get-Reg 'NoAutorun')
Show 'undo3 NoDriveTypeAutoRun' (Get-Reg 'NoDriveTypeAutoRun')
Show 'undo3 left' (Get-Setting $m 'autoplay-autorun').outcome

# 6. A write that fails is reported and the others go on.
$script:Reg.Clear()
$script:Fail['NoAutorun'] = $true
$man = New-ErManifest
$changed4 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'autoplay' @() $man $now $changed4
Show 'fail outcome' $m.outcome
Show 'fail setting' (Get-Setting $m 'autoplay-autorun').outcome
Show 'fail other' (Get-Setting $m 'autoplay-all-drives').outcome
Show 'fail changed' ($changed4 -join ',')
Show 'fail NoAutorun' (Get-Reg 'NoAutorun')
$script:Fail.Clear()

# 7. A value that reads back wrong is put back.
$script:Reg.Clear()
$script:Lose['NoAutorun'] = $true
$script:Lose['NoDriveTypeAutoRun'] = $true
$script:Lose['NoAutoplayfornonVolume'] = $true
$man = New-ErManifest
$changed5 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'autoplay' @() $man $now $changed5
Show 'readback outcome' $m.outcome
Show 'readback record' $man.modules.ContainsKey('autoplay')
$script:Lose.Clear()

# 8. One setting by id: only it is written and put back.
$script:Reg.Clear()
$man = New-ErManifest
$changed6 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'autoplay' @('autoplay-autorun') $man $now $changed6
Show 'one changed' ($changed6 -join ',')
Show 'one NoDriveTypeAutoRun' (Get-Reg 'NoDriveTypeAutoRun')
$m = Invoke-ErUndo 'autoplay' @('autoplay-autorun') $man $now
Show 'one undo' $m.outcome
Show 'one NoAutorun' (Get-Reg 'NoAutorun')

# 9. A setting that only reports (LSA protection waits for the harvest) is skipped, with why.
$script:Reg.Clear()
$man = New-ErManifest
$changed7 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') $man $now $changed7
Show 'kind outcome' $m.outcome

# 10. A module that only reports.
$m = Invoke-ErApply 'bitlocker' @() (New-ErManifest) $now $changed7
Show 'report outcome' $m.outcome

# 11. A bit mask keeps the bits already set.
$script:Reg.Clear()
$script:Reg['HKLM\SYSTEM\CurrentControlSet\Control\Lsa\MSV1_0|NTLMMinClientSec'] = @{ Data = [uint32]1; Kind = 'DWord' }
$man = New-ErManifest
$changed8 = New-Object System.Collections.ArrayList
[void](Invoke-ErApply 'ntlm' @('ntlm-client-session') $man $now $changed8)
Show 'bits value' (Get-Reg 'NTLMMinClientSec')

# 12. An owner the reader cannot read: undo leaves the value.
$script:Reg.Clear()
$man = New-ErManifest
$changed9 = New-Object System.Collections.ArrayList
[void](Invoke-ErApply 'autoplay' @() $man $now $changed9)
$ErCannotTell = @('mdm')
$m = Invoke-ErUndo 'autoplay' @() $man $now
Show 'cannot outcome' $m.outcome
Show 'cannot NoAutorun' (Get-Reg 'NoAutorun')

# 13. Security policy values: written through secedit, read back, put back.
$script:Reg.Clear(); $ErCannotTell = @()
$man = New-ErManifest
$c10 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'accounts' @('accounts-min-length', 'accounts-complexity', 'accounts-lockout-threshold') $man $now $c10
Show 'sec outcome' $m.outcome
Show 'sec changed' ($c10 -join ',')
Show 'sec length' $script:Sec['MinimumPasswordLength']
Show 'sec lockout' $script:Sec['LockoutBadCount']
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$m = Invoke-ErUndo 'accounts' @() $man2 $now
Show 'sec undo' $m.outcome
Show 'sec length undone' $script:Sec['MinimumPasswordLength']
Show 'sec lockout undone' $script:Sec['LockoutBadCount']

# 13b. Guards: deny-logon rights and disabling the built-in Administrator.
$script:Reg.Clear(); $ErCannotTell = @()
$script:Sec['EnableAdminAccount'] = '1'
$man = New-ErManifest
$c = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'accounts' @('accounts-deny-network', 'accounts-deny-interactive', 'accounts-admin-disabled') $man $now $c
Show 'guard outcome' $m.outcome
Show 'guard changed' ($c -join ',')
Show 'guard network' ((@($m.settings | Where-Object { $_.id -eq 'accounts-deny-network' })[0]).note)
Show 'guard admin' ((@($m.settings | Where-Object { $_.id -eq 'accounts-admin-disabled' })[0]).note)
Show 'guard interactive' ($script:Rights['SeDenyInteractiveLogonRight'] -join ',')
Show 'guard admin value' $script:Sec['EnableAdminAccount']
$script:Logon.EnabledAdmins = @('S-1-5-21-1-2-3-500', 'S-1-5-21-1-2-3-1001')
$script:Logon.NonLocalAdmin = $true
$man = New-ErManifest
$c = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'accounts' @('accounts-deny-network', 'accounts-admin-disabled') $man $now $c
Show 'other admin changed' ($c -join ',')
Show 'other admin network' ($script:Rights['SeDenyNetworkLogonRight'] -join ',')
Show 'other admin value' $script:Sec['EnableAdminAccount']
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$m = Invoke-ErUndo 'accounts' @() $man2 $now
Show 'other admin undo' $m.outcome
Show 'other admin network undone' ($script:Rights['SeDenyNetworkLogonRight'] -join ',')
Show 'other admin value undone' $script:Sec['EnableAdminAccount']
$script:Logon.EnabledAdmins = @('S-1-5-21-1-2-3-500')
$script:Logon.NonLocalAdmin = $false
$ErOptions = @{ 'deny-logon-risk' = $true; 'last-admin-risk' = $true }
$man = New-ErManifest
$c = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'accounts' @('accounts-deny-network', 'accounts-admin-disabled') $man $now $c
Show 'lifted changed' ($c -join ',')
Show 'lifted admin value' $script:Sec['EnableAdminAccount']
$ErOptions = @{}
$script:Sec.Remove('EnableAdminAccount')

# 13c. Renaming: always allowed, with the new name given; without it nothing is written; undo puts the old name back.
$script:Sec['NewAdministratorName'] = 'Administrator'
$man = New-ErManifest
$c = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'accounts' @('accounts-rename-admin') $man $now $c
Show 'rename no name' ((@($m.settings | Where-Object { $_.id -eq 'accounts-rename-admin' })[0]).note)
$ErOptions = @{ 'rename-admin' = 'localadm1' }
$c = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'accounts' @('accounts-rename-admin') $man $now $c
Show 'rename outcome' $m.outcome
Show 'rename value' $script:Sec['NewAdministratorName']
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$ErOptions = @{}
$m = Invoke-ErUndo 'accounts' @() $man2 $now
Show 'rename undone' $script:Sec['NewAdministratorName']
$script:Sec.Remove('NewAdministratorName')

# 14. SMB's configuration, and Schannel and WinRM as registry values.
$man = New-ErManifest
$c11 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'smb' @('smb-server-smb1') $man $now $c11
Show 'smb outcome' $m.outcome
Show 'smb value' $script:Smb['server|EnableSMB1Protocol']
$m = Invoke-ErUndo 'smb' @() $man $now
Show 'smb undo' $m.outcome
Show 'smb undone' $script:Smb['server|EnableSMB1Protocol']
$script:Reg.Clear()
$ErPlatform.Build = 20348
$man = New-ErManifest
$c12 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'tls' @('tls-tls10-server') $man $now $c12
Show 'tls outcome' $m.outcome
Show 'tls restart' $m.restart
Show 'tls value' (Get-Reg 'Enabled')
$m = Invoke-ErUndo 'tls' @() $man $now
Show 'tls undone' (Get-Reg 'Enabled')

# 15. An owner may set it again: restored with a note; Group Policy preferences leave it.
$script:Reg.Clear()
$man = New-ErManifest
$c13 = New-Object System.Collections.ArrayList
[void](Invoke-ErApply 'autoplay' @('autoplay-autorun') $man $now $c13)
$ErCannotTell = @('dsc')
$m = Invoke-ErUndo 'autoplay' @() $man $now
Show 'dsc outcome' $m.outcome
Show 'dsc note' (Get-Setting $m 'autoplay-autorun').note
$man = New-ErManifest
[void](Invoke-ErApply 'autoplay' @('autoplay-autorun') $man $now $c13)
$ErCannotTell = @('group_policy_preferences')
$m = Invoke-ErUndo 'autoplay' @() $man $now
Show 'prefs outcome' $m.outcome
$ErCannotTell = @('group_policy_record_off')
$m = Invoke-ErUndo 'autoplay' @() $man $now
Show 'record-off policy key' $m.outcome

# 16. Defender: a preference is made stronger and put back; a weaker value is never written.
$ErPlatform.Client = $true; $ErPlatform.Build = 26100; $ErPlatform.Role = 'workstation'
$script:Reg.Clear(); $ErCannotTell = @()
$man = New-ErManifest
$c16 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'defender' @('defender-pua') $man $now $c16
Show 'defender outcome' $m.outcome
Show 'defender pua' $script:Mp.PUAProtection
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$m = Invoke-ErUndo 'defender' @() $man2 $now
Show 'defender undo' $m.outcome
Show 'defender pua undone' $script:Mp.PUAProtection
$rec = @{ store = 'mp'; property = 'PUAProtection' }
Show 'weaker refused' ((Get-ErApplyRefusal $null $rec @{ Exists = $true; Data = '1' } 2) -ne '')
Show 'stronger written' ((Get-ErApplyRefusal $null $rec @{ Exists = $true; Data = '2' } 1) -eq '')
Show 'protection off refused' ((Get-ErApplyRefusal $null @{ store = 'mp'; property = 'DisableRealtimeMonitoring' } @{ Exists = $true; Data = 'False' } 'True') -ne '')

# 17. Attack surface reduction: a rule is added alone and removed, or put back to the mode it had.
$script:Asr['9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2'] = 2
$man = New-ErManifest
$c17 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'asr' @('asr-office-child', 'asr-lsass') $man $now $c17
Show 'asr outcome' $m.outcome
Show 'asr changed' ($c17 -join ',')
Show 'asr office-child' $script:Asr['d4f940ab-401b-4efc-aadc-ad5f3c50688a']
Show 'asr lsass' $script:Asr['9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2']
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$m = Invoke-ErUndo 'asr' @() $man2 $now
Show 'asr undo' $m.outcome
Show 'asr office-child undone' $script:Asr.ContainsKey('d4f940ab-401b-4efc-aadc-ad5f3c50688a')
Show 'asr lsass undone' $script:Asr['9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2']
$script:Asr.Clear()
$ErOptions = @{ 'asr-block' = @('01443614-cd74-433a-b99e-2ecdc07bfc25') }
$m = Invoke-ErApply 'asr' @('asr-prevalence') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'asr reputation block' (Get-Setting $m 'asr-prevalence').outcome
Show 'asr reputation rule' $script:Asr.ContainsKey('01443614-cd74-433a-b99e-2ecdc07bfc25')
$ErOptions = @{}
$script:Uncovered = @('C:\\Program Files\\EasyRMM\\Agent')
$m = Invoke-ErApply 'asr' @('asr-lsass') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'asr block without exclusions' (Get-Setting $m 'asr-lsass').outcome
Show 'asr block rule' $script:Asr.ContainsKey('9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2')
$script:Uncovered = @()

# 18. The firewall: logging is written and put back as not configured; a profile turned on first allows what listens.
$man = New-ErManifest
$c18 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'firewall' @('firewall-public-enabled', 'firewall-public-log-dropped') $man $now $c18
Show 'firewall outcome' $m.outcome
Show 'firewall changed' ($c18 -join ',')
Show 'firewall public enabled' $script:Fw['Public|Enabled']
Show 'firewall log dropped' $script:Fw['Public|LogBlocked']
Show 'firewall rules' ($script:FwRules -join ',')
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$m = Invoke-ErUndo 'firewall' @() $man2 $now
Show 'firewall undo' $m.outcome
Show 'firewall public enabled undone' $script:Fw['Public|Enabled']
Show 'firewall log dropped undone' $script:Fw.ContainsKey('Public|LogBlocked')
Show 'firewall cleared' ($script:FwCleared -join ',')
Show 'firewall rules left' $script:FwRules.Count
$ErPlatform.Client = $false
$script:Fw['Public|Enabled'] = 'False'
$m = Invoke-ErApply 'firewall' @('firewall-public-enabled') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'firewall server profile' (Get-Setting $m 'firewall-public-enabled').outcome
$ErPlatform.Client = $true

# 19. A feature is removed, then added back; a pending restart refuses the removal; a restart is reported.
$ErPlatform.Client = $false
$script:NeedsRestart = $true
$man = New-ErManifest
$c19 = New-Object System.Collections.ArrayList
$script:Pending = $true
$m = Invoke-ErApply 'features' @('features-telnet') $man $now $c19
Show 'feature pending' (Get-Setting $m 'features-telnet').outcome
Show 'feature still there' $script:Feat['Telnet-Client']
$script:Pending = $false
$m = Invoke-ErApply 'features' @('features-telnet') $man $now $c19
Show 'feature outcome' $m.outcome
Show 'feature restart' $m.restart
Show 'feature removed' $script:Feat['Telnet-Client']
$man2 = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$script:Pending = $true
$m = Invoke-ErUndo 'features' @() $man2 $now
Show 'feature undo' $m.outcome
Show 'feature added back' $script:Feat['Telnet-Client']
$script:Pending = $false
$script:NeedsRestart = $false
$ErPlatform.Client = $true

# 20. Remote Desktop: the encryption level is raised and put back.
$script:Reg.Clear()
$script:Reg["$ErRdpKey|MinEncryptionLevel"] = @{ Data = [uint32]2; Kind = 'DWord' }
$man = New-ErManifest
$c20 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'rdp' @('rdp-encryption') $man $now $c20
Show 'rdp outcome' $m.outcome
Show 'rdp level' (Get-Reg 'MinEncryptionLevel')
$m = Invoke-ErUndo 'rdp' @() $man $now
Show 'rdp undo' $m.outcome
Show 'rdp level undone' (Get-Reg 'MinEncryptionLevel')

# 21. Defender for Endpoint may write what Defender, attack surface reduction and the firewall hold: undo leaves it.
$script:Mp.PUAProtection = [byte]2
$man = New-ErManifest
[void](Invoke-ErApply 'defender' @('defender-pua') $man $now (New-Object System.Collections.ArrayList))
$ErCannotTell = @('defender_for_endpoint')
$m = Invoke-ErUndo 'defender' @() $man $now
Show 'mde outcome' $m.outcome
Show 'mde pua' $script:Mp.PUAProtection
$ErCannotTell = @()

# 22. A server profile that is off: without firewall-server it is left; with it, step one turns the profile on
# with inbound allowed, logging on and the harvest started; step two waits for the harvest, then blocks.
$script:Reg.Clear(); $ErCannotTell = @()
$ErPlatform.Client = $false; $ErPlatform.Build = 26100; $ErPlatform.Role = 'member_server'
$script:Fw.Clear(); $script:Fw['Public|Enabled'] = 'False'; $script:FwRules = @(); $script:FwCleared = @()
$ErOptions = @{}
$man = New-ErManifest
$m = Invoke-ErApply 'firewall' @('firewall-public-enabled') $man $now (New-Object System.Collections.ArrayList)
Show 'two-step no option' (Get-Setting $m 'firewall-public-enabled').outcome
$ErOptions = @{ 'firewall-server' = $true }
$c22 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'firewall' @('firewall-public-enabled', 'firewall-public-inbound') $man $now $c22
Show 'step1 outcome' $m.outcome
Show 'step1 changed' ($c22 -join ',')
Show 'step1 inbound' (Get-Setting $m 'firewall-public-inbound').outcome
Show 'step1 enabled' $script:Fw['Public|Enabled']
Show 'step1 log allowed' $script:Fw['Public|LogAllowed']
Show 'step1 log size' $script:Fw['Public|LogMaxSizeKilobytes']
Show 'step1 default inbound' $script:Fw['Public|DefaultInboundAction']
Show 'step1 rules' $script:FwRules.Count
Show 'step1 harvest' (@($man.harvest.serves) -join ',')
Show 'step1 task' $script:Harv.registered
Show 'step1 records' (@($man.modules['firewall'].settings.Keys | Sort-Object) -join ',')
$man = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$c22 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'firewall' @('firewall-public-enabled', 'firewall-public-inbound') $man $now $c22
Show 'step2 early' (Get-Setting $m 'firewall-public-inbound').outcome
Show 'step2 early note' ((Get-Setting $m 'firewall-public-inbound').note.Substring(0, 66))
$man.harvest.fw = @{ Public = @{ coverageFrom = (Format-ErUtc (Get-Date).AddDays(-15)); ports = @{ 'TCP|8080' = $true }; gaps = @() } }
$m = Invoke-ErApply 'firewall' @('firewall-public-enabled', 'firewall-public-inbound') $man $now $c22
Show 'step2 outcome' $m.outcome
Show 'step2 inbound' (Get-Setting $m 'firewall-public-inbound').outcome
Show 'step2 default inbound' $script:Fw['Public|DefaultInboundAction']
Show 'step2 rules' ($script:FwRules -join ',')
Show 'step2 harvest left' $man.ContainsKey('harvest')
Show 'step2 task' $script:Harv.registered
$m = Invoke-ErUndo 'firewall' @() $man $now
Show 'step undo' $m.outcome
Show 'step undo enabled' $script:Fw['Public|Enabled']
Show 'step undo configured' (($script:Fw.Keys | Where-Object { $_ -ne 'Public|Enabled' }) -join ',')
Show 'step undo rules' $script:FwRules.Count
Show 'step undo records' $man.modules.Count

# 22b. ports-checked goes on before the harvest has covered its days; an undo in between ends the harvest.
$script:Fw.Clear(); $script:Fw['Public|Enabled'] = 'False'
$man = New-ErManifest
$ErOptions = @{ 'firewall-server' = $true }
[void](Invoke-ErApply 'firewall' @('firewall-public-enabled') $man $now (New-Object System.Collections.ArrayList))
$ErOptions = @{ 'firewall-server' = $true; 'ports-checked' = $true }
$m = Invoke-ErApply 'firewall' @('firewall-public-inbound') $man $now (New-Object System.Collections.ArrayList)
Show 'ports-checked inbound' (Get-Setting $m 'firewall-public-inbound').outcome
Show 'ports-checked default inbound' $script:Fw['Public|DefaultInboundAction']
$man = New-ErManifest
$script:Fw.Clear(); $script:Fw['Public|Enabled'] = 'False'
$ErOptions = @{ 'firewall-server' = $true }
[void](Invoke-ErApply 'firewall' @('firewall-public-enabled') $man $now (New-Object System.Collections.ArrayList))
$m = Invoke-ErUndo 'firewall' @('firewall-public-enabled') $man $now
Show 'undo ends harvest' ($man.ContainsKey('harvest') -or $script:Harv.registered)
$ErOptions = @{}

# 23. LSA protection waits for the harvest: the first apply starts it (and audit mode), then it judges.
$ErPlatform.Client = $true; $ErPlatform.Build = 26200; $ErPlatform.Role = 'workstation'
$script:Reg.Clear(); $script:LsaAudit = $false
$man = New-ErManifest
$c23 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') $man $now $c23
$lsa = Get-Setting $m 'lsa-protection-value'
Show 'lsa1 outcome' $lsa.outcome
Show 'lsa1 note' $lsa.note.Substring(0, 32)
Show 'lsa1 restart' $m.restart
Show 'lsa1 audit level' (Get-Reg 'AuditLevel')
Show 'lsa1 RunAsPPL' (Get-Reg 'RunAsPPL')
Show 'lsa1 harvest' (@($man.harvest.serves) -join ',')
Show 'lsa1 task' $script:Harv.registered
Show 'lsa1 audit set' ($null -ne $man.harvest.lsa.auditSetAt)
$man = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$script:LsaAudit = $true
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') $man $now (New-Object System.Collections.ArrayList)
Show 'lsa2 note' ((Get-Setting $m 'lsa-protection-value').note)
$man.harvest.lsa = @{ coverageFrom = (Format-ErUtc (Get-Date).AddDays(-8)); plugins = @{ '3065 \Device\HarddiskVolume3\x\plug.dll' = 't' }; gaps = @() }
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') $man $now (New-Object System.Collections.ArrayList)
Show 'lsa3 note' ((Get-Setting $m 'lsa-protection-value').note.Substring(0, 60))
$man.harvest.lsa.plugins = @{}
$c23 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') $man $now $c23
Show 'lsa4 outcome' $m.outcome
Show 'lsa4 changed' ($c23 -join ',')
Show 'lsa4 RunAsPPL' (Get-Reg 'RunAsPPL')
Show 'lsa4 restart' $m.restart
Show 'lsa4 harvest left' $man.ContainsKey('harvest')
Show 'lsa4 task' $script:Harv.registered
Show 'lsa4 records' (@($man.modules['lsa-protection'].settings.Keys | Sort-Object) -join ',')
$m = Invoke-ErUndo 'lsa-protection' @() $man $now
Show 'lsa undo' $m.outcome
Show 'lsa undo RunAsPPL' (Get-Reg 'RunAsPPL')
Show 'lsa undo AuditLevel' (Get-Reg 'AuditLevel')
Show 'lsa undo restart' $m.restart
Show 'lsa undo records' $man.modules.Count
$ErOptions = @{ 'lsa-uefi-lock' = $true }
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'lsa uefi' (Get-Setting $m 'lsa-protection-value').outcome
$ErOptions = @{}
$ErPlatform.Client = $false
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'lsa server' (Get-Setting $m 'lsa-protection-value').note.Substring(0, 60)
$ErPlatform.Client = $true
$script:Reg['HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy|VerifiedAndReputablePolicyState'] = @{ Data = [uint32]1; Kind = 'DWord' }
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'lsa smart app control' (Get-Setting $m 'lsa-protection-value').note.Substring(0, 36)
$ErOptions = @{ 'lsa-unaudited' = $true }
$m = Invoke-ErApply 'lsa-protection' @('lsa-protection-value') (New-ErManifest) $now (New-Object System.Collections.ArrayList)
Show 'lsa unaudited' (Get-Setting $m 'lsa-protection-value').outcome
$ErOptions = @{}
$script:Reg.Clear()

# 24. The reputation rules block only after per-rule exclusions for the agents are in place and every agent
# started after them.
$script:Asr.Clear(); $ErOptions = @{ 'asr-block' = @('01443614-cd74-433a-b99e-2ecdc07bfc25') }
$script:AgentFiles = @('C:\Program Files\EasyRMM\Agent\easyrmm-agent.exe', 'C:\Program Files\EasyRMM\MeshAgent\meshagent.exe')
$script:Stale = @('meshagent.exe')
$rule = '01443614-cd74-433a-b99e-2ecdc07bfc25'
$script:ExActive = $false
$man = New-ErManifest
$m = Invoke-ErApply 'asr' @('asr-prevalence') $man $now (New-Object System.Collections.ArrayList)
Show 'excl not honoured' (Get-Setting $m 'asr-prevalence').outcome
Show 'excl not honoured value' (Get-Reg $rule)
$script:ExActive = $true
$script:MergeOff = $true
$m = Invoke-ErApply 'asr' @('asr-prevalence') $man $now (New-Object System.Collections.ArrayList)
Show 'excl merge off' (Get-Setting $m 'asr-prevalence').note.Substring(0, 40)
$script:MergeOff = $false
$c24 = New-Object System.Collections.ArrayList
$m = Invoke-ErApply 'asr' @('asr-prevalence') $man $now $c24
Show 'excl step1' (Get-Setting $m 'asr-prevalence').outcome
Show 'excl changed' ($c24 -join ',')
Show 'excl value' (Get-Reg $rule)
Show 'excl enabled' (Get-Reg 'ExploitGuard_ASR_ASROnlyPerRuleExclusions')
Show 'excl rule' $script:Asr.ContainsKey($rule)
Show 'excl records' (@($man.modules['asr'].settings.Keys | Sort-Object) -join ',')
$man = ConvertTo-ErPlain (ConvertFrom-Json (ConvertTo-Json $man -Depth 10))
$m = Invoke-ErApply 'asr' @('asr-prevalence') $man $now (New-Object System.Collections.ArrayList)
Show 'excl stale' ((Get-Setting $m 'asr-prevalence').note.Substring(0, 52))
$script:Stale = @()
$m = Invoke-ErApply 'asr' @('asr-prevalence') $man $now (New-Object System.Collections.ArrayList)
Show 'excl step2' (Get-Setting $m 'asr-prevalence').outcome
Show 'excl rule blocks' $script:Asr[$rule]
$m = Invoke-ErUndo 'asr' @() $man $now
Show 'excl undo' $m.outcome
Show 'excl undone value' (Get-Reg $rule)
Show 'excl undone enabled' (Get-Reg 'ExploitGuard_ASR_ASROnlyPerRuleExclusions')
Show 'excl undone rule' $script:Asr.ContainsKey($rule)
$ErOptions = @{}
$script:AgentFiles = @()

# 25. The harvest run: LSA's audit events with their continuity across runs and starts.
$t0 = [datetime]::Parse('2026-12-01T00:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
$script:Boot = $t0
$script:Ci = @{ Read = $true; Enabled = $true; NewestId = '100'; NewestTime = $t0.AddSeconds(5); OldestTime = $t0.AddSeconds(3); Error = '' }
$script:CiKnown = $true
$script:Plugins = @()
function Get-ErBootTime { return $script:Boot }
function Get-ErCiLogInfo { return $script:Ci }
function Test-ErCiRecord { param([string]$Id, [string]$Time) return $script:CiKnown }
function Get-ErCiPlugins { param([datetime]$Since) return @{ Read = $true; Values = @($script:Plugins); Error = '' } }
$man = New-ErManifest
$script:ErManifest = $man
$script:LsaAudit = $true
Start-ErHarvest 'lsa'
$hv = $man.harvest
$hv.startedAt = Format-ErUtc $t0
Set-ErHarvestEnd $hv $t0
Show 'run1' (Invoke-ErHarvestRun $man $t0.AddHours(1))
Show 'run1 since' $hv.lsa.coverageFrom
Show 'run1 wait' $hv.lsa.waitForBoot
$st = Get-ErHarvestStatus $man 'lsa' $t0.AddDays(3)
Show 'run1 status' "$($st.state) $($st.days) of $($st.needDays)"
$script:Plugins = @('3066 \Device\HarddiskVolume3\Windows\x.dll')
$script:Ci.NewestId = '120'
Show 'run2' (Invoke-ErHarvestRun $man $t0.AddHours(2))
Show 'run2 plugins' (@($hv.lsa.plugins.Keys) -join ',')
$script:Plugins = @()
$script:CiKnown = $false
[void](Invoke-ErHarvestRun $man $t0.AddHours(3))
$st = Get-ErHarvestStatus $man 'lsa' $t0.AddDays(5)
Show 'gap status' "$($st.state) $($st.days)"
Show 'gap text' $st.gaps[0]
$script:CiKnown = $true
$script:Boot = $t0.AddDays(2)
$script:Ci.OldestTime = $t0.AddDays(2).AddSeconds(1)
[void](Invoke-ErHarvestRun $man $t0.AddDays(2).AddHours(1))
$st = Get-ErHarvestStatus $man 'lsa' $t0.AddDays(4)
Show 'restart status' "$($st.state) $($st.days) $($hv.lsa.coverageFrom)"
$script:Boot = $t0.AddDays(3)
$script:LsaAudit = $false
[void](Invoke-ErHarvestRun $man $t0.AddDays(3).AddHours(1))
$st = Get-ErHarvestStatus $man 'lsa' $t0.AddDays(4)
Show 'audit off status' "$($st.state) $($st.days)"
Show 'audit off gap' $st.gaps[-1]
$script:LsaAudit = $true
$script:Boot = $t0.AddDays(4)
[void](Invoke-ErHarvestRun $man $t0.AddDays(4).AddHours(1))
$st = Get-ErHarvestStatus $man 'lsa' $t0.AddDays(12)
Show 'ready status' "$($st.state) $($st.days) of $($st.needDays)"
Show 'end date' $hv.endsAt
Show 'run past end' (Invoke-ErHarvestRun $man $t0.AddDays(60))
Show 'ended' "$($hv.ended) $($script:Harv.registered)"
Stop-ErHarvest 'lsa'
Show 'stopped' "$($man.ContainsKey('harvest')) $($script:Harv.registered)"

# 26. The harvest run: the firewall's log, read only in complete lines, across a rotation, a gap and logging off.
$dir = Join-Path ([IO.Path]::GetTempPath()) ('er-harvest-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
$log = Join-Path $dir 'pfirewall.log'
$script:FwInfo = @{ Read = $true; LogAllowed = $true; File = $log; Error = '' }
function Get-ErFirewallLogInfo { param([string]$FwProfile) return $script:FwInfo }
function New-LogLine { param($Proto, $Port, $Flags = '-', $Action = 'ALLOW', $Path = 'RECEIVE') return "2026-12-03 10:00:00 $Action $Proto 10.0.0.5 10.0.0.9 50000 $Port 0 $Flags 0 0 0 - - - $Path 4" }
function Write-Log {
    param($File, [string[]]$Lines, [switch]$Append, [switch]$NoEnd)
    $text = ($Lines -join "`r`n") + $(if ($NoEnd) { '' } else { "`r`n" })
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($text)
    if ($Append) { $fs = [IO.File]::Open($File, 'Append'); $fs.Write($bytes, 0, $bytes.Length); $fs.Dispose() } else { [IO.File]::WriteAllBytes($File, $bytes) }
}
$man = New-ErManifest
$script:ErManifest = $man
Start-ErHarvest 'fw:Public'
$hv = $man.harvest
$hv.startedAt = Format-ErUtc $t0
$pre = '#Version: 1.5', '#Software: Microsoft Windows Firewall', '#Time Format: Local', '#Fields: date time action protocol src-ip dst-ip src-port dst-port size tcpflags tcpsyn tcpack tcpwin icmptype icmpcode info path'
# Windows leaves a run of NUL bytes before the first line.
$pad = [string][char]0 * 30
Write-Log $log (@($pre) + @('') + @(($pad + (New-LogLine TCP 443)), (New-LogLine TCP 50001), (New-LogLine UDP 5353), (New-LogLine UDP 55555), '2026-12-03 10:00:00 ALLOW UDP 127.0.0.1 239.255.255.250 53674 1900 0 - - - - - - - RECEIVE 4', (New-LogLine TCP 80 - 'DROP'), (New-LogLine TCP 25 - ALLOW SEND), (New-LogLine ICMP 0 - ALLOW RECEIVE)))
Show 'fw run1' (Invoke-ErHarvestRun $man $t0.AddHours(1))
$f = $hv.fw['Public']
Show 'fw ports' (@($f.ports.Keys | Sort-Object) -join ',')
Show 'fw since is the start' ($f.coverageFrom -eq $hv.startedAt)
Write-Log $log @((New-LogLine TCP 3389 S), (New-LogLine TCP 445 S)) -Append
Write-Log $log @((New-LogLine TCP 8443 S)) -Append -NoEnd
[void](Invoke-ErHarvestRun $man $t0.AddHours(2))
Show 'fw ports 2 (a partial line waits)' (@($f.ports.Keys | Sort-Object) -join ',')
Write-Log $log @('') -Append
[void](Invoke-ErHarvestRun $man $t0.AddHours(3))
Show 'fw ports 3' (@($f.ports.Keys | Sort-Object) -join ',')
Show 'fw gaps' @($f.gaps | Where-Object { $_ }).Count
# The log rotates: the old one is beside it, a new one starts.
Write-Log $log @((New-LogLine TCP 9000 S)) -Append
Move-Item -LiteralPath $log -Destination ($log + '.old') -Force
Write-Log $log @($pre[0], (New-LogLine TCP 9001 S))
[void](Invoke-ErHarvestRun $man $t0.AddHours(4))
Show 'fw ports after rotation' (@($f.ports.Keys | Sort-Object) -join ',')
Show 'fw gaps after rotation' @($f.gaps | Where-Object { $_ }).Count
# The log is cleared: a gap, which restarts the window.
Remove-Item -LiteralPath ($log + '.old') -Force
Write-Log $log @($pre[0], (New-LogLine TCP 9002 S))
[void](Invoke-ErHarvestRun $man $t0.AddHours(5))
Show 'fw gaps after clear' @($f.gaps | Where-Object { $_ }).Count
Show 'fw gap text' $f.gaps[0].Substring(21)
Show 'fw window restarts' ($f.coverageFrom -eq (Format-ErUtc $t0.AddHours(5)))
$script:FwInfo = @{ Read = $true; LogAllowed = $false; File = $log; Error = '' }
[void](Invoke-ErHarvestRun $man $t0.AddHours(6))
Show 'fw logging off' (@($f.gaps | Where-Object { $_ }).Count.ToString() + ' ' + [bool]$f.coverageFrom)
$st = Get-ErHarvestStatus $man 'fw:Public' $t0.AddDays(30)
Show 'fw status' "$($st.state) $($st.values)"
Remove-Item -LiteralPath $dir -Recurse -Force
