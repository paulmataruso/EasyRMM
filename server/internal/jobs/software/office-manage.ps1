# ---- update, repair, change channel and uninstall (ADR-0105) ---------------------------
# Joined into office.ps1 in front of its closing call (software_office.go), so
# these functions share the request reader, the allow-lists, the facts and the
# Office Deployment Tool code above. They act on the Click-to-Run Office that
# is installed; exit 3 says there is none.

# ---- what an Office Deployment Tool failure says ------------------------------------
# Read-OdtLogError finds the first error in an ODT log (text, tab-separated
# lines: time, program, thread, ., area, tag, level, message) and returns
# @{ Code; Message; File } or $null. An error line has an "ErrorCode" that is
# not 0 (area "Click-To-Run Non Task Error", level Unexpected or Monitorable).
# The file is the .cab or .dat a failed download asked for, when the log names one.
function Read-OdtLogError([string[]]$Lines) {
    $found = $null
    $file = ''
    foreach ($line in $Lines) {
        if (-not $found -and $line -match '\tClick-To-Run Non Task Error\t' -and $line -match '"ErrorCode":\s*([1-9][0-9]*)') {
            $code = [int]$Matches[1]
            $msg = ''
            if ($line -match '"ErrorMessage":\s*"([^"]+)"') { $msg = $Matches[1] }
            if (-not $msg -and $line -match '\\"message\\":\\"([^"\\]+)\\"') { $msg = $Matches[1] }
            $found = @{ Code = $code; Message = $msg; File = '' }
        }
        if (-not $file -and $line -match 'sourcePath[^h]*(https?://[^\s"\\]+/Office/Data/([^\s"\\/]+))') { $file = $Matches[2] }
    }
    if ($found) { $found.File = $file }
    return $found
}

# Get-OdtErrorText is what an ODT failure says in the job: the first error of
# setup.exe's own log, its code and a plain cause, never the telemetry tail.
# Codes 400 and 404 are HTTP answers of the Office CDN (a build that the chosen
# channel does not offer); the rc.31 change-channel proof shows 400 for
# v64_<installed build>.cab on the other channel.
function Get-OdtErrorText([datetime]$Since = $script:OdtStarted) {
    $lines = @()
    $dirs = @($env:TEMP, (Join-Path $env:SystemRoot 'Temp')) | Where-Object { $_ } | Select-Object -Unique
    $files = foreach ($d in $dirs) { Get-ChildItem -LiteralPath $d -Filter "$($env:COMPUTERNAME)-*.log" -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $Since } }
    foreach ($one in ($files | Sort-Object CreationTime)) { $lines += @(Get-Content -LiteralPath $one.FullName -ErrorAction SilentlyContinue) }
    return (Format-OdtError $lines)
}

# Format-OdtError is the sentence for the lines of an ODT log.
function Format-OdtError([string[]]$Lines) {
    $e = Read-OdtLogError $Lines
    if (-not $e) { return 'The Office setup log names no error.' }
    $cause = switch ($e.Code) {
        { $_ -in 400, 404 } { if ($e.File) { "the Office download server has no file $($e.File), so that build is not offered on this channel." } else { 'the Office download server did not give a file Office setup asked for.' } }
        default { if ($e.Message) { "$($e.Message)." } else { 'Office setup gives no further cause.' } }
    }
    return "First error in the Office setup log: code $($e.Code); $cause"
}

$script:ManageActions = @('update', 'repair', 'change_channel', 'uninstall')

function Get-OfficeVerb([string]$Action) {
    switch ($Action) { 'update' { return 'update' } 'repair' { return 'repair' } 'change_channel' { return 'change the channel of' } 'uninstall' { return 'uninstall' } }
    return $Action
}

