<#
.SYNOPSIS
Lists the IPv4 scopes of this DHCP server with their use, its authorization and its failover partners, and fails when a scope is nearly full.

.DESCRIPTION
EasyRMM built-in script win.server.dhcp-scopes-check. Read-only.
Exit code 0: no active scope is at or over the threshold and the server is authorized where it must be; also when
this computer is not a DHCP server. Exit code 1: an active scope is at or over the threshold, the server is in a
domain and not authorized, or the DHCP Server service is stopped or cannot be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(50, 100)]
    [int]$ThresholdPercent = 90
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Number {
    # The first of these properties that the object has, as a number; nothing when it has none of them.
    param($Object, [string[]]$Names)
    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) { return [double]$property.Value }
    }
    $null
}

function Get-Reason {
    param($ErrorRecord)
    ("$($ErrorRecord.Exception.Message)" -replace '\s+', ' ').Trim()
}

# A role's own service may stop answering on the very computer this script is run on to find out why, and a time
# limit on the question itself does not hold for it. So each question is put on a second thread and waited for only
# so long; without an answer the check says so and ends, instead of waiting for its whole timeout.
$questionSeconds = 60
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()
$script:NoAnswer = $false
$script:Waited = $questionSeconds

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question can be asked. An error of the command is thrown here as it is.
    param([string]$Command, [hashtable]$Parameters = @{}, [int]$Seconds = $questionSeconds)
    $script:NoAnswer = $false
    $script:Waited = $Seconds
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $script:NoAnswer = $true
        return
    }
    try {
        $shell.EndInvoke($pending)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        throw $cause
    } finally {
        $shell.Dispose()
    }
}

function Exit-NoAnswer {
    # The one way out when a question is not answered in time.
    param([string]$Asked, [string]$Consequence)
    Write-Output ('Result: Windows did not answer in {0} seconds ({1}), {2}. Look at the computer: the service may be stuck.' -f $script:Waited, $Asked, $Consequence)
    exit 1
}

