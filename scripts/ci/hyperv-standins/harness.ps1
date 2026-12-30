# The Hyper-V helper harness (ADR-0099, section 3.2). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1.
#
# It runs the helper functions every Hyper-V script shares (server/internal/winmod/hyperv/hvlib/src/lib.txt, and a package's own
# src/lib.txt) on the cases in cases/*.ps1, against ONE backend per process:
#
#   real      the computer's own Hyper-V module and WMI provider. Everything a case creates (VMs, switches, disks, checkpoints) is
#             named hvci-<random> and is removed when the run ends, even when it fails; a leftover fails the run.
#   stand-in  an in-memory model (standins.ps1), loaded as a module named Hyper-V so Hyper-V\Get-VM reaches it.
#
# A case says what it needs, and every result line says which backend ran it:
#   pure      no Hyper-V call (string, table and paging logic, the file system).
#   hyperv    the same case body on whichever backend runs: real where the computer has Hyper-V, stand-in where it does not.
#   standin   only what the real thing cannot give a hosted runner (a clustered VM, an external switch, a job the provider
#             starts, a failing provider call). Skipped when the backend is real.
#   real      only what the stand-in cannot show (the real module's own behaviour). Skipped when the backend is the stand-in.
Set-StrictMode -Version Latest
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'real-machine-guard.ps1')

$script:HvBackend = ''
$script:HvWork = ''
$script:HvCompat = $false
$script:HvCounts = @{ pass = 0; fail = 0; skip = 0 }
$script:HvStopped = $null
$script:HvLibOverride = ''
# True when, before the first case, this computer had nothing of the Hyper-V runner's world (no agent service, journal, folder or
# task): what is there when the run ends is then the run's own.
$script:HvClean = $false
$global:HvStopped = $null

function Test-HvRealAvailable {
    if ($null -eq (Get-Command Get-Service -ErrorAction SilentlyContinue)) { return $false }
    $svc = Get-Service -Name vmms -ErrorAction SilentlyContinue
    if ($null -eq $svc -or [string]$svc.Status -ne 'Running') { return $false }
    $mod = $null
    if ($PSVersionTable.PSEdition -eq 'Core') { $mod = Get-Module -ListAvailable -Name Hyper-V -SkipEditionCheck } else { $mod = Get-Module -ListAvailable -Name Hyper-V }
    return [bool]$mod
}

# Chooses the backend and sets it up. Returns 'real' or 'stand-in'.
function Initialize-HvBackend([string]$Want) {
    $realOk = Test-HvRealAvailable
    if ($Want -eq 'auto') { if ($realOk) { $Want = 'real' } else { $Want = 'standin' } }
    $script:HvWork = Join-Path $(if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }) ('hvci-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Force -Path $script:HvWork
    if ($Want -eq 'real') {
        if (-not $realOk) { throw 'The real backend was asked for, but this computer has no running Virtual Machine Management service and Hyper-V module.' }
        try { Import-Module -Name Hyper-V -ErrorAction Stop -WarningAction SilentlyContinue } catch {
            if ($PSVersionTable.PSEdition -ne 'Core') { throw }
            Import-Module -Name Hyper-V -UseWindowsPowerShell -ErrorAction Stop -WarningAction SilentlyContinue
            $script:HvCompat = $true
        }
        $script:HvBackend = 'real'
        $script:HvClean = ((Get-GuardHyperVClaim) -eq '')
    } else {
        . (Join-Path $PSScriptRoot 'standins.ps1')
        $null = Install-HvStandIns -Root $script:HvWork
        $script:HvBackend = 'stand-in'
    }
    $pre = ''
    if ($script:HvCompat) { $pre = ' (through the Windows PowerShell compatibility session)' }
    Write-Host "backend: $($script:HvBackend)$pre; PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)); work folder $($script:HvWork)"
    return $script:HvBackend
}