# Test-OfficeManageRequest returns the first thing wrong with a request that is
# not an install, or $null. Products are optional except for a channel change.
function Test-OfficeManageRequest($r) {
    if ($r.Action -cnotin $script:ManageActions) { return "The action '$($r.Action)' is not one this script runs." }
    if ($r.Products.Count -gt 6) { return 'Choose at most six Office products.' }
    if ($r.Action -eq 'change_channel' -and $r.Products.Count -eq 0) { return 'Choose the Office products to keep on the new channel.' }
    foreach ($p in $r.Products) {
        if ($p -cnotin @($script:Products.Keys)) { return 'An Office product ID is not one EasyRMM knows.' }
    }
    if ($r.Action -eq 'change_channel' -and -not $r.Channel) { return 'Choose the channel to change to.' }
    if ($r.Channel) {
        $ch = $script:Channels[$r.Channel]
        if (-not $ch -or $r.Channel -cnotin @($script:Channels.Keys)) { return 'The update channel is not one EasyRMM offers.' }
        foreach ($p in $r.Products) {
            $fam = Get-OfficeFamily $p
            $ok = $ch[1] -eq $fam
            if (-not $ok -and (Get-OfficeRole $p) -ne 'suite' -and $fam -ne 'm365' -and $ch[1] -eq 'm365') { $ok = $true }
            if (-not $ok) { return 'The update channel does not belong to the chosen Office products.' }
        }
    }
    if ($r.Version) {
        if ($r.Action -in @('repair', 'uninstall')) { return 'A version is only used when updating or changing the channel.' }
        if ($r.Version -cnotmatch '^16\.0\.[0-9]{4,6}\.[0-9]{4,6}\z') { return 'The Office version is not valid.' }
    }
    if ($r.Languages.Count -gt 20) { return 'Too many languages.' }
    foreach ($l in $r.Languages) { if ($l -cnotmatch $script:LangPattern) { return 'A language code is not valid.' } }
    foreach ($a in $r.ExcludeApps) { if ($a -cnotin $script:ExcludeApps) { return 'An app to leave out is not one EasyRMM knows.' } }
    if ($r.Action -in @('update', 'change_channel') -and -not $r.AcceptEula) { return 'The licence terms were not accepted, so Office is not changed.' }
    return $null
}

function Get-OfficeClientPath([string]$Name) {
    $common = if ($env:CommonProgramW6432) { $env:CommonProgramW6432 } else { $env:CommonProgramFiles }
    return (Join-Path $common "Microsoft Shared\ClickToRun\$Name")
}

# Get-OfficeManageProblems is what stops a repair, channel change or uninstall
# before anything changes (an update only needs no other install running).
function Get-OfficeManageProblems($r, $facts) {
    $out = @()
    if ($facts.OtherInstall) { $out += "Another Office install is running ($($facts.OtherInstall)); wait for it, then try again." }
    if ($r.Action -ne 'update') {
        if ($facts.PendingReboot) { $out += "Restart the computer, then try again ($($facts.PendingReboot) is waiting for a restart)." }
        if ($facts.Running.Count -gt 0 -and -not $r.CloseApps) {
            $out += "Office apps are open ($($facts.Running -join ', ')); close them, or choose to close them first."
        }
    }
    return $out
}

# Wait-OfficeProcess waits for a started process until Deadline, saying how long
# it has run every poll. It never stops the process; it returns @{ Exit; TimedOut }.
function Wait-OfficeProcess($Process, [datetime]$Deadline, [string]$What) {
    $null = $Process.Handle
    $start = Get-Date
    while (-not $Process.WaitForExit($script:PollSeconds * 1000)) {
        Say ("{0} is working: {1} min." -f $What, [int]((Get-Date) - $start).TotalMinutes)
        if ((Get-Date) -ge $Deadline) { return @{ Exit = $null; TimedOut = $true } }
    }
    return @{ Exit = $Process.ExitCode; TimedOut = $false }
}

# Invoke-OfficeClientUpdate asks Click-to-Run to look for an update now. It is
# the request win.software.office-update makes (the library script
# office-update.ps1: same client, same arguments, same refusals); a test keeps
# the two in step. Returns 0 or 1.
function Invoke-OfficeClientUpdate([bool]$CloseApps) {
    $cfg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue
    $pol = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\office\16.0\common\officeupdate' -ErrorAction SilentlyContinue
    $policy = if ($pol) { "$($pol.enableautomaticupdates)" } else { '' }
    $enabled = if ($cfg) { "$($cfg.UpdatesEnabled)" } else { '' }
    if ($policy -eq '0') { Say 'Nothing was asked for: a policy turns updates off for Office on this computer.'; return 1 }
    if ($enabled -eq 'False' -and $policy -ne '1') { Say 'Nothing was asked for: updates are turned off in the Office configuration of this computer.'; return 1 }
    $client = Get-OfficeClientPath 'OfficeC2RClient.exe'
    if (-not (Test-Path -LiteralPath $client -PathType Leaf)) { Say "Nothing was asked for: the Click-to-Run client is missing ($client); Office may need a repair."; return 1 }
    $close = if ($CloseApps) { 'true' } else { 'false' }
    $arguments = @('/update', 'user', 'updatepromptuser=false', ('forceappshutdown=' + $close), 'displaylevel=false')
    Say ('+ OfficeC2RClient.exe ' + ($arguments -join ' '))
    try { $p = Start-Process -FilePath $client -ArgumentList $arguments -PassThru -WindowStyle Hidden }
    catch { Say "The update was not asked for: the Click-to-Run client could not be started: $($_.Exception.Message)"; return 1 }
    $null = $p.Handle
    if (-not $p.WaitForExit(120000)) { Say 'Office was asked to update now, and its client is still working after two minutes. Look at the version again later.'; return 0 }
    if ($p.ExitCode -ne 0) { Say "The update was not asked for: the Click-to-Run client ended with exit code $($p.ExitCode)."; return 1 }
    $how = if ($CloseApps) { 'open Office programs are closed for it, and unsaved work in them can be lost' } else { 'open Office programs stay open, and the update is finished when they are closed' }
    Say "Office was asked to update now; it downloads and installs in the background, and $how. Look at the version again later: this does not wait for it."
    return 0
}

