<#
.SYNOPSIS
Lists what starts with Windows or when somebody signs in: the Run keys and the Startup folders, of the computer and of every user.

.DESCRIPTION
EasyRMM built-in script win.system.startup-programs. Read-only.
Reads the Run and RunOnce keys of the computer (64-bit and 32-bit) and of every user whose registry is loaded, the
Run keys set by policy, the common Startup folder and each profile's. The registry of a user who is not signed in
is not loaded, and the script leaves it so: it names those profiles and reads only their Startup folders.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    # Wider than elsewhere: a command line must not be cut off.
    ($Rows | Format-Table -AutoSize | Out-String -Width 500).Trim() -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

function Format-Command {
    param([string]$Text)
    $clean = (ConvertTo-Ascii $Text).Trim()
    if ($clean.Length -gt 300) { return '{0} ... ({1} characters in all)' -f $clean.Substring(0, 300), $clean.Length }
    $clean
}

# Task Manager and Settings switch an entry off by a value of the entry's name under StartupApproved: its first
# byte is odd when the entry is off.
function Get-EntryState {
    param($ApprovedKey, [string]$Name)
    if ($null -ne $ApprovedKey) {
        $bytes = $ApprovedKey.GetValue($Name, $null)
        if ($bytes -is [byte[]] -and $bytes.Count -gt 0 -and ($bytes[0] -band 1)) { return 'off' }
    }
    'on'
}

function Get-RunEntry {
    param([string]$Who, [string]$Where, [string]$Path, [string]$ApprovedPath)
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $key) { return }
    $approved = if ($ApprovedPath) { Get-Item -LiteralPath $ApprovedPath -ErrorAction SilentlyContinue }
    foreach ($name in $key.GetValueNames()) {
        $command = "$($key.GetValue($name, '', 'DoNotExpandEnvironmentNames'))"
        if (-not $command.Trim()) { continue }
        [pscustomobject]@{
            Who     = $Who
            Where   = $Where
            State   = Get-EntryState $approved $name
            Name    = if ($name) { ConvertTo-Ascii $name } else { '(default)' }
            Command = Format-Command $command
        }
    }
}

function Get-FolderEntry {
    param([string]$Who, [string]$Folder, [string]$ApprovedPath)
    if (-not [System.IO.Directory]::Exists($Folder)) { return }
    $approved = if ($ApprovedPath) { Get-Item -LiteralPath $ApprovedPath -ErrorAction SilentlyContinue }
    $files = @(Get-ChildItem -LiteralPath $Folder -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' } | Sort-Object -Property Name)
    foreach ($file in ($files | Select-Object -First 50)) {
        $command = $file.FullName
        if ($file.Extension -eq '.lnk' -and $null -ne $script:Shell) {
            # A shortcut: show what it starts.
            try {
                $shortcut = $script:Shell.CreateShortcut($file.FullName)
                if ($shortcut.TargetPath) { $command = ('{0} {1}' -f $shortcut.TargetPath, $shortcut.Arguments).Trim() }
            } catch {
                $command = $file.FullName
            }
        }
        [pscustomobject]@{
            Who     = $Who
            Where   = 'Startup folder'
            State   = Get-EntryState $approved $file.Name
            Name    = ConvertTo-Ascii $file.Name
            Command = Format-Command $command
        }
    }
    if ($files.Count -gt 50) {
        [pscustomobject]@{ Who = $Who; Where = 'Startup folder'; State = ''; Name = ('... and {0} more files' -f ($files.Count - 50)); Command = '' }
    }
}

$script:Shell = $null
try { $script:Shell = New-Object -ComObject WScript.Shell } catch { $script:Shell = $null }

$windows = 'Microsoft\Windows\CurrentVersion'
$rows = @()

# The computer: these start for whoever signs in.
$machine = "HKLM:\SOFTWARE\$windows"
$machine32 = "HKLM:\SOFTWARE\WOW6432Node\$windows"
$rows += Get-RunEntry 'Computer' 'Run' "$machine\Run" "$machine\Explorer\StartupApproved\Run"
$rows += Get-RunEntry 'Computer' 'Run (32-bit)' "$machine32\Run" "$machine\Explorer\StartupApproved\Run32"
$rows += Get-RunEntry 'Computer' 'Run (policy)' "$machine\Policies\Explorer\Run" ''
$rows += Get-RunEntry 'Computer' 'Run (policy, 32-bit)' "$machine32\Policies\Explorer\Run" ''
$rows += Get-RunEntry 'Computer' 'RunOnce' "$machine\RunOnce" ''
$rows += Get-RunEntry 'Computer' 'RunOnce (32-bit)' "$machine32\RunOnce" ''
$rows += Get-FolderEntry 'Computer' ([Environment]::GetFolderPath('CommonStartup')) "$machine\Explorer\StartupApproved\StartupFolder"

# The users: every profile of a person (local, domain and Entra ID accounts), with its folder's name as the name.
$isUser = '^S-1-(5-21|12-1)(-\d+)+$'
$profiles = @(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -match $isUser } | ForEach-Object {
            $folder = "$($_.GetValue('ProfileImagePath'))"
            [pscustomobject]@{ Sid = $_.PSChildName; Folder = $folder; Name = if ($folder) { ConvertTo-Ascii (Split-Path -Path $folder -Leaf) } else { $_.PSChildName } }
        } | Sort-Object -Property Name)