# What a command named Hyper-V\<name> resolves to: 'stand-in' for the dynamic module the harness installed, 'real' for the
# module on disk. The self-test and every run use it, so a run cannot pass with the wrong backend.
function Get-HvCommandSource([string]$Name) {
    $cmd = Get-Command -Name ('Hyper-V\' + $Name) -ErrorAction Stop | Select-Object -First 1
    if ($cmd.Source -ne 'Hyper-V') { return "other:$($cmd.Source)" }
    $path = ''
    if ($null -ne $cmd.Module -and $cmd.Module.Path) { $path = [string]$cmd.Module.Path }
    if ($path -ne '' -and (Test-Path -LiteralPath $path)) { return 'real' }
    return 'stand-in'
}
function Assert-HvBackend {
    foreach ($n in 'Get-VM', 'Get-VMSwitch', 'New-VHD', 'Get-VMSnapshot') {
        $got = Get-HvCommandSource $n
        if ($got -ne $script:HvBackend) { throw "Hyper-V\$n resolved to '$got', but the backend is '$script:HvBackend'." }
    }
    if ($script:HvBackend -eq 'stand-in') {
        $cim = (Get-Command Get-CimInstance).Source
        if ($cim -ne 'Hyper-V') { throw "Get-CimInstance resolved to the real cmdlet ($cim) in stand-in mode." }
    }
}

# --- helper libraries
# Loads the helper functions of hvlib (and of another package's lib.txt) as global functions, from the same text the scripts
# are built from. Stop-With is replaced by one that records its code and throws, since the real one ends the script.
function Import-HvFunctions([string]$Path) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $defs = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
    if ($defs.Count -lt 3) { throw "only $($defs.Count) functions found in $Path" }
    # A function with inline parameters keeps them in the definition, not its body, so it is defined again from its own text.
    foreach ($d in $defs) { . ([scriptblock]::Create(($d.Extent.Text -replace '^function\s+', 'function global:'))) }
    return $defs.Count
}
function Use-HvLib([string]$Area = 'hvlib') {
    $Override = $script:HvLibOverride
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $base = Join-Path $repo 'server/internal/winmod/hyperv'
    $lib = Join-Path $base 'hvlib/src/lib.txt'
    if ($Override) { $lib = $Override }
    # hostrun's helpers (the journal, folder and task functions every script carries) come first: hvlib's wrappers call them
    $n = Import-HvFunctions (Join-Path $repo 'server/internal/winmod/hostrun/src/lib.txt')
    $n += Import-HvFunctions $lib
    if ($Area -ne 'hvlib') { $n += Import-HvFunctions (Join-Path $base "$Area/src/lib.txt") }
    $global:version = 1
    $global:p = [pscustomobject]@{}
    function global:Stop-With($code, $message) {
        $global:HvStopped = @{ code = [string]$code; message = [string]$message }
        throw 'EASYRMM-TEST-STOP'
    }
    return $n
}

# --- two modeled hosts (ADR-0115 section 1.2): the pair's cases run the host side of both halves in one process
# Use-HvModelHost 'A' makes the journal functions (hvlib's registry wrappers, loaded by Use-HvLib) work on a journal of host A's own,
# HKLM\SOFTWARE\EasyRMM\HyperV-Model-A-<process ID>, never the product's HyperV key, and makes the stand-ins answer for A's VMs;
# Use-HvModelHost '' puts both back. Remove-HvModelHosts deletes the modeled journals. Stand-in backend only. The key carries the
# process ID because the self-test runs the cases in several processes side by side: with one fixed name, one process's
# Remove-HvModelHosts deleted the journal another was still using ("The HyperV-Model-A journal is not there.").
$script:HvModelHosts = New-Object System.Collections.Generic.List[string]
$script:HvModelSaved = $null
$script:HvModelFunctions = @('Initialize-OpRegistry', 'Open-OpKey', 'Test-OpSubKey', 'New-OpSubKey', 'Remove-OpSubKey', 'Get-OpSubKeyNames', 'Get-OpValue',
    'Set-OpValue', 'Read-OpJson', 'Lock-OpJournal', 'Remove-OpRegistry')
