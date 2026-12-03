<#
.SYNOPSIS
Lists this domain controller's inbound replication links and fails when one is failing or has not succeeded for too long.

.DESCRIPTION
EasyRMM built-in script win.domain.replication-check. Read-only.
Exit code 0: every link's last attempt succeeded and its last success is recent enough; or there is nothing to
replicate from (the only controller), or this computer is not a domain controller or lacks the ActiveDirectory module.
Exit code 1: a link's last result is an error, or its last success is older than MaxHours, or the links could not be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 720)]
    [int]$MaxHours = 24
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# A time of the directory as universal time; nothing for a time that was never set.
function ConvertTo-Utc {
    param($When)
    if ($null -eq $When) { return $null }
    $utc = ([datetime]$When).ToUniversalTime()
    if ($utc.Year -lt 1980) { return $null }
    $utc
}

function Format-When {
    param($Utc)
    if ($null -eq $Utc) { return 'never' }
    $Utc.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
# 4 and 5 are the two roles of a domain controller.
if ([int]$cs.DomainRole -lt 4) {
    Write-Output ('Result: {0} is not a domain controller, so it has no replication links to check.' -f $env:COMPUTERNAME)
    exit 0
}
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Write-Output 'Result: the ActiveDirectory PowerShell module is not installed on this domain controller, so its replication links were not read.'
    exit 0
}
# Without this the module looks for a domain controller to make its AD: drive, and warns when that fails.
$env:ADPS_LoadDefaultDrive = '0'

$me = '{0}.{1}' -f $cs.DNSHostName, $cs.Domain
try {
    Import-Module -Name ActiveDirectory
    $links = @(Get-ADReplicationPartnerMetadata -Target $me -Scope Server -Partition '*' -PartnerType Inbound)
    $controllers = @(Get-ADDomainController -Filter *).Count
    $domains = @((Get-ADForest -Current LocalComputer).Domains).Count
} catch {
    Write-Output ('Result: the replication links of {0} could not be read: {1}' -f $me, $_.Exception.Message.Trim())
    exit 1
}

if ($links.Count -eq 0) {
    if ($controllers -le 1 -and $domains -le 1) {
        Write-Output ('Result: {0} is the only domain controller of {1}, so it has nothing to replicate from.' -f $env:COMPUTERNAME, $cs.Domain)
        exit 0
    }
    Write-Output ('Result: {0} has no inbound replication link and so receives no changes, although it is not alone (domain controllers in its domain: {1}; domains in its forest: {2}).' -f $env:COMPUTERNAME, $controllers, $domains)
    exit 1
}

$now = (Get-Date).ToUniversalTime()
$bad = New-Object -TypeName System.Collections.ArrayList
$rows = @(foreach ($link in @($links | Sort-Object -Property Partition, Partner)) {
        # The partner is named by its "NTDS Settings" object, which lies under the server's own object.
        $partner = [string]$link.Partner
        if ($partner -match '^[^,]+,CN=([^,]+),') { $partner = $Matches[1] }
        $attempt = ConvertTo-Utc $link.LastReplicationAttempt
        $success = ConvertTo-Utc $link.LastReplicationSuccess
        $result = [long]$link.LastReplicationResult
        $state = 'ok'
        if ($result -ne 0) {
            $message = ''
            try { $message = ([System.ComponentModel.Win32Exception][int]$result).Message } catch { $message = '' }
            $state = 'FAILING'
            [void]$bad.Add(('from {0}, {1}: error {2} {3}' -f $partner, $link.Partition, $result, $message).Trim())
        } elseif ($null -eq $success) {
            $state = 'NEVER SUCCEEDED'
            [void]$bad.Add(('from {0}, {1}: has never succeeded' -f $partner, $link.Partition))
        } elseif (($now - $success).TotalHours -gt $MaxHours) {
            $state = 'TOO OLD'
            [void]$bad.Add(('from {0}, {1}: last success {2} hours ago' -f $partner, $link.Partition, [int][math]::Floor(($now - $success).TotalHours)))
        }
        [pscustomobject]@{
            Partition      = $link.Partition
            From           = $partner
            'Last attempt' = Format-When $attempt
            'Last success' = Format-When $success
            'Last result'  = $result
            Failures       = $link.ConsecutiveReplicationFailures
            State          = $state
        }
    })

Write-Output ('== Inbound replication links of {0} ==' -f $me)
Write-Table $rows
Write-Output ''
$partners = @($rows | ForEach-Object { $_.From } | Sort-Object -Unique).Count
if ($bad.Count -gt 0) {
    Write-Output '== Links that are not well =='
    $bad | ForEach-Object { Write-Output $_ }
    Write-Output ''
    Write-Output ('Result: {0} of the {1} inbound replication links of {2} are failing or have not succeeded within {3} hours.' -f $bad.Count, $rows.Count, $env:COMPUTERNAME, $MaxHours)
    exit 1
}
Write-Output ('Result: all {0} inbound replication links of {1}, from {2} partners, succeeded at their last attempt and within the last {3} hours.' -f $rows.Count, $env:COMPUTERNAME, $partners, $MaxHours)
exit 0