$loaded = @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match $isUser } | ForEach-Object { $_.PSChildName })

$notLoaded = @()
$unreadFolders = @()
foreach ($user in $profiles) {
    $startup = if ($user.Folder) { Join-Path $user.Folder 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup' } else { '' }
    $approvedFolder = ''
    if ($loaded -contains $user.Sid) {
        $hive = "Registry::HKEY_USERS\$($user.Sid)\Software\$windows"
        $rows += Get-RunEntry $user.Name 'Run' "$hive\Run" "$hive\Explorer\StartupApproved\Run"
        $rows += Get-RunEntry $user.Name 'Run (policy)' "$hive\Policies\Explorer\Run" ''
        $rows += Get-RunEntry $user.Name 'RunOnce' "$hive\RunOnce" ''
        $approvedFolder = "$hive\Explorer\StartupApproved\StartupFolder"
        # The user's Startup folder may have been moved; the registry says where it is.
        $shellFolders = Get-Item -LiteralPath "$hive\Explorer\User Shell Folders" -ErrorAction SilentlyContinue
        if ($null -ne $shellFolders) {
            $moved = "$($shellFolders.GetValue('Startup', '', 'DoNotExpandEnvironmentNames'))"
            if ($moved) { $startup = $moved -replace '%USERPROFILE%', $user.Folder.Replace('$', '$$') }
        }
    } else {
        $notLoaded += $user.Name
    }
    if ($startup -like '\\*') {
        # A folder on a file server is not read: the computer's own account has no business there.
        $unreadFolders += '{0}: {1} (on the network)' -f $user.Name, (ConvertTo-Ascii $startup)
    } elseif ($startup -like '*%*') {
        $unreadFolders += '{0}: {1} (its place depends on a variable of the user''s)' -f $user.Name, (ConvertTo-Ascii $startup)
    } elseif ($startup) {
        $rows += Get-FolderEntry $user.Name $startup $approvedFolder
    }
}

$rows = @($rows | Where-Object { $null -ne $_ })
Write-Output '== Startup entries =='
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table $rows
}
Write-Output ''
if ($notLoaded.Count -gt 0) {
    Write-Output '== Profiles whose Run keys were not read =='
    Write-Output ($notLoaded -join ', ')
    Write-Output 'Nobody of these names is signed in, so their part of the registry is not loaded. Their Startup folders were read.'
    Write-Output ''
}
if ($unreadFolders.Count -gt 0) {
    Write-Output '== Startup folders that were not read =='
    $unreadFolders | ForEach-Object { Write-Output $_ }
    Write-Output ''
}

# A row without a state only says that a folder holds more files than are listed.
$entries = @($rows | Where-Object { $_.State })
$forComputer = @($entries | Where-Object { $_.Who -eq 'Computer' }).Count
$off = @($entries | Where-Object { $_.State -eq 'off' }).Count
$summary = 'startup entries: {0} ({1} of the computer, {2} of users' -f $entries.Count, $forComputer, ($entries.Count - $forComputer)
if ($off -gt 0) { $summary += '; {0} switched off' -f $off }
$unread = if ($notLoaded.Count -gt 0) { ' Profiles whose Run keys were not read, because their user is not signed in: {0}.' -f $notLoaded.Count } else { '' }
Write-Output ('Result: {0}).{1}' -f $summary, $unread)
exit 0
