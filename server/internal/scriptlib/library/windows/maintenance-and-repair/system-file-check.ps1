<#
.SYNOPSIS
Runs the System File Checker (sfc /scannow), which finds damaged Windows system files and replaces them.

.DESCRIPTION
EasyRMM built-in script win.repair.system-file-check. Changes the computer: Windows system files that are damaged or
missing are replaced with the good copies Windows keeps in its component store. Nothing else is touched. A restart
is needed only when a repair has to wait for one, which the result then says.
Exit code 0: nothing was wrong, or all that was wrong was repaired. Exit code 1: files could not be repaired, or the
check could not run.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$servicing = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'

# Windows refuses to check its files while an update or a repair waits for a restart.
if (Test-Path -LiteralPath (Join-Path $servicing 'RebootPending')) {
    Write-Output 'Windows is waiting for a restart to finish installing updates or an earlier repair.'
    Write-Output 'The System File Checker does not run until then.'
    Write-Output ''
    Write-Output 'Result: the check could not run: restart the computer first, then run it again.'
    exit 1
}

# A 32-bit PowerShell on 64-bit Windows is shown the 32-bit System32, which has no working sfc.
$system32 = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
$sfc = Join-Path $env:SystemRoot (Join-Path $system32 'sfc.exe')
if (-not (Test-Path -LiteralPath $sfc)) {
    Write-Output ('Result: the check could not run: {0} is missing.' -f $sfc)
    exit 1
}

# sfc writes its output as UTF-16, whatever the console's code page: it is read as bytes and decoded here.
$started = Get-Date
$info = New-Object System.Diagnostics.ProcessStartInfo
$info.FileName = $sfc
$info.Arguments = '/scannow'
$info.UseShellExecute = $false
$info.CreateNoWindow = $true
$info.RedirectStandardOutput = $true
$info.RedirectStandardError = $true
$process = [System.Diagnostics.Process]::Start($info)
$errors = $process.StandardError.ReadToEndAsync()
$buffer = New-Object System.IO.MemoryStream
$copying = $process.StandardOutput.BaseStream.CopyToAsync($buffer)
# The check takes minutes to an hour; it is waited for no longer than this, so that the run reports instead of being cut off.
$limitMinutes = 55
if (-not $process.WaitForExit($limitMinutes * 60 * 1000)) {
    Write-Output ('The System File Checker was still running after {0} minutes. It was left running and may finish by itself: its log is {1}.' -f $limitMinutes, (Join-Path $env:SystemRoot 'Logs\CBS\CBS.log'))
    Write-Output ''
    Write-Output ('Result: the check did not finish in {0} minutes, so it is not known whether system files are damaged. Run it again later.' -f $limitMinutes)
    exit 1
}
$process.WaitForExit()
$copying.Wait()
$exitCode = $process.ExitCode
$null = $errors.Result
$bytes = $buffer.ToArray()
$minutes = [math]::Round(((Get-Date) - $started).TotalMinutes)

# UTF-16 text in Latin letters has a zero for every second byte.
$zeros = 0
for ($i = 1; $i -lt [math]::Min($bytes.Length, 400); $i += 2) { if ($bytes[$i] -eq 0) { $zeros++ } }
$encoding = if ($zeros -gt 20) {
    [System.Text.Encoding]::Unicode
} else {
    [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::InstalledUICulture.TextInfo.OEMCodePage)
}
# Without the lines that only count the percent done.
$said = @($encoding.GetString($bytes) -split '[\r\n]+' | ForEach-Object { $_.Trim([char]0xFEFF, ' ') } | Where-Object { $_ -and $_ -notmatch '%' })

Write-Output '== What the System File Checker said =='
if ($said.Count -gt 0) { $said | ForEach-Object { Write-Output $_ } } else { Write-Output '(nothing)' }
Write-Output ''

# A file's name as the servicing log writes it, made readable: the log sets length marks before each piece
# ([l:24{12}]"settings.ini", [ml:520{260},l:66{33}]"\??\C:\Windows\System32"\[l:16{8}]"file.dll"), and doubles a
# backslash here and there.
function Format-LogName {
    param([string]$Text)
    $name = $Text -replace '\[[^\]]*\]', '' -replace '["'']', ''
    $name = $name.Trim() -replace '^\\\?\?\\', '' -replace '\\{2,}', '\'
    return $name.Trim()
}

