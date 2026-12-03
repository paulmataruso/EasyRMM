# A harness for the apply and undo logic of windows.ps1 (ADR-0054, W2) that
# runs on any PowerShell 7: the script's functions and the few variables
# they need are taken from its syntax tree, the registry is a hashtable and
# the ownership reader finds no owner. It prints one line per step,
# "name: value". Run: pwsh -File this.ps1 -Script windows.ps1 -Settings windows-settings.json
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingInvokeExpression', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')]
param([string]$Script, [string]$Settings)
$ErrorActionPreference = 'Stop'
$ErSettingsJson = [IO.File]::ReadAllText($Settings)
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
$names = @('ErAllModules', 'ErOptionModule', 'ErListOptions', 'ErReportOnly', 'ErTaskName', 'ErTaskPath', 'ErProtectedFolder', 'ErInheritedFile',
    'ErFirewallDefaults', 'ErFirewallKeys', 'ErFirewallBase', 'ErRdpKey', 'ErRuleGroup', 'ErRestartIds')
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
function Resolve-ErRegistryOwner { return $null }
function Resolve-ErSecurityOwner { return $null }
function Get-ErModuleGate { return $null }
function Save-ErManifest { param($Manifest) $script:Saved = ($Manifest | ConvertTo-Json -Depth 10) }
$script:Sec = @{ MinimumPasswordLength = '7'; LockoutBadCount = '0'; PasswordComplexity = '0' }
$script:Smb = @{ 'server|EnableSMB1Protocol' = $true; 'server|RequireSecuritySignature' = $false }
function Get-ErSecurityPolicy { return $script:Sec }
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
function Get-ErRuleSpecs { param([string]$FwProfile) return @(@{ name = "r1-$FwProfile"; protocol = 'TCP'; port = 3389 }, @{ name = "r2-$FwProfile"; protocol = 'ICMPv4'; port = 8 }) }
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
