Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Fsrm
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($q in @(Get-FsrmQuota -ErrorAction Stop | Select-Object -First 300)) {
        $size = [int64](Get-Prop $q 'Size')
        $usage = [int64](Get-Prop $q 'Usage')
        $pct = 0
        if ($size -gt 0) { $pct = [int][math]::Round(100.0 * $usage / $size) }
        $rows.Add([ordered]@{
            path = [string](Get-Prop $q 'Path')
            sizeBytes = $size
            usageBytes = $usage
            percentUsed = $pct
            soft = [bool](Get-Prop $q 'SoftLimit')
            disabled = [bool](Get-Prop $q 'Disabled')
            template = [string](Get-Prop $q 'Template')
        })
    }
    Write-Result $true ([ordered]@{ quotas = $rows.ToArray() }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the quotas failed: ' + $_.Exception.GetType().Name)
}
