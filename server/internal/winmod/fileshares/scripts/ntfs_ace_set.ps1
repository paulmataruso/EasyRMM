Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Smb
    $where = Resolve-NtfsPath ([string]$p.path)
    $sid = Resolve-AccountSid ([string]$p.account)
    $kind = [System.Security.AccessControl.AccessControlType]([string]$p.type)
    $rights = [System.Security.AccessControl.FileSystemRights]([string]$p.right)
    $inherit = [System.Security.AccessControl.InheritanceFlags]::None
    switch ([string]$p.appliesTo) {
        'folder_subfolders_files' { $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit' }
        'folder_subfolders' { $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit }
        'folder_files' { $inherit = [System.Security.AccessControl.InheritanceFlags]::ObjectInherit }
    }
    $tree = Measure-Tree $where.path 100000 30
    if ($tree.atLeast -and -not [bool](Get-Prop $p 'largeTree')) {
        Stop-Result 'large_tree' 'The folder holds 100,000 items or more, and Windows rewrites every one of them. Confirm the large change to go on.'
    }
    $acl = Get-Acl -LiteralPath $where.path
    $before = [string]$acl.GetSecurityDescriptorSddlForm([System.Security.AccessControl.AccessControlSections]'Access, Owner')
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $rights, $inherit, [System.Security.AccessControl.PropagationFlags]::None, $kind)
    $acl.AddAccessRule($rule)
    if (-not (Test-KeepsCoreAccess $acl)) {
        Stop-Result 'would_lock_out' 'This would take Full Control from SYSTEM or the Administrators.'
    }
    Set-Acl -LiteralPath $where.path -AclObject $acl
    Write-Result $true ([ordered]@{ done = $true; previousSddl = $before }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Changing the folder permissions failed: ' + $_.Exception.GetType().Name)
}
