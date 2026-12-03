Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Fsrm
    $where = Resolve-NtfsPath ([string]$p.path)
    $current = Get-FsrmQuota -Path $where.path -ErrorAction SilentlyContinue
    if ($null -eq $current -or [string]$current.Path -ine $where.path) { Stop-Result 'quota_not_found' 'This folder has no quota of its own.' }
    # The data stays; only the limit goes.
    Remove-FsrmQuota -Path $where.path -Confirm:$false
    Write-Result $true ([ordered]@{ done = $true }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Removing the quota failed: ' + $_.Exception.GetType().Name)
}
