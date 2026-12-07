# EasyRMM Microsoft Office install through the Office Deployment Tool (ADR-0105),
# run by the EasyRMM agent as LocalSystem. One argument: the request as JSON, or
# the same JSON as base64 of its UTF-8 bytes (no quoting to get wrong). The
# EasyRMM server has already checked and resolved every value against its own
# tables (server/internal/office); this script checks them again against short
# allow-lists, because what it writes into configuration.xml must never come
# from anything else.
#
# Exit codes: 0 done (also "already installed") - 1 ODT or Office failed -
# 2 refused before anything changed - 4 installed but volume activation not
# confirmed - 5 still installing in the background (run Install again to check).
# Exit 3 (not installed) belongs to the update, repair and change actions,
# which are in office-manage.ps1 (joined in before the call at the end).
#
# The Office Deployment Tool is fetched on the device and checked by signature
# (Test-OfficeSignature), never by a pinned hash; nothing in this script skips
# that check. Prepended: adminonly.ps1 (not used here).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:OdtUrl = 'https://go.microsoft.com/fwlink/p/?LinkID=626065'
$script:OdtHosts = @('go.microsoft.com', 'download.microsoft.com', 'www.microsoft.com')
$script:OdtSubject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
$script:OdtMinVersion = [version]'16.0.19000.0'
$script:NetHosts = @('go.microsoft.com', 'officecdn.microsoft.com', 'download.microsoft.com')
$script:PollSeconds = 15

# Product ID -> family:role. The EEA "no Teams" forms are the server's swap for the two M365 suites.
$script:Products = @{
    'O365ProPlusRetail' = 'm365:suite'; 'O365BusinessRetail' = 'm365:suite'
    'O365ProPlusEEANoTeamsRetail' = 'm365:suite'; 'O365BusinessEEANoTeamsRetail' = 'm365:suite'
    'VisioProRetail' = 'm365:visio'; 'ProjectProRetail' = 'm365:project'
    'ProPlus2024Volume' = 'ltsc2024:suite'; 'Standard2024Volume' = 'ltsc2024:suite'
    'VisioPro2024Volume' = 'ltsc2024:visio'; 'VisioStd2024Volume' = 'ltsc2024:visio'
    'ProjectPro2024Volume' = 'ltsc2024:project'; 'ProjectStd2024Volume' = 'ltsc2024:project'
    'ProPlus2021Volume' = 'ltsc2021:suite'; 'Standard2021Volume' = 'ltsc2021:suite'
    'VisioPro2021Volume' = 'ltsc2021:visio'; 'VisioStd2021Volume' = 'ltsc2021:visio'
    'ProjectPro2021Volume' = 'ltsc2021:project'; 'ProjectStd2021Volume' = 'ltsc2021:project'
}
# Channel -> its CDN folder (the feed's cdnBaseUrl ends in it) and the families that may use it.
$script:Channels = @{
    'Current' = @('492350f6-3a01-4f97-b9c0-c7c6ddf67d60', 'm365')
    'MonthlyEnterprise' = @('55336b82-a18d-4dd6-b5f6-9e5095c314a6', 'm365')
    'SemiAnnual' = @('7ffbc6bf-bc32-4f92-8982-f9dd17fd3114', 'm365')
    'CurrentPreview' = @('64256afe-f5d9-4f86-8936-8840a6a4f5be', 'm365')
    'SemiAnnualPreview' = @('b8f9b850-328d-4355-9145-c59439a0c4cf', 'm365')
    'PerpetualVL2024' = @('7983bac0-e531-40cf-be00-fd24fe66619c', 'ltsc2024')
    'PerpetualVL2021' = @('5030841d-c919-4594-8d2d-84ae4f96e58e', 'ltsc2021')
}
$script:ExcludeApps = @('Access', 'Excel', 'Groove', 'Lync', 'OneNote', 'Outlook', 'OutlookForWindows', 'PowerPoint', 'Publisher', 'Teams', 'Word')
$script:OfficeProcesses = @('WINWORD', 'EXCEL', 'OUTLOOK', 'POWERPNT', 'ONENOTE', 'MSACCESS', 'VISIO', 'WINPROJ', 'MSPUB', 'lync')
$script:HostPattern = '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z'
$script:LangPattern = '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,3}\z'

function Say([string]$Text) { Write-Host $Text }

function Get-OfficeFamily([string]$Id) {
    if ($script:Products.ContainsKey($Id)) { return $script:Products[$Id].Split(':')[0] }
    return ''
}
function Get-OfficeRole([string]$Id) {
    if ($script:Products.ContainsKey($Id)) { return $script:Products[$Id].Split(':')[1] }
    return ''
}

# ---- the request ------------------------------------------------------------

