# EasyRMM package search (WP-S2), run by the EasyRMM agent as LocalSystem: it
# asks Chocolatey or winget which packages match a term, and prints ONE JSON
# array of at most 26 objects {id, name, version, publisher, summary, source}
# (the server keeps 25 and says when there were more). Arguments: the source,
# choco or winget; the term; for choco only, optionally the name of one of the
# computer's own enabled Chocolatey sources. The term never becomes script
# text; it is one argument of the program.
# Exit codes: 0 the array (possibly []), 1 the search failed or timed out,
# 2 the request or this computer cannot be searched; the text printed then
# says why. (Prepended: Test-AdminOnly, adminonly.ps1.)
#
# The parsers come first, so a test can run them against real output; what
# runs the search follows the marker line below.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:IdPattern = '^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$'

function New-SearchItem([string]$Id, [string]$Version, [string]$Source) {
    [ordered]@{ id = $Id; name = $Id; version = $Version; publisher = ''; summary = ''; source = $Source }
}

# ConvertFrom-ChocoSearch reads "choco search --limit-output" lines, "id|version".
function ConvertFrom-ChocoSearch([string[]]$Lines) {
    $seen = @{}
    foreach ($line in $Lines) {
        $f = ([string]$line).Trim().Split('|')
        if ($f.Count -lt 2 -or $f[0] -notmatch $script:IdPattern -or $seen.ContainsKey($f[0].ToLowerInvariant())) { continue }
        $seen[$f[0].ToLowerInvariant()] = $true
        New-SearchItem $f[0] $f[1].Trim() 'choco'
    }
}

# ConvertFrom-WingetSearch reads the table "winget search" prints: whatever a
# first run prints before it (progress bars) is skipped; the columns are found
# from the header line's positions, with a token-based reading for a row
# that a wide character pushed out of line.
function ConvertFrom-WingetSearch([string[]]$Lines) {
    # Progress bars redraw with a carriage return, so a header or row can follow
    # their last frame on one line: keep what comes after the last one.
    $Lines = @($Lines | ForEach-Object { ([string]$_).TrimEnd("`r") -split "`r" | Select-Object -Last 1 })
    $start = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^Name\s+Id\s+Version(\s|$)') { $start = $i; break }
    }
    if ($start -lt 0) { return }
    $header = $Lines[$start]
    $cols = @([regex]::Matches($header, '\S+(?: \S+)*') | ForEach-Object { $_.Index })
    $idAt = $header.IndexOf('Id')
    $verAt = $header.IndexOf('Version')
    $endAt = if ($cols.Count -gt 3) { $cols[3] } else { [int]::MaxValue }
    $seen = @{}
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        $row = ([string]$Lines[$i]).TrimEnd("`r")
        if ($row -match '^-+\s*$' -or [string]::IsNullOrWhiteSpace($row)) { continue }
        $name = ''; $id = ''; $ver = ''
        if ($row.Length -gt $verAt) {
            $name = $row.Substring(0, $idAt).Trim()
            $id = $row.Substring($idAt, $verAt - $idAt).Trim()
            $ver = $row.Substring($verAt, [Math]::Min($endAt, $row.Length) - $verAt).Trim()
        }
        if ($id -notmatch $script:IdPattern -or $ver -match '\s') {
            if ($row -match '^(?<n>.*?)\s+(?<id>[A-Za-z0-9][A-Za-z0-9._+-]*\.[A-Za-z0-9._+-]+)\s+(?<v>\S+)') {
                $name = $Matches['n'].Trim(); $id = $Matches['id']; $ver = $Matches['v']
            } else { continue }
        }
        if ($id -notmatch $script:IdPattern -or $seen.ContainsKey($id.ToLowerInvariant())) { continue }
        $seen[$id.ToLowerInvariant()] = $true
        $item = New-SearchItem $id $ver 'winget'
        if ($name) { $item.name = $name }
        $item
    }
}

# ConvertTo-SearchJson prints the first 26 items as one array.
function ConvertTo-SearchJson($Items) {
    $list = @($Items | Select-Object -First 26)
    if ($list.Count -eq 0) { return '[]' }
    return (ConvertTo-Json -InputObject $list -Compress -Depth 3)
}

# --- the search runs below this line ---

$source = $args[0]
$q = $args[1]
$feed = if ($args.Count -gt 2) { $args[2] } else { '' }

if ($source -ne 'choco' -and $source -ne 'winget') {
    Write-Output "Unknown source: $source"
    exit 2
}
if ($q -notmatch '^[A-Za-z0-9 ._+:-]{2,64}$') {
    Write-Output 'The search term must be 2 to 64 letters, digits, spaces and . _ + : -.'
    exit 2
}
if ($q -match '^-' -or $q -match ' -') {
    Write-Output 'No word of the search term may start with a dash.'
    exit 2
}
if ($feed -and ($source -ne 'choco' -or $feed -notmatch '^[A-Za-z0-9][A-Za-z0-9._ -]{0,63}$')) {
    Write-Output 'A source name applies to Chocolatey only, and must be a plain name.'
    exit 2
}

