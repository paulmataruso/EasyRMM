<#
.SYNOPSIS
Shows what this computer is: Windows version, hardware, uptime, domain, disks and who is signed in.

.DESCRIPTION
EasyRMM built-in script win.system.summary. Read-only.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$bios = Get-CimInstance -ClassName Win32_BIOS
$cpu = @(Get-CimInstance -ClassName Win32_Processor)
$version = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'

$build = '{0}.{1}' -f $version.CurrentBuildNumber, $version.UBR
$uptime = (Get-Date) - $os.LastBootUpTime
$domain = if ($cs.PartOfDomain) { 'domain ' + $cs.Domain } else { 'workgroup ' + $cs.Workgroup }

Write-Output '== Computer =='
Write-Pair 'Name' $env:COMPUTERNAME
Write-Pair 'Member of' $domain
Write-Pair 'Manufacturer' $cs.Manufacturer
Write-Pair 'Model' $cs.Model
Write-Pair 'Serial number' $bios.SerialNumber
# Not every firmware gives its release date.
$biosDate = 'date not reported'
if ($bios.ReleaseDate) { $biosDate = $bios.ReleaseDate.ToString('yyyy-MM-dd') }
Write-Pair 'BIOS' ('{0} ({1})' -f $bios.SMBIOSBIOSVersion, $biosDate)
Write-Output ''

Write-Output '== Windows =='
Write-Pair 'Edition' $os.Caption
Write-Pair 'Version' ('{0} (build {1})' -f $version.DisplayVersion, $build)
Write-Pair 'Architecture' $os.OSArchitecture
Write-Pair 'Installed' $os.InstallDate.ToString('yyyy-MM-dd')
Write-Pair 'Last started' $os.LastBootUpTime.ToString('yyyy-MM-dd HH:mm')
Write-Pair 'Up for' ('{0} days {1} hours {2} minutes' -f $uptime.Days, $uptime.Hours, $uptime.Minutes)
Write-Pair 'Time zone' ([TimeZoneInfo]::Local.DisplayName)
Write-Output ''

Write-Output '== Processor and memory =='
Write-Pair 'Processor' ($cpu[0].Name.Trim())
Write-Pair 'Sockets' $cpu.Count
Write-Pair 'Cores' (($cpu | Measure-Object -Property NumberOfCores -Sum).Sum)
Write-Pair 'Logical' (($cpu | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum)
$totalGb = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
$freeGb = [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 1)
Write-Pair 'Memory' ('{0} GB installed, {1} GB free' -f $totalGb, $freeGb)
Write-Output ''

Write-Output '== Disks =='
$volumes = Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' | Sort-Object -Property DeviceID | ForEach-Object {
    [pscustomobject]@{
        Drive     = $_.DeviceID
        Label     = $_.VolumeName
        'Size GB' = [math]::Round($_.Size / 1GB, 1)
        'Free GB' = [math]::Round($_.FreeSpace / 1GB, 1)
        'Free %'  = if ($_.Size -gt 0) { [math]::Round(100 * $_.FreeSpace / $_.Size) } else { 0 }
    }
}
Write-Table $volumes
Write-Output ''

Write-Output '== Signed in =='
# Explorer runs once in every interactive session, under the account that owns the session.
$sessions = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe'" | ForEach-Object {
        $owner = Invoke-CimMethod -InputObject $_ -MethodName GetOwner
        if ($owner.ReturnValue -eq 0) { '{0}\{1} (session {2})' -f $owner.Domain, $owner.User, $_.SessionId }
    } | Sort-Object -Unique)
if ($sessions.Count -eq 0) {
    Write-Output 'Nobody is signed in.'
} else {
    $sessions | ForEach-Object { Write-Output $_ }
}
Write-Output ''
Write-Output ('Result: {0}, {1} build {2}, up for {3} days.' -f $env:COMPUTERNAME, $os.Caption, $build, $uptime.Days)
exit 0
