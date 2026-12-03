<#
.SYNOPSIS
Removes one Store app, by its exact package name, for every user and from what new users get.

.DESCRIPTION
EasyRMM built-in script win.software.remove-store-app. Changes the computer: the app is removed for every user who
has it, and is no longer provisioned for new users. The users' data of the app goes with it. Nothing is restarted.
Refused: frameworks, apps that Windows marks as part of itself or as not removable, and the Store and App Installer.
With -WhatIf it only says what it would remove.
Exit code 0: the app is removed, or would be. Exit code 1: no app has the name, it is refused, or a removal failed.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Loading a module is not a change: without this, a dry run would announce every alias the modules define.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name Appx, Dism -ErrorAction SilentlyContinue
    $WhatIfPreference = $true
}

function Invoke-Bounded {
    # Runs a script block on a second thread and waits for it no longer than the limit. The Store commands go through
    # Windows' servicing stack, which can stop answering; then the script ends with a Result line instead of waiting
    # for its whole timeout. A change (-Change) that is still running is left to run, and the script says so.
    param([scriptblock]$Script, [object[]]$Arguments = @(), [int]$Seconds = 120, [string]$What, [switch]$Change)
    $shell = [powershell]::Create()
    [void]$shell.AddScript($Script)
    foreach ($argument in $Arguments) { [void]$shell.AddArgument($argument) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        if ($Change) {
            Write-Output ('Result: Windows had not finished {0} after {1} minutes and was left to go on. Look at the computer; the outcome is not known.' -f $What, [math]::Round($Seconds / 60))
        } else {
            Write-Output ('Result: Windows did not answer in {0} seconds when asked for {1}. Nothing was changed; its app service may be stuck.' -f $Seconds, $What)
        }
        exit 1
    }
    try {
        $result = $shell.EndInvoke($pending)
        # A change that reported an error without stopping did not work.
        if ($Change -and $shell.Streams.Error.Count -gt 0) { throw $shell.Streams.Error[0].Exception }
        $result
    } catch {
        if ($null -ne $_.Exception.InnerException) { throw $_.Exception.InnerException } else { throw }
    } finally {
        $shell.Dispose()
    }
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-InstalledUser {
    # The users who have the package installed; the SYSTEM account only holds a copy ready for them.
    param($Package)
    @($Package.PackageUserInformation | Where-Object {
            "$($_.InstallState)" -eq 'Installed' -and "$($_.UserSecurityId.Sid)" -notmatch '^S-1-5-(18|19|20)$'
        })
}

# The name is only compared with the names Windows has; it is never part of a command.
if ($Name -notmatch '\A[A-Za-z0-9][A-Za-z0-9.-]{1,99}\z') {
    Write-Output 'Result: nothing was removed: -Name must be the exact package name of the app, such as Microsoft.BingNews (letters, digits, dots and dashes), as "Store apps" lists it.'
    exit 1
}
if (-not (Get-Command -Name Get-AppxPackage -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: nothing was removed: this edition of Windows has no Store apps (its Appx commands are missing).'
    exit 1
}

$all = @(Invoke-Bounded -Script { Get-AppxPackage -AllUsers } -What 'the list of Store apps')
$packages = @($all | Where-Object { $_.Name -eq $Name })
$provisioned = @()
$allProvisioned = @()
$canProvision = [bool](Get-Command -Name Get-AppxProvisionedPackage -ErrorAction SilentlyContinue)
if ($canProvision) {
    $allProvisioned = @(Invoke-Bounded -Script { $ErrorActionPreference = 'Stop'; Get-AppxProvisionedPackage -Online } -What 'the apps for new users')
    $provisioned = @($allProvisioned | Where-Object { "$($_.DisplayName)" -eq $Name })
}

if ($packages.Count -eq 0 -and $provisioned.Count -eq 0) {
    $near = @(@($all | Where-Object { -not $_.IsFramework } | ForEach-Object { $_.Name }) + @($allProvisioned | ForEach-Object { "$($_.DisplayName)" }) |
            Where-Object { $_.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 } | Sort-Object -Unique)
    if ($near.Count -gt 0) {
        Write-Output '== Apps with that text in the name =='
        $near | Select-Object -First 30 | ForEach-Object { Write-Output $_ }
        if ($near.Count -gt 30) { Write-Output ('... and {0} more.' -f ($near.Count - 30)) }
        Write-Output ''
    }
    Write-Output ('Result: nothing was removed: no Store app has the exact package name {0}; apps with that text in the name: {1}.' -f $Name, $near.Count)
    exit 1
}

Write-Output '== App =='
if ($packages.Count -gt 0) {
    Write-Table ($packages | ForEach-Object {
            [pscustomobject]@{
                Name         = $_.Name
                Version      = "$($_.Version)"
                Architecture = "$($_.Architecture)".ToLowerInvariant()
                Users        = @(Get-InstalledUser $_).Count
                Kind         = if ($_.IsFramework) { 'framework' } elseif ("$($_.SignatureKind)" -eq 'System') { 'part of Windows' } elseif ($_.NonRemovable) { 'not removable' } else { 'app' }
            }
        })
} else {
    Write-Output 'No user has it installed.'
}
Write-Output ('Provisioned for new users: {0}' -f $(if ($provisioned.Count -gt 0) { 'yes, version ' + (($provisioned | ForEach-Object { "$($_.Version)" }) -join ', ') } else { 'no' }))
Write-Output ''

# What this script does not remove, whoever asks.
$refusal = ''
if (@('Microsoft.WindowsStore', 'Microsoft.StorePurchaseApp', 'Microsoft.DesktopAppInstaller') -contains $Name) {
    $refusal = 'the Store and App Installer are what apps, and winget, are installed and updated with'
} elseif (@($packages | Where-Object { $_.IsFramework }).Count -gt 0) {
    $refusal = 'it is a framework that other apps need'
} elseif (@($packages | Where-Object { "$($_.SignatureKind)" -eq 'System' }).Count -gt 0) {
    $refusal = 'Windows marks it as a part of itself'
} elseif (@($packages | Where-Object { $_.NonRemovable }).Count -gt 0) {
    $refusal = 'Windows marks it as not removable'
}
if ($refusal -ne '') {
    Write-Output ('Result: nothing was removed: {0} is refused: {1}.' -f $Name, $refusal)
    exit 1
}

$userCount = @($packages | ForEach-Object { Get-InstalledUser $_ } | ForEach-Object { "$($_.UserSecurityId.Sid)" } | Sort-Object -Unique).Count
$failures = @()

# First what new users get, then what the users have.
foreach ($item in $provisioned) {
    if ($PSCmdlet.ShouldProcess(('{0} (provisioned for new users)' -f $item.PackageName), 'remove')) {
        try {
            $null = Invoke-Bounded -Script { param($PackageName) $ErrorActionPreference = 'Stop'; Remove-AppxProvisionedPackage -Online -PackageName $PackageName } -Arguments @($item.PackageName) -Seconds 600 -What ('the removal of ' + $item.PackageName) -Change
            Write-Output ('Removed from what new users get: {0}' -f $item.PackageName)
        } catch {
            $failures += 'provisioned package {0}: {1}' -f $item.PackageName, $_.Exception.Message.Trim()
        }
    }
}
$forAll = (Get-Command -Name Remove-AppxPackage).Parameters.ContainsKey('AllUsers')
foreach ($package in $packages) {
    if ($PSCmdlet.ShouldProcess(('{0} (for every user)' -f $package.PackageFullName), 'remove')) {
        try {
            if ($forAll) {
                $null = Invoke-Bounded -Script { param($FullName) $ErrorActionPreference = 'Stop'; Remove-AppxPackage -Package $FullName -AllUsers } -Arguments @($package.PackageFullName) -Seconds 600 -What ('the removal of ' + $package.PackageFullName) -Change
            } else {
                # Windows versions before 1803 remove an app user by user.
                foreach ($user in @(Get-InstalledUser $package)) {
                    Remove-AppxPackage -Package $package.PackageFullName -User "$($user.UserSecurityId.Sid)" -ErrorAction Stop
                }
            }
            Write-Output ('Removed for every user: {0}' -f $package.PackageFullName)
        } catch {
            $failures += 'package {0}: {1}' -f $package.PackageFullName, $_.Exception.Message.Trim()
        }
    }
}

if ($WhatIfPreference) {
    Write-Output ('Result: nothing was changed (dry run): {0} would be removed for every user (users who have it: {1}) and from what new users get ({2}).' -f
        $Name, $userCount, $(if ($provisioned.Count -gt 0) { 'it is provisioned' } else { 'it is not provisioned' }))
    exit 0
}

# Look again: is it gone?
$stillUsers = @(Invoke-Bounded -Script { Get-AppxPackage -AllUsers } -What 'the list of Store apps' | Where-Object { $_.Name -eq $Name } | ForEach-Object { Get-InstalledUser $_ }).Count
$stillProvisioned = 0
if ($canProvision) { $stillProvisioned = @(Invoke-Bounded -Script { Get-AppxProvisionedPackage -Online } -What 'the apps for new users' | Where-Object { "$($_.DisplayName)" -eq $Name }).Count }
Write-Output ''
if ($failures.Count -gt 0 -or $stillUsers -gt 0 -or $stillProvisioned -gt 0) {
    $failures | ForEach-Object { Write-Output ('Failed: {0}' -f ($_ -replace '\s+', ' ')) }
    Write-Output ('Result: {0} was not removed completely: users who still have it: {1}; still provisioned for new users: {2}.' -f
        $Name, $stillUsers, $(if ($stillProvisioned -gt 0) { 'yes' } else { 'no' }))
    exit 1
}
Write-Output ('Result: {0} was removed for every user (users who had it: {1}), and {2}.' -f
    $Name, $userCount, $(if ($provisioned.Count -gt 0) { 'new users no longer get it' } else { 'it was not provisioned for new users' }))
exit 0
