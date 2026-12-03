Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Smb
    $where = Resolve-NtfsPath ([string]$p.path)
    $sid = Resolve-AccountSid ([string]$p.account)
    $tree = Measure-Tree $where.path 100000 30
    if ($tree.atLeast -and -not [bool](Get-Prop $p 'largeTree')) {
        Stop-Result 'large_tree' 'The folder holds 100,000 items or more, and Windows rewrites every one of them. Confirm the large change to go on.'
    }
    $acl = Get-Acl -LiteralPath $where.path
    $before = [string]$acl.GetSecurityDescriptorSddlForm([System.Security.AccessControl.AccessControlSections]'Access, Owner')
    $mine = @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $sid.Value })
    if ($mine.Count -eq 0) { Stop-Result 'entry_not_found' 'This account has no entry of its own on the folder; entries it inherits are removed where they are set.' }
    $acl.PurgeAccessRules($sid)
    if (-not (Test-KeepsCoreAccess $acl)) {
        Stop-Result 'would_lock_out' 'This would take Full Control from SYSTEM or the Administrators.'
    }
    Set-Acl -LiteralPath $where.path -AclObject $acl
    Write-Result $true ([ordered]@{ done = $true; previousSddl = $before }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Removing the folder permission failed: ' + $_.Exception.GetType().Name)
}