function Use-HvModelHost([string]$Name) {
    if ($script:HvBackend -ne 'stand-in') { throw 'Two modeled hosts need the stand-ins.' }
    # The wrappers as Use-HvLib loaded them are kept, and put back as they were for the host '' (a self-test's broken helper stays broken).
    if ($null -eq $script:HvModelSaved) {
        $script:HvModelSaved = @{}
        foreach ($f in $script:HvModelFunctions) { $script:HvModelSaved[$f] = (Get-Command -Name $f -CommandType Function -ErrorAction Stop).ScriptBlock }
    }
    Hyper-V\Set-StandInHost $Name
    if ($Name -eq '') {
        foreach ($f in $script:HvModelFunctions) { Set-Item -LiteralPath ('function:global:' + $f) -Value $script:HvModelSaved[$f] }
        $script:HvModelSaved = $null
        return
    }
    $root = 'HyperV-Model-' + $Name + '-' + $PID
    # A modeled host's journal starts empty in each case that uses it (Remove-HvModelHosts at its end forgets it).
    if (-not $script:HvModelHosts.Contains($root)) {
        Remove-HostRunRegistry $root
        $script:HvModelHosts.Add($root)
    }
    $global:HvModelRoot = $root
    function global:Initialize-OpRegistry { Initialize-HostRunRegistry $global:HvModelRoot @('Ops', 'Tombstones', 'Hold') }
    function global:Open-OpKey([string]$Sub, [bool]$Write) { return (Open-HostRunKey $global:HvModelRoot $Sub $Write) }
    function global:Test-OpSubKey([string]$Sub) { return (Test-HostRunSubKey $global:HvModelRoot $Sub) }
    function global:New-OpSubKey([string]$Sub) { New-HostRunSubKey $global:HvModelRoot $Sub }
    function global:Remove-OpSubKey([string]$Sub) { Remove-HostRunSubKey $global:HvModelRoot $Sub }
    function global:Get-OpSubKeyNames([string]$Sub) { return (Get-HostRunSubKeyNames $global:HvModelRoot $Sub) }
    function global:Get-OpValue([string]$Sub, [string]$Name) { return (Get-HostRunValue $global:HvModelRoot $Sub $Name) }
    function global:Set-OpValue([string]$Sub, [string]$Name, [string]$Text) { Set-HostRunValue $global:HvModelRoot $Sub $Name $Text }
    function global:Read-OpJson([string]$Sub, [string]$Name) { return (Read-HostRunJson $global:HvModelRoot $Sub $Name) }
    function global:Lock-OpJournal { return (Lock-HostRun $global:HvModelRoot) }
    function global:Remove-OpRegistry { Remove-HostRunRegistry $global:HvModelRoot }
}
function Remove-HvModelHosts {
    if ($script:HvBackend -ne 'stand-in') { return }
    Use-HvModelHost ''
    foreach ($root in @($script:HvModelHosts)) { Remove-HostRunRegistry $root }
    $script:HvModelHosts.Clear()
}

# --- checks and cases
function Check([string]$Name, $Got, $Want) {
    # a one-item list comes back from a function as the item itself
    if ($Want -is [array] -and $Got -isnot [array]) { $Got = @($Got) }
    $g = ConvertTo-Json -InputObject $Got -Compress -Depth 8
    $w = ConvertTo-Json -InputObject $Want -Compress -Depth 8
    if ($g -ne $w) { throw "$Name`n    got  $g`n    want $w" }
}
function Check-True([string]$Name, $Cond) { Check $Name ([bool]$Cond) $true }
# The refusal a block ends with: {code, message}, or $null when it returns.
function Get-Stop([scriptblock]$Block) {
    $global:HvStopped = $null
    try { $null = & $Block } catch { if ($_.Exception.Message -ne 'EASYRMM-TEST-STOP') { throw } }
    return $global:HvStopped
}
function New-HvName([string]$Label) { return ('hvci-' + $Label + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)) }
function New-HvFolder([string]$Label) {
    $d = Join-Path $script:HvWork ($Label + '-' + [guid]::NewGuid().ToString('N').Substring(0, 4))
    $null = New-Item -ItemType Directory -Force -Path $d
    return $d
}

function Case([string]$Name, [ValidateSet('pure', 'hyperv', 'standin', 'real')][string]$Needs, [scriptblock]$Body) {
    $label = $script:HvBackend
    if ($Needs -eq 'pure') { $label = 'pure' }
    if (($Needs -eq 'standin' -and $script:HvBackend -ne 'stand-in') -or ($Needs -eq 'real' -and $script:HvBackend -ne 'real')) {
        $script:HvCounts.skip++
        Write-Host ("skip [{0}] {1} (needs {2})" -f $script:HvBackend, $Name, $Needs)
        return
    }
    try {
        $null = & $Body
        $script:HvCounts.pass++
        Write-Host ("ok   [{0}] {1}" -f $label, $Name)
    } catch {
        $script:HvCounts.fail++
        $detail = [string]$_.Exception.Message
        # A refusal that escaped the case (a Stop-With thrown outside Get-Stop) carries only the marker in its message; show the code and text it set.
        if ($detail -eq 'EASYRMM-TEST-STOP' -and $null -ne $global:HvStopped) { $detail = "uncaught stop: $($global:HvStopped.code): $($global:HvStopped.message)" }
        Write-Host ("FAIL [{0}] {1}`n    {2}" -f $label, $Name, ($detail -replace "`n", "`n    "))
    }
}

