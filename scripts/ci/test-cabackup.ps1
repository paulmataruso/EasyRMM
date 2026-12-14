# Proves the CA backup and restore scripts (ADR-0103, package C1, server/internal/winmod/certauth/cabackup) on a Windows computer with a real
# certification authority: a standalone root CA made here, on a throwaway computer (the hosted runner). Windows PowerShell 5.1, elevated.
#
# The scripts are run as the agent runs them: a child powershell.exe, the parameters on standard input, EASYRMM_JOB_FILES and
# EASYRMM_JOB_INPUTS set. The restore's own work is done by its SYSTEM scheduled task. Cases: backup (database only, and with the key,
# which must seal the password and never print it), both verifies (and a changed part, and a wrong password), a restore that re-applies a
# revocation and an issued certificate and moves the CRL number up, the runner stopped after the CA service was stopped and started
# again (the plan's boot table: rollback), and the rows of the table that end "failed" or go forward.
#
# The results of the first real run go to the folder in $env:EASYRMM_CABACKUP_RESULTS for the Go test TestRealResultsDecode.
#
#   powershell -File scripts/ci/test-cabackup.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$base = Join-Path $repo 'server/internal/winmod/certauth/cabackup'
$hr = Join-Path $repo 'server/internal/winmod/hostrun'
Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
if ($PSVersionTable.PSEdition -eq 'Core') { throw 'The scripts run in Windows PowerShell 5.1: run this file with powershell.exe.' }
# A computer that already has what this proof makes (a certification authority that is not the test's, its restore journal, folder or
# tasks) is not a throwaway: nothing is changed there.
. (Join-Path $PSScriptRoot 'real-machine-guard.ps1')
$claim = Get-GuardClaim -Keys @('SOFTWARE\EasyRMM\CA') -Folders @('EasyRMM\CA') -Tasks @('EasyRMM CA restore *')
$cfgKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration'
if (Test-Path -LiteralPath $cfgKey) {
    $others = @(Get-ChildItem -LiteralPath $cfgKey -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -ne 'cabackup-ci-CA' })
    if ($others.Count -gt 0) { $claim = (($claim, ('a certification authority that is not the test CA exists (' + $others[0].PSChildName + ')')) | Where-Object { $_ }) -join '; ' }
}
if ($claim -ne '') { Write-Host "skipped: $claim"; exit 0 }
$work = Join-Path ([IO.Path]::GetTempPath()) ('cabackup-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $work
& icacls.exe $work /grant '*S-1-5-18:(OI)(CI)F' | Out-Null
$results = $env:EASYRMM_CABACKUP_RESULTS
if (-not $results) { $results = Join-Path $work 'results' }
$null = New-Item -ItemType Directory -Force -Path $results

# The libraries as plain text (the scripts carry them prefixed): the journal, the folder and the task helpers, for the cases that build an entry.
function Stop-With($code, $message) { throw "STOP $code $message" }
. ([scriptblock]::Create(([IO.File]::ReadAllText((Join-Path $hr 'src/lib.txt'))) + "`
" + ([IO.File]::ReadAllText((Join-Path $base 'src/lib.txt'))) + "`
" + ([IO.File]::ReadAllText((Join-Path $base 'src/journal.txt')))))

# ---- the CA ----
$caName = 'cabackup-ci-CA'
if (-not (Get-Service CertSvc -ErrorAction SilentlyContinue)) {
    $r = Install-WindowsFeature -Name ADCS-Cert-Authority -IncludeManagementTools
    if (-not $r.Success) { throw 'ADCS-Cert-Authority did not install' }
}
if (-not (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration\cabackup-ci-CA')) {
    Install-AdcsCertificationAuthority -CAType StandaloneRootCa -CACommonName $caName -KeyLength 2048 -HashAlgorithmName SHA256 -ValidityPeriod Years -ValidityPeriodUnits 2 -Force | Out-Null
}
# requests are issued at once (so that a case can issue a certificate without a person approving it)
& certutil.exe -setreg policy\RequestDisposition 1 | Out-Null
Restart-Service CertSvc
Start-Sleep -Seconds 5
$cfg = [Environment]::MachineName + '\' + $caName

# ---- running a script as the agent does ----
function Invoke-Script([string]$Name, $Params, [string]$FilesDir, [string]$InputsDir) {
    $path = Join-Path $base ('scripts/' + $Name + '.ps1')
    return (Invoke-ScriptFile $path $Params $FilesDir $InputsDir)
}
function Invoke-ScriptFile([string]$Path, $Params, [string]$FilesDir, [string]$InputsDir) {
    $null = New-Item -ItemType Directory -Force -Path $FilesDir
    if ($InputsDir) { $null = New-Item -ItemType Directory -Force -Path $InputsDir }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Path + '"'
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $psi.EnvironmentVariables['EASYRMM_JOB_FILES'] = $FilesDir
    if ($InputsDir) { $psi.EnvironmentVariables['EASYRMM_JOB_INPUTS'] = $InputsDir }
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Write((ConvertTo-Json -InputObject $Params -Compress -Depth 8))
    $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    $line = @($out -split "`r?`n" | Where-Object { $_.StartsWith('EASYRMM-WINMOD-RESULT-V1 ') }) | Select-Object -Last 1
    if (-not $line) { throw "no result line (exit $($p.ExitCode)):`n$out`n$err" }
    $r = ConvertFrom-Json -InputObject $line.Substring('EASYRMM-WINMOD-RESULT-V1 '.Length)
    return [pscustomobject]@{ result = $r; text = $out + $err; line = $line }
}

$script:pass = 0
$script:fail = 0
function Check([string]$Name, $Got, $Want) {
    $g = ConvertTo-Json -InputObject $Got -Compress -Depth 6
    $w = ConvertTo-Json -InputObject $Want -Compress -Depth 6
    if ($g -ne $w) { throw "$Name`n    got  $g`n    want $w" }
}
function Case([string]$Name, [scriptblock]$Body) {
    try { $null = & $Body; Write-Host "ok   $Name"; $script:pass++ } catch { Write-Host "FAIL $Name`n    $($_.Exception.Message)"; $script:fail++ }
}
function Get-Parts($Result) { return @($Result.data.parts | ForEach-Object { @{ name = $_.name; size = $_.size; sha256 = $_.sha256 } }) }
function Copy-ToInputs([string]$From, [string]$To) {
    if (Test-Path $To) { Remove-Item -Recurse -Force $To }
    $null = New-Item -ItemType Directory -Force -Path $To
    foreach ($f in Get-ChildItem -LiteralPath $From -File) { Copy-Item $f.FullName (Join-Path $To ('part-' + $f.Name)) }
}
function Get-RowDisposition([string]$Serial) {
    $v = New-Object -ComObject CertificateAuthority.View
    $v.OpenConnection($cfg)
    $v.SetResultColumnCount(2); $v.SetResultColumn($v.GetColumnIndex(0, 'SerialNumber')); $v.SetResultColumn($v.GetColumnIndex(0, 'Disposition'))
    $v.SetRestriction($v.GetColumnIndex(0, 'SerialNumber'), 1, 0, $Serial)
    $r = $v.OpenView()
    $d = $null
    while ($r.Next() -ne -1) { $e = $r.EnumCertViewColumn(); while ($e.Next() -ne -1) { $d = $e.GetValue(1) } }
    return $d
}
# a certificate issued by this CA, as its serial number
function New-IssuedCert([string]$Tag) {
    $inf = Join-Path $work ($Tag + '.inf'); $req = Join-Path $work ($Tag + '.req'); $cer = Join-Path $work ($Tag + '.cer')
    Set-Content -Path $inf -Value "[NewRequest]`r`nSubject = `"CN=$Tag.cabackup.test`"`r`nKeyLength = 2048`r`nMachineKeySet = TRUE`r`nExportable = FALSE`r`n"
    & certreq.exe -new -q $inf $req | Out-Null
    & certreq.exe -submit -q -config $cfg $req $cer | Out-Null
    $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $cer
    return $c.SerialNumber.ToLowerInvariant()
}
function Get-CrlNumber {
    $f = Join-Path ([Environment]::SystemDirectory) ('CertSrv\CertEnroll\' + $caName + '.crl')
    $m = (& certutil.exe -dump $f | Select-String 'CRL Number=([0-9A-Fa-f]+)')
    return [Convert]::ToInt64($m.Matches[0].Groups[1].Value, 16)
}
function Wait-Until([string]$What, [scriptblock]$Cond, [int]$Seconds = 300) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $ok = $false
        try { $ok = [bool](& $Cond) } catch { $ok = $false }
        if ($ok) { return }
        if ($watch.Elapsed.TotalSeconds -ge $Seconds) { throw "timed out waiting for $What" }
        Start-Sleep -Milliseconds 700
    }
}
function Get-Status([string]$Op) { return (Invoke-Script 'restore_status' @{ opId = $Op } (Join-Path $work 'st') '').result.data }
# %ProgramFiles%\EasyRMM was made for the CA folder when it did not exist before this script: the agent tests that follow need a
# computer without it.
$script:agentFolder = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM'
$script:agentFolderExisted = Test-Path -LiteralPath $script:agentFolder
function Remove-EmptyAgentFolder {
    if ($script:agentFolderExisted) { return }
    if ((Test-Path -LiteralPath $script:agentFolder) -and @(Get-ChildItem -LiteralPath $script:agentFolder -Force).Count -eq 0) { Remove-Item -LiteralPath $script:agentFolder -Force -ErrorAction SilentlyContinue }
}
function Remove-RestoreLeftovers {
    foreach ($t in @(Get-ScheduledTask -TaskName 'EasyRMM CA restore *' -ErrorAction SilentlyContinue)) {
        Stop-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 500
    $k = 'HKLM:\SOFTWARE\EasyRMM\CA'
    if (Test-Path $k) { Remove-Item -Recurse -Force $k }
    $f = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\CA'
    if (Test-Path $f) { Remove-Item -Recurse -Force $f }
    Remove-EmptyAgentFolder
    Set-Service CertSvc -StartupType Automatic
    if ((Get-Service CertSvc).Status -ne 'Running') { Start-Service CertSvc }
}
# Whatever ends the script early, the leftovers (tasks, keys, folders) are removed first.
trap { Remove-RestoreLeftovers; break }
function New-RestoreParams([string]$Op, $Backup, [bool]$Config, [bool]$Templates) {
    return @{
        device = [Environment]::MachineName; opId = $Op; caName = $caName; backupTime = $Backup.data.backupTime; crlNumber = $Backup.data.crlNumber; maxCrlGap = 500
        caThumbprint = $Backup.data.caThumbprint; osBuild = $Backup.data.osBuild; restoreConfig = $Config; restoreTemplates = $Templates; ackOutside = $false
        _parts = (Get-Parts $Backup); _knownRevocations = @(); _caCertHashes = @($Backup.data.caCertHashes)
    }
}

# ---- cases ----
$bk = $null
Case 'backup, database only: parts, hashes, a copy on the CA, nothing else in the files folder' {
    $files = Join-Path $work 'bk1\files'
    $r = Invoke-Script 'backup' @{ caName = $caName; includeKey = $false; localCopies = 1 } $files ''
    Check 'ok' $r.result.ok $true
    $script:bk = $r.result
    [IO.File]::WriteAllText((Join-Path $results 'backup.json'), $r.line.Substring('EASYRMM-WINMOD-RESULT-V1 '.Length))
    # the result file holds the data only
    $full = ConvertFrom-Json (Get-Content -Raw (Join-Path $results 'backup.json'))
    [IO.File]::WriteAllText((Join-Path $results 'backup.json'), (ConvertTo-Json -InputObject $full.data -Compress -Depth 10))
    Check 'type' $r.result.data.caType 'standalone_root'
    Check 'key not included' $r.result.data.includeKey $false
    Check 'no password' ($null -eq (Get-Prop $r.result.data 'password')) $true
    foreach ($p in $r.result.data.parts) {
        $f = Join-Path $files $p.name
        Check ('part ' + $p.name) ((Get-FileHash $f -Algorithm SHA256).Hash.ToLower()) $p.sha256
    }
    Check 'files are the parts' (@(Get-ChildItem $files -File | ForEach-Object Name | Sort-Object)) (@($r.result.data.parts | ForEach-Object { $_.name } | Sort-Object))
    $local = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'EasyRMM-CABackup'
    Check 'a copy stays on the CA' (@(Get-ChildItem $local -Directory).Count -ge 1) $true
    Check 'the copy holds a manifest' (Test-Path (Join-Path (@(Get-ChildItem $local -Directory | Sort-Object Name -Descending)[0].FullName) 'manifest.json')) $true
}

Case 'backup with the key: the password is sealed, a key part exists, and the password is nowhere in the output' {
    $files = Join-Path $work 'bk2\files'
    $pub = New-Object byte[] 32; (New-Object Random).NextBytes($pub); $pub[31] = $pub[31] -band 127
    $params = @{ caName = $caName; includeKey = $true; localCopies = 0
        _credentialKey = @{ id = [guid]::NewGuid().ToString(); org = [guid]::NewGuid().ToString(); publicKey = [Convert]::ToBase64String($pub) } }
    $r = Invoke-Script 'backup' $params $files ''
    Check 'ok' $r.result.ok $true
    Check 'key included' $r.result.data.includeKey $true
    Check 'a key part' (Test-Path (Join-Path $files 'ca-key.p12')) $true
    $pw = $r.result.data.password
    Check 'sealed password has its parts' @(($pw.credentialId.Length -eq 36), ($pw.enc.Length -gt 40), ($pw.ct.Length -gt 20)) @($true, $true, $true)
    [IO.File]::WriteAllText((Join-Path $results 'backup_key.json'), (ConvertTo-Json -InputObject $r.result.data -Compress -Depth 10))
    # with no copies asked for, none is kept
    $local = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'EasyRMM-CABackup'
    Check 'no copy kept with 0' @(Get-ChildItem $local -Directory -ErrorAction SilentlyContinue).Count 0
}
Case 'backup refuses the wrong CA name, and a key without the organization key' {
    $files = Join-Path $work 'bk3\files'
    Check 'wrong name' (Invoke-Script 'backup' @{ caName = 'some-other-CA'; includeKey = $false } $files '').result.error.code 'ca_mismatch'
    Check 'no key sent' (Invoke-Script 'backup' @{ caName = $caName; includeKey = $true } $files '').result.error.code 'no_credential_key'
    Check 'nothing left in files' @(Get-ChildItem $files -File -ErrorAction SilentlyContinue).Count 0
}
Case 'structure verify: passes, and fails on a changed part' {
    $in = Join-Path $work 'v1\inputs'
    Copy-ToInputs (Join-Path $work 'bk1\files') $in
    $r = Invoke-Script 'backup_verify' @{ caName = $caName; includeKey = $false; thumbprint = $bk.data.caThumbprint; kind = 'structure'; _parts = (Get-Parts $bk) } (Join-Path $work 'v1\files') $in
    Check 'ok' $r.result.data.ok $true
    [IO.File]::WriteAllText((Join-Path $results 'verify.json'), (ConvertTo-Json -InputObject $r.result.data -Compress -Depth 10))
    [IO.File]::AppendAllText((Join-Path $in 'part-config.reg'), ' ')
    $r = Invoke-Script 'backup_verify' @{ caName = $caName; includeKey = $false; thumbprint = $bk.data.caThumbprint; kind = 'structure'; _parts = (Get-Parts $bk) } (Join-Path $work 'v1\files') $in
    Check 'changed part fails' $r.result.data.ok $false
}
Case 'key verify: right password opens and signs, wrong password does not, and neither prints the password' {
    # a key-bearing backup whose password this test knows
    $pwText = 'Test-' + [guid]::NewGuid().ToString('N')
    $dir = Join-Path $work 'kv\ca'
    $null = New-Item -ItemType Directory -Force $dir
    $sec = New-Object System.Security.SecureString; foreach ($c in $pwText.ToCharArray()) { $sec.AppendChar($c) }
    Backup-CARoleService -Path $dir -Password $sec -Force | Out-Null
    $in = Join-Path $work 'kv\inputs'
    $null = New-Item -ItemType Directory -Force $in
    Copy-Item (Get-ChildItem $dir -Filter *.p12)[0].FullName (Join-Path $in 'part-ca-key.p12')
    Copy-Item (Join-Path $work 'bk2\files\database.zip') (Join-Path $in 'part-database.zip')
    $parts = @(foreach ($n in 'ca-key.p12', 'database.zip') { $f = Join-Path $in ('part-' + $n); @{ name = $n; size = (Get-Item $f).Length; sha256 = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower() } })
    $thumb = (Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=$caName" } | Select-Object -First 1).Thumbprint
    $params = @{ caName = $caName; includeKey = $true; thumbprint = $thumb; kind = 'key'; password = $pwText; _parts = $parts }
    $r = Invoke-Script 'backup_verify_key' $params (Join-Path $work 'kv\files') $in
    Check 'right password' @($r.result.data.ok, ($r.result.data.thumbprint -eq $thumb)) @($true, $true)
    Check 'the output does not hold the password' $r.text.Contains($pwText) $false
    [IO.File]::WriteAllText((Join-Path $results 'verify_key.json'), (ConvertTo-Json -InputObject $r.result.data -Compress -Depth 10))
    $params.password = $pwText + 'x'
    $r = Invoke-Script 'backup_verify_key' $params (Join-Path $work 'kv\files') $in
    Check 'wrong password' $r.result.data.ok $false
    Check 'the output does not hold the wrong password either' $r.text.Contains($pwText + 'x') $false
}

# ---- restore ----
# The restore script with a runner of the test's choosing (the gate variant): the constants it carries are replaced.
function Get-RestoreScriptWith([string]$RunnerFile) {
    $text = [IO.File]::ReadAllText((Join-Path $base 'scripts/restore.ps1'))
    $run = [IO.File]::ReadAllText($RunnerFile).Replace("`r`n", "`n")
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($run))
    $sha = (New-Object Security.Cryptography.SHA256Managed).ComputeHash([Text.Encoding]::UTF8.GetBytes($run))
    $hex = ([BitConverter]::ToString($sha) -replace '-', '').ToLower()
    $text = [regex]::Replace($text, '(?m)^\$CaRunText = .*$', { '$CaRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' + $b64 + '''))' })
    $text = [regex]::Replace($text, '(?m)^\$CaRunSha = .*$', { '$CaRunSha = ''' + $hex + '''' })
    $f = Join-Path $work ('restore-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.ps1')
    [IO.File]::WriteAllText($f, $text, (New-Object Text.UTF8Encoding($false)))
    return $f
}
function Start-Restore([string]$ScriptFile, [string]$Op, $Backup, [string]$Name) {
    $in = Join-Path $work ($Name + '\inputs')
    Copy-ToInputs (Join-Path $work 'bk1\files') $in
    # the first backup's files are changed by the verify case above: use a fresh backup of the CA's present state
    return (Invoke-ScriptFile $ScriptFile (New-RestoreParams $Op $Backup $true $false) (Join-Path $work ($Name + '\files')) $in)
}
$runnerFile = Join-Path $base 'testdata/ca-restore-runner.txt'
$gateFile = Join-Path $base 'testdata/ca-restore-gate.txt'

$A = $null; $B = $null; $crlBefore = $null; $bk4 = $null
Case 'restore: a certificate issued and one revoked after the backup come back as they were, and the CRL number is above the old one' {
    Remove-RestoreLeftovers
    $files = Join-Path $work 'bk4\files'
    $script:bk4 = (Invoke-Script 'backup' @{ caName = $caName; includeKey = $false; localCopies = 0 } $files '').result
    Check 'backup ok' $script:bk4.ok $true
    $script:A = New-IssuedCert 'a'
    $script:B = New-IssuedCert 'b'
    & certutil.exe -revoke $B 4 | Out-Null
    & certutil.exe -CRL | Out-Null
    $script:crlBefore = Get-CrlNumber
    $op = [guid]::NewGuid().ToString()
    $in = Join-Path $work 'rs1\inputs'
    Copy-ToInputs $files $in
    $r = Invoke-ScriptFile (Join-Path $base 'scripts/restore.ps1') (New-RestoreParams $op $script:bk4 $true $false) (Join-Path $work 'rs1\files') $in
    Check 'started' $r.result.ok $true
    Wait-Until 'the restore to end' { (Get-Status $op).state -ne 'running' } 600
    $st = Get-Status $op
    [IO.File]::WriteAllText((Join-Path $results 'status.json'), (ConvertTo-Json -InputObject $st -Compress -Depth 10))
    if ($st.state -ne 'succeeded') { throw ('state ' + $st.state + ' ' + $st.reason + ' ' + (ConvertTo-Json -InputObject $st -Compress -Depth 8)) }
    Check 'A is in the database (issued)' (Get-RowDisposition $A) 20
    Check 'B is revoked' (Get-RowDisposition $B) 21
    Check 'the CRL number is above the old one' ((Get-CrlNumber) -gt $crlBefore) $true
    Check 'CertSvc runs' ((Get-Service CertSvc).Status.ToString()) 'Running'
    Check 'CertSvc is Automatic' ((Get-CimInstance Win32_Service -Filter "Name='CertSvc'").StartMode) 'Auto'
    Check 'reapplied counts (A and B were issued since, B revoked)' @($st.reapplied.imported, $st.reapplied.revoked) @(2, 1)
    Check 'the task and its folder are gone' @((Get-ScheduledTask -TaskName 'EasyRMM CA restore *' -ErrorAction SilentlyContinue).Count, (Test-Path (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\CA\*\parts'))) @(0, $false)
}
Case 'restore refuses: a different CA, an older Windows, a part that changed, and a second one while one is open' {
    Remove-RestoreLeftovers
    $in = Join-Path $work 'rs2\inputs'
    Copy-ToInputs (Join-Path $work 'bk4\files') $in
    $op = [guid]::NewGuid().ToString()
    $p = New-RestoreParams $op $bk4 $false $false
    $p.caThumbprint = ('AB' * 20)
    Check 'different_ca' (Invoke-ScriptFile (Join-Path $base 'scripts/restore.ps1') $p (Join-Path $work 'rs2\files') $in).result.error.code 'different_ca'
    $p = New-RestoreParams $op $bk4 $false $false
    $p.osBuild = '99.0.1'
    Check 'os_older' (Invoke-ScriptFile (Join-Path $base 'scripts/restore.ps1') $p (Join-Path $work 'rs2\files') $in).result.error.code 'os_older'
    $p = New-RestoreParams $op $bk4 $false $false
    $p._parts[0].sha256 = ('0' * 64)
    Check 'part_changed' (Invoke-ScriptFile (Join-Path $base 'scripts/restore.ps1') $p (Join-Path $work 'rs2\files') $in).result.error.code 'part_changed'
    Check 'nothing was started' @((Get-ScheduledTask -TaskName 'EasyRMM CA restore *' -ErrorAction SilentlyContinue).Count) @(0)
    Check 'CertSvc untouched' ((Get-Service CertSvc).Status.ToString()) 'Running'
}
Case 'boot table: the runner stopped after the CA service was stopped, and started again, rolls back' {
    Remove-RestoreLeftovers
    $files = Join-Path $work 'bk5\files'
    $b5 = (Invoke-Script 'backup' @{ caName = $caName; includeKey = $false; localCopies = 0 } $files '').result
    $C = New-IssuedCert 'c'
    $op = [guid]::NewGuid().ToString()
    $op8 = $op.Substring(0, 8)
    $gateBase = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) ('EasyRMM\CA\gate-' + $op8)
    $in = Join-Path $work 'rs3\inputs'
    Copy-ToInputs $files $in
    $f = Get-RestoreScriptWith $gateFile
    # the hold file must exist before the runner reaches the gate; the folder is made by the script, so make it first
    $caFolder = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EasyRMM\CA'
    if ((Get-HostRunFolderState 'CA') -eq 'missing') { New-HostRunFolder 'CA' }
    Set-Content -Path ($gateBase + '.hold') -Value 'x'
    $r = Invoke-ScriptFile $f (New-RestoreParams $op $b5 $false $false) (Join-Path $work 'rs3\files') $in
    Check 'started' $r.result.ok $true
    Wait-Until 'the gate' { Test-Path ($gateBase + '.reached') } 300
    Check 'the CA service is stopped at the gate' ((Get-Service CertSvc).Status.ToString()) 'Stopped'
    # kill the runner (the task's process), as a restart does, then simulate the restart: the entry's boot time is older, the task starts again
    Stop-ScheduledTask -TaskName ('EasyRMM CA restore ' + $op8)
    Start-Sleep -Seconds 3
    Remove-Item ($gateBase + '.hold') -Force
    Check 'still open after the kill' (Get-Status $op).state 'running'
    Start-ScheduledTask -TaskName ('EasyRMM CA restore ' + $op8)
    Wait-Until 'the rollback' { (Get-Status $op).state -ne 'running' } 600
    $st = Get-Status $op
    if ($st.state -ne 'rolled_back') { throw ('state ' + $st.state + ' ' + (ConvertTo-Json -InputObject $st -Compress -Depth 8)) }
    Check 'CertSvc runs again' ((Get-Service CertSvc).Status.ToString()) 'Running'
    Check 'start type back' ((Get-CimInstance Win32_Service -Filter "Name='CertSvc'").StartMode) 'Auto'
    Check 'the certificate issued since is still in the database (the safety copy was taken after it)' (Get-RowDisposition $C) 20
}
Case 'boot table: an entry whose first open step is stop ends failed with the service back; one at start goes forward' {
    Remove-RestoreLeftovers
    $runText = [IO.File]::ReadAllText($runnerFile).Replace("`r`n", "`n")
    $sha = Get-Sha256Text $runText
    function New-Row([string]$FirstOpen, [string]$Start) {
        $op = [guid]::NewGuid().ToString()
        Initialize-CaRegistry
        New-HostRunFolder 'CA'
        $steps = New-CaSteps
        $go = $true
        foreach ($s in $steps) { if ($s.name -eq $FirstOpen) { $go = $false }; if ($go) { $s.state = 'done' } }
        $e = [pscustomobject][ordered]@{ journalVersion = 1; opId = $op; kind = 'ca_restore'; action = 'certificate_authority.restore'; state = 'running'; revision = 0; bootTime = $null
            createdAt = Get-NowText; updatedAt = Get-NowText; endedAt = $null; error = $null; caName = $caName; backupTime = Get-NowText; crlNumber = $null; maxCrlGap = 500
            restoreConfig = $false; restoreTemplates = $false; ackOutside = $false; parts = @(); known = @(); steps = @($steps); dbOpen = $true; hasSafety = $false
            configRestored = $false; reapplied = $null; startMode = 'Auto'; wasRunning = $true; preCrl = $null }
        Write-CaEntry $e
        $w = Get-CaWorkFolder $op
        $null = New-Item -ItemType Directory -Force -Path $w
        [IO.File]::WriteAllText((Join-Path $w 'collect.json'), '{"dbOpen":true,"revoked":[],"issued":[]}')
        Write-HostRunFile 'CA' (Get-CaRunnerFile $sha) $runText $sha
        $cmd = Get-HostRunCommand (Get-HostRunFolder 'CA') (Get-CaRunnerFile $sha) $sha ('~CaOpId=''' + $op + ''';') 'CaRunSha'
        Register-HostRunTask (Get-CaTaskName $op) $cmd @() $false
        return $op
    }
    # row "stop": the service was being stopped (set to Manual, stopped) and the runner died
    Set-Service CertSvc -StartupType Manual; Stop-Service CertSvc
    $op = New-Row 'stop' ''
    Start-ScheduledTask -TaskName (Get-CaTaskName $op)
    Wait-Until 'the entry to end' { (Get-Status $op).state -ne 'running' } 300
    Check 'row stop: failed' (Get-Status $op).state 'failed'
    Check 'row stop: CertSvc runs, start type back' @((Get-Service CertSvc).Status.ToString(), (Get-CimInstance Win32_Service -Filter "Name='CertSvc'").StartMode) @('Running', 'Auto')
    Remove-RestoreLeftovers
    # row "start": the database is restored and the runner died; it goes on with start, reapply, crl and verify
    Set-Service CertSvc -StartupType Manual; Stop-Service CertSvc
    $op = New-Row 'start' ''
    Start-ScheduledTask -TaskName (Get-CaTaskName $op)
    Wait-Until 'the entry to end' { (Get-Status $op).state -ne 'running' } 600
    $st = Get-Status $op
    Check 'row start: goes forward to succeeded' $st.state 'succeeded'
    Check 'row start: CertSvc runs, start type back' @((Get-Service CertSvc).Status.ToString(), (Get-CimInstance Win32_Service -Filter "Name='CertSvc'").StartMode) @('Running', 'Auto')
    Remove-RestoreLeftovers
    # row "prepare": nothing was changed
    $op = New-Row 'prepare' ''
    Start-ScheduledTask -TaskName (Get-CaTaskName $op)
    Wait-Until 'the entry to end' { (Get-Status $op).state -ne 'running' } 300
    Check 'row prepare: failed, nothing changed' @((Get-Status $op).state, (Get-Service CertSvc).Status.ToString()) @('failed', 'Running')
}

Remove-RestoreLeftovers
Case 'no folder of the agent is left behind' { Check 'the folder is gone' ((Test-Path -LiteralPath $script:agentFolder) -and -not $script:agentFolderExisted) $false }
Write-Host "$script:pass passed, $script:fail failed"
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue -Exclude results
if ($script:fail -gt 0) { exit 1 }