$service = Get-Service -Name 'DHCPServer' -ErrorAction SilentlyContinue
if ($null -eq $service) {
    Write-Output 'Result: this computer is not a DHCP server (the DHCP Server role is not installed), so there is nothing to check.'
    exit 0
}
if (-not (Get-Command -Name Get-DhcpServerv4Scope -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: the DHCP Server role is installed, but its PowerShell cmdlets are not (the feature "DHCP Server Tools"), so the scopes cannot be read.'
    exit 1
}
if ($service.Status -ne 'Running') {
    Write-Output ('Result: the DHCP Server service is {0}: no address is handed out.' -f "$($service.Status)".ToLowerInvariant())
    exit 1
}

try {
    $scopes = @(Invoke-Question 'Get-DhcpServerv4Scope')
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the scopes' 'so the scopes could not be checked' }
    $scopes = @($scopes | Sort-Object -Property { [version]"$($_.ScopeId)" })
    $statistics = @{}
    $figures = @(Invoke-Question 'Get-DhcpServerv4ScopeStatistics')
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the scopes'' figures' 'so the scopes could not be checked' }
    foreach ($one in $figures) { $statistics["$($one.ScopeId)"] = $one }
} catch {
    Write-Output ('Result: the DHCP server did not give its scopes: {0}' -f (Get-Reason $_))
    exit 1
}

Write-Output '== IPv4 scopes =='
$full = @()
$active = 0
$fullest = $null
if ($scopes.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @()
    foreach ($scope in $scopes) {
        $id = "$($scope.ScopeId)"
        $isActive = ("$($scope.State)" -eq 'Active')
        $inUse = $null
        $free = $null
        $percent = $null
        if ($statistics.ContainsKey($id)) {
            $inUse = Get-Number $statistics[$id] 'AddressesInUse', 'InUse'
            $free = Get-Number $statistics[$id] 'AddressesFree', 'Free'
            $percent = Get-Number $statistics[$id] 'PercentageInUse'
            if ($null -eq $percent -and $null -ne $inUse -and $null -ne $free -and ($inUse + $free) -gt 0) { $percent = 100 * $inUse / ($inUse + $free) }
        }
        $status = 'ok'
        if (-not $isActive) {
            $status = 'not active, not checked'
        } elseif ($null -eq $percent) {
            $status = 'no figures'
        } else {
            $active++
            if ($null -eq $fullest -or $percent -gt $fullest.Percent) { $fullest = [pscustomobject]@{ Id = $id; Percent = $percent } }
            if ($percent -ge $ThresholdPercent) {
                $status = 'FULL'
                $full += '{0} ({1}%)' -f $id, [math]::Round($percent)
            }
        }
        $lease = ''
        if ($scope.LeaseDuration -is [timespan]) {
            if ($scope.LeaseDuration.TotalDays -ge 10000) {
                $lease = 'unlimited'
            } elseif ($scope.LeaseDuration.TotalDays -ge 1) {
                $lease = '{0} d' -f [math]::Round($scope.LeaseDuration.TotalDays, 1)
            } else {
                $lease = '{0} h' -f [math]::Round($scope.LeaseDuration.TotalHours, 1)
            }
        }
        $rows += [pscustomobject]@{
            Scope    = $id
            Name     = $scope.Name
            State    = "$($scope.State)"
            Range    = '{0} - {1}' -f $scope.StartRange, $scope.EndRange
            'In use' = $inUse
            Free     = $free
            'Used %' = if ($null -ne $percent) { [math]::Round($percent) } else { $null }
            Lease    = $lease
            Status   = $status
        }
    }
    Write-Table $rows
}
Write-Output ''

Write-Output '== Server =='
# An unauthorized DHCP server in a domain hands out no addresses. The server itself says whether it is authorized.
$unauthorized = $false
try {
    $setting = @(Invoke-Question 'Get-DhcpServerSetting') | Select-Object -First 1
    if ($script:NoAnswer) { Exit-NoAnswer 'asked whether the server is authorized' 'so the scopes were not fully checked' }
    $joined = [bool]$setting.IsDomainJoined
    if ($joined) {
        $unauthorized = -not [bool]$setting.IsAuthorized
        Write-Output ('In a domain: yes. Authorized in Active Directory: {0}.' -f $(if ($unauthorized) { 'NO' } else { 'yes' }))
    } else {
        Write-Output 'In a domain: no, so it needs no authorization.'
    }
} catch {
    Write-Output ('Whether the server is authorized could not be read: {0}' -f (Get-Reason $_))
}
Write-Output ''

Write-Output '== Failover =='
$odd = @()
$relations = @()
if (Get-Command -Name Get-DhcpServerv4Failover -ErrorAction SilentlyContinue) {
    try {
        $relations = @(Invoke-Question 'Get-DhcpServerv4Failover')
        if ($script:NoAnswer) { Exit-NoAnswer 'asked for the failover relationships' 'so the scopes were not fully checked' }
    } catch {
        Write-Output ('The failover relationships could not be read: {0}' -f (Get-Reason $_))
    }
}
if ($relations.Count -eq 0) {
    Write-Output 'No failover relationship.'
} else {
    $relationRows = @()
    foreach ($relation in $relations) {
        if ("$($relation.State)" -ne 'Normal') { $odd += '{0} with {1} is in the state {2}' -f $relation.Name, $relation.PartnerServer, $relation.State }
        $relationRows += [pscustomobject]@{
            Name    = $relation.Name
            Partner = $relation.PartnerServer
            Mode    = "$($relation.Mode)"
            State   = "$($relation.State)"
            Scopes  = @($relation.ScopeId).Count
        }
    }
    Write-Table $relationRows
}
Write-Output ''

$notes = ''
if ($odd.Count -gt 0) { $notes = ' ATTENTION: failover ' + ($odd -join '; ') + '.' }
$problems = @()
if ($full.Count -gt 0) { $problems += 'at or over {0}% used: {1}' -f $ThresholdPercent, ($full -join ', ') }
if ($unauthorized) { $problems += 'the server is in a domain and is not authorized in Active Directory, so it hands out no addresses' }
if ($problems.Count -gt 0) {
    Write-Output ('Result: ' + ($problems -join '; ') + '.' + $notes)
    exit 1
}
if ($scopes.Count -eq 0) {
    Write-Output ('Result: this DHCP server has no IPv4 scope.' + $notes)
    exit 0
}
$most = ''
if ($null -ne $fullest) { $most = '; the fullest is {0} at {1}%' -f $fullest.Id, [math]::Round($fullest.Percent) }
Write-Output ('Result: no active scope is at or over {0}% used ({1} of {2} scopes are active and have figures{3}).{4}' -f $ThresholdPercent, $active, $scopes.Count, $most, $notes)
exit 0
