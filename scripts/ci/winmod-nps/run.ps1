# Runs one NPS script on a computer without NPS (server/internal/winmod/nps, TestScriptsOnAStandInServer): stand-ins
# for the Windows commands it calls, and System32 beside this file in place of the Windows one, so the script reads the
# made-up configuration file there.
param([Parameter(Mandatory)][string]$Script)
$system = Join-Path $PSScriptRoot 'System32'
function global:Get-Service { param($Name, $ErrorAction) [pscustomobject]@{ Status = 'Running' } }
function global:Get-CimInstance { param($ClassName) [pscustomobject]@{ PartOfDomain = $false } }
function global:auditpol.exe { 'NPS01,System,Network Policy Server,{0CCE9243-69AE-11D9-BED3-505054503030},Failure,' }
function global:netsh.exe { '  Connection                     =  Data Source=db;Password=SECRET-SQL' }
function global:Get-WinEvent {
    param($FilterHashtable, $MaxEvents)
    $e = [pscustomobject]@{ Id = 6273; TimeCreated = [datetime]'2026-11-26T10:00:00Z' }
    $e | Add-Member -MemberType ScriptMethod -Name ToXml -Value {
        "<Event><EventData><Data Name='SubjectUserName'>CONTOSO\jsmith</Data><Data Name='FullyQualifiedSubjectUserName'>-</Data><Data Name='ReasonCode'>48</Data><Data Name='NetworkPolicyName'>-</Data></EventData></Event>"
    }
    $e
}
$text = (Get-Content -Raw -LiteralPath $Script).Replace('[Environment]::SystemDirectory', "'$system'")
& ([scriptblock]::Create($text))
