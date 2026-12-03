<#
.SYNOPSIS
Lists the user profiles on the computer: whose each is, its folder, whether it is loaded and when it was last used.

.DESCRIPTION
EasyRMM built-in script win.users.profiles. Read-only.
With -WithSizes it also measures each profile's folder, which reads every file's size and can take many minutes.
Exit code 0: the profiles were listed. Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$WithSizes
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-Time {
    param($Time)
    if ($null -eq $Time) { return '-' }
    ([datetime]$Time).ToString('yyyy-MM-dd HH:mm')
}

# A time Windows keeps in the registry as the two halves of a file time.
function ConvertFrom-RegistryTime {
    param($High, $Low)
    if ($null -eq $High -or $null -eq $Low) { return $null }
    $value = (([long]$High -band 0xFFFFFFFFL) -shl 32) -bor ([long]$Low -band 0xFFFFFFFFL)
    if ($value -le 0) { return $null }
    [datetime]::FromFileTimeUtc($value).ToLocalTime()
}

# The size of a folder's files. Junctions and links to folders are not followed (a profile has several that point
# back into itself), and files that are only in the cloud (OneDrive's placeholders) are counted apart: they take no
# room on the disk. Stops at the deadline, and says so.
function Measure-Folder {
    param([string]$Path, [datetime]$Deadline)
    $result = [pscustomobject]@{ Bytes = [long]0; Files = 0; CloudFiles = 0; Unreadable = 0; Complete = $true }
    # The \\?\ form reaches paths longer than 260 characters, of which a profile has many.
    $root = '\\?\' + $Path
    if (-not [System.IO.Directory]::Exists($root)) { $root = $Path }
    $offline = [int][System.IO.FileAttributes]::Offline -bor 0x400000
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        if ((Get-Date) -gt $Deadline) {
            $result.Complete = $false
            break
        }
        $folder = $stack.Pop()
        try {
            foreach ($entry in (New-Object System.IO.DirectoryInfo($folder)).EnumerateFileSystemInfos()) {
                $attributes = [int]$entry.Attributes
                if ($attributes -band [int][System.IO.FileAttributes]::Directory) {
                    if (-not ($attributes -band [int][System.IO.FileAttributes]::ReparsePoint)) { $stack.Push($entry.FullName) }
                } elseif ($attributes -band $offline) {
                    $result.CloudFiles++
                } else {
                    $result.Bytes += $entry.Length
                    $result.Files++
                }
            }
        } catch {
            $result.Unreadable++
        }
    }
    $result
}

$profiles = @(Get-CimInstance -ClassName Win32_UserProfile -Filter 'Special = False' | Sort-Object -Property LocalPath)
if ($profiles.Count -eq 0) {
    Write-Output 'Result: this computer has no user profile yet: nobody has signed in to it.'
    exit 0
}

$listKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
$deadline = (Get-Date).AddMinutes(25)
$unreadable = 0
$cloudFiles = 0
$unfinished = 0
$rows = @(foreach ($p in $profiles) {
    $sid = $p.SID
    $user = $sid
    $state = @()
    try {
        $user = (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $state += 'account not found'
    }
    # Win32_UserProfile.Status: 1 temporary, 2 roaming, 4 mandatory, 8 corrupted.
    $status = [int]$p.Status
    if ($status -band 1) { $state += 'TEMPORARY' }
    if ($status -band 2) { $state += 'roaming' }
    if ($status -band 4) { $state += 'mandatory' }
    if ($status -band 8) { $state += 'CORRUPTED' }
    $folderThere = [bool]$p.LocalPath -and (Test-Path -LiteralPath $p.LocalPath -PathType Container)
    if (-not $folderThere) { $state += 'FOLDER MISSING' }
    # A key ending in .bak is what Windows leaves when a profile did not load and it gave the user a temporary one.
    if (Test-Path -LiteralPath (Join-Path $listKey ($sid + '.bak'))) { $state += 'FAILED TO LOAD ONCE (.bak entry)' }
    $entry = Get-ItemProperty -LiteralPath (Join-Path $listKey $sid) -ErrorAction SilentlyContinue
    $loadedAt = $null
    if ($null -ne $entry) { $loadedAt = ConvertFrom-RegistryTime $entry.LocalProfileLoadTimeHigh $entry.LocalProfileLoadTimeLow }

    $row = [ordered]@{
        User          = $user
        Folder        = $p.LocalPath
        Loaded        = if ($p.Loaded) { 'yes' } else { 'no' }
        'Last loaded' = Format-Time $loadedAt
        'Last used'   = Format-Time $p.LastUseTime
    }
    if ($WithSizes) {
        $row['Size GB'] = '-'
        $row['Files'] = '-'
        if ($folderThere) {
            $size = Measure-Folder -Path $p.LocalPath -Deadline $deadline
            $row['Size GB'] = [math]::Round($size.Bytes / 1GB, 2)
            $row['Files'] = $size.Files
            $row['Bytes'] = $size.Bytes
            $unreadable += $size.Unreadable
            $cloudFiles += $size.CloudFiles
            if (-not $size.Complete) {
                $unfinished++
                $state += 'SIZE NOT COMPLETE (out of time)'
            }
        }
    }
    $row['State'] = if ($state.Count -gt 0) { $state -join ', ' } else { 'ok' }
    [pscustomobject]$row
})

Write-Output '== User profiles =='
Write-Table ($rows | Select-Object -Property * -ExcludeProperty Bytes)
Write-Output ''
Write-Output 'Last loaded: when Windows last loaded the profile, for a sign-in or for a program that runs as the user.'
Write-Output 'Last used: Windows'' own figure. It is not reliable: updates, antivirus scans and backups move it too.'
if (@($rows | Where-Object { $_.State -match 'account not found' }).Count -gt 0) {
    Write-Output 'Account not found: the account was deleted, or its domain or Microsoft Entra cannot be asked from here.'
}
if ($WithSizes) {
    Write-Output 'Size: the files in the folder, not what they take on the disk. Links to other folders are not followed.'
    if ($cloudFiles -gt 0) { Write-Output ('Not counted, since they are only in the cloud or offline (OneDrive placeholders): {0} files.' -f $cloudFiles) }
    if ($unreadable -gt 0) { Write-Output ('Not counted, since they could not be read: {0} folders.' -f $unreadable) }
}
Write-Output ''

$loaded = @($rows | Where-Object { $_.Loaded -eq 'yes' }).Count
$trouble = @($rows | Where-Object { $_.State -cmatch 'TEMPORARY|CORRUPTED|FOLDER MISSING|FAILED TO LOAD' }).Count
$noun = if ($rows.Count -eq 1) { 'user profile' } else { 'user profiles' }
$text = '{0} {1}, {2} loaded' -f $rows.Count, $noun, $loaded
if ($WithSizes) {
    $total = ($rows | Where-Object { $null -ne $_.Bytes } | Measure-Object -Property Bytes -Sum).Sum
    $text += ', {0} GB in all' -f [math]::Round($total / 1GB, 2)
    if ($unfinished -gt 0) { $text += ' ({0} not measured to the end: out of time)' -f $unfinished }
}
if ($trouble -gt 0) { $text += '; {0} with a problem (see State)' -f $trouble }
Write-Output ('Result: {0}.' -f $text)
exit 0
