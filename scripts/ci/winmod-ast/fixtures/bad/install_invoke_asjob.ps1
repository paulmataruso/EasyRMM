# expect: guest-session
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Invoke-Command -VMId $p.vmId -AsJob -ScriptBlock { 1 }
