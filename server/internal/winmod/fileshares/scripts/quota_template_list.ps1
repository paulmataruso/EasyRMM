Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Fsrm
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($t in @(Get-FsrmQuotaTemplate -ErrorAction Stop | Select-Object -First 200)) {
        $rows.Add([ordered]@{
            name = [string](Get-Prop $t 'Name')
            description = [string](Get-Prop $t 'Description')
            sizeBytes = [int64](Get-Prop $t 'Size')
            soft = [bool](Get-Prop $t 'SoftLimit')
        })
    }
    Write-Result $true ([ordered]@{ templates = $rows.ToArray() }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the quota templates failed: ' + $_.Exception.GetType().Name)
}
