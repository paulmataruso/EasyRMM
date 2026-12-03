Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Smb
    $where = Resolve-NtfsPath ([string]$p.path)
    $acl = Get-Acl -LiteralPath $where.path
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($acl.GetAccessRules($true, $true, [System.Security.Principal.NTAccount]) | Select-Object -First 300)) {
        $rows.Add((Convert-AceRow $r))
    }
    Write-Result $true ([ordered]@{
        path = $where.path
        share = $where.share
        owner = [string]$acl.Owner
        inheritanceBlocked = [bool]$acl.AreAccessRulesProtected
        entries = $rows.ToArray()
    }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the folder permissions failed: ' + $_.Exception.GetType().Name)
}
