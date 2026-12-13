Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json

# A value thrown away with $null = is not kept, so a later $null in a string is not a parameter value.
function Join-Fixed([string]$Sub) {
    $path = 'SOFTWARE\Fixed'
    if ($null -ne $Sub -and $Sub -ne '') { $path = $path + '\' + 'part' }
    return $path
}
try {
    $null = Get-Item -LiteralPath ([string]$p.path) -ErrorAction SilentlyContinue
    $text = 'none: ' + [string]$null
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject ([ordered]@{ ok = $true; version = 1; data = $text; at = (Join-Fixed '') }) -Compress))
} catch {
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 {"ok":false,"version":1}')
}
