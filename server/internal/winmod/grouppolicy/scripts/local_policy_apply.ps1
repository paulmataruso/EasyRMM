Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($fn_ok, $fn_data, $fn_code, $fn_message) {
    $fn_r = [ordered]@{ ok = $fn_ok; version = $version; data = $fn_data; error = $null }
    if (-not $fn_ok) { $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $fn_r -Compress -Depth 12))
}
function Stop-With($fn_code, $fn_message) {
    Write-Result $false $null $fn_code $fn_message
    exit 0
}
function Test-Param($fn_name) {
    return ($null -ne $p.PSObject.Properties[$fn_name])
}
function Get-Prop($fn_o, $fn_name) {
    if ($null -ne $fn_o -and $null -ne $fn_o.PSObject.Properties[$fn_name]) { return $fn_o.$fn_name }
    return $null
}
function Get-Text($fn_o, $fn_name) {
    $fn_v = Get-Prop $fn_o $fn_name
    if ($null -eq $fn_v) { return '' }
    return [string]$fn_v
}
function Get-UtcText($fn_v) {
    if ($null -eq $fn_v) { return $null }
    return ([datetime]$fn_v).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
function Join-Text([string]$fn_Left, [string]$fn_Right) { return $fn_Left + $fn_Right }
function Format-Text([string]$fn_Template, [string]$fn_A, [string]$fn_B) { return [string]::Format($fn_Template, $fn_A, $fn_B) }
function Test-UnderDn([string]$fn_Dn, [string]$fn_Root) {
    return ($fn_Dn.Equals($fn_Root, 'OrdinalIgnoreCase') -or $fn_Dn.EndsWith(',' + $fn_Root, 'OrdinalIgnoreCase'))
}
# The two Default policies (ADR-0083 section 7): their identifiers are fixed by Microsoft. A script never deletes, renames,
# unlinks or disables them, whatever the server sent.
function Test-DefaultPolicy([string]$fn_Id) {
    return (@('31b2f340-016d-11d2-945f-00c04fb984f9', '6ac1786c-016f-11d2-945f-00c04fb984f9') -contains $fn_Id.ToLowerInvariant())
}
function Assert-NotDefault([string]$fn_Id, [string]$fn_What) {
    if (Test-DefaultPolicy $fn_Id) { Stop-With 'protected_policy' (Format-Text 'A Default policy is never {0} here.' $fn_What '') }
}
function Import-GroupPolicyModule {
    # Import by name and nothing else: Get-Module -ListAvailable scans every module folder on the computer first (seconds).
    Import-Module -Name GroupPolicy -ErrorAction SilentlyContinue
    if ($null -eq (Get-Module -Name GroupPolicy)) {
        Stop-With 'module_missing' 'The GroupPolicy PowerShell module is not installed on this computer. Install the Group Policy Management feature (GPMC).'
    }
}
# The controller this script runs on: every cmdlet addresses it and its domain by name, so a change never lands on another one.
function Get-Context {
    $fn_dom = [System.DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain()
    $fn_dcName = [System.Net.Dns]::GetHostEntry([System.Net.Dns]::GetHostName()).HostName
    $fn_root = 'DC=' + ($fn_dom.Name -replace '\.', ',DC=')
    $fn_common = @{ Server = [string]$fn_dcName; Domain = [string]$fn_dom.Name }
    return @{ Server = [string]$fn_dcName; Domain = [string]$fn_dom.Name; DomainDn = [string]$fn_root; ControllersDn = ('OU=Domain Controllers,' + $fn_root); Common = $fn_common }
}
function Get-TargetKind([string]$fn_Dn, [hashtable]$fn_c) {
    if ($fn_Dn.Equals([string]$fn_c.DomainDn, 'OrdinalIgnoreCase')) { return 'domain' }
    if ($fn_Dn.Equals([string]$fn_c.ControllersDn, 'OrdinalIgnoreCase')) { return 'dc_ou' }
    if ($fn_Dn.IndexOf(',CN=Sites,CN=Configuration,', [System.StringComparison]::OrdinalIgnoreCase) -gt 0) { return 'site' }
    return 'ou'
}
function Test-SensitiveKind([string]$fn_Kind) { return (@('domain', 'dc_ou', 'site') -contains $fn_Kind) }
function Assert-InDomain([string]$fn_Dn, [hashtable]$fn_c) {
    $fn_kind = Get-TargetKind $fn_Dn $fn_c
    if ($fn_kind -eq 'site') { return }
    if (-not (Test-UnderDn $fn_Dn ([string]$fn_c.DomainDn))) { Stop-With 'not_found' 'That container is not in this domain.' }
}
function Get-Versions($fn_g) {
    return [ordered]@{
        computer = [ordered]@{ directory = [int]$fn_g.Computer.DSVersion; sysvol = [int]$fn_g.Computer.SysvolVersion }
        user     = [ordered]@{ directory = [int]$fn_g.User.DSVersion; sysvol = [int]$fn_g.User.SysvolVersion }
    }
}
# Optimistic concurrency (ADR-0083 section 4): the page read the GPO at these versions; if they moved, nothing is written.
function Assert-Versions($fn_g) {
    if ((Test-Param 'expectComputerVersion') -and [int]$p.expectComputerVersion -ne [int]$fn_g.Computer.DSVersion) {
        Stop-With 'changed_meanwhile' 'The GPO was changed by someone else since it was read. Reload it and try again.'
    }
    if ((Test-Param 'expectUserVersion') -and [int]$p.expectUserVersion -ne [int]$fn_g.User.DSVersion) {
        Stop-With 'changed_meanwhile' 'The GPO was changed by someone else since it was read. Reload it and try again.'
    }
}
function ConvertTo-GpoRow($fn_g) {
    $fn_wmi = ''
    $fn_f = Get-Prop $fn_g 'WmiFilter'
    if ($null -ne $fn_f) { $fn_wmi = Get-Text $fn_f 'Name' }
    $fn_id = ([string]$fn_g.Id).ToLowerInvariant()
    return [ordered]@{
        id          = $fn_id
        name        = [string]$fn_g.DisplayName
        status      = [string]$fn_g.GpoStatus
        description = [string]$fn_g.Description
        owner       = [string]$fn_g.Owner
        created     = (Get-UtcText $fn_g.CreationTime)
        modified    = (Get-UtcText $fn_g.ModificationTime)
        computer    = [ordered]@{ directory = [int]$fn_g.Computer.DSVersion; sysvol = [int]$fn_g.Computer.SysvolVersion }
        user        = [ordered]@{ directory = [int]$fn_g.User.DSVersion; sysvol = [int]$fn_g.User.SysvolVersion }
        wmiFilter   = $fn_wmi
        default     = (Test-DefaultPolicy $fn_id)
        linkCount   = 0
        links       = @()
    }
}
function Get-DirSearcher([string]$fn_Base, [hashtable]$fn_c) {
    $fn_s = New-Object System.DirectoryServices.DirectorySearcher
    $fn_s.SearchRoot = New-Object System.DirectoryServices.DirectoryEntry((Join-Text (Join-Text 'LDAP://' ([string]$fn_c.Server)) (Join-Text '/' $fn_Base)))
    $fn_s.PageSize = 500
    return $fn_s
}
# Every container a GPO can be linked to: the domain, its OUs and the forest's sites, by name, in a fixed order.
# The list is built from plain rows (no directory needed) so it runs the same on a runner. The result is an array made by
# ToArray(): in Windows PowerShell 5.1, @(<List[object]>) of hashtables throws "Argument types do not match".
function Build-LinkTargetList([hashtable]$fn_c, $fn_ouRows, $fn_siteNames, [string]$fn_ConfigDn) {
    $fn_list = New-Object System.Collections.Generic.List[object]
    $fn_list.Add(@{ dn = [string]$fn_c.DomainDn; name = [string]$fn_c.Domain; kind = 'domain' })
    foreach ($fn_o in ($fn_ouRows | Sort-Object { $_.dn })) {
        $fn_list.Add(@{ dn = [string]$fn_o.dn; name = [string]$fn_o.name; kind = (Get-TargetKind ([string]$fn_o.dn) $fn_c) })
    }
    foreach ($fn_site in @($fn_siteNames | Sort-Object)) {
        $fn_list.Add(@{ dn = (Join-Text (Join-Text 'CN=' ([string]$fn_site)) (Join-Text ',CN=Sites,' $fn_ConfigDn)); name = [string]$fn_site; kind = 'site' })
    }
    return $fn_list.ToArray()
}
# The forest's configuration naming context and its site names, read from the named controller. Forest.Sites is not used: on a
# network logon (WinRM with NTLM) it returns $null, because the .NET class binds without credentials, and the serverless
# LDAP path fails with "An operations error occurred". Binding to the controller by name works.
function Get-ConfigDn([hashtable]$fn_c) {
    $fn_rootDse = New-Object System.DirectoryServices.DirectoryEntry((Join-Text (Join-Text 'LDAP://' ([string]$fn_c.Server)) '/RootDSE'))
    return [string]$fn_rootDse.Properties['configurationNamingContext'][0]
}
function Get-SiteNames([hashtable]$fn_c) {
    $fn_s = Get-DirSearcher (Join-Text 'CN=Sites,' (Get-ConfigDn $fn_c)) $fn_c
    $fn_s.Filter = '(objectCategory=site)'
    $fn_s.SearchScope = [System.DirectoryServices.SearchScope]::OneLevel
    [void]$fn_s.PropertiesToLoad.Add('name')
    $fn_names = New-Object System.Collections.Generic.List[string]
    $fn_found = $fn_s.FindAll()
    try {
        foreach ($fn_r in $fn_found) { $fn_names.Add([string]$fn_r.Properties['name'][0]) }
    } finally { $fn_found.Dispose() }
    return $fn_names.ToArray()
}
function Get-LinkTargets([hashtable]$fn_c) {
    $fn_s = Get-DirSearcher ([string]$fn_c.DomainDn) $fn_c
    $fn_s.Filter = '(objectCategory=organizationalUnit)'
    [void]$fn_s.PropertiesToLoad.Add('distinguishedName')
    [void]$fn_s.PropertiesToLoad.Add('name')
    $fn_rows = New-Object System.Collections.Generic.List[object]
    $fn_found = $fn_s.FindAll()
    try {
        foreach ($fn_r in $fn_found) {
            $fn_rows.Add(@{ dn = [string]$fn_r.Properties['distinguishedname'][0]; name = [string]$fn_r.Properties['name'][0] })
        }
    } finally { $fn_found.Dispose() }
    $fn_config = Get-ConfigDn $fn_c
    $fn_sites = @(Get-SiteNames $fn_c)
    return (Build-LinkTargetList $fn_c $fn_rows.ToArray() $fn_sites $fn_config)
}
function Get-TargetLinks($fn_t, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    # Get-GPInheritance accepts domains and OUs but not sites; use the GPMC
    # COM SOM object for site targets.
    if ([string]$fn_t.kind -eq 'site') {
        return (Get-SiteLinks $fn_t $fn_c)
    }
    $fn_inh = Get-GPInheritance -Target ([string]$fn_t.dn) @fn_common
    $fn_links = @()
    foreach ($fn_l in @($fn_inh.GpoLinks)) {
        $fn_links += [ordered]@{
            gpoId = ([string]$fn_l.GpoId).ToLowerInvariant(); gpoName = [string]$fn_l.DisplayName; target = [string]$fn_t.dn; targetName = [string]$fn_t.name
            kind = [string]$fn_t.kind; enabled = ($fn_l.Enabled -eq $true); enforced = ($fn_l.Enforced -eq $true); order = [int]$fn_l.Order
        }
    }
    return @{ links = $fn_links; blocked = ($fn_inh.GpoInheritanceBlocked -eq $true) }
}
# One GPO's links as its own report names them: a row for each link, with whether the link is at the domain root, at the
# Domain Controllers OU or at a site (a link there needs two people).
function Get-GpoLinkRows([string]$fn_Id, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    $fn_xml = [xml](Get-GPOReport -Guid $fn_Id -ReportType Xml @fn_common)
    $fn_siteNames = @(Get-SiteNames $fn_c)
    $fn_rows = @()
    foreach ($fn_n in $fn_xml.GetElementsByTagName('LinksTo')) {
        $fn_path = Get-XmlChild $fn_n 'SOMPath'
        $fn_sens = ($fn_path -ieq [string]$fn_c.Domain) -or ($fn_path -ieq (Join-Text ([string]$fn_c.Domain) '/Domain Controllers')) -or ($fn_siteNames -contains $fn_path)
        $fn_rows += [ordered]@{
            name = (Get-XmlChild $fn_n 'SOMName'); path = $fn_path; enabled = ((Get-XmlChild $fn_n 'Enabled') -eq 'true')
            enforced = ((Get-XmlChild $fn_n 'NoOverride') -eq 'true'); sensitive = [bool]$fn_sens
        }
    }
    return $fn_rows
}
function Test-AnyLinkSensitive($fn_Rows) {
    foreach ($fn_row in $fn_Rows) { if ($fn_row.sensitive -eq $true) { return $true } }
    return $false
}
# The distinguished name of the container a report path names (domain/Parent/Child, or a site's name).
function ConvertTo-SomDn([string]$fn_Path, [hashtable]$fn_c, $fn_SiteNames) {
    $fn_domain = [string]$fn_c.Domain
    if ($fn_Path -ieq $fn_domain) { return [string]$fn_c.DomainDn }
    if ($fn_SiteNames -contains $fn_Path) { return (Join-Text (Join-Text 'CN=' $fn_Path) (Join-Text ',CN=Sites,' (Get-ConfigDn $fn_c))) }
    if (-not $fn_Path.StartsWith((Join-Text $fn_domain '/'), [System.StringComparison]::OrdinalIgnoreCase)) { return '' }
    $fn_parts = @($fn_Path.Substring($fn_domain.Length + 1).Split('/'))
    [array]::Reverse($fn_parts)
    $fn_dn = ''
    foreach ($fn_seg in $fn_parts) { $fn_dn = Join-Text $fn_dn (Join-Text (Join-Text 'OU=' ($fn_seg -replace '([,\\+"<>;=#])', '\$1')) ',') }
    return (Join-Text $fn_dn ([string]$fn_c.DomainDn))
}
# The links of one GPO in the shape the link tree and the list use (target, kind, order, enabled, enforced), made from its report.
function Get-GpoLinks([string]$fn_Id, $fn_Rows, [hashtable]$fn_c) {
    $fn_siteNames = @(Get-SiteNames $fn_c)
    $fn_found = @()
    foreach ($fn_row in $fn_Rows) {
        $fn_dn = ConvertTo-SomDn ([string]$fn_row.path) $fn_c $fn_siteNames
        if ($fn_dn.Length -eq 0) { continue }
        $fn_kind = 'ou'
        if ($fn_dn.Equals([string]$fn_c.DomainDn, 'OrdinalIgnoreCase')) { $fn_kind = 'domain' }
        elseif ($fn_siteNames -contains [string]$fn_row.path) { $fn_kind = 'site' }
        foreach ($fn_l in @((Get-TargetLinks @{ dn = $fn_dn; name = [string]$fn_row.name; kind = $fn_kind } $fn_c).links)) {
            if ([string]$fn_l.gpoId -eq $fn_Id) { $fn_found += $fn_l }
        }
    }
    return $fn_found
}
# The GPMC scope-of-management object of a domain, an OU or a site. IGPMDomain.GetSOM takes a domain or OU path only: for a site it
# fails with "Value does not fall within the expected range" (seen on a Windows Server 2025 controller), so a site is read through
# the sites container's GetSite, which takes the site's name.
function Get-SomObject($fn_gd, [string]$fn_Dn, [hashtable]$fn_c) {
    if ((Get-TargetKind $fn_Dn $fn_c) -ne 'site') { return $fn_gd.Domain.GetSOM($fn_Dn) }
    $fn_m = [regex]::Match($fn_Dn, '^CN=((?:\\.|[^,])+),CN=Sites,', 'IgnoreCase')
    if (-not $fn_m.Success) { Stop-With 'bad_request' 'That is not a site.' }
    $fn_name = [regex]::Replace($fn_m.Groups[1].Value, '\\(.)', '$1')
    $fn_const = $fn_gd.Gpm.GetConstants()
    $fn_forest = [System.DirectoryServices.ActiveDirectory.Forest]::GetCurrentForest().Name
    $fn_sites = $fn_gd.Gpm.GetSitesContainer([string]$fn_forest, [string]$fn_c.Domain, [string]$fn_c.Server, $fn_const.UseAnyDC)
    return $fn_sites.GetSite($fn_name)
}
function Get-SiteLinks($fn_t, [hashtable]$fn_c) {
    $fn_links = @()
    $fn_gd = Get-GpmDomain $fn_c
    $fn_som = Get-SomObject $fn_gd ([string]$fn_t.dn) $fn_c
    $fn_common = $fn_c.Common
    foreach ($fn_l in @($fn_som.GetGPOLinks())) {
        $fn_id = ([string]$fn_l.GPOID).ToLowerInvariant()
        $fn_name = $fn_id
        try { $fn_name = [string](Get-GPO -Guid $fn_id @fn_common).DisplayName } catch {}
        $fn_links += [ordered]@{
            gpoId = $fn_id; gpoName = $fn_name
            target = [string]$fn_t.dn; targetName = [string]$fn_t.name
            kind = 'site'; enabled = ($fn_l.Enabled -eq $true); enforced = ($fn_l.Enforced -eq $true); order = [int]$fn_l.SOMLinkOrder
        }
    }
    return @{ links = $fn_links; blocked = $false }
}
# Find an existing link on a site target via GPMC COM; returns the link object or $null.
function Find-SiteLinkByGpo([string]$fn_Dn, [string]$fn_GpoId, [hashtable]$fn_c) {
    $fn_gd = Get-GpmDomain $fn_c
    $fn_som = Get-SomObject $fn_gd $fn_Dn $fn_c
    foreach ($fn_l in @($fn_som.GetGPOLinks())) {
        if (([string]$fn_l.GPOID).ToLowerInvariant() -eq $fn_GpoId) { return $fn_l }
    }
    return $null
}
# Get the current state of a link; works for domains, OUs and sites.
function Get-CurrentLink([string]$fn_Target, [string]$fn_GpoId, [hashtable]$fn_c) {
    $fn_kind = Get-TargetKind $fn_Target $fn_c
    if ($fn_kind -eq 'site') {
        $fn_l = Find-SiteLinkByGpo $fn_Target $fn_GpoId $fn_c
        if ($null -eq $fn_l) { Stop-With 'not_found' 'That GPO is not linked there.' }
        return [ordered]@{ Enabled = ($fn_l.Enabled -eq $true); Enforced = ($fn_l.Enforced -eq $true); Order = [int]$fn_l.SOMLinkOrder }
    }
    $fn_common = $fn_c.Common
    $fn_inh = Get-GPInheritance -Target $fn_Target @fn_common
    foreach ($fn_lnk in @($fn_inh.GpoLinks)) {
        if (([string]$fn_lnk.GpoId).ToLowerInvariant() -eq $fn_GpoId) { return $fn_lnk }
    }
    Stop-With 'not_found' 'That GPO is not linked there.'
}
# The staging folder lives in the agent's own protected folder under ProgramData; a folder older than two hours is a leftover.
function Get-StagingBase {
    $fn_base = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('CommonApplicationData'), 'EasyRMM', 'gpo-staging')
    [void](New-Item -ItemType Directory -Path $fn_base -Force)
    $fn_cut = (Get-Date).AddHours(-2)
    foreach ($fn_d in @(Get-ChildItem -LiteralPath $fn_base -Directory)) {
        if ($fn_d.LastWriteTime -lt $fn_cut) { Remove-Item -LiteralPath $fn_d.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
    return $fn_base
}
# After a run's own folder is gone: the staging folder, and the agent's folder above it, go too when nothing is in them (a computer
# the agent was never installed on keeps nothing of ours, and a refused request creates nothing).
function Remove-EmptyStaging {
    $fn_top = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('CommonApplicationData'), 'EasyRMM')
    foreach ($fn_d in @([System.IO.Path]::Combine($fn_top, 'gpo-staging'), $fn_top)) {
        if ((Test-Path -LiteralPath $fn_d -PathType Container) -and (@(Get-ChildItem -LiteralPath $fn_d -Force).Count -eq 0)) {
            Remove-Item -LiteralPath $fn_d -Force -ErrorAction SilentlyContinue
        }
    }
}
function Get-HexHash([byte[]]$fn_Bytes) {
    $fn_sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (([System.BitConverter]::ToString($fn_sha.ComputeHash($fn_Bytes))).Replace('-', '').ToLowerInvariant()) } finally { $fn_sha.Dispose() }
}
# The automatic backup (ADR-0083 section 7): Microsoft's Backup-GPO into a fresh folder, zipped and returned in base64 for the
# server to keep. A backup too large to travel in a result stops the change before anything is written.
function Save-GpoBackup($fn_g, [string]$fn_Why, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    $fn_root = [System.IO.Path]::Combine((Get-StagingBase), [guid]::NewGuid().ToString('N'))
    $fn_files = [System.IO.Path]::Combine($fn_root, 'files')
    [void](New-Item -ItemType Directory -Path $fn_files -Force)
    $fn_b = Backup-GPO -Guid ([string]$fn_g.Id) -Path $fn_files -Comment (Join-Text 'EasyRMM backup before ' $fn_Why) @fn_common
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $fn_zip = [System.IO.Path]::Combine($fn_root, 'backup.zip')
    [System.IO.Compression.ZipFile]::CreateFromDirectory($fn_files, $fn_zip)
    $fn_bytes = [System.IO.File]::ReadAllBytes($fn_zip)
    Remove-Item -LiteralPath $fn_root -Recurse -Force
    Remove-EmptyStaging
    if ($fn_bytes.Length -gt 36000) { Stop-With 'backup_too_large' 'The backup of this GPO is too large for EasyRMM to keep, so nothing was changed. Change it in the Group Policy Management Console.' }
    $fn_v = Get-Versions $fn_g
    return [ordered]@{
        backupId = ([string]$fn_b.Id).ToLowerInvariant(); gpoId = ([string]$fn_g.Id).ToLowerInvariant(); gpoName = [string]$fn_g.DisplayName
        domain = [string]$fn_c.Domain; size = [int]$fn_bytes.Length; sha256 = (Get-HexHash $fn_bytes); computer = $fn_v.computer; user = $fn_v.user
        zip = [System.Convert]::ToBase64String($fn_bytes)
    }
}
function Write-Changed([string]$fn_Summary, $fn_Before, $fn_After, $fn_G, $fn_Backup, $fn_Vb, $fn_Va, $fn_LinkRows = $null) {
    $fn_data = [ordered]@{
        summary = $fn_Summary; before = $fn_Before; after = $fn_After; gpoId = ''; gpoName = ''; backup = $fn_Backup; versionBefore = $fn_Vb; versionAfter = $fn_Va
    }
    # A change to the links says where the GPO is linked now, so the console needs no new read before the next change.
    if ($null -ne $fn_LinkRows) { $fn_data['linksSensitive'] = (Test-AnyLinkSensitive $fn_LinkRows) }
    if ($null -ne $fn_G) { $fn_data.gpoId = ([string]$fn_G.Id).ToLowerInvariant(); $fn_data.gpoName = [string]$fn_G.DisplayName }
    Write-Result $true $fn_data $null $null
}
# A change made by editing a backup and importing it: the same answer as Write-Changed, with whether the files that landed are the ones
# that were meant, and what was put back.
function Write-Edited([string]$fn_Summary, $fn_Before, $fn_After, $fn_G, $fn_Backup, $fn_Vb, $fn_Va, [bool]$fn_Verified, $fn_Notes) {
    $fn_data = [ordered]@{
        summary = $fn_Summary; before = $fn_Before; after = $fn_After; gpoId = ''; gpoName = ''; backup = $fn_Backup; versionBefore = $fn_Vb; versionAfter = $fn_Va
        verified = $fn_Verified; notes = @($fn_Notes)
    }
    if ($null -ne $fn_G) { $fn_data.gpoId = ([string]$fn_G.Id).ToLowerInvariant(); $fn_data.gpoName = [string]$fn_G.DisplayName }
    Write-Result $true $fn_data $null $null
}
# The real exception message, on one line and at most 300 characters, for the end of a failure's text: the console shows the cause.
function Get-Cause($fn_err) {
    $fn_m = [string]$fn_err.Exception.Message
    $fn_m = ($fn_m -replace '\s+', ' ').Trim()
    if ($fn_m.Length -gt 300) { $fn_m = $fn_m.Substring(0, 300) }
    return $fn_m
}
function Stop-ForError($fn_err) {
    $fn_t = $fn_err.Exception.GetType().Name
    $fn_m = [string]$fn_err.Exception.Message
    $fn_id = [string]$fn_err.FullyQualifiedErrorId
    $fn_cause = Get-Cause $fn_err
    $fn_why = Join-Text ' Cause: ' $fn_cause
    # A command called with a parameter it does not have, or a value it refuses, is a script error, not a missing GPO: its
    # message ("A parameter cannot be found ...") must not be read as not_found.
    if ($fn_t -match 'ParameterBinding' -or $fn_id -match 'NamedParameterNotFound|AmbiguousParameter|ParameterArgumentValidation') {
        Stop-With 'command_failed' (Join-Text (Join-Text 'The action failed: a command in the script was called with a parameter or value it does not accept: ' $fn_t) $fn_why)
    }
    if ($fn_m -match 'already exists|already linked') { Stop-With 'conflict' (Join-Text 'A GPO or a link with that name or target already exists.' $fn_why) }
    # A folder or file that is not there ("Cannot find path ... because it does not exist") is a missing path, never a missing GPO.
    if ($fn_t -match 'ItemNotFoundException|DirectoryNotFoundException|FileNotFoundException|DriveNotFoundException' -or $fn_id -match 'PathNotFound|ItemNotFound') {
        Stop-With 'path_missing' (Join-Text 'A folder or file the action needs is not there.' $fn_why)
    }
    # Only a Group Policy lookup (the GroupPolicy module's own errors, or a directory lookup of a link target) is a missing GPO or container.
    if ($fn_id -match 'Microsoft\.GroupPolicy|GpoWith|GpoNotFound' -or $fn_t -match 'ADIdentityNotFoundException|GpoNotFound' -or $fn_m -match 'No GPO|GPO.*(not found|was not found|cannot be found|does not exist)|Cannot find an object with identity') {
        Stop-With 'not_found' (Join-Text 'The domain has no such GPO or container.' $fn_why)
    }
    if ($fn_m -match 'denied|not authorized|authoriz|Access is denied|0x80070005') { Stop-With 'access_denied' (Join-Text 'The domain refused the change: this computer is not allowed to make it (ADR-0083 section 1).' $fn_why) }
    if ($fn_t -match 'UnauthorizedAccess') { Stop-With 'access_denied' (Join-Text 'The domain refused the change: this computer is not allowed to make it (ADR-0083 section 1).' $fn_why) }
    if ($fn_m -match 'ActiveDirectoryObjectNotFound|ActiveDirectoryOperationException|domain controller') { Stop-With 'directory_unavailable' (Join-Text 'The domain controller did not answer.' $fn_why) }
    Stop-With 'command_failed' (Join-Text (Join-Text (Join-Text 'The action failed: ' $fn_t) ': ') $fn_cause)
}
# The template folder must be there before anything walks it: a missing PolicyDefinitions folder is templates_missing, with its path.
function Assert-TemplateBase([string]$fn_Base) {
    if (-not (Test-Path -LiteralPath $fn_Base -PathType Container)) {
        Stop-With 'templates_missing' (Join-Text (Join-Text 'This controller has no PolicyDefinitions folder at ' $fn_Base) '.')
    }
}
function Get-Sum([int]$fn_A, [int]$fn_B) { return ($fn_A + $fn_B) }
function Get-XmlChild($fn_node, [string]$fn_Name) {
    foreach ($fn_k in $fn_node.ChildNodes) { if ($fn_k.LocalName -ceq $fn_Name) { return [string]$fn_k.InnerText } }
    return ''
}
# The GPMC COM object model (GPMgmt.GPM): the one route to WMI filters. The module has no cmdlet for them.
function Get-GpmDomain([hashtable]$fn_c) {
    $fn_gpm = New-Object -ComObject GPMgmt.GPM
    $fn_const = $fn_gpm.GetConstants()
    return @{ Gpm = $fn_gpm; Domain = $fn_gpm.GetDomain([string]$fn_c.Domain, [string]$fn_c.Server, $fn_const.UseAnyDC) }
}
function Get-WmiFilterList($fn_gd) {
    $fn_found = $fn_gd.Domain.SearchWmiFilters($fn_gd.Gpm.CreateSearchCriteria())
    $fn_out = @()
    foreach ($fn_f in $fn_found) { $fn_out += $fn_f }
    return $fn_out
}
# A SID's name and kind, for Set-GPPermission, which takes a name and a type. A well-known principal outside the directory
# (Authenticated Users) is a group.
function Resolve-Trustee([string]$fn_Sid, [hashtable]$fn_c) {
    $fn_acct = ''
    try {
        $fn_acct = (New-Object System.Security.Principal.SecurityIdentifier($fn_Sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch { Stop-With 'not_found' 'That principal does not exist.' }
    $fn_short = $fn_acct.Substring($fn_acct.IndexOf('\') + 1)
    $fn_type = 'Group'
    if ($fn_Sid.StartsWith('S-1-5-21-')) {
        try {
            $fn_e = New-Object System.DirectoryServices.DirectoryEntry((Join-Text (Join-Text (Join-Text 'LDAP://' ([string]$fn_c.Server)) '/<SID=') (Join-Text $fn_Sid '>')))
            $fn_classes = @($fn_e.Properties['objectClass'] | ForEach-Object { [string]$_ })
            if ($fn_classes -contains 'computer') { $fn_type = 'Computer' } elseif ($fn_classes -contains 'group') { $fn_type = 'Group' } else { $fn_type = 'User' }
        } catch { Stop-With 'not_found' 'That principal does not exist in this domain.' }
    }
    return @{ Name = $fn_short; Type = $fn_type }
}
# After a security filtering change somebody must still be able to read the GPO as a computer or user: Read or Apply (the
# edit rights do not count), or the GPO stops applying (MS16-072). ADR-0083 section 7.
function Test-AppliesToSomeone($fn_perms, [string]$fn_ExceptSid, [bool]$fn_KeepRead) {
    foreach ($fn_e in @($fn_perms)) {
        if ((Get-Prop $fn_e 'Denied') -eq $true) { continue }
        $fn_level = [string]$fn_e.Permission
        if ($fn_e.Trustee.Sid.Value -eq $fn_ExceptSid) {
            if ($fn_KeepRead -and ($fn_level -eq 'GpoApply' -or $fn_level -eq 'GpoRead')) { return $true }
            continue
        }
        if ($fn_level -eq 'GpoApply' -or $fn_level -eq 'GpoRead') { return $true }
    }
    return $false
}
# Registry-based settings (ADR-0083 section 3). A computer setting is under HKLM and a user setting under HKCU; the server
# checks this too.
function Assert-RegistryKey([string]$fn_Scope, [string]$fn_Key) {
    $fn_want = 'HKLM\'
    if ($fn_Scope -eq 'user') { $fn_want = 'HKCU\' }
    if (-not $fn_Key.StartsWith($fn_want, [System.StringComparison]::OrdinalIgnoreCase)) {
        Stop-With 'invalid_key' 'A computer setting is under HKLM and a user setting is under HKCU.'
    }
}
function ConvertFrom-HexText([string]$fn_Text) {
    $fn_bytes = New-Object byte[] ([int]($fn_Text.Length / 2))
    for ($fn_i = 0; $fn_i -lt $fn_bytes.Length; $fn_i++) {
        $fn_bytes[$fn_i] = [System.Convert]::ToByte($fn_Text.Substring(2 * $fn_i, 2), 16)
    }
    return , $fn_bytes
}
# The value the cmdlets take for each registry type. A multi-string arrives as its items joined by '|'.
function ConvertTo-RegValue([string]$fn_Type, [string]$fn_Text) {
    switch ($fn_Type) {
        'DWord' { return [uint32]$fn_Text }
        'QWord' { return [uint64]$fn_Text }
        'Binary' { return , (ConvertFrom-HexText $fn_Text) }
        'MultiString' {
            $fn_items = New-Object System.Collections.Generic.List[string]
            if ($fn_Text.Length -gt 0) { foreach ($fn_s in $fn_Text.Split('|')) { $fn_items.Add($fn_s) } }
            return , $fn_items.ToArray()
        }
        default { return $fn_Text }
    }
}
function ConvertTo-RegRow($fn_e) {
    $fn_v = Get-Prop $fn_e 'Value'
    $fn_type = Get-Text $fn_e 'Type'
    $fn_shown = ''
    if ($fn_type -eq 'Binary' -and $null -ne $fn_v) { $fn_shown = ([System.BitConverter]::ToString([byte[]]$fn_v)).Replace('-', '') }
    elseif ($fn_type -eq 'MultiString' -and $null -ne $fn_v) { $fn_shown = (@($fn_v) -join '|') }
    elseif ($null -ne $fn_v) { $fn_shown = [string]$fn_v }
    if ($fn_shown.Length -gt 2000) { $fn_shown = $fn_shown.Substring(0, 2000) }
    return [ordered]@{ key = (Get-Text $fn_e 'FullKeyPath'); name = (Get-Text $fn_e 'ValueName'); type = $fn_type; value = $fn_shown; state = (Get-Text $fn_e 'PolicyState') }
}
# A key or value that is not in the GPO answers with "file not found" (0x80070002), "path not found" (0x80070003) or, from
# Get-GPRegistryValue on a real domain, an ArgumentException (0x80070057) whose parameter is the key path ("registry setting was
# not found"). A GPO that does not exist raises the same HRESULT for the parameter Guid, so the parameter name tells them apart
# (it is not translated). Any other error, a network name that cannot be found for one, is a real failure, not "empty".
function Test-RegistryMissing($fn_err) {
    $fn_h = [int]$fn_err.Exception.HResult
    if ($fn_h -eq -2147024894 -or $fn_h -eq -2147024893) { return $true }
    if ($fn_h -eq -2147024809) {
        $fn_n = [string]$fn_err.Exception.ParamName
        return ($fn_n -eq 'keyPath' -or $fn_n -eq 'valueName')
    }
    return $false
}
function Get-RegEntry([string]$fn_Id, [string]$fn_Key, [string]$fn_Name, [bool]$fn_Preference, [string]$fn_Scope, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    try {
        if ($fn_Preference) {
            $fn_ctx = 'Computer'
            if ($fn_Scope -eq 'user') { $fn_ctx = 'User' }
            $fn_e = Get-GPPrefRegistryValue -Guid $fn_Id -Context $fn_ctx -Key $fn_Key -ValueName $fn_Name @fn_common -ErrorAction Stop
        } else {
            $fn_e = Get-GPRegistryValue -Guid $fn_Id -Key $fn_Key -ValueName $fn_Name @fn_common -ErrorAction Stop
        }
    } catch {
        if (Test-RegistryMissing $_) { return $null }
        throw
    }
    $fn_row = ConvertTo-RegRow $fn_e
    # On Windows Server 2025 Get-GPPrefRegistryValue drops the last character of a text value, so a text preference is
    # read from the GPO's own Registry.xml, which holds exactly what the clients apply.
    if ($fn_Preference -and (@('String', 'ExpandString') -contains [string]$fn_row.type)) {
        $fn_stored = $null
        try { $fn_stored = Get-PrefStored $fn_Id $fn_Key $fn_Name $fn_Scope $fn_c } catch { $fn_stored = $null }
        if ($null -ne $fn_stored) {
            $fn_shownText = [string]$fn_stored.value
            if ($fn_shownText.Length -gt 2000) { $fn_shownText = $fn_shownText.Substring(0, 2000) }
            $fn_row.value = $fn_shownText
        }
    }
    return $fn_row
}
# The text preference Registry.xml of a GPO holds for a key and value name (the last entry wins, as on a client), or
# $null when there is none. The file is only read.
function Get-PrefStored([string]$fn_Id, [string]$fn_Key, [string]$fn_Name, [string]$fn_Scope, [hashtable]$fn_c) {
    $fn_side = 'Machine'
    if ($fn_Scope -eq 'user') { $fn_side = 'User' }
    $fn_hives = @{ HKLM = 'HKEY_LOCAL_MACHINE'; HKCU = 'HKEY_CURRENT_USER'; HKCR = 'HKEY_CLASSES_ROOT'; HKU = 'HKEY_USERS'; HKCC = 'HKEY_CURRENT_CONFIG' }
    $fn_parts = $fn_Key.Split([char[]]@([char]'\'), 2)
    $fn_hive = [string]$fn_parts[0]
    if ($fn_hives.ContainsKey($fn_hive)) { $fn_hive = [string]$fn_hives[$fn_hive] }
    $fn_subKey = ''
    if ($fn_parts.Length -gt 1) { $fn_subKey = [string]$fn_parts[1] }
    $fn_dom = [string]$fn_c.Domain
    $fn_guidText = '{' + $fn_Id.ToUpperInvariant() + '}'
    $fn_file = Join-Path (Join-Path (Join-Path (Join-Path (Join-Path (Join-Path (Join-Path ('\\' + $fn_dom) 'SYSVOL') $fn_dom) 'Policies') $fn_guidText) $fn_side) 'Preferences\Registry') 'Registry.xml'
    if (-not (Test-Path -LiteralPath $fn_file -PathType Leaf)) { return $null }
    $fn_doc = New-Object System.Xml.XmlDocument
    $fn_doc.XmlResolver = $null
    $fn_doc.Load($fn_file)
    $fn_found = $null
    foreach ($fn_node in $fn_doc.SelectNodes('//Registry/Properties')) {
        if ($fn_node.GetAttribute('hive') -ieq $fn_hive -and $fn_node.GetAttribute('key') -ieq $fn_subKey -and $fn_node.GetAttribute('name') -ieq $fn_Name -and $fn_node.GetAttribute('action') -ne 'D') {
            $fn_found = [ordered]@{ type = [string]$fn_node.GetAttribute('type'); value = [string]$fn_node.GetAttribute('value') }
        }
    }
    return $fn_found
}
# True when the GPO's Registry.xml holds exactly this text for the preference.
function Test-PrefText([string]$fn_Id, [string]$fn_Key, [string]$fn_Name, [string]$fn_Scope, [string]$fn_Want, [hashtable]$fn_c) {
    $fn_stored = $null
    try { $fn_stored = Get-PrefStored $fn_Id $fn_Key $fn_Name $fn_Scope $fn_c } catch { return $false }
    return ($null -ne $fn_stored -and ([string]$fn_stored.value).Equals($fn_Want, [System.StringComparison]::Ordinal))
}
function Format-RegRow($fn_row) {
    if ($null -eq $fn_row) { return 'not configured' }
    return (Format-Text '{0}: {1}' ([string]$fn_row.type) ([string]$fn_row.value))
}
# The audit's before and after maps are keyed by the setting's full path.
function Get-RegPath([string]$fn_Key, [string]$fn_Name) {
    return (Join-Text (Join-Text $fn_Key '\') $fn_Name)
}
# The administrative templates (ADR-0083 section 3): the domain's central store when there is one, else this controller's own
# PolicyDefinitions folder. Files are only ever read.
function Get-TemplateBase($fn_c) {
    if ($null -eq $fn_c) {
        $fn_only = Join-Path ([System.Environment]::GetFolderPath('Windows')) 'PolicyDefinitions'
        Assert-TemplateBase $fn_only
        return @{ Base = $fn_only; Source = 'controller' }
    }
    $fn_dom = [string]$fn_c.Domain
    $fn_local = Join-Path ([System.Environment]::GetFolderPath('Windows')) 'PolicyDefinitions'
    $fn_central = Join-Path (Join-Path (Join-Path (Join-Path (Join-Text '\\' $fn_dom) 'SYSVOL') $fn_dom) 'Policies') 'PolicyDefinitions'
    $fn_has = $false
    try { $fn_has = (Test-Path -LiteralPath $fn_central -PathType Container) } catch { $fn_has = $false }
    if ($fn_has) { return @{ Base = $fn_central; Source = 'central store' } }
    Assert-TemplateBase $fn_local
    return @{ Base = $fn_local; Source = 'controller' }
}
function ConvertTo-GzipBase64([byte[]]$fn_Bytes) {
    $fn_ms = New-Object System.IO.MemoryStream
    $fn_gz = New-Object System.IO.Compression.GZipStream($fn_ms, [System.IO.Compression.CompressionMode]::Compress, $true)
    $fn_gz.Write($fn_Bytes, 0, $fn_Bytes.Length)
    $fn_gz.Dispose()
    $fn_text = [System.Convert]::ToBase64String($fn_ms.ToArray())
    $fn_ms.Dispose()
    return $fn_text
}
# A working copy of a GPO's files (ADR-0083 section 4): Microsoft's Backup-GPO into a fresh folder under the agent's staging area.
# Root is the GPO's own tree inside the backup (the files a GPO keeps in SYSVOL), BackupId the backup an import takes.
function New-GpoWorkCopy($fn_g, [string]$fn_Why, [hashtable]$fn_c) {
    $fn_common = $fn_c.Common
    $fn_dir = Join-Path (Get-StagingBase) ([guid]::NewGuid().ToString('N'))
    $fn_files = Join-Path $fn_dir 'files'
    [void](New-Item -ItemType Directory -Path $fn_files -Force)
    $fn_b = Backup-GPO -Guid ([string]$fn_g.Id) -Path $fn_files -Comment (Join-Text 'EasyRMM working copy: ' $fn_Why) @fn_common
    $fn_gpoRoot = Join-Path (Join-Path (Join-Path $fn_files (Join-Text '{' (Join-Text ([string]$fn_b.Id) '}'))) 'DomainSysvol') 'GPO'
    if (-not (Test-Path -LiteralPath $fn_gpoRoot -PathType Container)) {
        Remove-Item -LiteralPath $fn_dir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-EmptyStaging
        Stop-With 'backup_layout' 'The backup of the GPO does not have the layout EasyRMM expects, so nothing was changed.'
    }
    return @{ Dir = $fn_dir; Files = $fn_files; BackupId = ([string]$fn_b.Id); Root = $fn_gpoRoot }
}
# A GPO import takes from a backup only the files its Backup.xml lists, and takes the list of client-side extensions from there too. A
# registry policy file that the GPO did not have (a firewall rule in a new GPO) is therefore listed under the Registry extension, and the
# extension and its tool are added to the side's extension list, which is what makes the Group Policy client read the file.
function Add-RegistryPolToBackup($fn_w, [string]$fn_Side) {
    $fn_registryCse = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'
    $fn_backupXml = Join-Path (Join-Path ([string]$fn_w.Files) (Join-Text '{' (Join-Text ([string]$fn_w.BackupId) '}'))) 'Backup.xml'
    $fn_doc = New-Object System.Xml.XmlDocument
    $fn_doc.PreserveWhitespace = $true
    $fn_doc.Load($fn_backupXml)
    $fn_uri = 'http://www.microsoft.com/GroupPolicy/GPOOperations'
    $fn_ns = New-Object System.Xml.XmlNamespaceManager($fn_doc.NameTable)
    $fn_ns.AddNamespace('b', $fn_uri)
    $fn_ext = $null
    foreach ($fn_node in @($fn_doc.SelectNodes('//b:GroupPolicyExtension', $fn_ns))) { if ([string]$fn_node.GetAttribute('ID', $fn_uri) -ieq $fn_registryCse) { $fn_ext = $fn_node } }
    if ($null -eq $fn_ext) { Stop-With 'backup_layout' 'The backup of the GPO does not have the layout EasyRMM expects, so nothing was changed.' }
    $fn_folder = 'Machine'
    $fn_token = '%GPO_MACH_FSPATH%'
    $fn_tool = '{D02B1F72-3407-48AE-BA88-E8213C6761F1}'
    $fn_listName = 'MachineExtensionGuids'
    if ($fn_Side -eq 'User') { $fn_folder = 'User'; $fn_token = '%GPO_USER_FSPATH%'; $fn_tool = '{D02B1F73-3407-48AE-BA88-E8213C6761F1}'; $fn_listName = 'UserExtensionGuids' }
    $fn_location = Join-Text (Join-Text 'DomainSysvol\GPO\' $fn_folder) '\registry.pol'
    $fn_present = $false
    foreach ($fn_node in @($fn_ext.ChildNodes)) {
        if ($fn_node.NodeType -eq 'Element' -and [string]$fn_node.GetAttribute('Location', $fn_uri) -eq $fn_location) { $fn_present = $true }
    }
    if (-not $fn_present) {
        $fn_adm = $null
        foreach ($fn_node in @($fn_ext.ChildNodes)) { if ($fn_node.NodeType -eq 'Element') { $fn_adm = $fn_node } }
        $fn_item = $fn_doc.CreateElement('FSObjectFile', $fn_uri)
        [void]$fn_item.SetAttribute('Path', $fn_uri, (Join-Text $fn_token '\registry.pol'))
        $fn_expanded = ''
        if ($null -ne $fn_adm) { $fn_expanded = [string]$fn_adm.GetAttribute('SourceExpandedPath', $fn_uri) -replace '\\Adm\\\*\.\*$', (Join-Text '\' (Join-Text $fn_folder '\registry.pol')) }
        [void]$fn_item.SetAttribute('SourceExpandedPath', $fn_uri, $fn_expanded)
        [void]$fn_item.SetAttribute('Location', $fn_uri, $fn_location)
        $fn_first = $null
        foreach ($fn_node in @($fn_ext.ChildNodes)) { if ($null -eq $fn_first -and $fn_node.NodeType -eq 'Element') { $fn_first = $fn_node } }
        if ($null -ne $fn_first) { [void]$fn_ext.InsertBefore($fn_item, $fn_first) } else { [void]$fn_ext.AppendChild($fn_item) }
    }
    $fn_listNode = $fn_doc.SelectSingleNode((Join-Text '//b:' $fn_listName), $fn_ns)
    if ($null -ne $fn_listNode) {
        $fn_entries = New-Object System.Collections.Generic.List[string]
        foreach ($fn_m in [regex]::Matches([string]$fn_listNode.InnerText, '\[[^\]]*\]')) { $fn_entries.Add([string]$fn_m.Value) }
        $fn_pair = Join-Text '[' (Join-Text $fn_registryCse (Join-Text $fn_tool ']'))
        $fn_have = $false
        foreach ($fn_e in $fn_entries) { if ($fn_e.StartsWith((Join-Text '[' $fn_registryCse), [System.StringComparison]::OrdinalIgnoreCase)) { $fn_have = $true } }
        if (-not $fn_have) {
            $fn_entries.Add($fn_pair)
            $fn_sorted = $fn_entries.ToArray()
            [System.Array]::Sort($fn_sorted, [System.StringComparer]::OrdinalIgnoreCase)
            $fn_listNode.InnerXml = ''
            [void]$fn_listNode.AppendChild($fn_doc.CreateCDataSection([string]::Join('', $fn_sorted)))
        }
    }
    $fn_doc.Save($fn_backupXml)
}
# The same for the first GptTmpl.inf of a GPO that has no Security Settings: the import keeps only the files Backup.xml lists, so a new
# security file is listed under the Security extension (made here when the backup has none), and the extension and its tool join the
# computer side's list. Found on a test domain: the import of a first event log setting kept nothing.
function Add-SecurityInfToBackup($fn_w) {
    $fn_securityCse = '{827D319E-6EAC-11D2-A4EA-00C04F79F83A}'
    $fn_tool = '{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}'
    $fn_backupXml = Join-Path (Join-Path ([string]$fn_w.Files) (Join-Text '{' (Join-Text ([string]$fn_w.BackupId) '}'))) 'Backup.xml'
    $fn_doc = New-Object System.Xml.XmlDocument
    $fn_doc.PreserveWhitespace = $true
    $fn_doc.Load($fn_backupXml)
    $fn_uri = 'http://www.microsoft.com/GroupPolicy/GPOOperations'
    $fn_ns = New-Object System.Xml.XmlNamespaceManager($fn_doc.NameTable)
    $fn_ns.AddNamespace('b', $fn_uri)
    $fn_first = $null
    $fn_ext = $null
    foreach ($fn_node in @($fn_doc.SelectNodes('//b:GroupPolicyExtension', $fn_ns))) {
        if ($null -eq $fn_first) { $fn_first = $fn_node }
        if ([string]$fn_node.GetAttribute('ID', $fn_uri) -ieq $fn_securityCse) { $fn_ext = $fn_node }
    }
    if ($null -eq $fn_first) { Stop-With 'backup_layout' 'The backup of the GPO does not have the layout EasyRMM expects, so nothing was changed.' }
    $fn_location = 'DomainSysvol\GPO\Machine\microsoft\windows nt\SecEdit\GptTmpl.inf'
    if ($null -eq $fn_ext) {
        $fn_ext = $fn_doc.CreateElement('GroupPolicyExtension', $fn_uri)
        [void]$fn_ext.SetAttribute('ID', $fn_uri, $fn_securityCse)
        [void]$fn_ext.SetAttribute('DescName', $fn_uri, 'Security')
        [void]$fn_first.ParentNode.AppendChild($fn_ext)
    }
    $fn_present = $false
    foreach ($fn_node in @($fn_ext.ChildNodes)) {
        if ($fn_node.NodeType -eq 'Element' -and [string]$fn_node.GetAttribute('Location', $fn_uri) -eq $fn_location) { $fn_present = $true }
    }
    if (-not $fn_present) {
        $fn_item = $fn_doc.CreateElement('FSObjectFile', $fn_uri)
        [void]$fn_item.SetAttribute('Path', $fn_uri, '%GPO_MACH_FSPATH%\microsoft\windows nt\SecEdit\GptTmpl.inf')
        [void]$fn_item.SetAttribute('SourceExpandedPath', $fn_uri, '')
        [void]$fn_item.SetAttribute('Location', $fn_uri, $fn_location)
        [void]$fn_ext.AppendChild($fn_item)
    }
    $fn_listNode = $fn_doc.SelectSingleNode('//b:MachineExtensionGuids', $fn_ns)
    if ($null -ne $fn_listNode) {
        $fn_entries = New-Object System.Collections.Generic.List[string]
        foreach ($fn_m in [regex]::Matches([string]$fn_listNode.InnerText, '\[[^\]]*\]')) { $fn_entries.Add([string]$fn_m.Value) }
        $fn_have = $false
        foreach ($fn_e in $fn_entries) { if ($fn_e.StartsWith((Join-Text '[' $fn_securityCse), [System.StringComparison]::OrdinalIgnoreCase)) { $fn_have = $true } }
        if (-not $fn_have) {
            $fn_entries.Add((Join-Text '[' (Join-Text $fn_securityCse (Join-Text $fn_tool ']'))))
            $fn_sorted = $fn_entries.ToArray()
            [System.Array]::Sort($fn_sorted, [System.StringComparer]::OrdinalIgnoreCase)
            $fn_listNode.InnerXml = ''
            [void]$fn_listNode.AppendChild($fn_doc.CreateCDataSection([string]::Join('', $fn_sorted)))
        }
    }
    $fn_doc.Save($fn_backupXml)
}
function Remove-WorkCopy($fn_w) {
    if ($null -ne $fn_w) { Remove-Item -LiteralPath $fn_w.Dir -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-EmptyStaging
}
# The files of one area of a GPO that a typed editor reads, as paths under the GPO's tree, with forward slashes.
function Get-EditPaths([string]$fn_Area, [string]$fn_Root) {
    $fn_list = New-Object System.Collections.Generic.List[string]
    if ($fn_Area -eq 'security') {
        $fn_list.Add('Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf')
    } elseif ($fn_Area -eq 'audit') {
        $fn_list.Add('Machine/Microsoft/Windows NT/Audit/audit.csv')
    } elseif ($fn_Area -eq 'firewall') {
        $fn_list.Add('Machine/registry.pol')
    } elseif ($fn_Area -eq 'redirection') {
        $fn_list.Add('User/Documents & Settings/fdeploy1.ini')
    } elseif ($fn_Area -eq 'preferences') {
        foreach ($fn_side in @('Machine', 'User')) {
            $fn_pref = Join-Path (Join-Path $fn_Root $fn_side) 'Preferences'
            if (Test-Path -LiteralPath $fn_pref -PathType Container) {
                foreach ($fn_grp in @(Get-ChildItem -LiteralPath $fn_pref -Directory)) {
                    foreach ($fn_x in @(Get-ChildItem -LiteralPath $fn_grp.FullName -Filter '*.xml' -File)) {
                        if ($fn_list.Count -lt 40) { $fn_list.Add((Join-Text (Join-Text (Join-Text (Join-Text $fn_side '/Preferences/') ([string]$fn_grp.Name)) '/') ([string]$fn_x.Name))) }
                    }
                }
            }
        }
    } elseif ($fn_Area -eq 'scripts') {
        foreach ($fn_side in @('Machine', 'User')) {
            $fn_list.Add((Join-Text $fn_side '/Scripts/scripts.ini'))
            $fn_list.Add((Join-Text $fn_side '/Scripts/psscripts.ini'))
        }
        foreach ($fn_k in @(@('Machine', 'Startup'), @('Machine', 'Shutdown'), @('User', 'Logon'), @('User', 'Logoff'))) {
            $fn_dir = Join-Path (Join-Path (Join-Path $fn_Root ([string]$fn_k[0])) 'Scripts') ([string]$fn_k[1])
            if (Test-Path -LiteralPath $fn_dir -PathType Container) {
                $fn_n = 0
                foreach ($fn_f in @(Get-ChildItem -LiteralPath $fn_dir -File)) {
                    if ($fn_n -ge 40) { break }
                    $fn_n++
                    $fn_list.Add((Join-Text (Join-Text (Join-Text (Join-Text ([string]$fn_k[0]) '/Scripts/') ([string]$fn_k[1])) '/') ([string]$fn_f.Name)))
                }
            }
        }
    }
    return $fn_list.ToArray()
}
# A path in a payload is a path under the GPO's tree: a side, then at most five names, none of them a dot.
function Test-EditPath([string]$fn_Rel) {
    return ($fn_Rel -cmatch '^(Machine|User)(/[A-Za-z0-9_ ()&-][A-Za-z0-9_. ()&-]{0,79}){1,5}$')
}
# A file's text for comparing: decoded, trimmed, empty lines and comments dropped, spacing around = ignored, lines sorted. An import
# may rewrite a file's layout; this says whether the content is the one that was meant.
function Get-NormalText([byte[]]$fn_Bytes) {
    $fn_text = ''
    if ($fn_Bytes.Length -ge 2 -and $fn_Bytes[0] -eq 255 -and $fn_Bytes[1] -eq 254) {
        $fn_text = [System.Text.Encoding]::Unicode.GetString($fn_Bytes, 2, $fn_Bytes.Length - 2)
    } elseif ($fn_Bytes.Length -ge 3 -and $fn_Bytes[0] -eq 239 -and $fn_Bytes[1] -eq 187 -and $fn_Bytes[2] -eq 191) {
        $fn_text = [System.Text.Encoding]::UTF8.GetString($fn_Bytes, 3, $fn_Bytes.Length - 3)
    } else {
        $fn_text = [System.Text.Encoding]::UTF8.GetString($fn_Bytes)
    }
    $fn_lines = New-Object System.Collections.Generic.List[string]
    foreach ($fn_l in ($fn_text -split "`r?`n")) {
        $fn_t = $fn_l.Trim()
        if ($fn_t -ne '' -and -not $fn_t.StartsWith(';')) { $fn_lines.Add(($fn_t -replace '\s*=\s*', '=')) }
    }
    $fn_sorted = $fn_lines.ToArray()
    [array]::Sort($fn_sorted, [System.StringComparer]::Ordinal)
    return [string]::Join("`n", $fn_sorted)
}
# Windows Defender Firewall with Advanced Security in a GPO (ADR-0083 section 4): the NetSecurity module's GPO session. The GPO is named
# "<domain>\<GPO name>", as the cmdlets' pages say; a session loads the GPO once and is saved once.
function Import-NetSecurityModule {
    Import-Module -Name NetSecurity -ErrorAction SilentlyContinue
    if ($null -eq (Get-Module -Name NetSecurity)) {
        Stop-With 'module_missing' 'The NetSecurity PowerShell module is not installed on this computer.'
    }
}
function Get-PolicyStore($fn_g, [hashtable]$fn_c) {
    return (Join-Text (Join-Text ([string]$fn_c.Domain) '\') ([string]$fn_g.DisplayName))
}
function Join-Values($fn_v) {
    if ($null -eq $fn_v) { return '' }
    return [string]::Join(',', @($fn_v | ForEach-Object { [string]$_ }))
}
function Get-FilterMap($fn_filters) {
    $fn_map = @{}
    foreach ($fn_f in @($fn_filters)) { $fn_map[[string]$fn_f.InstanceID] = $fn_f }
    return $fn_map
}
function ConvertTo-FwRow($fn_r, $fn_ports, $fn_addrs, $fn_apps) {
    $fn_key = [string]$fn_r.Name
    $fn_pf = $fn_ports[$fn_key]
    $fn_af = $fn_addrs[$fn_key]
    $fn_app = $fn_apps[$fn_key]
    $fn_row = [ordered]@{
        name = $fn_key; displayName = [string]$fn_r.DisplayName; description = [string]$fn_r.Description; group = [string]$fn_r.Group
        enabled = ([string]$fn_r.Enabled -eq 'True'); direction = [string]$fn_r.Direction; action = [string]$fn_r.Action; profile = [string]$fn_r.Profile
        protocol = ''; localPort = ''; remotePort = ''; localAddress = ''; remoteAddress = ''; program = ''
    }
    if ($null -ne $fn_pf) { $fn_row.protocol = [string]$fn_pf.Protocol; $fn_row.localPort = (Join-Values $fn_pf.LocalPort); $fn_row.remotePort = (Join-Values $fn_pf.RemotePort) }
    if ($null -ne $fn_af) { $fn_row.localAddress = (Join-Values $fn_af.LocalAddress); $fn_row.remoteAddress = (Join-Values $fn_af.RemoteAddress) }
    if ($null -ne $fn_app) { $fn_row.program = [string]$fn_app.Program }
    return $fn_row
}
function Get-FwText($fn_row) {
    if ($null -eq $fn_row) { return 'not there' }
    $fn_state = 'disabled'
    if ($fn_row.enabled -eq $true) { $fn_state = 'enabled' }
    $fn_text = Join-Text (Join-Text (Join-Text ([string]$fn_row.action) ' ') ([string]$fn_row.direction)) (Join-Text ' ' ([string]$fn_row.protocol))
    return (Join-Text $fn_text (Join-Text ' ' $fn_state))
}
function Get-FwRows([string]$fn_Store, [string]$fn_OnlyName) {
    $fn_ports = Get-FilterMap (Get-NetFirewallPortFilter -PolicyStore $fn_Store)
    $fn_addrs = Get-FilterMap (Get-NetFirewallAddressFilter -PolicyStore $fn_Store)
    $fn_apps = Get-FilterMap (Get-NetFirewallApplicationFilter -PolicyStore $fn_Store)
    $fn_rows = New-Object System.Collections.Generic.List[object]
    foreach ($fn_r in @(Get-NetFirewallRule -PolicyStore $fn_Store)) {
        if ($fn_OnlyName -ne '' -and [string]$fn_r.Name -ne $fn_OnlyName) { continue }
        $fn_rows.Add((ConvertTo-FwRow $fn_r $fn_ports $fn_addrs $fn_apps))
    }
    return $fn_rows.ToArray()
}
function Test-TemplatePath([string]$fn_Rel) {
    return ($fn_Rel -match '^([A-Za-z0-9_-]{2,16}/)?[A-Za-z0-9_. -]{1,100}\.(admx|adml)$')
}
# The local policy editor (ADR-0083 section 6): a computer's own policy, read from its own files and changed with Microsoft's secedit.
function Get-LocalPolicyFile([string]$fn_Side) {
    return (Join-Path (Join-Path (Join-Path (Join-Path ([System.Environment]::GetFolderPath('Windows')) 'System32') 'GroupPolicy') $fn_Side) 'Registry.pol')
}
function Read-LocalPol([string]$fn_Side) {
    $fn_file = Get-LocalPolicyFile $fn_Side
    $fn_row = [ordered]@{ present = $false; size = 0; sha256 = ''; tooLarge = $false; gz = '' }
    if (Test-Path -LiteralPath $fn_file -PathType Leaf) {
        $fn_bytes = [System.IO.File]::ReadAllBytes($fn_file)
        $fn_text = ConvertTo-GzipBase64 $fn_bytes
        $fn_row.present = $true
        $fn_row.size = [int]$fn_bytes.Length
        $fn_row.sha256 = (Get-HexHash $fn_bytes)
        if ($fn_text.Length -gt 24000) { $fn_row.tooLarge = $true } else { $fn_row.gz = $fn_text }
    }
    return $fn_row
}
# secedit /export of the security policy to a fresh file; the bytes of the file are returned. The exit code is checked.
function Export-LocalSecurity([string]$fn_Dir, [string]$fn_Name) {
    $fn_cfg = Join-Path $fn_Dir $fn_Name
    secedit.exe /export /cfg $fn_cfg /areas SECURITYPOLICY /quiet | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $fn_cfg -PathType Leaf)) {
        Stop-With 'secedit_failed' 'secedit could not export the local security policy.'
    }
    return [System.IO.File]::ReadAllBytes($fn_cfg)
}
function Test-DomainJoined {
    $fn_cs = Get-CimInstance -ClassName Win32_ComputerSystem
    return ($fn_cs.PartOfDomain -eq $true)
}
# The local policy's registry-based settings (ADR-0083 section 6, amendment 36): Microsoft's IGroupPolicyObject opens the computer's own
# policy and hands out its registry key; changes are made on that key and Save writes Registry.pol and raises the version. The C# below is
# literal text, with no value from the request in it.
function Add-LocalPolicyType {
    if ($null -ne ('EasyRmm.LocalGpo' -as [type])) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace EasyRmm
{
    // IGroupPolicyObject (gpedit.h, Gpedit.dll). The members are declared in the order of the interface's vtable: Microsoft's generated
    // metadata for the header (win32metadata, as used by windows-rs) lists New, OpenDSGPO, OpenLocalMachineGPO, OpenRemoteMachineGPO,
    // Save, Delete, GetName, GetDisplayName, SetDisplayName, GetPath, GetDSPath, GetFileSysPath, GetRegistryKey, GetOptions, SetOptions,
    // GetType, GetMachineName, GetPropertySheetPages, after IUnknown. Only OpenLocalMachineGPO, GetRegistryKey and Save are called.
    [ComImport, Guid("EA502723-A23D-11d1-A7D3-0000F87571E3"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IGroupPolicyObject
    {
        void New([MarshalAs(UnmanagedType.LPWStr)] string domainName, [MarshalAs(UnmanagedType.LPWStr)] string displayName, uint flags);
        void OpenDSGPO([MarshalAs(UnmanagedType.LPWStr)] string path, uint flags);
        void OpenLocalMachineGPO(uint flags);
        void OpenRemoteMachineGPO([MarshalAs(UnmanagedType.LPWStr)] string computerName, uint flags);
        void Save([MarshalAs(UnmanagedType.Bool)] bool machine, [MarshalAs(UnmanagedType.Bool)] bool add, ref Guid extension, ref Guid snapIn);
        void Delete();
        void GetName([MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int maxLength);
        void GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int maxLength);
        void SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetPath([MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int maxLength);
        void GetDSPath(uint section, [MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int maxLength);
        void GetFileSysPath(uint section, [MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int maxLength);
        void GetRegistryKey(uint section, out IntPtr key);
        void GetOptions(out uint options);
        void SetOptions(uint options, uint mask);
        void GetType(out uint type);
        void GetMachineName([MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int maxLength);
        void GetPropertySheetPages(out IntPtr pages, out uint count);
    }

    [ComImport, Guid("EA502722-A23D-11d1-A7D3-0000F87571E3")]
    internal class GroupPolicyObjectClass { }

    // The computer's own (local) policy: the computer part or the user part, as a registry key to change, saved with the registry
    // extension so that Microsoft's code writes Registry.pol and raises the version.
    public sealed class LocalGpo : IDisposable
    {
        const uint OpenLoadRegistry = 1;
        const uint SectionUser = 1;
        const uint SectionMachine = 2;
        // REGISTRY_EXTENSION_GUID, the registry policy client-side extension, and the Administrative Templates snap-in (MS-GPREG, Group Policy
        // standards assignments; the same pair is in every GPO's extension list).
        static readonly Guid RegistryExtension = new Guid("35378EAC-683F-11D2-A89A-00C04FBBCFA2");
        static readonly Guid RegistrySnapIn = new Guid("0F6B957E-509E-11D1-A7CC-0000F87571E3");

        readonly IGroupPolicyObject gpo;
        readonly bool machine;
        public RegistryKey Root;

        public LocalGpo(bool machine)
        {
            this.machine = machine;
            gpo = (IGroupPolicyObject)new GroupPolicyObjectClass();
            gpo.OpenLocalMachineGPO(OpenLoadRegistry);
            IntPtr handle;
            gpo.GetRegistryKey(machine ? SectionMachine : SectionUser, out handle);
            Root = RegistryKey.FromHandle(new SafeRegistryHandle(handle, true));
        }

        public void Save()
        {
            Guid ext = RegistryExtension;
            Guid snap = RegistrySnapIn;
            gpo.Save(machine, true, ref ext, ref snap);
        }

        public void Dispose()
        {
            if (Root != null) { Root.Dispose(); Root = null; }
            if (gpo != null) { Marshal.ReleaseComObject(gpo); }
        }
    }
}
'@
}
function Get-LocalRegText($fn_Root, [string]$fn_Sub, [string]$fn_Name) {
    $fn_key = $fn_Root.OpenSubKey($fn_Sub, $false)
    if ($null -eq $fn_key) { return 'not set' }
    try {
        $fn_names = @($fn_key.GetValueNames())
        if (-not ($fn_names -contains $fn_Name)) { return 'not set' }
        $fn_kind = [string]$fn_key.GetValueKind($fn_Name)
        $fn_value = $fn_key.GetValue($fn_Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($fn_value -is [byte[]]) { return (Join-Text (Join-Text $fn_kind ': ') ([System.BitConverter]::ToString($fn_value).Replace('-', ''))) }
        if ($fn_value -is [string[]]) { return (Join-Text (Join-Text $fn_kind ': ') ($fn_value -join '|')) }
        if ($fn_kind -eq 'DWord') { $fn_value = [System.BitConverter]::ToUInt32([System.BitConverter]::GetBytes([int]$fn_value), 0) }
        if ($fn_kind -eq 'QWord') { $fn_value = [System.BitConverter]::ToUInt64([System.BitConverter]::GetBytes([long]$fn_value), 0) }
        return (Join-Text (Join-Text $fn_kind ': ') ([string]$fn_value))
    } finally { $fn_key.Dispose() }
}
function Set-LocalRegValue($fn_Root, [string]$fn_Sub, [string]$fn_Name, [string]$fn_Type, [string]$fn_Text) {
    $fn_key = $fn_Root.CreateSubKey($fn_Sub)
    try {
        $fn_kind = [Microsoft.Win32.RegistryValueKind]::String
        $fn_value = $fn_Text
        if ($fn_Type -eq 'DWord') {
            $fn_kind = [Microsoft.Win32.RegistryValueKind]::DWord
            $fn_value = [System.BitConverter]::ToInt32([System.BitConverter]::GetBytes([uint32]$fn_Text), 0)
        } elseif ($fn_Type -eq 'QWord') {
            $fn_kind = [Microsoft.Win32.RegistryValueKind]::QWord
            $fn_value = [System.BitConverter]::ToInt64([System.BitConverter]::GetBytes([uint64]$fn_Text), 0)
        } elseif ($fn_Type -eq 'ExpandString') {
            $fn_kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        } elseif ($fn_Type -eq 'Binary') {
            $fn_kind = [Microsoft.Win32.RegistryValueKind]::Binary
            $fn_value = ConvertFrom-HexText $fn_Text
        } elseif ($fn_Type -eq 'MultiString') {
            $fn_kind = [Microsoft.Win32.RegistryValueKind]::MultiString
            $fn_items = New-Object System.Collections.Generic.List[string]
            if ($fn_Text.Length -gt 0) { foreach ($fn_s in $fn_Text.Split('|')) { $fn_items.Add($fn_s) } }
            $fn_value = $fn_items.ToArray()
        }
        $fn_key.SetValue($fn_Name, $fn_value, $fn_kind)
    } finally { $fn_key.Dispose() }
}
# One operation of a planned change on the policy key (the same four the domain's policy_apply takes). A disabled value is the
# "**del." marker of MS-GPREG, and a disabled key's values are cleared by "**delvals.".
function Invoke-LocalPolicyOp($fn_Root, $fn_Op) {
    $fn_sub = ([string]$fn_Op.key).Substring(5)
    $fn_kind = [string]$fn_Op.op
    if ($fn_kind -eq 'set') {
        Set-LocalRegValue $fn_Root $fn_sub ([string]$fn_Op.valueName) ([string]$fn_Op.type) ([string]$fn_Op.value)
    } elseif ($fn_kind -eq 'disable') {
        $fn_marker = '**delvals.'
        if ([string]$fn_Op.valueName -ne '') { $fn_marker = Join-Text '**del.' ([string]$fn_Op.valueName) }
        Set-LocalRegValue $fn_Root $fn_sub $fn_marker 'String' ' '
    } elseif ($fn_kind -eq 'remove') {
        $fn_key = $fn_Root.OpenSubKey($fn_sub, $true)
        if ($null -ne $fn_key) {
            try { $fn_key.DeleteValue([string]$fn_Op.valueName, $false) } finally { $fn_key.Dispose() }
        }
    } elseif ($fn_kind -eq 'removeKey') {
        $fn_Root.DeleteSubKeyTree($fn_sub, $false)
    } else {
        Stop-With 'invalid_ops' 'An operation is not one of set, disable, remove and removeKey.'
    }
}

try {
    if (Test-DomainJoined) { Stop-With 'domain_joined' 'This computer is joined to a domain, whose policy overrides the local one. Change the domain''s GPO instead.' }
    $ops = @([string]$p.ops | ConvertFrom-Json)
    if (@($ops).Count -eq 0) { Stop-With 'invalid_ops' 'There is nothing to change.' }
    foreach ($o in $ops) { Assert-RegistryKey ([string]$p.scope) ([string]$o.key) }
    Add-LocalPolicyType
    $machine = ([string]$p.scope -eq 'computer')
    $before = [ordered]@{}
    $gpo = New-Object EasyRmm.LocalGpo($machine)
    try {
        foreach ($o in $ops) {
            if (([string]$o.valueName -ne '') -and ($before.Count -lt 40)) {
                $before[(Get-RegPath ([string]$o.key) ([string]$o.valueName))] = (Get-LocalRegText $gpo.Root (([string]$o.key).Substring(5)) ([string]$o.valueName))
            }
        }
        foreach ($o in $ops) { Invoke-LocalPolicyOp $gpo.Root $o }
        $gpo.Save()
    } finally {
        $gpo.Dispose()
    }
    # Read the policy back through a fresh open of it: every value set is there as meant, every value removed is gone.
    $after = [ordered]@{}
    $missing = 0
    $check = New-Object EasyRmm.LocalGpo($machine)
    try {
        foreach ($o in $ops) {
            if (([string]$o.valueName -eq '') -or ([string]$o.op -eq 'disable')) { continue }
            $text = Get-LocalRegText $check.Root (([string]$o.key).Substring(5)) ([string]$o.valueName)
            if ($after.Count -lt 40) { $after[(Get-RegPath ([string]$o.key) ([string]$o.valueName))] = $text }
            if ([string]$o.op -eq 'remove' -and $text -ne 'not set') { $missing++ }
            if ([string]$o.op -eq 'set' -and $text -eq 'not set') { $missing++ }
        }
    } finally {
        $check.Dispose()
    }
    $notes = @()
    if ($missing -gt 0) { $notes += 'Some values read back differently from what was set; check them in the local policy.' }
    $result = [ordered]@{
        summary = (Format-Text 'Changed the policy setting {0} in the local policy of {1}.' ([string]$p.setting) ([string](Get-CimInstance -ClassName Win32_ComputerSystem).Name))
        before = $before; after = $after; verified = ($missing -eq 0); notes = @($notes)
    }
    Write-Result $true $result $null $null
} catch {
    Stop-ForError $_
}
