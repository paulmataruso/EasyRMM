<#
.SYNOPSIS
Lists the shared folders of this computer with their share permissions and the NTFS permissions on each shared folder.

.DESCRIPTION
EasyRMM built-in script win.server.share-permissions. Read-only.
Exit code 0: the shares were listed; also when the computer shares no folder besides the administrative shares.
Exit code 1: Windows did not give the list of shares.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# The most shares described, and the most NTFS entries listed for one folder.
$maxShares = 50
$maxEntries = 40

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Reason {
    param($ErrorRecord)
    ("$($ErrorRecord.Exception.Message)" -replace '\s+', ' ').Trim()
}

function Format-Rights {
    # NTFS rights in the words of the Security tab. Entries that only pass on to what is below are often stored as
    # "generic" rights, which have no name of their own.
    param([System.Security.AccessControl.FileSystemRights]$Rights)
    $generic = @{
        '10000000' = 'Full control'
        'E0010000' = 'Modify'
        'A0000000' = 'Read and execute'
        '80000000' = 'Read'
        '40000000' = 'Write'
        'C0000000' = 'Read and write'
    }
    $value = '{0:X8}' -f [int]$Rights
    if ($generic.ContainsKey($value)) { return $generic[$value] }
    # Every entry that allows anything carries Synchronize; it says nothing.
    $names = @("$Rights" -split ',\s*' | Where-Object { $_ -ne 'Synchronize' })
    $text = $names -join ', '
    switch ($text) {
        'FullControl' { 'Full control' }
        'ReadAndExecute' { 'Read and execute' }
        'Modify' { 'Modify' }
        'Read' { 'Read' }
        'Write' { 'Write' }
        '' { 'Synchronize' }
        default { $text }
    }
}

function Format-Scope {
    # What an NTFS entry applies to, from how it is inherited.
    param($Rule)
    $containers = ($Rule.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ContainerInherit) -ne 0
    $objects = ($Rule.InheritanceFlags -band [System.Security.AccessControl.InheritanceFlags]::ObjectInherit) -ne 0
    $only = ($Rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0
    $below = ''
    if ($containers -and $objects) { $below = 'subfolders and files' } elseif ($containers) { $below = 'subfolders' } elseif ($objects) { $below = 'files' }
    if ($below -eq '') { return 'this folder only' }
    $text = if ($only) { $below + ' only' } else { 'this folder, ' + $below }
    if (($Rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit) -ne 0) { $text += ' (one level down)' }
    $text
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

$server = Get-Service -Name 'LanmanServer' -ErrorAction SilentlyContinue
if ($null -eq $server -or $server.Status -ne 'Running' -or -not (Get-Command -Name Get-SmbShare -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: the Server service is not running on this computer, so it shares no folder.'
    exit 0
}

try {
    $all = @(Invoke-Question 'Get-SmbShare')
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the shares' 'so they could not be listed' }
} catch {
    Write-Output ('Result: Windows did not give the list of shares: {0}' -f (Get-Reason $_))
    exit 1
}
# Left out: the administrative shares (C$, ADMIN$, IPC$), which Windows marks as special, and what is not a folder.
$shares = @($all | Where-Object { -not $_.Special -and "$($_.ShareType)" -eq 'FileSystemDirectory' -and "$($_.Path)" -ne '' } | Sort-Object -Property Name)
if ($shares.Count -eq 0) {
    Write-Output ('Result: this computer shares no folder besides its {0} administrative shares.' -f @($all | Where-Object { $_.Special }).Count)
    exit 0
}

Write-Output '== Shared folders =='
$overview = @($shares | ForEach-Object {
    [pscustomobject]@{
        Share                      = $_.Name
        Folder                     = $_.Path
        'Access-based enumeration' = if ("$($_.FolderEnumerationMode)" -eq 'AccessBased') { 'on' } else { 'off' }
        Encryption                 = if ($_.EncryptData) { 'on' } else { 'off' }
        Description                = $_.Description
    }
})
Write-Table $overview
Write-Output ''

$missing = @()
foreach ($share in ($shares | Select-Object -First $maxShares)) {
    Write-Output ('== {0} ({1}) ==' -f $share.Name, $share.Path)
    Write-Output 'Share permissions:'
    try {
        $scope = "$($share.ScopeName)"
        if ($scope -ne '' -and $scope -ne '*') {
            $access = @(Invoke-Question 'Get-SmbShareAccess' @{ Name = $share.Name; ScopeName = $scope } 30)
        } else {
            $access = @(Invoke-Question 'Get-SmbShareAccess' @{ Name = $share.Name } 30)
        }
        if ($script:NoAnswer) { Exit-NoAnswer ('asked for the permissions of the share {0}' -f $share.Name) 'so the shares could not be fully described' }
        if ($access.Count -eq 0) {
            Write-Output '  none: nobody may connect'
        } else {
            Write-Table @($access | ForEach-Object { [pscustomobject]@{ Account = $_.AccountName; Access = "$($_.AccessControlType)"; Right = "$($_.AccessRight)" } }) | ForEach-Object { '  ' + $_ }
        }
    } catch {
        Write-Output ('  could not be read: {0}' -f (Get-Reason $_))
    }

    Write-Output 'NTFS permissions on the folder itself:'
    if (-not (Test-Path -LiteralPath $share.Path -PathType Container)) {
        Write-Output '  THE FOLDER DOES NOT EXIST'
        $missing += $share.Name
    } else {
        try {
            $rules = @((Get-Acl -LiteralPath $share.Path).Access)
            if ($rules.Count -eq 0) {
                Write-Output '  none: nobody has access'
            } else {
                $ntfs = @($rules | Select-Object -First $maxEntries | ForEach-Object {
                    [pscustomobject]@{
                        Account      = "$($_.IdentityReference)"
                        Access       = "$($_.AccessControlType)"
                        Rights       = Format-Rights $_.FileSystemRights
                        'Applies to' = Format-Scope $_
                        Inherited    = if ($_.IsInherited) { 'yes' } else { 'no' }
                    }
                })
                Write-Table $ntfs | ForEach-Object { '  ' + $_ }
                if ($rules.Count -gt $maxEntries) { Write-Output ('  ... and {0} more entries.' -f ($rules.Count - $maxEntries)) }
            }
        } catch {
            Write-Output ('  could not be read: {0}' -f (Get-Reason $_))
        }
    }
    Write-Output ''
}
if ($shares.Count -gt $maxShares) {
    Write-Output ('{0} more shares are in the list above and are not described.' -f ($shares.Count - $maxShares))
    Write-Output ''
}

$enumeration = @($shares | Where-Object { "$($_.FolderEnumerationMode)" -eq 'AccessBased' }).Count
$encrypted = @($shares | Where-Object { $_.EncryptData }).Count
$names = ($shares | Select-Object -First 8 | ForEach-Object { $_.Name }) -join ', '
if ($shares.Count -gt 8) { $names += ' and {0} more' -f ($shares.Count - 8) }
$result = 'Result: {0} shared folders ({1}); access-based enumeration is on for {2}, encryption for {3}.' -f $shares.Count, $names, $enumeration, $encrypted
if ($missing.Count -gt 0) { $result += ' ATTENTION: the folder of {0} does not exist.' -f ($missing -join ', ') }
Write-Output $result
exit 0
