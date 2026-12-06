# expect: background
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
Copy-VHD -Path 'C:\a.vhdx' -DestinationPath 'C:\b.vhdx' -AsJob