# Find-OfficeApp maps an installed ExcludedApps value to its allow-listed name, or ''.
function Find-OfficeApp([string]$Name) {
    foreach ($a in $script:ExcludeApps) { if ($a -ieq $Name) { return $a } }
    return ''
}

# New-OfficeManageXml builds the /configure file of a pinned-build update, a
# channel change or an uninstall, with System.Xml like the install's.
function New-OfficeManageXml($r, $c, [string[]]$Ids) {
    $doc = New-Object System.Xml.XmlDocument
    $cfg = $doc.CreateElement('Configuration')
    $null = $doc.AppendChild($cfg)
    if ($r.Action -eq 'uninstall') {
        if ($Ids.Count -eq 0) {
            $null = Add-OfficeElement $doc $cfg 'Remove' ([ordered]@{ All = 'TRUE' })
        } else {
            $rm = Add-OfficeElement $doc $cfg 'Remove' $null
            foreach ($id in $Ids) { $null = Add-OfficeElement $doc $rm 'Product' ([ordered]@{ ID = $id }) }
        }
    } else {
        $channel = if ($r.Action -eq 'change_channel') { $r.Channel } else { Get-OfficeChannelFromCdn $c.CDNBaseUrl }
        # No Version on a channel change: the Office Deployment Tool then takes the
        # newest build of the new channel. Version="MatchInstalled" asks the new
        # channel for the build that is installed now, which it does not have: the
        # rc.31 proof got HTTP 400 for v64_<installed build>.cab (exit 400).
        $version = $r.Version
        $bits = if ($c.Platform -eq 'x86') { '32' } else { '64' }
        $attrs = [ordered]@{ OfficeClientEdition = $bits; Channel = $channel }
        if ($version) { $attrs['Version'] = $version }
        $add = Add-OfficeElement $doc $cfg 'Add' $attrs
        $skip = @($r.ExcludeApps)
        if ($skip.Count -eq 0) { $skip = @($c.ExcludedApps | ForEach-Object { Find-OfficeApp $_ } | Where-Object { $_ }) }
        foreach ($id in $Ids) {
            $pe = Add-OfficeElement $doc $add 'Product' ([ordered]@{ ID = $id })
            if ($r.Languages.Count -gt 0 -and $r.Action -eq 'change_channel') {
                foreach ($l in $r.Languages) { $null = Add-OfficeElement $doc $pe 'Language' ([ordered]@{ ID = $l }) }
            } else {
                $null = Add-OfficeElement $doc $pe 'Language' ([ordered]@{ ID = 'MatchInstalled' })
            }
            if ((Get-OfficeRole $id) -eq 'suite') {
                foreach ($a in $skip) { $null = Add-OfficeElement $doc $pe 'ExcludeApp' ([ordered]@{ ID = $a }) }
            }
        }
    }
    $null = Add-OfficeElement $doc $cfg 'Property' ([ordered]@{ Name = 'FORCEAPPSHUTDOWN'; Value = $(if ($r.CloseApps) { 'TRUE' } else { 'FALSE' }) })
    $null = Add-OfficeElement $doc $cfg 'Display' ([ordered]@{ Level = 'None'; AcceptEULA = 'TRUE' })
    return $doc.OuterXml
}

