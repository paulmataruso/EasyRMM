<#
.SYNOPSIS
Lists the shared folders that everyone can get into and fails when there is one.

.DESCRIPTION
EasyRMM built-in script win.security.open-shares-check. Read-only.
A share is open to everyone when both its share permissions and the permissions of the folder behind it let in
Everyone, Anonymous or Guests. Windows' administrative shares (C$, ADMIN$, IPC$) are left out.
Exit code 0: no share is open to everyone. Exit code 1: at least one is.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Who a permission is for, by the account's identifier and never by its name, which follows the language of
# Windows: 'everyone' for those nobody has to have an account for, 'account' for everybody who has one.
function Get-BroadAccount {
    param([string]$Sid)
    switch -Regex ($Sid) {
        '^S-1-1-0$' { return [pscustomobject]@{ Class = 'everyone'; Name = 'Everyone' } }
        '^S-1-5-7$' { return [pscustomobject]@{ Class = 'everyone'; Name = 'Anonymous' } }
        '^S-1-5-32-546$' { return [pscustomobject]@{ Class = 'everyone'; Name = 'Guests' } }
        '^S-1-5-21-[\d-]+-501$' { return [pscustomobject]@{ Class = 'everyone'; Name = 'Guest' } }
        '^S-1-5-21-[\d-]+-514$' { return [pscustomobject]@{ Class = 'everyone'; Name = 'Domain Guests' } }
        '^S-1-5-11$' { return [pscustomobject]@{ Class = 'account'; Name = 'Authenticated Users' } }
        '^S-1-5-32-545$' { return [pscustomobject]@{ Class = 'account'; Name = 'Users' } }
        '^S-1-5-21-[\d-]+-513$' { return [pscustomobject]@{ Class = 'account'; Name = 'Domain Users' } }
        '^S-1-5-2$' { return [pscustomobject]@{ Class = 'account'; Name = 'Network' } }
    }
}

# What an access mask allows: 3 full control, 2 change (it can write or delete), 1 read, 0 nothing of these.
function Get-RightLevel {
    param([int64]$Mask)
    # Generic all, or every bit of full control.
    if (($Mask -band 268435456) -ne 0 -or ($Mask -band 2032127) -eq 2032127) { return 3 }
    # Generic write, or one of: write data, append, write extended attributes, delete child, delete.
    if (($Mask -band 1073741824) -ne 0 -or ($Mask -band 65622) -ne 0) { return 2 }
    # Generic read or execute, or one of: read data, execute.
    if (($Mask -band 2147483648) -ne 0 -or ($Mask -band 536870912) -ne 0 -or ($Mask -band 33) -ne 0) { return 1 }
    0
}
$levelNames = @{ 1 = 'read'; 2 = 'change'; 3 = 'full control' }

# The broad accounts among a list of permissions (each an identifier and a mask), with the most each may do.
function Get-BroadAccess {
    param($Entries)
    $best = @{}
    foreach ($entry in @($Entries)) {
        $account = Get-BroadAccount $entry.Sid
        if ($null -eq $account) { continue }
        $level = Get-RightLevel $entry.Mask
        if ($level -eq 0) { continue }
        if (-not $best.ContainsKey($account.Name) -or $best[$account.Name].Level -lt $level) {
            $best[$account.Name] = [pscustomobject]@{ Name = $account.Name; Class = $account.Class; Level = $level }
        }
    }
    @($best.Values | Sort-Object -Property @{ Expression = { if ($_.Class -eq 'everyone') { 0 } else { 1 } } }, Name)
}

function Format-Access {
    param($Access)
    if (@($Access).Count -eq 0) { return 'none of them' }
    (@($Access) | ForEach-Object { '{0}: {1}' -f $_.Name, $levelNames[$_.Level] }) -join '; '
}

$shares = $null
try {
    $shares = @(Get-SmbShare -ErrorAction Stop | Where-Object { -not $_.Special -and [string]$_.ShareType -eq 'FileSystemDirectory' } | Sort-Object -Property Name)
} catch {
    Write-Output ('Result: the shares cannot be listed, so nothing is shared now or the Server service is not running. Windows says: {0}' -f $_.Exception.Message.Trim())
    exit 0
}
if ($shares.Count -eq 0) {
    Write-Output 'Result: this computer shares no folder (Windows'' administrative shares are not counted).'
    exit 0
}

# Shares Windows makes itself, which everybody may read by design.
$windowsOwn = 'print$', 'NETLOGON', 'SYSVOL'
$mask32 = [int64][uint32]::MaxValue