# --- running a generated script
# Runs server/internal/winmod/hyperv/<Area>/scripts/<Name>.ps1, the file the server embeds, with the parameters on standard input,
# and returns the parsed result line ({ok, version, data, error}).
#   real      in a child process of the same PowerShell edition, as the agent runs it: its own Import-HyperV, its own exit.
#   stand-in  in this process, since the stand-ins live in it. Four things of the text are replaced, each exactly once: the
#             Import-HyperV call (the real module must not replace the stand-ins), standard input, standard output, and the
#             exit of Stop-With (it throws). The first result line is the answer, as the real script's only line would be.
function Get-HvScriptPath([string]$Area, [string]$Name) {
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $f = Join-Path $repo "server/internal/winmod/hyperv/$Area/scripts/$Name.ps1"
    if (-not (Test-Path -LiteralPath $f)) { throw "no generated script $f" }
    return $f
}
function ConvertFrom-HvResultLine([string[]]$Lines, [string]$What) {
    foreach ($l in $Lines) {
        if ($l.StartsWith('EASYRMM-WINMOD-RESULT-V1 ', [StringComparison]::Ordinal)) { return (ConvertFrom-Json -InputObject $l.Substring(25)) }
    }
    throw "$What printed no result line:`n$($Lines -join "`n")"
}
function Invoke-HvScript([string]$Area, [string]$Name, $Params) {
    $json = $Params
    if ($Params -isnot [string]) { $json = ConvertTo-Json -InputObject $Params -Compress -Depth 6 }
    $file = Get-HvScriptPath $Area $Name
    if ($script:HvBackend -eq 'real') {
        $exe = (Get-Process -Id $PID).Path
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $lines = @($json | & $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { [string]$_ }) } finally { $ErrorActionPreference = $old }
        return (ConvertFrom-HvResultLine $lines "$Name (child process)")
    }
    $text = [IO.File]::ReadAllText($file).Replace("`r`n", "`n")
    $swaps = @(
        @{ From = '[Console]::In.ReadToEnd()'; To = '$global:HvStdin' }
        @{ From = '[Console]::Out.WriteLine('; To = '$global:HvOut.Add(' }
        @{ From = "`n    Import-HyperV`n"; To = "`n    `$null = `$null`n" }
        @{ From = "`n    exit 0`n"; To = "`n    throw 'EASYRMM-TEST-EXIT'`n"; Many = $true }
    )
    foreach ($w in $swaps) {
        # Most swaps must match exactly once (a changed count means the script's shape moved and the runner needs updating). `exit 0` is the
        # exception: every `exit 0` in a script must become the throw in process (Stop-With's, and any explicit final one some packages add),
        # so it is replaced wherever it is, requiring only that it is there at least once.
        $many = $w.ContainsKey('Many') -and $w.Many
        $at = $text.IndexOf($w.From, [StringComparison]::Ordinal)
        if ($at -lt 0) { throw "$Name.ps1: '$($w.From.Trim())' is not there; the stand-in runner needs updating" }
        if (-not $many -and $text.IndexOf($w.From, $at + 1, [StringComparison]::Ordinal) -ge 0) { throw "$Name.ps1: '$($w.From.Trim())' is not there exactly once; the stand-in runner needs updating" }
        $text = $text.Replace($w.From, $w.To)
    }
    $global:HvStdin = $json
    $global:HvOut = New-Object 'System.Collections.Generic.List[string]'
    try { & ([scriptblock]::Create($text)) | Out-Null } catch { if ($_.Exception.Message -ne 'EASYRMM-TEST-EXIT') { throw } }
    return (ConvertFrom-HvResultLine $global:HvOut.ToArray() "$Name (in process)")
}
# The refusal code of a result, or '' for ok.
function Get-HvCode($Result) {
    if ($Result.ok -eq $true) { return '' }
    return [string]$Result.error.code
}

