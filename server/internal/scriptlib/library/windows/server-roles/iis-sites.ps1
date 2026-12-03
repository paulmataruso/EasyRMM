<#
.SYNOPSIS
Lists the web sites of IIS with their bindings and certificates, and the application pools with their state and settings.

.DESCRIPTION
EasyRMM built-in script win.server.iis-sites. Read-only.
Exit code 0: the configuration was read; also when IIS is not installed on this computer.
Exit code 1: IIS is installed but its configuration cannot be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# How soon a certificate's end is pointed out.
$warnDays = 30

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-State {
    # The state of a site or pool. IIS cannot tell it when its services are stopped, and says so with an error.
    param($Item)
    $state = ''
    try { $state = "$($Item.State)" } catch { $state = '' }
    if ($state -eq '') { return 'unknown' }
    $state.ToLowerInvariant()
}

# IIS's own management library, which every installation of IIS has; it reads the configuration, not the registry.
$service = Get-Service -Name 'W3SVC' -ErrorAction SilentlyContinue
$library = Join-Path $env:SystemRoot 'System32\inetsrv\Microsoft.Web.Administration.dll'
if ($null -eq $service -or -not (Test-Path -LiteralPath $library -PathType Leaf)) {
    Write-Output 'Result: this computer is not a web server (IIS is not installed), so there is nothing to list.'
    exit 0
}

$manager = $null
try {
    Add-Type -Path $library
    $manager = New-Object Microsoft.Web.Administration.ServerManager
    $sites = @($manager.Sites | Sort-Object -Property Name)
    $pools = @($manager.ApplicationPools | Sort-Object -Property Name)
} catch {
    Write-Output ('Result: the configuration of IIS could not be read: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    if ($null -ne $manager) { $manager.Dispose() }
    exit 1
}

$now = Get-Date
$siteRows = @()
$bindingRows = @()
$poolUse = @{}
$soonest = $null
$certificateTrouble = @()
foreach ($site in $sites) {
    $folder = ''
    $poolName = ''
    foreach ($application in $site.Applications) {
        $used = "$($application.ApplicationPoolName)"
        if ($used -ne '') { $poolUse[$used] = 1 + [int]$poolUse[$used] }
        if ("$($application.Path)" -eq '/') {
            $poolName = $used
            $root = $application.VirtualDirectories['/']
            # Only the folder is read; a virtual directory can also hold an account, which is left alone.
            if ($null -ne $root) { $folder = [Environment]::ExpandEnvironmentVariables("$($root.PhysicalPath)") }
        }
    }
    $siteRows += [pscustomobject]@{ Site = $site.Name; ID = $site.Id; State = Get-State $site; 'Application pool' = $poolName; Folder = $folder }

    foreach ($binding in $site.Bindings) {
        $protocol = "$($binding.Protocol)"
        $address = "$($binding.BindingInformation)"
        $port = ''
        $hostName = ''
        # A web binding is "address:port:host name"; the address can be an IPv6 one, which has colons of its own.
        if (($protocol -eq 'http' -or $protocol -eq 'https') -and $address -match '^(.*):(\d+):([^:]*)$') {
            $address = $Matches[1]
            $port = $Matches[2]
            $hostName = $Matches[3]
        }
        $certificate = ''
        $expires = ''
        $daysLeft = $null
        if ($protocol -eq 'https') {
            $hash = $binding.CertificateHash
            $central = $false
            try { $central = (([int]$binding.SslFlags) -band 2) -ne 0 } catch { $central = $false }
            if ($central) {
                $certificate = '(central certificate store)'
            } elseif ($null -eq $hash -or $hash.Count -eq 0) {
                $certificate = 'NO CERTIFICATE'
                $certificateTrouble += '{0} has an HTTPS binding without a certificate' -f $site.Name
            } else {
                $thumbprint = ($hash | ForEach-Object { $_.ToString('X2') }) -join ''
                $store = "$($binding.CertificateStoreName)"
                if ($store -eq '') { $store = 'MY' }
                $found = Get-Item -LiteralPath ('Cert:\LocalMachine\{0}\{1}' -f $store, $thumbprint) -ErrorAction SilentlyContinue
                if ($null -eq $found) {
                    $certificate = 'NOT IN THE STORE ({0}...)' -f $thumbprint.Substring(0, [math]::Min(8, $thumbprint.Length))
                    $certificateTrouble += '{0} is bound to a certificate that is not in the store' -f $site.Name
                } else {
                    $certificate = $found.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
                    $expires = $found.NotAfter.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                    $daysLeft = [math]::Floor(($found.NotAfter - $now).TotalDays)
                    if ($null -eq $soonest -or $found.NotAfter -lt $soonest.NotAfter) { $soonest = [pscustomobject]@{ Name = $certificate; NotAfter = $found.NotAfter; Days = $daysLeft } }
                }
            }
        }
        $bindingRows += [pscustomobject]@{
            Site        = $site.Name
            Protocol    = $protocol
            Address     = $address
            Port        = $port
            'Host name' = $hostName
            Certificate = $certificate
            Expires     = $expires
            'Days left' = $daysLeft
        }
    }
}

$poolRows = @($pools | ForEach-Object {
    $runtime = "$($_.ManagedRuntimeVersion)"
    if ($runtime -eq '') { $runtime = 'no managed code' }
    # Of the pool's account only the kind is read, never the account's name or its password.
    $identity = "$($_.ProcessModel.IdentityType)"
    [pscustomobject]@{
        Pool         = $_.Name
        State        = Get-State $_
        '.NET'       = $runtime
        Pipeline     = "$($_.ManagedPipelineMode)"
        'Runs as'    = $identity
        Applications = [int]$poolUse["$($_.Name)"]
    }
})
$manager.Dispose()

Write-Output '== Sites =='
if ($siteRows.Count -eq 0) { Write-Output 'None.' } else { Write-Table $siteRows }
Write-Output ''
Write-Output '== Bindings =='
if ($bindingRows.Count -eq 0) { Write-Output 'None.' } else { Write-Table $bindingRows }
Write-Output ''
Write-Output '== Application pools =='
if ($poolRows.Count -eq 0) { Write-Output 'None.' } else { Write-Table $poolRows }
Write-Output ''
if ($service.Status -ne 'Running') {
    Write-Output ('The web service (W3SVC) is {0}, so no site answers.' -f "$($service.Status)".ToLowerInvariant())
    Write-Output ''
}

$sitesStarted = @($siteRows | Where-Object { $_.State -eq 'started' }).Count
$poolsStarted = @($poolRows | Where-Object { $_.State -eq 'started' }).Count
$result = 'Result: {0} sites ({1} started) and {2} application pools ({3} started)' -f $siteRows.Count, $sitesStarted, $poolRows.Count, $poolsStarted
if ($null -ne $soonest) {
    $result += '; the first certificate to expire is {0}, on {1}' -f $soonest.Name, $soonest.NotAfter.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    if ($soonest.Days -lt 0) { $certificateTrouble += 'the certificate {0} HAS EXPIRED' -f $soonest.Name } elseif ($soonest.Days -lt $warnDays) { $certificateTrouble += 'the certificate {0} expires in {1} days' -f $soonest.Name, $soonest.Days }
}
$result += '.'
if ($service.Status -ne 'Running') { $result += ' The web service (W3SVC) is {0}.' -f "$($service.Status)".ToLowerInvariant() }
if ($certificateTrouble.Count -gt 0) { $result += ' ATTENTION: ' + ($certificateTrouble -join '; ') + '.' }
Write-Output $result
exit 0