$rows = New-Object System.Collections.Generic.List[object]
foreach ($share in $shares) {
    # The share's own permissions, from its security descriptor.
    $shareEntries = @()
    $noShareAcl = $false
    if ($share.SecurityDescriptor) {
        $descriptor = New-Object System.Security.AccessControl.RawSecurityDescriptor ([string]$share.SecurityDescriptor)
        if ($null -eq $descriptor.DiscretionaryAcl) {
            $noShareAcl = $true
        } else {
            $shareEntries = @($descriptor.DiscretionaryAcl | Where-Object { [string]$_.AceType -eq 'AccessAllowed' } | ForEach-Object {
                    [pscustomobject]@{ Sid = $_.SecurityIdentifier.Value; Mask = ([int64]$_.AccessMask -band $mask32) }
                })
        }
    } else {
        $noShareAcl = $true
    }
    # A share without any permission list lets everybody do everything.
    if ($noShareAcl) { $shareEntries = @([pscustomobject]@{ Sid = 'S-1-1-0'; Mask = [int64]2032127 }) }
    $shareAccess = @(Get-BroadAccess $shareEntries)

    # The permissions of the folder behind it.
    $folderAccess = @()
    $folderState = 'read'
    $path = [string]$share.Path
    if (-not $path -or -not (Test-Path -LiteralPath $path)) {
        $folderState = 'gone'
    } else {
        try {
            $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
            $folderEntries = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { [string]$_.AccessControlType -eq 'Allow' } | ForEach-Object {
                    [pscustomobject]@{ Sid = $_.IdentityReference.Value; Mask = ([int64][int]$_.FileSystemRights -band $mask32) }
                })
            $folderAccess = @(Get-BroadAccess $folderEntries)
        } catch {
            $folderState = 'unreadable'
        }
    }

    $shareEveryone = @($shareAccess | Where-Object { $_.Class -eq 'everyone' })
    $folderEveryone = @($folderAccess | Where-Object { $_.Class -eq 'everyone' })
    $shareTop = [int](($shareAccess | Measure-Object -Property Level -Maximum).Maximum)
    $verdict = 'restricted'
    $finding = $false
    if ($shareAccess.Count -eq 0) {
        $verdict = 'restricted: the share lets in named accounts only'
    } elseif ($folderState -eq 'gone') {
        $verdict = 'dead: the shared folder is gone'
    } elseif ($windowsOwn -contains $share.Name -and $shareTop -le 1) {
        $verdict = 'made by Windows, readable by design'
    } elseif ($folderState -eq 'unreadable') {
        if ($shareEveryone.Count -gt 0) {
            $verdict = 'OPEN TO EVERYONE as far as can be seen: the folder''s permissions could not be read'
            $finding = $true
        } else {
            $verdict = 'open to everyone with an account, as far as can be seen'
        }
    } elseif ($folderAccess.Count -eq 0) {
        $verdict = 'restricted: the folder lets in named accounts only'
    } elseif ($shareEveryone.Count -gt 0 -and $folderEveryone.Count -gt 0) {
        $verdict = 'OPEN TO EVERYONE'
        $finding = $true
    } else {
        $verdict = 'open to everyone with an account'
    }
    $rows.Add([pscustomobject]@{
            Share           = $share.Name
            Path            = $path
            'Share lets in' = Format-Access $shareAccess
            'Folder lets in' = switch ($folderState) { 'gone' { 'the folder is gone' } 'unreadable' { 'could not be read' } default { Format-Access $folderAccess } }
            Verdict         = $verdict
            Finding         = $finding
        })
}

Write-Output '== Shared folders, and whom their permissions let in beyond named accounts =='
Write-Table @($rows | Select-Object -First 200 | Select-Object -Property Share, Path, 'Share lets in', 'Folder lets in', Verdict)
if ($rows.Count -gt 200) { Write-Output ('... and {0} more shares.' -f ($rows.Count - 200)) }
Write-Output ''
Write-Output 'A share is open to everyone when the share and the folder both let in Everyone, Anonymous or Guests.'
Write-Output ''

$open = @($rows | Where-Object { $_.Finding })
$accounts = @($rows | Where-Object { $_.Verdict -like 'open to everyone with an account*' })
$checked = if ($rows.Count -eq 1) { '1 share' } else { '{0} shares' -f $rows.Count }
$also = if ($accounts.Count -gt 0) { ' Open to everyone with an account: {0}.' -f (($accounts | ForEach-Object { $_.Share }) -join ', ') } else { '' }
if ($open.Count -gt 0) {
    $verb = if ($open.Count -eq 1) { 'is' } else { 'are' }
    Write-Output ('Result: {0} of {1} {2} open to everyone: {3}.{4}' -f $open.Count, $checked, $verb, (($open | ForEach-Object { $_.Share }) -join ', '), $also)
    exit 1
}
Write-Output ('Result: no share is open to everyone ({0} checked).{1}' -f $checked, $also)
exit 0
