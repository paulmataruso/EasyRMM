<#
.SYNOPSIS
Lists the computer's environment variables, and the entries of its PATH one by one with a mark on those that do not exist.

.DESCRIPTION
EasyRMM built-in script win.system.environment-variables. Read-only.
Shows the variables that are set for the whole computer, as they are stored (with the variables they refer to not
yet filled in); a user's own variables are not shown. A variable whose name suggests a secret (password, token,
key) is listed without its value.
Exit code 0 always, unless the registry cannot be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

# Names that suggest the value is a secret: it is not printed.
$secret = '(?i)passw|pwd|secret|token|credential|api[_-]?key|private|connectionstring|(^|[_-])key($|[_-])|(^|[_-])auth($|[_-])'

$key = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
$names = @($key.GetValueNames() | Where-Object { $_ } | Sort-Object)
$path = ''
$hidden = 0
$rows = @(foreach ($name in $names) {
        # As stored: %SystemRoot% stays %SystemRoot%.
        $value = "$($key.GetValue($name, '', 'DoNotExpandEnvironmentNames'))"
        if ($name -eq 'Path') {
            $path = $value
            $shown = '(listed below, one entry on a line)'
        } elseif ($name -match $secret) {
            $hidden++
            $shown = '(not shown: the name suggests a secret)'
        } elseif ($value.Length -gt 200) {
            $shown = '{0} ... ({1} characters in all)' -f (ConvertTo-Ascii $value.Substring(0, 200)), $value.Length
        } else {
            $shown = ConvertTo-Ascii $value
        }
        [pscustomobject]@{ Name = ConvertTo-Ascii $name; Value = $shown }
    })

Write-Output '== Environment variables of the computer =='
if ($rows.Count -eq 0) { Write-Output 'None.' } else { Write-Table $rows }
Write-Output ''

# PATH: each entry as stored, and whether the folder it names is there.
$entries = @($path -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$seen = @{}
$number = 0
$pathRows = @(foreach ($entry in $entries) {
        $number++
        $folder = [Environment]::ExpandEnvironmentVariables($entry.Trim('"')).TrimEnd('\')
        $same = $folder.ToLowerInvariant()
        if ($seen.ContainsKey($same)) {
            $state = 'duplicate of {0}' -f $seen[$same]
        } else {
            $seen[$same] = $number
            if ($folder -like '\\*') { $state = 'not checked: on the network' }
            elseif ($folder -like '*%*') { $state = 'not checked: names a variable that is not set for the computer' }
            elseif ([System.IO.Directory]::Exists($folder + '\')) { $state = 'ok' }
            else { $state = 'MISSING' }
        }
        [pscustomobject]@{ '#' = $number; Entry = ConvertTo-Ascii $entry; State = $state }
    })

Write-Output ('== PATH of the computer: {0} entries, {1} characters ==' -f $pathRows.Count, $path.Length)
if ($pathRows.Count -eq 0) { Write-Output 'Empty.' } else { Write-Table $pathRows }
Write-Output ''

$missing = @($pathRows | Where-Object { $_.State -eq 'MISSING' })
$duplicates = @($pathRows | Where-Object { $_.State -like 'duplicate*' }).Count
$findings = if ($missing.Count -gt 0) { 'missing: {0} ({1})' -f $missing.Count, (($missing | ForEach-Object { $_.Entry }) -join ', ') } else { 'none missing' }
if ($duplicates -gt 0) { $findings += '; duplicates: {0}' -f $duplicates }
$notShown = if ($hidden -gt 0) { ' Values not shown because the name suggests a secret: {0}.' -f $hidden } else { '' }
Write-Output ('Result: variables of the computer: {0}; entries in PATH: {1}, {2}.{3}' -f $rows.Count, $pathRows.Count, $findings, $notShown)
exit 0
