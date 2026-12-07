# expect: guest-session
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$s = New-PSSession -VMId $p.vmId -Credential $p.c
