# expect: background
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Start-ThreadJob -ScriptBlock { 1 }