function ConvertFrom-OfficeArgument([string]$Text) {
    $t = "$Text".Trim()
    if (-not $t) { throw 'The request is missing.' }
    if (-not $t.StartsWith('{')) {
        try { $t = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($t)) }
        catch { throw 'The request is neither JSON nor base64 of JSON.' }
    }
    try { $j = $t | ConvertFrom-Json } catch { throw 'The request is not valid JSON.' }
    $act = $j.activation
    $r = @{
        Action = "$($j.action)"; Channel = "$($j.channel)"; Version = "$($j.version)"; Edition = "$($j.edition)"
        Products = @($j.products | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
        Languages = @($j.languages | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
        ExcludeApps = @($j.excludeApps | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
        RemoveOld = if ($j.removeOld) { "$($j.removeOld)" } else { 'none' }
        CloseApps = ($j.closeApps -eq $true); Shared = ($j.shared -eq $true); AcceptEula = ($j.acceptEula -eq $true)
        Mode = if ($act -and $act.mode) { "$($act.mode)" } else { 'signin' }
        KmsHost = if ($act -and $act.kmsHost) { "$($act.kmsHost)" } else { '' }
        KmsPort = if ($act -and $act.kmsPort) { $act.kmsPort } else { 0 }
        OdtSource = "$($j.odtSource)"
        TimeoutSeconds = if ($j.timeoutSeconds) { [int]$j.timeoutSeconds } else { 14400 }
    }
    return $r
}

# Test-OfficeRequest returns the first thing wrong with a request, or $null.
function Test-OfficeRequest($r) {
    if ($r.Action -ne 'install') { return (Test-OfficeManageRequest $r) }
    if ($r.Products.Count -eq 0 -or $r.Products.Count -gt 6) { return 'Choose one to six Office products.' }
    $suite = 0; $visio = 0; $project = 0; $families = @()
    foreach ($p in $r.Products) {
        if ($p -cnotin @($script:Products.Keys)) { return 'An Office product ID is not one EasyRMM knows.' }
        switch (Get-OfficeRole $p) { 'suite' { $suite++ } 'visio' { $visio++ } 'project' { $project++ } }
        $families += Get-OfficeFamily $p
    }
    if ($suite -gt 1 -or $visio -gt 1 -or $project -gt 1) { return 'Choose at most one Office suite, one Visio and one Project edition.' }
    $ch = $script:Channels[$r.Channel]
    if (-not $ch -or $r.Channel -cnotin @($script:Channels.Keys)) { return 'The update channel is not one EasyRMM offers.' }
    foreach ($p in $r.Products) {
        $fam = Get-OfficeFamily $p
        $ok = $ch[1] -eq $fam
        # Visio and Project LTSC may follow a Microsoft 365 channel (ltsc/2024/update).
        if (-not $ok -and (Get-OfficeRole $p) -ne 'suite' -and $fam -ne 'm365' -and $ch[1] -eq 'm365') { $ok = $true }
        if (-not $ok) { return 'The update channel does not belong to the chosen Office products.' }
    }
    if ($r.Version -and $r.Version -cnotmatch '^16\.0\.[0-9]{4,6}\.[0-9]{4,6}\z') { return 'The Office version is not valid.' }
    if ($r.Edition -notin @('32', '64')) { return 'Choose 32-bit or 64-bit Office.' }
    if ($r.Languages.Count -gt 20) { return 'Too many languages.' }
    foreach ($l in $r.Languages) { if ($l -cnotmatch $script:LangPattern) { return 'A language code is not valid.' } }
    foreach ($a in $r.ExcludeApps) { if ($a -cnotin $script:ExcludeApps) { return 'An app to leave out is not one EasyRMM knows.' } }
    if ($r.RemoveOld -notin @('none', 'msi', 'c2r', 'both')) { return 'The old-Office option is not valid.' }
    if ($r.Mode -notin @('signin', 'kms')) { return 'The activation mode is not valid.' }
    $volume = -not ($families -contains 'm365')
    $mixed = ($families -contains 'm365') -and ($families -contains 'ltsc2024' -or $families -contains 'ltsc2021')
    if ($r.Mode -eq 'kms' -and -not ($volume -or $mixed)) { return 'KMS activation is only for volume (LTSC) products.' }
    if ($r.Shared -and ($families -notcontains 'm365' -or $volume -or $mixed)) { return 'Shared computer activation is only for Microsoft 365 Apps.' }
    if ($r.Mode -eq 'kms') {
        if ($r.KmsHost) {
            if ($r.KmsHost -cnotmatch $script:HostPattern -or $r.KmsHost.EndsWith('.') -or $r.KmsHost -match '\.\.') { return 'The KMS host is not a valid host name or IPv4 address.' }
        }
        $port = 0
        if ($r.KmsPort -and (-not [int]::TryParse("$($r.KmsPort)", [ref]$port) -or $port -lt 1 -or $port -gt 65535)) { return 'The KMS port is not valid.' }
    } elseif ($r.KmsHost) { return 'A KMS host is only for KMS activation.' }
    if (-not $r.AcceptEula) { return "The licence terms were not accepted, so Office is not installed." }
    return $null
}

# Get-OfficeSuiteFamily is the family the request installs (its suite, else its first product).
function Get-OfficeRequestFamily($r) {
    foreach ($p in $r.Products) { if ((Get-OfficeRole $p) -eq 'suite') { return (Get-OfficeFamily $p) } }
    return (Get-OfficeFamily $r.Products[0])
}

# ---- configuration.xml --------------------------------------------------------

function Add-OfficeElement($Doc, $Parent, [string]$Name, [System.Collections.Specialized.OrderedDictionary]$Attrs) {
    $e = $Doc.CreateElement($Name)
    if ($Attrs) { foreach ($k in $Attrs.Keys) { $e.SetAttribute($k, [string]$Attrs[$k]) } }
    $null = $Parent.AppendChild($e)
    return $e
}

# New-OfficeConfigXml builds the install configuration with System.Xml, so no
# value is ever pasted into markup. Add mode: take what is installed (channel
# and bitness from Resolve-OfficePlan) and match its version and languages.
function New-OfficeConfigXml($r, $Plan) {
    $doc = New-Object System.Xml.XmlDocument
    $cfg = $doc.CreateElement('Configuration')
    $null = $doc.AppendChild($cfg)
    $add = [ordered]@{ OfficeClientEdition = $r.Edition; Channel = $r.Channel }
    if ($Plan -and $Plan.AddMode) {
        $add['OfficeClientEdition'] = $Plan.Edition
        $add['Channel'] = $Plan.Channel
        $add['Version'] = 'MatchInstalled'
    } elseif ($r.Version) { $add['Version'] = $r.Version }
    $addEl = Add-OfficeElement $doc $cfg 'Add' $add
    $list = if ($Plan -and $Plan.AddMode -and $Plan.Missing) { @($Plan.Missing) } else { @($r.Products) }
    $langAdd = [bool]($Plan -and $Plan.AddLanguages)
    foreach ($p in $list) {
        $pattrs = [ordered]@{ ID = $p }
        if ($r.Mode -eq 'kms' -and $script:Gvlk.ContainsKey($p)) { $pattrs['PIDKEY'] = $script:Gvlk[$p] }
        $pe = Add-OfficeElement $doc $addEl 'Product' $pattrs
        if ($langAdd) {
            foreach ($l in $Plan.AddLanguages) { $null = Add-OfficeElement $doc $pe 'Language' ([ordered]@{ ID = $l }) }
        } elseif ($Plan -and $Plan.AddMode) {
            # TargetProduct="All": without it MatchInstalled looks for languages of this very
            # product, finds none for a product that is not installed yet (Visio), and the
            # Office Deployment Tool exits 0 having added nothing (found on the runner).
            $null = Add-OfficeElement $doc $pe 'Language' ([ordered]@{ ID = 'MatchInstalled'; TargetProduct = 'All' })
        } elseif ($r.Languages.Count -eq 0) {
            $null = Add-OfficeElement $doc $pe 'Language' ([ordered]@{ ID = 'MatchOS'; Fallback = 'en-us' })
        } else {
            foreach ($l in $r.Languages) { $null = Add-OfficeElement $doc $pe 'Language' ([ordered]@{ ID = $l }) }
        }
        if ((Get-OfficeRole $p) -eq 'suite') {
            foreach ($a in $r.ExcludeApps) { $null = Add-OfficeElement $doc $pe 'ExcludeApp' ([ordered]@{ ID = $a }) }
        }
    }
    if ($r.Shared) { $null = Add-OfficeElement $doc $cfg 'Property' ([ordered]@{ Name = 'SharedComputerLicensing'; Value = '1' }) }
    $null = Add-OfficeElement $doc $cfg 'Property' ([ordered]@{ Name = 'FORCEAPPSHUTDOWN'; Value = $(if ($r.CloseApps) { 'TRUE' } else { 'FALSE' }) })
    $null = Add-OfficeElement $doc $cfg 'Display' ([ordered]@{ Level = 'None'; AcceptEULA = 'TRUE' })
    return $doc.OuterXml
}

# New-OfficeRemoveXml is the removal step before an install: RemoveMSI for old
# MSI Office, Remove All for Click-to-Run (they are different ODT operations).
function New-OfficeRemoveXml($r) {
    $doc = New-Object System.Xml.XmlDocument
    $cfg = $doc.CreateElement('Configuration')
    $null = $doc.AppendChild($cfg)
    if ($r.RemoveOld -in @('msi', 'both')) { $null = Add-OfficeElement $doc $cfg 'RemoveMSI' $null }
    if ($r.RemoveOld -in @('c2r', 'both')) {
        $null = Add-OfficeElement $doc $cfg 'Remove' ([ordered]@{ All = 'TRUE' })
    }
    $null = Add-OfficeElement $doc $cfg 'Property' ([ordered]@{ Name = 'FORCEAPPSHUTDOWN'; Value = $(if ($r.CloseApps) { 'TRUE' } else { 'FALSE' }) })
    $null = Add-OfficeElement $doc $cfg 'Display' ([ordered]@{ Level = 'None'; AcceptEULA = 'TRUE' })
    return $doc.OuterXml
}

# ---- support matrix (the server's table, re-checked here) -----------------------

function Get-OfficeOsKind($os) {
    $b = [int]$os.Build
    if ($os.Server) {
        switch ($b) { 14393 { return 'server2016' } 17763 { return 'server2019' } 20348 { return 'server2022' } 26100 { return 'server2025' } }
        return 'unknown'
    }
    if ($b -ge 22000) { if ($os.Ltsc -and $b -eq 26100) { return 'win11ltsc' }; return 'win11' }
    if ($os.Ltsc -and $b -eq 19044) { return 'win10ltsc2021' }
    if ($os.Ltsc -and $b -eq 17763) { return 'win10ltsc2019' }
    if ($os.Ltsc -and $b -gt 0) { return 'win10old' }
    if ($b -eq 19044 -or $b -eq 19045) { return 'win10' }
    if ($b -ge 10240) { return 'win10old' }
    return 'unknown'
}

# Test-OfficeSupport returns @{ Allowed; Note; Message } for one family.
function Test-OfficeSupport([string]$Family, $os, [string]$Edition) {
    $k = Get-OfficeOsKind $os
    $no = { param($m) @{ Allowed = $false; Note = ''; Message = $m } }
    if ($k -eq 'unknown') { return (& $no "EasyRMM does not recognize this Windows version (build $($os.Build)), so Office is not installed on it.") }
    $note = ''
    $ok = $false
    switch ($Family) {
        'm365' {
            if ($k -in @('win11', 'win11ltsc', 'server2025')) { $ok = $true }
            elseif ($k -in @('win10', 'win10ltsc2021', 'server2022')) { $ok = $true; $note = 'Microsoft supports Microsoft 365 Apps on this Windows version for security updates only, with no new features after version 2608.' }
        }
        'ltsc2024' { $ok = $k -in @('win11', 'win11ltsc', 'win10ltsc2021', 'win10ltsc2019', 'server2022', 'server2025') }
        'ltsc2021' {
            if ($k -in @('win11', 'win11ltsc', 'win10ltsc2021', 'win10ltsc2019', 'server2019', 'server2022', 'server2025')) { $ok = $true }
            elseif ($k -eq 'win10') { $ok = $true; $note = 'Windows 10 support ended on 14 October 2025 and Microsoft no longer lists it for Office LTSC 2021.' }
        }
    }
    if (-not $ok) { return (& $no "This Office edition is not supported on this Windows version (build $($os.Build), $k).") }
    switch ($os.Arch) {
        'x86' { if ($Edition -ne '32') { return (& $no 'This computer runs 32-bit Windows, so only 32-bit Office can be installed.') } }
        'arm64' {
            if ($Edition -ne '64') { return (& $no 'Arm-based computers run only 64-bit Office.') }
            if ($os.Server -or [int]$os.Build -lt 22000) { return (& $no 'Arm-based computers need Windows 11 to run Office.') }
        }
    }
    return @{ Allowed = $true; Note = $note; Message = '' }
}

# ---- what is on the computer -----------------------------------------------------

# Get-OfficeFacts reads the computer once; every decision below is made from
# this object, so tests feed it recorded values (testdata/office).
function Get-OfficeFacts {
    $nt = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $cim = Get-CimInstance Win32_OperatingSystem
    $arch = switch ("$($env:PROCESSOR_ARCHITEW6432)$($env:PROCESSOR_ARCHITECTURE)".ToUpper()) { { $_ -match 'ARM64' } { 'arm64' } { $_ -match 'AMD64' } { 'x64' } default { 'x86' } }
    $sys = [IO.Path]::GetPathRoot($env:SystemRoot).TrimEnd('\').TrimEnd(':')
    $facts = @{
        Os = @{ Build = [int]$nt.CurrentBuildNumber; Server = ($cim.ProductType -ne 1); Ltsc = ("$($nt.EditionID)" -match 'EnterpriseS$'); Arch = $arch }
        FreeGB = [math]::Round((Get-PSDrive -Name $sys).Free / 1GB, 1)
        MsiOffice = @(); C2R = $null; PendingReboot = ''; Running = @(); OtherInstall = ''
    }
    foreach ($root in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($k in Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue) {
            if ($k.PSChildName -match '^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-0000-0000000FF1CE\}$') {
                $n = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).DisplayName
                if ($n) { $facts.MsiOffice += "$n" }
            }
        }
    }
    $c = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue
    if ($c) {
        $facts.C2R = @{
            ProductReleaseIds = @("$($c.ProductReleaseIds)".Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            Platform = "$($c.Platform)"; CDNBaseUrl = "$($c.CDNBaseUrl)"; Version = "$($c.VersionToReport)"
            InstallPath = "$($c.InstallationPath)"
            ExcludedApps = @(($c.PSObject.Properties | Where-Object { $_.Name -like '*.ExcludedApps' } | ForEach-Object { "$($_.Value)".Split(',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ }))
            Languages = @()
        }
        # The languages are the subkeys <ProductId>.16\<language> under ProductReleaseIDs
        # (x-none is the language-neutral part); the runner proof read them there.
        $langs = @{}
        foreach ($k in Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\ProductReleaseIDs' -Recurse -ErrorAction SilentlyContinue) {
            if ($k.Name -match '\\([A-Za-z0-9]+)\.16\\([A-Za-z]{2,3}(-[A-Za-z0-9]+)*)$' -and $facts.C2R.ProductReleaseIds -contains $Matches[1]) { $langs[$Matches[2].ToLower()] = $true }
        }
        $facts.C2R.Languages = @($langs.Keys | Where-Object { $_ -ne 'x-none' } | Sort-Object)
    }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $facts.PendingReboot = 'Windows servicing' }
    elseif (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $facts.PendingReboot = 'Windows Update' }
    elseif ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations) { $facts.PendingReboot = 'pending file renames' }
    $facts.Running = @(Get-Process -Name $script:OfficeProcesses -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName } | Sort-Object -Unique)
    foreach ($p in Get-Process -Name 'OfficeC2RClient', 'integratedoffice', 'setup' -ErrorAction SilentlyContinue) {
        $path = ''
        try { $path = "$($p.Path)" } catch { $path = '' }
        if ($p.ProcessName -ne 'setup' -or $path -like '*\EasyRMM-Office-*') { $facts.OtherInstall = $p.ProcessName }
    }
    return $facts
}

# Get-OfficeChannelFromCdn maps a CDNBaseUrl to the channel name, or ''.
function Get-OfficeChannelFromCdn([string]$Url) {
    foreach ($k in $script:Channels.Keys) { if ($Url -and $Url.ToLower().EndsWith($script:Channels[$k][0])) { return $k } }
    return ''
}

# Test-OfficePreflight is the list of things that stop an install before
# anything changes. Empty means go on. Each entry is one sentence.
function Test-OfficePreflight($r, $facts) {
    $out = @()
    $famDone = @{}
    foreach ($p in $r.Products) {
        $f = Get-OfficeFamily $p
        if ($famDone[$f]) { continue }
        $famDone[$f] = $true
        $v = Test-OfficeSupport $f $facts.Os $r.Edition
        if (-not $v.Allowed) { $out += $v.Message }
    }
    $need = if ($r.Edition -eq '64') { 10 } else { 8 }
    $need += 3 * @($r.Products | Where-Object { (Get-OfficeRole $_) -ne 'suite' }).Count
    if ($facts.FreeGB -lt $need) { $out += "The system drive has $($facts.FreeGB) GB free; Office needs at least $need GB." }
    if ($facts.PendingReboot) { $out += "Restart the computer, then try again ($($facts.PendingReboot) is waiting for a restart)." }
    if ($facts.OtherInstall) { $out += "Another Office install is running ($($facts.OtherInstall)); wait for it, then run Install again." }
    if ($facts.Running.Count -gt 0 -and -not $r.CloseApps) {
        $out += "Office apps are open ($($facts.Running -join ', ')); close them, or choose to close them for the install."
    }
    return $out
}

# Resolve-OfficePlan decides what the install does on this computer (the
# already-installed matrix, plan section 3.3). Kind is proceed, already,
# partial or refuse.
function Resolve-OfficePlan($r, $facts) {
    $removeMsi = $r.RemoveOld -in @('msi', 'both')
    $removeC2r = $r.RemoveOld -in @('c2r', 'both')
    $plan = @{ Kind = 'proceed'; Message = ''; AddMode = $false; Channel = $r.Channel; Edition = $r.Edition; RemoveFirst = ($removeMsi -or $removeC2r) }
    if ($facts.MsiOffice.Count -gt 0 -and -not $removeMsi) {
        $plan.Kind = 'refuse'; $plan.Message = "Office from an installer (MSI) is on this computer ($($facts.MsiOffice[0])). Choose to remove old Office, or remove it first."
        return $plan
    }
    $c = $facts.C2R
    if (-not $c) { return $plan }
    if ($c.ProductReleaseIds.Count -eq 0) {
        # A cancelled or failed install leaves Click-to-Run's configuration with no product
        # (the rc.31 proof). The documented Remove All takes it out, so Install does that first.
        $plan.Kind = 'partial'; $plan.Partial = $true; $plan.RemoveFirst = $true
        $plan.Message = 'Office is partly installed on this computer (an earlier install did not finish): removing that first.'
        return $plan
    }
    $want = Get-OfficeRequestFamily $r
    $have = ''
    foreach ($id in $c.ProductReleaseIds) { $f = Get-OfficeFamily $id; if ($f -and (Get-OfficeRole $id) -eq 'suite') { $have = $f } }
    if (-not $have) { foreach ($id in $c.ProductReleaseIds) { $f = Get-OfficeFamily $id; if ($f) { $have = $f } } }
    if ($removeC2r) { return $plan }
    if (-not $have -or $have -ne $want) {
        $plan.Kind = 'refuse'
        $plan.Message = "A different Office ($($c.ProductReleaseIds -join ', ')) is installed and Microsoft 365 Apps and Office LTSC cannot be installed together. Choose to remove old Office."
        return $plan
    }
    $haveBits = if ($c.Platform -eq 'x86') { '32' } else { '64' }
    if ($haveBits -ne $r.Edition) {
        $plan.Kind = 'refuse'; $plan.Message = "Office is installed as $haveBits-bit; mixing 32-bit and 64-bit Office is not supported."
        return $plan
    }
    $haveChannel = Get-OfficeChannelFromCdn $c.CDNBaseUrl
    if (-not $haveChannel) {
        $plan.Kind = 'refuse'; $plan.Message = 'The installed Office has an update channel EasyRMM does not recognise, so it was left alone.'
        return $plan
    }
    $missing = @($r.Products | Where-Object { $c.ProductReleaseIds -notcontains $_ })
    if ($missing.Count -eq 0) {
        if ($haveChannel -ne $r.Channel) {
            $plan.Kind = 'refuse'; $plan.Message = "Office is installed on the $haveChannel channel; use Change channel to move it to $($r.Channel)."
            return $plan
        }
        if ($c.ExcludedApps.Count -gt 0 -or $r.ExcludeApps.Count -gt 0) {
            $a = @($c.ExcludedApps | ForEach-Object { $_.ToLower() } | Sort-Object)
            $b = @($r.ExcludeApps | ForEach-Object { $_.ToLower() } | Sort-Object)
            if (($a -join ',') -ne ($b -join ',')) {
                $plan.Kind = 'refuse'; $plan.Message = 'Office is installed with different apps left out; use Change to alter them.'
                return $plan
            }
        }
        # Another language is added, as Learn ("Deploy languages to existing installations") says: the
        # same configuration with the installed languages and the new ones, on the installed build.
        $have = @($c.Languages | Where-Object { $_ })
        $new = @($r.Languages | Where-Object { $have -notcontains $_.ToLower() })
        if ($have.Count -gt 0 -and $new.Count -gt 0) {
            $plan.AddMode = $true; $plan.Channel = $haveChannel; $plan.Edition = $haveBits; $plan.Missing = @()
            $plan.AddLanguages = @($have + ($new | ForEach-Object { $_.ToLower() }))
            $plan.NewLanguages = $new
            $plan.Message = "Adding the language $($new -join ', ') to the installed Office ($haveChannel)."
            return $plan
        }
        $plan.Kind = 'already'; $plan.Message = 'Office is already installed with these products, channel and edition.'
        return $plan
    }
    $plan.AddMode = $true; $plan.Channel = $haveChannel; $plan.Edition = $haveBits; $plan.Missing = $missing
    $plan.Message = "Adding $($missing -join ', ') to the installed Office ($haveChannel)."
    return $plan
}

# ---- the Office Deployment Tool ------------------------------------------------------

# Test-OdtRedirect returns why a redirect target may not be followed, or $null.
function Test-OdtRedirect([string]$To) {
    $u = $null
    if (-not [Uri]::TryCreate($To, [UriKind]::Absolute, [ref]$u)) { return 'redirect: the address is not valid' }
    if ($u.Scheme -ne 'https') { return "redirect: $($u.Scheme) is not https" }
    if ($script:OdtHosts -notcontains $u.Host.ToLower()) { return "redirect: $($u.Host) is not a Microsoft download host" }
    return $null
}

# Save-OdtDownload follows redirects by hand, every hop checked, and writes
# the file. It returns $null or a one-line reason that names the failing stage.
function Save-OdtDownload([string]$Url, [string]$Path) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $bad = Test-OdtRedirect $Url
    if ($bad) { return $bad }
    for ($hop = 0; $hop -lt 6; $hop++) {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.AllowAutoRedirect = $false
        $req.Timeout = 60000
        $req.UserAgent = 'EasyRMM-Office/1'
        try { $resp = $req.GetResponse() }
        catch [Net.WebException] {
            if (-not $_.Exception.Response) { return "network: $($_.Exception.Message)" }
            $resp = $_.Exception.Response
        }
        try {
            $code = [int]$resp.StatusCode
            if ($code -ge 300 -and $code -lt 400) {
                $loc = "$($resp.Headers['Location'])"
                $abs = New-Object Uri((New-Object Uri($Url)), $loc)
                $bad = Test-OdtRedirect $abs.AbsoluteUri
                if ($bad) { return $bad }
                $Url = $abs.AbsoluteUri
                continue
            }
            if ($code -ne 200) { return "network: Microsoft answered HTTP $code" }
            if ($resp.ContentLength -gt 200MB) { return 'network: the download is larger than expected' }
            $in = $resp.GetResponseStream()
            $fs = [IO.File]::Create($Path)
            try { $in.CopyTo($fs) } finally { $fs.Dispose(); $in.Dispose() }
            return $null
        } finally { $resp.Close() }
    }
    return 'redirect: too many redirects'
}

# Test-OfficeSignature returns why a file is not Microsoft's, or $null: a
# valid Authenticode signature, the exact signer, the Code Signing purpose and
# a chain that ends at a Microsoft root.
function Test-OfficeSignature([string]$Path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -ne 'Valid') { return "signature: $($sig.Status) - $($sig.StatusMessage)" }
    $cert = $sig.SignerCertificate
    if (-not $cert -or $cert.Subject -ne $script:OdtSubject) { return "signature: the signer is not Microsoft Corporation" }
    $eku = @($cert.EnhancedKeyUsageList | ForEach-Object { $_.ObjectId })
    if ($eku -notcontains '1.3.6.1.5.5.7.3.3') { return 'signature: the certificate is not for code signing' }
    $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
    $null = $chain.Build($cert)
    $root = $chain.ChainElements[$chain.ChainElements.Count - 1].Certificate.Subject
    if ($root -notlike 'CN=Microsoft Root Certificate Authority*') { return 'signature: the chain does not end at a Microsoft root' }
    return $null
}

# Test-OdtVersion returns why a setup.exe is too old, or $null.
function Test-OdtVersion([string]$Text) {
    $v = $null
    if (-not [version]::TryParse(("$Text".Trim() -replace '[^0-9.].*$', ''), [ref]$v)) { return 'version: setup.exe has no version' }
    if ($v -lt $script:OdtMinVersion) { return "version: setup.exe $v is older than $($script:OdtMinVersion)" }
    return $null
}

# Find-OdtExeUrl finds the extractor's address on the download page that the
# fwlink leads to (found by the weekly canary: the fwlink ends at the page
# details.aspx?id=49117, not at the exe). Only a download.microsoft.com
# address that names officedeploymenttool is taken; $null if there is none.
function Find-OdtExeUrl([string]$Html) {
    $t = $Html -replace '\\u002f', '/' -replace '\\/', '/'
    $m = [regex]::Matches($t, 'https://download\.microsoft\.com/download/[^\s"''<>\\]+?officedeploymenttool[^\s"''<>\\]*?\.exe', 'IgnoreCase')
    if ($m.Count -eq 0) { return $null }
    return $m[0].Value
}

# Get-OdtDownload fetches the extractor from Microsoft and returns its path. Any
# failure throws a sentence naming the stage (network, redirect, download).
function Get-OdtDownload([string]$Folder) {
    $exe = Join-Path $Folder 'officedeploymenttool.exe'
    $why = Save-OdtDownload $script:OdtUrl $exe
    if ($why) { throw "Could not get the Office Deployment Tool ($why)." }
    $head = [IO.File]::ReadAllBytes($exe) | Select-Object -First 2
    if (-not ($head.Count -eq 2 -and $head[0] -eq 0x4D -and $head[1] -eq 0x5A)) {
        # The fwlink led to the download page: take the exe's address from it.
        if ((Get-Item -LiteralPath $exe).Length -gt 5MB) { throw 'Could not get the Office Deployment Tool (download: the answer is neither the tool nor its page).' }
        $url = Find-OdtExeUrl ([IO.File]::ReadAllText($exe))
        if (-not $url) { throw 'Could not get the Office Deployment Tool (download: its download page names no tool).' }
        $why = Save-OdtDownload $url $exe
        if ($why) { throw "Could not get the Office Deployment Tool ($why)." }
    }
    return $exe
}

# Get-OdtUploaded returns the path of the Office Deployment Tool the operator
# uploaded, which the agent fetched into this run's inputs folder (WP-O6), or $null.
function Get-OdtUploaded {
    $dir = $env:EASYRMM_JOB_INPUTS
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return $null }
    $f = @(Get-ChildItem -LiteralPath $dir -File -Filter 'odt-*.exe' | Select-Object -First 1)
    if ($f.Count -eq 0) { return $null }
    return $f[0].FullName
}

# Expand-OdtExe checks the extractor's signature BEFORE running it, unpacks it
# into $Folder\$Name, checks setup.exe the same way and its version, and
# returns setup.exe's path. The same checks apply to a download and to an upload.
function Expand-OdtExe([string]$Exe, [string]$Folder, [string]$Name) {
    $why = Test-OfficeSignature $Exe
    if ($why) { throw "The Office Deployment Tool ($Name) was not trusted ($why); nothing was run." }
    $dir = Join-Path $Folder $Name
    $null = New-Item -ItemType Directory -Path $dir -Force
    $p = Start-Process -FilePath $Exe -ArgumentList @('/quiet', "/extract:$dir") -Wait -PassThru -WindowStyle Hidden
    if ($p.ExitCode -ne 0) { throw "Could not unpack the Office Deployment Tool (exit $($p.ExitCode))." }
    $setup = Join-Path $dir 'setup.exe'
    if (-not (Test-Path -LiteralPath $setup)) { throw 'The Office Deployment Tool did not contain setup.exe.' }
    $why = Test-OfficeSignature $setup
    if ($why) { throw "setup.exe from the Office Deployment Tool ($Name) was not trusted ($why); nothing was run." }
    $why = Test-OdtVersion (Get-Item -LiteralPath $setup).VersionInfo.FileVersion
    if ($why) { throw "The Office Deployment Tool is too old ($why)." }
    return $setup
}

# Get-OdtSetup returns setup.exe's path. It prefers Microsoft's download and, when
# that fails and the operator uploaded the tool, uses the upload; Source
# 'uploaded' skips the download. Failure throws a sentence naming the stage.
function Get-OdtSetup([string]$Folder, [string]$Source = '') {
    $up = Get-OdtUploaded
    if ($Source -eq 'uploaded' -and -not $up) { throw 'The uploaded Office Deployment Tool was chosen, but this computer did not receive it.' }
    if ($Source -ne 'uploaded') {
        try { return (Expand-OdtExe (Get-OdtDownload $Folder) $Folder 'odt') }
        catch {
            if (-not $up) { throw }
            Say "Microsoft's download did not work: $($_.Exception.Message) Using the uploaded Office Deployment Tool."
        }
    }
    $copy = Join-Path $Folder 'uploaded-odt.exe'
    Copy-Item -LiteralPath $up -Destination $copy -Force
    return (Expand-OdtExe $copy $Folder 'odt-uploaded')
}

# ---- running it ----------------------------------------------------------------------

function Test-OfficeNetwork([string]$OdtSource = '') {
    # With the tool uploaded, Microsoft's download hosts are not needed; only the CDN is.
    $hosts = if ($OdtSource -eq 'uploaded') { @('officecdn.microsoft.com') } else { $script:NetHosts }
    foreach ($h in $hosts) {
        $req = [Net.HttpWebRequest]::Create("https://$h/")
        $req.Method = 'HEAD'; $req.Timeout = 15000; $req.AllowAutoRedirect = $false
        try { $resp = $req.GetResponse(); $resp.Close() }
        catch [Net.WebException] {
            # Any HTTP answer, even an error, means the host is reachable.
            if (-not $_.Exception.Response) { return "$h cannot be reached ($($_.Exception.Message)). The firewall must allow $($hosts -join ', ')." }
        }
    }
    return $null
}

function New-OfficeWorkFolder([string]$RunId) {
    $safe = ($RunId -replace '[^A-Za-z0-9-]', '')
    if (-not $safe) { $safe = [guid]::NewGuid().ToString('N') }
    $dir = Join-Path (Join-Path $env:SystemRoot 'Temp') "EasyRMM-Office-$safe"
    $null = New-Item -ItemType Directory -Path $dir -Force
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $id = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    (Get-Item -LiteralPath $dir).SetAccessControl($acl)
    return $dir
}

# Remove-StaleOfficeFolders clears work folders of earlier runs whose setup.exe has ended.
function Remove-StaleOfficeFolders {
    $running = @()
    foreach ($p in Get-Process -Name 'setup' -ErrorAction SilentlyContinue) { try { $running += "$($p.Path)" } catch { } }
    foreach ($d in Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'Temp') -Directory -Filter 'EasyRMM-Office-*' -ErrorAction SilentlyContinue) {
        if (-not ($running | Where-Object { $_ -like "$($d.FullName)\*" })) { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# Get-OfficeC2RSize is the megabytes Click-to-Run has on the disk: its own
# folder, plus the download folder (Office\Updates), where the build arrives
# (the rc.31 proof saw the first stay flat for 12 minutes while 4.7 GB came in the second).
function Get-OfficeC2RSize {
    try {
        $common = if ($env:CommonProgramW6432) { $env:CommonProgramW6432 } else { $env:CommonProgramFiles }
        $n = 0
        foreach ($root in (Join-Path $common 'Microsoft Shared\ClickToRun'), (Join-Path $env:ProgramFiles 'Microsoft Office\Updates')) {
            $n += (Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        }
        return [math]::Round($n / 1MB)
    } catch { return 0 }
}

# Restart-ClickToRunAndRetry runs setup.exe /configure again after the
# Click-to-Run service has been stopped and started: a cancelled install can leave
# the service holding a half-finished scenario, which makes the next setup end in
# 17003 ("Orchestration failed to initialize" in setup's log).
function Restart-ClickToRunAndRetry([string]$Setup, [string]$Config, [datetime]$Deadline) {
    Say 'Office setup failed once; restarting the Click-to-Run service and trying again.'
    $svc = Get-Service -Name 'ClickToRunSvc', 'OfficeClickToRun' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($svc) {
        try { Stop-Service -Name $svc.Name -Force -ErrorAction Stop; Start-Service -Name $svc.Name -ErrorAction Stop } catch { Say "The Click-to-Run service did not restart: $($_.Exception.Message)" }
    }
    return (Invoke-OdtSetup $Setup $Config $Deadline)
}

# setup.exe writes its log to the TEMP folder of the program that started it
# (and %windir%\Temp): <COMPUTERNAME>-<date>-<time>.log, several files per run,
# UTF-16 text. A <Logging> element in the configuration file is not used: the
# runner proof (rc.31 fix lab) put one in with a Path and no file came there.
$script:OdtStarted = [datetime]::MinValue

# Invoke-OdtSetup runs setup.exe /configure and waits until Deadline. It
# returns @{ Exit; TimedOut }. At the deadline it does not stop setup.exe.
function Invoke-OdtSetup([string]$Setup, [string]$Config, [datetime]$Deadline) {
    $script:OdtStarted = (Get-Date).AddSeconds(-2)
    $p = Start-Process -FilePath $Setup -ArgumentList @('/configure', $Config) -PassThru -WindowStyle Hidden
    $null = $p.Handle
    $start = Get-Date
    while (-not $p.WaitForExit($script:PollSeconds * 1000)) {
        $mins = [int]((Get-Date) - $start).TotalMinutes
        Say ("Office setup is working: {0} min, about {1} MB in the Click-to-Run folder (approximate)." -f $mins, (Get-OfficeC2RSize))
        if ((Get-Date) -ge $Deadline) { return @{ Exit = $null; TimedOut = $true } }
    }
    return @{ Exit = $p.ExitCode; TimedOut = $false }
}

# ---- activation ---------------------------------------------------------------------

function Find-Ospp {
    foreach ($pf in $env:ProgramFiles, ${env:ProgramFiles(x86)}) {
        if (-not $pf) { continue }
        $p = Join-Path $pf 'Microsoft Office\Office16\ospp.vbs'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Invoke-Ospp([string]$Ospp, [string[]]$OsppArgs) {
    # Each call has two minutes: /act waits for a KMS host that may never answer.
    $cs = Join-Path $env:SystemRoot 'System32\cscript.exe'
    $out = [IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $cs -ArgumentList (@('//nologo', "`"$Ospp`"") + $OsppArgs) -PassThru -WindowStyle Hidden -RedirectStandardOutput $out
        $null = $p.Handle
        if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch { }; return "ospp.vbs $($OsppArgs -join ' ') did not finish in two minutes." }
        return ((Get-Content -LiteralPath $out -ErrorAction SilentlyContinue) | ForEach-Object { "$_" }) -join "`n"
    } finally { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
}

# Read-OsppStatus summarises `ospp.vbs /dstatus`: Licensed is true when every
# Office licence block that is shown reports LICENSED.
function Read-OsppStatus([string]$Text) {
    $blocks = @()
    $cur = $null
    foreach ($line in ("$Text" -split "\r?\n")) {
        if ($line -match '^\s*LICENSE NAME:\s*(.+?)\s*$') { $cur = @{ Name = $Matches[1]; Status = ''; Last5 = ''; Kms = '' }; $blocks += $cur; continue }
        if (-not $cur) { continue }
        if ($line -match 'LICENSE STATUS:\s*-+\s*([A-Z_ ]+?)\s*-+') { $cur.Status = $Matches[1] }
        elseif ($line -match 'Last 5 characters of installed product key:\s*(\S+)') { $cur.Last5 = $Matches[1] }
        elseif ($line -match 'KMS machine name[^:]*:\s*(\S+)') { $cur.Kms = $Matches[1] }
        elseif ($line -match 'REGISTERED KMS MACHINE NAME:\s*(\S+)') { $cur.Kms = $Matches[1] }
    }
    $shown = @($blocks | Where-Object { $_.Name -match 'Office|Visio|Project' })
    $licensed = ($shown.Count -gt 0) -and (@($shown | Where-Object { $_.Status -ne 'LICENSED' }).Count -eq 0)
    $first = $shown | Select-Object -First 1
    return @{ Licensed = $licensed; Blocks = $shown; Name = $first.Name; Status = $first.Status; Last5 = $first.Last5; Kms = $first.Kms }
}

# ---- the result -------------------------------------------------------------------

# Get-OfficeOutcome turns what happened into the exit code and sentence. The
# registry read-back decides, not ODT's exit code (ODT can exit 0 with a failed product).
function Get-OfficeOutcome($ctx) {
    if ($ctx.TimedOut) { return @{ Code = 5; Message = 'Office is still installing in the background; run Install again to check.' } }
    $missing = @($ctx.Requested | Where-Object { $ctx.Installed -notcontains $_ })
    if ($missing.Count -gt 0) {
        return @{ Code = 1; Message = "Office setup finished (exit $($ctx.SetupExit)) but $($missing -join ', ') is not installed." }
    }
    $noLang = @($ctx.NewLanguages | Where-Object { $_ -and $ctx.Languages -notcontains $_.ToLower() })
    if ($noLang.Count -gt 0) {
        return @{ Code = 1; Message = "Office setup finished (exit $($ctx.SetupExit)) but the language $($noLang -join ', ') is not installed." }
    }
    if ($ctx.Mode -eq 'kms' -and -not $ctx.Licensed) {
        $h = if ($ctx.KmsHost) { "KMS host $($ctx.KmsHost)" } else { 'a KMS host found by DNS' }
        $why = if ($ctx.ActText) { $ctx.ActText } else { 'activation was not confirmed.' }
        return @{ Code = 4; Message = "Office is installed but not activated against ${h}: $why Run Install again to retry the activation." }
    }
    return @{ Code = 0; Message = 'Office is installed.' }
}

function Write-OfficeReadBack([string]$OsppText) {
    $c = (Get-OfficeFacts).C2R
    if (-not $c) { return }
    Say "ProductReleaseIds: $($c.ProductReleaseIds -join ',')"
    Say "VersionToReport: $($c.Version)"
    Say "Platform: $($c.Platform)"
    Say "Channel: $(Get-OfficeChannelFromCdn $c.CDNBaseUrl)"
    Say "InstallPath: $($c.InstallPath)"
    if ($OsppText) {
        $s = Read-OsppStatus $OsppText
        Say "Activation: $($s.Name) | $($s.Status) | key ends $($s.Last5) | KMS $($s.Kms)"
    }
}

# ---- main ----------------------------------------------------------------------------

function Invoke-OfficeMain($Argv) {
    $folder = $null
    $keep = $false
    try {
        try { $r = ConvertFrom-OfficeArgument ($Argv | Select-Object -First 1) }
        catch { Say $_.Exception.Message; return 2 }
        $bad = Test-OfficeRequest $r
        if (-not $bad -and $r.OdtSource -cnotin @('', 'uploaded')) { $bad = 'The Office Deployment Tool source is not valid.' }
        if ($bad) { Say $bad; return 2 }
        if ([Environment]::OSVersion.Platform -ne 'Win32NT') { Say 'Office installs only on Windows.'; return 2 }
        if ($r.Action -ne 'install') { return (Invoke-OfficeManage $r) }
        $started = Get-Date
        $facts = Get-OfficeFacts
        $problems = @(Test-OfficePreflight $r $facts)
        if ($problems.Count -gt 0) { foreach ($p in $problems) { Say $p }; return 2 }
        foreach ($f in @($r.Products | ForEach-Object { Get-OfficeFamily $_ } | Select-Object -Unique)) {
            $n = (Test-OfficeSupport $f $facts.Os $r.Edition).Note
            if ($n) { Say "Note: $n" }
        }
        $plan = Resolve-OfficePlan $r $facts
        switch ($plan.Kind) {
            'refuse' { Say $plan.Message; return 2 }
            'already' {
                Say $plan.Message
                if ($r.Mode -ne 'kms') { Write-OfficeReadBack ''; return 0 }
                # Installed but maybe not activated (a KMS host that was down, or an install
                # from before the key was written): retry the activation now.
                $a = Invoke-OfficeActivation $r
                Write-OfficeReadBack $a.OsppText
                $o = Get-OfficeOutcome @{ TimedOut = $false; SetupExit = 0; Requested = @(); Installed = @(); Mode = 'kms'; KmsHost = $r.KmsHost; Licensed = $a.Licensed; ActText = $a.Text }
                Say $o.Message
                return $o.Code
            }
        }
        if ($plan.Message) { Say $plan.Message }
        $net = Test-OfficeNetwork $r.OdtSource
        if ($net) { Say $net; return 2 }

        Remove-StaleOfficeFolders
        $folder = New-OfficeWorkFolder $env:EASYRMM_RUN_ID
        $setup = Get-OdtSetup $folder $r.OdtSource
        $utf8 = New-Object Text.UTF8Encoding($false)
        $deadline = $started.AddSeconds([math]::Max(60, $r.TimeoutSeconds - 600))

        if ($plan.RemoveFirst) {
            Say 'Removing the old Office first.'
            $rr = $r
            if ($plan.Partial) {
                # Remove All for the partial Click-to-Run install, and RemoveMSI too when it was asked for.
                $rr = $r.Clone()
                $rr.RemoveOld = if ($r.RemoveOld -in @('msi', 'both')) { 'both' } else { 'c2r' }
            }
            $rm = Join-Path $folder 'remove.xml'
            [IO.File]::WriteAllText($rm, (New-OfficeRemoveXml $rr), $utf8)
            $res = Invoke-OdtSetup $setup $rm $deadline
            if ($res.TimedOut) { $keep = $true; Say 'Office is still installing in the background; run Install again to check.'; return 5 }
            if ($res.Exit -ne 0 -and $plan.Partial) {
                $res = Restart-ClickToRunAndRetry $setup $rm $deadline
                if ($res.TimedOut) { $keep = $true; Say 'Office is still installing in the background; run Install again to check.'; return 5 }
            }
            if ($res.Exit -ne 0) { Say "Removing the old Office failed (exit $($res.Exit)). $(Get-OdtErrorText)"; return 1 }
        }

        $cfg = Join-Path $folder 'configuration.xml'
        [IO.File]::WriteAllText($cfg, (New-OfficeConfigXml $r $plan), $utf8)
        Say ('+ setup.exe /configure for ' + ($r.Products -join ', ') + " ($($plan.Channel), $($plan.Edition)-bit)")
        $res = Invoke-OdtSetup $setup $cfg $deadline
        if ($res.TimedOut) { $keep = $true }

        $ctx = @{ TimedOut = $res.TimedOut; SetupExit = $res.Exit; Requested = @($r.Products); Mode = $r.Mode; KmsHost = $r.KmsHost; Licensed = $true; Installed = @() }
        $osppText = ''
        $errText = ''
        if (-not $res.TimedOut) {
            if ($res.Exit -ne 0) { $errText = Get-OdtErrorText }
            $now = Get-OfficeFacts
            if ($res.Exit -ne 0 -and $now.C2R -and $now.C2R.ProductReleaseIds.Count -eq 0) {
                # The install failed and left Click-to-Run with no product: clear it so the
                # next Install starts clean (a cancelled job cannot do this; the next Install does).
                Say 'The install did not finish; removing what it left.'
                $rm = Join-Path $folder 'cleanup.xml'
                $rr = $r.Clone(); $rr.RemoveOld = 'c2r'
                [IO.File]::WriteAllText($rm, (New-OfficeRemoveXml $rr), $utf8)
                $null = Restart-ClickToRunAndRetry $setup $rm $deadline
                $now = Get-OfficeFacts
            }
            if ($now.C2R) { $ctx.Installed = @($now.C2R.ProductReleaseIds); $ctx.Languages = @($now.C2R.Languages) }
            if ($plan.NewLanguages) { $ctx.NewLanguages = @($plan.NewLanguages) }
            if ($r.Mode -eq 'kms' -and ($ctx.Requested | Where-Object { $ctx.Installed -notcontains $_ }).Count -eq 0) {
                $a = Invoke-OfficeActivation $r
                $osppText = $a.OsppText
                $ctx.Licensed = $a.Licensed
                $ctx.ActText = $a.Text
            }
            Write-OfficeReadBack $osppText
        }
        $out = Get-OfficeOutcome $ctx
        Say $out.Message
        if ($out.Code -eq 1 -and $errText) { Say $errText }
        if ($out.Code -eq 0 -or $out.Code -eq 4) {
            $after = Get-OfficeFacts
            if ($after.PendingReboot) { Say 'Restart needed to finish the Office install.' }
        }
        return $out.Code
    } catch {
        Say "Office install failed: $($_.Exception.Message)"
        return 1
    } finally {
        if ($folder -and -not $keep) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

$officeResult = @(Invoke-OfficeMain $args)
exit ([int]$officeResult[-1])
