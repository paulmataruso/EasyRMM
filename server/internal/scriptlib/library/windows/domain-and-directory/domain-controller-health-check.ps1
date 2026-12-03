<#
.SYNOPSIS
Checks a domain controller: its directory services run, SYSVOL and NETLOGON are shared, SYSVOL replicates normally, and dcdiag finds nothing wrong.

.DESCRIPTION
EasyRMM built-in script win.domain.controller-health-check. Read-only.
Exit code 0: nothing wrong was found, or this computer is not a domain controller.
Exit code 1: a service is not running, a share is missing, SYSVOL is not replicating normally, or dcdiag reports a failure.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-20} {1}' -f ($Name + ':'), $Value)
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
# 4 and 5 are the two roles of a domain controller; 5 is the one that holds the PDC emulator role.
if ([int]$cs.DomainRole -lt 4) {
    Write-Output ('Result: {0} is not a domain controller, so there is nothing for this check to look at.' -f $env:COMPUTERNAME)
    exit 0
}

$problems = New-Object -TypeName System.Collections.ArrayList
$role = 'domain controller'
if ([int]$cs.DomainRole -eq 5) { $role = 'domain controller, holder of the PDC emulator role' }
Write-Output '== Domain controller =='
Write-Pair 'Computer' $env:COMPUTERNAME
Write-Pair 'Domain' $cs.Domain
Write-Pair 'Role' $role
Write-Output ''

# The services, by their names, which are the same in every language.
$installed = @{}
$filter = "Name = 'NTDS' OR Name = 'Netlogon' OR Name = 'Kdc' OR Name = 'W32Time' OR Name = 'ADWS' OR Name = 'DNS' OR Name = 'DFSR' OR Name = 'NtFrs'"
foreach ($service in @(Get-CimInstance -ClassName Win32_Service -Filter $filter)) { $installed[$service.Name.ToLower()] = $service }

# How SYSVOL is replicated: DFS Replication knows its folder "SYSVOL Share", with a state of which 4 is normal.
# A domain that was never migrated still uses the older File Replication Service (NtFrs).
$sysvolFolders = @()
$dfsrError = ''
try {
    $sysvolFolders = @(Get-CimInstance -Namespace 'root\MicrosoftDFS' -ClassName DfsrReplicatedFolderInfo -Filter "ReplicatedFolderName = 'SYSVOL Share'" -ErrorAction Stop)
} catch {
    $dfsrError = $_.Exception.Message.Trim()
}
$frsRuns = $installed.ContainsKey('ntfrs') -and ($installed['ntfrs'].State -eq 'Running')
$replicatedBy = 'DFS Replication'
if ($sysvolFolders.Count -eq 0 -and $frsRuns) { $replicatedBy = 'File Replication Service' }

$wanted = @(
    @{ Name = 'NTDS'; What = 'Active Directory Domain Services'; Needed = $true }
    @{ Name = 'Netlogon'; What = 'Net Logon'; Needed = $true }
    @{ Name = 'Kdc'; What = 'Kerberos Key Distribution Center'; Needed = $true }
    @{ Name = 'W32Time'; What = 'Windows Time'; Needed = $true }
    @{ Name = 'ADWS'; What = 'Active Directory Web Services'; Needed = $true }
    @{ Name = 'DNS'; What = 'DNS Server'; Needed = $false }
)
if ($replicatedBy -eq 'DFS Replication') {
    $wanted += @{ Name = 'DFSR'; What = 'DFS Replication (replicates SYSVOL)'; Needed = $true }
} else {
    $wanted += @{ Name = 'NtFrs'; What = 'File Replication Service (replicates SYSVOL)'; Needed = $true }
}

Write-Output '== Services =='
$rows = @(foreach ($want in $wanted) {
        $service = $installed[$want.Name.ToLower()]
        $state = 'not installed'
        $starts = ''
        $finding = 'ok'
        if ($service) {
            $state = $service.State
            $starts = $service.StartMode
            if ($state -ne 'Running') {
                $finding = 'NOT RUNNING'
                [void]$problems.Add(('the service {0} ({1}) is not running' -f $want.Name, $want.What))
            }
        } elseif ($want.Needed) {
            $finding = 'MISSING'
            [void]$problems.Add(('the service {0} ({1}) is not installed' -f $want.Name, $want.What))
        } else {
            $finding = 'ok (this controller does not have it)'
        }
        [pscustomobject]@{ Service = $want.Name; 'What it is' = $want.What; State = $state; Starts = $starts; Finding = $finding }
    })
