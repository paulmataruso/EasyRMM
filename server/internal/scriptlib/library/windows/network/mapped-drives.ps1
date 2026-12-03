<#
.SYNOPSIS
Lists the network drives of every signed-in user: drive letter, path and the account the drive connects as.

.DESCRIPTION
EasyRMM built-in script win.network.mapped-drives. Read-only.
Exit code 0 always, unless Windows cannot be asked at all; nobody signed in, or no mapped drive, is not a failure.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The account behind a security identifier; the identifier itself when Windows cannot say (a domain that is away).
function Get-AccountName {
    param([string]$Sid)
    try {
        (New-Object -TypeName System.Security.Principal.SecurityIdentifier -ArgumentList $Sid).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Sid
    }
}

# A signed-in user's registry is loaded below HKEY_USERS under the account's identifier: local and domain accounts
# start with S-1-5-21, Microsoft Entra accounts with S-1-12-1. The script runs as SYSTEM, so "its own" drives mean nothing.
$hives = @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[0-9-]+$' } | Sort-Object -Property PSChildName)
if ($hives.Count -eq 0) {
    Write-Output 'Result: nobody is signed in, so there is no user whose mapped drives could be read.'
    exit 0
}

$total = 0
$withDrives = 0
foreach ($hive in $hives) {
    $sid = $hive.PSChildName
    Write-Output ('== {0} ==' -f (Get-AccountName $sid))
    $keys = @(Get-ChildItem -LiteralPath ('Registry::HKEY_USERS\{0}\Network' -f $sid) -ErrorAction SilentlyContinue | Sort-Object -Property PSChildName)
    $rows = @(foreach ($key in $keys) {
            $values = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $values -or -not $values.RemotePath) { continue }
            # The account is there only when the drive was mapped as somebody else; a password is never kept here.
            $account = if ($values.UserName -is [string] -and $values.UserName.Trim()) { $values.UserName.Trim() } else { 'the user''s own account' }
            [pscustomobject]@{
                Drive         = $key.PSChildName.ToUpper() + ':'
                Path          = $values.RemotePath
                'Connects as' = $account
            }
        })
    if ($rows.Count -eq 0) {
        Write-Output 'No mapped drives.'
    } else {
        Write-Table $rows
        $total += $rows.Count
        $withDrives++
    }
    Write-Output ''
}

Write-Output 'These are the drives that are mapped to come back at sign-in. A drive mapped for one session only is not kept'
Write-Output 'where this script can read it, and the drives of users who are not signed in cannot be read at all.'
Write-Output 'A user counts as signed in while Windows has the profile loaded: at the screen, disconnected, or running a task.'
Write-Output ''

$drives = if ($total -eq 1) { '1 mapped drive' } else { '{0} mapped drives' -f $total }
if ($hives.Count -eq 1) {
    Write-Output ('Result: the one signed-in user has {0}.' -f $(if ($total -eq 0) { 'no mapped drive' } else { $drives }))
} elseif ($total -eq 0) {
    Write-Output ('Result: none of the {0} signed-in users has a mapped drive.' -f $hives.Count)
} else {
    Write-Output ('Result: {0}, held by {1} of the {2} signed-in users.' -f $drives, $withDrives, $hives.Count)
}
exit 0