# Invoke-OfficeOdt runs setup.exe /configure for a file of XML in its own work
# folder and returns @{ Code; Exit; TimedOut }. Code is set (2) when the network
# check refused; the folder is kept while a timed-out setup.exe still uses it.
function Invoke-OfficeOdt([string]$Xml, [string]$Label, [datetime]$Deadline, [string]$OdtSource = '', [bool]$RetryOnce = $false) {
    $net = Test-OfficeNetwork $OdtSource
    if ($net) { Say $net; return @{ Code = 2; Exit = $null; TimedOut = $false } }
    Remove-StaleOfficeFolders
    $folder = New-OfficeWorkFolder $env:EASYRMM_RUN_ID
    $keep = $false
    try {
        $setup = Get-OdtSetup $folder $OdtSource
        $file = Join-Path $folder 'configuration.xml'
        [IO.File]::WriteAllText($file, $Xml, (New-Object Text.UTF8Encoding($false)))
        Say "+ setup.exe /configure ($Label)"
        $res = Invoke-OdtSetup $setup $file $Deadline
        if ($RetryOnce -and -not $res.TimedOut -and $res.Exit -ne 0) { $res = Restart-ClickToRunAndRetry $setup $file $Deadline }
        if ($res.TimedOut) { $keep = $true }
        # The log is in the folder that goes away below, so its first error is read now.
        $text = if ($res.Exit -ne 0 -and -not $res.TimedOut) { Get-OdtErrorText } else { '' }
        return @{ Code = $null; Exit = $res.Exit; TimedOut = $res.TimedOut; ErrorText = $text }
    } finally {
        if ($folder -and -not $keep) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-OfficeStillRunning([string]$Action) {
    return "Office is still working in the background; run $(Get-OfficeVerb $Action) again to check."
}

# Invoke-OfficeManage is the whole of update, repair, change channel and
# uninstall. Exit: 0 done, 1 failed or partly installed, 2 refused, 3 no
# Click-to-Run Office, 5 still working.
function Invoke-OfficeManage($r) {
    try {
        $act = $r.Action
        $deadline = (Get-Date).AddSeconds([math]::Max(60, $r.TimeoutSeconds - 600))
        $facts = Get-OfficeFacts
        $c = $facts.C2R
        if (-not $c) {
            if ($act -eq 'uninstall') {
                Say 'No Click-to-Run Office is installed on this computer; there is nothing to remove.'
                if ($facts.MsiOffice.Count -gt 0) { Say "Office from an installer (MSI) is on this computer ($($facts.MsiOffice[0])); it is not removed here." }
                return 0
            }
            Say "Office is not installed by Click-to-Run on this computer, so there is nothing to $(Get-OfficeVerb $act)."
            return 3
        }
        if ($c.ProductReleaseIds.Count -eq 0 -and $act -ne 'uninstall') {
            Say 'Office is partly installed on this computer (an earlier install did not finish): run Uninstall, which removes it, then Install.'
            return 1
        }
        $problems = @(Get-OfficeManageProblems $r $facts)
        if ($problems.Count -gt 0) { foreach ($p in $problems) { Say $p }; return 2 }
        $installed = @($c.ProductReleaseIds | Where-Object { $script:Products.ContainsKey($_) })
        $haveChannel = Get-OfficeChannelFromCdn $c.CDNBaseUrl
        $code = 0

        if ($act -eq 'update' -and -not $r.Version) {
            $code = Invoke-OfficeClientUpdate $r.CloseApps
            Write-OfficeReadBack ''
            return $code
        }

        if ($act -eq 'repair') {
            $client = Get-OfficeClientPath 'OfficeClickToRun.exe'
            if (-not (Test-Path -LiteralPath $client -PathType Leaf)) { Say "The Click-to-Run client is missing ($client); Office cannot be repaired. Run Uninstall, then Install."; return 1 }
            $culture = "$((Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue).ClientCulture)"
            if ($culture -cnotmatch $script:LangPattern) { $culture = if ($r.Languages.Count -gt 0) { $r.Languages[0] } else { 'en-us' } }
            $plat = if ($c.Platform -eq 'x86') { 'x86' } else { 'x64' }
            $close = if ($r.CloseApps) { 'true' } else { 'false' }
            $arguments = @('scenario=Repair', "platform=$plat", "culture=$culture", "forceappshutdown=$close", 'RepairType=QuickRepair', 'DisplayLevel=False')
            Say ('+ OfficeClickToRun.exe ' + ($arguments -join ' '))
            $p = Start-Process -FilePath $client -ArgumentList $arguments -PassThru -WindowStyle Hidden
            $w = Wait-OfficeProcess $p $deadline 'Office repair'
            if ($w.TimedOut) { Say (Get-OfficeStillRunning $act); return 5 }
            if ($w.Exit -ne 0) { Say "The repair failed (OfficeClickToRun.exe exit $($w.Exit))."; return 1 }
            Say 'Office was repaired (quick repair).'
            Write-OfficeReadBack ''
            return 0
        }

        if ($act -eq 'uninstall') {
            $ids = @()
            $partial = ($c.ProductReleaseIds.Count -eq 0)
            if ($r.Products.Count -gt 0 -and -not $partial) {
                $ids = @($r.Products | Where-Object { $c.ProductReleaseIds -contains $_ })
                if ($ids.Count -eq 0) { Say 'None of those products is installed; there is nothing to remove.'; return 0 }
            }
            $what = if ($ids.Count -gt 0) { $ids -join ', ' } elseif ($partial) { 'the partly installed Office' } else { 'all of Office' }
            $freed = if ($partial) { Get-OfficeC2RSize } else { 0 }
            # A partial install has no product to name: Remove All is Microsoft's documented way out.
            $res = Invoke-OfficeOdt (New-OfficeManageXml $r $c $ids) "uninstall $what" $deadline $r.OdtSource $partial
            if ($res.Code) { return $res.Code }
            if ($res.TimedOut) { Say (Get-OfficeStillRunning $act); return 5 }
            $left = (Get-OfficeFacts).C2R
            $still = @()
            if ($left) { $still = @($left.ProductReleaseIds | Where-Object { $ids.Count -eq 0 -or $ids -contains $_ }) }
            if ($res.Exit -ne 0 -or $still.Count -gt 0) {
                Say "Office setup finished (exit $($res.Exit)) but $(if ($still.Count -gt 0) { $still -join ', ' } else { 'Office' }) is still installed. $($res.ErrorText)"
                return 1
            }
            Say "Removed $what.$(if ($partial) { " It had about $freed MB of downloaded files." })"
            if ((Get-OfficeFacts).PendingReboot) { Say 'Restart needed to finish removing Office.' }
            return 0
        }

        # update to a pinned build, or change channel: both are /configure on the installed products.
        $ids = $installed
        if ($act -eq 'change_channel') {
            $have = ''
            foreach ($id in $installed) { if ((Get-OfficeRole $id) -eq 'suite') { $have = Get-OfficeFamily $id } }
            if (-not $have -and $installed.Count -gt 0) { $have = Get-OfficeFamily $installed[0] }
            if ($have -ne (Get-OfficeRequestFamily $r)) {
                Say 'Microsoft 365 Apps and Office LTSC cannot be changed into each other; uninstall the installed Office, then install the other.'
                return 2
            }
            $ids = @($r.Products)
        } elseif (-not $haveChannel) {
            Say 'The installed Office has an update channel EasyRMM does not recognise, so it was left alone.'
            return 2
        }
        if ($ids.Count -eq 0) { Say 'The installed Office has no product EasyRMM manages, so it was left alone.'; return 2 }
        $label = if ($act -eq 'change_channel') { "channel $($r.Channel)" } else { "build $($r.Version) on $haveChannel" }
        $res = Invoke-OfficeOdt (New-OfficeManageXml $r $c $ids) $label $deadline $r.OdtSource
        if ($res.Code) { return $res.Code }
        if ($res.TimedOut) { Say (Get-OfficeStillRunning $act); return 5 }
        if ($res.Exit -ne 0) { Say "Office setup failed (exit $($res.Exit)). $($res.ErrorText)"; return 1 }
        $now = (Get-OfficeFacts).C2R
        if ($act -eq 'change_channel') {
            $got = if ($now) { Get-OfficeChannelFromCdn $now.CDNBaseUrl } else { '' }
            if ($got -eq $r.Channel) { Say "Office is now on the $($r.Channel) channel." }
            else {
                Say "The channel was set to $($r.Channel); the switch completes at the next update, so Office is asked to update now."
                $code = Invoke-OfficeClientUpdate $r.CloseApps
            }
        } else { Say "Office was updated to build $($r.Version)." }
        Write-OfficeReadBack ''
        return $code
    } catch {
        Say "Office $(Get-OfficeVerb $r.Action) failed: $($_.Exception.Message)"
        return 1
    }
}