Write-Table $rows
Write-Output ''

Write-Output '== SYSVOL =='
$shares = @{}
foreach ($share in @(Get-CimInstance -ClassName Win32_Share -Filter "Name = 'SYSVOL' OR Name = 'NETLOGON'")) { $shares[$share.Name.ToUpper()] = $share }
foreach ($name in 'SYSVOL', 'NETLOGON') {
    if ($shares.ContainsKey($name)) {
        Write-Pair ('Share ' + $name) $shares[$name].Path
    } else {
        Write-Pair ('Share ' + $name) 'MISSING'
        [void]$problems.Add(('the share {0} is missing' -f $name))
    }
}
$netlogon = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters' -ErrorAction SilentlyContinue
if ($netlogon -and $netlogon.PSObject.Properties['SysvolReady']) {
    if ([int]$netlogon.SysvolReady -eq 1) {
        Write-Pair 'Ready to share' 'yes (SysvolReady is 1)'
    } else {
        Write-Pair 'Ready to share' ('NO (SysvolReady is {0}): SYSVOL has not finished its first replication, so it is not shared' -f $netlogon.SysvolReady)
        [void]$problems.Add('SYSVOL is not marked ready (SysvolReady is not 1)')
    }
}
Write-Pair 'Replicated by' $replicatedBy
if ($sysvolFolders.Count -gt 0) {
    foreach ($folder in $sysvolFolders) {
        $state = [int]$folder.State
        $stateText = switch ($state) {
            0 { 'uninitialized' }
            1 { 'initialized' }
            2 { 'initial synchronisation' }
            3 { 'automatic recovery' }
            4 { 'normal' }
            5 { 'in error' }
            default { 'unknown' }
        }
        Write-Pair 'Replication state' ('{0} ({1})' -f $state, $stateText)
        if ($state -ne 4) { [void]$problems.Add(('SYSVOL replication is not in its normal state: {0} ({1})' -f $state, $stateText)) }
    }
} elseif ($replicatedBy -eq 'File Replication Service') {
    Write-Pair 'Replication state' 'not judged: the File Replication Service has no state to read here'
    Write-Output 'SYSVOL is still replicated by the File Replication Service, which Windows Server 2019 and later no longer'
    Write-Output 'accept from a new domain controller: plan the migration of SYSVOL to DFS Replication (dfsrmig).'
} else {
    $why = 'DFS Replication knows no folder "SYSVOL Share"'
    if ($dfsrError) { $why = 'DFS Replication could not be asked: ' + $dfsrError }
    Write-Pair 'Replication state' ('UNKNOWN ({0})' -f $why)
    [void]$problems.Add('the state of SYSVOL replication could not be read')
}
Write-Output ''

# dcdiag /q runs its standard tests against this controller and prints only what failed.
Write-Output '== dcdiag /q (it prints only what failed) =='
$dcdiag = Join-Path $env:SystemRoot 'System32\dcdiag.exe'
if (Test-Path -LiteralPath $dcdiag) {
    $failed = @(Invoke-Native -File $dcdiag -Arguments @('/q') | Where-Object { $_.Trim() })
    $dcdiagExit = $script:NativeExit
    if ($failed.Count -eq 0 -and $dcdiagExit -eq 0) {
        Write-Output 'dcdiag found nothing wrong.'
    } else {
        $failed | Select-Object -First 150 | ForEach-Object { Write-Output $_.TrimEnd() }
        if ($failed.Count -gt 150) { Write-Output ('... and {0} more lines.' -f ($failed.Count - 150)) }
        if ($dcdiagExit -ne 0) { Write-Output ('dcdiag ended with exit code {0}.' -f $dcdiagExit) }
        [void]$problems.Add('dcdiag reports failures')
    }
} else {
    Write-Output 'dcdiag.exe is not on this computer, so its tests were not run.'
    [void]$problems.Add('dcdiag is missing')
}
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output ('Result: {0} has problems ({1}): {2}.' -f $env:COMPUTERNAME, $problems.Count, ($problems -join '; '))
    exit 1
}
$replication = 'SYSVOL replicates normally'
if ($replicatedBy -eq 'File Replication Service') { $replication = 'SYSVOL is replicated by the File Replication Service, whose state was not judged' }
Write-Output ('Result: {0} looks healthy: its {1} directory services run, SYSVOL and NETLOGON are shared, {2}, and dcdiag found nothing wrong.' -f $env:COMPUTERNAME, @($rows | Where-Object { $_.State -eq 'Running' }).Count, $replication)
exit 0