# The runner's text a generated script carries, decoded by the script's own lines.
function Get-HvRunnerText([string]$script) {
    $helper = [regex]::Match($script, '(?ms)^function Expand-HvText\(.*?^\}\r?$')
    $line = [regex]::Match($script, '(?m)^\$HvRunText = Expand-HvText ''[^'']+''')
    if (-not $helper.Success -or -not $line.Success) { throw 'the script carries no runner text; run gen.sh' }
    return (& ([scriptblock]::Create($helper.Value + "`n" + $line.Value + "`n" + '$HvRunText')))
}

# --- the runner's world
# For cases whose operations the real SYSTEM runner does. With no agent service the runner removes its task, folder and journal
# after 30 idle seconds, so an operation started just then finds its task gone (runner_unavailable, not_armed). On a host the
# agent is what starts operations, so the service is there; a stand-in for it is made here. Call only when $script:HvClean.
function Start-HvRunnerWorld {
    if (-not (New-GuardStandInAgent)) { throw 'the stand-in agent service could not be made' }
    Remove-OpRegistry
}
# Removes the runner's tasks, process, folder and journal and the stand-in service. Left behind, they read as a real machine's
# world, and every later proof of the runner skips itself. Call only when $script:HvClean.
function Remove-HvRunnerWorld {
    if (-not (Get-Command -Name Remove-OpRegistry -ErrorAction SilentlyContinue)) { return }
    try {
        $info = Read-OpJson '' 'Runner'
        if ($null -ne $info) { Stop-Process -Id ([int]$info.pid) -Force -ErrorAction SilentlyContinue }
    } catch { $null = $_ }
    Start-Sleep -Seconds 2
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName.StartsWith('EasyRMM Hyper-V ', [StringComparison]::Ordinal) })) {
        Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-GuardStandInAgent
    Remove-OpRegistry
    $dir = Get-RunnerFolder
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- cleanup
# Removes what the real backend's cases made, whatever happened. Returns the findings (empty when clean).
function Remove-HvReal {
    $left = New-Object System.Collections.Generic.List[string]
    if ($script:HvBackend -ne 'real') { return @() }
    foreach ($vm in @(Hyper-V\Get-VM -Name 'hvci-*' -ErrorAction SilentlyContinue)) {
        try {
            # a saved VM has nothing to turn off; Remove-VM takes it as it is
            if ([string]$vm.State -ne 'Off' -and [string]$vm.State -ne 'Saved') { Hyper-V\Stop-VM -VM $vm -TurnOff -Force -ErrorAction Stop }
            Hyper-V\Remove-VM -VM $vm -Force -ErrorAction Stop
        } catch { $left.Add("VM $($vm.Name): $($_.Exception.Message)") }
    }
    foreach ($sw in @(Hyper-V\Get-VMSwitch -Name 'hvci-*' -ErrorAction SilentlyContinue)) {
        try { Hyper-V\Remove-VMSwitch -VMSwitch $sw -Force -ErrorAction Stop } catch { $left.Add("switch $($sw.Name): $($_.Exception.Message)") }
    }
    foreach ($vm in @(Hyper-V\Get-VM -Name 'hvci-*' -ErrorAction SilentlyContinue)) { $left.Add("VM $($vm.Name) is still there") }
    foreach ($sw in @(Hyper-V\Get-VMSwitch -Name 'hvci-*' -ErrorAction SilentlyContinue)) { $left.Add("switch $($sw.Name) is still there") }
    return $left.ToArray()
}
function Remove-HvWork {
    if (-not $script:HvWork -or -not (Test-Path -LiteralPath $script:HvWork)) { return }
    # a junction made by a case is removed itself, never followed
    foreach ($j in @(Get-ChildItem -LiteralPath $script:HvWork -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { ([int]$_.Attributes -band [int][IO.FileAttributes]::ReparsePoint) -ne 0 })) {
        cmd.exe /c rmdir "`"$($j.FullName)`"" | Out-Null
    }
    for ($i = 0; $i -lt 5; $i++) {
        try { Remove-Item -LiteralPath $script:HvWork -Recurse -Force -ErrorAction Stop; return } catch { Start-Sleep -Seconds 1 }
    }
    Write-Host "could not remove $($script:HvWork)"
}
