# expect: guest-session
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Invoke-Command -ComputerName host1 -VMId $p.vmId -ScriptBlock { 1 }