# Invoke-Bounded runs a program, collects what it prints, and ends it if it
# takes longer than the limit.
function Invoke-Bounded([string]$Exe, [string[]]$Argv, [int]$Seconds) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (($Argv | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($Seconds * 1000)) {
        try { $p.Kill() } catch { Write-Verbose 'already gone' }
        return [pscustomobject]@{ TimedOut = $true; Code = -1; Lines = @(); Err = '' }
    }
    $p.WaitForExit()
    [pscustomobject]@{ TimedOut = $false; Code = $p.ExitCode; Lines = @($out.Result -split "`r?`n"); Err = $err.Result }
}

if ($source -eq 'choco') {
    $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if (-not $root) { $root = Join-Path $env:ProgramData 'chocolatey' }
    $choco = Join-Path $root 'bin\choco.exe'
    if (-not (Test-Path -LiteralPath $choco -PathType Leaf)) {
        Write-Output 'Chocolatey is not installed on this computer.'
        exit 2
    }
    foreach ($exe in @($choco, (Join-Path $root 'choco.exe'))) {
        if ((Test-Path -LiteralPath $exe) -and -not (Test-AdminOnly $exe $root)) {
            Write-Output "Chocolatey in $root can be changed by accounts other than administrators, so EasyRMM will not run it as LocalSystem."
            exit 2
        }
    }
    $argv = @('search', $q, '--limit-output', '--page-size', '26')
    if ($feed) {
        # Only a source this computer has, enabled: its own list is the allow-list.
        $s = Invoke-Bounded $choco @('source', 'list', '--limit-output') 30
        $known = @($s.Lines | Where-Object { $_ } | ForEach-Object { $f = $_.Split('|'); if ($f.Count -gt 2 -and $f[2] -ne 'True') { $f[0] } })
        if ($known -notcontains $feed) {
            Write-Output "This computer has no enabled Chocolatey source named $feed."
            exit 2
        }
        $argv += @('--source', $feed)
    }
    $r = Invoke-Bounded $choco $argv 30
    if ($r.TimedOut) { Write-Output 'choco search took longer than 30 seconds.'; exit 1 }
    if ($r.Code -ne 0) {
        Write-Output "choco search ended with $($r.Code)."
        $r.Lines | Select-Object -First 5 | ForEach-Object { Write-Output "  $_" }
        exit 1
    }
    Write-Output (ConvertTo-SearchJson (ConvertFrom-ChocoSearch $r.Lines))
    exit 0
}

# winget is installed for each user, and LocalSystem has none of its own: run
# the newest copy in the App Installer package's folder (as winget.ps1 does).
$candidates = foreach ($dir in Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') -Directory `
        -Filter 'Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe' -ErrorAction SilentlyContinue) {
    $exe = Join-Path $dir.FullName 'winget.exe'
    $v = $null
    if ((Test-Path -LiteralPath $exe) -and [version]::TryParse(($dir.Name -split '_')[1], [ref]$v)) {
        [pscustomobject]@{ Path = $exe; Version = $v }
    }
}
$winget = $candidates | Sort-Object Version -Descending | Select-Object -First 1 -ExpandProperty Path
if (-not $winget) {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) {
        if (-not (Test-AdminOnly $cmd.Source (Split-Path -Parent $cmd.Source))) {
            Write-Output "$($cmd.Source) can be changed by accounts other than administrators, so EasyRMM will not run it as LocalSystem."
            exit 2
        }
        $winget = $cmd.Source
    }
}
if (-not $winget) {
    Write-Output 'winget is not installed on this computer. It comes with App Installer on Windows 10 (1809 and later), Windows 11 and Windows Server 2025.'
    exit 2
}
$r = Invoke-Bounded $winget @('search', $q, '--source', 'winget', '--accept-source-agreements', '--disable-interactivity', '--count', '26') 45
if ($r.TimedOut) { Write-Output 'winget search took longer than 45 seconds. The first search refreshes winget''s sources, so try again.'; exit 1 }
# 0x8A150014: no package found.
if ($r.Code -eq -1978335212) { Write-Output '[]'; exit 0 }
if ($r.Code -ne 0) {
    Write-Output "winget search ended with $($r.Code)."
    $r.Lines | Where-Object { $_ -match '\w' } | Select-Object -Last 3 | ForEach-Object { Write-Output "  $_" }
    exit 1
}
$found = @(ConvertFrom-WingetSearch $r.Lines)
if ($found.Count -eq 0 -and @($r.Lines | Where-Object { $_ -match '\w' }).Count -gt 0) {
    # winget answered with text that holds no table: say so, not "nothing found".
    Write-Output 'winget answered, but its list could not be read.'
    $r.Lines | Where-Object { $_ -match '\w' } | Select-Object -First 4 | ForEach-Object { Write-Output "  $_" }
    exit 1
}
Write-Output (ConvertTo-SearchJson $found)
exit 0
