<#
.SYNOPSIS
Empties the computer's DNS cache, so that names are looked up again.

.DESCRIPTION
EasyRMM built-in script win.network.flush-dns-cache. Changes the computer: the DNS client's cache is emptied.
Nothing else is touched, and no restart is needed. With -WhatIf it only says what it would do.
Exit code 0: the cache was emptied (or would be). Exit code 1: Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'

$before = @(Get-DnsClientCache -ErrorAction SilentlyContinue).Count
Write-Output ('Names in the DNS cache: {0}' -f $before)

if ($PSCmdlet.ShouldProcess('the DNS client cache', 'empty')) {
    try {
        Clear-DnsClientCache
    } catch {
        Write-Output ('Result: the DNS cache was NOT emptied: {0}' -f $_.Exception.Message)
        exit 1
    }
    $after = @(Get-DnsClientCache -ErrorAction SilentlyContinue).Count
    Write-Output ('Names in the DNS cache now: {0}' -f $after)
    Write-Output 'Result: the DNS cache was emptied.'
} else {
    Write-Output 'Result: nothing was changed (dry run).'
}
exit 0
