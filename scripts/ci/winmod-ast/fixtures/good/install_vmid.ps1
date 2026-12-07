Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$r = Invoke-Command -VMId $p.vmId -Credential $p.c -ScriptBlock { param($a) $a } -ArgumentList 'x', @{}
Install-Thing -Token 'literal-only'