# Reads what the checker did out of the servicing log: the lines marked [SR] since it started. They are in English
# on every Windows. Returns how many groups of files were checked, and the files repaired and not repaired.
function Read-RepairLog {
    param([string[]]$Files, [datetime]$Since)
    $verified = 0
    $read = $false
    $repaired = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $broken = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $Files) {
        try {
            # The log is in use: it is opened without asking to have it alone.
            $stream = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            try {
                $reader = New-Object System.IO.StreamReader($stream)
                while ($null -ne ($line = $reader.ReadLine())) {
                    $marker = $line.IndexOf('[SR] ')
                    if ($marker -lt 20) { continue }
                    # A line starts with its time, as 2026-12-02 10:15:03.
                    $when = [datetime]::MinValue
                    if (-not [datetime]::TryParseExact($line.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$when)) { continue }
                    if ($when -lt $Since) { continue }
                    $text = $line.Substring($marker + 5)
                    if ($text.StartsWith('Verify complete')) {
                        $verified++
                    } elseif ($text.StartsWith('Cannot repair member file ')) {
                        # The good copy in the component store is damaged too.
                        [void]$broken.Add((Format-LogName (($text.Substring(26) -split ' of ', 2)[0])))
                    } elseif ($text.StartsWith('Could not reproject corrupted file ')) {
                        [void]$broken.Add((Format-LogName (($text.Substring(35) -split ';', 2)[0])))
                    } elseif ($text.StartsWith('Repairing corrupted file ')) {
                        [void]$repaired.Add((Format-LogName (($text.Substring(25) -split ' from store', 2)[0])))
                    } elseif ($text.StartsWith('Repaired file ')) {
                        [void]$repaired.Add((Format-LogName (($text.Substring(14) -split ' by copying', 2)[0])))
                    }
                }
                $read = $true
            } finally {
                $stream.Dispose()
            }
        } catch {
            # A log that cannot be opened leaves the judgement to what was read, and to sfc's exit code.
            $null = $_
        }
    }
    [pscustomobject]@{ Verified = $verified; Repaired = $repaired; Broken = $broken; Read = $read }
}

$logFolder = Join-Path $env:SystemRoot 'Logs\CBS'
# The log, and the parts Windows may have set aside of it while the check ran.
$logs = @(Get-ChildItem -LiteralPath $logFolder -Filter '*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'CBS.log' -or ($_.Name -like 'CbsPersist_*.log' -and $_.LastWriteTime -ge $started) } | ForEach-Object { $_.FullName })
$log = Read-RepairLog $logs $started.AddSeconds(-2)
$verified = $log.Verified
$repaired = $log.Repaired
$broken = $log.Broken
$logRead = $log.Read

Write-Output '== What it did =='
Write-Output ('Time taken:                {0} minutes' -f $minutes)
Write-Output ('Exit code of sfc:          {0}' -f $exitCode)
Write-Output ('Groups of files checked:   {0}' -f $verified)
Write-Output ('Files repaired:            {0}' -f $repaired.Count)
$repaired | Sort-Object | Select-Object -First 20 | ForEach-Object { Write-Output ('  ' + $_) }
Write-Output ('Files it could not repair: {0}' -f $broken.Count)
$broken | Sort-Object | Select-Object -First 20 | ForEach-Object { Write-Output ('  ' + $_) }
Write-Output ('Its log:                   {0}' -f (Join-Path $logFolder 'CBS.log'))
Write-Output ''

$restart = if (Test-Path -LiteralPath (Join-Path $servicing 'RebootPending')) { ' A repair waits for a restart: restart the computer to finish it.' } else { '' }
if ($verified -eq 0) {
    $logText = if ($logRead) { 'its log shows no file checked' } else { 'its log could not be read' }
    Write-Output ('Result: the check did not run, or cannot be confirmed: sfc ended with code {0}, and {1}. What it said is above.' -f $exitCode, $logText)
    exit 1
}
if ($broken.Count -gt 0) {
    Write-Output ('Result: damaged system files were found and {0} could not be repaired. Run "Repair the component store", then this check again.{1}' -f $broken.Count, $restart)
    exit 1
}
if ($repaired.Count -gt 0) {
    Write-Output ('Result: damaged system files were found and repaired ({0}).{1}' -f $repaired.Count, $restart)
    exit 0
}
if ($exitCode -ne 0) {
    Write-Output ('Result: the check ran, and its log names no damaged file, but sfc ended with code {0}. What it said is above.{1}' -f $exitCode, $restart)
    exit 1
}
Write-Output ('Result: no damaged system files were found.{0}' -f $restart)
exit 0
