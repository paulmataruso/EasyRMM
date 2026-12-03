Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Fsrm
    $where = Resolve-NtfsPath ([string]$p.path)
    $template = [string](Get-Prop $p 'template')
    $size = [int64](Get-Prop $p 'sizeMB') * 1048576
    $soft = [bool](Get-Prop $p 'soft')
    if ($template -ne '' -and $null -eq (Get-FsrmQuotaTemplate -Name $template -ErrorAction SilentlyContinue)) { Stop-Result 'template_not_found' 'There is no quota template of this name.' }
    $current = Get-FsrmQuota -Path $where.path -ErrorAction SilentlyContinue
    $own = ($null -ne $current -and [string]$current.Path -ieq $where.path)
    $used = 0
    if ($own) { $used = [int64](Get-Prop $current 'Usage') }
    if ($template -eq '' -and -not $soft -and $used -gt $size -and -not [bool](Get-Prop $p 'belowUsage')) {
        Stop-Result 'below_usage' 'The folder already holds more than this hard limit; writes would stop at once. Confirm to go on.'
    }
    if ($template -ne '') {
        if ($own) { Set-FsrmQuota -Path $where.path -Template $template } else { New-FsrmQuota -Path $where.path -Template $template | Out-Null }
    } elseif ($own) {
        Set-FsrmQuota -Path $where.path -Size $size -SoftLimit:$soft
    } else {
        New-FsrmQuota -Path $where.path -Size $size -SoftLimit:$soft | Out-Null
    }
    Write-Result $true ([ordered]@{ done = $true }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Setting the quota failed: ' + $_.Exception.GetType().Name)
}
