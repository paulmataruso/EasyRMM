Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Fsrm
    $where = Resolve-NtfsPath ([string]$p.path)
    $size = [int64]$p.sizeMB * 1048576
    $soft = [bool](Get-Prop $p 'soft')
    $current = Get-FsrmQuota -Path $where.path -ErrorAction SilentlyContinue
    $own = ($null -ne $current -and [string]$current.Path -ieq $where.path)
    $used = 0
    if ($own) { $used = [int64](Get-Prop $current 'Usage') }
    if (-not $soft -and $used -gt $size -and -not [bool](Get-Prop $p 'belowUsage')) {
        Stop-Result 'below_usage' 'The folder already holds more than this hard limit; writes would stop at once. Confirm to go on.'
    }
    if ($own) {
        Set-FsrmQuota -Path $where.path -Size $size -SoftLimit:$soft
    } else {
        New-FsrmQuota -Path $where.path -Size $size -SoftLimit:$soft | Out-Null
    }
    Write-Result $true ([ordered]@{ done = $true }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Setting the quota failed: ' + $_.Exception.GetType().Name)
}
