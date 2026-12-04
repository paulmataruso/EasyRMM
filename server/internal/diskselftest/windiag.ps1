# EasyRMM Windows diagnostics (ADR-0065, slice 7), run by the EasyRMM agent as
# LocalSystem. One action per run. Arguments (never script text; the server
# checks them and this script checks them again):
#   chkdsk <drive>     an online, read-only scan of one volume: chkdsk /scan
#   memtest            schedule the Windows Memory Diagnostic for the next restart
#   memtest_cancel     take that schedule back
#   memtest_result     print the last results the Memory Diagnostic wrote
#
# Nothing here repairs a volume (no /f, /r, /x or /spotfix), restarts the
# computer or changes anything but the one-time boot sequence.
$ErrorActionPreference = 'Stop'
$action = $args[0]
$bcdedit = "$env:SystemRoot\System32\bcdedit.exe"

switch ($action) {
    'chkdsk' {
        $drive = $args[1]
        if ($drive -notmatch '^[A-Za-z]:$') { Write-Output 'That is not a drive letter.'; exit 2 }
        if (-not (Test-Path -LiteralPath "$drive\")) { Write-Output "There is no drive $drive on this computer."; exit 4 }
        Write-Output "Scanning $drive online (read only). This can take a long time."
        $lines = @(& "$env:SystemRoot\System32\chkdsk.exe" $drive /scan)
        $rc = $LASTEXITCODE
        $lines | ForEach-Object { Write-Output $_ }
        # With /scan chkdsk repairs nothing. A scan that ran to its end says so
        # in its own words ("Windows has scanned the file system and found ...");
        # the server reads that sentence and keeps the outcome as the computer's
        # state and, for a problem, an alert, so the run itself ends well. A scan
        # that did not finish (no such sentence) fails the run so a person reads it.
        if (($lines -join "`n") -match 'scanned the file system') { exit 0 }
        Write-Output "chkdsk did not finish its scan (exit code $rc); read the lines above."
        if ($rc -eq 0) { exit 1 }
        exit $rc
    }
    'memtest' {
        & $bcdedit /bootsequence '{memdiag}'
        if ($LASTEXITCODE -ne 0) { Write-Output "bcdedit could not schedule the test (exit code $LASTEXITCODE)."; exit $LASTEXITCODE }
        Write-Output 'The Windows Memory Diagnostic will run once at the next restart, before Windows starts. EasyRMM does not restart the computer. The computer is out of use while the test runs (many minutes); the result is read after Windows has started again.'
        exit 0
    }
    'memtest_cancel' {
        & $bcdedit /deletevalue '{bootmgr}' bootsequence
        if ($LASTEXITCODE -ne 0) { Write-Output "bcdedit could not take the schedule back (exit code $LASTEXITCODE); it may not have been set."; exit $LASTEXITCODE }
        Write-Output 'The memory test is no longer scheduled for the next restart.'
        exit 0
    }
    'memtest_result' {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -MaxEvents 5 -ErrorAction SilentlyContinue)
        if ($events.Count -eq 0) { Write-Output 'No Windows Memory Diagnostic result is in the System log.'; exit 0 }
        foreach ($e in $events) {
            Write-Output ('{0:u}  event {1}' -f $e.TimeCreated.ToUniversalTime(), $e.Id)
            Write-Output $e.Message
            Write-Output ''
        }
        exit 0
    }
    default { Write-Output "Unknown action: $action"; exit 2 }
}
