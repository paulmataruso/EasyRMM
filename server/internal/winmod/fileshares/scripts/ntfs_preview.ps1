Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Smb
    $where = Resolve-NtfsPath ([string]$p.path)
    # The bound of ADR-0076: 100,000 items or 30 seconds.
    $n = Measure-Tree $where.path 100000 30
    Write-Result $true ([ordered]@{ path = $where.path; items = $n.items; atLeast = $n.atLeast }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Counting the items under the folder failed: ' + $_.Exception.GetType().Name)
}
